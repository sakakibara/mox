//! What the store keeps after a commit: displaced history pruned to the
//! retention count, empty generations dropped, and blobs nothing names.

const std = @import("std");
const Io = std.Io;
const generation = @import("generation.zig");
const draft_mod = @import("draft.zig");
const recovery = @import("recovery.zig");
const id_mod = @import("id.zig");
const lock = @import("lock.zig");

const Generation = generation.Generation;
const Store = draft_mod.Store;

/// Give `g` a parts table holding exactly the parts its records,
/// generators, flags and planted notes name.
pub fn fixParts(arena: std.mem.Allocator, g: *Generation, run_part: generation.Hex, run_info: generation.PartInfo) !void {
    var used: std.StringArrayHashMapUnmanaged(void) = .empty;
    for (g.paths.values()) |e| try used.put(arena, try arena.dupe(u8, &e.part), {});
    for (g.generators.values()) |e| try used.put(arena, try arena.dupe(u8, &e.part), {});
    for (g.flags.keys()) |k| try used.put(arena, k, {});
    for (g.displaced.values()) |d| if (d.planted) |pl| try used.put(arena, try arena.dupe(u8, &pl.part), {});
    var table: generation.Map(generation.PartInfo) = .empty;
    for (used.keys()) |k| {
        if (g.parts.get(k)) |info| {
            try table.put(arena, k, info);
        } else if (std.mem.eql(u8, k, &run_part)) try table.put(arena, k, run_info);
    }
    g.parts = table;
}

pub const Listed = struct { id: []const u8, gen: Generation };

pub const Inventory = struct {
    gens: []Listed,
    /// Any generation file that does not parse or that a newer mox wrote.
    unreadable: []const []const u8,
};

/// Every generation under `gen/`, oldest first.
pub fn inventory(arena: std.mem.Allocator, io: Io, store: Store) !Inventory {
    var gens: std.ArrayList(Listed) = .empty;
    var bad: std.ArrayList([]const u8) = .empty;
    var dir = Io.Dir.cwd().openDir(io, store.gen, .{ .iterate = true }) catch return .{ .gens = gens.items, .unreadable = bad.items };
    defer dir.close(io);
    var ids: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file or !std.mem.endsWith(u8, e.name, ".json")) continue;
        const name = e.name[0 .. e.name.len - ".json".len];
        if (!id_mod.isId(name)) continue;
        try ids.append(arena, try arena.dupe(u8, name));
    }
    std.mem.sort([]const u8, ids.items, {}, id_mod.older);
    for (ids.items) |id| {
        if (try recovery.readGeneration(arena, io, store, id, null)) |g| {
            try gens.append(arena, .{ .id = id, .gen = g });
        } else if (exists(io, try store.genPath(arena, id))) try bad.append(arena, id);
    }
    return .{ .gens = gens.items, .unreadable = bad.items };
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn isRollback(g: Generation) bool {
    return g.kind == .rollback or g.run_kind == .rollback;
}

/// Prune, drop empty generations, and collect unreferenced blobs, unless a
/// reader holds the readers lock: then nothing is deleted, what this
/// cleanup would have done is noted, and the next commit that can clean up
/// does that too. Returns a warning when the readers lock could not be
/// taken for another reason.
pub fn afterCommit(arena: std.mem.Allocator, io: Io, store: Store, prune_keep: ?usize, gc: bool) !?[]const u8 {
    const excl = switch (lock.excludeReaders(io, store.readers, store.v2, .try_once) catch |e| return try notPruned(arena, store, e)) {
        .held => |r| r,
        .busy => {
            try noteDeferred(arena, io, store, .{ .keep = prune_keep, .gc = gc });
            return null;
        },
        .no_store => return null,
        .failed => |e| return try notPruned(arena, store, e),
    };
    defer excl.release();
    const owed = readDeferred(arena, io, store);
    const keep = prune_keep orelse if (owed) |o| o.keep else null;
    var inv = try inventory(arena, io, store);
    const gone = try doomedGenerations(arena, io, store, inv.gens, keep);
    var it = gone.keyIterator();
    while (it.next()) |id| Io.Dir.cwd().deleteFile(io, try store.genPath(arena, id.*)) catch {};
    if (owed != null) Io.Dir.cwd().deleteFile(io, store.deferred) catch {};
    if (!(gc or (owed != null and owed.?.gc)) or inv.unreadable.len > 0) return null;
    inv = try inventory(arena, io, store);
    if (inv.unreadable.len > 0) return null;
    try collect(arena, io, store);
    return null;
}

/// What a commit's cleanup does: the retention count it prunes to, if it
/// prunes, and whether it collects unreferenced blobs.
pub const Cleanup = struct { keep: ?usize, gc: bool };

/// Note, in `store.deferred`, a cleanup a reader kept from running, merged
/// with one noted before: the latest retention count, and a collection if
/// either asked for one.
fn noteDeferred(arena: std.mem.Allocator, io: Io, store: Store, c: Cleanup) !void {
    const before = readDeferred(arena, io, store);
    const keep = c.keep orelse if (before) |b| b.keep else null;
    const gc = c.gc or (before != null and before.?.gc);
    const text = if (keep) |k|
        try std.fmt.allocPrint(arena, "keep {d}\ngc {d}\n", .{ k, @intFromBool(gc) })
    else
        try std.fmt.allocPrint(arena, "keep -\ngc {d}\n", .{@intFromBool(gc)});
    try @import("durable.zig").writeFile(io, store.deferred, text);
}

/// The cleanup a reader kept from running, if one was noted.
fn readDeferred(arena: std.mem.Allocator, io: Io, store: Store) ?Cleanup {
    const bytes = Io.Dir.cwd().readFileAlloc(io, store.deferred, arena, .limited(256)) catch return null;
    var c: Cleanup = .{ .keep = null, .gc = false };
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "keep ")) {
            c.keep = std.fmt.parseInt(usize, line["keep ".len..], 10) catch null;
        } else if (std.mem.eql(u8, line, "gc 1")) c.gc = true;
    }
    return c;
}

/// The generations a commit's cleanup deletes: those pruned past
/// `prune_keep`, and every empty one, never `current` or the one before it.
fn doomedGenerations(arena: std.mem.Allocator, io: Io, store: Store, gens: []const Listed, prune_keep: ?usize) !std.StringHashMap(void) {
    const cur = recovery.parseCurrent(try recovery.readCurrent(arena, io, store));
    var protect = std.StringHashMap(void).init(arena);
    // The generation current was before this commit stays through it, so a
    // reader still on it finds what it names.
    if (cur) |c| {
        try protect.put(c.id, {});
        if (c.parent) |p| try protect.put(p, {});
    }
    var gone = std.StringHashMap(void).init(arena);
    if (prune_keep) |keep| try prune(arena, gens, keep, &protect, &gone);
    for (gens) |l| {
        if (l.gen.displaced.count() == 0 and !protect.contains(l.id)) try gone.put(l.id, {});
    }
    return gone;
}

pub const Leftover = struct {
    generations: usize,
    blobs: usize,
    /// The retention count the cleanup prunes to, when it prunes.
    keep: ?usize = null,
};

/// What the cleanup a reader kept a commit from running would delete now,
/// judged by the planner and inputs that commit used; nothing when no
/// reader kept one from running.
pub fn leftover(arena: std.mem.Allocator, io: Io, store: Store) !Leftover {
    const owed = readDeferred(arena, io, store) orelse return .{ .generations = 0, .blobs = 0 };
    const inv = try inventory(arena, io, store);
    const gone = try doomedGenerations(arena, io, store, inv.gens, owed.keep);
    if (!owed.gc or inv.unreadable.len > 0) return .{ .generations = gone.count(), .blobs = 0, .keep = owed.keep };
    var skip = std.StringHashMap(void).init(arena);
    var it = gone.keyIterator();
    while (it.next()) |id| try skip.put(try std.fmt.allocPrint(arena, "{s}.json", .{id.*}), {});
    return .{ .generations = gone.count(), .blobs = (try unreferenced(arena, io, store, &skip)).len, .keep = owed.keep };
}

fn notPruned(arena: std.mem.Allocator, store: Store, e: anyerror) ![]const u8 {
    const what = switch (e) {
        error.FileLocksUnsupported, error.SystemResources => "the filesystem holding it cannot lock files; keep the state directory on a local filesystem",
        error.AccessDenied, error.PermissionDenied => if (@import("builtin").os.tag == .windows)
            "make it readable by you"
        else
            try std.fmt.allocPrint(arena, "make it readable by you: chmod 600 {s}", .{try @import("quote.zig").sh(arena, store.readers)}),
        else => "it must be a file you own, on a local filesystem",
    };
    return std.fmt.allocPrint(arena, "{s} could not be locked, so this run deleted no old generation and no unused blob; {s}, and a later run deletes them", .{ store.readers, what });
}

/// Strip every generation down to its ids, its displaced history and the
/// parts its planted notes name, each rewritten atomically, then collect the
/// blobs only the records named; under the readers lock, waiting for the
/// readers.
pub fn stripRecords(arena: std.mem.Allocator, io: Io, store: Store, wait: ?lock.Wait) !void {
    const excl = try lock.waitExclusive(io, store.readers, store.v2, wait);
    defer if (excl) |r| r.release();
    const inv = try inventory(arena, io, store);
    for (inv.gens) |l| {
        var g = l.gen;
        if (g.paths.count() + g.residue.count() + g.link_residue.count() + g.generators.count() + g.flags.count() == 0) continue;
        g.paths = .empty;
        g.residue = .empty;
        g.link_residue = .empty;
        g.generators = .empty;
        g.flags = .empty;
        try fixParts(arena, &g, @as(generation.Hex, @splat('-')), .{ .repo = "", .home = "" });
        try recovery.writeGeneration(arena, io, store, g);
    }
    if (inv.unreadable.len > 0) return;
    try collect(arena, io, store);
}

/// Mark for removal the oldest generations that displaced something beyond
/// `keep`, never one `protect` holds; a rollback generation goes when the
/// chain of generations it undoes ends at one marked.
pub fn prune(arena: std.mem.Allocator, gens: []const Listed, keep_in: usize, protect: *const std.StringHashMap(void), gone: *std.StringHashMap(void)) !void {
    const keep = @max(keep_in, 1);
    var own: std.ArrayList([]const u8) = .empty;
    var undo_of = std.StringHashMap([]const u8).init(arena);
    var undos: std.ArrayList([]const u8) = .empty;
    for (gens) |l| {
        if (isRollback(l.gen)) {
            if (l.gen.undoes) |u| try undo_of.put(l.id, u);
            try undos.append(arena, l.id);
        } else if (l.gen.displaced.count() > 0) try own.append(arena, l.id);
    }
    if (own.items.len > keep) {
        for (own.items[0 .. own.items.len - keep]) |id| {
            if (!protect.contains(id)) try gone.put(id, {});
        }
    }
    for (undos.items) |u| {
        var at = undo_of.get(u) orelse continue;
        var steps: usize = 0;
        const goes = while (steps <= undos.items.len) : (steps += 1) {
            if (gone.contains(at)) break true;
            at = undo_of.get(at) orelse break false;
        } else false;
        if (goes and !protect.contains(u)) try gone.put(u, {});
    }
}

/// Delete every blob no generation, journal or quarantined file names.
pub fn collect(arena: std.mem.Allocator, io: Io, store: Store) !void {
    var none = std.StringHashMap(void).init(arena);
    const doomed = try unreferenced(arena, io, store, &none);
    var dir = Io.Dir.cwd().openDir(io, store.blobs, .{}) catch return;
    defer dir.close(io);
    for (doomed) |name| dir.deleteFile(io, name) catch {};
}

/// Every blob no generation, journal or quarantined file names, the files
/// `skip` names left out; none when one of them cannot be read.
fn unreferenced(arena: std.mem.Allocator, io: Io, store: Store, skip: *const std.StringHashMap(void)) ![]const []const u8 {
    var keep = std.StringHashMap(void).init(arena);
    for ([_][]const u8{ store.gen, store.pending, store.quarantine }) |dir_path| {
        var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (e.kind != .file) continue;
            if (std.mem.eql(u8, dir_path, store.gen) and skip.contains(e.name)) continue;
            const bytes = Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(arena, &.{ dir_path, e.name }), arena, .limited(256 * 1024 * 1024)) catch return &.{};
            try hexTokens(arena, bytes, &keep);
        }
    }
    var dir = Io.Dir.cwd().openDir(io, store.blobs, .{ .iterate = true }) catch return &.{};
    defer dir.close(io);
    var doomed: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        if (generation.parseHex(e.name) == null) continue;
        if (!keep.contains(e.name)) try doomed.append(arena, try arena.dupe(u8, e.name));
    }
    return doomed.items;
}

/// Every run of 64 lowercase hex digits in `bytes`.
fn hexTokens(arena: std.mem.Allocator, bytes: []const u8, out: *std.StringHashMap(void)) !void {
    var i: usize = 0;
    while (i < bytes.len) {
        if (!isLowerHex(bytes[i])) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < bytes.len and isLowerHex(bytes[i])) i += 1;
        if (i - start == 64) try out.put(try arena.dupe(u8, bytes[start..i]), {});
    }
}

fn isLowerHex(c: u8) bool {
    return (c >= '0' and c <= '9') or (c >= 'a' and c <= 'f');
}

test "prune: keeps the newest, never current, and an undo chain goes with what it undoes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var gens: std.ArrayList(Listed) = .empty;
    const h = @import("../apply/applied.zig").contentHashHex("c");
    for ([_]struct { []const u8, generation.Kind, ?[]const u8 }{
        .{ "20260101T000000Z", .apply, null },
        .{ "20260101T000001Z", .rollback, "20260101T000000Z" },
        .{ "20260101T000002Z", .rollback, "20260101T000001Z" },
        .{ "20260101T000003Z", .apply, null },
        .{ "20260101T000004Z", .rollback, "20250101T000000Z" },
    }) |c| {
        var g: Generation = .{ .id = c[0], .kind = c[1], .run_kind = c[1], .undoes = c[2] };
        try g.displaced.put(a, "f", .{ .type = .file, .blob = h });
        try gens.append(a, .{ .id = c[0], .gen = g });
    }
    var protect = std.StringHashMap(void).init(a);
    var gone = std.StringHashMap(void).init(a);
    try prune(a, gens.items, 2, &protect, &gone);
    try std.testing.expectEqual(@as(usize, 0), gone.count());
    try prune(a, gens.items, 1, &protect, &gone);
    try std.testing.expectEqual(@as(usize, 3), gone.count());
    try std.testing.expect(gone.contains("20260101T000002Z"));
    try std.testing.expect(!gone.contains("20260101T000004Z"));
    gone.clearRetainingCapacity();
    try protect.put("20260101T000000Z", {});
    try prune(a, gens.items, 1, &protect, &gone);
    try std.testing.expectEqual(@as(usize, 0), gone.count());
}

test "collect: nothing is deleted while a generation does not parse, nor any blob a quarantined file names" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const store = try Store.init(a, try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "state" }));
    const blob = @import("blob.zig");
    const kept = try blob.put(a, io, store.blobs, "kept");
    const named = try blob.put(a, io, store.blobs, "named by quarantine");
    const loose = try blob.put(a, io, store.blobs, "loose");
    var g: Generation = .{ .id = "20260101T000000Z", .kind = .apply, .run_kind = .apply };
    try g.residue.put(a, "/p", kept);
    try recovery.writeGeneration(a, io, store, g);
    try @import("durable.zig").writeFile(io, store.current, "20260101T000000Z\n");
    try @import("durable.zig").makeDir(io, store.quarantine);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ store.quarantine, "x.jsonl" }), .data = try std.fmt.allocPrint(a, "{{\"blob\":\"{s}\"}}\n", .{&named}) });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try store.genPath(a, "20260101T000001Z"), .data = "{ torn" });

    _ = try afterCommit(a, io, store, null, true);
    for ([_]generation.Hex{ kept, named, loose }) |h| try std.testing.expect(try blob.get(a, io, store.blobs, h) != null);

    try Io.Dir.cwd().deleteFile(io, try store.genPath(a, "20260101T000001Z"));
    _ = try afterCommit(a, io, store, null, true);
    try std.testing.expect(try blob.get(a, io, store.blobs, kept) != null);
    try std.testing.expect(try blob.get(a, io, store.blobs, named) != null);
    try std.testing.expect(try blob.get(a, io, store.blobs, loose) == null);
}

test "afterCommit: the generation current was before this commit keeps its blobs and is not pruned by it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const store = try Store.init(a, try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "state" }));
    const blob = @import("blob.zig");
    const old = try blob.put(a, io, store.blobs, "old");
    const new = try blob.put(a, io, store.blobs, "new");
    var g1: Generation = .{ .id = "20260101T000000Z", .kind = .apply, .run_kind = .apply };
    try g1.displaced.put(a, "f", .{ .type = .file, .blob = old });
    try recovery.writeGeneration(a, io, store, g1);
    var g2: Generation = .{ .id = "20260101T000001Z", .parent = g1.id, .kind = .apply, .run_kind = .apply };
    try g2.displaced.put(a, "f", .{ .type = .file, .blob = new });
    try recovery.writeGeneration(a, io, store, g2);
    try @import("durable.zig").writeFile(io, store.current, "20260101T000001Z 20260101T000000Z\n");
    _ = try afterCommit(a, io, store, 1, true);
    try std.testing.expect(try recovery.readGeneration(a, io, store, g1.id, null) != null);
    try std.testing.expect(try blob.get(a, io, store.blobs, old) != null);
    var g3: Generation = .{ .id = "20260101T000002Z", .parent = g2.id, .kind = .apply, .run_kind = .apply };
    try g3.displaced.put(a, "f", .{ .type = .file, .blob = new });
    try recovery.writeGeneration(a, io, store, g3);
    try @import("durable.zig").writeFile(io, store.current, "20260101T000002Z 20260101T000001Z\n");
    _ = try afterCommit(a, io, store, 1, true);
    try std.testing.expect(try recovery.readGeneration(a, io, store, g1.id, null) == null);
    try std.testing.expect(try blob.get(a, io, store.blobs, old) == null);
}

test "afterCommit: while a reader holds the readers lock nothing is pruned or collected, and that is no error; without one, it is" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const store = try Store.init(a, try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "state" }));
    const blob = @import("blob.zig");
    const loose = try blob.put(a, io, store.blobs, "loose");
    try recovery.writeGeneration(a, io, store, .{ .id = "20260101T000000Z", .kind = .apply, .run_kind = .apply });
    try recovery.writeGeneration(a, io, store, .{ .id = "20260101T000001Z", .parent = "20260101T000000Z", .kind = .apply, .run_kind = .apply });
    try recovery.writeGeneration(a, io, store, .{ .id = "20260101T000002Z", .parent = "20260101T000001Z", .kind = .apply, .run_kind = .apply });
    try @import("durable.zig").writeFile(io, store.current, "20260101T000002Z 20260101T000001Z\n");

    const reader = try lock.foreignReader(io, store.readers);
    _ = try afterCommit(a, io, store, 1, true);
    try std.testing.expect(try recovery.readGeneration(a, io, store, "20260101T000000Z", null) != null);
    try std.testing.expect(try blob.get(a, io, store.blobs, loose) != null);
    reader.release();

    _ = try afterCommit(a, io, store, 1, true);
    try std.testing.expect(try recovery.readGeneration(a, io, store, "20260101T000000Z", null) == null);
    try std.testing.expect(try blob.get(a, io, store.blobs, loose) == null);
}

test "stripRecords: every generation's records go, its link residue with them, and what it displaced stays" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const store = try Store.init(a, try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "state" }));
    const h = @import("../apply/applied.zig").contentHashHex("x");
    var g: Generation = .{ .id = "20260101T000000Z", .kind = .apply, .run_kind = .apply };
    try g.link_residue.put(a, "/h/lnk", .{ .sha256 = h, .secret = true });
    try g.displaced.put(a, "old", .{ .type = .link, .target = "/legacy" });
    try recovery.writeGeneration(a, io, store, g);
    try @import("durable.zig").writeFile(io, store.current, "20260101T000000Z\n");
    try stripRecords(a, io, store, null);
    const back = (try recovery.readGeneration(a, io, store, g.id, null)).?;
    try std.testing.expectEqual(@as(usize, 0), back.link_residue.count());
    try std.testing.expectEqualStrings("/legacy", back.displaced.get("old").?.target.?);
}
