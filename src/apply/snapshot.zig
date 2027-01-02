//! Live content a run displaces, kept so `mox rollback` can put it back.
//!
//! A file or link is kept through the run's draft before it is replaced.
//! `saveTree` keeps a whole directory -- every descendant file, symlink and
//! directory with its mode -- captured into memory first, so a descendant it
//! cannot keep refuses the whole tree and nothing is kept. `restoreExcept`
//! puts a generation's displaced entries back onto the running HOME, parents
//! first, with directory modes set last, deepest first.

const std = @import("std");

const Io = std.Io;
const parent_link = @import("parent_link.zig");
const applied = @import("applied.zig");
const write_mod = @import("write.zig");
const source_path = @import("../source/path.zig");
const dirent = @import("../source/dirent.zig");
const prov_map = @import("../provenance/root.zig").map;
const prov_shapes = @import("../provenance/root.zig").shapes;
const state = @import("../state/root.zig");

/// Bound on directory-tree snapshot recursion depth, matching the bound
/// `exact.snapshotTree` uses for the same reason: a pathologically deep tree
/// refuses rather than recursing without limit.
const tree_max_depth: usize = 64;

/// Total live-file bytes a single directory snapshot holds in memory before
/// keeping it. The whole tree is buffered so a descendant it cannot preserve
/// refuses with nothing kept, but that peak must be bounded: a directory
/// larger than this refuses (the live directory is left untouched, so nothing
/// is lost) rather than risking the process to snapshot, e.g., a cache dir.
const tree_max_bytes: usize = 256 * 1024 * 1024;

const TreeFile = state.draft.TreeFile;
const TreeSymlink = state.draft.TreeLink;
const TreeDir = state.draft.TreeDir;

/// Collect every regular file, symlink, and directory under `dir_live`
/// (including `dir_live` itself and any empty directory), recursively, into
/// `files`/`symlinks`/`dirs`. `dirs` is filled parent-first with each
/// directory's own mode. Returns `error.Unsnapshottable` the instant it meets
/// a descendant with no recoverable byte representation (a fifo, socket,
/// device, or other special inode), a read/open failure (permission denied,
/// past the depth cap), or a cumulative size past `max_bytes`.
fn captureTree(
    arena: std.mem.Allocator,
    io: Io,
    dir_live: []const u8,
    depth: usize,
    max_bytes: usize,
    total: *usize,
    files: *std.ArrayList(TreeFile),
    symlinks: *std.ArrayList(TreeSymlink),
    dirs: *std.ArrayList(TreeDir),
) !void {
    if (depth >= tree_max_depth) return error.Unsnapshottable;
    var dir = Io.Dir.cwd().openDir(io, dir_live, .{ .iterate = true, .follow_symlinks = false }) catch return error.Unsnapshottable;
    defer dir.close(io);

    try dirs.append(arena, .{ .live = dir_live, .mode = write_mod.modeOf((try dir.stat(io)).permissions) });

    for (try dirent.sorted(arena, io, dir)) |e| {
        const child = try std.fs.path.join(arena, &.{ dir_live, e.name });
        switch (e.kind) {
            .file => {
                const content = Io.Dir.cwd().readFileAlloc(io, child, arena, .limited(64 * 1024 * 1024)) catch return error.Unsnapshottable;
                total.* += content.len;
                if (total.* > max_bytes) return error.Unsnapshottable;
                const st = try Io.Dir.cwd().statFile(io, child, .{});
                try files.append(arena, .{ .live = child, .content = content, .mode = write_mod.modeOf(st.permissions) });
            },
            .sym_link => {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const n = Io.Dir.cwd().readLink(io, child, &buf) catch return error.Unsnapshottable;
                try symlinks.append(arena, .{ .live = child, .target = try arena.dupe(u8, buf[0..n]) });
            },
            .directory => try captureTree(arena, io, child, depth + 1, max_bytes, total, files, symlinks, dirs),
            // A fifo, socket, device, or other special inode carries no
            // recoverable byte content: refuse the whole tree rather than
            // silently dropping it, since the caller is about to delete the
            // directory this snapshot is the only copy of.
            else => return error.Unsnapshottable,
        }
    }
}

/// Keep every descendant of the live directory `dir_live` through `st`,
/// captured into memory before anything is kept: a descendant that cannot
/// be kept makes `error.Unsnapshottable` propagate with nothing kept, so the
/// caller deletes the live directory only once this returns.
pub fn saveTree(arena: std.mem.Allocator, io: Io, st: *state.Draft, home: []const u8, dir_live: []const u8) !void {
    var files: std.ArrayList(TreeFile) = .empty;
    var symlinks: std.ArrayList(TreeSymlink) = .empty;
    var dirs: std.ArrayList(TreeDir) = .empty;
    var total: usize = 0;
    try captureTree(arena, io, dir_live, 0, tree_max_bytes, &total, &files, &symlinks, &dirs);
    try st.saveTree(home, dir_live, .{ .files = files.items, .symlinks = symlinks.items, .dirs = dirs.items });
}

pub const Restored = struct {
    count: usize = 0,
    /// Files restored with their secret slots filled from the file each
    /// replaced.
    filled: []const []const u8 = &.{},
    /// Entries not restored: each names its live path and where the
    /// generation keeps it.
    refused: []const Refused = &.{},
};

/// Where a refused entry's content is: a file's kept copy, the link as
/// `LinkShown` names it, or the generation and key a directory is kept
/// under; for a file whose content was not kept, nowhere.
pub const Copy = union(enum) {
    none,
    blob: []const u8,
    link: LinkShown,
    entry: struct { gen: []const u8, key: []const u8 },

    pub fn format(c: Copy, w: *Io.Writer) Io.Writer.Error!void {
        switch (c) {
            .none => try w.writeAll("its content was not kept"),
            .blob => |p| try w.print("the snapshot copy is at {s}", .{p}),
            .link => |l| try w.print("{f}", .{l}),
            .entry => |e| try w.print("generation {s} keeps it under key {s}", .{ e.gen, e.key }),
        }
    }
};

/// A displaced link, `entry`, kept under `key` in `kept_in`, as every
/// listing and refusal prints it: `link -> <target>` when its target was
/// kept; `link (not kept: <reason>)` when it was not; for one an earlier
/// version kept, `link (kept by an earlier mox; <where> keeps it under key
/// <k>)`, its target unprinted, since an earlier version also kept targets
/// a secret built.
pub const LinkShown = struct {
    entry: state.generation.Displaced,
    kept_in: state.draft.KeptIn,
    key: []const u8,
    /// Written `~` in a path the reason names.
    home: []const u8,

    pub fn format(l: LinkShown, w: *Io.Writer) Io.Writer.Error!void {
        if (l.reason()) |r| return w.print("link (not kept: {f})", .{r});
        if (l.entry.sha256 == null) return w.print("link (kept by an earlier mox; {f} keeps it under key {s})", .{ l.kept_in, l.key });
        try w.print("link -> {s}", .{l.entry.target orelse ""});
    }

    /// Why its target was not kept, as `Reason` prints it.
    pub fn reason(l: LinkShown) ?Reason {
        return .{ .reason = .{ .why = l.entry.not_kept orelse return null, .at = l.entry.not_kept_at }, .home = l.home };
    }
};

/// The line naming a link whose snapshot keeps no target, for `reason`,
/// `shown` (formatted with `{f}`) naming it as the run does; `would` for a
/// dry run.
pub fn writeLinkNote(w: *Io.Writer, shown: anytype, reason: state.generation.LinkReason, home: []const u8, would: bool) Io.Writer.Error!void {
    try w.print("  the snapshot {s} target for {f}: {f}, so rollback cannot restore it\n", .{ if (would) "would not keep a" else "keeps no", shown, Reason{ .reason = reason, .home = home } });
}

/// `path` with `home` written `~`, as a run's notes name it, for
/// `writeLinkNote`.
pub const HomePath = struct {
    home: []const u8,
    path: []const u8,

    pub fn format(s: HomePath, w: *Io.Writer) Io.Writer.Error!void {
        if (!parent_link.underHome(s.path, s.home)) return w.writeAll(s.path);
        try w.print("~{s}", .{s.path[std.mem.trimEnd(u8, s.home, "/\\").len..]});
    }
};

/// Every symlink under the live directory `dir_live`, at any depth, as
/// `saveTree` would keep it, read without following any link; none past
/// the depth `saveTree` refuses, or below a directory that cannot be read.
pub fn treeLinks(arena: std.mem.Allocator, io: Io, dir_live: []const u8) ![]const TreeSymlink {
    var out: std.ArrayList(TreeSymlink) = .empty;
    try linksUnder(arena, io, dir_live, 0, &out);
    return out.items;
}

fn linksUnder(arena: std.mem.Allocator, io: Io, dir_live: []const u8, depth: usize, out: *std.ArrayList(TreeSymlink)) !void {
    if (depth >= tree_max_depth) return;
    var dir = Io.Dir.cwd().openDir(io, dir_live, .{ .iterate = true, .follow_symlinks = false }) catch return;
    defer dir.close(io);
    for (try dirent.sorted(arena, io, dir)) |e| {
        const child = try std.fs.path.join(arena, &.{ dir_live, e.name });
        switch (e.kind) {
            .sym_link => {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const n = Io.Dir.cwd().readLink(io, child, &buf) catch continue;
                try out.append(arena, .{ .live = child, .target = try arena.dupe(u8, buf[0..n]) });
            },
            .directory => try linksUnder(arena, io, child, depth + 1, out),
            else => {},
        }
    }
}

/// Why mox keeps no target of a link, as it says so: the path another
/// record or residue names it from, written `~` under `home`, when that
/// gave the reason.
pub const Reason = struct {
    reason: state.generation.LinkReason,
    home: []const u8,

    pub fn format(r: Reason, w: *Io.Writer) Io.Writer.Error!void {
        if (r.reason.at) |at| return writeAliasReason(w, r.reason.why, HomePath{ .home = r.home, .path = at });
        try w.writeAll(switch (r.reason.why) {
            .secret => "its target held a secret mox resolved",
            .secret_target => "its target is one mox planted from a secret",
            .unmarked => "an earlier mox recorded it without saying whether a secret built it",
            .unmarked_residue => "an earlier mox kept a link here without saying whether a secret built it",
        });
    }
};

/// The reason `why` that the record or residue at `at` (formatted with
/// `{f}`), a path naming the same link, gives: it says what mox did there,
/// never that mox planted the link judged.
pub fn writeAliasReason(w: *Io.Writer, why: state.generation.NotKept, at: anytype) Io.Writer.Error!void {
    switch (why) {
        .secret, .secret_target => try w.print("a link mox planted from a secret at {f}, which names this path, held a secret mox resolved", .{at}),
        .unmarked => try w.print("an earlier mox recorded a link at {f}, which names this path, without saying whether a secret built it", .{at}),
        .unmarked_residue => try w.print("an earlier mox kept a link at {f}, which names this path, without saying whether a secret built it", .{at}),
    }
}

pub const Refused = struct {
    live_path: []const u8,
    /// Where what it held is.
    copy: Copy,
    why: Why,
    /// For `failed`: what went wrong.
    reason: []const u8 = "",
    /// For `lines_not_kept`: how many.
    count: usize = 0,

    pub const Why = enum {
        /// A directory above the live path is a symlink.
        parent_link,
        /// The live path itself is a symlink a restore would destroy.
        is_link,
        /// A symlink sits where the snapshot has a directory.
        dir_over_link,
        /// Restoring it failed; `reason` says how.
        failed,
        /// A partially owned file's copy, masked at its owned secret paths,
        /// that is no longer re-patched: writing it whole would put the
        /// placeholder in the live file.
        owned_masked,
        /// The copy leaves lines out that may have held a secret.
        lines_not_kept,
        /// The copy's secret slots cannot be filled: no file is at the live
        /// path.
        fill_gone,
        /// ... the live path is a symlink.
        fill_link,
        /// ... the live file is not what mox last wrote there.
        fill_stale,
        /// ... the live file does not hold the same secret lines.
        fill_changed,
        /// The kept content is missing or no longer matches its name.
        missing,
        /// Its content may have held a secret, and was not kept.
        not_kept,
        /// A link whose target was not kept; `copy` says why.
        link_not_kept,
    };
};

fn refusal(io: Io, home: []const u8, live: []const u8) ?Refused.Why {
    if (parent_link.through(io, home, live, null)) return .parent_link;
    if (isSymlink(io, live)) return .is_link;
    return null;
}

/// `refusal` for a file or symlink entry: a live symlink mox planted (its
/// target is the one the link record holds) is replaced, as rollback
/// replaces any other file mox wrote.
fn entryRefusal(io: Io, st: *const state.Draft, home: []const u8, live: []const u8) ?Refused.Why {
    const why = refusal(io, home, live) orelse return null;
    if (why != .is_link) return why;
    // A link mox planted counts as planted whether or not rollback put it
    // back since.
    const recorded = st.readSymlinkRecord(live) orelse return why;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = Io.Dir.cwd().readLink(io, live, &buf) catch return why;
    return if (recorded.matches(buf[0..n])) null else why;
}

/// Keep `bytes`, what a partial re-patch is about to replace at `live`, in
/// the rollback's own displaced history; the caller has masked its secret
/// values, `masked` when that changed a byte.
pub fn keepBytes(st: *state.Draft, home: []const u8, live: []const u8, bytes: []const u8, masked: bool) !void {
    try st.saveOwned(home, live, bytes, masked);
}

/// Keep what is at `live` in the rollback's own displaced history before
/// the restore replaces it with `incoming` (null for a link). Nothing is kept
/// when the path is absent, a directory, or already holds exactly what comes
/// in.
fn keepReplaced(arena: std.mem.Allocator, io: Io, st: *state.Draft, home: []const u8, live: []const u8, incoming: ?[]const u8) !void {
    switch (applied.inspectSymSite(io, arena, live)) {
        .absent, .directory => {},
        .symlink => |target| try st.keepLink(home, live, target),
        .other => {
            if (write_mod.guardLiveRead(io, live) == .special) return;
            const bytes = try Io.Dir.cwd().readFileAlloc(io, live, arena, .limited(64 * 1024 * 1024));
            if (incoming) |in| if (std.mem.eql(u8, in, bytes)) return;
            try st.keepPrior(home, live, bytes, if (incoming == null) .link else .unknown);
        },
    }
}

/// A displaced file whose live path the caller asked to withhold from the
/// whole-file restore, with its content for its own handling.
pub const Withheld = struct {
    live_path: []const u8,
    content: []const u8,
};

/// Restore every entry generation `src` displaced onto `home`, records kept
/// in step through `st`: a restored file is no longer a link mox planted, a
/// restored link is one when the generation noted it planted, else no link
/// is recorded. A link whose target was not kept is refused. A live path in
/// `skip` is withheld from the whole-file write and handed to `skipped`
/// instead; what the restore replaces is kept in `st`'s own displaced
/// history.
pub fn restoreExcept(
    arena: std.mem.Allocator,
    io: Io,
    st: *state.Draft,
    src: state.generation.Generation,
    home: []const u8,
    skip: ?*const std.StringHashMap(void),
    skipped: ?*std.ArrayList(Withheld),
) !Restored {
    var result: Restored = .{};
    var refused: std.ArrayList(Refused) = .empty;
    var filled: std.ArrayList([]const u8) = .empty;
    var planted = std.StringHashMap(state.generation.Planted).init(arena);
    for (src.displaced.values()) |d| if (d.planted) |p| try planted.put(p.live, p);

    const keys = try arena.dupe([]const u8, src.displaced.keys());
    std.mem.sort([]const u8, keys, {}, lessKey);
    const DirEntry = struct { live: []const u8, mode: u32 };
    var dirs: std.ArrayList(DirEntry) = .empty;
    for (keys) |key| {
        const d = src.displaced.get(key).?;
        const live = try source_path.joinKeyOnto(arena, home, key);
        switch (d.type) {
            .dir => {
                if (refusal(io, home, live)) |why| {
                    try refused.append(arena, .{ .live_path = live, .copy = .{ .entry = .{ .gen = src.id, .key = key } }, .why = if (why == .is_link) .dir_over_link else why });
                    continue;
                }
                try dirs.append(arena, .{ .live = live, .mode = d.mode orelse 0o755 });
            },
            .file => {
                if (d.not_kept != null) {
                    try refused.append(arena, .{ .live_path = live, .copy = .none, .why = .not_kept });
                    continue;
                }
                const copy: Copy = .{ .blob = try st.blobPath(d.blob orelse continue) };
                restoreFile(arena, io, st, d, live, home, skip, skipped, &result, &refused, &filled) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => try refused.append(arena, .{ .live_path = live, .copy = copy, .why = .failed, .reason = @errorName(e) }),
                };
            },
            .link => {
                const shown: LinkShown = .{ .entry = d, .kept_in = st.keptIn(src.id), .key = key, .home = home };
                restoreLink(arena, io, st, d, live, home, &planted, shown, &result, &refused) catch |e| switch (e) {
                    error.OutOfMemory => return e,
                    else => try refused.append(arena, .{ .live_path = live, .copy = .{ .link = shown }, .why = .failed, .reason = @errorName(e) }),
                };
            },
        }
    }
    // Directories last, parents first, then their modes deepest first: a
    // directory going owner-read-only never blocks what is nested inside it.
    for (dirs.items) |e| try Io.Dir.cwd().createDirPath(io, e.live);
    var i = dirs.items.len;
    while (i > 0) {
        i -= 1;
        try write_mod.setMode(dirs.items[i].live, dirs.items[i].mode);
    }
    result.refused = try refused.toOwnedSlice(arena);
    result.filled = try filled.toOwnedSlice(arena);
    return result;
}

/// Keys with a parent before its children.
fn lessKey(_: void, a: []const u8, b: []const u8) bool {
    var ia = std.mem.splitScalar(u8, a, '/');
    var ib = std.mem.splitScalar(u8, b, '/');
    while (true) {
        const x = ia.next() orelse return ib.peek() != null;
        const y = ib.next() orelse return false;
        switch (std.mem.order(u8, x, y)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
    }
}

fn isSymlink(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .sym_link;
}

fn restoreFile(
    arena: std.mem.Allocator,
    io: Io,
    st: *state.Draft,
    d: state.generation.Displaced,
    live: []const u8,
    home: []const u8,
    skip: ?*const std.StringHashMap(void),
    skipped: ?*std.ArrayList(Withheld),
    result: *Restored,
    refused: *std.ArrayList(Refused),
    filled: *std.ArrayList([]const u8),
) !void {
    const copy: Copy = .{ .blob = try st.blobPath(d.blob.?) };
    // A withheld partial target is re-patched by the caller, through a link
    // the user made; only a symlinked parent stops it here.
    const withheld = skip != null and skip.?.contains(live);
    const why_opt: ?Refused.Why = if (withheld)
        (if (parent_link.through(io, home, live, null)) Refused.Why.parent_link else null)
    else
        entryRefusal(io, st, home, live);
    if (why_opt) |why| {
        try refused.append(arena, .{ .live_path = live, .copy = copy, .why = why });
        return;
    }
    const stored = (try st.readBlob(d.blob.?)) orelse {
        try refused.append(arena, .{ .live_path = live, .copy = copy, .why = .missing });
        return;
    };
    var content = stored;
    // A re-patch masks and refuses owned secret values itself; a copy whose
    // lines were left out, or whose slots cannot be filled, is refused
    // either way.
    const why: ?Refused.Why = if (d.masked) |m| switch (m) {
        .owned => if (withheld) null else .owned_masked,
    } else if (d.lines_not_kept > 0) .lines_not_kept else null;
    if (why) |w| {
        try refused.append(arena, .{ .live_path = live, .copy = copy, .why = w, .count = d.lines_not_kept });
        return;
    }
    if (d.slots.len > 0) {
        content = switch (try fill(arena, io, st, live, stored, d.slots)) {
            .bytes => |b| b,
            .refused => |w| {
                try refused.append(arena, .{ .live_path = live, .copy = copy, .why = w });
                return;
            },
            .failed => |err_name| {
                try refused.append(arena, .{ .live_path = live, .copy = copy, .why = .failed, .reason = try std.fmt.allocPrint(arena, "the file to fill its secret slots from cannot be read: {s}", .{err_name}) });
                return;
            },
        };
        try filled.append(arena, live);
    }
    if (withheld) {
        if (skipped) |out| try out.append(arena, .{ .live_path = live, .content = content });
        return;
    }
    try keepReplaced(arena, io, st, home, live, content);
    try write_mod.writeAtomic(io, live, content, d.mode orelse 0o644);
    try st.forgetSymlink(live);
    result.count += 1;
}

const Fill = union(enum) { bytes: []const u8, refused: Refused.Why, failed: []const u8 };

/// `copy`, a masked copy whose markers at `slots` stand for secret slots,
/// filled from the regular file at `live` by the outline mox last wrote it
/// with (`prov_shapes.fillCopy`).
fn fill(arena: std.mem.Allocator, io: Io, st: *state.Draft, live: []const u8, copy: []const u8, slots: []const u64) !Fill {
    switch (applied.inspectSymSite(io, arena, live)) {
        .absent, .directory => return .{ .refused = .fill_gone },
        .symlink => return .{ .refused = .fill_link },
        .other => {},
    }
    if (write_mod.guardLiveRead(io, live) != .readable) return .{ .failed = "not a regular file" };
    const outline = blk: {
        const m = (try st.provenance(live)) orelse return .{ .refused = .fill_changed };
        break :blk m.outline orelse return .{ .refused = .fill_changed };
    };
    const now = Io.Dir.cwd().readFileAlloc(io, live, arena, .limited(64 * 1024 * 1024)) catch |e| return .{ .failed = @errorName(e) };
    const recorded = st.read(live) orelse return .{ .refused = .fill_stale };
    if (!std.mem.eql(u8, &recorded, &applied.contentHashHex(now))) return .{ .refused = .fill_stale };
    const bytes = (try prov_shapes.fillCopy(arena, copy, slots, outline, now)) orelse return .{ .refused = .fill_changed };
    return .{ .bytes = bytes };
}

/// Restore the displaced link `d` at `live`. One whose target was kept is
/// recorded rolled back when the generation noted it planted: plain, or
/// unmarked when an earlier version kept it, since that version kept a
/// target a secret built too. Else no link is recorded, and one an earlier
/// version kept leaves a link residue for that reason.
fn restoreLink(
    arena: std.mem.Allocator,
    io: Io,
    st: *state.Draft,
    d: state.generation.Displaced,
    live: []const u8,
    home: []const u8,
    planted: *const std.StringHashMap(state.generation.Planted),
    shown: LinkShown,
    result: *Restored,
    refused: *std.ArrayList(Refused),
) !void {
    const hash = d.sha256 orelse applied.linkHash(d.target orelse return);
    // The link is already there: nothing is restored, records and all.
    switch (applied.inspectSymSite(io, arena, live)) {
        .symlink => |cur| if (std.mem.eql(u8, &applied.linkHash(cur), &hash)) return,
        else => {},
    }
    if (d.not_kept != null) {
        try refused.append(arena, .{ .live_path = live, .copy = .{ .link = shown }, .why = .link_not_kept });
        return;
    }
    const target = d.target orelse return;
    if (entryRefusal(io, st, home, live)) |why| {
        try refused.append(arena, .{ .live_path = live, .copy = .{ .link = shown }, .why = why });
        return;
    }
    if (std.fs.path.dirname(live)) |parent| try Io.Dir.cwd().createDirPath(io, parent);
    try keepReplaced(arena, io, st, home, live, null);
    switch (applied.inspectSymSite(io, arena, live)) {
        .absent => {},
        else => try Io.Dir.cwd().deleteFile(io, live),
    }
    // A link the generation notes as planted is recorded as rolled back,
    // under the part its planting named: drift until applied again. Any
    // other link is left with no record, as a link the user made reads, the
    // record of what stood here going before the link stands; one an
    // earlier version kept is not vouched for, noted before it stands.
    const earlier = d.sha256 == null;
    const was = planted.get(live);
    const noted = was != null and std.mem.eql(u8, &was.?.hash(), &hash);
    const source_key = if (st.entry(live)) |e| e.source_key else null;
    if (!noted) try st.forget(live);
    const planting = if (earlier) try st.notePlanting(live, .{ .sha256 = hash }) else null;
    Io.Dir.cwd().symLink(io, target, live, .{}) catch |e| {
        if (planting) |p| try st.unnotePlanting(live, p);
        return e;
    };
    if (noted) try st.recordRolledBackLink(live, target, was.?.part, if (earlier) .unmarked else .plain, source_key);
    result.count += 1;
}

test "lessKey: a parent sorts before its children and its siblings by name" {
    var keys = [_][]const u8{ "a/b", "a.b", "a", "a/b/c", "b" };
    std.mem.sort([]const u8, &keys, {}, lessKey);
    try std.testing.expectEqualStrings("a", keys[0]);
    try std.testing.expectEqualStrings("a/b", keys[1]);
    try std.testing.expectEqualStrings("a/b/c", keys[2]);
    try std.testing.expectEqualStrings("a.b", keys[3]);
}

fn dirMode(io: Io, path: []const u8) !u32 {
    var d = try Io.Dir.cwd().openDir(io, path, .{});
    defer d.close(io);
    return write_mod.modeOf((try d.stat(io)).permissions);
}

test "saveTree + restore round-trips directory modes and empty subdirs, leaving ancestors untouched" {
    if (!Io.File.Permissions.has_executable_bit) return; // no unix modes to preserve
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const st = try state.draft.testDraft(a, io, try std.fs.path.join(a, &.{ base, "state" }));

    const ancestor = try std.fs.path.join(a, &.{ home, ".config" });
    const root = try std.fs.path.join(a, &.{ ancestor, "app" });
    const nested = try std.fs.path.join(a, &.{ root, "sub" });
    const empty = try std.fs.path.join(a, &.{ root, "hole" });
    try Io.Dir.cwd().createDirPath(io, nested);
    try Io.Dir.cwd().createDirPath(io, empty);
    try write_mod.writeAtomic(io, try std.fs.path.join(a, &.{ root, "secret" }), "s\n", 0o600);
    try write_mod.writeAtomic(io, try std.fs.path.join(a, &.{ nested, "f" }), "x\n", 0o644);
    try write_mod.setMode(ancestor, 0o701);
    try write_mod.setMode(root, 0o700);
    try write_mod.setMode(nested, 0o750);
    try write_mod.setMode(empty, 0o700);

    try saveTree(a, io, st, home, root);
    try Io.Dir.cwd().deleteTree(io, root);

    const back = try state.draft.testDraft(a, io, try std.fs.path.join(a, &.{ base, "state" }));
    const res = try restoreExcept(a, io, back, st.gen, home, null, null);
    try std.testing.expect(res.count >= 2);
    try std.testing.expectEqual(@as(u32, 0o700), try dirMode(io, root));
    try std.testing.expectEqual(@as(u32, 0o750), try dirMode(io, nested));
    try std.testing.expectEqual(@as(u32, 0o700), try dirMode(io, empty));
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast((try Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ root, "secret" }), .{})).permissions.toMode() & 0o777)));
    try std.testing.expectEqual(@as(u32, 0o701), try dirMode(io, ancestor));
}

test "saveTree: a second tree in one run keeps the first tree's directory modes" {
    if (!Io.File.Permissions.has_executable_bit) return;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const st = try state.draft.testDraft(a, io, try std.fs.path.join(a, &.{ base, "state" }));
    const one = try std.fs.path.join(a, &.{ home, "one" });
    const two = try std.fs.path.join(a, &.{ home, "two" });
    try Io.Dir.cwd().createDirPath(io, one);
    try Io.Dir.cwd().createDirPath(io, two);
    try write_mod.setMode(one, 0o700);
    try write_mod.setMode(two, 0o750);
    try saveTree(a, io, st, home, one);
    try saveTree(a, io, st, home, two);
    try Io.Dir.cwd().deleteTree(io, one);
    try Io.Dir.cwd().deleteTree(io, two);
    const back = try state.draft.testDraft(a, io, try std.fs.path.join(a, &.{ base, "state" }));
    _ = try restoreExcept(a, io, back, st.gen, home, null, null);
    try std.testing.expectEqual(@as(u32, 0o700), try dirMode(io, one));
    try std.testing.expectEqual(@as(u32, 0o750), try dirMode(io, two));
}

test "captureTree: a tree past the depth cap refuses instead of recursing without limit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var deep = try std.fs.path.join(a, &.{ base, "deep" });
    for (0..tree_max_depth + 4) |_| deep = try std.fs.path.join(a, &.{ deep, "d" });
    try Io.Dir.cwd().createDirPath(io, deep);
    try write_mod.writeAtomic(io, try std.fs.path.join(a, &.{ deep, "leaf" }), "x\n", 0o644);
    var files: std.ArrayList(TreeFile) = .empty;
    var symlinks: std.ArrayList(TreeSymlink) = .empty;
    var dirs: std.ArrayList(TreeDir) = .empty;
    var total: usize = 0;
    try std.testing.expectError(error.Unsnapshottable, captureTree(a, io, try std.fs.path.join(a, &.{ base, "deep" }), 0, tree_max_bytes, &total, &files, &symlinks, &dirs));
}

test "captureTree: a tree past the byte cap refuses so a huge directory cannot exhaust memory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "big" });
    try Io.Dir.cwd().createDirPath(io, root);
    try write_mod.writeAtomic(io, try std.fs.path.join(a, &.{ root, "a" }), "0123456789", 0o644);
    try write_mod.writeAtomic(io, try std.fs.path.join(a, &.{ root, "b" }), "0123456789", 0o644);
    var files: std.ArrayList(TreeFile) = .empty;
    var symlinks: std.ArrayList(TreeSymlink) = .empty;
    var dirs: std.ArrayList(TreeDir) = .empty;
    var total: usize = 0;
    try std.testing.expectError(error.Unsnapshottable, captureTree(a, io, root, 0, 15, &total, &files, &symlinks, &dirs));
}

test "liveKeyUnderHome: the key a snapshot is filed by, and null for a path outside home" {
    const a = std.testing.allocator;
    const one = (try source_path.liveKeyUnderHome(a, "/home/me", "/home/me/.zshrc")).?;
    defer a.free(one);
    try std.testing.expectEqualStrings(".zshrc", one);
    const two = (try source_path.liveKeyUnderHome(a, "/home/me/", "/home/me/.config/git/config")).?;
    defer a.free(two);
    try std.testing.expectEqualStrings(".config/git/config", two);
    try std.testing.expect((try source_path.liveKeyUnderHome(a, "/home/me", "/etc/passwd")) == null);
    try std.testing.expect((try source_path.liveKeyUnderHome(a, "/home/me", "/home/melon/.zshrc")) == null);
}
