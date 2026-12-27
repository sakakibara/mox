//! A run's draft: the loaded generation, every change the run makes to it,
//! and the commit that makes them the new current generation.
//!
//! Judgment code reads the draft, so a run sees its own changes. Each change
//! is journalled as it is made; the journal is claimed at the first one.

const std = @import("std");
const Io = std.Io;
const json = @import("json");
const applied = @import("../apply/applied.zig");
const prov_map = @import("../provenance/map.zig");
const prov_shapes = @import("../provenance/shapes.zig");
const source_path = @import("../source/path.zig");
const generation = @import("generation.zig");
const blob = @import("blob.zig");
const journal = @import("journal.zig");
const id_mod = @import("id.zig");
const durable = @import("durable.zig");
const lock = @import("lock.zig");
const write_mod = @import("../apply/write.zig");
const identity = @import("../apply/identity.zig");
const secret_cache = @import("../secret/cache.zig");

const Generation = generation.Generation;
pub const Hex = generation.Hex;
const PathEntry = generation.PathEntry;

/// The directory under the state directory that holds the store.
pub const store_dir_name = "v2";

/// The most a provenance blob holds, half the blob read limit, so every
/// one written is read back.
pub const max_provenance_bytes: usize = 32 * 1024 * 1024;

/// The provenance of a secret-bearing `content`, or, when that would be
/// longer than `cap`, one that names every line a secret line, with an
/// outline of the one whole-line shape: diff then masks every live line of
/// the file.
pub fn boundedProvenance(arena: std.mem.Allocator, live: []const u8, content: []const u8, segments: []const prov_map.Segment, outline: []const prov_map.Entry, cap: usize) ![]u8 {
    const full = try prov_map.serialize(arena, live, segments, outline);
    if (full.len <= cap) return full;
    const n = prov_map.lineCount(content);
    const coarse = [_]prov_map.Segment{.{ .out_start = 0, .out_len = @max(n, 1), .origin = .secret }};
    return prov_map.serialize(arena, live, &coarse, &.{.{ .shape = prov_shapes.whole_line }});
}

pub const Store = struct {
    state_dir: []const u8,
    v2: []const u8,
    gen: []const u8,
    blobs: []const u8,
    pending: []const u8,
    quarantine: []const u8,
    trash: []const u8,
    current: []const u8,
    readers: []const u8,
    /// What a commit's cleanup a reader kept from running would have done.
    deferred: []const u8,

    pub fn init(arena: std.mem.Allocator, state_dir: []const u8) !Store {
        const v2 = try std.fs.path.join(arena, &.{ state_dir, store_dir_name });
        return .{
            .state_dir = state_dir,
            .v2 = v2,
            .gen = try std.fs.path.join(arena, &.{ v2, "gen" }),
            .blobs = try std.fs.path.join(arena, &.{ v2, "blobs" }),
            .pending = try std.fs.path.join(arena, &.{ v2, "pending" }),
            .quarantine = try std.fs.path.join(arena, &.{ v2, "quarantine" }),
            .trash = try std.fs.path.join(arena, &.{ state_dir, "trash" }),
            .current = try std.fs.path.join(arena, &.{ v2, "current" }),
            .readers = try std.fs.path.join(arena, &.{ state_dir, lock.readers_name }),
            .deferred = try std.fs.path.join(arena, &.{ v2, "cleanup-deferred" }),
        };
    }

    pub fn genPath(s: Store, arena: std.mem.Allocator, id: []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}{c}{s}.json", .{ s.gen, std.fs.path.sep, id });
    }

    /// Where this version writes the journal of run `id`.
    pub fn journalPath(s: Store, arena: std.mem.Allocator, id: []const u8) ![]const u8 {
        return std.fmt.allocPrint(arena, "{s}{c}{s}{s}", .{ s.pending, std.fs.path.sep, id, journal.suffix });
    }

    pub fn idDirs(s: Store) id_mod.Dirs {
        return .{ .gen = s.gen, .pending = s.pending, .quarantine = s.quarantine, .trash = s.trash };
    }
};

/// Claim a run's id, past every id the store holds and the ones `current`
/// names, whose generation files may be gone.
pub fn claimId(arena: std.mem.Allocator, io: Io, store: Store, how: id_mod.Claim) ![]const u8 {
    var dirs = store.idDirs();
    if (@import("recovery.zig").parseCurrent(try @import("recovery.zig").readCurrent(arena, io, store))) |c| {
        dirs.taken = if (c.parent) |p| try arena.dupe([]const u8, &.{ c.id, p }) else try arena.dupe([]const u8, &.{c.id});
    }
    return id_mod.claim(arena, io, dirs, how);
}

/// The part a repo and HOME make: the hash of `repo NUL home`, each its real
/// path where it resolves.
pub fn partOf(arena: std.mem.Allocator, io: Io, repo_dir: []const u8, home: []const u8) !struct { hex: Hex, info: generation.PartInfo } {
    const tag = try applied.repoTag(arena, io, repo_dir, home);
    const nul = std.mem.indexOfScalar(u8, tag, 0).?;
    return .{ .hex = applied.contentHashHex(tag), .info = .{ .repo = tag[0..nul], .home = tag[nul + 1 ..] } };
}

pub const Error = error{ ReadOnlyState, StateExhausted };

pub const Draft = struct {
    arena: std.mem.Allocator,
    io: Io,
    store: Store,
    writable: bool,
    gen: Generation,
    /// The bytes of `current` when the draft was loaded; empty when absent.
    base: []const u8,
    /// The generation actually loaded.
    loaded: ?[]const u8,
    run_kind: generation.Kind,
    undoes: ?[]const u8 = null,
    part: Hex,
    part_info: generation.PartInfo,
    /// The run notes that this part expects a private layer.
    note_private: bool = false,
    /// Every generation whose chain fell back, or no generation could be
    /// read: writes refuse.
    exhausted: bool = false,
    jnl: ?journal.Journal = null,
    /// Generations recovery folded in memory only, with writes off.
    unwritten: []const @import("recovery.zig").Unwritten = &.{},
    /// The identities of the recorded paths, read once (`fileRecordPaths`).
    record_index: ?*RecordIndex = null,
    /// The hashes the hash rule refuses, built on the first judgment and
    /// kept as the records, residue and snapshots they come from change
    /// (`secretTarget`).
    not_vouching: ?*NotVouching = null,
    run_id: ?[]const u8 = null,
    changed: bool = false,
    committed: bool = false,
    /// The secret values this run resolved: a provenance with a secret
    /// segment finds its slots by them.
    secrets: ?*const secret_cache.Cache = null,
    /// The live paths whose copy this run kept without some of what they
    /// held, which may hold a secret mox wrote, in the order it met them.
    dropped: std.ArrayList(Dropped) = .empty,
    /// The key the last displaced save stored, null when that save kept an
    /// earlier entry of this run.
    fresh_key: ?[]const u8 = null,
    /// Why the commit deleted nothing old, when that is not a reader's doing.
    cleanup_warning: ?[]const u8 = null,
    /// What a step that waits for the readers says first.
    wait: ?lock.Wait = null,

    // Reads.

    pub fn entry(d: *const Draft, live: []const u8) ?PathEntry {
        return d.gen.paths.get(live);
    }

    pub fn fileRecord(d: *const Draft, live: []const u8) ?generation.FileRec {
        return (d.entry(live) orelse return null).file;
    }

    fn ownedRec(d: *const Draft, live: []const u8) ?generation.OwnedRec {
        return (d.entry(live) orelse return null).owned;
    }

    /// The content hash of the whole file mox last wrote at `live`.
    pub fn read(d: *const Draft, live: []const u8) ?Hex {
        return (d.fileRecord(live) orelse return null).sha256;
    }

    /// The last-applied content cached for `live`.
    pub fn readContent(d: *Draft, live: []const u8) !?[]const u8 {
        const f = d.fileRecord(live) orelse return null;
        const h = f.cache_blob orelse return null;
        return blob.get(d.arena, d.io, d.store.blobs, h);
    }

    /// The owned record of `live`. One whose canonical text is missing or
    /// damaged is still a record: `canonical_missing` names where it was.
    pub fn readOwned(d: *Draft, live: []const u8) !?applied.OwnedRecord {
        const o = d.ownedRec(live) orelse return null;
        var rec: applied.OwnedRecord = .{
            .mode = o.mode,
            .canonical = null,
            .canonical_hash = o.canonical_sha256,
            .secret = o.secret,
            .own_paths = o.own_paths,
            .secret_paths = o.secret_paths,
            .live_path = live,
        };
        if (o.secret) return rec;
        const h = o.canonical_blob orelse {
            rec.canonical_missing = .unrecorded;
            return rec;
        };
        if (try blob.get(d.arena, d.io, d.store.blobs, h)) |bytes| {
            rec.canonical = bytes;
        } else rec.canonical_missing = .{ .blob = try blob.pathOf(d.arena, d.store.blobs, h) };
        return rec;
    }

    /// Every owned record that keeps no readable canonical text, by its live
    /// path, with why.
    pub fn missingCanonicals(d: *Draft) ![]const MissingCanonical {
        var out: std.ArrayList(MissingCanonical) = .empty;
        for (d.gen.paths.keys()) |k| {
            const rec = (try d.readOwned(k)) orelse continue;
            if (rec.canonical_missing) |m| try out.append(d.arena, .{ .key = k, .missing = m });
        }
        return out.items;
    }

    /// The symlink record for `live`, rolled back or not.
    pub fn readSymlinkRecord(d: *const Draft, live: []const u8) ?applied.SymlinkRecord {
        return generation.linkRecordOf(d.entry(live) orelse return null);
    }

    /// The record of the link mox last applied at `live`; a link rollback
    /// put back is not one it applied.
    pub fn readSymlink(d: *const Draft, live: []const u8) ?applied.SymlinkRecord {
        const r = d.readSymlinkRecord(live) orelse return null;
        return if (r.rolled_back) null else r;
    }

    /// The target of the symlink at `live` when mox planted it.
    pub fn plantedLink(d: *const Draft, live: []const u8) !?[]const u8 {
        return d.liveLinkOf(d.readSymlink(live) orelse return null, live);
    }

    /// The target of the symlink at `live` when it is one mox planted that
    /// rollback put back.
    pub fn rolledBackLink(d: *const Draft, live: []const u8) !?[]const u8 {
        const rec = d.readSymlinkRecord(live) orelse return null;
        if (!rec.rolled_back) return null;
        return d.liveLinkOf(rec, live);
    }

    /// The target of the symlink at `live` when `rec` matches it.
    fn liveLinkOf(d: *const Draft, rec: applied.SymlinkRecord, live: []const u8) !?[]const u8 {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().readLink(d.io, live, &buf) catch return null;
        if (!rec.matches(buf[0..n])) return null;
        return try d.arena.dupe(u8, buf[0..n]);
    }

    /// The link residue at `live`: a link mox cannot vouch no secret built
    /// may stand there (`generation.LinkResidue`).
    pub fn linkResidue(d: *const Draft, live: []const u8) ?generation.LinkResidue {
        return d.gen.link_residue.get(live);
    }

    /// Why a link at `live` is not vouched for as one no secret built, by
    /// the identity rule: every link record and link residue whose path
    /// names that link -- `live` itself, or a path whose identity, read
    /// without following a link, is the link's (another spelling on a
    /// case-insensitive volume, a symlinked parent, a hard link) -- judges
    /// it, and any that says a secret built it, or does not say, refuses to
    /// vouch; a path whose identity cannot be read names only itself. At
    /// one path a link record judges, else a link residue. By the hash
    /// rule, a link whose target hashes as that of a link record or residue
    /// marked secret, or of a link a retained snapshot keeps for that
    /// reason, is not vouched for either. Null when vouched for. Only link
    /// records, link residue and snapshots judge it, never a record of
    /// another kind, and never what the link points to.
    pub fn linkNotKept(d: *Draft, live: []const u8) !?generation.LinkReason {
        return d.linkNotKeptAs(live, null, false);
    }

    /// `linkNotKept`, with `live`'s own link record judged, when `composed`,
    /// a target that composes now, matches it, by that composition instead,
    /// `secret` when a secret built it: by the mark the next apply records.
    pub fn linkNotKeptAs(d: *Draft, live: []const u8, composed: ?[]const u8, secret: bool) !?generation.LinkReason {
        var why = reasonOf(d.notKeptAt(live), null);
        if (composed) |c| if (d.readSymlinkRecord(live)) |r| if (r.matches(c)) {
            why = if (secret) .{ .why = .secret } else null;
        };
        if (try d.secretTarget(live)) why = worse(why, .{ .why = .secret_target });
        const id = identity.of(d.io, live, .no_follow) orelse return why;
        for ([_][]const []const u8{ d.gen.paths.keys(), d.gen.link_residue.keys() }) |keys| for (keys) |k| {
            if (std.mem.eql(u8, k, live)) continue;
            if (d.readSymlinkRecord(k) == null and !d.gen.link_residue.contains(k)) continue;
            const kid = identity.of(d.io, k, .no_follow) orelse continue;
            if (std.meta.eql(kid, id)) why = worse(why, reasonOf(d.notKeptAt(k), k));
        };
        return why;
    }

    /// The hash rule for the link at `live`: whether its target hashes as
    /// that of another path's link record or residue marked secret, or of a
    /// link a retained snapshot keeps no target of for a secret.
    fn secretTarget(d: *Draft, live: []const u8) !bool {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = Io.Dir.cwd().readLink(d.io, live, &buf) catch return false;
        if (d.not_vouching == null) {
            const set = try d.arena.create(NotVouching);
            set.* = .empty;
            d.not_vouching = set;
            for (d.gen.paths.keys()) |k| try d.reindex(k, .record);
            for (d.gen.link_residue.keys()) |k| try d.reindex(k, .residue);
            for (d.gen.displaced.values()) |e| try d.indexSnapshot(e);
            for (d.unwritten) |u| for (u.gen.displaced.values()) |e| try d.indexSnapshot(e);
            for ((try d.generations()).gens) |g| for (g.gen.displaced.values()) |e| try d.indexSnapshot(e);
        }
        const at = d.not_vouching.?.get(applied.linkHash(buf[0..n])) orelse return false;
        for (at.items) |e| if (e.kind == .snapshot or !std.mem.eql(u8, e.key, live)) return true;
        return false;
    }

    /// The hash of the link record or the link residue at `key`, when it is
    /// marked secret.
    fn secretHashAt(d: *const Draft, key: []const u8, kind: NotVouchingKind) ?Hex {
        return switch (kind) {
            .record => blk: {
                const r = generation.linkRecordOf(d.gen.paths.get(key) orelse return null) orelse return null;
                break :blk if (r.mark() == .secret) r.sha256 else null;
            },
            .residue => blk: {
                const r = d.gen.link_residue.get(key) orelse return null;
                break :blk if (r.secret) r.sha256 else null;
            },
            .snapshot => null,
        };
    }

    /// Take what `key`'s link record or residue gives the hash rule out of
    /// `not_vouching`, before it changes.
    fn unindex(d: *Draft, key: []const u8, kind: NotVouchingKind) void {
        const set = d.not_vouching orelse return;
        const list = set.getPtr(d.secretHashAt(key, kind) orelse return) orelse return;
        for (list.items, 0..) |e, i| if (e.kind == kind and std.mem.eql(u8, e.key, key)) {
            _ = list.swapRemove(i);
            return;
        };
    }

    /// Put what `key`'s link record or residue gives the hash rule into
    /// `not_vouching`, once it has changed.
    fn reindex(d: *Draft, key: []const u8, kind: NotVouchingKind) !void {
        try d.indexHash(d.secretHashAt(key, kind) orelse return, key, kind);
    }

    /// Put the hash of `e`, a displaced link kept with no target for a
    /// secret, into `not_vouching`.
    fn indexSnapshot(d: *Draft, e: generation.Displaced) !void {
        if (e.type != .link or e.not_kept != .secret) return;
        try d.indexHash(e.sha256 orelse return, "", .snapshot);
    }

    fn indexHash(d: *Draft, hash: Hex, key: []const u8, kind: NotVouchingKind) !void {
        const set = d.not_vouching orelse return;
        const gop = try set.getOrPut(d.arena, hash);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(d.arena, .{ .key = key, .kind = kind });
    }

    /// What `live`'s own link record says, else its link residue.
    fn notKeptAt(d: *const Draft, live: []const u8) ?generation.NotKept {
        if (d.readSymlinkRecord(live)) |r| return notKeptOf(r.mark());
        const res = d.linkResidue(live) orelse return null;
        return if (res.secret) .secret else .unmarked_residue;
    }

    /// Every path whose records judge the file at `live` by the identity
    /// rule: `live`, then each recorded path, or one holding residue, whose
    /// identity read without following a link is that of the file at
    /// `live`, read following one when `follow`; a path whose identity
    /// cannot be read names only itself. Asked before the run changes any
    /// record: the identities of those paths are read once, on the first
    /// call.
    pub fn fileRecordPaths(d: *Draft, live: []const u8, follow: bool) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        try out.append(d.arena, live);
        const id = identity.of(d.io, live, if (follow) .follow else .no_follow) orelse return out.items;
        const index = try d.recordIndex();
        if (index.get(id)) |ks| for (ks.items) |k| if (!contains(out.items, k)) try out.append(d.arena, k);
        return out.items;
    }

    fn recordIndex(d: *Draft) !*const RecordIndex {
        if (d.record_index) |i| return i;
        const index = try d.arena.create(RecordIndex);
        index.* = .empty;
        for ([_][]const []const u8{ d.gen.paths.keys(), d.gen.residue.keys() }) |keys| for (keys) |k| {
            const id = identity.of(d.io, k, .no_follow) orelse continue;
            const gop = try index.getOrPut(d.arena, id);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(d.arena, k);
        };
        d.record_index = index;
        return index;
    }

    /// The provenance blob kept for `live`: its file record's, else residue.
    pub fn provenanceBlob(d: *const Draft, live: []const u8) ?Hex {
        if (d.fileRecord(live)) |f| if (f.provenance_blob) |h| return h;
        return d.gen.residue.get(live);
    }

    /// The provenance kept for `live`, or null when none or malformed.
    pub fn provenance(d: *const Draft, live: []const u8) !?prov_map.Map {
        const h = d.provenanceBlob(live) orelse return null;
        const bytes = (try blob.get(d.arena, d.io, d.store.blobs, h)) orelse return null;
        return prov_map.deserialize(d.arena, bytes) catch null;
    }

    /// Whether the provenance kept for `live`, its record's or residue,
    /// names a secret line. One that cannot be read may, so it does.
    pub fn provenanceNamesSecret(d: *const Draft, live: []const u8) !bool {
        if (d.provenanceBlob(live) == null) return false;
        const m = (try d.provenance(live)) orelse return true;
        if (prov_map.hasSecret(m.segments)) return true;
        if (m.secretOutline()) |o| for (o) |e| if (e == .shape) return true;
        return false;
    }

    /// Whether mox last wrote `live` with a secret: the provenance it kept
    /// names a secret line (a `.secret` segment, an outline with a shape),
    /// or the record was written for a secret.
    pub fn wroteSecret(d: *const Draft, live: []const u8) !bool {
        if (try d.provenanceNamesSecret(live)) return true;
        if (d.fileRecord(live)) |f| if (f.cache_blob == null) return true;
        if (d.ownedRec(live)) |o| if (o.secret) return true;
        return false;
    }

    /// How a copy of `content`, what `live` holds before this run replaces
    /// or removes it, is kept: as it is when mox wrote no secret into it,
    /// else masked to the text mox wrote that holds no secret
    /// (`prov_shapes.maskedCopy`); with no outline to tell its lines apart,
    /// or no line left, not at all.
    pub fn copyOf(d: *Draft, live: []const u8, content: []const u8) !Copy {
        if (!try d.wroteSecret(live)) return .{ .plain = content };
        const lines = (try @import("../diff/lines.zig").splitLines(d.arena, content)).len;
        if (lines == 0) return .{ .plain = content };
        const outline = if (try d.provenance(live)) |m| m.outline else null;
        const masked = try prov_shapes.maskedCopy(d.arena, outline orelse return .{ .none = @intCast(lines) }, content);
        if (masked.lines_not_kept == lines) return .{ .none = @intCast(lines) };
        const unedited = if (d.read(live)) |h| std.mem.eql(u8, &h, &applied.contentHashHex(content)) else false;
        return .{ .masked = .{ .masked = masked, .edited = !unedited } };
    }

    /// The generator at `gen_live`'s produced set.
    pub fn produced(d: *const Draft, gen_live: []const u8) []const []const u8 {
        const g = d.generator(gen_live) orelse return &.{};
        return g.produced;
    }

    pub fn generator(d: *const Draft, gen_live: []const u8) ?generation.GeneratorEntry {
        return d.gen.generators.get(gen_live);
    }

    /// Every produced file of every generator, whatever part.
    pub fn allLeaves(d: *const Draft) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (d.gen.generators.values()) |g| try out.appendSlice(d.arena, g.produced);
        return out.items;
    }

    pub fn expectsPrivate(d: *const Draft) bool {
        const f = d.gen.flags.get(&d.part) orelse return false;
        return f.expects_private;
    }

    /// True when an apply of this part has seen the tombstone `folded`.
    pub fn tombstoneSeen(d: *const Draft, folded: []const u8) bool {
        const f = d.gen.flags.get(&d.part) orelse return false;
        for (f.tombstones_seen) |t| if (std.mem.eql(u8, t, folded)) return true;
        return false;
    }

    // Changes.

    /// Claim the run's id and its journal, if not done yet.
    pub fn claim(d: *Draft) ![]const u8 {
        if (d.run_id) |i| return i;
        if (!d.writable) return error.ReadOnlyState;
        if (d.exhausted) return error.StateExhausted;
        try durable.makeDir(d.io, d.store.v2);
        const new_id = try claimId(d.arena, d.io, d.store, .journal);
        const path = try d.store.journalPath(d.arena, new_id);
        d.jnl = try journal.begin(d.arena, d.io, path, .{
            .holder = try lock.holderStamp(d.arena, d.io, lock.selfPid()),
            .base = d.base,
            .run_kind = d.run_kind,
            .undoes = d.undoes,
            .part = d.part,
            .part_info = d.part_info,
            .expects_private = d.note_private,
        });
        d.run_id = new_id;
        if (d.note_private) d.changed = true;
        return new_id;
    }

    fn log(d: *Draft, map: journal.MapName, key: []const u8, value: ?json.Value, sync: bool) !void {
        _ = try d.claim();
        try journal.append(d.arena, d.io, d.jnl.?, .{ .map = map, .key = key, .value = value }, sync);
        d.changed = true;
    }

    fn same(arena: std.mem.Allocator, a: json.Value, b: json.Value) bool {
        var x: Io.Writer.Allocating = .init(arena);
        var y: Io.Writer.Allocating = .init(arena);
        json.encode(&x.writer, a, .{ .sort_keys = true }) catch return false;
        json.encode(&y.writer, b, .{ .sort_keys = true }) catch return false;
        return std.mem.eql(u8, x.written(), y.written());
    }

    /// Record `e` at `key`, by the residue rule: a link record clears the
    /// link residue there, and so does a record of another kind where no
    /// symlink stands; one written through a symlink clears nothing, and
    /// turns a link record it replaces that does not vouch for its link
    /// into a link residue, since that link still stands.
    pub fn setPath(d: *Draft, key: []const u8, e: PathEntry) !void {
        if (e.kind == .link) {
            try d.clearLinkResidue(key);
        } else if (d.linkStands(key)) {
            if (d.gen.paths.get(key)) |old| if (residueOf(old)) |r| try d.setLinkResidue(key, r);
        } else try d.clearLinkResidue(key);
        const v = try generation.pathEntryValue(d.arena, e);
        if (d.gen.paths.get(key)) |old| if (same(d.arena, try generation.pathEntryValue(d.arena, old), v)) return;
        try d.log(.paths, key, v, false);
        d.unindex(key, .record);
        try d.gen.paths.put(d.arena, key, e);
        try d.reindex(key, .record);
    }

    fn deletePath(d: *Draft, key: []const u8) !void {
        return d.dropRecord(key, key);
    }

    /// Drop the record at `key`, by the residue rule: a link record that
    /// does not vouch for its link becomes a link residue at `twin`, the
    /// path the link stands at (`key`, or the path `key` is the same file
    /// as), while a symlink stands there.
    fn dropRecord(d: *Draft, key: []const u8, twin: []const u8) !void {
        const old = d.gen.paths.get(key) orelse return;
        if (residueOf(old)) |r| if (d.linkStands(twin)) try d.setLinkResidue(twin, r);
        try d.log(.paths, key, null, false);
        d.unindex(key, .record);
        _ = d.gen.paths.orderedRemove(key);
    }

    /// Whether a symlink stands at `live`, judged without following it.
    fn linkStands(d: *const Draft, live: []const u8) bool {
        const st = Io.Dir.cwd().statFile(d.io, live, .{ .follow_symlinks = false }) catch return false;
        return st.kind == .sym_link;
    }

    fn setResidue(d: *Draft, live: []const u8, h: Hex) !void {
        if (d.gen.residue.get(live)) |old| if (std.mem.eql(u8, &old, &h)) return;
        try d.log(.residue, live, .{ .string = try d.arena.dupe(u8, &h) }, false);
        try d.gen.residue.put(d.arena, live, h);
    }

    fn clearResidue(d: *Draft, live: []const u8) !void {
        if (!d.gen.residue.contains(live)) return;
        try d.log(.residue, live, null, false);
        _ = d.gen.residue.orderedRemove(live);
    }

    /// Note that a link at `live` is not vouched for, as `r` says.
    pub fn setLinkResidue(d: *Draft, live: []const u8, r: generation.LinkResidue) !void {
        return d.writeLinkResidue(live, r, false);
    }

    /// Before a link not vouched for is planted at `live`: drop the link
    /// record there and note the link residue `r` in its place, durably, so
    /// a run killed before the link's own record clears it leaves the link
    /// not vouched for, never vouched for by an earlier plain record. What
    /// it replaced is returned for `unnotePlanting`.
    pub fn notePlanting(d: *Draft, live: []const u8, r: generation.LinkResidue) !Planting {
        const before: Planting = .{ .record = if (d.readSymlinkRecord(live) != null) d.entry(live) else null, .residue = d.linkResidue(live) };
        if (before.record != null) {
            try d.log(.paths, live, null, false);
            d.unindex(live, .record);
            _ = d.gen.paths.orderedRemove(live);
        }
        try d.writeLinkResidue(live, r, true);
        return before;
    }

    /// Put back what `notePlanting` replaced at `live`, the link it noted
    /// having failed to stand: no link was planted, so nothing is left to
    /// judge.
    pub fn unnotePlanting(d: *Draft, live: []const u8, before: Planting) !void {
        if (before.residue) |r| try d.writeLinkResidue(live, r, false) else try d.clearLinkResidue(live);
        if (before.record) |e| {
            try d.log(.paths, live, try generation.pathEntryValue(d.arena, e), false);
            d.unindex(live, .record);
            try d.gen.paths.put(d.arena, live, e);
            try d.reindex(live, .record);
        }
    }

    /// Note an unmarked link residue at each path of `released`, the paths
    /// the attributes of the repo and the private layer tombstone, where a
    /// symlink stands with no link record and no link residue, unless the
    /// generation says that was done (`tombstones_seeded`), then say so: an
    /// earlier version's `mox remove` kept nothing else of a link it
    /// released. Held in the generation the run commits, if it commits one.
    pub fn seedTombstones(d: *Draft, released: []const []const u8) !void {
        if (d.gen.tombstones_seeded) return;
        for (released) |live| {
            if (d.readSymlinkRecord(live) != null or d.linkResidue(live) != null) continue;
            var buf: [std.fs.max_path_bytes]u8 = undefined;
            const n = Io.Dir.cwd().readLink(d.io, live, &buf) catch continue;
            try d.gen.link_residue.put(d.arena, live, .{ .sha256 = applied.linkHash(buf[0..n]) });
            try d.reindex(live, .residue);
        }
        d.gen.tombstones_seeded = true;
    }

    fn writeLinkResidue(d: *Draft, live: []const u8, r: generation.LinkResidue, sync: bool) !void {
        if (d.gen.link_residue.get(live)) |old| if (std.meta.eql(old, r)) return;
        try d.log(.link_residue, live, try generation.linkResidueValue(d.arena, r), sync);
        d.unindex(live, .residue);
        try d.gen.link_residue.put(d.arena, live, r);
        try d.reindex(live, .residue);
    }

    fn clearLinkResidue(d: *Draft, live: []const u8) !void {
        if (!d.gen.link_residue.contains(live)) return;
        try d.log(.link_residue, live, null, false);
        d.unindex(live, .residue);
        _ = d.gen.link_residue.orderedRemove(live);
    }

    fn setGenerator(d: *Draft, key: []const u8, g: generation.GeneratorEntry) !void {
        const v = try generation.generatorValue(d.arena, g);
        if (d.gen.generators.get(key)) |old| if (same(d.arena, try generation.generatorValue(d.arena, old), v)) return;
        try d.log(.generators, key, v, false);
        try d.gen.generators.put(d.arena, key, g);
    }

    fn deleteGenerator(d: *Draft, key: []const u8) !void {
        if (!d.gen.generators.contains(key)) return;
        try d.log(.generators, key, null, false);
        _ = d.gen.generators.orderedRemove(key);
    }

    fn setFlags(d: *Draft, f: generation.Flags) !void {
        const v = try generation.flagsValue(d.arena, f);
        if (d.gen.flags.get(&d.part)) |old| if (same(d.arena, try generation.flagsValue(d.arena, old), v)) return;
        const key = try d.arena.dupe(u8, &d.part);
        try d.log(.flags, key, v, false);
        try d.gen.flags.put(d.arena, key, f);
    }

    /// A file record's provenance moves to residue as the record goes.
    fn keepProvenance(d: *Draft, live: []const u8, f: ?generation.FileRec) !void {
        const rec = f orelse return;
        if (rec.provenance_blob) |h| try d.setResidue(live, h);
    }

    /// Record `content` as the bytes mox just wrote to `live`, from the
    /// source keyed `source_key`. The content cache is set apart.
    pub fn record(d: *Draft, live: []const u8, content: []const u8, source_key: ?[]const u8) !void {
        if (std.mem.indexOfScalar(u8, live, '\n') != null) return error.NewlineInLivePath;
        const keep_prov = if (d.fileRecord(live)) |f| f.provenance_blob else null;
        try d.setPath(live, .{
            .part = d.part,
            .source_key = source_key,
            .kind = .file,
            .file = .{ .sha256 = applied.contentHashHex(content), .provenance_blob = keep_prov },
        });
    }

    /// Keep the exact composed bytes mox wrote to `live` for commit's diff.
    pub fn recordContent(d: *Draft, live: []const u8, content: []const u8) !void {
        var e = d.entry(live) orelse return;
        if (e.kind != .file) return;
        e.file.?.cache_blob = try blob.put(d.arena, d.io, d.store.blobs, content);
        try d.setPath(live, e);
    }

    /// Keep `segments` as where each line of `content`, the bytes written
    /// to `live`, came from, with its outline when a segment is a secret.
    /// A provenance with no secret segment that would be longer than
    /// `max_provenance_bytes` is not kept: `live` then has none.
    pub fn persistProvenance(d: *Draft, live: []const u8, content: []const u8, segments: []const prov_map.Segment) !void {
        const bytes = (try d.serializeProvenance(live, content, segments)) orelse return d.forgetProvenance(live);
        try d.persistProvenanceBlob(live, try blob.put(d.arena, d.io, d.store.blobs, bytes));
    }

    fn serializeProvenance(d: *Draft, live: []const u8, content: []const u8, segments: []const prov_map.Segment) !?[]u8 {
        if (!prov_map.hasSecret(segments)) {
            const bytes = try prov_map.serialize(d.arena, live, segments, null);
            return if (bytes.len <= max_provenance_bytes) bytes else null;
        }
        const values = try (d.secrets orelse return error.SecretValuesUnknown).values(d.arena);
        return try boundedProvenance(d.arena, live, content, segments, try prov_shapes.outlineOf(d.arena, content, segments, values), max_provenance_bytes);
    }

    pub fn persistProvenanceBlob(d: *Draft, live: []const u8, h: Hex) !void {
        if (d.entry(live)) |found| if (found.kind == .file) {
            var e = found;
            e.file.?.provenance_blob = h;
            try d.setPath(live, e);
            try d.clearResidue(live);
            return;
        };
        try d.clearResidue(live);
        try d.setResidue(live, h);
    }

    /// Re-record the provenance and content cache of `live`'s file record.
    /// A secret-bearing composition keeps no cache.
    pub fn rebuildFile(d: *Draft, live: []const u8, content: []const u8, segments: []const prov_map.Segment, secret: bool) !void {
        var e = d.entry(live) orelse return;
        if (e.kind != .file) return;
        const bytes = try d.serializeProvenance(live, content, segments);
        e.file.?.cache_blob = if (secret) null else try blob.put(d.arena, d.io, d.store.blobs, content);
        e.file.?.provenance_blob = if (bytes) |b| try blob.put(d.arena, d.io, d.store.blobs, b) else null;
        try d.setPath(live, e);
        try d.clearResidue(live);
    }

    /// Forget every record, residue, generator and flag.
    pub fn forgetEverything(d: *Draft) !void {
        for (try d.arena.dupe([]const u8, d.gen.paths.keys())) |k| try d.deletePath(k);
        for (try d.arena.dupe([]const u8, d.gen.residue.keys())) |k| {
            try d.log(.residue, k, null, false);
            _ = d.gen.residue.orderedRemove(k);
        }
        for (try d.arena.dupe([]const u8, d.gen.link_residue.keys())) |k| try d.clearLinkResidue(k);
        for (try d.arena.dupe([]const u8, d.gen.generators.keys())) |k| try d.deleteGenerator(k);
        for (try d.arena.dupe([]const u8, d.gen.flags.keys())) |k| {
            try d.log(.flags, k, null, false);
            _ = d.gen.flags.orderedRemove(k);
        }
    }

    /// Commit a generation even when nothing changed: `doctor --fix` starting
    /// over from an empty state.
    pub fn forceCommit(d: *Draft) !void {
        _ = try d.claim();
        d.changed = true;
    }

    pub fn recordOwned(d: *Draft, live: []const u8, rec: applied.OwnedRecord, source_key: ?[]const u8) !void {
        try d.keepProvenance(live, d.fileRecord(live));
        var o: generation.OwnedRec = .{ .mode = rec.mode, .secret = rec.secret, .own_paths = rec.own_paths, .secret_paths = rec.secret_paths };
        if (rec.secret) {
            o.canonical_sha256 = rec.canonical_hash orelse return error.MissingCanonicalHash;
        } else {
            o.canonical_blob = try blob.put(d.arena, d.io, d.store.blobs, rec.canonical orelse return error.MissingCanonical);
        }
        try d.setPath(live, .{ .part = d.part, .source_key = source_key, .kind = .owned, .owned = o });
    }

    /// Record that mox planted, at `live`, a link to `target` from the
    /// source keyed `source_key`; `segments` are the target's provenance
    /// (`prov_map.linkTarget`), and a secret among them keeps the target out
    /// of the record.
    pub fn recordLink(d: *Draft, live: []const u8, target: []const u8, segments: []const prov_map.Segment, source_key: ?[]const u8) !void {
        return d.writeLink(live, newLinkRec(target, if (prov_map.hasSecret(segments)) .secret else .plain, false), d.part, source_key);
    }

    /// Record that rollback put back, at `live`, a link to `target` mox had
    /// planted, under the part its planting named, marked `mark`, keeping
    /// `source_key`, the key the path's record named before. Drift until
    /// applied again.
    pub fn recordRolledBackLink(d: *Draft, live: []const u8, target: []const u8, part: Hex, mark: applied.LinkMark, source_key: ?[]const u8) !void {
        return d.writeLink(live, newLinkRec(target, mark, true), part, source_key);
    }

    /// Mark the link record at `live` by `target`, a target that composes
    /// now with a secret when `secret`, when it matches the record, keeping
    /// all else the record holds; a record it does not match keeps its mark.
    pub fn remarkLink(d: *Draft, live: []const u8, target: []const u8, secret: bool) !void {
        var e = d.entry(live) orelse return;
        const rec = generation.linkRecordOf(e) orelse return;
        if (!rec.matches(target)) return;
        e.link = newLinkRec(target, if (secret) .secret else .plain, rec.rolled_back);
        try d.setPath(live, e);
    }

    /// Record `rec` at `live`, the link standing there; by the residue rule
    /// the link residue of every path that names the same link, and keeps
    /// that link's hash, goes too.
    fn writeLink(d: *Draft, live: []const u8, rec: generation.LinkRec, part: Hex, source_key: ?[]const u8) !void {
        if (std.mem.indexOfScalar(u8, live, '\n') != null) return error.NewlineInLivePath;
        try d.keepProvenance(live, d.fileRecord(live));
        try d.setPath(live, .{
            .part = part,
            .source_key = source_key,
            .kind = .link,
            .link = rec,
        });
        if (!d.linkStands(live)) return;
        const id = identity.of(d.io, live, .no_follow) orelse return;
        for (try d.arena.dupe([]const u8, d.gen.link_residue.keys())) |k| {
            if (!std.mem.eql(u8, &d.gen.link_residue.get(k).?.sha256, &rec.sha256)) continue;
            const kid = identity.of(d.io, k, .no_follow) orelse continue;
            if (std.meta.eql(kid, id)) try d.clearLinkResidue(k);
        }
    }

    /// Drop the record of `live`; its provenance moves to residue.
    pub fn forget(d: *Draft, live: []const u8) !void {
        return d.forgetAt(live, live);
    }

    /// `forget` for `live`, a path that is the same file as `twin` (a
    /// case-only rename on a case-insensitive volume, or a hard link): a link
    /// record's residue goes to `twin`, where the link stands.
    pub fn forgetSameFile(d: *Draft, live: []const u8, twin: []const u8) !void {
        return d.forgetAt(live, twin);
    }

    fn forgetAt(d: *Draft, live: []const u8, twin: []const u8) !void {
        if (d.entry(live) == null) return;
        try d.keepProvenance(live, d.fileRecord(live));
        try d.dropRecord(live, twin);
    }

    pub fn forgetSymlink(d: *Draft, live: []const u8) !void {
        return d.forgetKind(live, .link);
    }

    pub fn forgetOwned(d: *Draft, live: []const u8) !void {
        return d.forgetKind(live, .owned);
    }

    /// Drop the whole-file record of `live`; its provenance moves to residue.
    pub fn forgetWholeFile(d: *Draft, live: []const u8) !void {
        return d.forgetKind(live, .file);
    }

    /// Drop the record of `live` when it is of `kind`.
    fn forgetKind(d: *Draft, live: []const u8, kind: generation.RecordKind) !void {
        const e = d.entry(live) orelse return;
        if (e.kind == kind) try d.forget(live);
    }

    /// Stop managing `live`, whose live file stays: every record goes, and
    /// its provenance too unless it names a secret line, which stays as
    /// residue, since the file may still hold what mox wrote. A link record
    /// that does not vouch for the link standing there leaves a link residue
    /// (`dropRecord`), since the link may still be the one mox planted.
    pub fn release(d: *Draft, live: []const u8) !void {
        const keep = try d.provenanceNamesSecret(live);
        try d.forget(live);
        if (!keep) try d.forgetProvenance(live);
    }

    /// Forget the provenance of `live`, wherever it is kept.
    pub fn forgetProvenance(d: *Draft, live: []const u8) !void {
        try d.clearResidue(live);
        if (d.entry(live)) |found| if (found.kind == .file and found.file.?.provenance_blob != null) {
            var e = found;
            e.file.?.provenance_blob = null;
            try d.setPath(live, e);
        };
    }

    /// Record `leaves` as the generator at `gen_live`'s produced set.
    pub fn setProduced(d: *Draft, gen_live: []const u8, leaves: []const []const u8, source_key: ?[]const u8) !void {
        try d.setGenerator(gen_live, .{ .part = d.part, .source_key = source_key, .produced = leaves });
    }

    /// Drop the generator stored under `key`, its produced set and all.
    pub fn dropGenerator(d: *Draft, key: []const u8) !void {
        return d.deleteGenerator(key);
    }

    /// Drop the generator at `gen_live`.
    pub fn forgetGenerator(d: *Draft, gen_live: []const u8) !void {
        return d.deleteGenerator(gen_live);
    }

    /// Drop `leaf` from the produced set of the generator stored under
    /// `key`, and the generator when nothing is left in it.
    pub fn dropLeaf(d: *Draft, key: []const u8, leaf: []const u8) !void {
        var g = d.gen.generators.get(key) orelse return;
        var kept: std.ArrayList([]const u8) = .empty;
        for (g.produced) |l| if (!std.mem.eql(u8, l, leaf)) try kept.append(d.arena, l);
        if (kept.items.len == 0) return d.deleteGenerator(key);
        g.produced = kept.items;
        try d.setGenerator(key, g);
    }

    /// Note that an apply of this part has seen every tombstone in
    /// `released`.
    pub fn markTombstones(d: *Draft, released: []const []const u8, fold: *const fn (std.mem.Allocator, []const u8) anyerror![]const u8) !void {
        var f = d.gen.flags.get(&d.part) orelse generation.Flags{};
        var seen: std.ArrayList([]const u8) = .empty;
        try seen.appendSlice(d.arena, f.tombstones_seen);
        for (released) |p| {
            const folded = try fold(d.arena, p);
            if (!contains(seen.items, folded)) try seen.append(d.arena, folded);
        }
        std.mem.sort([]const u8, seen.items, {}, lessStr);
        f.tombstones_seen = seen.items;
        try d.setFlags(f);
    }

    /// Note that this part expects a private layer; recorded in the journal's
    /// header, which this claims.
    pub fn notePrivate(d: *Draft) !void {
        if (d.expectsPrivate()) return;
        d.note_private = true;
        var f = d.gen.flags.get(&d.part) orelse generation.Flags{};
        f.expects_private = true;
        if (d.jnl != null) return d.setFlags(f);
        try d.gen.flags.put(d.arena, try d.arena.dupe(u8, &d.part), f);
        _ = try d.claim();
    }

    /// Stop expecting a private layer for this part: true when there was an
    /// expectation.
    pub fn retirePrivate(d: *Draft) !bool {
        var f = d.gen.flags.get(&d.part) orelse return false;
        if (!f.expects_private) return false;
        f.expects_private = false;
        try d.setFlags(f);
        return true;
    }

    // Displaced content.

    /// Keep `entry_in` for `key` unless this run already kept one: the first
    /// entry of a key holds what was there before the run. A later save only
    /// moves an earlier entry of the same type into a tree saved later that
    /// encloses it, its members with it; any other later save is a no-op.
    fn setDisplaced(d: *Draft, key: []const u8, entry_in: generation.Displaced) !void {
        d.fresh_key = null;
        if (d.gen.displaced.get(key)) |old| {
            const r = entry_in.root orelse return;
            if (old.type != entry_in.type) return;
            var e = old;
            e.root = r;
            if (old.type == .dir and old.root == null) try d.rerootMembers(key, r);
            try d.log(.displaced, key, try generation.flatDisplacedValue(d.arena, e), true);
            try d.gen.displaced.put(d.arena, key, e);
            return;
        }
        try d.log(.displaced, key, try generation.flatDisplacedValue(d.arena, entry_in), true);
        try d.gen.displaced.put(d.arena, key, entry_in);
        try d.indexSnapshot(entry_in);
        d.fresh_key = key;
    }

    fn rerootMembers(d: *Draft, from: []const u8, to: ?[]const u8) !void {
        for (d.gen.displaced.keys(), d.gen.displaced.values()) |k, *m| {
            const r = m.root orelse continue;
            if (!std.mem.eql(u8, r, from)) continue;
            m.root = to;
            try d.log(.displaced, k, try generation.flatDisplacedValue(d.arena, m.*), true);
        }
    }

    fn displacedKey(d: *Draft, home: []const u8, live: []const u8) ![]const u8 {
        return (try source_path.liveKeyUnderHome(d.arena, home, live)) orelse error.LiveFileOutsideHome;
    }

    /// Keep `content`, what the whole file at `live` holds now, before the
    /// run replaces or removes it with `next`, as `copyOf` keeps it.
    pub fn keepPrior(d: *Draft, home: []const u8, live: []const u8, content: []const u8, next: Next) !void {
        return d.keepCopy(home, live, try d.copyOf(live, content), next);
    }

    /// Keep `copy` of the file at `live`, noting what it leaves out.
    pub fn keepCopy(d: *Draft, home: []const u8, live: []const u8, copy: Copy, next: Next) !void {
        const key = try d.displacedKey(home, live);
        const st = try Io.Dir.cwd().statFile(d.io, live, .{});
        try d.setDisplaced(key, try d.copyEntry(copy, write_mod.modeOf(st.permissions), null));
        if (d.fresh_key != null) try d.noteDropped(live, copy, next);
    }

    /// Whether rollback can fill `m`'s slots from what `next` leaves at the
    /// path.
    fn fillOf(d: *Draft, live: []const u8, m: prov_shapes.Masked, next: Next) !Dropped.Fill {
        return switch (next) {
            .gone => .gone,
            .link => .link,
            .unrecorded => .unrecorded,
            .unknown => .unknown,
            .file => |f| blk: {
                // The outline the record will keep, size cap included.
                const bytes = (try d.serializeProvenance(live, f.bytes, f.segments)) orelse break :blk .no;
                const m2 = prov_map.deserialize(d.arena, bytes) catch break :blk .no;
                const outline = m2.outline orelse break :blk .no;
                break :blk if (try prov_shapes.fillCopy(d.arena, m.bytes, m.slots, outline, f.bytes) != null) .yes else .no;
            },
        };
    }

    fn copyEntry(d: *Draft, copy: Copy, mode: u32, root: ?[]const u8) !generation.Displaced {
        return switch (copy) {
            .plain => |bytes| .{ .type = .file, .blob = try blob.put(d.arena, d.io, d.store.blobs, bytes), .mode = mode, .root = root },
            .masked => |k| .{ .type = .file, .blob = try blob.put(d.arena, d.io, d.store.blobs, k.masked.bytes), .slots = k.masked.slots, .lines_not_kept = @intCast(k.masked.lines_not_kept), .mode = mode, .root = root },
            .none => .{ .type = .file, .not_kept = .secret, .mode = mode, .root = root },
        };
    }

    /// What `copy` of `live` leaves out: its lines not kept, and its masked
    /// slots for a file the user edited, whose slots may hold a value the
    /// user typed, or one rollback may not fill from what `next` leaves; null
    /// when nothing.
    pub fn droppedOf(d: *Draft, live: []const u8, copy: Copy, next: Next) !?Dropped {
        const x: Dropped = switch (copy) {
            .plain => return null,
            .masked => |k| blk: {
                const fill: Dropped.Fill = if (k.masked.slots.len == 0) .yes else try d.fillOf(live, k.masked, next);
                break :blk .{ .live = live, .lines = k.masked.lines_not_kept, .slots = if (k.edited or fill != .yes) k.masked.slots.len else 0, .fill = fill };
            },
            .none => |n| .{ .live = live, .lines = n, .slots = 0, .fill = .no },
        };
        return if (x.lines == 0 and x.slots == 0) null else x;
    }

    fn noteDropped(d: *Draft, live: []const u8, copy: Copy, next: Next) !void {
        const x = (try d.droppedOf(live, copy, next)) orelse return;
        for (d.dropped.items) |*y| if (std.mem.eql(u8, y.live, live)) {
            y.* = x;
            y.live = live;
            return;
        };
        var kept = x;
        kept.live = try d.arena.dupe(u8, live);
        try d.dropped.append(d.arena, kept);
    }

    /// Keep `content`, what `live` holds now, before the run replaces it.
    pub fn save(d: *Draft, home: []const u8, live: []const u8, content: []const u8) !void {
        const key = try d.displacedKey(home, live);
        const st = try Io.Dir.cwd().statFile(d.io, live, .{});
        const h = try blob.put(d.arena, d.io, d.store.blobs, content);
        try d.setDisplaced(key, .{ .type = .file, .blob = h, .mode = write_mod.modeOf(st.permissions) });
    }

    /// `save` for `content`, a partially owned file's copy masked at its
    /// owned secret paths when `masked`.
    pub fn saveOwned(d: *Draft, home: []const u8, live: []const u8, content: []const u8, masked: bool) !void {
        const key = try d.displacedKey(home, live);
        const st = try Io.Dir.cwd().statFile(d.io, live, .{});
        const h = try blob.put(d.arena, d.io, d.store.blobs, content);
        try d.setDisplaced(key, .{ .type = .file, .blob = h, .masked = if (masked) .owned else null, .mode = write_mod.modeOf(st.permissions) });
    }

    /// `save` for `content` with the mode a re-patch keeps.
    pub fn saveWithMode(d: *Draft, home: []const u8, live: []const u8, content: []const u8, mode: u32) !void {
        const key = try d.displacedKey(home, live);
        const h = try blob.put(d.arena, d.io, d.store.blobs, content);
        try d.setDisplaced(key, .{ .type = .file, .blob = h, .mode = mode });
    }

    /// How a copy of the symlink at `live`, a link to `target`, is kept:
    /// with its target when vouched for as one no secret built
    /// (`linkNotKept`), else by its hash alone.
    fn linkCopyOf(d: *Draft, live: []const u8, target: []const u8) !LinkCopy {
        return .{ .target = target, .not_kept = try d.linkNotKept(live) };
    }

    /// Keep the symlink at `live`, a link to `target`, before the run
    /// replaces or removes it, as `linkCopyOf` keeps it, noting what it
    /// leaves out, and that it is the link mox planted when its link record
    /// matches it.
    pub fn keepLink(d: *Draft, home: []const u8, live: []const u8, target: []const u8) !void {
        const copy = try d.linkCopyOf(live, target);
        const key = try d.displacedKey(home, live);
        var e = linkEntry(copy, null);
        if (d.readSymlinkRecord(live)) |rec| if (rec.matches(copy.target)) {
            e.planted = .{ .live = live, .part = rec.part, .sha256 = e.sha256, .target = e.target };
        };
        try d.setDisplaced(key, e);
        if (d.fresh_key != null) try d.noteLinkDropped(live, copy);
    }

    fn noteLinkDropped(d: *Draft, live: []const u8, copy: LinkCopy) !void {
        const why = copy.not_kept orelse return;
        for (d.dropped.items) |*y| if (std.mem.eql(u8, y.live, live)) {
            y.* = .{ .live = y.live, .lines = 0, .slots = 0, .link = why };
            return;
        };
        try d.dropped.append(d.arena, .{ .live = try d.arena.dupe(u8, live), .lines = 0, .slots = 0, .link = why });
    }

    /// Keep a captured directory tree: its root `dir_live`, and every member
    /// by its full key, each file as `keepPrior` keeps it.
    pub fn saveTree(d: *Draft, home: []const u8, dir_live: []const u8, captured: Captured) !void {
        const root_key = try d.displacedKey(home, dir_live);
        // A tree whose root this run already kept as something other than a
        // directory keeps its members on their own.
        const root: ?[]const u8 = if (d.gen.displaced.get(root_key)) |e| (if (e.type == .dir) root_key else null) else root_key;
        for (captured.dirs) |c| {
            const key = try d.displacedKey(home, c.live);
            try d.setDisplaced(key, .{ .type = .dir, .mode = c.mode, .root = if (std.mem.eql(u8, key, root_key)) null else root });
        }
        for (captured.files) |c| {
            const key = try d.displacedKey(home, c.live);
            const copy = try d.copyOf(c.live, c.content);
            try d.setDisplaced(key, try d.copyEntry(copy, c.mode, root));
            if (d.fresh_key != null) try d.noteDropped(c.live, copy, .gone);
        }
        for (captured.symlinks) |c| {
            const key = try d.displacedKey(home, c.live);
            const copy = try d.linkCopyOf(c.live, c.target);
            try d.setDisplaced(key, linkEntry(copy, root));
            if (d.fresh_key != null) try d.noteLinkDropped(c.live, copy);
        }
    }

    /// Keep `bytes` as a blob, returning its name.
    pub fn putBlob(d: *const Draft, bytes: []const u8) !Hex {
        return blob.put(d.arena, d.io, d.store.blobs, bytes);
    }

    /// Every generation under `gen/`, oldest first, and every one that
    /// cannot be read.
    pub fn generations(d: *const Draft) !@import("retention.zig").Inventory {
        return @import("retention.zig").inventory(d.arena, d.io, d.store);
    }

    /// Where files that could not be recovered or read are kept.
    pub fn quarantineDir(d: *const Draft) []const u8 {
        return d.store.quarantine;
    }

    /// Where generation `gen_id` is kept.
    pub fn generationPath(d: *const Draft, gen_id: []const u8) ![]const u8 {
        return d.store.genPath(d.arena, gen_id);
    }

    /// Move generation `gen_id`, one that cannot be read, into quarantine;
    /// returns where it went.
    pub fn quarantineGeneration(d: *const Draft, gen_id: []const u8) ![]const u8 {
        const recovery = @import("recovery.zig");
        var r: recovery.Report = .{};
        const excl = try lock.waitExclusive(d.io, d.store.readers, d.store.v2, d.wait);
        defer if (excl) |x| x.release();
        try recovery.quarantine(d.arena, d.io, d.store, try d.store.genPath(d.arena, gen_id), &r);
        return r.quarantined.items[0];
    }

    /// What a commit's cleanup would delete now, pruning past `keep`.
    pub fn leftover(d: *const Draft) !@import("retention.zig").Leftover {
        return @import("retention.zig").leftover(d.arena, d.io, d.store);
    }

    /// Every file in quarantine, oldest name first, with what a quarantined
    /// journal, this version's or an earlier one's, displaced.
    pub fn quarantined(d: *const Draft) ![]const Quarantined {
        var out: std.ArrayList(Quarantined) = .empty;
        for (try @import("../source/dirent.zig").sortedPath(d.arena, d.io, d.store.quarantine, .{ .iterate = true })) |e| {
            const path = try std.fs.path.join(d.arena, &.{ d.store.quarantine, e.name });
            var entries: std.ArrayList(QuarantinedEntry) = .empty;
            if (journal.named(e.name) != null) parsed: {
                const bytes = Io.Dir.cwd().readFileAlloc(d.io, path, d.arena, .limited(256 * 1024 * 1024)) catch break :parsed;
                const j = (try journal.parse(d.arena, bytes)) orelse break :parsed;
                for (j.ops) |op| {
                    if (op.map != .displaced) continue;
                    const v = op.value orelse continue;
                    const x = generation.parseFlatDisplaced(d.arena, v) catch continue;
                    try entries.append(d.arena, .{ .key = op.key, .type = x.type, .entry = x, .where = switch (x.type) {
                        .file => if (x.not_kept != null) "not kept: every line may hold a secret mox wrote" else try blob.pathOf(d.arena, d.store.blobs, x.blob orelse continue),
                        .link, .dir => "",
                    } });
                }
            }
            try out.append(d.arena, .{ .path = path, .displaced = entries.items });
        }
        return out.items;
    }

    /// Strip every retained generation down to its displaced history, then
    /// collect the blobs only the records named.
    pub fn stripHistory(d: *const Draft) !void {
        return @import("retention.zig").stripRecords(d.arena, d.io, d.store, d.wait);
    }

    pub fn readBlob(d: *const Draft, h: Hex) !?[]const u8 {
        return blob.get(d.arena, d.io, d.store.blobs, h);
    }

    pub fn blobPath(d: *const Draft, h: Hex) ![]const u8 {
        return blob.pathOf(d.arena, d.store.blobs, h);
    }

    /// Every generation that displaced something, oldest first, the ones
    /// recovery folded in memory included.
    pub fn listed(d: *const Draft) ![]const @import("retention.zig").Listed {
        const retention = @import("retention.zig");
        const inv = try retention.inventory(d.arena, d.io, d.store);
        var out: std.ArrayList(retention.Listed) = .empty;
        for (inv.gens) |l| if (l.gen.displaced.count() > 0) try out.append(d.arena, l);
        for (d.unwritten) |u| if (u.gen.displaced.count() > 0) try out.append(d.arena, .{ .id = u.gen.id, .gen = u.gen });
        std.mem.sort(retention.Listed, out.items, {}, struct {
            fn lt(_: void, a: retention.Listed, b: retention.Listed) bool {
                return id_mod.older({}, a.id, b.id);
            }
        }.lt);
        return out.items;
    }

    /// Where generation `gen_id` keeps what it displaced: the generation, or
    /// for one recovery folded in memory only, the journal it folded.
    pub fn keptIn(d: *const Draft, gen_id: []const u8) KeptIn {
        for (d.unwritten) |u| if (std.mem.eql(u8, u.gen.id, gen_id)) return .{ .journal = u.journal };
        return .{ .generation = gen_id };
    }

    /// Generation `gen_id`, when it displaced something.
    pub fn displacedOf(d: *const Draft, gen_id: []const u8) !?Generation {
        for (d.unwritten) |u| if (std.mem.eql(u8, u.gen.id, gen_id)) return if (u.gen.displaced.count() > 0) u.gen else null;
        const g = (try @import("recovery.zig").readGeneration(d.arena, d.io, d.store, gen_id, null)) orelse return null;
        return if (g.displaced.count() > 0) g else null;
    }

    pub fn hasDisplaced(d: *const Draft) bool {
        return d.gen.displaced.count() > 0;
    }
};

/// How a copy of a file's prior content is kept: byte for byte, masked, or
/// not at all, `none` naming its line count.
pub const Copy = union(enum) {
    plain: []const u8,
    /// `edited`: the content is not what mox last wrote.
    masked: struct { masked: prov_shapes.Masked, edited: bool },
    none: u32,
};

/// What a copy of `live` left out: `lines` lines, and the values in
/// `slots` secret slots, and whether rollback can fill its slots; for a
/// link, why it kept no target.
pub const Dropped = struct {
    live: []const u8,
    lines: usize,
    slots: usize,
    fill: Fill = .yes,
    link: ?generation.LinkReason = null,

    pub const Fill = enum {
        /// From what the run leaves at the path.
        yes,
        /// Not from what the run leaves there.
        no,
        /// No file is left there.
        gone,
        /// A symlink is left there.
        link,
        /// mox keeps no outline of what is left there.
        unrecorded,
        /// Only from a file that holds the same secret lines.
        unknown,
    };
};

/// What a run leaves at a path whose prior content it keeps: nothing, a
/// symlink, a file it writes, one it keeps no outline of, or content it does
/// not know the secrets of.
pub const Next = union(enum) {
    gone,
    link,
    file: struct { bytes: []const u8, segments: []const prov_map.Segment },
    unrecorded,
    unknown,
};

pub const MissingCanonical = struct { key: []const u8, missing: applied.CanonicalMissing };

/// A copy of a symlink to `target`: kept with its target, or by its hash
/// alone for the reason `not_kept` gives.
const LinkCopy = struct { target: []const u8, not_kept: ?generation.LinkReason };

/// The displaced entry that keeps `copy`, in the tree `root` when set.
fn linkEntry(copy: LinkCopy, root: ?[]const u8) generation.Displaced {
    return .{
        .type = .link,
        .sha256 = applied.linkHash(copy.target),
        .target = if (copy.not_kept == null) copy.target else null,
        .not_kept = if (copy.not_kept) |r| r.why else null,
        .not_kept_at = if (copy.not_kept) |r| r.at else null,
        .root = root,
    };
}

fn newLinkRec(target: []const u8, mark: applied.LinkMark, rolled_back: bool) generation.LinkRec {
    return .{
        .sha256 = applied.linkHash(target),
        .target = if (mark == .plain) target else null,
        .secret = mark == .secret,
        .rolled_back = rolled_back,
    };
}

/// The link residue the record `e` leaves where its link still stands:
/// none unless it is a link record that does not vouch for its link.
fn residueOf(e: PathEntry) ?generation.LinkResidue {
    const r = generation.linkRecordOf(e) orelse return null;
    return switch (r.mark()) {
        .plain => null,
        .secret => .{ .sha256 = r.sha256, .secret = true },
        .unmarked => .{ .sha256 = r.sha256 },
    };
}

/// What `notePlanting` replaced at a path: its link record and link
/// residue.
pub const Planting = struct { record: ?PathEntry, residue: ?generation.LinkResidue };

/// The recorded paths, and those holding residue, by identity.
const RecordIndex = std.AutoHashMapUnmanaged(identity.Identity, std.ArrayList([]const u8));

/// Each path whose link record or link residue is marked secret, and each
/// snapshot keeping a link with no target for a secret, by the hash of the
/// link's target.
const NotVouching = std.AutoHashMapUnmanaged(Hex, std.ArrayList(struct { key: []const u8, kind: NotVouchingKind }));
const NotVouchingKind = enum { record, residue, snapshot };

/// The stronger of two refusals to vouch, by `NotKept`'s order; `a` when
/// they are as strong.
fn worse(a: ?generation.LinkReason, b: ?generation.LinkReason) ?generation.LinkReason {
    const x = a orelse return b;
    const y = b orelse return a;
    return if (@backingInt(y.why) < @backingInt(x.why)) y else x;
}

fn reasonOf(why: ?generation.NotKept, at: ?[]const u8) ?generation.LinkReason {
    return .{ .why = why orelse return null, .at = at };
}

fn notKeptOf(mark: applied.LinkMark) ?generation.NotKept {
    return switch (mark) {
        .plain => null,
        .secret => .secret,
        .unmarked => .unmarked,
    };
}

/// Where a generation keeps what it displaced, as mox names it.
pub const KeptIn = union(enum) {
    generation: []const u8,
    journal: []const u8,

    pub fn format(k: KeptIn, w: *Io.Writer) Io.Writer.Error!void {
        switch (k) {
            .generation => |id| try w.print("generation {s}", .{id}),
            .journal => |p| try w.print("journal {s}", .{p}),
        }
    }
};

/// A file in quarantine, and for a journal what it displaced: each entry,
/// and a file's blob path.
pub const Quarantined = struct { path: []const u8, displaced: []const QuarantinedEntry };
pub const QuarantinedEntry = struct { key: []const u8, type: generation.EntryType, entry: generation.Displaced, where: []const u8 };

/// A writable draft over an empty store at `state_dir`, for unit tests.
pub fn testDraft(arena: std.mem.Allocator, io: Io, state_dir: []const u8) !*Draft {
    const d = try arena.create(Draft);
    const part = applied.contentHashHex("test-part");
    d.* = .{
        .arena = arena,
        .io = io,
        .store = try Store.init(arena, state_dir),
        .writable = true,
        .gen = .{ .id = "", .kind = .apply, .run_kind = .apply },
        .base = "",
        .loaded = null,
        .run_kind = .apply,
        .part = part,
        .part_info = .{ .repo = "/repo", .home = "/home" },
    };
    return d;
}

/// A directory tree captured whole, before it is removed.
pub const Captured = struct {
    files: []const TreeFile,
    symlinks: []const TreeLink,
    dirs: []const TreeDir,
};

pub const TreeFile = struct { live: []const u8, content: []const u8, mode: u32 };
pub const TreeLink = struct { live: []const u8, target: []const u8 };
pub const TreeDir = struct { live: []const u8, mode: u32 };

fn contains(items: []const []const u8, s: []const u8) bool {
    for (items) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const testing = std.testing;

fn testStore(a: std.mem.Allocator, io: Io, tmp: *testing.TmpDir) !*Draft {
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    return testDraft(a, io, try std.fs.path.join(a, &.{ root, "state" }));
}

fn ownedRecord(canonical: []const u8) applied.OwnedRecord {
    return .{ .mode = .own, .canonical = canonical, .canonical_hash = null, .secret = false, .own_paths = &.{}, .secret_paths = &.{}, .live_path = "" };
}

test "draft: a kind change in every direction leaves one kind, and forgetting another kind leaves it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const P = "/h/p";
    const writes = [_]generation.RecordKind{ .file, .owned, .link, .file, .link, .owned, .file };
    for (writes) |k| {
        switch (k) {
            .file => try d.record(P, "x\n", "src/p"),
            .owned => try d.recordOwned(P, ownedRecord("{}"), "src/p"),
            .link => try d.recordLink(P, "/t", &.{}, "src/p"),
        }
        const e = d.entry(P).?;
        try testing.expectEqual(k, e.kind);
        try testing.expectEqual(k == .file, e.file != null);
        try testing.expectEqual(k == .owned, e.owned != null);
        try testing.expectEqual(k == .link, e.link != null);
    }
    try d.forgetSymlink(P);
    try d.forgetOwned(P);
    try testing.expectEqual(generation.RecordKind.file, d.entry(P).?.kind);
    try d.forgetWholeFile(P);
    try testing.expect(d.entry(P) == null);
}

test "draft: provenance outlives its record in residue, and forgetting provenance clears both places" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const P = "/h/p";
    const prov = try blob.put(a, io, d.store.blobs, "{}");

    try d.persistProvenanceBlob(P, prov);
    try testing.expectEqual(prov, d.gen.residue.get(P).?);
    try d.record(P, "x\n", null);
    try testing.expect(d.entry(P).?.file.?.provenance_blob == null);
    try testing.expectEqual(prov, d.provenanceBlob(P).?);
    try d.persistProvenanceBlob(P, prov);
    try testing.expect(!d.gen.residue.contains(P));
    try d.record(P, "y\n", null);
    try testing.expectEqual(prov, d.entry(P).?.file.?.provenance_blob.?);
    for ([_]enum { forget, whole, owned, link }{ .forget, .whole, .owned, .link }) |how| {
        try d.record(P, "y\n", null);
        try d.persistProvenanceBlob(P, prov);
        switch (how) {
            .forget => try d.forget(P),
            .whole => try d.forgetWholeFile(P),
            .owned => try d.recordOwned(P, ownedRecord("{}"), null),
            .link => try d.recordLink(P, "/t", &.{}, null),
        }
        try testing.expectEqual(prov, d.gen.residue.get(P).?);
        try testing.expectEqual(prov, d.provenanceBlob(P).?);
        try d.forget(P);
    }
    try d.record(P, "y\n", null);
    try d.persistProvenanceBlob(P, prov);
    try d.forgetProvenance(P);
    try testing.expect(d.provenanceBlob(P) == null);
    try d.forget(P);
    try testing.expect(d.provenanceBlob(P) == null);
}

test "draft: a provenance rebuild updates a file record in place, and leaves a record of another kind as it is" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    try d.record("/h/f", "x\n", null);
    try d.rebuildFile("/h/f", "x\n", &.{}, false);
    const f = d.entry("/h/f").?.file.?;
    try testing.expect(f.cache_blob != null and f.provenance_blob != null);
    try testing.expect(!d.gen.residue.contains("/h/f"));
    try d.rebuildFile("/h/f", "x\n", &.{}, true);
    try testing.expect(d.entry("/h/f").?.file.?.cache_blob == null);

    try d.recordLink("/h/l", "/t", &.{}, null);
    try d.rebuildFile("/h/l", "x\n", &.{}, false);
    const e = d.entry("/h/l").?;
    try testing.expect(e.kind == .link and e.file == null);
    try testing.expect(!d.gen.residue.contains("/h/l"));
}

test "draft: a record write with a composed file sets source_key, and a rolled-back link keeps it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    try d.record("/h/f", "x\n", "src/f");
    try testing.expectEqualStrings("src/f", d.entry("/h/f").?.source_key.?);
    try d.recordOwned("/h/o", ownedRecord("{}"), "src/o");
    try testing.expectEqualStrings("src/o", d.entry("/h/o").?.source_key.?);
    try d.setProduced("/h/g", &.{"/h/g/a"}, "src/g");
    try testing.expectEqualStrings("src/g", d.generator("/h/g").?.source_key.?);
    try d.recordLink("/h/l", "/t", &.{}, "src/l");
    const other = applied.contentHashHex("other part");
    try d.recordRolledBackLink("/h/l", "/t", other, .plain, d.entry("/h/l").?.source_key);
    const e = d.entry("/h/l").?;
    try testing.expectEqualStrings("src/l", e.source_key.?);
    try testing.expect(e.link.?.rolled_back and std.mem.eql(u8, &e.part, &other));
    try testing.expect(d.readSymlink("/h/l") == null);
}

const secret_seg = [_]prov_map.Segment{.{ .out_start = 0, .out_len = 1, .origin = .secret }};

test "draft: a link record keeps its target only when no secret built it, and is compared by hash" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    try d.recordLink("/h/p", "/plain", &.{}, null);
    try d.recordLink("/h/s", "/SECRET-1", &secret_seg, null);
    const p = d.readSymlink("/h/p").?;
    try testing.expect(p.mark() == .plain and p.matches("/plain") and !p.matches("/other"));
    try testing.expectEqualStrings("/plain", p.target.?);
    const sr = d.readSymlink("/h/s").?;
    try testing.expect(sr.mark() == .secret and sr.target == null and sr.matches("/SECRET-1"));
    try testing.expect((try d.linkNotKept("/h/p")) == null);
    try testing.expect((try d.linkNotKept("/h/s")).?.why == .secret);
    try testing.expect((try d.linkNotKept("/h/none")) == null);
    var g = d.gen;
    g.id = "20260101T000000Z";
    try testing.expect(std.mem.indexOf(u8, try generation.serialize(a, g), "SECRET") == null);
}

test "draft: re-marking takes the composition's mark only for a record it matches, keeping rolled_back" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const part = applied.contentHashHex("other part");
    try d.setPath("/h/u", .{ .part = part, .source_key = "src/u", .kind = .link, .link = .{ .sha256 = applied.linkHash("/t"), .rolled_back = true } });
    try d.remarkLink("/h/u", "/other", false);
    try testing.expect(d.readSymlinkRecord("/h/u").?.mark() == .unmarked);
    try testing.expect((try d.linkNotKept("/h/u")).?.why == .unmarked);
    try testing.expect((try d.linkNotKeptAs("/h/u", "/t", false)) == null);
    try testing.expect((try d.linkNotKeptAs("/h/u", "/t", true)).?.why == .secret);
    try testing.expect((try d.linkNotKeptAs("/h/u", "/other", false)).?.why == .unmarked);
    try d.remarkLink("/h/u", "/t", false);
    const r = d.readSymlinkRecord("/h/u").?;
    try testing.expect(r.mark() == .plain and r.rolled_back);
    try testing.expectEqualSlices(u8, &part, &r.part);
    try testing.expectEqualStrings("src/u", d.entry("/h/u").?.source_key.?);
    try d.remarkLink("/h/u", "/t", true);
    try testing.expect(d.readSymlinkRecord("/h/u").?.mark() == .secret);
}

test "draft: the hash rule follows a secret link record and residue as they change within a run" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.symLink(io, "/SECRET-T", "s", .{});
    try tmp.dir.symLink(io, "/SECRET-T", "copy", .{});
    const s = try std.fs.path.join(a, &.{ root, "s" });
    const copy = try std.fs.path.join(a, &.{ root, "copy" });
    try testing.expect((try d.linkNotKept(copy)) == null);
    try d.recordLink(s, "/SECRET-T", &secret_seg, null);
    try testing.expect((try d.linkNotKept(copy)).?.why == .secret_target);
    try d.release(s);
    try testing.expect(d.linkResidue(s).?.secret);
    try testing.expect((try d.linkNotKept(copy)).?.why == .secret_target);
    try d.recordLink(s, "/SECRET-T", &.{}, null);
    try testing.expect((try d.linkNotKept(copy)) == null);
}

test "draft: fileRecordPaths names a path whose identity cannot be read only as itself" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "locked");
    try tmp.dir.writeFile(io, .{ .sub_path = "locked/f", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "g", .data = "y" });
    const f = try std.fs.path.join(a, &.{ root, "locked", "f" });
    const g = try std.fs.path.join(a, &.{ root, "g" });
    try d.record(f, "x", null);
    try d.record(g, "y", null);
    const locked = try std.fs.path.joinZ(a, &.{ root, "locked" });
    _ = std.c.chmod(locked.ptr, 0o000);
    defer _ = std.c.chmod(locked.ptr, 0o755);
    for ([_][]const u8{ f, g }) |live| {
        const paths = try d.fileRecordPaths(live, false);
        try testing.expectEqual(@as(usize, 1), paths.len);
        try testing.expectEqualStrings(live, paths[0]);
    }
}

test "draft: the residue rule: a link record not vouching for its link becomes a link residue where the link stands, which only a link record, or another kind's record where no link stands, clears" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const at = struct {
        fn f(a_: std.mem.Allocator, r: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(a_, &.{ r, name });
        }
    }.f;
    const p = try at(a, root, "p");
    const s = try at(a, root, "s");
    const u = try at(a, root, "u");
    const gone = try at(a, root, "gone");
    for ([_][]const u8{ "p", "s", "u" }) |n| try tmp.dir.symLink(io, "/t", n, .{});

    // A plain record leaves nothing; a secret or unmarked one leaves a
    // residue where its link stands, and none where it does not.
    try d.recordLink(p, "/plain", &.{}, null);
    try d.release(p);
    try testing.expect(d.linkResidue(p) == null);
    try d.recordLink(s, "/SECRET-1", &secret_seg, null);
    try d.release(s);
    try testing.expect(d.entry(s) == null);
    try testing.expect(d.linkResidue(s).?.secret);
    try testing.expect((try d.linkNotKept(s)).?.why == .secret);
    try d.setPath(u, .{ .part = d.part, .kind = .link, .link = .{ .sha256 = applied.linkHash("/t") } });
    try d.forget(u);
    try testing.expect(!d.linkResidue(u).?.secret);
    try testing.expect((try d.linkNotKept(u)).?.why == .unmarked_residue);
    try d.recordLink(gone, "/SECRET-2", &secret_seg, null);
    try d.release(gone);
    try testing.expect(d.linkResidue(gone) == null);

    // A record of another kind written through the link keeps the residue,
    // and turns a link record it replaces into one.
    try d.recordOwned(s, ownedRecord("{}"), null);
    try testing.expect(d.linkResidue(s).?.secret);
    try d.recordLink(p, "/SECRET-3", &secret_seg, null);
    try d.recordOwned(p, ownedRecord("{}"), null);
    try testing.expect(d.linkResidue(p).?.secret);
    // One written where no link stands clears it, and so does a link
    // record.
    try tmp.dir.deleteFile(io, "s");
    try d.record(s, "now a file\n", null);
    try testing.expect(d.linkResidue(s) == null);
    try d.recordLink(u, "/t", &.{}, null);
    try testing.expect(d.linkResidue(u) == null);

    // A record of the same file under another spelling leaves its residue
    // where the link stands.
    const twin = try at(a, root, "twin");
    const q = try at(a, root, "q");
    try tmp.dir.symLink(io, "/t", "q", .{});
    try d.recordLink(twin, "/SECRET-4", &secret_seg, null);
    try d.forgetSameFile(twin, q);
    try testing.expect(d.linkResidue(twin) == null);
    try testing.expect(d.linkResidue(q).?.secret);

    try d.forgetEverything();
    try testing.expect(d.gen.link_residue.count() == 0);
}

test "draft: a link copy keeps its target only when vouched for, by its link record and link residue alone, and notes what it leaves out" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const home = "/h";
    // A file record, even one a secret was written into, does not judge a
    // link.
    try d.record("/h/f", "x\n", null);
    try d.keepLink(home, "/h/f", "/user-made");
    try testing.expectEqualStrings("/user-made", d.gen.displaced.get("f").?.target.?);
    try d.recordLink("/h/s", "/SECRET-1", &secret_seg, null);
    try d.keepLink(home, "/h/s", "/SECRET-1");
    const s1 = d.gen.displaced.get("s").?;
    try testing.expect(s1.target == null and s1.not_kept.? == .secret);
    try testing.expectEqualSlices(u8, &applied.linkHash("/SECRET-1"), &s1.sha256.?);
    try testing.expect(s1.planted.?.target == null);
    try testing.expectEqualSlices(u8, &s1.sha256.?, &s1.planted.?.hash());
    try d.recordLink("/h/r", "/SECRET-2", &secret_seg, null);
    try d.keepLink(home, "/h/r", "/repointed");
    try testing.expect(d.gen.displaced.get("r").?.not_kept.? == .secret);
    try testing.expect(d.gen.displaced.get("r").?.planted == null);
    try d.recordLink("/h/p", "/plain", &.{}, null);
    try d.keepLink(home, "/h/p", "/plain");
    try testing.expectEqualStrings("/plain", d.gen.displaced.get("p").?.planted.?.target.?);
    try testing.expectEqual(@as(usize, 2), d.dropped.items.len);
    try testing.expect(d.dropped.items[0].link.?.why == .secret);
    try d.recordLink("/h/D/s", "/SECRET-3", &secret_seg, null);
    try d.saveTree(home, "/h/D", .{
        .dirs = &.{.{ .live = "/h/D", .mode = 0o755 }},
        .files = &.{},
        .symlinks = &.{ .{ .live = "/h/D/s", .target = "/SECRET-3" }, .{ .live = "/h/D/u", .target = "/user" } },
    });
    try testing.expect(d.gen.displaced.get("D/s").?.not_kept.? == .secret);
    try testing.expectEqualStrings("D", d.gen.displaced.get("D/s").?.root.?);
    try testing.expectEqualStrings("/user", d.gen.displaced.get("D/u").?.target.?);
    try testing.expectEqual(@as(usize, 3), d.dropped.items.len);
    var g = d.gen;
    g.id = "20260101T000000Z";
    try testing.expect(std.mem.indexOf(u8, try generation.serialize(a, g), "SECRET") == null);
}

test "draft: a tree saved inside a later tree save keeps every member it holds, written and folded alike" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const home = "/h";
    try d.saveTree(home, "/h/A/B", .{
        .dirs = &.{.{ .live = "/h/A/B", .mode = 0o755 }},
        .files = &.{.{ .live = "/h/A/B/x", .content = "x\n", .mode = 0o644 }},
        .symlinks = &.{},
    });
    try d.saveTree(home, "/h/A", .{
        .dirs = &.{ .{ .live = "/h/A", .mode = 0o700 }, .{ .live = "/h/A/B", .mode = 0o750 } },
        .files = &.{.{ .live = "/h/A/y", .content = "y\n", .mode = 0o600 }},
        .symlinks = &.{},
    });
    const want = [_][]const u8{ "A", "A/B", "A/B/x", "A/y" };
    var g = d.gen;
    g.id = "20260101T000000Z";
    const back = try generation.parse(a, try generation.serialize(a, g), null);
    for (want) |k| try testing.expect(back.displaced.contains(k));
    try testing.expectEqual(want.len, back.displaced.count());
    try testing.expectEqual(@as(u32, 0o755), back.displaced.get("A/B").?.mode.?);

    const j = try Io.Dir.cwd().readFileAlloc(io, d.jnl.?.path, a, .unlimited);
    const parsed = (try journal.parse(a, j)).?;
    var folded: Generation = .{ .id = "20260101T000000Z", .kind = .recovered, .run_kind = .apply };
    for (parsed.ops) |op| if (op.map == .displaced) try folded.displaced.put(a, op.key, try generation.parseFlatDisplaced(a, op.value.?));
    const refolded = try generation.parse(a, try generation.serialize(a, folded), null);
    for (want) |k| try testing.expect(refolded.displaced.contains(k));
    try testing.expectEqual(want.len, refolded.displaced.count());
}

test "draft: the first save of a path in a run is the one kept; a later save keeps it, mode and type alike" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const home = "/h";
    try d.saveWithMode(home, "/h/f", "before\n", 0o644);
    const first = d.gen.displaced.get("f").?.blob.?;
    try d.saveWithMode(home, "/h/f", "written by this run\n", 0o600);
    try testing.expectEqualSlices(u8, &first, &d.gen.displaced.get("f").?.blob.?);
    try testing.expectEqual(@as(u32, 0o644), d.gen.displaced.get("f").?.mode.?);
    try d.recordLink("/h/f", "/elsewhere", &.{}, null);
    try d.keepLink(home, "/h/f", "/elsewhere");
    try testing.expect(d.gen.displaced.get("f").?.type == .file);
    try testing.expect(d.gen.displaced.get("f").?.planted == null);
}

test "draft: a link member of a saved tree stays a member when a later save replaces it with a file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const home = "/h";
    try d.saveTree(home, "/h/T", .{
        .dirs = &.{.{ .live = "/h/T", .mode = 0o755 }},
        .files = &.{},
        .symlinks = &.{.{ .live = "/h/T/l", .target = "/t" }},
    });
    try d.saveWithMode(home, "/h/T/l", "a file now\n", 0o644);
    const l = d.gen.displaced.get("T/l").?;
    try testing.expect(l.type == .link);
    try testing.expectEqualStrings("/t", l.target.?);
    try testing.expectEqualStrings("T", l.root.?);
}

test "draft: a file kept first, then a tree saved at its path, keeps the file and the tree's members on their own" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const home = "/h";
    try d.saveWithMode(home, "/h/P", "was a file\n", 0o644);
    try d.saveTree(home, "/h/P", .{
        .dirs = &.{.{ .live = "/h/P", .mode = 0o755 }},
        .files = &.{.{ .live = "/h/P/x", .content = "x\n", .mode = 0o644 }},
        .symlinks = &.{},
    });
    try testing.expect(d.gen.displaced.get("P").?.type == .file);
    try testing.expect(d.gen.displaced.get("P/x").?.root == null);
}

test "draft: a file kept first, then a tree that encloses it, moves the file into the tree with its first content" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    const home = "/h";
    try d.saveWithMode(home, "/h/D/f", "first\n", 0o600);
    const first = d.gen.displaced.get("D/f").?.blob.?;
    try d.saveTree(home, "/h/D", .{
        .dirs = &.{.{ .live = "/h/D", .mode = 0o755 }},
        .files = &.{.{ .live = "/h/D/f", .content = "second\n", .mode = 0o644 }},
        .symlinks = &.{},
    });
    const f = d.gen.displaced.get("D/f").?;
    try testing.expectEqualSlices(u8, &first, &f.blob.?);
    try testing.expectEqual(@as(u32, 0o600), f.mode.?);
    try testing.expectEqualStrings("D", f.root.?);
}

test "draft: a change equal to what is held is not a change, and the journal is claimed at the first one" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const d = try testStore(a, io, &tmp);
    try d.forget("/h/none");
    try testing.expect(d.run_id == null and !d.changed);
    try d.record("/h/f", "x\n", null);
    try testing.expect(d.run_id != null);
    d.changed = false;
    try d.record("/h/f", "x\n", null);
    try testing.expect(!d.changed);
    try d.notePrivate();
    try testing.expect(d.changed);
    const j = try Io.Dir.cwd().readFileAlloc(io, d.jnl.?.path, a, .unlimited);
    try testing.expect(std.mem.indexOf(u8, j, "expects_private") != null);
}

test "boundedProvenance: one longer than the cap becomes a whole-file secret of the whole-line shape" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var segs: std.ArrayList(prov_map.Segment) = .empty;
    var content: std.ArrayList(u8) = .empty;
    var i: u32 = 0;
    while (i < 2000) : (i += 1) {
        try segs.append(a, .{ .out_start = i, .out_len = 1, .origin = if (i % 2 == 0) .secret else .{ .base = .{ .line = i + 1 } } });
        try content.appendSlice(a, if (i % 2 == 0) "token=v\n" else "plain\n");
    }
    const outline = try prov_shapes.outlineOf(a, content.items, segs.items, &.{"v"});
    const full = try prov_map.serialize(a, "/h/f", segs.items, outline);
    const cap = full.len - 1;
    const bounded = try boundedProvenance(a, "/h/f", content.items, segs.items, outline, cap);
    try std.testing.expect(bounded.len <= cap);
    const m = try prov_map.deserialize(a, bounded);
    try std.testing.expectEqual(@as(usize, 1), m.segments.len);
    try std.testing.expectEqual(@as(u32, 2000), m.segments[0].out_len);
    try std.testing.expect(m.segments[0].origin == .secret);
    try std.testing.expectEqual(@as(usize, 1), m.secretOutline().?.len);
    try std.testing.expect(m.secretOutline().?[0].shape.wholeLine());
    const lines = try @import("../diff/lines.zig").splitLines(a, content.items);
    const p = try prov_shapes.pair(a, m.secretOutline().?, lines);
    for (lines, 0..) |l, j| {
        const shown = try prov_shapes.shown(a, m.secretOutline().?, p, j, l, .none);
        try std.testing.expect(std.mem.indexOf(u8, shown, "plain") == null);
        try std.testing.expect(std.mem.indexOf(u8, shown, "token") == null);
    }
    try std.testing.expectEqualStrings(full, try boundedProvenance(a, "/h/f", content.items, segs.items, outline, full.len));
}
