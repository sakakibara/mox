//! A generation: everything mox knows about what it applied, as of one
//! commit, and what that commit displaced.
//!
//! Path-valued strings are percent-encoded on disk. In memory a `paths`,
//! `residue`, `link_residue` or `generators` key is the live path itself; a
//! `displaced` key is HOME-relative. A displaced directory's members are
//! kept flat, each under its full key and naming the key of the tree it
//! belongs to; on disk they are grouped into that directory's `tree`.
//!
//! Version 3 keeps a link by the sha256 of its target (`applied.linkHash`),
//! and its target only where no secret mox resolved built it; a displaced
//! link kept with no target says why in `not_kept`, and in `not_kept_at`
//! names the path whose record or residue gave that reason when it is not
//! the link's own. Version 2,
//! which an earlier mox wrote, is read too: its link records are read
//! unmarked, their targets dropped; its displaced links and planted notes
//! keep their targets, and having no sha256 marks them an earlier mox's.

const std = @import("std");
const json = @import("json");
const applied = @import("../apply/applied.zig");

pub const version: i128 = 3;

/// The earliest version `parse` reads.
pub const oldest_read: i128 = 2;
pub const Hex = [applied.hash_hex_len]u8;

pub const Kind = enum { apply, rollback, commit, remove, doctor, private, uninstall, recovered };
pub const RecordKind = enum { file, owned, link };
pub const Mode = applied.Mode;

pub const FileRec = struct {
    sha256: Hex,
    cache_blob: ?Hex = null,
    provenance_blob: ?Hex = null,
};

pub const OwnedRec = struct {
    mode: Mode = .own,
    secret: bool = false,
    canonical_blob: ?Hex = null,
    canonical_sha256: ?Hex = null,
    own_paths: []const []const u8 = &.{},
    secret_paths: []const []const u8 = &.{},
};

/// A link record: `sha256` of the target mox planted; `target` set when it
/// resolved no secret into it, `secret` when it did; neither when an earlier
/// version recorded it.
pub const LinkRec = struct {
    sha256: Hex,
    target: ?[]const u8 = null,
    secret: bool = false,
    rolled_back: bool = false,

    pub fn mark(l: LinkRec) applied.LinkMark {
        return applied.LinkMark.of(l.target, l.secret);
    }
};

pub const PathEntry = struct {
    part: Hex,
    source_key: ?[]const u8 = null,
    kind: RecordKind,
    file: ?FileRec = null,
    owned: ?OwnedRec = null,
    link: ?LinkRec = null,
};

/// The link record `e` holds, as readers compare with it.
pub fn linkRecordOf(e: PathEntry) ?applied.SymlinkRecord {
    const l = e.link orelse return null;
    return .{ .sha256 = l.sha256, .target = l.target, .secret = l.secret, .rolled_back = l.rolled_back, .part = e.part };
}

pub const GeneratorEntry = struct {
    part: Hex,
    source_key: ?[]const u8 = null,
    produced: []const []const u8 = &.{},
};

pub const Flags = struct {
    expects_private: bool = false,
    tombstones_seen: []const []const u8 = &.{},
};

pub const PartInfo = struct { repo: []const u8, home: []const u8 };

pub const EntryType = enum { file, link, dir };

/// A note that the link a displaced entry keeps is one mox planted, under
/// `part`: by `sha256`, with `target` only when the entry keeps it. An
/// earlier version's note has `target` and no `sha256`.
pub const Planted = struct {
    live: []const u8,
    part: Hex,
    sha256: ?Hex = null,
    target: ?[]const u8 = null,

    /// The sha256 of the link it notes.
    pub fn hash(p: Planted) Hex {
        return p.sha256 orelse applied.linkHash(p.target.?);
    }
};

/// That a link at a path is not vouched for as one no secret built, though
/// no link record there says so: what a link record that did not vouch for
/// its link leaves when it goes while the link stands, or when another
/// kind's record replaces it through the link; what a restore of a link an
/// earlier version kept leaves where no record says mox planted it; what is
/// noted before mox plants a link from a secret. It holds the hash of the
/// target and whether a secret built it, and stays, even where no symlink
/// stands any more, until a link record is written at its path or another
/// kind's record where no symlink stands.
pub const LinkResidue = struct {
    sha256: Hex,
    secret: bool = false,
};

/// Which rule masked a copy that records no slots.
pub const MaskedBy = enum {
    /// A partially owned file's owned secret paths.
    owned,
};

/// Why a displaced entry's content was not kept, the stronger first.
pub const NotKept = enum {
    /// A file: no line of it could be kept without a secret mox wrote. A
    /// link: its target held a secret mox resolved.
    secret,
    /// A link whose target is one mox planted from a secret elsewhere.
    secret_target,
    /// A link an earlier mox recorded without saying whether a secret built
    /// it.
    unmarked,
    /// A link a link residue that says no more stood for: an earlier mox
    /// kept a link there without saying whether a secret built it.
    unmarked_residue,
};

/// Why a link is not kept, and `at`, the path whose link record or residue
/// says so when it is not the link's own: one that names the same link.
pub const LinkReason = struct { why: NotKept, at: ?[]const u8 = null };

/// One displaced entry, flat: `root` is the key of the directory tree it was
/// captured in, null for an entry of its own. A file has a `blob`, or a
/// `not_kept` reason and none. A masked copy of a file mox wrote a secret
/// into names the offset of each secret marker it wrote in `slots` and
/// counts the lines it wrote as a line marker in `lines_not_kept`;
/// `masked` names a copy masked by a rule that records no slots. A link has
/// the `sha256` of its target and the `target`, or a `not_kept` reason and
/// no target, and `not_kept_at` when another path's record or residue gave
/// the reason (`LinkReason`); one an earlier version kept has a `target`
/// and no `sha256`.
pub const Displaced = struct {
    type: EntryType,
    blob: ?Hex = null,
    slots: []const u64 = &.{},
    lines_not_kept: u32 = 0,
    masked: ?MaskedBy = null,
    not_kept: ?NotKept = null,
    not_kept_at: ?[]const u8 = null,
    sha256: ?Hex = null,
    target: ?[]const u8 = null,
    mode: ?u32 = null,
    planted: ?Planted = null,
    root: ?[]const u8 = null,
};

pub fn Map(comptime T: type) type {
    return std.StringArrayHashMapUnmanaged(T);
}

pub const Generation = struct {
    /// The version it was read at, or this one for one this version made.
    read_as: i128 = version,
    /// The tombstones an earlier version left have been noted as link
    /// residue (`Draft.seedTombstones`): never in a generation of version
    /// 2, nor in one written over it before they were.
    tombstones_seeded: bool = true,
    id: []const u8,
    parent: ?[]const u8 = null,
    kind: Kind,
    run_kind: Kind,
    undoes: ?[]const u8 = null,
    parts: Map(PartInfo) = .empty,
    flags: Map(Flags) = .empty,
    paths: Map(PathEntry) = .empty,
    residue: Map(Hex) = .empty,
    link_residue: Map(LinkResidue) = .empty,
    generators: Map(GeneratorEntry) = .empty,
    displaced: Map(Displaced) = .empty,

    /// A copy whose maps can change without touching `g`'s.
    pub fn clone(g: Generation, arena: std.mem.Allocator) !Generation {
        var out = g;
        out.parts = try g.parts.clone(arena);
        out.flags = try g.flags.clone(arena);
        out.paths = try g.paths.clone(arena);
        out.residue = try g.residue.clone(arena);
        out.link_residue = try g.link_residue.clone(arena);
        out.generators = try g.generators.clone(arena);
        out.displaced = try g.displaced.clone(arena);
        return out;
    }
};

pub const ParseError = error{ Malformed, OutOfMemory };

/// Why a generation's bytes were not read: they do not parse, or a newer mox
/// wrote them.
pub const Unread = union(enum) { malformed, newer: i128 };

pub fn parse(arena: std.mem.Allocator, bytes: []const u8, unread: ?*Unread) ParseError!Generation {
    if (unread) |u| u.* = .malformed;
    const root = json.parse(arena, bytes, .{}) catch return malformed(unread);
    if (root != .object) return malformed(unread);
    const o = root.object;
    const ver = intOf(o.get("v")) orelse return malformed(unread);
    if (ver < oldest_read or ver > version) {
        if (unread) |u| u.* = .{ .newer = ver };
        return error.Malformed;
    }
    var g: Generation = .{
        .read_as = ver,
        .tombstones_seeded = ver >= 3 and (boolOf(o.get("tombstones_seeded")) orelse false),
        .id = strOf(o.get("id")) orelse return malformed(unread),
        .parent = try optStr(o.get("parent"), unread),
        .kind = enumOf(Kind, o.get("kind")) orelse return malformed(unread),
        .run_kind = enumOf(Kind, o.get("run_kind")) orelse return malformed(unread),
        .undoes = try optStr(o.get("undoes"), unread),
    };
    if (try objOf(o.get("parts"))) |m| {
        var it = m.iterator();
        while (it.next()) |e| {
            const po = (try objOf(e.value_ptr.*)) orelse return error.Malformed;
            try g.parts.put(arena, e.key_ptr.*, .{ .repo = try pathStr(arena, po.get("repo")), .home = try pathStr(arena, po.get("home")) });
        }
    }
    if (try objOf(o.get("flags"))) |m| {
        var it = m.iterator();
        while (it.next()) |e| {
            const fo = (try objOf(e.value_ptr.*)) orelse return error.Malformed;
            try g.flags.put(arena, e.key_ptr.*, .{
                .expects_private = boolOf(fo.get("expects_private")) orelse false,
                .tombstones_seen = try pathList(arena, fo.get("tombstones_seen")),
            });
        }
    }
    if (try objOf(o.get("paths"))) |m| {
        var it = m.iterator();
        while (it.next()) |e| {
            const po = (try objOf(e.value_ptr.*)) orelse return error.Malformed;
            try g.paths.put(arena, try decodeKey(arena, e.key_ptr.*), try parsePathEntry(arena, po, ver));
        }
    }
    if (try objOf(o.get("residue"))) |m| {
        var it = m.iterator();
        while (it.next()) |e| try g.residue.put(arena, try decodeKey(arena, e.key_ptr.*), try hexOf(e.value_ptr.*));
    }
    if (try objOf(o.get("link_residue"))) |m| {
        var it = m.iterator();
        while (it.next()) |e| try g.link_residue.put(arena, try decodeKey(arena, e.key_ptr.*), try parseLinkResidue(e.value_ptr.*));
    }
    if (try objOf(o.get("generators"))) |m| {
        var it = m.iterator();
        while (it.next()) |e| {
            const go = (try objOf(e.value_ptr.*)) orelse return error.Malformed;
            try g.generators.put(arena, try decodeKey(arena, e.key_ptr.*), .{
                .part = try hexOf(go.get("part") orelse return error.Malformed),
                .source_key = try optPath(arena, go.get("source_key")),
                .produced = try pathList(arena, go.get("produced")),
            });
        }
    }
    if (try objOf(o.get("displaced"))) |m| {
        var it = m.iterator();
        while (it.next()) |e| {
            const key = try decodeKey(arena, e.key_ptr.*);
            const d = (try objOf(e.value_ptr.*)) orelse return error.Malformed;
            try g.displaced.put(arena, key, try parseDisplaced(arena, d, null));
            if (d.get("tree")) |tv| {
                if (tv != .array) return error.Malformed;
                for (tv.array) |mv| {
                    if (mv != .object) return error.Malformed;
                    const rel = try pathStr(arena, mv.object.get("rel"));
                    const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ key, rel });
                    try g.displaced.put(arena, full, try parseDisplaced(arena, mv.object, key));
                }
            }
        }
    }
    return g;
}

fn malformed(unread: ?*Unread) ParseError {
    if (unread) |u| u.* = .malformed;
    return error.Malformed;
}

/// One `paths` member of a generation of version `ver`.
fn parsePathEntry(arena: std.mem.Allocator, o: json.ObjectMap, ver: i128) ParseError!PathEntry {
    const e: PathEntry = .{
        .part = try hexOf(o.get("part") orelse return error.Malformed),
        .source_key = try optPath(arena, o.get("source_key")),
        .kind = enumOf(RecordKind, o.get("kind")) orelse return error.Malformed,
        .file = try parseFile(o.get("file")),
        .owned = try parseOwned(arena, o.get("owned")),
        .link = try parseLink(arena, o.get("link"), ver),
    };
    const present: usize = @as(usize, @intFromBool(e.file != null)) + @intFromBool(e.owned != null) + @intFromBool(e.link != null);
    if (present != 1) return error.Malformed;
    const ok = switch (e.kind) {
        .file => e.file != null,
        .owned => e.owned != null,
        .link => e.link != null,
    };
    if (!ok) return error.Malformed;
    return e;
}

fn parseFile(v: ?json.Value) ParseError!?FileRec {
    const o = (try objOf(v)) orelse return null;
    return .{
        .sha256 = try hexOf(o.get("sha256") orelse return error.Malformed),
        .cache_blob = try optHex(o.get("cache_blob")),
        .provenance_blob = try optHex(o.get("provenance_blob")),
    };
}

fn parseOwned(arena: std.mem.Allocator, v: ?json.Value) ParseError!?OwnedRec {
    const o = (try objOf(v)) orelse return null;
    return .{
        .mode = enumOf(Mode, o.get("mode")) orelse return error.Malformed,
        .secret = boolOf(o.get("secret")) orelse return error.Malformed,
        .canonical_blob = try optHex(o.get("canonical_blob")),
        .canonical_sha256 = try optHex(o.get("canonical_sha256")),
        .own_paths = try pathList(arena, o.get("own_paths")),
        .secret_paths = try pathList(arena, o.get("secret_paths")),
    };
}

/// A link record; one of version 2 is read unmarked, its target hashed and
/// dropped.
fn parseLink(arena: std.mem.Allocator, v: ?json.Value, ver: i128) ParseError!?LinkRec {
    const o = (try objOf(v)) orelse return null;
    const rolled_back = boolOf(o.get("rolled_back")) orelse false;
    if (ver < 3) return .{ .sha256 = applied.linkHash(try pathStr(arena, o.get("target"))), .rolled_back = rolled_back };
    const l: LinkRec = .{
        .sha256 = try hexOf(o.get("sha256") orelse return error.Malformed),
        .target = try optPath(arena, o.get("target")),
        .secret = if (o.get("secret")) |s| (if (s == .bool) s.bool else return error.Malformed) else false,
        .rolled_back = rolled_back,
    };
    if (l.target != null and l.secret) return error.Malformed;
    return l;
}

pub fn parseLinkResidue(v: json.Value) ParseError!LinkResidue {
    if (v != .object) return error.Malformed;
    return .{
        .sha256 = try hexOf(v.object.get("sha256") orelse return error.Malformed),
        .secret = if (v.object.get("secret")) |s| (if (s == .bool) s.bool else return error.Malformed) else false,
    };
}

fn offsetList(arena: std.mem.Allocator, v: ?json.Value) ParseError![]const u64 {
    const arr = switch (v orelse return &.{}) {
        .array => |a| a,
        else => return error.Malformed,
    };
    const out = try arena.alloc(u64, arr.len);
    for (arr, out, 0..) |x, *o, k| {
        o.* = switch (x) {
            .integer => |i| std.math.cast(u64, i) orelse return error.Malformed,
            else => return error.Malformed,
        };
        if (k > 0 and o.* <= out[k - 1]) return error.Malformed;
    }
    return out;
}

fn parseDisplaced(arena: std.mem.Allocator, o: json.ObjectMap, root: ?[]const u8) ParseError!Displaced {
    var d: Displaced = .{
        .type = enumOf(EntryType, o.get("type")) orelse return error.Malformed,
        .blob = try optHex(o.get("blob")),
        .slots = try offsetList(arena, o.get("slots")),
        .lines_not_kept = if (o.get("lines_not_kept")) |n| switch (n) {
            .integer => |i| std.math.cast(u32, i) orelse return error.Malformed,
            else => return error.Malformed,
        } else 0,
        .masked = if (o.get("masked")) |m| switch (m) {
            .string => |t| std.meta.stringToEnum(MaskedBy, t) orelse return error.Malformed,
            else => return error.Malformed,
        } else null,
        .not_kept = if (o.get("not_kept")) |v| enumOf(NotKept, v) orelse return error.Malformed else null,
        .not_kept_at = try optPath(arena, o.get("not_kept_at")),
        .sha256 = try optHex(o.get("sha256")),
        .target = try optPath(arena, o.get("target")),
        .mode = if (o.get("mode")) |m| switch (m) {
            .null => null,
            .integer => |i| std.math.cast(u32, i) orelse return error.Malformed,
            else => return error.Malformed,
        } else null,
        .root = root,
    };
    if (try objOf(o.get("planted"))) |p| {
        d.planted = .{
            .live = try pathStr(arena, p.get("live")),
            .part = try hexOf(p.get("part") orelse return error.Malformed),
            .sha256 = try optHex(p.get("sha256")),
            .target = try optPath(arena, p.get("target")),
        };
        if (d.planted.?.sha256 == null and d.planted.?.target == null) return error.Malformed;
    }
    // A link keeps its target, or says why not by the hash it keeps.
    if (d.type == .link) {
        if (d.target == null and d.not_kept == null) return error.Malformed;
        if (d.not_kept != null and (d.target != null or d.sha256 == null)) return error.Malformed;
    }
    if (d.not_kept_at != null and (d.type != .link or d.not_kept == null)) return error.Malformed;
    return d;
}

/// The bytes `g` is stored as.
pub fn serialize(arena: std.mem.Allocator, g: Generation) ![]const u8 {
    var root: json.ObjectMap = .empty;
    try root.put(arena, "v", .{ .integer = version });
    try root.put(arena, "id", .{ .string = g.id });
    try root.put(arena, "parent", optString(g.parent));
    try root.put(arena, "kind", .{ .string = @tagName(g.kind) });
    try root.put(arena, "run_kind", .{ .string = @tagName(g.run_kind) });
    try root.put(arena, "undoes", optString(g.undoes));
    if (g.tombstones_seeded) try root.put(arena, "tombstones_seeded", .{ .bool = true });

    var parts: json.ObjectMap = .empty;
    for (g.parts.keys(), g.parts.values()) |k, p| {
        var o: json.ObjectMap = .empty;
        try o.put(arena, "repo", .{ .string = try applied.pctEncode(arena, p.repo) });
        try o.put(arena, "home", .{ .string = try applied.pctEncode(arena, p.home) });
        try parts.put(arena, k, .{ .object = o });
    }
    try root.put(arena, "parts", .{ .object = parts });

    var flags: json.ObjectMap = .empty;
    for (g.flags.keys(), g.flags.values()) |k, f| try flags.put(arena, k, try flagsValue(arena, f));
    try root.put(arena, "flags", .{ .object = flags });

    var paths: json.ObjectMap = .empty;
    for (g.paths.keys(), g.paths.values()) |k, e| try paths.put(arena, try encodeKey(arena, k), try pathEntryValue(arena, e));
    try root.put(arena, "paths", .{ .object = paths });

    var residue: json.ObjectMap = .empty;
    for (g.residue.keys(), g.residue.values()) |k, h| try residue.put(arena, try encodeKey(arena, k), .{ .string = try arena.dupe(u8, &h) });
    try root.put(arena, "residue", .{ .object = residue });

    var link_residue: json.ObjectMap = .empty;
    for (g.link_residue.keys(), g.link_residue.values()) |k, r| try link_residue.put(arena, try encodeKey(arena, k), try linkResidueValue(arena, r));
    try root.put(arena, "link_residue", .{ .object = link_residue });

    var gens: json.ObjectMap = .empty;
    for (g.generators.keys(), g.generators.values()) |k, e| try gens.put(arena, try encodeKey(arena, k), try generatorValue(arena, e));
    try root.put(arena, "generators", .{ .object = gens });

    try root.put(arena, "displaced", .{ .object = try displacedValue(arena, g.displaced) });

    var aw: std.Io.Writer.Allocating = .init(arena);
    var v: json.Value = .{ .object = root };
    try encodeSorted(&aw.writer, &v);
    try aw.writer.writeByte('\n');
    return aw.written();
}

/// Encode `v` with every object's members in ascending key order, as
/// `sort_keys` does, sorting each object in place first: the encoder's own
/// `sort_keys` is quadratic in an object's member count.
pub fn encodeSorted(w: *std.Io.Writer, v: *json.Value) !void {
    sortMembers(v);
    try json.encode(w, v.*, .{});
}

fn sortMembers(v: *json.Value) void {
    switch (v.*) {
        .object => |*o| {
            const ByKey = struct {
                keys: []const []const u8,
                pub fn lessThan(c: @This(), a: usize, b: usize) bool {
                    return std.mem.lessThan(u8, c.keys[a], c.keys[b]);
                }
            };
            o.sortUnstable(ByKey{ .keys = o.keys() });
            for (o.values()) |*x| sortMembers(x);
        },
        .array => |arr| for (arr) |*x| sortMembers(x),
        else => {},
    }
}

pub fn flagsValue(arena: std.mem.Allocator, f: Flags) !json.Value {
    var o: json.ObjectMap = .empty;
    try o.put(arena, "expects_private", .{ .bool = f.expects_private });
    try o.put(arena, "tombstones_seen", try pathArray(arena, f.tombstones_seen));
    return .{ .object = o };
}

pub fn partValue(arena: std.mem.Allocator, p: PartInfo) !json.Value {
    var o: json.ObjectMap = .empty;
    try o.put(arena, "repo", .{ .string = try applied.pctEncode(arena, p.repo) });
    try o.put(arena, "home", .{ .string = try applied.pctEncode(arena, p.home) });
    return .{ .object = o };
}

pub fn pathEntryValue(arena: std.mem.Allocator, e: PathEntry) !json.Value {
    var o: json.ObjectMap = .empty;
    try o.put(arena, "part", .{ .string = try arena.dupe(u8, &e.part) });
    try o.put(arena, "source_key", try optPathValue(arena, e.source_key));
    try o.put(arena, "kind", .{ .string = @tagName(e.kind) });
    if (e.file) |f| try o.put(arena, "file", try fileValue(arena, f));
    if (e.owned) |ow| try o.put(arena, "owned", try ownedValue(arena, ow));
    if (e.link) |l| try o.put(arena, "link", try linkValue(arena, l));
    return .{ .object = o };
}

fn fileValue(arena: std.mem.Allocator, f: FileRec) !json.Value {
    var o: json.ObjectMap = .empty;
    try o.put(arena, "sha256", .{ .string = try arena.dupe(u8, &f.sha256) });
    try o.put(arena, "cache_blob", optHexValue(arena, f.cache_blob));
    try o.put(arena, "provenance_blob", optHexValue(arena, f.provenance_blob));
    return .{ .object = o };
}

fn ownedValue(arena: std.mem.Allocator, r: OwnedRec) !json.Value {
    var o: json.ObjectMap = .empty;
    try o.put(arena, "mode", .{ .string = @tagName(r.mode) });
    try o.put(arena, "secret", .{ .bool = r.secret });
    try o.put(arena, "canonical_blob", optHexValue(arena, r.canonical_blob));
    try o.put(arena, "canonical_sha256", optHexValue(arena, r.canonical_sha256));
    try o.put(arena, "own_paths", try pathArray(arena, r.own_paths));
    try o.put(arena, "secret_paths", try pathArray(arena, r.secret_paths));
    return .{ .object = o };
}

fn linkValue(arena: std.mem.Allocator, l: LinkRec) !json.Value {
    var o: json.ObjectMap = .empty;
    try o.put(arena, "sha256", .{ .string = try arena.dupe(u8, &l.sha256) });
    if (l.target) |t| try o.put(arena, "target", .{ .string = try applied.pctEncode(arena, t) });
    if (l.secret) try o.put(arena, "secret", .{ .bool = true });
    try o.put(arena, "rolled_back", .{ .bool = l.rolled_back });
    return .{ .object = o };
}

pub fn linkResidueValue(arena: std.mem.Allocator, r: LinkResidue) !json.Value {
    var o: json.ObjectMap = .empty;
    try o.put(arena, "sha256", .{ .string = try arena.dupe(u8, &r.sha256) });
    if (r.secret) try o.put(arena, "secret", .{ .bool = true });
    return .{ .object = o };
}

pub fn generatorValue(arena: std.mem.Allocator, e: GeneratorEntry) !json.Value {
    var o: json.ObjectMap = .empty;
    try o.put(arena, "part", .{ .string = try arena.dupe(u8, &e.part) });
    try o.put(arena, "source_key", try optPathValue(arena, e.source_key));
    try o.put(arena, "produced", try pathArray(arena, e.produced));
    return .{ .object = o };
}

/// One flat displaced entry as a journal line carries it.
pub fn flatDisplacedValue(arena: std.mem.Allocator, d: Displaced) !json.Value {
    var o = try displacedFields(arena, d);
    try o.put(arena, "root", try optPathValue(arena, d.root));
    return .{ .object = o };
}

pub fn parseFlatDisplaced(arena: std.mem.Allocator, v: json.Value) ParseError!Displaced {
    if (v != .object) return error.Malformed;
    return parseDisplaced(arena, v.object, try optPath(arena, v.object.get("root")));
}

fn displacedFields(arena: std.mem.Allocator, d: Displaced) !json.ObjectMap {
    var o: json.ObjectMap = .empty;
    try o.put(arena, "type", .{ .string = @tagName(d.type) });
    if (d.blob) |b| try o.put(arena, "blob", .{ .string = try arena.dupe(u8, &b) });
    if (d.slots.len > 0) {
        const arr = try arena.alloc(json.Value, d.slots.len);
        for (d.slots, arr) |x, *v| v.* = .{ .integer = @intCast(x) };
        try o.put(arena, "slots", .{ .array = arr });
    }
    if (d.lines_not_kept > 0) try o.put(arena, "lines_not_kept", .{ .integer = d.lines_not_kept });
    if (d.masked) |m| try o.put(arena, "masked", .{ .string = @tagName(m) });
    if (d.not_kept) |n| try o.put(arena, "not_kept", .{ .string = @tagName(n) });
    if (d.not_kept_at) |p| try o.put(arena, "not_kept_at", .{ .string = try applied.pctEncode(arena, p) });
    if (d.sha256) |h| try o.put(arena, "sha256", .{ .string = try arena.dupe(u8, &h) });
    if (d.target) |t| try o.put(arena, "target", .{ .string = try applied.pctEncode(arena, t) });
    if (d.mode) |m| try o.put(arena, "mode", .{ .integer = m });
    if (d.planted) |p| {
        var po: json.ObjectMap = .empty;
        try po.put(arena, "live", .{ .string = try applied.pctEncode(arena, p.live) });
        if (p.sha256) |h| try po.put(arena, "sha256", .{ .string = try arena.dupe(u8, &h) });
        if (p.target) |t| try po.put(arena, "target", .{ .string = try applied.pctEncode(arena, t) });
        try po.put(arena, "part", .{ .string = try arena.dupe(u8, &p.part) });
        try o.put(arena, "planted", .{ .object = po });
    }
    return o;
}

fn displacedValue(arena: std.mem.Allocator, m: Map(Displaced)) !json.ObjectMap {
    var out: json.ObjectMap = .empty;
    var trees = std.StringArrayHashMapUnmanaged(std.ArrayList(json.Value)).empty;
    for (m.keys(), m.values()) |k, d| {
        const root = treeOf(m, d) orelse continue;
        var fields = try displacedFields(arena, d);
        try fields.put(arena, "rel", .{ .string = try applied.pctEncode(arena, k[root.len + 1 ..]) });
        const gop = try trees.getOrPut(arena, root);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(arena, .{ .object = fields });
    }
    for (m.keys(), m.values()) |k, d| {
        if (treeOf(m, d) != null) continue;
        var fields = try displacedFields(arena, d);
        if (trees.getPtr(k)) |members| {
            std.mem.sort(json.Value, members.items, {}, lessRel);
            try fields.put(arena, "tree", .{ .array = members.items });
        }
        try out.put(arena, try encodeKey(arena, k), .{ .object = fields });
    }
    return out;
}

/// The tree a member is written under: its root, when that is a directory
/// of its own; else none, and the member is written as an entry of its own.
fn treeOf(m: Map(Displaced), d: Displaced) ?[]const u8 {
    const root = d.root orelse return null;
    const r = m.get(root) orelse return null;
    if (r.type != .dir or r.root != null) return null;
    return root;
}

fn lessRel(_: void, a: json.Value, b: json.Value) bool {
    return std.mem.lessThan(u8, a.object.get("rel").?.string, b.object.get("rel").?.string);
}

pub fn encodeKey(arena: std.mem.Allocator, key: []const u8) ![]const u8 {
    return applied.pctEncode(arena, key);
}

pub fn decodeKey(arena: std.mem.Allocator, key: []const u8) ParseError![]const u8 {
    return (try applied.pctDecode(arena, key)) orelse error.Malformed;
}

fn optString(s: ?[]const u8) json.Value {
    return if (s) |v| .{ .string = v } else .null;
}

fn optHexValue(arena: std.mem.Allocator, h: ?Hex) json.Value {
    const v = h orelse return .null;
    return .{ .string = arena.dupe(u8, &v) catch return .null };
}

fn optPathValue(arena: std.mem.Allocator, s: ?[]const u8) !json.Value {
    return if (s) |v| .{ .string = try applied.pctEncode(arena, v) } else .null;
}

fn pathArray(arena: std.mem.Allocator, items: []const []const u8) !json.Value {
    const out = try arena.alloc(json.Value, items.len);
    for (items, out) |s, *o| o.* = .{ .string = try applied.pctEncode(arena, s) };
    return .{ .array = out };
}

fn objOf(v: ?json.Value) ParseError!?json.ObjectMap {
    const val = v orelse return null;
    return switch (val) {
        .null => null,
        .object => |o| o,
        else => error.Malformed,
    };
}

fn strOf(v: ?json.Value) ?[]const u8 {
    const val = v orelse return null;
    return if (val == .string) val.string else null;
}

fn optStr(v: ?json.Value, unread: ?*Unread) ParseError!?[]const u8 {
    const val = v orelse return null;
    return switch (val) {
        .null => null,
        .string => |s| s,
        else => malformed(unread),
    };
}

fn intOf(v: ?json.Value) ?i128 {
    const val = v orelse return null;
    return if (val == .integer) val.integer else null;
}

fn boolOf(v: ?json.Value) ?bool {
    const val = v orelse return null;
    return if (val == .bool) val.bool else null;
}

fn enumOf(comptime E: type, v: ?json.Value) ?E {
    const s = strOf(v) orelse return null;
    return std.meta.stringToEnum(E, s);
}

pub fn hexOf(v: json.Value) ParseError!Hex {
    if (v != .string) return error.Malformed;
    return parseHex(v.string) orelse error.Malformed;
}

pub fn parseHex(s: []const u8) ?Hex {
    if (s.len != applied.hash_hex_len) return null;
    for (s) |c| if (!std.ascii.isHex(c) or std.ascii.isUpper(c)) return null;
    var out: Hex = undefined;
    @memcpy(&out, s);
    return out;
}

fn optHex(v: ?json.Value) ParseError!?Hex {
    const val = v orelse return null;
    if (val == .null) return null;
    return try hexOf(val);
}

fn pathStr(arena: std.mem.Allocator, v: ?json.Value) ParseError![]const u8 {
    const s = strOf(v) orelse return error.Malformed;
    return (try applied.pctDecode(arena, s)) orelse error.Malformed;
}

fn optPath(arena: std.mem.Allocator, v: ?json.Value) ParseError!?[]const u8 {
    const val = v orelse return null;
    if (val == .null) return null;
    return try pathStr(arena, val);
}

fn pathList(arena: std.mem.Allocator, v: ?json.Value) ParseError![]const []const u8 {
    const val = v orelse return &.{};
    if (val != .array) return error.Malformed;
    const out = try arena.alloc([]const u8, val.array.len);
    for (val.array, out) |e, *o| o.* = try pathStr(arena, e);
    return out;
}

test "generation: serialize then parse round-trips every map, members grouped under their tree" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const h = applied.contentHashHex("x");
    var g: Generation = .{ .id = "20260101T000000Z", .parent = null, .kind = .apply, .run_kind = .apply };
    try g.parts.put(a, &h, .{ .repo = "/r e", .home = "/h" });
    try g.flags.put(a, &h, .{ .expects_private = true, .tombstones_seen = &.{"/h/.t"} });
    try g.paths.put(a, "/h/.a b", .{ .part = h, .source_key = "src/.a b", .kind = .file, .file = .{ .sha256 = h, .cache_blob = h } });
    try g.paths.put(a, "/h/link", .{ .part = h, .kind = .link, .link = .{ .sha256 = applied.linkHash("/t"), .target = "/t" } });
    try g.paths.put(a, "/h/secret", .{ .part = h, .kind = .link, .link = .{ .sha256 = h, .secret = true, .rolled_back = true } });
    try g.paths.put(a, "/h/unmarked", .{ .part = h, .kind = .link, .link = .{ .sha256 = h } });
    try g.residue.put(a, "/h/.gone", h);
    try g.link_residue.put(a, "/h/released", .{ .sha256 = h, .secret = true });
    try g.generators.put(a, "/h/gen", .{ .part = h, .produced = &.{ "/h/a", "/h/b" } });
    try g.displaced.put(a, "d", .{ .type = .dir, .mode = 0o700 });
    try g.displaced.put(a, "d/f", .{ .type = .file, .blob = h, .mode = 0o644, .root = "d" });
    try g.displaced.put(a, "d/s", .{ .type = .file, .not_kept = .secret, .mode = 0o600, .root = "d" });
    try g.displaced.put(a, "d/m", .{ .type = .file, .blob = h, .slots = &.{ 4, 40 }, .lines_not_kept = 2, .root = "d" });
    try g.displaced.put(a, "own", .{ .type = .file, .blob = h, .masked = .owned });
    try g.displaced.put(a, "l", .{ .type = .link, .sha256 = applied.linkHash("/x"), .target = "/x", .planted = .{ .live = "/h/l", .sha256 = applied.linkHash("/x"), .target = "/x", .part = h } });
    try g.displaced.put(a, "ls", .{ .type = .link, .sha256 = h, .not_kept = .unmarked, .planted = .{ .live = "/h/ls", .sha256 = h, .part = h } });
    try g.displaced.put(a, "la", .{ .type = .link, .sha256 = h, .not_kept = .secret, .not_kept_at = "/h/alias" });
    try g.displaced.put(a, "legacy", .{ .type = .link, .target = "/old", .planted = .{ .live = "/h/legacy", .target = "/old", .part = h } });

    const bytes = try serialize(a, g);
    const back = try parse(a, bytes, null);
    try std.testing.expectEqualStrings(bytes, try serialize(a, back));
    try std.testing.expectEqualStrings("d", back.displaced.get("d/f").?.root.?);
    try std.testing.expectEqual(@as(u32, 0o700), back.displaced.get("d").?.mode.?);
    try std.testing.expect(back.displaced.get("d/s").?.not_kept.? == .secret);
    try std.testing.expect(back.displaced.get("d/s").?.blob == null);
    try std.testing.expectEqualSlices(u64, &.{ 4, 40 }, back.displaced.get("d/m").?.slots);
    try std.testing.expectEqual(@as(u32, 2), back.displaced.get("d/m").?.lines_not_kept);
    try std.testing.expect(back.displaced.get("own").?.masked.? == .owned);
    try std.testing.expect(back.displaced.get("d/f").?.masked == null);
    try std.testing.expectEqualStrings("/r e", back.parts.get(&h).?.repo);
    try std.testing.expect(back.paths.get("/h/link").?.kind == .link);
    try std.testing.expect(back.paths.get("/h/link").?.link.?.mark() == .plain);
    try std.testing.expect(back.paths.get("/h/secret").?.link.?.mark() == .secret);
    try std.testing.expect(back.paths.get("/h/secret").?.link.?.rolled_back);
    try std.testing.expect(back.paths.get("/h/unmarked").?.link.?.mark() == .unmarked);
    try std.testing.expect(back.link_residue.get("/h/released").?.secret);
    try std.testing.expect(back.displaced.get("ls").?.not_kept.? == .unmarked);
    try std.testing.expect(back.displaced.get("ls").?.target == null);
    try std.testing.expect(back.displaced.get("ls").?.planted.?.target == null);
    try std.testing.expectEqualStrings("/h/alias", back.displaced.get("la").?.not_kept_at.?);
    try std.testing.expect(back.displaced.get("legacy").?.sha256 == null);
    try std.testing.expectEqualSlices(u8, &applied.linkHash("/old"), &back.displaced.get("legacy").?.planted.?.hash());
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"tree\"") != null);
}

test "generation: version 2 is read, its link records unmarked with their targets dropped, and its displaced links kept as an earlier version's" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const part = &@as([64]u8, @splat('0'));
    const v2 = "{\"v\":2,\"id\":\"20260101T000000Z\",\"kind\":\"apply\",\"run_kind\":\"apply\"," ++
        "\"paths\":{\"/h/l\":{\"part\":\"" ++ part ++ "\",\"kind\":\"link\",\"link\":{\"target\":\"/sec%20ret\",\"rolled_back\":true}}}," ++
        "\"displaced\":{\"l\":{\"type\":\"link\",\"target\":\"/sec%20ret\",\"planted\":{\"live\":\"/h/l\",\"target\":\"/sec%20ret\",\"part\":\"" ++ part ++ "\"}}}}";
    const g = try parse(a, v2, null);
    try std.testing.expect(!g.tombstones_seeded);
    const l = g.paths.get("/h/l").?.link.?;
    try std.testing.expect(l.mark() == .unmarked and l.rolled_back);
    try std.testing.expectEqualSlices(u8, &applied.linkHash("/sec ret"), &l.sha256);
    const d = g.displaced.get("l").?;
    try std.testing.expect(d.sha256 == null);
    try std.testing.expectEqualStrings("/sec ret", d.target.?);
    try std.testing.expectEqualStrings("/sec ret", d.planted.?.target.?);
    const bytes = try serialize(a, g);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "\"v\":3") != null);
    const back = try parse(a, bytes, null);
    try std.testing.expect(!back.tombstones_seeded);
    var seeded = back;
    seeded.tombstones_seeded = true;
    try std.testing.expect((try parse(a, try serialize(a, seeded), null)).tombstones_seeded);
    try std.testing.expect(back.paths.get("/h/l").?.link.?.mark() == .unmarked);
    try std.testing.expect(back.displaced.get("l").?.sha256 == null);
    try std.testing.expectEqualStrings("/sec ret", back.displaced.get("l").?.target.?);
    var paths_only = back;
    paths_only.displaced = .empty;
    try std.testing.expect(std.mem.indexOf(u8, try serialize(a, paths_only), "sec") == null);
}

test "generation: a newer version is reported, and a path with no part, no kind, or a kind with no matching record is malformed" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var why: Unread = .malformed;
    try std.testing.expectError(error.Malformed, parse(a, "{\"v\":4,\"id\":\"x\"}", &why));
    try std.testing.expectEqual(@as(i128, 4), why.newer);
    for ([_][]const u8{ "2", "3" }) |v| {
        _ = try parse(a, try std.fmt.allocPrint(a, "{{\"v\":{s},\"id\":\"x\",\"kind\":\"apply\",\"run_kind\":\"apply\"}}", .{v}), &why);
    }
    const part = "\"part\":\"" ++ &@as([64]u8, @splat('0')) ++ "\"";
    for ([_][]const u8{ "{\"kind\":\"file\"," ++ part ++ "}", "{\"kind\":\"file\",\"link\":{\"target\":\"/t\"}," ++ part ++ "}", "{\"kind\":\"link\",\"link\":{\"target\":\"/t\"}}", "{\"link\":{\"target\":\"/t\"}," ++ part ++ "}" }) |entry| {
        try std.testing.expectError(error.Malformed, parse(a, try std.fmt.allocPrint(a, "{{\"v\":2,\"id\":\"x\",\"kind\":\"apply\",\"run_kind\":\"apply\",\"paths\":{{\"/p\":{s}}}}}", .{entry}), &why));
        try std.testing.expect(why == .malformed);
    }
    // A version 3 link record needs its sha256, and is plain or secret, not
    // both.
    const sha = "\"sha256\":\"" ++ &@as([64]u8, @splat('0')) ++ "\"";
    for ([_][]const u8{ "{\"target\":\"/t\"}", "{" ++ sha ++ ",\"target\":\"/t\",\"secret\":true}" }) |link| {
        try std.testing.expectError(error.Malformed, parse(a, try std.fmt.allocPrint(a, "{{\"v\":3,\"id\":\"x\",\"kind\":\"apply\",\"run_kind\":\"apply\",\"paths\":{{\"/p\":{{\"kind\":\"link\",\"link\":{s},{s}}}}}}}", .{ link, part }), &why));
    }
    // A displaced link keeps its target, or says why not by its hash.
    for ([_][]const u8{ "{" ++ sha ++ ",\"type\":\"link\"}", "{\"type\":\"link\",\"not_kept\":\"secret\"}", "{" ++ sha ++ ",\"type\":\"link\",\"not_kept\":\"secret\",\"target\":\"/t\"}", "{" ++ sha ++ ",\"type\":\"link\",\"target\":\"/t\",\"not_kept_at\":\"/a\"}" }) |entry| {
        try std.testing.expectError(error.Malformed, parse(a, try std.fmt.allocPrint(a, "{{\"v\":3,\"id\":\"x\",\"kind\":\"apply\",\"run_kind\":\"apply\",\"displaced\":{{\"l\":{s}}}}}", .{entry}), &why));
    }
}
