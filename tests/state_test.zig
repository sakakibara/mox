//! What mox persists about what it applied, through the CLI: the lock,
//! recovery, rollback over generations, retention and uninstall.

const std = @import("std");
const builtin = @import("builtin");
const mox = @import("mox");

const Io = std.Io;
const testutil = @import("testutil.zig");
const Harness = testutil.Harness;
const tilde = testutil.tilde;

fn setup(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir) !Harness {
    return testutil.setup(a, io, tmp, .{ .create_repo_src = true });
}

fn setupEnv(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, env: []const testutil.EnvPair) !Harness {
    return testutil.setup(a, io, tmp, .{ .create_repo_src = true, .extra_env = env });
}

fn writeRepo(io: Io, tmp: *std.testing.TmpDir, sub: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(sub)) |parent| try tmp.dir.createDirPath(io, parent);
    try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = content });
}

fn read(io: Io, a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn statePath(h: Harness, parts: []const []const u8) ![]const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    try all.append(h.a, h.state);
    try all.appendSlice(h.a, parts);
    return std.fs.path.join(h.a, all.items);
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// A kernel lock on the state's lock file, as another mox would hold it,
/// with a holder line in this version's form.
const HeldLock = struct {
    file: Io.File,
    io: Io,

    fn take(h: Harness, command: []const u8) !HeldLock {
        try testutil.markState(h);
        const path = try statePath(h, &.{"mox.lock"});
        const f = try Io.Dir.cwd().createFile(h.io, path, .{ .read = true, .truncate = false });
        if (!try mox.state.lock.lockAsHolder(h.io, f)) return error.LockTaken;
        const line = try std.fmt.allocPrint(h.a, "{d} - 00000000-0000-0000-0000-000000000000 {s}\n", .{ pid(), command });
        try f.writePositionalAll(h.io, line, 0);
        try f.setLength(h.io, line.len);
        return .{ .file = f, .io = h.io };
    }

    fn drop(l: HeldLock) void {
        mox.state.lock.unlockAsHolder(l.io, l.file);
        l.file.close(l.io);
    }
};

fn pid() u32 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    return @intCast(std.c.getpid());
}

test "lock: another mox's lock refuses a run with its pid and command, and removing the file is not offered" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "x\n");

    const held = try HeldLock.take(h, "holder-test");
    defer held.drop();
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "lock held by {d} (holder-test); wait\n", .{pid()}), r.err);
    try std.testing.expect(!exists(io, try h.liveOf(".zshrc")));
}

test "lock: the lock file stays after a run, empty" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "x\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("", try read(io, a, try statePath(h, &.{"mox.lock"})));
}

test "lock: private retire takes the lock, its dry run reads without it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try testutil.markState(h);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "x\n");
    try writeRepo(io, &tmp, "state/private/.p", "p\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    const held = try HeldLock.take(h, "holder-test");
    defer held.drop();
    const dry = try h.run(&.{ "mox", "private", "retire", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    const real = try h.run(&.{ "mox", "private", "retire" });
    try std.testing.expect(real.rc != 0);
    try std.testing.expect(contains(real.err, "lock held by"));
}

test "lock: a daemon a setup script leaves running does not keep the lock" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "x\n");
    try writeRepo(io, &tmp, "repo/scripts/pre/00-daemon.sh", "#!/bin/sh\nsleep 5 >/dev/null 2>&1 &\n");
    const script = try std.fs.path.join(a, &.{ h.repo, "scripts", "pre", "00-daemon.sh" });
    const z = try a.dupeSentinel(u8, script, 0);
    _ = std.c.chmod(z.ptr, 0o755);
    _ = try h.run(&.{ "mox", "apply" });
    const after = try HeldLock.take(h, "after");
    after.drop();
}

/// Every file under `dir`, by relative path, with its bytes.
fn treeOf(a: std.mem.Allocator, io: Io, dir: []const u8) !std.StringArrayHashMapUnmanaged([]const u8) {
    var out: std.StringArrayHashMapUnmanaged([]const u8) = .empty;
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return out;
    defer d.close(io);
    var w = try d.walk(a);
    defer w.deinit();
    while (try w.next(io)) |e| {
        if (e.kind != .file) continue;
        try out.put(a, try a.dupe(u8, e.path), try d.readFileAlloc(io, e.path, a, .limited(1 << 22)));
    }
    return out;
}

test "state: an apply that fails after finding the private layer still records that this part expects one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try testutil.markState(h);
    try writeRepo(io, &tmp, "state/private/.p", "p\n");
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try tmp.dir.symLink(io, "/nonexistent", "repo/src/.link", .{});
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    const d = try testutil.dumpOf(h);
    try std.testing.expect(d.expects_private[0]);
}

/// `h` with its state directory at `state`.
fn withState(h: Harness, state: []const u8) !Harness {
    const m = try h.a.create(std.process.Environ.Map);
    m.* = try h.env.createMap(h.a);
    try m.put("MOX_STATE_DIR", state);
    var out = h;
    out.env = .{ .map = m };
    out.state = state;
    return out;
}

test "state directory: one spelled ending in `.` or `..` is the directory it names" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_][]const u8{ "/.", "/coupling/.." }) |suffix| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const real = try setup(a, io, &tmp);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=2\n");
        try Io.Dir.cwd().createDirPath(io, try statePath(real, &.{"coupling"}));
        const h = try withState(real, try std.mem.concat(a, u8, &.{ real.state, suffix }));
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try std.testing.expect(exists(io, try statePath(real, &.{ "v2", "current" })));
        try std.testing.expect(exists(io, try statePath(real, &.{".mox-state"})));
    }
}

var raced_state: []const u8 = "";

test "ids: a run that trashed but changed no state keeps its id from the next run" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_CLOCK", .value = "1783671300" }});
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try writeRepo(io, &tmp, "repo/src/.b", "b\n");
    // .a was never applied: removing it trashes its source and records
    // nothing.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", ".a" })).rc);
    try std.testing.expect(exists(io, try statePath(h, &.{ "trash", "20260710T081500Z" })));
    try std.testing.expect(!exists(io, try statePath(h, &.{ "v2", "current" })));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(!std.mem.eql(u8, "20260710T081500Z", try currentId(h)));
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "state: an apply that wrote some files and failed others commits what it wrote" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.good", "g\n");
    // A FIFO at a managed live path fails that file.
    try writeRepo(io, &tmp, "repo/src/.bad", "b\n");
    const fifo = try a.dupeSentinel(u8, try h.liveOf(".bad"), 0);
    _ = mkfifo(fifo.ptr, 0o644);
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expectEqualStrings("g\n", try read(io, a, try h.liveOf(".good")));
    // Committed, not left to recovery: `current` names a generation that
    // records it, read without folding any journal, and none is pending.
    try std.testing.expect(exists(io, try statePath(h, &.{ "v2", "current" })));
    try std.testing.expect(try testutil.hasRecord(h, try h.liveOf(".good"), .file));
    var pending = try Io.Dir.cwd().openDir(io, try statePath(h, &.{ "v2", "pending" }), .{ .iterate = true });
    defer pending.close(io);
    var it = pending.iterate();
    try std.testing.expect((try it.next(io)) == null);
}

test "state: a generation a newer mox wrote is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "x\n");
    try writeRepo(io, &tmp, "state/v2/current", "20260101T000000Z\n");
    try writeRepo(io, &tmp, "state/v2/gen/20260101T000000Z.json", "{\"v\":4}");
    try testutil.markState(h);
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(contains(r.err, "state written by a newer mox (v4)"));
    try std.testing.expect(!exists(io, try h.liveOf(".zshrc")));
}

test "state: an apply whose commit finds the state changed exits 2, runs no post script and reports no success" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    const marker = try std.fs.path.join(a, &.{ h.root, "post-ran" });
    const current = try statePath(h, &.{ "v2", "current" });
    try writeRepo(io, &tmp, "repo/scripts/pre/00-move.sh", try std.fmt.allocPrint(a, "#!/bin/sh\nprintf '20000101T000000Z\\n' > '{s}'\n", .{current}));
    try writeRepo(io, &tmp, "repo/scripts/post/00-mark.sh", try std.fmt.allocPrint(a, "#!/bin/sh\ntouch '{s}'\n", .{marker}));
    for ([_][]const u8{ "pre/00-move.sh", "post/00-mark.sh" }) |rel| {
        const z = try a.dupeSentinel(u8, try std.fs.path.join(a, &.{ h.repo, "scripts", rel }), 0);
        _ = std.c.chmod(z.ptr, 0o755);
    }
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(contains(r.err, "the state changed while this run held its lock"));
    try std.testing.expect(!contains(r.out, "Applied:"));
    try std.testing.expect(!exists(io, marker));
}

var moved_current: []const u8 = "";

test "state: an uninstall whose commit finds the state changed exits 2 and strips nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const gen = try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{try currentId(h)}) });
    moved_current = try statePath(h, &.{ "v2", "current" });
    mox.state.recovery.before_commit_point = struct {
        fn move(io_: Io) void {
            mox.state.recovery.before_commit_point = null;
            Io.Dir.cwd().writeFile(io_, .{ .sub_path = moved_current, .data = "20000101T000000Z\n" }) catch unreachable;
        }
    }.move;
    defer mox.state.recovery.before_commit_point = null;
    const r = try h.run(&.{ "mox", "uninstall" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(contains(r.err, "the state changed while this run held its lock"));
    try std.testing.expect(contains(try read(io, a, gen), ".zshrc"));
}

/// An owned TOML target applied once, its owned record's canonical blob
/// then deleted, beside a plain file.
fn ownedWithoutCanonical(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, h: Harness) ![]const u8 {
    try writeRepo(io, tmp, "repo/src/app.toml", "# mox: own a\n[a]\nk = 1\n");
    try writeRepo(io, tmp, "repo/src/.plain", "p1\n");
    try writeRepo(io, tmp, "home/app.toml", "[a]\nk = 0\n\n[b]\nx = 1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    const store = try mox.state.Store.init(a, h.state);
    const g = (try mox.state.recovery.readGeneration(a, io, store, try currentId(h), null)).?;
    const hex = g.paths.get(try h.liveOf("app.toml")).?.owned.?.canonical_blob.?;
    const blob = try statePath(h, &.{ "v2", "blobs", &hex });
    try Io.Dir.cwd().deleteFile(io, blob);
    return blob;
}

test "state: an owned record whose canonical blob is gone is an error naming it, never a first contact" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const blob = try ownedWithoutCanonical(a, io, &tmp, h);
    const remedy = try tilde(a, "mox apply --overwrite ~/app.toml");

    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), s.rc);
    try std.testing.expect(contains(s.out, blob) or contains(s.err, blob));
    try std.testing.expect(contains(s.out, remedy) or contains(s.err, remedy));

    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(contains(d.out, blob) or contains(d.err, blob));

    const doc = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(contains(doc.out, blob));

    // apply fails that file only: the other still writes, and the owned
    // target is neither patched nor written whole.
    try writeRepo(io, &tmp, "repo/src/.plain", "p2\n");
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own a\n[a]\nk = 2\n");
    const before = try read(io, a, try h.liveOf("app.toml"));
    const ap = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), ap.rc);
    try std.testing.expect(contains(ap.err, blob));
    try std.testing.expectEqualStrings("p2\n", try read(io, a, try h.liveOf(".plain")));
    try std.testing.expectEqualStrings(before, try read(io, a, try h.liveOf("app.toml")));

    try testutil.gitTracked(io, a, h.repo);
    const c = try h.run(&.{ "mox", "commit", "--yes" });
    try std.testing.expect(contains(c.out, blob) or contains(c.err, blob));

    // The remedy as printed writes the owned keys again and records them.
    const fixed = try h.run(&.{ "mox", "apply", "--overwrite", try h.liveOf("app.toml") });
    try std.testing.expectEqual(@as(u8, 0), fixed.rc);
    try std.testing.expect(contains(try read(io, a, try h.liveOf("app.toml")), "k = 2"));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "status" })).rc);
}

test "state: rollback re-patches an owned target whose record lost its canonical blob, never restoring it whole" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    _ = try ownedWithoutCanonical(a, io, &tmp, h);
    try writeRepo(io, &tmp, "home/app.toml", "[a]\nk = 1\n\n[b]\nx = 2\n");
    _ = try h.run(&.{ "mox", "rollback" });
    const live = try read(io, a, try h.liveOf("app.toml"));
    try std.testing.expect(contains(live, "x = 2"));
}

/// The id `current` names.
const currentId = testutil.currentId;

test "state: a torn current generation falls back to its parent with a warning, and writes go on; doctor --fix moves it aside" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_CLOCK", .value = "1783671300" }});
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const torn = try currentId(h);
    try writeRepo(io, &tmp, try std.fmt.allocPrint(a, "state/v2/gen/{s}.json", .{torn}), "{ torn");

    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(contains(s.err, try std.fmt.allocPrint(a, "generation {s} cannot be read", .{torn})));
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v3\n");
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("v3\n", try read(io, a, try h.liveOf(".zshrc")));

    try testutil.gitTracked(io, a, h.repo);
    const fix = try h.run(&.{ "mox", "doctor", "--fix" });
    try std.testing.expect(contains(fix.out, "quarantine"));
    try std.testing.expect(!exists(io, try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{torn}) })));
}

test "state: doctor shows a current generation that cannot be read, and --fix makes current name a readable one" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |missing| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_CLOCK", .value = "1783671300" }});
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        const torn = try currentId(h);
        const gen = try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{torn}) });
        if (missing) try Io.Dir.cwd().deleteFile(io, gen) else try Io.Dir.cwd().writeFile(io, .{ .sub_path = gen, .data = "{ torn" });
        try testutil.gitTracked(io, a, h.repo);

        const report = try h.run(&.{ "mox", "doctor" });
        try std.testing.expectEqual(@as(u8, 1), report.rc);
        try std.testing.expect(contains(report.out, torn));
        _ = try h.run(&.{ "mox", "doctor", "--fix" });
        try std.testing.expect(!std.mem.eql(u8, torn, try currentId(h)));
        const s = try h.run(&.{ "mox", "status" });
        try std.testing.expect(!contains(s.err, "cannot be read"));
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "doctor" })).rc);
    }
}

test "state: an exhausted chain reads as empty with a warning, refuses writes, and doctor --fix starts over" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "state/v2/current", "not an id\n");

    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(contains(s.err, "`current` cannot be parsed; the state reads as empty, and every command that writes refuses until `mox doctor --fix`"));
    const w = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), w.rc);
    try std.testing.expect(contains(w.err, "mox doctor --fix"));
    try testutil.gitTracked(io, a, h.repo);
    _ = try h.run(&.{ "mox", "doctor", "--fix" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
}

/// A journal a run of `kind` left when it died, made against the current
/// generation, displacing `rel`.
fn deadJournal(h: Harness, kind: mox.state.generation.Kind, rel: []const u8) ![]const u8 {
    const d = try mox.state.draft.testDraft(h.a, h.io, h.state);
    d.base = try read(h.io, h.a, try statePath(h, &.{ "v2", "current" }));
    d.loaded = mox.state.recovery.parseCurrent(d.base).?.id;
    d.run_kind = kind;
    try d.saveWithMode(h.home, try h.liveOf(rel), "displaced\n", 0o644);
    const id = d.run_id.?;
    d.jnl.?.close(h.io);
    return id;
}

test "state: a recovered rollback is not picked as the newest snapshot" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zshrc", .data = "mine\n" });
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    const ids = try testutil.snapshotIds(h);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    _ = try deadJournal(h, .rollback, ".zshrc");
    const r = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.err, try std.fmt.allocPrint(a, "rolling back the newest snapshot, {s}", .{ids[0]})));
    try std.testing.expectEqualStrings("mine\n", try read(io, a, try h.liveOf(".zshrc")));
}

test "state: doctor --fix on an exhausted chain quarantines a dead journal and reports it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const jid = try deadJournal(h, .apply, ".other");
    const cur = mox.state.recovery.parseCurrent(try read(io, a, try statePath(h, &.{ "v2", "current" }))).?;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{cur.id}) }), .data = "{ torn" });
    const fix = try h.run(&.{ "mox", "doctor", "--fix" });
    const jname = try std.fmt.allocPrint(a, "{s}.v3.jsonl", .{jid});
    try std.testing.expect(contains(fix.out, jname) or contains(fix.err, jname));
    try std.testing.expect(!exists(io, try statePath(h, &.{ "v2", "pending", jname })));
    try std.testing.expect(exists(io, try statePath(h, &.{ "v2", "quarantine", jname })));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
}

test "state: v2/ with generations but no current refuses as an exhausted chain" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try statePath(h, &.{ "v2", "current" }));
    const w = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), w.rc);
    try std.testing.expect(contains(w.err, "holds generations but no current one; the state reads as empty, and every command that writes refuses until `mox doctor --fix`"));
}

test "state: an unreadable current generation names it, and with its parent unreadable too names both" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const cur = mox.state.recovery.parseCurrent(try read(io, a, try statePath(h, &.{ "v2", "current" }))).?;
    const parent = cur.parent.?;
    const tear = struct {
        fn at(hh: Harness, aa: std.mem.Allocator, id: []const u8) !void {
            try Io.Dir.cwd().writeFile(hh.io, .{ .sub_path = try statePath(hh, &.{ "v2", "gen", try std.fmt.allocPrint(aa, "{s}.json", .{id}) }), .data = "{ torn" });
        }
    };
    try tear.at(h, a, cur.id);
    try tear.at(h, a, parent);
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(contains(s.err, try std.fmt.allocPrint(a, "generations {s} and {s} cannot be read; the state reads as empty, and every command that writes refuses until `mox doctor --fix`", .{ cur.id, parent })));
    try std.testing.expect(!contains(s.err, "every one before it"));
}

test "state: an unreadable current generation with no parent names it alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const cur = mox.state.recovery.parseCurrent(try read(io, a, try statePath(h, &.{ "v2", "current" }))).?;
    try std.testing.expect(cur.parent == null);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{cur.id}) }), .data = "{ torn" });
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(contains(s.err, try std.fmt.allocPrint(a, "generation {s} cannot be read; the state reads as empty, and every command that writes refuses until `mox doctor --fix`", .{cur.id})));
}

test "snapshot: mox snapshot <id> lists every entry, and a refused restore names where its content is" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const ids = try testutil.snapshotIds(h);
    const listed = try h.run(&.{ "mox", "snapshot", ids[0] });
    try std.testing.expectEqual(@as(u8, 0), listed.rc);
    const blob_path = try statePath(h, &.{ "v2", "blobs", &mox.apply.applied.contentHashHex("v1\n") });
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, ".zshrc file {s}\n", .{blob_path}), listed.out);

    // A symlink the user made where the snapshot has a file.
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".zshrc"));
    try Io.Dir.cwd().symLink(io, "/tmp/elsewhere", try h.liveOf(".zshrc"), .{});
    const rb = try h.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, try std.fmt.allocPrint(a, "the snapshot copy is at {s}", .{blob_path})));
}

test "snapshot: a refused link restore names the target the link held, not a copy" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try tmp.dir.symLink(io, "/tmp/mox-held-target", "home/.lnk", .{});
    try writeRepo(io, &tmp, "repo/src/.lnk", "/tmp/mox-new-target\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".lnk\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".lnk"));
    try Io.Dir.cwd().symLink(io, "/tmp/mox-user-target", try h.liveOf(".lnk"), .{});
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, "; link -> /tmp/mox-held-target)"));
    try std.testing.expect(!contains(rb.err, "snapshot copy is at /tmp/mox-held-target"));
}

test "snapshot: a missing displaced blob refuses that restore, naming the path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    _ = try h.run(&.{ "mox", "apply" });
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    _ = try h.run(&.{ "mox", "apply" });
    try Io.Dir.cwd().deleteFile(io, try statePath(h, &.{ "v2", "blobs", &mox.apply.applied.contentHashHex("v1\n") }));
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, try tilde(a, "~/.zshrc")));
    try std.testing.expectEqualStrings("v2\n", try read(io, a, try h.liveOf(".zshrc")));
}

test "snapshot: a run that displaced only an empty directory is listed, counted and rolled back" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try tmp.dir.createDirPath(io, "home/.config/app");
    try writeRepo(io, &tmp, "repo/src/.config/app", "/tmp/somewhere\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".config/app\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    const ids = try testutil.snapshotIds(h);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".config/app"));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    const st = try Io.Dir.cwd().statFile(io, try h.liveOf(".config/app"), .{ .follow_symlinks = false });
    try std.testing.expect(st.kind == .directory);
}

test "ids: two removes in one second keep both backups" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_CLOCK", .value = "1783671300" }});
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try writeRepo(io, &tmp, "repo/src/.b", "b\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", ".a" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", ".b" })).rc);
    var trash = try Io.Dir.cwd().openDir(io, try statePath(h, &.{"trash"}), .{ .iterate = true });
    defer trash.close(io);
    var n: usize = 0;
    var it = trash.iterate();
    while (try it.next(io)) |_| n += 1;
    try std.testing.expectEqual(@as(usize, 2), n);
}

test "retention: under a clock that moved backwards, the new generation is kept" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setupEnv(a, io, &tmp, &.{ .{ .name = "MOX_TEST_CLOCK", .value = "1783671300" }, .{ .name = "MOX_SNAPSHOT_RETENTION", .value = "1" } });
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    _ = try h.run(&.{ "mox", "apply" });
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    _ = try h.run(&.{ "mox", "apply" });
    const later = try a.create(std.process.Environ.Map);
    later.* = try h.env.createMap(a);
    try later.put("MOX_TEST_CLOCK", "1700000000");
    h.env = .{ .map = later };
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v3\n");
    _ = try h.run(&.{ "mox", "apply" });
    const ids = try testutil.snapshotIds(h);
    try std.testing.expectEqual(@as(usize, 2), ids.len);
    try std.testing.expect(try testutil.snapshotHolds(h, ids[1], ".zshrc", "v2\n"));
}

test "uninstall: records and flags are forgotten, the history is kept, and the records' blobs go" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=1\n");
    try writeRepo(io, &tmp, "home/.zshrc", "old\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(exists(io, try statePath(h, &.{ "v2", "blobs", &mox.apply.applied.contentHashHex("export A=1\n") })));
    const r = try h.run(&.{ "mox", "uninstall" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.out, "(preserved; delete manually or re-run with --purge-snapshots)"));
    const d = try testutil.dumpOf(h);
    try std.testing.expectEqual(@as(usize, 0), d.paths.len);
    try std.testing.expectEqual(@as(usize, 1), d.generations.len);
    // The cache and provenance blobs of the records went with them.
    try std.testing.expect(!exists(io, try statePath(h, &.{ "v2", "blobs", &mox.apply.applied.contentHashHex("export A=1\n") })));
}

test "doctor: a provenance rebuild of a secret-bearing composition nulls the content cache" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok" }});
    try writeRepo(io, &tmp, "repo/src/.envrc", "export A=1\n");
    _ = try h.run(&.{ "mox", "apply" });
    try writeRepo(io, &tmp, "repo/src/.envrc", "export A=1\nexport T=<secret:env:MOX_TEST_TOKEN>\n");
    _ = try h.run(&.{ "mox", "apply" });
    try testutil.gitTracked(io, a, h.repo);
    _ = try h.run(&.{ "mox", "doctor", "--fix", "--rebuild-provenance" });
    try std.testing.expect((try testutil.dumpOf(h)).path(try h.liveOf(".envrc")).?.file.?.cache == null);
}

const Reach = struct { line: usize, what: []const u8 };

/// Every reference in Zig source `text`, outside comments, to the store
/// type, a draft's `.store` field (spelled `.store`, `. store`, `.@"store"`
/// or `@field(x, "store")`), the store's id directories or its directory
/// name, and every string literal naming a path under `v2/`. `.store(` is
/// an atomic's method and `coupling.store`
/// another module.
fn storeReaches(a: std.mem.Allocator, text: []const u8) ![]const Reach {
    var out: std.ArrayList(Reach) = .empty;
    var i: usize = 0;
    var line: usize = 1;
    var prev_ident: []const u8 = "";
    while (i < text.len) {
        const c = text[i];
        if (c == '\n') {
            line += 1;
            i += 1;
        } else if (std.mem.startsWith(u8, text[i..], "//")) {
            while (i < text.len and text[i] != '\n') i += 1;
        } else if (std.mem.startsWith(u8, text[i..], "\\\\")) {
            const start = i + 2;
            while (i < text.len and text[i] != '\n') i += 1;
            if (namesStorePath(text[start..i])) try out.append(a, .{ .line = line, .what = "a path under the store" });
        } else if (c == '"' or c == '\'') {
            const start = i + 1;
            i += 1;
            while (i < text.len and text[i] != c and text[i] != '\n') : (i += 1) {
                if (text[i] == '\\') i += 1;
            }
            const body = text[start..@min(i, text.len)];
            i += 1;
            if (c == '"' and namesStorePath(body)) try out.append(a, .{ .line = line, .what = "a path under the store" });
            // `.@"store"`, a quoted identifier.
            if (c == '"' and start >= 2 and text[start - 2] == '@' and std.mem.eql(u8, body, "store") and dotBefore(text, start - 2) and !calledAt(text, i))
                try out.append(a, .{ .line = line, .what = ".store" });
        } else if (c == '@' and std.mem.startsWith(u8, text[i..], "@field")) {
            const close = std.mem.indexOfScalarPos(u8, text, i, ')') orelse text.len;
            const args = text[i..close];
            if (std.mem.indexOf(u8, args, "\"store\"") != null) try out.append(a, .{ .line = line, .what = ".store" });
            i += "@field".len;
        } else if (std.ascii.isAlphabetic(c) or c == '_') {
            const start = i;
            while (i < text.len and (std.ascii.isAlphanumeric(text[i]) or text[i] == '_')) i += 1;
            const ident = text[start..i];
            const what: ?[]const u8 = if (std.mem.eql(u8, ident, "Store") or std.mem.eql(u8, ident, "idDirs") or std.mem.eql(u8, ident, "store_dir_name"))
                ident
            else if (dotBefore(text, start) and std.mem.eql(u8, ident, "store") and !calledAt(text, i) and !std.mem.eql(u8, prev_ident, "coupling"))
                ".store"
            else
                null;
            if (what) |w| try out.append(a, .{ .line = line, .what = w });
            prev_ident = ident;
        } else i += 1;
    }
    return out.items;
}

/// A `.` before `at`, spaces between allowed.
fn dotBefore(text: []const u8, at: usize) bool {
    var j = at;
    while (j > 0 and (text[j - 1] == ' ' or text[j - 1] == '\t')) j -= 1;
    return j > 0 and text[j - 1] == '.' and !(j > 1 and text[j - 2] == '.');
}

/// A call's `(` at `at`, spaces before it allowed.
fn calledAt(text: []const u8, at: usize) bool {
    var j = at;
    while (j < text.len and text[j] == ' ') j += 1;
    return j < text.len and text[j] == '(';
}

/// The literal body names a path under `v2/`, either separator.
fn namesStorePath(body: []const u8) bool {
    for ([_][]const u8{ "v2/", "v2\\" }) |n| {
        var from: usize = 0;
        while (std.mem.indexOfPos(u8, body, from, n)) |at| : (from = at + 1) {
            if (at == 0 or !(std.ascii.isAlphanumeric(body[at - 1]) or body[at - 1] == '_' or body[at - 1] == '-')) return true;
        }
    }
    return false;
}

test "storeReaches: names the store and a draft's store, never a literal, a comment, an atomic's store or the coupling store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\const s = try mox.state.Store.init(a, dir);
        \\x(st.store);
        \\_ = d.store.idDirs();
        \\// a Store in a comment, st.store too, and "v2/gen"
        \\const t = ".DS_Store st.store";
        \\flag.store(true, .release);
        \\try mox.coupling.store.saveGraph(a);
        \\
    ;
    const got = try storeReaches(a, src);
    try std.testing.expectEqual(@as(usize, 4), got.len);
    try std.testing.expectEqualStrings("Store", got[0].what);
    try std.testing.expectEqual(@as(usize, 2), got[1].line);
    try std.testing.expectEqualStrings("idDirs", got[3].what);
}

test "storeReaches: a path under v2/ in a literal, and every other spelling of a draft's store" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const forms = [_][]const u8{
        "const p = \"v2/gen\";\n",
        "const p = \"state\\\\v2\\\\blobs\";\n",
        "const p =\n    \\\\v2/current\n;\n",
        "x(@field(st, \"store\"));\n",
        "x(st.@\"store\");\n",
        "x(st. store);\n",
    };
    for (forms) |f| {
        const got = try storeReaches(a, f);
        if (got.len != 1) {
            std.debug.print("not caught once: {s}", .{f});
            return error.TestUnexpectedResult;
        }
    }
    for ([_][]const u8{ "const p = \"nav2/x\";\n", "const p = \"v20/x\";\n", "for (xs) |x| x.store(1, .release);\n", "const r = a..store;\n" }) |f| {
        try std.testing.expectEqual(@as(usize, 0), (try storeReaches(a, f)).len);
    }
}

test "allowlist: no file outside src/state/ names a path of the state store or reaches into it" {
    // A string literal equal to a store name is a path into the store, unless
    // listed here as a use that is not one.
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{ "v2", "gen", "blobs", "pending", "quarantine", "current", "mox.lock" };
    const allowed = [_]struct { []const u8, []const u8, usize }{};
    var src = Io.Dir.cwd().openDir(io, "src", .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return error.SkipZigTest,
        else => return e,
    };
    defer src.close(io);
    var bad = false;
    var walker = try src.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const rel = try std.mem.replaceOwned(u8, a, entry.path, "\\", "/");
        if (std.mem.startsWith(u8, rel, "state/")) continue;
        const file = try std.fmt.allocPrint(a, "src/{s}", .{rel});
        const text = try entry.dir.readFileAlloc(io, entry.basename, a, .limited(16 * 1024 * 1024));
        // The store, its paths and its directory name are the state API's.
        const reaches = try storeReaches(a, text);
        if (reaches.len > 0) {
            for (reaches) |r| std.debug.print("\n{s}:{d}: reaches into the state store ({s})\n", .{ file, r.line, r.what });
            bad = true;
        }
        for (names) |n| {
            const quoted = try std.fmt.allocPrint(a, "\"{s}\"", .{n});
            const count = std.mem.count(u8, text, quoted);
            var want: usize = 0;
            for (allowed) |al| if (std.mem.eql(u8, al[0], file) and std.mem.eql(u8, al[1], n)) {
                want = al[2];
            };
            if (count != want) {
                std.debug.print("\n{s}: {s} named {d} times, {d} listed\n", .{ file, quoted, count, want });
                bad = true;
            }
        }
    }
    try std.testing.expect(!bad);
}

test "uninstall: --purge-snapshots deletes the history of a state with no readable generation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "state/v2/current", "not an id\n");
    const kept = try h.run(&.{ "mox", "uninstall" });
    try std.testing.expectEqual(@as(u8, 2), kept.rc);
    try std.testing.expect(exists(io, try statePath(h, &.{"v2"})));
    const r = try h.run(&.{ "mox", "uninstall", "--purge-snapshots" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try statePath(h, &.{"v2"})));
}

test "uninstall: a state directory that is a symlink is uninstalled through it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setup(a, io, &tmp);
    try Io.Dir.cwd().createDirPath(io, h.state);
    try tmp.dir.symLink(io, h.state, "statelink", .{ .is_directory = true });
    h = try withState(h, try std.fs.path.join(a, &.{ h.root, "statelink" }));
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect((try testutil.dumpOf(h)).path(try h.liveOf(".zshrc")) != null);
    const r = try h.run(&.{ "mox", "uninstall" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try statePath(h, &.{"v2"})));
    try std.testing.expect((try testutil.dumpOf(h)).path(try h.liveOf(".zshrc")) == null);
}

test "state: mv and export run the start checks, refusing a state a newer mox wrote" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "x\n");
    try writeRepo(io, &tmp, "state/v2/current", "20260101T000000Z\n");
    try writeRepo(io, &tmp, "state/v2/gen/20260101T000000Z.json", "{\"v\":4}");
    try testutil.markState(h);
    const mv = try h.run(&.{ "mox", "mv", ".zshrc", ".zshrc2" });
    try std.testing.expectEqual(@as(u8, 2), mv.rc);
    try std.testing.expect(contains(mv.err, "state written by a newer mox (v4)"));
    try std.testing.expect(exists(io, try h.srcOf(".zshrc")));
    const out = try std.fs.path.join(a, &.{ h.root, "export-out" });
    const ex = try h.run(&.{ "mox", "export", out });
    try std.testing.expectEqual(@as(u8, 2), ex.rc);
    try std.testing.expect(contains(ex.err, "state written by a newer mox (v4)"));
}

fn generationIds(h: Harness) ![]const []const u8 {
    const inv = try mox.state.retention.inventory(h.a, h.io, try mox.state.Store.init(h.a, h.state));
    var out: std.ArrayList([]const u8) = .empty;
    for (inv.gens) |l| try out.append(h.a, l.id);
    return out.items;
}

fn hasId(ids: []const []const u8, id: []const u8) bool {
    for (ids) |i| if (std.mem.eql(u8, i, id)) return true;
    return false;
}

test "readers: a reader holding its lock across commits keeps the generation and blobs it reads, silently; once it is gone, the next commit collects them" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_SNAPSHOT_RETENTION", .value = "1" }});
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const read_id = try currentId(h);

    // Another mox reading: its readers lock, and the generation it loaded.
    const store = try mox.state.Store.init(a, h.state);
    const held = try mox.state.lock.foreignReader(io, store.readers);
    var released = false;
    defer if (!released) held.release();
    const reader = (try mox.state.open(a, io, .{ .state_dir = h.state, .origin = .explicit, .repo_dir = h.repo, .home = h.home, .writes = false, .locked = false })).ready.draft;
    mox.state.releaseReaders();
    for ([_][]const u8{ "v3\n", "v4\n" }) |v| {
        try writeRepo(io, &tmp, "repo/src/.zshrc", v);
        const r = try h.run(&.{ "mox", "apply" });
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(!contains(r.err, "reader") and !contains(r.err, "warning"));
    }
    try std.testing.expect(hasId(try generationIds(h), read_id));
    try std.testing.expectEqualStrings("v2\n", (try reader.readContent(try h.liveOf(".zshrc"))).?);

    held.release();
    released = true;
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v5\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(!hasId(try generationIds(h), read_id));
    try std.testing.expect((try reader.readContent(try h.liveOf(".zshrc"))) == null);
}

fn chmodPath(a: std.mem.Allocator, path: []const u8, mode: u32) !void {
    const z = try a.dupeSentinel(u8, path, 0);
    _ = std.c.chmod(z.ptr, @intCast(mode));
}

test "readers: a readers.lock that is only readable, and a state directory where it cannot be created, still let status read" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const readers = try statePath(h, &.{"readers.lock"});
    try std.testing.expect(exists(io, readers));

    try chmodPath(a, readers, 0o400);
    const ro = try h.run(&.{ "mox", "status" });
    try chmodPath(a, readers, 0o600);
    try std.testing.expectEqual(@as(u8, 0), ro.rc);
    try std.testing.expectEqualStrings("", ro.err);

    try Io.Dir.cwd().deleteFile(io, readers);
    try chmodPath(a, h.state, 0o500);
    const no_file = try h.run(&.{ "mox", "status" });
    try chmodPath(a, h.state, 0o700);
    try std.testing.expectEqual(@as(u8, 0), no_file.rc);
    try std.testing.expectEqualStrings("", no_file.err);
    try std.testing.expect(!exists(io, readers));
}

test "readers: a readers.lock that cannot be opened names its path and what to do, and a commit that cannot take it warns once" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const readers = try statePath(h, &.{"readers.lock"});

    try chmodPath(a, readers, 0o000);
    const st = try h.run(&.{ "mox", "status" });
    try chmodPath(a, readers, 0o600);
    try std.testing.expectEqual(@as(u8, 2), st.rc);
    try std.testing.expect(contains(st.err, readers));
    try std.testing.expect(contains(st.err, "chmod 600"));
    try std.testing.expect(!contains(st.err, "error: AccessDenied"));

    try Io.Dir.cwd().deleteFile(io, readers);
    try Io.Dir.cwd().createDirPath(io, readers);
    const dir = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 2), dir.rc);
    try std.testing.expect(contains(dir.err, readers));
    try std.testing.expect(contains(dir.err, "a file you own"));
    try Io.Dir.cwd().deleteTree(io, readers);

    mox.state.lock.forced_exclusive_failure = error.SystemResources;
    defer mox.state.lock.forced_exclusive_failure = null;
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    const ap = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), ap.rc);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ap.err, "warning:"));
    try std.testing.expect(contains(ap.err, readers));
    try std.testing.expect(!contains(ap.err, "SystemResources"));
    try std.testing.expect(contains(ap.err, "local filesystem"));
}

var raced_harness: ?Harness = null;
var unlocked_reads: usize = 0;
var locked_reads: usize = 0;

fn noteRead(io: Io, store: mox.state.Store) void {
    if (mox.state.lock.readersHeld(io, store.readers)) locked_reads += 1 else unlocked_reads += 1;
}

test "readers: a store created between a reader's start checks and its load is read only under its lock" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    raced_harness = h;
    defer raced_harness = null;
    defer mox.state.before_reader_load = null;
    defer mox.state.recovery.on_read_current = null;
    // status reads the private expectation first; snapshot opens the state
    // directly.
    for ([_][]const u8{ "status", "snapshot" }) |cmd| {
        Io.Dir.cwd().deleteTree(io, h.state) catch {};
        unlocked_reads = 0;
        locked_reads = 0;
        mox.state.recovery.on_read_current = null;
        mox.state.before_reader_load = struct {
            fn commitFirst(_: Io) void {
                mox.state.before_reader_load = null;
                const r = raced_harness.?.run(&.{ "mox", "apply" }) catch unreachable;
                std.testing.expectEqual(@as(u8, 0), r.rc) catch unreachable;
                mox.state.recovery.on_read_current = noteRead;
            }
        }.commitFirst;
        const r = try h.run(&.{ "mox", cmd });
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(mox.state.before_reader_load == null);
        try std.testing.expect(exists(io, try statePath(h, &.{ "v2", "current" })));
        try std.testing.expectEqual(@as(usize, 0), unlocked_reads);
    }
}

test "readers: every command that reads the state without writing it reads current under the readers lock" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try testutil.gitTracked(io, a, h.repo);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".zshrc"), .data = "v1\nedited\n" });
    const out = try std.fs.path.join(a, &.{ h.root, "export-out" });

    defer mox.state.recovery.on_read_current = null;
    const runs = [_][]const []const u8{
        &.{ "mox", "status" },
        &.{ "mox", "diff" },
        &.{ "mox", "snapshot" },
        &.{ "mox", "export", out },
        &.{ "mox", "doctor" },
        &.{ "mox", "apply", "--dry-run" },
        &.{ "mox", "commit", "--dry-run" },
        &.{ "mox", "private", "retire", "--dry-run" },
        &.{ "mox", "mv", ".zshrc", ".zshrc2" },
        &.{ "mox", "uninstall" },
    };
    var bad: usize = 0;
    for (runs) |argv| {
        unlocked_reads = 0;
        locked_reads = 0;
        mox.state.recovery.on_read_current = noteRead;
        _ = try h.run(argv);
        mox.state.recovery.on_read_current = null;
        if (unlocked_reads != 0 or locked_reads == 0) {
            std.debug.print("{s} {s}: {d} reads of current under the readers lock, {d} without\n", .{ argv[1], if (argv.len > 2) argv[2] else "", locked_reads, unlocked_reads });
            bad += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
}

test "readers: doctor says what a commit left for a reader, and stops once a commit deletes it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_SNAPSHOT_RETENTION", .value = "1" }});
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try testutil.gitTracked(io, a, h.repo);
    const clean = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(!contains(clean.out, "left for a reader"));

    const held = try mox.state.lock.foreignReader(io, try statePath(h, &.{"readers.lock"}));
    for ([_][]const u8{ "v2\n", "v3\n", "v4\n" }) |v| {
        try writeRepo(io, &tmp, "repo/src/.zshrc", v);
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    }
    held.release();
    const left = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(contains(left.out, "left for a reader"));
    try std.testing.expect(contains(left.out, "(pruning to 1)"));
    const left_rc = left.rc;

    try writeRepo(io, &tmp, "repo/src/.zshrc", "v5\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const after = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(!contains(after.out, "left for a reader"));
    try std.testing.expectEqual(after.rc, left_rc);
}

var waiting_on: ?mox.state.lock.Readers = null;
var waits: usize = 0;

/// The reader the test holds lets go once a step says it waits for it.
fn releaseWaitedOn(_: Io, _: []const u8) void {
    waits += 1;
    if (waiting_on) |r| r.release();
    waiting_on = null;
}

fn blobCount(h: Harness) !usize {
    var d = Io.Dir.cwd().openDir(h.io, try statePath(h, &.{ "v2", "blobs" }), .{ .iterate = true }) catch return 0;
    defer d.close(h.io);
    var n: usize = 0;
    var it = d.iterate();
    while (try it.next(h.io)) |e| if (e.kind == .file and e.name.len == 64) {
        n += 1;
    };
    return n;
}

test "readers: uninstall waits for a running reader, saying so once, then collects the records' blobs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(try blobCount(h) > 0);

    waits = 0;
    waiting_on = try mox.state.lock.foreignReader(io, try statePath(h, &.{"readers.lock"}));
    defer if (waiting_on) |r| r.release();
    mox.state.lock.before_readers_wait = releaseWaitedOn;
    defer mox.state.lock.before_readers_wait = null;
    const r = try h.run(&.{ "mox", "uninstall" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqual(@as(usize, 1), waits);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.err, "waiting for a running mox command that reads the state"));
    try std.testing.expectEqual(@as(usize, 0), try blobCount(h));
}

test "readers: uninstall --purge-snapshots and doctor --fix wait for a running reader before they delete or move" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |purge| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_CLOCK", .value = "1783671300" }});
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        const torn = try currentId(h);
        const gen = try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{torn}) });
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = gen, .data = "{ torn" });
        try testutil.gitTracked(io, a, h.repo);

        waits = 0;
        waiting_on = try mox.state.lock.foreignReader(io, try statePath(h, &.{"readers.lock"}));
        defer if (waiting_on) |r| r.release();
        mox.state.lock.before_readers_wait = releaseWaitedOn;
        defer mox.state.lock.before_readers_wait = null;
        const r = if (purge) try h.run(&.{ "mox", "uninstall", "--purge-snapshots" }) else try h.run(&.{ "mox", "doctor", "--fix" });
        try std.testing.expectEqual(@as(usize, 1), waits);
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.err, "waiting for a running mox command that reads the state"));
        if (purge) {
            try std.testing.expectEqual(@as(u8, 0), r.rc);
            try std.testing.expect(!exists(io, try statePath(h, &.{"v2"})));
        } else try std.testing.expect(!exists(io, gen));
    }
}

test "readers: a step that waits for the readers and cannot take their lock names the file and what to do" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const Step = enum { uninstall, purge, doctor_fix, repair };
    for ([_]Step{ .uninstall, .purge, .doctor_fix, .repair }) |step| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setup(a, io, &tmp);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try testutil.gitTracked(io, a, h.repo);
        switch (step) {
            .doctor_fix => try Io.Dir.cwd().writeFile(io, .{ .sub_path = try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{try currentId(h)}) }), .data = "{ torn" }),
            .repair => try writeRepo(io, &tmp, "state/v2/current", "not an id\n"),
            .uninstall, .purge => {},
        }
        mox.state.lock.forced_exclusive_failure = error.Unexpected;
        defer mox.state.lock.forced_exclusive_failure = null;
        const r = switch (step) {
            .uninstall => try h.run(&.{ "mox", "uninstall" }),
            .purge => try h.run(&.{ "mox", "uninstall", "--purge-snapshots" }),
            .doctor_fix, .repair => try h.run(&.{ "mox", "doctor", "--fix" }),
        };
        if (!contains(r.err, "it must be a file you own") or contains(r.err, "error: Unexpected") or r.rc != 2) {
            std.debug.print("{s}: rc {d}\n{s}\n", .{ @tagName(step), r.rc, r.err });
            return error.TestUnexpectedResult;
        }
        try std.testing.expect(contains(r.err, try statePath(h, &.{"readers.lock"})));
    }
}

test "readers: the readers lock is in the state directory, next to mox.lock, outside v2/" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const store = try mox.state.Store.init(a, h.state);
    try std.testing.expectEqualStrings(try statePath(h, &.{"readers.lock"}), store.readers);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, store.readers));
    try std.testing.expect(!exists(io, try statePath(h, &.{ "v2", "readers.lock" })));
}

/// A reader that opens the lock file while a step waits for the one before
/// it; it locks it once the step is done.
var latecomer: ?Io.File = null;
var latecomer_path: []const u8 = "";

fn releaseAndOpen(io: Io, _: []const u8) void {
    releaseWaitedOn(io, "");
    latecomer = Io.Dir.cwd().openFile(io, latecomer_path, .{}) catch null;
}

/// The latecomer's file is still the one at the lock's path, and its shared
/// lock, which it keeps, is seen there.
fn expectLatecomerHolds(h: Harness) !void {
    const f = latecomer orelse return error.NoLatecomer;
    try std.testing.expect(exists(h.io, latecomer_path));
    const at_path = try Io.Dir.cwd().statFile(h.io, latecomer_path, .{});
    try std.testing.expectEqual(at_path.inode, (try f.stat(h.io)).inode);
    try f.lock(h.io, .shared);
    try std.testing.expect(mox.state.lock.readersHeld(h.io, latecomer_path));
}

/// The latecomer lets go once a step says it waits for it.
fn releaseLatecomer(io: Io, _: []const u8) void {
    waits += 1;
    if (latecomer) |f| {
        f.unlock(io);
        f.close(io);
    }
    latecomer = null;
}

test "readers: after the purge, a reader that opened the lock while the step waited holds it, and the next step waits for it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setup(a, io, &tmp);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        latecomer_path = try statePath(h, &.{"readers.lock"});
        waits = 0;
        waiting_on = try mox.state.lock.foreignReader(io, latecomer_path);
        defer if (waiting_on) |r| r.release();
        mox.state.lock.before_readers_wait = releaseAndOpen;
        defer mox.state.lock.before_readers_wait = null;
        const r = try h.run(&.{ "mox", "uninstall", "--purge-snapshots" });
        try std.testing.expectEqual(@as(usize, 1), waits);
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(!exists(io, try statePath(h, &.{"v2"})));
        try expectLatecomerHolds(h);
        defer if (latecomer) |f| {
            f.unlock(io);
            f.close(io);
            latecomer = null;
        };
        // The purge took the store; an apply makes one again, its cleanup
        // skipped for the latecomer.
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        waits = 0;
        mox.state.lock.before_readers_wait = releaseLatecomer;
        const next = try h.run(&.{ "mox", "uninstall", "--purge-snapshots" });
        try std.testing.expectEqual(@as(usize, 1), waits);
        try std.testing.expectEqual(@as(u8, 0), next.rc);
        try std.testing.expect(!exists(io, try statePath(h, &.{"v2"})));
    }
}

fn trashIds(h: Harness) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var d = Io.Dir.cwd().openDir(h.io, try statePath(h, &.{"trash"}), .{ .iterate = true }) catch return out.items;
    defer d.close(h.io);
    var it = d.iterate();
    while (try it.next(h.io)) |e| try out.append(h.a, try h.a.dupe(u8, e.name));
    return out.items;
}

fn withClock(h: *Harness, secs: []const u8) !void {
    const m = try h.a.create(std.process.Environ.Map);
    m.* = try h.env.createMap(h.a);
    try m.put("MOX_TEST_CLOCK", secs);
    h.env = .{ .map = m };
}

test "ids: under a clock that moved backwards, a run's generation and trash still sort after every id there is" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_CLOCK", .value = "1783671300" }});
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try writeRepo(io, &tmp, "repo/src/.other", "o\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const first = try currentId(h);
    try withClock(&h, "1700000000");
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const second = try currentId(h);
    try std.testing.expect(mox.state.id.older({}, first, second));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", ".other" })).rc);
    const removed = try currentId(h);
    try std.testing.expect(mox.state.id.older({}, second, removed));
    for (try trashIds(h)) |t| try std.testing.expect(mox.state.id.older({}, second, t));
}

test "ids: mv's trash sorts after the id current names, though that generation's file is gone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_CLOCK", .value = "1783671300" }});
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try withClock(&h, "1783671400");
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const named = try currentId(h);
    try Io.Dir.cwd().deleteFile(io, try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{named}) }));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "mv", ".zshrc", ".zshrc2" })).rc);
    const trash = try trashIds(h);
    try std.testing.expectEqual(@as(usize, 1), trash.len);
    try std.testing.expect(mox.state.id.older({}, named, trash[0]));
}

const editCurrent = testutil.editCurrent;

test "state: an owned record naming no canonical blob says so, doctor lists it, and --overwrite says it wrote it again" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own a\n[a]\nk = 1\n");
    try writeRepo(io, &tmp, "home/app.toml", "[a]\nk = 0\n\n[b]\nx = 1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    const live = try h.liveOf("app.toml");
    try editCurrent(h, struct {
        fn unrecord(_: std.mem.Allocator, g: *mox.state.generation.Generation, p: []const u8) !void {
            g.paths.getPtr(p).?.owned.?.canonical_blob = null;
        }
    }.unrecord, live);

    const s = try h.run(&.{ "mox", "status" });
    const said = try std.mem.concat(a, u8, &.{ s.out, s.err });
    try std.testing.expect(contains(said, "no canonical blob recorded"));
    try std.testing.expect(!contains(said, try std.fmt.allocPrint(a, "{s},", .{try statePath(h, &.{ "v2", "blobs" })})));

    const doc = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(contains(doc.out, try std.fmt.allocPrint(a, "missing-canonical {s}", .{try tilde(a, "~/app.toml")})));

    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own a\n[a]\nk = 2\n");
    const fixed = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), fixed.rc);
    try std.testing.expect(contains(fixed.out, "canonical text (no canonical blob recorded) was missing; writing the owned keys"));
    try std.testing.expect(contains(try read(io, a, live), "k = 2"));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "status" })).rc);
}

test "diff: a secret line the last apply wrote is masked wherever it moved, and the lines added around it are not shown" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok-4c1d" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntoken=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\nz\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "n1\nn2\nn3\na\ntoken=tok-4c1d\nz\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "tok-4c1d"));
    try std.testing.expect(!contains(try testutil.withoutTmpPath(h, d.out), "n1"));
    try std.testing.expect(contains(d.out, "-" ++ redacted_line ++ "\n-" ++ redacted_line ++ "\n-" ++ redacted_line ++ "\n"));
    try std.testing.expect(contains(d.out, "-token=" ++ mox.provenance.map.secret_redaction ++ "\n"));
}

test "diff: a live file whose secret mask is gone is not shown, and no resolved secret reaches stdout" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok-4c1d" }});
    const filler = "export A=1\n# 1\n# 2\n# 3\n# 4\n# 5\n# 6\n# 7\n# 8\n";
    try writeRepo(io, &tmp, "repo/src/.envrc", filler ++ "export T=<secret:env:MOX_TEST_TOKEN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    // The secret line moves to the top: the live side's copy of it is a
    // hunk of its own, far from the composed one.
    try writeRepo(io, &tmp, "repo/src/.envrc", "export T=<secret:env:MOX_TEST_TOKEN>\n" ++ filler);
    const masked = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(!contains(masked.out, "tok-4c1d"));
    try std.testing.expect(contains(masked.out, "@@"));

    const live = try h.liveOf(".envrc");
    const store = try mox.state.Store.init(a, h.state);
    const g = (try mox.state.recovery.readGeneration(a, io, store, try currentId(h), null)).?;
    try Io.Dir.cwd().deleteFile(io, try statePath(h, &.{ "v2", "blobs", &g.paths.get(live).?.file.?.provenance_blob.? }));
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(!contains(d.out, "tok-4c1d"));
    try std.testing.expect(contains(d.err, "not shown"));
    // A source that no longer resolves it: the record says it was written
    // with one.
    try writeRepo(io, &tmp, "repo/src/.envrc", filler);
    const gone = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(!contains(gone.out, "tok-4c1d"));
    try std.testing.expect(contains(gone.err, "not shown"));
}

test "diff: a live line holding a secret value is masked wherever it sits, edited or not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok-4c1d-SECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntoken=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "export TOKEN=tok-4c1d-SECRET\nq1\nq2\nq3\nq4\nq5\nq6\nq7\nq8\na\ntoken=tok-4c1d-SECRET # rotate soon\nz\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "4c1d"));
    try std.testing.expect(contains(d.out, mox.provenance.map.secret_redaction));
}

test "diff: a secret value the source no longer resolves is masked by what the last apply recorded" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok-4c1d-SECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntoken=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\nz\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\ntoken=tok-4c1d-SECRET  # edited\nz\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "4c1d"));
    try std.testing.expect(contains(d.out, mox.provenance.map.secret_redaction));

    // A file whose source left the tree shows its pending removal masked.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\ntoken=tok-4c1d-SECRET\nz\n" });
    try Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ h.repo, "src", ".cfg" }));
    const stale = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), stale.rc);
    try std.testing.expect(!contains(stale.out, "4c1d"));
    try std.testing.expect(contains(stale.out, "@@ -1,3 +1,0 @@"));
}

test "diff: each line of a multi-line secret value is masked, an edited one included, and a value shorter than a window is matched whole" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{
        .{ .name = "MOX_TEST_MULTI", .value = "first-AAAA\nsecond-BBBB\nthird-CCCC" },
        .{ .name = "MOX_TEST_SHORT", .value = "qz7k1" },
    });
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\nkey=<secret:env:MOX_TEST_MULTI>\npin=<secret:env:MOX_TEST_SHORT>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\nz\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\nkey=first-AAAA\nsecond-BBBB-edited\nthird-CCCC\nm1\nm2\nm3\nm4\nm5\nm6\nm7\nm8\nold pin: qz7k1.\nz\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "AAAA"));
    try std.testing.expect(!contains(d.out, "BBBB"));
    try std.testing.expect(!contains(d.out, "CCCC"));
    try std.testing.expect(!contains(d.out, "qz7k1"));
    try std.testing.expect(contains(d.out, "@@"));
}

test "diff: a record whose provenance records no secret values is shown masked while its source still resolves the secret; once the source changes it is not shown, and the remedy it names works on an edited file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok-4c1d-SECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntoken=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    raced_state = h.state;
    // As a damaged store holds it: the provenance names the secret line but
    // records no values.
    try editCurrent(h, struct {
        fn unrecorded(arena_: std.mem.Allocator, g: *mox.state.generation.Generation, p: []const u8) !void {
            const segments = [_]mox.provenance.map.Segment{
                .{ .out_start = 0, .out_len = 1, .origin = .{ .base = .{ .line = 1 } } },
                .{ .out_start = 1, .out_len = 1, .origin = .secret },
                .{ .out_start = 2, .out_len = 1, .origin = .{ .base = .{ .line = 3 } } },
            };
            const bytes = try mox.provenance.map.serialize(arena_, p, &segments, null);
            const store = try mox.state.Store.init(arena_, raced_state);
            g.paths.getPtr(p).?.file.?.provenance_blob = try mox.state.blob.put(arena_, std.testing.io, store.blobs, bytes);
        }
    }.unrecorded, try h.liveOf(".cfg"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "export TOKEN=tok-4c1d-SECRET\nq1\nq2\nq3\nq4\nq5\nq6\nq7\nq8\na\ntoken=tok-4c1d-SECRET\nz\n" });
    const shown = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), shown.rc);
    try std.testing.expect(!contains(shown.err, "not shown"));
    try std.testing.expect(!contains(shown.out, "4c1d"));
    try std.testing.expect(contains(shown.out, "@@"));

    try writeRepo(io, &tmp, "repo/src/.cfg", "a\nz\n");
    const refused = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(!contains(refused.out, "4c1d"));
    try std.testing.expect(contains(refused.err, "not shown"));
    try std.testing.expect(contains(refused.err, "mox apply --overwrite"));

    const fixed = try h.run(&.{ "mox", "apply", "--overwrite", try h.liveOf(".cfg") });
    try std.testing.expectEqual(@as(u8, 0), fixed.rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\nedited\nz\n" });
    const after = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), after.rc);
    try std.testing.expect(!contains(after.err, "not shown"));
    try std.testing.expect(contains(after.out, "-edited\n"));
}

/// True when a file under the state directory, or the name of one, holds
/// `needle`.
fn stateHolds(h: Harness, needle: []const u8) !bool {
    var dir = try Io.Dir.cwd().openDir(h.io, h.state, .{ .iterate = true });
    defer dir.close(h.io);
    var walker = try dir.walk(h.a);
    defer walker.deinit();
    while (try walker.next(h.io)) |entry| {
        if (contains(entry.path, needle)) return true;
        if (entry.kind != .file or testutil.isMoxBinCopy(entry)) continue;
        const content = try dir.readFileAlloc(h.io, entry.path, h.a, .limited(256 << 20));
        if (contains(content, needle)) return true;
    }
    return false;
}

const redacted_secret = mox.provenance.map.secret_redaction;
const redacted_line = mox.provenance.map.line_redaction;

test "diff: a three-byte secret the source no longer resolves is masked by the shape of its line" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_PIN", .value = "k9z" }});
    try writeRepo(io, &tmp, "repo/src/rc.txt", "a=1\npin=<secret:env:MOX_TEST_PIN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/rc.txt", "a=1\npin=none\n");
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(try testutil.withoutTmpPath(h, d.out), "k9z"));
    try std.testing.expect(contains(d.out, "-pin=" ++ redacted_secret ++ "\n"));
    try std.testing.expect(contains(d.out, "+pin=none\n"));
}

test "diff: a secret written JSON-escaped, quote and all, is masked once the source stops resolving it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_PW", .value = "ab\"cdefg" }});
    try writeRepo(io, &tmp, "repo/src/cfg.json", "{\"pw\": \"<secret:env:MOX_TEST_PW>\"}\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("{\"pw\": \"ab\\\"cdefg\"}\n", try read(io, a, try h.liveOf("cfg.json")));
    try writeRepo(io, &tmp, "repo/src/cfg.json", "{\"pw\": \"literal\"}\n");
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "cdefg"));
    try std.testing.expect(contains(d.out, "-{\"pw\": \"" ++ redacted_secret ++ "\"}\n"));
}

test "state: nothing derived from a secret value is stored, by apply, an overwrite, diff or commit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = "SuperSecretValue12345";
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = value }});
    try writeRepo(io, &tmp, "repo/src/rc.txt", "a=1\ntok=<secret:env:MOX_TEST_TOKEN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("rc.txt"), .data = "a=2\ntok=" ++ value ++ "\n" });
    _ = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    _ = try h.run(&.{ "mox", "doctor", "--rebuild-provenance" });

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expect(!try stateHolds(h, value));
    try std.testing.expect(!try stateHolds(h, &hex));
    try std.testing.expect(!try stateHolds(h, "secret_windows"));
    try std.testing.expect(!try stateHolds(h, "digests"));
    try std.testing.expect(!exists(io, try statePath(h, &.{ "v2", "secret-lines.key" })));
}

test "apply and doctor --rebuild-provenance: a line no secret was written into that holds a resolved value keeps no value in the outline" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "LITERAL-5e1f" }});
    try writeRepo(io, &tmp, "repo/src/.conf", "export TOK=<env.MOX_TEST_TOKEN>\ntoken=<secret:env:MOX_TEST_TOKEN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("export TOK=LITERAL-5e1f\ntoken=LITERAL-5e1f\n", try read(io, a, try h.liveOf(".conf")));
    try std.testing.expect(!try stateHolds(h, "5e1f"));
    const doc = try h.run(&.{ "mox", "doctor", "--rebuild-provenance" });
    try std.testing.expect(contains(doc.out, "rebuilt provenance for 1 recorded file(s)"));
    try std.testing.expect(!try stateHolds(h, "5e1f"));
}

/// A file mox wrote `token=<secret>` into, applied, then edited live to
/// `edited`; the source as it was before the commit.
fn secretCommitCase(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, edited: []const u8) !Harness {
    const h = try setupEnv(a, io, tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "SEKRIT1" }});
    try writeRepo(io, tmp, "repo/src/.conf", "a=1\ntoken=<secret:env:MOX_TEST_TOKEN>\nz=2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".conf"), .data = edited });
    return h;
}

test "commit: a live line of a secret-bearing file that mox did not write is never routed, by --dry-run, the prompt or a plain run, and no value is printed" {
    const io = std.testing.io;
    for ([_][]const u8{ "a=1\ntoken=SEKRIT1\nz=3\nold=SEKRIT1\n", "a=1\n#token=SEKRIT1\ntoken=SEKRIT1\nz=2\n" }) |edited| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try secretCommitCase(a, io, &tmp, edited);
        const src = "a=1\ntoken=<secret:env:MOX_TEST_TOKEN>\nz=2\n";

        const dry = try h.run(&.{ "mox", "commit", "--dry-run" });
        try std.testing.expect(!contains(dry.out, "SEKRIT1"));
        try std.testing.expect(!contains(dry.err, "SEKRIT1"));
        try std.testing.expect(contains(dry.out, "manual: "));
        try std.testing.expect(contains(dry.out, "may hold a secret"));
        try std.testing.expect(!contains(dry.out, "would edit"));

        const asked = try h.runWithInput(&.{ "mox", "commit", try h.liveOf(".conf") }, "y\ny\ny\ny\n");
        try std.testing.expect(!contains(asked.out, "SEKRIT1"));
        try std.testing.expect(!contains(asked.err, "SEKRIT1"));
        try std.testing.expect(contains(asked.out, redacted_line));
        try std.testing.expectEqualStrings(src, try read(io, a, try h.srcOf(".conf")));

        const plain = try h.run(&.{ "mox", "commit", try h.liveOf(".conf") });
        try std.testing.expect(!contains(plain.out, "SEKRIT1"));
        try std.testing.expect(!contains(plain.err, "SEKRIT1"));
        try std.testing.expectEqualStrings(src, try read(io, a, try h.srcOf(".conf")));
        try std.testing.expectEqualStrings(edited, try read(io, a, try h.liveOf(".conf")));
    }
}

test "commit: a live line holding a value this run resolved is never routed, in a file mox wrote no secret into, by --dry-run, the prompt or a plain run" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "PASTED-9f3e1a" }});
    try writeRepo(io, &tmp, "repo/src/.conf", "token=<secret:env:MOX_TEST_TOKEN>\n");
    try writeRepo(io, &tmp, "repo/src/notes.txt", "a=1\nz=2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const edited = "a=1\ncopy=PASTED-9f3e1a\nz=2\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("notes.txt"), .data = edited });
    const src = "a=1\nz=2\n";

    const dry = try h.run(&.{ "mox", "commit", "--dry-run" });
    try std.testing.expect(!contains(dry.out, "9f3e1a"));
    try std.testing.expect(!contains(dry.err, "9f3e1a"));
    try std.testing.expect(contains(dry.out, "manual: "));
    try std.testing.expect(contains(dry.out, "may hold a secret"));
    try std.testing.expect(!contains(dry.out, "would edit"));

    const asked = try h.runWithInput(&.{ "mox", "commit", try h.liveOf("notes.txt") }, "y\ny\ny\ny\n");
    try std.testing.expect(!contains(asked.out, "9f3e1a"));
    try std.testing.expect(!contains(asked.err, "9f3e1a"));
    try std.testing.expect(contains(asked.out, redacted_line));
    try std.testing.expectEqualStrings(src, try read(io, a, try h.srcOf("notes.txt")));

    const plain = try h.run(&.{ "mox", "commit", try h.liveOf("notes.txt") });
    try std.testing.expect(!contains(plain.out, "9f3e1a"));
    try std.testing.expect(!contains(plain.err, "9f3e1a"));
    try std.testing.expectEqualStrings(src, try read(io, a, try h.srcOf("notes.txt")));
    try std.testing.expectEqualStrings(edited, try read(io, a, try h.liveOf("notes.txt")));
}

test "commit: a live line holding a value a symlink's target resolved is never routed" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "PASTED-9f3e1a" }});
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/<secret:env:MOX_TEST_TOKEN>\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    // Judged before the link, and alone when named.
    try writeRepo(io, &tmp, "repo/src/a.txt", "a=1\nz=2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("a.txt"), .data = "a=1\ncopy=PASTED-9f3e1a\nz=2\n" });

    const dry = try h.run(&.{ "mox", "commit", "--dry-run" });
    try std.testing.expect(!contains(dry.out, "9f3e1a"));
    try std.testing.expect(!contains(dry.err, "9f3e1a"));
    try std.testing.expect(contains(dry.out, "may hold a secret"));
    const plain = try h.run(&.{ "mox", "commit", try h.liveOf("a.txt") });
    try std.testing.expect(!contains(plain.out, "9f3e1a"));
    try std.testing.expect(!contains(plain.err, "9f3e1a"));
    try std.testing.expectEqualStrings("a=1\nz=2\n", try read(io, a, try h.srcOf("a.txt")));
}

test "commit: a structured key whose live value holds a value this run resolved is never routed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin", .extra_env = &.{.{ .name = "MOX_TEST_TOKEN", .value = "PASTED-9f3e1a" }} });
    try writeRepo(io, &tmp, "repo/src/.conf", "token=<secret:env:MOX_TEST_TOKEN>\n");
    try writeRepo(io, &tmp, "repo/src/config.toml", "theme = \"light\"\n");
    try writeRepo(io, &tmp, "repo/src/config.toml.d/os=darwin.toml", "theme = \"dark\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("config.toml"), .data = "theme = \"PASTED-9f3e1a\"\n" });

    for ([_][]const []const u8{ &.{ "mox", "commit", "--dry-run" }, &.{ "mox", "commit", "--yes" } }) |argv| {
        const r = try h.run(argv);
        try std.testing.expect(!contains(r.out, "9f3e1a"));
        try std.testing.expect(!contains(r.err, "9f3e1a"));
        try std.testing.expect(contains(r.out, "may hold a secret"));
    }
    try std.testing.expectEqualStrings("theme = \"dark\"\n", try read(io, a, try h.srcOf("config.toml.d/os=darwin.toml")));
    try std.testing.expectEqualStrings("theme = \"light\"\n", try read(io, a, try h.srcOf("config.toml")));
}

/// A PEM-like text of about `size` bytes, its body drawn from `seed`.
fn pemOf(a: std.mem.Allocator, seed: u64, size: usize) ![]const u8 {
    var prng = std.Random.DefaultPrng.init(seed);
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "-----BEGIN TEST KEY-----\n");
    while (out.items.len + 64 < size) {
        for (0..63) |_| try out.append(a, alphabet[prng.random().uintLessThan(usize, alphabet.len)]);
        try out.append(a, '\n');
    }
    try out.appendSlice(a, "-----END TEST KEY-----");
    return out.items;
}

test "apply: a secret of a megabyte, rotated and overwritten, leaves no byte of either value in the state, and its provenance stays under twice the file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const pem_path = try std.fs.path.join(a, &.{ h.root, "key.pem" });
    const old = try pemOf(a, 1, 1_000_000);
    const new = try pemOf(a, 2, 1_000_000);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pem_path, .data = old });
    try writeRepo(io, &tmp, "repo/src/big.txt", try std.fmt.allocPrint(a, "name=big\nkey: <secret:file://{s}>\nend=1\n", .{pem_path}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const live = try h.liveOf("big.txt");
    const live_size = (try Io.Dir.cwd().statFile(io, live, .{})).size;

    const store = try mox.state.Store.init(a, h.state);
    const g = (try mox.state.recovery.readGeneration(a, io, store, try currentId(h), null)).?;
    const prov = try statePath(h, &.{ "v2", "blobs", &g.paths.get(live).?.file.?.provenance_blob.? });
    try std.testing.expect((try Io.Dir.cwd().statFile(io, prov, .{})).size < 2 * live_size);

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pem_path, .data = new });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = try std.mem.concat(a, u8, &.{ "name=big\nkey: ", old, "\nend=2\n" }) });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    for ([_][]const u8{ old, new }) |value| {
        for ([_]usize{ 100, 400_000, 900_000 }) |at| {
            try std.testing.expect(!try stateHolds(h, value[at .. at + 40]));
        }
    }
}

test "apply --overwrite: a copy of an edited file mox wrote a secret into masks its slot, keeps no line the user added, names both first, and rollback refuses it with the count" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok-4c1d-SECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntoken=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try writeRepo(io, &tmp, "repo/src/plain.txt", "p\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\ntoken=tok-4c1d-SECRET\nz\nkept-4c1e\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("plain.txt"), .data = "edited\n" });
    const note = ".cfg: not kept in the snapshot, since each may hold a secret mox wrote: 1 line(s) and the value in 1 secret slot(s); rollback cannot restore this file\n";
    const dry = try h.run(&.{ "mox", "apply", "--overwrite", "--dry-run" });
    try std.testing.expect(contains(dry.out, ".cfg: would not keep in the snapshot, since each may hold a secret mox wrote: 1 line(s) and the value in 1 secret slot(s); rollback cannot restore this file\n"));
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.out, note));
    try std.testing.expect(!contains(r.out, "plain.txt: not kept"));
    try std.testing.expect(!try stateHolds(h, "4c1d"));
    try std.testing.expect(!try stateHolds(h, "kept-4c1e"));
    try std.testing.expect(try stateHolds(h, "a\ntoken=" ++ redacted_secret ++ "\nz\n" ++ redacted_line ++ "\n"));
    try std.testing.expect(try stateHolds(h, "edited\n"));

    const ids = try h.run(&.{ "mox", "snapshot" });
    const id = std.mem.trimEnd(u8, ids.out, "\n");
    try std.testing.expect(std.mem.indexOfScalar(u8, id, '\n') == null);
    const listed = try h.run(&.{ "mox", "snapshot", id });
    try std.testing.expectEqual(@as(u8, 0), listed.rc);
    try std.testing.expect(contains(listed.out, " (masked: 1 secret slot(s), 1 line(s) not kept)\n"));
    try std.testing.expect(contains(listed.out, "plain.txt file "));

    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, ".cfg (not restored: the copy leaves out 1 line(s) that may have held a secret; the snapshot copy is at "));
    try std.testing.expect(contains(rb.out, "Restored 1 file(s)"));
    try std.testing.expectEqualStrings("edited\n", try read(io, a, try h.liveOf("plain.txt")));
    try std.testing.expectEqualStrings("a\ntoken=tok-4c1d-SECRET\nz\n", try read(io, a, try h.liveOf(".cfg")));
}

test "apply --overwrite: a file mox wrote no secret into is kept byte for byte, a value another file resolves included" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "RESOLVED-77aa" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "tok=<secret:env:MOX_TEST_TOKEN>\n");
    try writeRepo(io, &tmp, "repo/src/notes.txt", "hello\n");
    try writeRepo(io, &tmp, "repo/src/.exact/k.yaml", "apiVersion: v1\n");
    try writeRepo(io, &tmp, "repo/src/.exact/.mox-exact", "");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("notes.txt"), .data = "hello\npasted RESOLVED-77aa\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".exact/mine.yaml"), .data = "apiVersion: v1\nkind: Mine\n" });
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!contains(r.out, "not kept in the snapshot"));
    try std.testing.expect(try stateHolds(h, "hello\npasted RESOLVED-77aa\n"));
    try std.testing.expect(try stateHolds(h, "apiVersion: v1\nkind: Mine\n"));
}

test "apply --overwrite: a file mox wrote no secret into is kept byte for byte whatever value of another file it holds, short or long" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{
        .{ .name = "MOX_TEST_USER", .value = "admin" },
        .{ .name = "MOX_TEST_TOKEN", .value = "TEN-b7c2e1" },
    });
    try writeRepo(io, &tmp, "repo/src/.cfg", "user=<secret:env:MOX_TEST_USER>\ntok=<secret:env:MOX_TEST_TOKEN>\n");
    try writeRepo(io, &tmp, "repo/src/roles.txt", "guest\n");
    try writeRepo(io, &tmp, "repo/src/notes.txt", "hello\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("roles.txt"), .data = "guest\nadmin edited-5e3f\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("notes.txt"), .data = "hello\npasted TEN-b7c2e1\n" });
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!contains(r.out, "not kept in the snapshot"));
    try std.testing.expect(try stateHolds(h, "admin edited-5e3f\n"));
    try std.testing.expect(try stateHolds(h, "hello\npasted TEN-b7c2e1\n"));
}

test "apply --overwrite: a partially owned file's snapshot masks its owned secret paths and nothing else" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "OWNEDSEKRIT1" }});
    try writeRepo(io, &tmp, "repo/src/.config/p.toml", "# mox: own auth\n[auth]\ntoken = \"<secret:env:MOX_TEST_TOKEN>\"\n");
    try Io.Dir.cwd().createDirPath(io, try h.liveOf(".config"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".config/p.toml"), .data = "[other]\nx = 1\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".config/p.toml"), .data = "[other]\nx = 1\nnote = \"kept-61ab\"\n\n[auth]\ntoken = \"mine-5c0d\"\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(!try stateHolds(h, "mine-5c0d"));
    try std.testing.expect(try stateHolds(h, "note = \"kept-61ab\""));
}

test "rollback: what it replaces of a file mox wrote a secret into is kept masked, and rolling that back refuses to fill it from a file mox did not last write" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "RB-SECRET-9" }});
    try writeRepo(io, &tmp, "repo/src/.conf", "a=1\ntoken=plain\nz=2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.conf", "a=1\ntoken=<secret:env:MOX_TEST_TOKEN>\nz=2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    try std.testing.expect(contains(rb.out, ".conf: not kept in the snapshot, since each may hold a secret mox wrote: the value in 1 secret slot(s); rollback fills them only from a file mox last wrote that holds the same secret lines\n"));
    try std.testing.expectEqualStrings("a=1\ntoken=plain\nz=2\n", try read(io, a, try h.liveOf(".conf")));
    try std.testing.expect(!try stateHolds(h, "RB-SECRET-9"));
    try std.testing.expect(try stateHolds(h, "a=1\ntoken=" ++ redacted_secret ++ "\nz=2\n"));
    const ids = try h.run(&.{ "mox", "snapshot" });
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, ids.out, "\n"), '\n');
    var last: []const u8 = "";
    while (it.next()) |l| last = l[0 .. std.mem.indexOfScalar(u8, l, ' ') orelse l.len];
    const again = try h.run(&.{ "mox", "rollback", last });
    try std.testing.expectEqual(@as(u8, 1), again.rc);
    try std.testing.expect(contains(again.err, ".conf (not restored: the copy leaves out a secret, and the file it would replace is not the one mox last wrote, so it cannot fill it from;"));
    try std.testing.expectEqualStrings("a=1\ntoken=plain\nz=2\n", try read(io, a, try h.liveOf(".conf")));
}

test "diff: an edited secret line, a trailing comment added, is masked from its value on, and the lines added in another hunk are not shown" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok-4c1d-SECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntoken=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "export TOKEN=tok-4c1d-SECRET\nq1\nq2\nq3\nq4\nq5\nq6\nq7\nq8\na\ntoken=tok-4c1d-SECRET # rotate soon\nz\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "4c1d"));
    try std.testing.expect(contains(d.out, "-token=" ++ redacted_secret ++ "\n"));
    try std.testing.expect(contains(d.out, "+token=" ++ redacted_secret ++ "\n"));
    try std.testing.expect(!contains(d.out, "export"));
    try std.testing.expect(!contains(try testutil.withoutTmpPath(h, d.out), "q1"));
    try std.testing.expect(contains(d.out, "-" ++ redacted_line ++ "\n"));
}

test "diff: a value rotated behind the same reference prints neither value, and a stale file shows its removal masked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const tok = try std.fs.path.join(a, &.{ h.root, "token" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tok, .data = "old-7f3a-VALUE" });
    try writeRepo(io, &tmp, "repo/src/.cfg", try std.fmt.allocPrint(a, "a\ntoken=<secret:file://{s}>\nz\n", .{tok}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tok, .data = "new-9b2e-VALUE" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "7f3a"));
    try std.testing.expect(!contains(d.out, "9b2e"));
    try std.testing.expect(contains(d.out, "-token=" ++ redacted_secret ++ "\n+token=" ++ redacted_secret ++ "\n"));

    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".cfg"));
    const stale = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), stale.rc);
    try std.testing.expect(!contains(stale.out, "7f3a"));
    try std.testing.expect(contains(stale.out, "-a\n-token=" ++ redacted_secret ++ "\n-z\n"));
}

test "diff: every live line of a file holding a multi-line secret is masked, an edited one included" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_MULTI", .value = "-----BEGIN-----\nAAAA1111\nBBBB2222\n-----END-----" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\nkey=<secret:env:MOX_TEST_MULTI>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\nz\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\nkey=-----BEGIN-----\nAAAA1111\nBBBB2222-edited\n-----END-----\nadded\nz\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    for ([_][]const u8{ "BEGIN", "AAAA", "BBBB", "END", "added" }) |s| try std.testing.expect(!contains(d.out, s));
    try std.testing.expect(contains(d.out, "-" ++ redacted_secret ++ "\n"));
}

test "diff: a file that is one secret line shows none of its live lines" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok-4c1d-SECRET" }});
    try writeRepo(io, &tmp, "repo/src/.tok", "<secret:env:MOX_TEST_TOKEN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.tok", "plain\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".tok"), .data = "tok-4c1d-SECRET-and-more\nnote\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "4c1d"));
    try std.testing.expect(!contains(d.out, "note"));
    try std.testing.expect(contains(d.out, "-" ++ redacted_secret ++ "\n-" ++ redacted_line ++ "\n+plain\n"));
}

test "diff: a secret line edited beyond its shape leaves no unrecognized live line in clear" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "tok-4c1d-SECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntoken=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\nz\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\ntok3n: tok-4c1d-SECRET\nz\nadded\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "4c1d"));
    try std.testing.expect(!contains(d.out, "added"));
    try std.testing.expect(contains(d.out, "-" ++ redacted_line ++ "\n"));
}

test "diff and apply: a secret of several lines in a TOML file is masked on every line it fills, once rotated" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const pem = try std.fs.path.join(a, &.{ h.root, "pem" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pem, .data = "AAAA1111\nBBBB2222\nCCCC3333" });
    try writeRepo(io, &tmp, "repo/src/c.toml", try std.fmt.allocPrint(a, "name = \"x\"\nkey = \"\"\"<secret:file://{s}>\"\"\"\nend = 1\n", .{pem}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pem, .data = "DDDD4444\nEEEE5555" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    for ([_][]const u8{ "AAAA", "BBBB", "CCCC", "DDDD", "EEEE" }) |s| try std.testing.expect(!contains(d.out, s));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    for ([_][]const u8{ "AAAA1111", "BBBB2222", "CCCC3333", "DDDD4444", "EEEE5555" }) |s| try std.testing.expect(!try stateHolds(h, s));
}

test "diff and apply: a rotated value that holds the text after its slot is masked whole" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const pw = try std.fs.path.join(a, &.{ h.root, "pw" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pw, .data = "ab\"cdLEAKME" });
    try writeRepo(io, &tmp, "repo/src/.cfg", try std.fmt.allocPrint(a, "a=1\npw=\"<secret:file://{s}>\"\nz=1\n", .{pw}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pw, .data = "newvalue1" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "LEAKME"));
    try std.testing.expect(!contains(d.out, "newvalue1"));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(!try stateHolds(h, "LEAKME"));
}

test "apply: a copy of a file whose provenance has no outline, or none at all, keeps no line, and says so" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_USER", .value = "admin" }});
    const pw = try std.fs.path.join(a, &.{ h.root, "pw" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pw, .data = "OLDPASSWORD" });
    try writeRepo(io, &tmp, "repo/src/.cfg", try std.fmt.allocPrint(a, "a\nurl=<secret:env:MOX_TEST_USER>:<secret:file://{s}>@host\nz\n", .{pw}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    raced_state = h.state;
    try editCurrent(h, struct {
        fn unrecorded(arena_: std.mem.Allocator, g: *mox.state.generation.Generation, p: []const u8) !void {
            const segments = [_]mox.provenance.map.Segment{
                .{ .out_start = 0, .out_len = 1, .origin = .{ .base = .{ .line = 1 } } },
                .{ .out_start = 1, .out_len = 1, .origin = .secret },
                .{ .out_start = 2, .out_len = 1, .origin = .{ .base = .{ .line = 3 } } },
            };
            const bytes = try mox.provenance.map.serialize(arena_, p, &segments, null);
            const store = try mox.state.Store.init(arena_, raced_state);
            g.paths.getPtr(p).?.file.?.provenance_blob = try mox.state.blob.put(arena_, std.testing.io, store.blobs, bytes);
        }
    }.unrecorded, try h.liveOf(".cfg"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pw, .data = "NEWPASSWORD" });
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.out, ".cfg: not kept in the snapshot, since each may hold a secret mox wrote: 3 line(s); rollback cannot restore this file\n"));
    try std.testing.expect(!try stateHolds(h, "OLDPASSWORD"));

    const live = try h.liveOf(".cfg");
    const store = try mox.state.Store.init(a, h.state);
    const g = (try mox.state.recovery.readGeneration(a, io, store, try currentId(h), null)).?;
    try Io.Dir.cwd().deleteFile(io, try statePath(h, &.{ "v2", "blobs", &g.paths.get(live).?.file.?.provenance_blob.? }));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = pw, .data = "THIRDPASSWORD" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(!try stateHolds(h, "NEWPASSWORD"));
}

test "apply: an unedited file mox wrote a secret into, replaced by a symlink, is kept masked, and the dry run and the run say a symlink is left" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "LINKEDSECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntok=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.cfg", try std.fs.path.join(a, &.{ h.root, "elsewhere" }));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".cfg\"]\nsymlink = true\n");
    const why = " in the snapshot, since each may hold a secret mox wrote: the value in 1 secret slot(s); rollback cannot fill them, since a symlink, not a file, is left here\n";

    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    try std.testing.expect(contains(dry.out, ".cfg: would not keep" ++ why));
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.out, ".cfg: not kept" ++ why));
    const kind = (try Io.Dir.cwd().statFile(io, try h.liveOf(".cfg"), .{ .follow_symlinks = false })).kind;
    try std.testing.expect(kind == .sym_link);
    try std.testing.expect(!try stateHolds(h, "LINKEDSECRET"));
    try std.testing.expect(try stateHolds(h, "a\ntok=" ++ redacted_secret ++ "\nz\n"));

    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, "a symlink is there to fill it from"));
}

test "rollback: a planted link it puts back over a file mox wrote a secret into keeps that file masked, and says a symlink, not a file, is left" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "RESTOREDSECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", try std.fs.path.join(a, &.{ h.root, "elsewhere" }));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".cfg\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntok=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    try std.testing.expect(contains(rb.out, ".cfg: not kept in the snapshot, since each may hold a secret mox wrote: the value in 1 secret slot(s); rollback cannot fill them, since a symlink, not a file, is left here\n"));
    const kind = (try Io.Dir.cwd().statFile(io, try h.liveOf(".cfg"), .{ .follow_symlinks = false })).kind;
    try std.testing.expect(kind == .sym_link);
    try std.testing.expect(!try stateHolds(h, "RESTOREDSECRET"));
    try std.testing.expect(try stateHolds(h, "a\ntok=" ++ redacted_secret ++ "\nz\n"));
}

test "remove --purge: an unedited file mox wrote a secret into is kept masked, the run says rollback cannot fill it, and rollback refuses it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "PURGEDSECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntok=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const r = try h.runIn(h.home, &.{ "mox", "remove", "--purge", ".cfg" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try h.liveOf(".cfg")));
    try std.testing.expect(!try stateHolds(h, "PURGEDSECRET"));
    try std.testing.expect(contains(r.out, ".cfg: not kept in the snapshot, since each may hold a secret mox wrote: the value in 1 secret slot(s); rollback cannot fill them, since no file is left here to fill them from\n"));
    try std.testing.expect(try stateHolds(h, "a\ntok=" ++ redacted_secret ++ "\nz\n"));
    const ids = try h.run(&.{ "mox", "snapshot" });
    const listed = try h.run(&.{ "mox", "snapshot", std.mem.trimEnd(u8, ids.out, "\n") });
    try std.testing.expect(contains(listed.out, " (masked: 1 secret slot(s), 0 line(s) not kept)\n"));
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, ".cfg (not restored: the copy leaves out a secret, and no file is there to fill it from; the snapshot copy is at "));
    try std.testing.expect(!exists(io, try h.liveOf(".cfg")));
}

test "diff: a value of several lines whose first line is `{` masks no `{` in another file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const key = try std.fs.path.join(a, &.{ h.root, "sa.json" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = key, .data = "{\n  \"k\": \"v4lue-of-the-key\"\n}" });
    try writeRepo(io, &tmp, "repo/src/a.cfg", try std.fmt.allocPrint(a, "creds=<secret:file://{s}>\n", .{key}));
    try writeRepo(io, &tmp, "repo/src/b.sh", "f() {\n  echo hi\n}\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("b.sh"), .data = "g() {\n  echo hi\n}\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(contains(d.out, "-g() {\n"));
    try std.testing.expect(contains(d.out, "+f() {\n"));
    try std.testing.expect(!contains(d.out, "v4lue"));
}

test "diff: a file whose source gains its first secret shows the lines the user changed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "FIRST-SECRET-3b" }});
    try writeRepo(io, &tmp, "repo/src/.conf", "a=1\ntoken=plain\nz=2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.conf", "a=1\ntoken=<secret:env:MOX_TEST_TOKEN>\nz=2\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".conf"), .data = "a=1\ntoken=plain\nz=3\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.err, "not shown"));
    try std.testing.expect(contains(d.out, "-token=plain\n"));
    try std.testing.expect(contains(d.out, "-z=3\n"));
    try std.testing.expect(contains(d.out, "+token=" ++ redacted_secret ++ "\n"));
    try std.testing.expect(!contains(try testutil.withoutTmpPath(h, d.out), "3b"));
}

test "apply --overwrite: a value one file resolves masks nothing in the snapshot of another" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const key = try std.fs.path.join(a, &.{ h.root, "sa.json" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = key, .data = "{\n  \"k\": \"v4lue\"\n}" });
    try writeRepo(io, &tmp, "repo/src/a.cfg", try std.fmt.allocPrint(a, "creds=<secret:file://{s}>\n", .{key}));
    try writeRepo(io, &tmp, "repo/src/b.sh", "f() {\n  echo hi\n}\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("b.sh"), .data = "f() {\n  echo edited\n}\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(try stateHolds(h, "f() {\n  echo edited\n}\n"));
}

test "apply and diff: a secret of 200000 lines is recorded and masked within a bounded time" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const many = try std.fs.path.join(a, &.{ h.root, "many" });
    var value: std.ArrayList(u8) = .empty;
    for (0..200_000) |i| try value.appendSlice(a, if (i % 2 == 0) "x\n" else "y\n");
    try value.appendSlice(a, "zzUNIQUEzz");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = many, .data = value.items });
    try writeRepo(io, &tmp, "repo/src/many.txt", try std.fmt.allocPrint(a, "k: <secret:file://{s}>\n", .{many}));
    var watch = try Watchdog.start(io, 60);
    defer watch.stop();
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("many.txt"), .data = "edited\nzzUNIQUEzz\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "zzUNIQUEzz"));
    try std.testing.expect(!contains(d.out, "edited"));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(!try stateHolds(h, "zzUNIQUEzz"));
}

test "diff: a value another file resolves is masked in every file, a file composing nothing included" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "SHAREDSECRET1" }});
    try writeRepo(io, &tmp, "repo/src/z.cfg", "a=1\nz=1\n");
    try writeRepo(io, &tmp, "repo/src/a.cfg", "tok=<secret:env:MOX_TEST_TOKEN>\n");
    try writeRepo(io, &tmp, "repo/src/y.cfg", "y=1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("z.cfg"), .data = "a=1\nexport TOKEN=SHAREDSECRET1\nz=1\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("y.cfg"), .data = "y=1\ncopy=SHAREDSECRET1\n" });
    try Io.Dir.cwd().deleteFile(io, try h.srcOf("y.cfg"));
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "SHAREDSECRET1"));
    try std.testing.expect(contains(d.out, "-export TOKEN=" ++ redacted_secret ++ "\n"));
}

test "remove --purge: a FIFO at the live path is removed without being read, and the run does not wait on it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const live = try h.liveOf(".cfg");
    try Io.Dir.cwd().deleteFile(io, live);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, live, 0), 0o644));
    var watch = try Watchdog.start(io, 120);
    defer watch.stop();
    const r = try h.runIn(h.home, &.{ "mox", "remove", "--purge", ".cfg" });
    try std.testing.expect(r.rc <= 1);
}

/// A harness whose source resolves `<secret:file://{root}/sec>`, the file
/// holding `value`; `rotate` rewrites it.
fn withSecretFile(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, value: []const u8) !struct { h: Harness, ref: []const u8, path: []const u8 } {
    const h = try setup(a, io, tmp);
    const path = try std.fs.path.join(a, &.{ h.root, "sec" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = value });
    return .{ .h = h, .ref = try std.fmt.allocPrint(a, "<secret:file://{s}>", .{path}), .path = path };
}

fn rotate(io: Io, path: []const u8, value: []const u8) !void {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = value });
}

test "diff: a link mox planted shows as a redacted line, so a secret rotated or dropped since, or of short lines, never prints" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "OLDSECRET1234");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    try rotate(io, s.path, "NEWSECRET5678");
    const rotated = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), rotated.rc);
    try std.testing.expect(!contains(rotated.out, "OLDSECRET1234"));
    try std.testing.expect(!contains(rotated.out, "NEWSECRET5678"));
    try std.testing.expect(contains(rotated.out, "@@ -1,1 +1,1 @@\n-" ++ redacted_line ++ "\n+symlink -> /nonexistent/" ++ redacted_secret ++ "/x\n"));

    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/plain\n");
    const dropped = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(!contains(dropped.out, "OLDSECRET1234"));
    try std.testing.expect(contains(dropped.out, "@@ -1,1 +1,1 @@\n-" ++ redacted_line ++ "\n+symlink -> /nonexistent/plain\n"));

    try rotate(io, s.path, "q1\nq2");
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/y\n", .{s.ref}));
    const short = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(!contains(try testutil.withoutTmpPath(h, short.out), "q2"));
    try std.testing.expect(!contains(try testutil.withoutTmpPath(h, short.out), "q1"));
    try std.testing.expect(contains(short.out, "@@ -1,2 +1,2 @@\n-" ++ redacted_line ++ "\n-" ++ redacted_line ++ "\n+symlink -> " ++ redacted_secret ++ "\n+" ++ redacted_secret ++ "\n"));
}

test "diff: a secret whose edges a link target trims off is masked wherever diff prints it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "  TRIMMED-7c2e\t\n");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "{s}\n", .{s.ref}));
    try writeRepo(io, &tmp, "repo/src/notes.txt", "a=1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("notes.txt"), .data = "a=1\ncopy=TRIMMED-7c2e\n" });
    try Io.Dir.cwd().deleteFile(io, try h.liveOf("lnk"));

    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "7c2e"));
    try std.testing.expect(contains(d.out, "-copy=" ++ redacted_secret ++ "\n"));
    try std.testing.expect(contains(d.out, "+symlink -> " ++ redacted_secret ++ "\n"));
}

test "diff: a link mox planted that apply removes or replaces with a file shows as a redacted line, its secret never printed" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LINKSECRET42");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"gone\"]\nsymlink = true\n[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/gone", try std.fmt.allocPrint(a, "/nonexistent/g-{s}\n", .{s.ref}));
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/t-{s}\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    try Io.Dir.cwd().deleteFile(io, try h.srcOf("gone"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
    try writeRepo(io, &tmp, "repo/src/lnk", "now a file\n");
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "LINKSECRET42"));
    try std.testing.expect(contains(d.out, "@@ -1,1 +1,0 @@\n-" ++ redacted_line ++ "\n"));
    try std.testing.expect(contains(d.out, "@@ -1,1 +1,1 @@\n-" ++ redacted_line ++ "\n+now a file\n"));

    // The snapshot keeps no target of either link, so rollback puts neither
    // back.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(!contains(rb.err, "LINKSECRET42"));
    try std.testing.expectEqualStrings("now a file\n", try read(io, a, try h.liveOf("lnk")));
}

test "diff: the old line of any link is a redacted line, a link `mox remove` released and one the user made included" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "RELEASED-5d1a");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", try h.liveOf("lnk") })).rc);

    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/plain\n");
    const released = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), released.rc);
    try std.testing.expect(!contains(released.out, "5d1a"));
    try std.testing.expect(contains(released.out, "@@ -1,1 +1,1 @@\n-" ++ redacted_line ++ "\n+symlink -> /nonexistent/plain\n"));

    try Io.Dir.cwd().deleteFile(io, try h.liveOf("lnk"));
    try Io.Dir.cwd().symLink(io, "/nonexistent/mine", try h.liveOf("lnk"), .{});
    const made = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(!contains(made.out, "/nonexistent/mine"));
    try std.testing.expect(contains(made.out, "@@ -1,1 +1,1 @@\n-" ++ redacted_line ++ "\n+symlink -> /nonexistent/plain\n"));
}

/// A darwin machine whose `name` is a link mox planted from a source whose
/// target holds the secret a file holds, with the secret's reference and
/// that file.
fn secretLink(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, value: []const u8, name: []const u8) !struct { h: Harness, ref: []const u8, path: []const u8 } {
    const h = try testutil.setup(a, io, tmp, .{ .create_repo_src = true, .os = "darwin" });
    const path = try std.fs.path.join(a, &.{ h.root, "sec" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = value });
    const ref = try std.fmt.allocPrint(a, "<secret:file://{s}>", .{path});
    try writeRepo(io, tmp, "repo/.mox/attributes.toml", try std.fmt.allocPrint(a, "[\"{s}\"]\nsymlink = true\n", .{name}));
    try writeRepo(io, tmp, try std.fmt.allocPrint(a, "repo/src/{s}", .{name}), try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    return .{ .h = h, .ref = ref, .path = path };
}

fn linkTargetOf(io: Io, a: std.mem.Allocator, path: []const u8) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().readLink(io, path, &buf);
    return a.dupe(u8, buf[0..n]);
}

/// What a run says of a link whose copy the snapshot keeps no target of,
/// mox having planted it from a secret.
const link_not_kept = "  the snapshot keeps no target for ~/lnk: its target held a secret mox resolved, so rollback cannot restore it\n";

test "state: a link target resolved from a secret is kept nowhere in the state, applied, re-pointed, rotated or over a directory" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "LNKSTATE-v1-a1b2", "lnk");
    const h = s.h;
    try std.testing.expect(!try stateHolds(h, "LNKSTATE-v1-a1b2"));

    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/y\n", .{s.ref}));
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    try std.testing.expect(contains(dry.out, try tilde(a, "  the snapshot would not keep a target for ~/lnk: its target held a secret mox resolved, so rollback cannot restore it\n")));
    const repoint = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), repoint.rc);
    try std.testing.expect(contains(repoint.out, try tilde(a, link_not_kept)));
    try std.testing.expect(!try stateHolds(h, "LNKSTATE-v1-a1b2"));

    try rotate(io, s.path, "LNKSTATE-v2-c3d4");
    const rotated = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), rotated.rc);
    try std.testing.expect(contains(rotated.out, try tilde(a, link_not_kept)));
    try std.testing.expect(!try stateHolds(h, "LNKSTATE-v1-a1b2"));
    try std.testing.expect(!try stateHolds(h, "LNKSTATE-v2-c3d4"));

    try Io.Dir.cwd().deleteFile(io, try h.liveOf("lnk"));
    try writeRepo(io, &tmp, "home/lnk/inside.txt", "kept\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(!try stateHolds(h, "LNKSTATE-v2-c3d4"));
    try std.testing.expect(try stateHolds(h, "kept\n"));
}

test "state: a link mox planted from a secret keeps no target when it goes: composed to nothing, its source gone, swept from an exact directory, removed or purged" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    const value = "LNKGONE-5e6f";
    const How = enum { gated, stale, exact, remove, purge };
    for ([_]How{ .gated, .stale, .exact, .remove, .purge }) |how| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try secretLink(a, io, &tmp, value, "sub/lnk");
        const h = s.h;
        const live = try h.liveOf("sub/lnk");
        const note = "  the snapshot {s} target for ~/sub/lnk: its target held a secret mox resolved, so rollback cannot restore it\n";
        const r = switch (how) {
            .gated => blk: {
                try writeRepo(io, &tmp, "repo/src/sub/lnk", try std.fmt.allocPrint(a, "# mox: when os=linux\n/nonexistent/{s}/x\n", .{s.ref}));
                const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
                try std.testing.expect(contains(dry.out, try tilde(a, try std.fmt.allocPrint(a, note, .{"would not keep a"}))));
                break :blk try h.run(&.{ "mox", "apply" });
            },
            .stale => blk: {
                try Io.Dir.cwd().deleteFile(io, try h.srcOf("sub/lnk"));
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
                const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
                try std.testing.expect(contains(dry.out, try tilde(a, try std.fmt.allocPrint(a, note, .{"would not keep a"}))));
                break :blk try h.run(&.{ "mox", "apply" });
            },
            .exact => blk: {
                // The link stays when mox stops managing it, and the exact
                // directory it is in then sweeps it.
                try writeRepo(io, &tmp, "repo/src/sub/.mox-exact", "");
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", live })).rc);
                try std.testing.expect(!try stateHolds(h, value));
                break :blk try h.run(&.{ "mox", "apply", "--overwrite" });
            },
            .remove => try h.run(&.{ "mox", "remove", live }),
            .purge => try h.run(&.{ "mox", "remove", "--purge", live }),
        };
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(!try stateHolds(h, value));
        try std.testing.expect(!contains(r.out, value));
        if (how != .remove) {
            try std.testing.expect(contains(r.out, try tilde(a, try std.fmt.allocPrint(a, note, .{"keeps no"}))));
            try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, live, .{ .follow_symlinks = false }));
        }
    }
}

test "state: a generated leaf that replaces a link mox planted from a secret keeps no target of it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LNKLEAF-7a8b");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".config/id-a.inc\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/.config/id-a.inc", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/id-a.inc"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
    try writeRepo(io, &tmp, "repo/src/.config/gen.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.out, try tilde(a, "  the snapshot keeps no target for ~/.config/id-a.inc: its target held a secret mox resolved, so rollback cannot restore it\n")));
    try std.testing.expectEqualStrings("k=a\n", try read(io, a, try h.liveOf(".config/id-a.inc")));
    try std.testing.expect(!try stateHolds(h, "LNKLEAF-7a8b"));
}

test "state: rollback keeps no target of a link mox planted from a secret that it replaces, and refuses one whose target was not kept" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LNKBACK-9c0d");
    const h = s.h;
    const live = try h.liveOf("lnk");
    try Io.Dir.cwd().symLink(io, "/nonexistent/user-made", live, .{});
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);

    // The user's link comes back; the one mox planted from the secret is
    // kept with no target.
    const back = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), back.rc);
    try std.testing.expect(contains(back.out, try tilde(a, link_not_kept)));
    try std.testing.expectEqualStrings("/nonexistent/user-made", try linkTargetOf(io, a, live));
    try std.testing.expect(!try stateHolds(h, "LNKBACK-9c0d"));

    // A re-point keeps no target of the link it replaces, and rollback
    // refuses to put that one back.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/y\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const refused = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), refused.rc);
    try std.testing.expect(contains(refused.err, try tilde(a, "  ERROR   ~/lnk (not restored: its target held a secret mox resolved, so the snapshot kept no target; re-apply its source, or recreate the link by hand)\n")));
    try std.testing.expect(!contains(refused.err, "LNKBACK-9c0d"));
    try std.testing.expect(!contains(refused.out, "LNKBACK-9c0d"));
    try std.testing.expect(std.mem.endsWith(u8, try linkTargetOf(io, a, live), "/y"));

    const ids = try testutil.snapshotIds(h);
    const listed = try h.run(&.{ "mox", "snapshot", ids[ids.len - 1] });
    try std.testing.expectEqualStrings("lnk link (not kept: its target held a secret mox resolved)\n", listed.out);
    const user = try h.run(&.{ "mox", "snapshot", ids[0] });
    try std.testing.expectEqualStrings("lnk link -> /nonexistent/user-made\n", user.out);

    // A link already there is not restored again.
    try Io.Dir.cwd().deleteFile(io, live);
    try Io.Dir.cwd().symLink(io, "/nonexistent/user-made", live, .{});
    const there = try h.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 0), there.rc);
    try std.testing.expect(contains(there.out, "Restored 0 file(s)"));
}

var journalled_state: []const u8 = "";
var journal_held: ?bool = null;
var journal_names: std.ArrayList([]const u8) = .empty;

test "state: a run interrupted after journaling a link planted from a secret has journalled no target of it, in a journal this version names" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LNKJOURNAL-1e2f");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/.zshrc", "z\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try Io.Dir.cwd().symLink(io, "/nonexistent/user-old", try h.liveOf("lnk"), .{});

    journalled_state = h.state;
    journal_held = null;
    journal_names = .empty;
    mox.state.recovery.before_commit_point = struct {
        fn look(io_: Io) void {
            mox.state.recovery.before_commit_point = null;
            const pending = std.fs.path.join(std.testing.allocator, &.{ journalled_state, "v2", "pending" }) catch unreachable;
            defer std.testing.allocator.free(pending);
            var dir = Io.Dir.cwd().openDir(io_, pending, .{ .iterate = true }) catch unreachable;
            defer dir.close(io_);
            var it = dir.iterate();
            var held = false;
            while (it.next(io_) catch unreachable) |e| {
                journal_names.append(std.testing.allocator, std.testing.allocator.dupe(u8, e.name) catch unreachable) catch unreachable;
                const bytes = dir.readFileAlloc(io_, e.name, std.testing.allocator, .limited(1 << 20)) catch unreachable;
                defer std.testing.allocator.free(bytes);
                if (std.mem.indexOf(u8, bytes, "LNKJOURNAL-1e2f") != null) held = true;
            }
            journal_held = held;
        }
    }.look;
    defer mox.state.recovery.before_commit_point = null;
    defer {
        for (journal_names.items) |n| std.testing.allocator.free(n);
        journal_names.deinit(std.testing.allocator);
    }
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expectEqual(@as(?bool, false), journal_held);
    try std.testing.expectEqual(@as(usize, 1), journal_names.items.len);
    try std.testing.expect(std.mem.endsWith(u8, journal_names.items[0], ".v3.jsonl"));
    try std.testing.expect(!try stateHolds(h, "LNKJOURNAL-1e2f"));
}

test "state: what an earlier mox kept of a link is read without its target: no generation after holds it, none prints, and its copy still restores" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const live = try h.liveOf("lnk");
    const old = "/nonexistent/EARLIER-SECRET-3a4b/x";
    const old2 = "/nonexistent/EARLIER-SECRET-3a4b/y";
    // `lnk` is noted as the link mox planted, `lnk2` is not.
    const displaced = try std.fmt.allocPrint(a, "\"lnk\":{{\"type\":\"link\",\"target\":\"{s}\",\"planted\":{{\"live\":\"{s}\",\"target\":\"{s}\",\"part\":\"{{part}}\"}}}},\"lnk2\":{{\"type\":\"link\",\"target\":\"{s}\"}}", .{
        try mox.apply.applied.pctEncode(a, old),
        try mox.apply.applied.pctEncode(a, live),
        try mox.apply.applied.pctEncode(a, old),
        try mox.apply.applied.pctEncode(a, old2),
    });
    try testutil.earlierState(h, "20260101T000000Z", try testutil.earlierLink(h, live, "lnk", old, false), displaced);
    const legacy = "lnk link (kept by an earlier mox; generation 20260101T000000Z keeps it under key lnk)\nlnk2 link (kept by an earlier mox; generation 20260101T000000Z keeps it under key lnk2)\n";

    const listed = try h.run(&.{ "mox", "snapshot", "20260101T000000Z" });
    try std.testing.expectEqual(@as(u8, 0), listed.rc);
    try std.testing.expectEqualStrings(legacy, listed.out);

    try writeRepo(io, &tmp, "repo/src/.zshrc", "z\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", try h.liveOf(".zshrc") })).rc);
    const gen = try read(io, a, try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{try currentId(h)}) }));
    try std.testing.expect(!contains(gen, "EARLIER-SECRET"));

    // Its copies still restore, and no target prints.
    const rb = try h.run(&.{ "mox", "rollback", "20260101T000000Z" });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    try std.testing.expect(!contains(rb.out, "EARLIER-SECRET"));
    try std.testing.expect(!contains(rb.err, "EARLIER-SECRET"));
    try std.testing.expectEqualStrings(old, try linkTargetOf(io, a, live));
    try std.testing.expectEqualStrings(old2, try linkTargetOf(io, a, try h.liveOf("lnk2")));
    const gen_rb = try read(io, a, try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{try currentId(h)}) }));
    try std.testing.expect(!contains(gen_rb, "EARLIER-SECRET"));
    const d = try testutil.dumpOf(h);
    const l = d.path(live).?.link.?;
    try std.testing.expect(l.mark == .unmarked and l.rolled_back);
    const store = try mox.state.Store.init(a, h.state);
    const cur = (try mox.state.recovery.readGeneration(a, io, store, try currentId(h), null)).?;
    try std.testing.expectEqualStrings("lnk", cur.paths.get(live).?.source_key.?);
    const p2 = d.path(try h.liveOf("lnk2")).?;
    try std.testing.expect(p2.link == null);
    try std.testing.expect(!p2.link_residue.?.secret);

    // The one recorded as put back shows as a redacted line where a file
    // now belongs.
    try writeRepo(io, &tmp, "repo/src/lnk", "now a file\n");
    const back = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(!contains(back.out, "EARLIER-SECRET"));
    try std.testing.expect(contains(back.out, "-" ++ redacted_line ++ "\n+now a file\n"));
    try Io.Dir.cwd().deleteFile(io, try h.srcOf("lnk"));

    // The one restored with no note that mox planted it is not added.
    const add = try h.runIn(h.home, &.{ "mox", "add", "lnk2" });
    try std.testing.expectEqual(@as(u8, 1), add.rc);
    try std.testing.expect(contains(add.err, try tilde(a, "mox add: ~/lnk2: an earlier mox kept a link here without saying whether a secret built it, so adding it could put the value in the repo. Write its source with the secret's reference, or pass --cleartext-secrets to add it as it is\n")));
    try std.testing.expect(!exists(io, try h.srcOf("lnk2")));

    // Uninstall strips the records and keeps the earlier copies as they were.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "uninstall" })).rc);
    const after = try h.run(&.{ "mox", "snapshot", "20260101T000000Z" });
    try std.testing.expectEqualStrings(legacy, after.out);
}

test "snapshot: a link judged by its link record and what its release left alone: no target kept where mox planted it from a secret or an earlier mox recorded it, kept where the user made it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    const Case = enum { unmarked, repointed, user_link, user_file, member };
    for ([_]Case{ .unmarked, .repointed, .user_link, .user_file, .member }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try withSecretFile(a, io, &tmp, "LNKSNAP-8e9f");
        const h = s.h;
        const live = try h.liveOf("lnk");
        const want: []const u8 = switch (case) {
            .unmarked => blk: {
                // An earlier mox recorded the link that stands there.
                try testutil.earlierState(h, "20260101T000000Z", try testutil.earlierLink(h, live, "lnk", "/nonexistent/earlier", false), "");
                try Io.Dir.cwd().symLink(io, "/nonexistent/earlier", live, .{});
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
                try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/now\n");
                const note = "the snapshot {s} a target for ~/lnk: an earlier mox recorded it without saying whether a secret built it, so rollback cannot restore it\n";
                const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
                try std.testing.expect(contains(dry.out, try tilde(a, try std.fmt.allocPrint(a, note, .{"would not keep"}))));
                const r = try h.run(&.{ "mox", "apply" });
                try std.testing.expectEqual(@as(u8, 0), r.rc);
                try std.testing.expect(contains(r.out, try tilde(a, "  the snapshot keeps no target for ~/lnk: an earlier mox recorded it without saying whether a secret built it, so rollback cannot restore it\n")));
                break :blk "lnk link (not kept: an earlier mox recorded it without saying whether a secret built it)\n";
            },
            .repointed => blk: {
                // The user re-pointed a link mox planted from a secret.
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
                try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
                try Io.Dir.cwd().deleteFile(io, live);
                try Io.Dir.cwd().symLink(io, "/nonexistent/user-made", live, .{});
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
                break :blk "lnk link (not kept: its target held a secret mox resolved)\n";
            },
            .user_link => blk: {
                // The user made a link where mox wrote a secret into a file.
                try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "a\ntok={s}\n", .{s.ref}));
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
                try Io.Dir.cwd().deleteFile(io, live);
                try Io.Dir.cwd().symLink(io, "/nonexistent/user-made", live, .{});
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
                try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/now\n");
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
                break :blk "lnk link -> /nonexistent/user-made\n";
            },
            .user_file => blk: {
                // The user made a file where mox planted a link from a secret.
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
                try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
                try Io.Dir.cwd().deleteFile(io, live);
                try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "mine\n" });
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
                try writeRepo(io, &tmp, "repo/src/lnk", "now a file\n");
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
                const ids = try testutil.snapshotIds(h);
                try std.testing.expect(try testutil.snapshotHolds(h, ids[ids.len - 1], "lnk", "mine\n"));
                break :blk "";
            },
            .member => blk: {
                // A directory replaced whole holds a link mox planted from a
                // secret.
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"d/lnk\"]\nsymlink = true\n");
                try writeRepo(io, &tmp, "repo/src/d/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
                try Io.Dir.cwd().deleteFile(io, try h.srcOf("d/lnk"));
                try Io.Dir.cwd().deleteDir(io, try h.srcOf("d"));
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"d\"]\nsymlink = true\n");
                try writeRepo(io, &tmp, "repo/src/d", "/nonexistent/dir-link\n");
                const r = try h.run(&.{ "mox", "apply", "--overwrite" });
                try std.testing.expectEqual(@as(u8, 0), r.rc);
                try std.testing.expect(contains(r.out, try tilde(a, "  the snapshot keeps no target for ~/d/lnk: its target held a secret mox resolved, so rollback cannot restore it\n")));
                break :blk "d dir\n  d/lnk link (not kept: its target held a secret mox resolved)\n";
            },
        };
        try std.testing.expect(!try stateHolds(h, "LNKSNAP-8e9f"));
        if (want.len == 0) continue;
        const ids = try testutil.snapshotIds(h);
        const listed = try h.run(&.{ "mox", "snapshot", ids[ids.len - 1] });
        try std.testing.expectEqualStrings(want, listed.out);
    }
}

test "records: a link record keeps its target when plain and its hash alone when a secret or an earlier mox built it, is compared by hash, and is re-marked by a composition it matches" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LNKREC-6a7b");
    const h = s.h;
    // Earlier records: one the composition matches, drifted; one put back
    // by rollback, drifted; one the composition does not match.
    var paths: std.ArrayList(u8) = .empty;
    for ([_]struct { []const u8, bool }{ .{ "drifted", false }, .{ "rolled", true }, .{ "other", false } }, 0..) |e, i| {
        if (i > 0) try paths.append(a, ',');
        try paths.appendSlice(a, try testutil.earlierLink(h, try h.liveOf(e[0]), e[0], "/nonexistent/earlier", e[1]));
        try Io.Dir.cwd().symLink(io, "/nonexistent/user-made", try h.liveOf(e[0]), .{});
    }
    try testutil.earlierState(h, "20260101T000000Z", paths.items, "");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"plain\"]\nsymlink = true\n[\"secret\"]\nsymlink = true\n[\"drifted\"]\nsymlink = true\n[\"rolled\"]\nsymlink = true\n[\"other\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/plain", "/nonexistent/plain\n");
    try writeRepo(io, &tmp, "repo/src/secret", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try writeRepo(io, &tmp, "repo/src/drifted", "/nonexistent/earlier\n");
    try writeRepo(io, &tmp, "repo/src/rolled", "/nonexistent/earlier\n");
    try writeRepo(io, &tmp, "repo/src/other", "/nonexistent/now\n");
    try std.testing.expectEqual(@as(u8, 1), (try h.run(&.{ "mox", "apply" })).rc);

    const d = try testutil.dumpOf(h);
    const Want = struct { []const u8, mox.apply.applied.LinkMark, bool, []const u8 };
    for ([_]Want{
        .{ "plain", .plain, false, "/nonexistent/plain" },
        .{ "secret", .secret, false, "/nonexistent/LNKREC-6a7b/x" },
        .{ "drifted", .plain, false, "/nonexistent/earlier" },
        .{ "rolled", .plain, true, "/nonexistent/earlier" },
        .{ "other", .unmarked, false, "/nonexistent/earlier" },
    }) |w| {
        const l = d.path(try h.liveOf(w[0])).?.link.?;
        try std.testing.expectEqual(w[1], l.mark);
        try std.testing.expectEqual(w[2], l.rolled_back);
        try std.testing.expectEqualSlices(u8, &mox.apply.applied.linkHash(w[3]), &l.sha256);
    }
    try std.testing.expect(!try stateHolds(h, "LNKREC-6a7b"));

    // Unchanged, and a re-point mox may make, by hash.
    const again = try h.run(&.{ "mox", "apply", try h.liveOf("plain"), try h.liveOf("secret") });
    try std.testing.expectEqual(@as(u8, 0), again.rc);
    try std.testing.expect(contains(again.out, try tilde(a, "  unchanged ~/plain -> /nonexistent/plain\n")));
    try writeRepo(io, &tmp, "repo/src/plain", "/nonexistent/plain-2\n");
    try writeRepo(io, &tmp, "repo/src/secret", try std.fmt.allocPrint(a, "/nonexistent/{s}/y\n", .{s.ref}));
    const moved = try h.run(&.{ "mox", "apply", try h.liveOf("plain"), try h.liveOf("secret") });
    try std.testing.expectEqual(@as(u8, 0), moved.rc);
    try std.testing.expect(contains(moved.out, try tilde(a, "  symlinked ~/plain -> /nonexistent/plain-2\n")));
    try std.testing.expectEqualStrings("/nonexistent/LNKREC-6a7b/y", try linkTargetOf(io, a, try h.liveOf("secret")));
    // A re-point the user made is drift.
    try Io.Dir.cwd().deleteFile(io, try h.liveOf("secret"));
    try Io.Dir.cwd().symLink(io, "/nonexistent/LNKREC-6a7b/z", try h.liveOf("secret"), .{});
    try std.testing.expectEqual(@as(u8, 1), (try h.run(&.{ "mox", "apply", try h.liveOf("secret") })).rc);
}

test "rollback: a link whose snapshot kept its target is put back and recorded plain where mox planted it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const live = try h.liveOf("lnk");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/first\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/second\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const ids = try testutil.snapshotIds(h);
    try std.testing.expectEqualStrings("lnk link -> /nonexistent/first\n", (try h.run(&.{ "mox", "snapshot", ids[ids.len - 1] })).out);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    try std.testing.expectEqualStrings("/nonexistent/first", try linkTargetOf(io, a, live));
    const l = (try testutil.dumpOf(h)).path(live).?.link.?;
    try std.testing.expect(l.mark == .plain and l.rolled_back);
    try std.testing.expectEqualSlices(u8, &mox.apply.applied.linkHash("/nonexistent/first"), &l.sha256);
}

test "apply: a link mox planted from a secret, left behind a directory that became a symlink, is released, so add refuses it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "LNKPARENT-8c9d", "sub/lnk");
    const h = s.h;
    const real = try std.fs.path.join(a, &.{ h.root, "real-sub" });
    try Io.Dir.rename(Io.Dir.cwd(), try h.liveOf("sub"), Io.Dir.cwd(), real, io);
    try Io.Dir.cwd().symLink(io, real, try h.liveOf("sub"), .{});
    try writeRepo(io, &tmp, "repo/src/sub/lnk", try std.fmt.allocPrint(a, "# mox: when os=linux\n/nonexistent/{s}/x\n", .{s.ref}));
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const p = (try testutil.dumpOf(h)).path(try h.liveOf("sub/lnk")).?;
    try std.testing.expect(p.link == null);
    try std.testing.expect(p.link_residue.?.secret);
    try std.testing.expectEqualStrings("/nonexistent/LNKPARENT-8c9d/x", try linkTargetOf(io, a, try std.fs.path.join(a, &.{ real, "lnk" })));
}

test "residue rule: a partially owned file patched through a link mox planted from a secret keeps that link from being kept or added" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    const value = "LNKOWN-1a2b";
    for ([_]bool{ false, true }) |readd| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try withSecretFile(a, io, &tmp, value);
        const h = s.h;
        const behind = try std.fs.path.join(a, &.{ h.root, "real", value, "cfg.toml" });
        try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(behind).?);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = behind, .data = "[a]\nx = 0\n" });
        try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"cfg.toml\"]\nsymlink = true\n");
        try writeRepo(io, &tmp, "repo/src/cfg.toml", try std.fmt.allocPrint(a, "{s}/real/{s}/cfg.toml\n", .{ h.root, s.ref }));
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", try h.liveOf("cfg.toml") })).rc);

        // The source comes back owning part of the file behind the link.
        try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
        try writeRepo(io, &tmp, "repo/src/cfg.toml", "# mox: own a\n[a]\nx = 1\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
        try std.testing.expectEqualStrings("[a]\nx = 1\n", try read(io, a, behind));
        try std.testing.expectEqualStrings(behind, try linkTargetOf(io, a, try h.liveOf("cfg.toml")));

        if (readd) {
            try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", try h.liveOf("cfg.toml") })).rc);
            const r = try h.run(&.{ "mox", "add", try h.liveOf("cfg.toml") });
            try std.testing.expectEqual(@as(u8, 1), r.rc);
            try std.testing.expect(contains(r.err, try tilde(a, "mox add: ~/cfg.toml: mox planted a link here from a secret, so adding it could put the value in the repo.")));
            try std.testing.expect(!exists(io, try h.srcOf("cfg.toml")));
        } else {
            try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"cfg.toml\"]\nsymlink = true\n");
            try writeRepo(io, &tmp, "repo/src/cfg.toml", "/nonexistent/plain-other\n");
            const r = try h.run(&.{ "mox", "apply", "--overwrite" });
            try std.testing.expectEqual(@as(u8, 0), r.rc);
            try std.testing.expect(contains(r.out, try tilde(a, "  the snapshot keeps no target for ~/cfg.toml: its target held a secret mox resolved, so rollback cannot restore it\n")));
        }
        try std.testing.expect(!try stateHolds(h, value));
    }
}

test "residue rule: a case-only rename of the source of a link mox planted from a secret leaves its residue at the new spelling" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LNKCASE-3c4d");
    const h = s.h;
    if (!try testutil.foldsCase(h, h.home)) return error.SkipZigTest;
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"Lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/Lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    // Renamed by case alone, now naming a plain target.
    try Io.Dir.cwd().deleteFile(io, try h.srcOf("Lnk"));
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/plain\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 1), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect((try testutil.dumpOf(h)).path(try h.liveOf("lnk")).?.link_residue.?.secret);

    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.out, try tilde(a, "  the snapshot keeps no target for ~/lnk: its target held a secret mox resolved, so rollback cannot restore it\n")));
    try std.testing.expect(!try stateHolds(h, "LNKCASE-3c4d"));
}

test "add: a path spelled in another case on a case-insensitive volume is judged by the records and residue of the path it names, link and file alike" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LNKSPELL-5e6f");
    const h = s.h;
    if (!try testutil.foldsCase(h, h.home)) return error.SkipZigTest;
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try writeRepo(io, &tmp, "repo/src/.cfg", try std.fmt.allocPrint(a, "a\ntok={s}\nz\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "lnk" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", ".cfg" })).rc);

    const link = try h.runIn(h.home, &.{ "mox", "add", "LNK" });
    try std.testing.expectEqual(@as(u8, 1), link.rc);
    try std.testing.expect(contains(link.err, try tilde(a, "mox add: ~/LNK: a link mox planted from a secret at ~/lnk, which names this path, held a secret mox resolved, so adding it")));
    const file = try h.runIn(h.home, &.{ "mox", "add", ".CFG" });
    try std.testing.expectEqual(@as(u8, 1), file.rc);
    try std.testing.expect(contains(file.err, try tilde(a, "mox add: ~/.CFG: mox wrote a secret into this file")));
    try std.testing.expect(!contains(link.err, "LNKSPELL") and !contains(file.err, "LNKSPELL"));
}

test "upgrade: a link an earlier mox released is seeded an unmarked residue once, so add refuses it and a later snapshot keeps no target" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const live = try h.liveOf("lnk");
    const old = "/nonexistent/EARLIER-REL-7e8f/x";
    // An earlier mox planted the link, then released it, keeping nothing.
    try testutil.earlierGeneration(h, "20260101T000000Z", null, try testutil.earlierLink(h, live, "lnk", old, false), "");
    try testutil.earlierGeneration(h, "20260101T000001Z", "20260101T000000Z", "", "");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try statePath(h, &.{ "v2", "current" }), .data = "20260101T000001Z 20260101T000000Z\n" });
    try Io.Dir.cwd().symLink(io, old, live, .{});
    const why = try tilde(a, "mox add: ~/lnk: an earlier mox kept a link here without saying whether a secret built it, so adding it could put the value in the repo.");

    const first = try h.runIn(h.home, &.{ "mox", "add", "lnk" });
    try std.testing.expectEqual(@as(u8, 1), first.rc);
    try std.testing.expect(contains(first.err, why));

    // The first generation this version writes keeps it.
    try writeRepo(io, &tmp, "repo/src/.zshrc", "z\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", try h.liveOf(".zshrc") })).rc);
    try std.testing.expect((try testutil.dumpOf(h)).path(live).?.link_residue != null);
    const later = try h.runIn(h.home, &.{ "mox", "add", "lnk" });
    try std.testing.expectEqual(@as(u8, 1), later.rc);
    try std.testing.expect(contains(later.err, why));

    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/plain\n");
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.out, try tilde(a, "  the snapshot keeps no target for ~/lnk: an earlier mox kept a link here without saying whether a secret built it, so rollback cannot restore it\n")));
    const gen = try read(io, a, try statePath(h, &.{ "v2", "gen", try std.fmt.allocPrint(a, "{s}.json", .{try currentId(h)}) }));
    try std.testing.expect(!contains(gen, "EARLIER-REL"));
}

var planting_state: []const u8 = "";
var planting_journal: ?[]const u8 = null;

test "apply: a link planted from a secret is journalled not vouched for before it stands, and its record clears that" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LNKPLANT-9a0b");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    planting_state = h.state;
    planting_journal = null;
    mox.state.recovery.before_commit_point = struct {
        fn look(io_: Io) void {
            mox.state.recovery.before_commit_point = null;
            const pending = std.fs.path.join(std.testing.allocator, &.{ planting_state, "v2", "pending" }) catch unreachable;
            defer std.testing.allocator.free(pending);
            var dir = Io.Dir.cwd().openDir(io_, pending, .{ .iterate = true }) catch unreachable;
            defer dir.close(io_);
            var it = dir.iterate();
            const e = (it.next(io_) catch unreachable).?;
            planting_journal = dir.readFileAlloc(io_, e.name, std.testing.allocator, .limited(1 << 20)) catch unreachable;
        }
    }.look;
    defer mox.state.recovery.before_commit_point = null;
    defer if (planting_journal) |j| std.testing.allocator.free(j);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const j = planting_journal.?;
    const key = try mox.state.generation.encodeKey(a, try h.liveOf("lnk"));
    const noted = std.mem.indexOf(u8, j, try std.fmt.allocPrint(a, "\"key\":\"{s}\",\"set\":\"link_residue\"", .{key})).?;
    const recorded = std.mem.indexOf(u8, j, try std.fmt.allocPrint(a, "\"key\":\"{s}\",\"set\":\"paths\"", .{key})).?;
    const cleared = std.mem.indexOf(u8, j, try std.fmt.allocPrint(a, "\"delete\":\"link_residue\",\"key\":\"{s}\"", .{key})).?;
    try std.testing.expect(noted < recorded and noted < cleared);
    try std.testing.expect((try testutil.dumpOf(h)).path(try h.liveOf("lnk")).?.link_residue == null);
}

test "dry run: a link the snapshot would keep no target of is named at every place a run would keep one" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    const How = enum { member, exact_link, exact_dir, leaf, planted };
    for ([_]How{ .member, .exact_link, .exact_dir, .leaf, .planted }) |how| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try withSecretFile(a, io, &tmp, "LNKDRY-c1d2");
        const h = s.h;
        const name: []const u8 = switch (how) {
            .member => "d/lnk",
            .exact_link => "x/lnk",
            .exact_dir => "x/in/lnk",
            .leaf => ".config/id-a.inc",
            .planted => "lnk",
        };
        const plant = struct {
            fn f(a_: std.mem.Allocator, io_: Io, tmp_: *std.testing.TmpDir, h_: Harness, ref: []const u8, n: []const u8) !void {
                try writeRepo(io_, tmp_, "repo/.mox/attributes.toml", try std.fmt.allocPrint(a_, "[\"{s}\"]\nsymlink = true\n", .{n}));
                try writeRepo(io_, tmp_, try std.fmt.allocPrint(a_, "repo/src/{s}", .{n}), try std.fmt.allocPrint(a_, "/nonexistent/{s}/x\n", .{ref}));
                try std.testing.expectEqual(@as(u8, 0), (try h_.run(&.{ "mox", "apply" })).rc);
            }
        }.f;
        var argv: []const []const u8 = &.{ "mox", "apply", "--overwrite", "--dry-run" };
        switch (how) {
            .member => {
                try plant(a, io, &tmp, h, s.ref, name);
                try Io.Dir.cwd().deleteFile(io, try h.srcOf("d/lnk"));
                try Io.Dir.cwd().deleteDir(io, try h.srcOf("d"));
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"d\"]\nsymlink = true\n");
                try writeRepo(io, &tmp, "repo/src/d", "/nonexistent/dir-link\n");
            },
            .exact_link, .exact_dir => {
                try writeRepo(io, &tmp, "repo/src/x/keep", "k\n");
                try writeRepo(io, &tmp, "repo/src/x/.mox-exact", "");
                try plant(a, io, &tmp, h, s.ref, name);
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", try h.liveOf(name) })).rc);
            },
            .leaf => {
                // A generated leaf a link now stands at, where a link mox
                // planted from a secret was released.
                try writeRepo(io, &tmp, "repo/src/.config/gen.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
                try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
                const leaf = try h.liveOf(name);
                try Io.Dir.cwd().deleteFile(io, leaf);
                try Io.Dir.cwd().symLink(io, "/nonexistent/LNKDRY-c1d2/x", leaf, .{});
                try testutil.editCurrent(h, struct {
                    fn f(arena_: std.mem.Allocator, g: *mox.state.generation.Generation, l: []const u8) !void {
                        try g.link_residue.put(arena_, l, .{ .sha256 = mox.apply.applied.linkHash("/nonexistent/LNKDRY-c1d2/x"), .secret = true });
                    }
                }.f, leaf);
                try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"b\"\n");
            },
            .planted => {
                try plant(a, io, &tmp, h, s.ref, name);
                try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
                try writeRepo(io, &tmp, "repo/src/lnk", "now a file\n");
                argv = &.{ "mox", "apply", "--dry-run" };
            },
        }
        const dry = try h.run(argv);
        try std.testing.expect(contains(dry.out, try tilde(a, try std.fmt.allocPrint(a, "  the snapshot would not keep a target for ~/{s}: its target held a secret mox resolved, so rollback cannot restore it\n", .{name}))));
        try std.testing.expect(!contains(dry.out, "LNKDRY"));
    }
}

test "apply --overwrite: a drifted link whose record the composition matches is judged by the composition's mark, in the dry run and the snapshot alike" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    const Case = enum { unmarked, secret_now_literal, plain_now_secret };
    for ([_]Case{ .unmarked, .secret_now_literal, .plain_now_secret }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try withSecretFile(a, io, &tmp, "LNKMARK-e3f4");
        const h = s.h;
        const live = try h.liveOf("lnk");
        const spelled = "/nonexistent/LNKMARK-e3f4/x\n";
        try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
        switch (case) {
            .unmarked => {
                try testutil.earlierState(h, "20260101T000000Z", try testutil.earlierLink(h, live, "lnk", "/nonexistent/earlier", false), "");
                try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/earlier\n");
            },
            .secret_now_literal => {
                try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
                try Io.Dir.cwd().deleteFile(io, live);
                try writeRepo(io, &tmp, "repo/src/lnk", spelled);
            },
            .plain_now_secret => {
                try writeRepo(io, &tmp, "repo/src/lnk", spelled);
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
                try Io.Dir.cwd().deleteFile(io, live);
                try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
            },
        }
        try Io.Dir.cwd().symLink(io, "/nonexistent/user-made", live, .{});
        const kept = case != .plain_now_secret;
        const dry = try h.run(&.{ "mox", "apply", "--overwrite", "--dry-run" });
        try std.testing.expectEqual(!kept, contains(dry.out, "would not keep a target"));
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
        const ids = try testutil.snapshotIds(h);
        const listed = try h.run(&.{ "mox", "snapshot", ids[ids.len - 1] });
        try std.testing.expectEqualStrings(if (kept) "lnk link -> /nonexistent/user-made\n" else "lnk link (not kept: its target held a secret mox resolved)\n", listed.out);
    }
}

test "rollback: a link the snapshot kept no target of that already stands as it was is left alone" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "LNKTHERE-5a6b", "lnk");
    const h = s.h;
    const live = try h.liveOf("lnk");
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/y\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, live);
    try Io.Dir.cwd().symLink(io, "/nonexistent/LNKTHERE-5a6b/x", live, .{});
    const r = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.out, "Restored 0 file(s)"));
    try std.testing.expect(!contains(r.err, "ERROR"));
}

test "snapshot: a link of a run recovery folds in memory only names the journal that keeps it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "z\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const base = try read(io, a, try statePath(h, &.{ "v2", "current" }));
    const part = (try mox.state.draft.partOf(a, io, h.repo, h.home)).hex;
    const line = try std.fmt.allocPrint(a, "{{\"base\":\"{s}\",\"expects_private\":false,\"holder\":\"1 - boot\",\"part\":\"{s}\",\"parts_entry\":{{\"home\":\"/h\",\"repo\":\"/r\"}},\"run_kind\":\"apply\",\"undoes\":null}}\n", .{ try std.mem.replaceOwned(u8, a, base, "\n", "\\n"), &part });
    const op = "{\"key\":\"lnk\",\"set\":\"displaced\",\"value\":{\"root\":null,\"target\":\"/nonexistent/FOLDED-7c8d\",\"type\":\"link\"}}\n";
    const path = try statePath(h, &.{ "v2", "pending", "20990101T000000Z.jsonl" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(a, u8, &.{ line, op }) });

    const r = try h.run(&.{ "mox", "snapshot", "20990101T000000Z" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "lnk link (kept by an earlier mox; journal {s} keeps it under key lnk)\n", .{path}), r.out);
}

test "identity rule: a link mox planted from a secret and released is judged under every path that names it: a symlinked parent, its real spelling, a hard link" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "LNKALIAS-7f80", "d/lnk");
    const h = s.h;
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "d/lnk" })).rc);
    // `~/d` becomes a link to the directory that now holds the link, and a
    // hard link names the link too.
    try Io.Dir.rename(Io.Dir.cwd(), try h.liveOf("d"), Io.Dir.cwd(), try h.liveOf("realdir"), io);
    try Io.Dir.cwd().symLink(io, "realdir", try h.liveOf("d"), .{});
    try Io.Dir.hardLink(Io.Dir.cwd(), try h.liveOf("realdir/lnk"), Io.Dir.cwd(), try h.liveOf("twin"), io, .{});

    // Under another path, the refusal names the path whose residue gives
    // it, never saying mox planted the link judged.
    const alias = "a link mox planted from a secret at ~/d/lnk, which names this path, held a secret mox resolved";
    for ([_][]const u8{ "d/lnk", "realdir/lnk", "twin" }) |name| {
        const r = try h.runIn(h.home, &.{ "mox", "add", name });
        try std.testing.expectEqual(@as(u8, 1), r.rc);
        const why = if (std.mem.eql(u8, name, "d/lnk")) "mox planted a link here from a secret" else alias;
        try std.testing.expect(contains(r.err, try tilde(a, try std.fmt.allocPrint(a, "mox add: ~/{s}: {s}, so adding it could put the value in the repo.", .{ name, why }))));
        try std.testing.expect(!exists(io, try h.srcOf(name)));
    }

    // A snapshot taken under the real spelling keeps no target either, and
    // says so the same way, then and in its listing.
    try Io.Dir.cwd().deleteFile(io, try h.liveOf("twin"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"realdir/lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/realdir/lnk", "/nonexistent/plain\n");
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.out, try tilde(a, try std.fmt.allocPrint(a, "  the snapshot keeps no target for ~/realdir/lnk: {s}, so rollback cannot restore it\n", .{alias}))));
    const listed = try h.run(&.{ "mox", "snapshot", try currentId(h) });
    try std.testing.expect(contains(listed.out, try tilde(a, try std.fmt.allocPrint(a, "realdir/lnk link (not kept: {s})\n", .{alias}))));
    try std.testing.expect(!try stateHolds(h, "LNKALIAS-7f80"));

    // commit judges a re-pointed link the same way.
    try Io.Dir.cwd().deleteFile(io, try h.liveOf("realdir/lnk"));
    try Io.Dir.cwd().symLink(io, "/nonexistent/userpick", try h.liveOf("realdir/lnk"), .{});
    const c = try h.run(&.{ "mox", "commit", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 1), c.rc);
    try std.testing.expect(contains(c.out, try tilde(a, try std.fmt.allocPrint(a, "  manual: ~/realdir/lnk (symlink target changed, but {s}; keeping could put the value in the source -- edit the source directly)\n", .{alias}))));
}

test "identity rule: a refusal an earlier mox's record or note under another path gives names that path, in add and in commit" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |recorded| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setup(a, io, &tmp);
        // `~/d` is a link to `~/realdir`, where the link stands; an earlier
        // mox recorded it, or released it under a tombstone, as `d/lnk`.
        const old = "/nonexistent/K12-earlier";
        try Io.Dir.cwd().createDirPath(io, try h.liveOf("realdir"));
        try Io.Dir.cwd().symLink(io, "realdir", try h.liveOf("d"), .{});
        try Io.Dir.cwd().symLink(io, old, try h.liveOf("realdir/lnk"), .{});
        const alias_rec = try testutil.earlierLink(h, try h.liveOf("d/lnk"), "d/lnk", old, false);
        try testutil.earlierState(h, "20260101T000000Z", if (recorded) alias_rec else "", "");
        if (!recorded) try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"d/lnk\"]\nreleased = true\n");
        const why = if (recorded)
            "an earlier mox recorded a link at ~/d/lnk, which names this path, without saying whether a secret built it"
        else
            "an earlier mox kept a link at ~/d/lnk, which names this path, without saying whether a secret built it";

        const r = try h.runIn(h.home, &.{ "mox", "add", "realdir/lnk" });
        try std.testing.expectEqual(@as(u8, 1), r.rc);
        try std.testing.expect(contains(r.err, try tilde(a, try std.fmt.allocPrint(a, "mox add: ~/realdir/lnk: {s}, so adding it could put the value in the repo.", .{why}))));

        // `realdir/lnk` itself recorded as its source composes, re-pointed.
        const own = try testutil.earlierLink(h, try h.liveOf("realdir/lnk"), "realdir/lnk", old, false);
        try testutil.earlierState(h, "20260101T000000Z", if (recorded) try std.mem.concat(a, u8, &.{ alias_rec, ",", own }) else own, "");
        try writeRepo(io, &tmp, "repo/.mox/attributes.toml", if (recorded) "[\"realdir/lnk\"]\nsymlink = true\n" else "[\"d/lnk\"]\nreleased = true\n\n[\"realdir/lnk\"]\nsymlink = true\n");
        try writeRepo(io, &tmp, "repo/src/realdir/lnk", old ++ "\n");
        try Io.Dir.cwd().deleteFile(io, try h.liveOf("realdir/lnk"));
        try Io.Dir.cwd().symLink(io, "/nonexistent/K12-user", try h.liveOf("realdir/lnk"), .{});
        const c = try h.run(&.{ "mox", "commit", "--dry-run" });
        try std.testing.expectEqual(@as(u8, 1), c.rc);
        try std.testing.expect(contains(c.out, try tilde(a, try std.fmt.allocPrint(a, "  manual: ~/realdir/lnk (symlink target changed, but {s} -- edit the source directly)\n", .{why}))));
    }
}

test "identity rule: add --own through a link is judged by the records of the file the link points to" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "OWNTHROUGH-91a2");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/app.toml", try std.fmt.allocPrint(a, "[a]\ntok = \"{s}\"\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().symLink(io, try h.liveOf("app.toml"), try h.liveOf("view.toml"), .{});

    const r = try h.runIn(h.home, &.{ "mox", "add", "--own", "a", "view.toml" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(contains(r.err, try tilde(a, "mox add: ~/view.toml: mox wrote a secret into this file, so adding it would put the value in the repo")));
    try std.testing.expect(!contains(r.err, "OWNTHROUGH"));
    try std.testing.expect(!exists(io, try h.srcOf("view.toml")));
}

test "upgrade: a link an earlier mox released that only a tombstone names is seeded an unmarked residue, kept once a generation is written" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const live = try h.liveOf("lnk");
    try testutil.earlierState(h, "20260101T000000Z", "", "");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nreleased = true\n");
    try Io.Dir.cwd().symLink(io, "/nonexistent/EARLIER-TOMB-2b3c/x", live, .{});
    const why = try tilde(a, "mox add: ~/lnk: an earlier mox kept a link here without saying whether a secret built it, so adding it could put the value in the repo.");

    const first = try h.runIn(h.home, &.{ "mox", "add", "lnk" });
    try std.testing.expectEqual(@as(u8, 1), first.rc);
    try std.testing.expect(contains(first.err, why));

    try writeRepo(io, &tmp, "repo/src/.zshrc", "z\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect((try testutil.dumpOf(h)).path(live).?.link_residue != null);
    const later = try h.runIn(h.home, &.{ "mox", "add", "lnk" });
    try std.testing.expectEqual(@as(u8, 1), later.rc);
    try std.testing.expect(contains(later.err, why));
}

var dropped_state: []const u8 = "";
var dropped_journal: ?[]const u8 = null;

/// The journal of the run committing next under `state`, read at its commit
/// point, kept in `dropped_journal`.
fn catchJournal(state_dir: []const u8) void {
    dropped_state = state_dir;
    dropped_journal = null;
    mox.state.recovery.before_commit_point = struct {
        fn look(io_: Io) void {
            mox.state.recovery.before_commit_point = null;
            const pending = std.fs.path.join(std.testing.allocator, &.{ dropped_state, "v2", "pending" }) catch unreachable;
            defer std.testing.allocator.free(pending);
            var dir = Io.Dir.cwd().openDir(io_, pending, .{ .iterate = true }) catch unreachable;
            defer dir.close(io_);
            var it = dir.iterate();
            const e = (it.next(io_) catch unreachable).?;
            dropped_journal = dir.readFileAlloc(io_, e.name, std.testing.allocator, .limited(1 << 20)) catch unreachable;
        }
    }.look;
}

/// Whether `j` drops the link record at `key`, then notes a link residue
/// there, then records the path again, in that order.
fn dropsThenNotesThenRecords(a: std.mem.Allocator, j: []const u8, key: []const u8) !bool {
    const dropped = std.mem.indexOf(u8, j, try std.fmt.allocPrint(a, "\"delete\":\"paths\",\"key\":\"{s}\"", .{key})) orelse return false;
    const noted = std.mem.indexOfPos(u8, j, dropped, try std.fmt.allocPrint(a, "\"key\":\"{s}\",\"set\":\"link_residue\"", .{key})) orelse return false;
    _ = std.mem.indexOfPos(u8, j, noted, try std.fmt.allocPrint(a, "\"key\":\"{s}\",\"set\":\"paths\"", .{key})) orelse return false;
    return true;
}

test "apply and rollback: the link record is dropped and a link residue noted in its place before a link not vouched for stands, so a run killed before its record is never vouched for by the record before it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    defer mox.state.recovery.before_commit_point = null;
    defer if (dropped_journal) |j| std.testing.allocator.free(j);

    // apply: a plain link mox planted, re-pointed to one a secret builds.
    const s = try withSecretFile(a, io, &tmp, "LNKDROP-4d5e");
    const h = s.h;
    const key = try mox.state.generation.encodeKey(a, try h.liveOf("lnk"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/plain\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    catchJournal(h.state);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(try dropsThenNotesThenRecords(a, dropped_journal.?, key));
    std.testing.allocator.free(dropped_journal.?);
    dropped_journal = null;

    // rollback: a link an earlier mox kept, put back where its record stands.
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    const h2 = try setup(a, io, &tmp2);
    const live = try h2.liveOf("lnk");
    const old = "/nonexistent/EARLIER-DROP/x";
    const displaced = try std.fmt.allocPrint(a, "\"lnk\":{{\"type\":\"link\",\"target\":\"{s}\",\"planted\":{{\"live\":\"{s}\",\"target\":\"{s}\",\"part\":\"{{part}}\"}}}}", .{
        try mox.apply.applied.pctEncode(a, old),
        try mox.apply.applied.pctEncode(a, live),
        try mox.apply.applied.pctEncode(a, old),
    });
    try testutil.earlierState(h2, "20260101T000000Z", try testutil.earlierLink(h2, live, "lnk", old, false), displaced);
    catchJournal(h2.state);
    try std.testing.expectEqual(@as(u8, 0), (try h2.run(&.{ "mox", "rollback", "20260101T000000Z" })).rc);
    try std.testing.expect(try dropsThenNotesThenRecords(a, dropped_journal.?, try mox.state.generation.encodeKey(a, live)));
    const l = (try testutil.dumpOf(h2)).path(live).?;
    try std.testing.expect(l.link.?.mark == .unmarked and l.link_residue == null);
}

test "upgrade: a tombstone an earlier mox left is noted as a link residue durably, whichever command commits first, a recovered fold included, and only where a link stands" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    const First = enum { remove, rollback, fold, private };
    for ([_]First{ .remove, .rollback, .fold, .private }) |first| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setup(a, io, &tmp);
        const live = try h.liveOf("lnk");
        const f = try h.liveOf("f.txt");
        // An earlier mox planted `lnk` from a secret and released it; the
        // generation naming it has aged out, and its tombstone stays.
        const f_record = try std.fmt.allocPrint(a, "\"{s}\":{{\"part\":\"{{part}}\",\"source_key\":\"f.txt\",\"kind\":\"file\",\"file\":{{\"sha256\":\"{s}\",\"cache_blob\":null,\"provenance_blob\":null}}}}", .{ try mox.state.generation.encodeKey(a, f), &mox.apply.applied.contentHashHex("one\n") });
        const other = "\"other\":{\"type\":\"link\",\"target\":\"/nonexistent/other\"}";
        try testutil.earlierState(h, "20260101T000000Z", f_record, other);
        try writeRepo(io, &tmp, "repo/src/f.txt", "one\n");
        try writeRepo(io, &tmp, "home/f.txt", "one\n");
        const tombstones = "[\"lnk\"]\nreleased = true\n\n[\"gone\"]\nreleased = true\n";
        if (first == .private) {
            try writeRepo(io, &tmp, "state/private/.mox/attributes.toml", tombstones);
        } else try writeRepo(io, &tmp, "repo/.mox/attributes.toml", tombstones);
        try Io.Dir.cwd().symLink(io, "/nonexistent/AGED-SECRET-6c7d/x", live, .{});

        switch (first) {
            .remove => try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "f.txt" })).rc),
            .rollback => try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback", "20260101T000000Z" })).rc),
            .fold => {
                // An earlier mox's run that did not finish, folded first.
                const part = (try mox.state.draft.partOf(a, io, h.repo, h.home)).hex;
                const line = try std.fmt.allocPrint(a, "{{\"base\":\"20260101T000000Z\\n\",\"expects_private\":false,\"holder\":\"1 - boot\",\"part\":\"{s}\",\"parts_entry\":{{\"home\":\"/h\",\"repo\":\"/r\"}},\"run_kind\":\"apply\",\"undoes\":null}}\n", .{&part});
                const op = try std.fmt.allocPrint(a, "{{\"key\":\"{s}\",\"set\":\"residue\",\"value\":\"{s}\"}}\n", .{ try mox.state.generation.encodeKey(a, try h.liveOf("x")), &part });
                try Io.Dir.cwd().createDirPath(io, try statePath(h, &.{ "v2", "pending" }));
                try Io.Dir.cwd().writeFile(io, .{ .sub_path = try statePath(h, &.{ "v2", "pending", "20260101T000001Z.jsonl" }), .data = try std.mem.concat(a, u8, &.{ line, op }) });
                try writeRepo(io, &tmp, "repo/src/f.txt", "two\n");
                try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
            },
            .private => {},
        }
        if (first != .private) {
            // The generation the first command commits keeps the note.
            const store = try mox.state.Store.init(a, h.state);
            const cur = (try mox.state.recovery.readGeneration(a, io, store, try currentId(h), null)).?;
            try std.testing.expect(cur.tombstones_seeded);
            try std.testing.expect(cur.link_residue.contains(live));
        }
        const r = try h.runIn(h.home, &.{ "mox", "add", "lnk" });
        try std.testing.expectEqual(@as(u8, 1), r.rc);
        try std.testing.expect(contains(r.err, try tilde(a, "mox add: ~/lnk: an earlier mox kept a link here without saying whether a secret built it")));
        if (first != .remove) continue;
        // None is taken where no link stood.
        const d = try testutil.dumpOf(h);
        try std.testing.expect(d.path(try h.liveOf("gone")) == null or d.path(try h.liveOf("gone")).?.link_residue == null);
        try Io.Dir.cwd().symLink(io, "/nonexistent/mine", try h.liveOf("gone"), .{});
        try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "add", "gone" })).rc);
    }
}

test "residue rule: recording the same link under another spelling clears the residue the first spelling keeps" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "LNKCLEAR-8e9f", "d/lnk");
    const h = s.h;
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "d/lnk" })).rc);
    try std.testing.expect((try testutil.dumpOf(h)).path(try h.liveOf("d/lnk")).?.link_residue != null);
    try Io.Dir.rename(Io.Dir.cwd(), try h.liveOf("d"), Io.Dir.cwd(), try h.liveOf("realdir"), io);
    try Io.Dir.cwd().symLink(io, "realdir", try h.liveOf("d"), .{});
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"realdir/lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/realdir/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const d = try testutil.dumpOf(h);
    try std.testing.expect(d.path(try h.liveOf("realdir/lnk")).?.link.?.mark == .secret);
    if (d.path(try h.liveOf("d/lnk"))) |p| try std.testing.expect(p.link_residue == null);
}

test "apply: a link from a secret that fails to stand leaves the record it would have replaced and no residue" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LNKFAIL-0a1b");
    const h = s.h;
    const live = try h.liveOf("ro/lnk");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"ro/lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/ro/lnk", "/nonexistent/plain\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, live);
    const ro = try h.liveOf("ro");
    try chmodPath(a, ro, 0o500);
    defer chmodPath(a, ro, 0o755) catch {};
    try writeRepo(io, &tmp, "repo/src/ro/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(contains(r.err, "symlink failed"));
    const p = (try testutil.dumpOf(h)).path(live).?;
    try std.testing.expect(p.link_residue == null);
    try std.testing.expect(p.link.?.mark == .plain);
    try std.testing.expectEqualSlices(u8, &mox.apply.applied.linkHash("/nonexistent/plain"), &p.link.?.sha256);
}

test "rollback: a link an earlier mox kept that fails to stand leaves no link residue" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    const live = try h.liveOf("ro/lnk");
    const displaced = try std.fmt.allocPrint(a, "\"ro/lnk\":{{\"type\":\"link\",\"target\":\"{s}\"}}", .{try mox.apply.applied.pctEncode(a, "/nonexistent/EARLIER-1c2d")});
    try testutil.earlierState(h, "20260101T000000Z", "", displaced);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "z\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", try h.liveOf(".zshrc") })).rc);
    const ro = try h.liveOf("ro");
    try Io.Dir.cwd().createDirPath(io, ro);
    try chmodPath(a, ro, 0o500);
    defer chmodPath(a, ro, 0o755) catch {};
    const rb = try h.run(&.{ "mox", "rollback", "20260101T000000Z" });
    try std.testing.expect(rb.rc != 0);
    try std.testing.expect(!exists(io, live));
    if ((try testutil.dumpOf(h)).path(live)) |p| try std.testing.expect(p.link_residue == null);
}

test "hash rule: a link mox planted from a secret, moved or copied to another path, is refused by add and kept by its hash alone" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_]bool{ true, false }) |move| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const value = "HASHMOVE-4e5f";
        const s = try secretLink(a, io, &tmp, value, "lnk");
        const h = s.h;
        const lnk = try h.liveOf("lnk");
        const other = try h.liveOf("other");
        if (move) {
            try Io.Dir.rename(Io.Dir.cwd(), lnk, Io.Dir.cwd(), other, io);
        } else try Io.Dir.cwd().symLink(io, try linkTargetOf(io, a, lnk), other, .{});
        const r = try h.runIn(h.home, &.{ "mox", "add", "other" });
        try std.testing.expectEqual(@as(u8, 1), r.rc);
        try std.testing.expect(contains(r.err, try tilde(a, "mox add: ~/other: its target is one mox planted from a secret, so adding it could put the value in the repo")));
        try std.testing.expect(!exists(io, try h.srcOf("other")));
        try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n\n[\"other\"]\nsymlink = true\n");
        try writeRepo(io, &tmp, "repo/src/other", "/nonexistent/plain\n");
        const ap = try h.run(&.{ "mox", "apply", "--overwrite" });
        try std.testing.expectEqual(@as(u8, 0), ap.rc);
        try std.testing.expect(contains(ap.out, try tilde(a, "the snapshot keeps no target for ~/other: its target is one mox planted from a secret, so rollback cannot restore it")));
        try std.testing.expect(!try stateHolds(h, value));
    }
}

test "hash rule: a link re-pointed to the target of one mox planted from a secret is kept by commit as manual and noted by apply's dry run, whatever its own record says" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "HASHCOMMIT-9a0b", "seclnk");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"seclnk\"]\nsymlink = true\n\n[\"plainlnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/plainlnk", "/nonexistent/plain\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const plainlnk = try h.liveOf("plainlnk");
    try Io.Dir.cwd().deleteFile(io, plainlnk);
    try Io.Dir.cwd().symLink(io, try linkTargetOf(io, a, try h.liveOf("seclnk")), plainlnk, .{});
    // No value the run resolves is in that target any more: only the
    // record of `seclnk` knows it.
    try rotate(io, s.path, "HASHCOMMIT-NEW-7c8d");

    const c = try h.run(&.{ "mox", "commit", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 1), c.rc);
    try std.testing.expect(contains(c.out, try tilde(a, "  manual: ~/plainlnk (symlink target changed, but its target is one mox planted from a secret; keeping would put the value in the source -- edit the source directly)\n")));
    try std.testing.expect(!contains(c.out, "HASHCOMMIT") and !contains(c.err, "HASHCOMMIT"));
    try std.testing.expectEqualStrings("/nonexistent/plain\n", try read(io, a, try h.srcOf("plainlnk")));

    const dry = try h.run(&.{ "mox", "apply", "--dry-run", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    try std.testing.expect(contains(dry.out, try tilde(a, "  the snapshot would not keep a target for ~/plainlnk: its target is one mox planted from a secret, so rollback cannot restore it\n")));
}

test "hash rule: a copy of a link mox planted from a secret stays refused after mox re-points the original, while the snapshot of it is retained" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "HASHROT-OLD-1c2d", "lnk");
    const h = s.h;
    try Io.Dir.cwd().symLink(io, try linkTargetOf(io, a, try h.liveOf("lnk")), try h.liveOf("copy"), .{});
    try rotate(io, s.path, "HASHROT-NEW-3e4f");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(contains(try linkTargetOf(io, a, try h.liveOf("lnk")), "HASHROT-NEW"));
    const r = try h.runIn(h.home, &.{ "mox", "add", "copy" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(contains(r.err, try tilde(a, "mox add: ~/copy: its target is one mox planted from a secret, so adding it")));
    try std.testing.expect(!exists(io, try h.srcOf("copy")));
}

test "hash rule: a link of the user's sharing the target of a link an earlier mox released is not refused" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try testutil.earlierState(h, "20260101T000000Z", "", "");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nreleased = true\n");
    const shared = "/nonexistent/SHARED-5a6b";
    try Io.Dir.cwd().symLink(io, shared, try h.liveOf("lnk"), .{});
    try Io.Dir.cwd().symLink(io, shared, try h.liveOf("mine"), .{});
    const released = try h.runIn(h.home, &.{ "mox", "add", "lnk" });
    try std.testing.expectEqual(@as(u8, 1), released.rc);
    try std.testing.expect(contains(released.err, try tilde(a, "mox add: ~/lnk: an earlier mox kept a link here without saying whether a secret built it")));
    const r = try h.runIn(h.home, &.{ "mox", "add", "mine" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try h.srcOf("mine")));
}

test "hash rule: a twin of a released secret link reached only through a path whose identity cannot be read is refused by its target" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "LNKLOCK-2c3d", "locked/lnk");
    const h = s.h;
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "locked/lnk" })).rc);
    try Io.Dir.hardLink(Io.Dir.cwd(), try h.liveOf("locked/lnk"), Io.Dir.cwd(), try h.liveOf("twin"), io, .{});
    const locked = try h.liveOf("locked");
    try chmodPath(a, locked, 0o000);
    defer chmodPath(a, locked, 0o755) catch {};
    const r = try h.runIn(h.home, &.{ "mox", "add", "twin" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(contains(r.err, try tilde(a, "mox add: ~/twin: its target is one mox planted from a secret")));
    try std.testing.expect(!exists(io, try h.srcOf("twin")));
}

test "identity rule: while a recorded path cannot be read, an add it has no part in, of a new file or a link of the user's own, is not refused" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "LOCKEDREC-8c9d", "locked/lnk");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/locked/f.conf", try std.fmt.allocPrint(a, "token={s}\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "home/fresh.txt", "fresh\n");
    try Io.Dir.cwd().symLink(io, "/nonexistent/mine", try h.liveOf("mine"), .{});
    const locked = try h.liveOf("locked");
    try chmodPath(a, locked, 0o000);
    defer chmodPath(a, locked, 0o755) catch {};
    for ([_][]const u8{ "fresh.txt", "mine" }) |name| {
        const r = try h.runIn(h.home, &.{ "mox", "add", name });
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(exists(io, try h.srcOf(name)));
    }
}

test "residue rule: recording a link under another spelling leaves a residue whose sha256 is another link's" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try secretLink(a, io, &tmp, "ALIASKEEP-6a7b", "d/lnk");
    const h = s.h;
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "d/lnk" })).rc);
    // `d` comes to name `B`, where mox records a plain link, then `A`,
    // where the released one stands.
    const d = try h.liveOf("d");
    try Io.Dir.rename(Io.Dir.cwd(), d, Io.Dir.cwd(), try h.liveOf("A"), io);
    try Io.Dir.cwd().createDirPath(io, try h.liveOf("B"));
    try Io.Dir.cwd().symLink(io, "B", d, .{});
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"B/lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/B/lnk", "/nonexistent/plain\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect((try testutil.dumpOf(h)).path(try h.liveOf("d/lnk")).?.link_residue != null);
    try Io.Dir.cwd().deleteFile(io, d);
    try Io.Dir.cwd().symLink(io, "A", d, .{});
    const r = try h.runIn(h.home, &.{ "mox", "add", "d/lnk" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(contains(r.err, try tilde(a, "mox add: ~/d/lnk: mox planted a link here from a secret")));
}

test "doctor: a quarantined journal an earlier mox wrote lists its links without their targets" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "z\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const part = (try mox.state.draft.partOf(a, io, h.repo, h.home)).hex;
    const header = try std.fmt.allocPrint(a, "{{\"base\":\"x\\n\",\"expects_private\":false,\"holder\":\"1 - boot\",\"part\":\"{s}\",\"parts_entry\":{{\"home\":\"/h\",\"repo\":\"/r\"}},\"run_kind\":\"apply\",\"undoes\":null}}\n", .{&part});
    const op = "{\"key\":\"lnk\",\"set\":\"displaced\",\"value\":{\"root\":null,\"target\":\"/nonexistent/QUARANTINED-5c6d\",\"type\":\"link\"}}\n";
    const path = try statePath(h, &.{ "v2", "quarantine", "20250101T000000Z.jsonl" });
    try Io.Dir.cwd().createDirPath(io, try statePath(h, &.{ "v2", "quarantine" }));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(a, u8, &.{ header, op }) });

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(!contains(r.out, "QUARANTINED-5c6d"));
    try std.testing.expect(contains(r.out, try std.fmt.allocPrint(a, "    displaced lnk link (kept by an earlier mox; journal {s} keeps it under key lnk)\n", .{path})));
}

test "diff: a value trimmed to fewer bytes than a fragment masks no text in another file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "ab\n");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/a.cfg", try std.fmt.allocPrint(a, "k={s}\nz\n", .{s.ref}));
    try writeRepo(io, &tmp, "repo/src/b.cfg", "ab\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("b.cfg"), .data = "abc\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(contains(d.out, "@@ -1,1 +1,1 @@\n-abc\n+ab\n"));
}

test "diff: a secret line edited beyond its shape fails closed although another line holds its prefix, and neither value is printed" {
    const io = std.testing.io;
    for ([_][]const u8{ "db_token=public", "other=public" }) |first| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try withSecretFile(a, io, &tmp, "OLDSECRET1");
        const h = s.h;
        try writeRepo(io, &tmp, "repo/src/.app.conf", try std.fmt.allocPrint(a, "{s}\ntoken={s}\n", .{ first, s.ref }));
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try rotate(io, s.path, "NEWSECRET2");
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".app.conf"), .data = try std.fmt.allocPrint(a, "{s}\ntoken = OLDSECRET1\n", .{first}) });
        const d = try h.run(&.{ "mox", "diff" });
        try std.testing.expectEqual(@as(u8, 0), d.rc);
        try std.testing.expect(!contains(d.out, "OLDSECRET1"));
        try std.testing.expect(!contains(d.out, "NEWSECRET2"));
        try std.testing.expect(contains(d.out, "-" ++ redacted_line ++ "\n"));
        try std.testing.expect(contains(d.out, "+token=" ++ redacted_secret ++ "\n"));
    }
}

test "apply --overwrite and remove --purge: a secret line edited beyond its shape, its value rotated, is not kept in the snapshot, and the run says so" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |purge| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const s = try withSecretFile(a, io, &tmp, "OLDSECRET1");
        const h = s.h;
        try writeRepo(io, &tmp, "repo/src/.app.conf", try std.fmt.allocPrint(a, "other=public\ntoken={s}\n", .{s.ref}));
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try rotate(io, s.path, "NEWSECRET2");
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".app.conf"), .data = "other=public\ntoken = OLDSECRET1\n" });
        const r = if (purge)
            try h.runIn(h.home, &.{ "mox", "remove", "--purge", ".app.conf" })
        else
            try h.run(&.{ "mox", "apply", "--overwrite" });
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(!try stateHolds(h, "OLDSECRET1"));
        try std.testing.expect(!try stateHolds(h, "NEWSECRET2"));
        try std.testing.expect(try stateHolds(h, "other=public\n" ++ redacted_line ++ "\n"));
        try std.testing.expect(contains(r.out, ".app.conf: not kept in the snapshot, since each may hold a secret mox wrote: 1 line(s); rollback cannot restore this file\n"));
    }
}

test "remove --purge: a secret line whose CRLF the user changed to LF is not kept in the snapshot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "CRLFSECRET" }});
    try writeRepo(io, &tmp, "repo/src/.app.conf", "other=public\r\ntoken=<secret:env:MOX_TEST_TOKEN>\r\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(contains(try read(io, a, try h.liveOf(".app.conf")), "token=CRLFSECRET\r\n"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".app.conf"), .data = "other=public\ntoken=CRLFSECRET\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "--purge", ".app.conf" })).rc);
    try std.testing.expect(!try stateHolds(h, "CRLFSECRET"));
}

test "diff and apply --overwrite: a secret line edited beyond its shape is not stood in for by a line mox wrote that matches the shape" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "OLDSECRET1");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/list.txt", try std.fmt.allocPrint(a, "- token: \"{s}\"\n- token: \"public\"\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try rotate(io, s.path, "NEWSECRET2");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("list.txt"), .data = "- token: \"OLDSECRET1\" # rotated\n- token: \"public\"\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "OLDSECRET1"));
    try std.testing.expect(!contains(d.out, "NEWSECRET2"));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(!try stateHolds(h, "OLDSECRET1"));
}

test "diff: a secret line commented out beside a new line of its shape prints neither line's value" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "OLDSECRET1");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/rc.txt", try std.fmt.allocPrint(a, "a\ntoken={s}\nz\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try rotate(io, s.path, "NEWSECRET2");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("rc.txt"), .data = "a\n#token=OLDSECRET1\ntoken=mine\nz\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "OLDSECRET1"));
    try std.testing.expect(!contains(d.out, "NEWSECRET2"));
    try std.testing.expect(!contains(d.out, "mine"));
    try std.testing.expect(contains(d.out, "-" ++ redacted_line ++ "\n"));
    try std.testing.expect(contains(d.out, "-token=" ++ redacted_secret ++ "\n"));
}

test "diff: an edited line no secret was written into is not shown in a secret-bearing file, and a clean one shows nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "OLDSECRET1");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/rc.txt", try std.fmt.allocPrint(a, "a\ntoken={s}\nz\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const clean = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), clean.rc);
    try std.testing.expectEqualStrings("", clean.out);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("rc.txt"), .data = "a\ntoken=OLDSECRET1\nedited\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "edited"));
    try std.testing.expect(contains(d.out, "-" ++ redacted_line ++ "\n+z\n"));
}

test "diff: two secret lines of one shape under two INI sections, one edited beyond it, fail closed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "AAAOLDVALUE");
    const h = s.h;
    const b_path = try std.fs.path.join(a, &.{ h.root, "sec-b" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = b_path, .data = "BBBVALUE" });
    try writeRepo(io, &tmp, "repo/src/app.ini", try std.fmt.allocPrint(a, "[a]\ntoken = {s}\n[b]\ntoken = <secret:file://{s}>\n", .{ s.ref, b_path }));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try rotate(io, s.path, "AAANEWVALUE");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("app.ini"), .data = "[a]\ntoken: AAAOLDVALUE\n[b]\ntoken = BBBVALUE\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(try testutil.withoutTmpPath(h, d.out), "AAA"));
    try std.testing.expect(!contains(try testutil.withoutTmpPath(h, d.out), "BBB"));
    try std.testing.expect(contains(d.out, "-" ++ redacted_line ++ "\n"));
}

test "diff: a YAML list of secrets with one item gone and its value moved elsewhere fails closed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "KEYONEOLD");
    const h = s.h;
    const two = try std.fs.path.join(a, &.{ h.root, "sec-2" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = two, .data = "KEYTWO" });
    try writeRepo(io, &tmp, "repo/src/keys.yaml", try std.fmt.allocPrint(a, "keys:\n  - {s}\n  - <secret:file://{s}>\nname: x\n", .{ s.ref, two }));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try rotate(io, s.path, "KEYONENEW");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("keys.yaml"), .data = "keys:\n  - KEYTWO\nname: x\nbackup: KEYONEOLD\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "KEYONE"));
    try std.testing.expect(!contains(d.out, "KEYTWO"));
    try std.testing.expect(contains(d.out, "-" ++ redacted_line ++ "\n"));
}

test "diff and apply --overwrite: a secret line moved below the lines around it is still recognized, a line added is neither shown nor kept, and the run says so" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "MOVEDOLD");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/.cfg", try std.fmt.allocPrint(a, "a\ntoken={s}\nz\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try rotate(io, s.path, "MOVEDNEW");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\nz\nadded\ntoken=MOVEDOLD\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(!contains(d.out, "MOVED"));
    try std.testing.expect(!contains(d.out, "added"));
    try std.testing.expect(contains(d.out, "-" ++ redacted_line ++ "\n"));
    try std.testing.expect(contains(d.out, "-token=" ++ redacted_secret ++ "\n"));
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!try stateHolds(h, "MOVED"));
    try std.testing.expect(!try stateHolds(h, "added"));
    try std.testing.expect(try stateHolds(h, "a\nz\n" ++ redacted_line ++ "\ntoken=" ++ redacted_secret ++ "\n"));
    try std.testing.expect(contains(r.out, ".cfg: not kept in the snapshot, since each may hold a secret mox wrote: 1 line(s) and the value in 1 secret slot(s); rollback cannot restore this file\n"));
}

test "apply --overwrite: a file whose provenance holds no outline keeps no line, and the run says so" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "UNOUTLINEDOLD");
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/.cfg", try std.fmt.allocPrint(a, "a\ntoken={s}\nz\n", .{s.ref}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    raced_state = h.state;
    try editCurrent(h, struct {
        fn unrecorded(arena_: std.mem.Allocator, g: *mox.state.generation.Generation, p: []const u8) !void {
            const segments = [_]mox.provenance.map.Segment{
                .{ .out_start = 0, .out_len = 1, .origin = .{ .base = .{ .line = 1 } } },
                .{ .out_start = 1, .out_len = 1, .origin = .secret },
                .{ .out_start = 2, .out_len = 1, .origin = .{ .base = .{ .line = 3 } } },
            };
            const bytes = try mox.provenance.map.serialize(arena_, p, &segments, null);
            const store = try mox.state.Store.init(arena_, raced_state);
            g.paths.getPtr(p).?.file.?.provenance_blob = try mox.state.blob.put(arena_, std.testing.io, store.blobs, bytes);
        }
    }.unrecorded, try h.liveOf(".cfg"));
    try rotate(io, s.path, "UNOUTLINEDNEW");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\ntoken = UNOUTLINEDOLD\nz\n" });
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!try stateHolds(h, "UNOUTLINED"));
    try std.testing.expect(!try stateHolds(h, "a\ntoken"));
    try std.testing.expect(contains(r.out, ".cfg: not kept in the snapshot, since each may hold a secret mox wrote: 3 line(s); rollback cannot restore this file\n"));
}

/// Fails the test run, rather than letting it hang, when the test does not
/// stop it within `seconds`.
const Watchdog = struct {
    done: std.atomic.Value(bool) = .init(false),
    thread: std.Thread = undefined,

    fn start(io: Io, seconds: u64) !*Watchdog {
        const w = try std.heap.page_allocator.create(Watchdog);
        w.* = .{};
        w.thread = try std.Thread.spawn(.{}, run, .{ w, io, seconds });
        return w;
    }

    fn run(w: *Watchdog, io: Io, seconds: u64) void {
        const started = Io.Clock.awake.now(io);
        while (!w.done.load(.acquire)) {
            if (started.durationTo(Io.Clock.awake.now(io)).toSeconds() >= seconds) {
                std.debug.print("watchdog: the test did not finish within {d} s\n", .{seconds});
                std.process.abort();
            }
            io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
    }

    fn stop(w: *Watchdog) void {
        w.done.store(true, .release);
        w.thread.join();
        std.heap.page_allocator.destroy(w);
    }
};

test "apply: a file mox wrote a secret into, replaced by a symlink, is kept masked, and the run says rollback cannot fill it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "LINKEDSECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntok=<secret:env:MOX_TEST_TOKEN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.cfg", "/nonexistent-target\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".cfg\"]\nsymlink = true\n");
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!try stateHolds(h, "LINKEDSECRET"));
    try std.testing.expect(try stateHolds(h, "a\ntok=" ++ redacted_secret ++ "\n"));
    try std.testing.expect(contains(r.out, ".cfg: not kept in the snapshot, since each may hold a secret mox wrote: the value in 1 secret slot(s); rollback cannot fill them, since a symlink, not a file, is left here\n"));
}

test "apply: a directory holding a file mox wrote a secret into, replaced by a symlink, keeps that file masked, and rollback restores the rest and refuses it with nothing to fill from" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "TREESECRET" }});
    try writeRepo(io, &tmp, "repo/src/.conf.d/app.cfg", "a\ntok=<secret:env:MOX_TEST_TOKEN>\n");
    try writeRepo(io, &tmp, "repo/src/.conf.d/plain.cfg", "plain\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("a\ntok=TREESECRET\n", try read(io, a, try h.liveOf(".conf.d/app.cfg")));
    try tmp.dir.deleteTree(io, "repo/src/.conf.d");
    try writeRepo(io, &tmp, "repo/src/.conf.d", "/nonexistent-target\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".conf.d\"]\nsymlink = true\n");
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!try stateHolds(h, "TREESECRET"));
    try std.testing.expect(try stateHolds(h, "a\ntok=" ++ redacted_secret ++ "\n"));
    try std.testing.expect(try stateHolds(h, "plain\n"));
    try tmp.dir.deleteFile(io, "repo/src/.conf.d");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".conf.d"));
    const ids = try h.run(&.{ "mox", "snapshot" });
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, ids.out, "\n"), '\n');
    var last: []const u8 = "";
    while (it.next()) |l| last = l;
    const rb = try h.run(&.{ "mox", "rollback", last });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, "app.cfg (not restored: the copy leaves out a secret, and no file is there to fill it from;"));
    try std.testing.expectEqualStrings("plain\n", try read(io, a, try h.liveOf(".conf.d/plain.cfg")));
    try std.testing.expect(!exists(io, try h.liveOf(".conf.d/app.cfg")));
}

test "uninstall: a state directory holding nothing mox made is refused, and nothing in it is followed, created or removed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "homelike/Documents/thesis.txt", "precious\n");
    try writeRepo(io, &tmp, "homelike/.bashrc", "alias l=ls\n");
    const target = try std.fs.path.join(a, &.{ h.root, "homelike" });
    try tmp.dir.symLink(io, target, "statelink", .{ .is_directory = true });
    h = try withState(h, try std.fs.path.join(a, &.{ h.root, "statelink" }));
    const before = try treeOf(a, io, target);
    const r = try h.run(&.{ "mox", "uninstall", "--purge-snapshots", "--purge-trash", "--purge-private" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(contains(r.err, "is not a mox state directory"));
    const after = try treeOf(a, io, target);
    try std.testing.expectEqual(before.count(), after.count());
    for (before.keys(), before.values()) |k, v| try std.testing.expectEqualStrings(v, after.get(k).?);
}

test "state directory: MOX_STATE_DIR=. in a home directory is refused, and nothing is created or removed there" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setup(a, io, &tmp);
    h = try withState(h, ".");
    try writeRepo(io, &tmp, "home/Documents/thesis.txt", "precious\n");
    try writeRepo(io, &tmp, "home/.bashrc", "alias l=ls\n");
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    const names = try namesIn(a, io, h.home);
    for ([_][]const []const u8{ &.{ "mox", "uninstall" }, &.{ "mox", "apply" }, &.{ "mox", "uninstall", "--purge-snapshots" } }) |argv| {
        const r = try h.run(argv);
        try std.testing.expectEqual(@as(u8, 2), r.rc);
        try std.testing.expect(contains(r.err, "is not a mox state directory"));
        const now = try namesIn(a, io, h.home);
        try std.testing.expectEqual(names.len, now.len);
    }
    try std.testing.expectEqualStrings("precious\n", try read(io, a, try std.fs.path.join(a, &.{ h.home, "Documents", "thesis.txt" })));
    try std.testing.expectEqualStrings("alias l=ls\n", try read(io, a, try std.fs.path.join(a, &.{ h.home, ".bashrc" })));
}

test "uninstall: an entry of the state directory mox did not make is kept and listed, and a link in it is not followed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "state/notes.txt", "mine\n");
    try writeRepo(io, &tmp, "outside/precious", "keep\n");
    try tmp.dir.symLink(io, try std.fs.path.join(a, &.{ h.root, "outside" }), "state/elsewhere", .{ .is_directory = true });
    try writeRepo(io, &tmp, "state/coupling/graph.json", "{}\n");
    const r = try h.run(&.{ "mox", "uninstall" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("mine\n", try read(io, a, try statePath(h, &.{"notes.txt"})));
    try std.testing.expectEqualStrings("keep\n", try read(io, a, try std.fs.path.join(a, &.{ h.root, "outside", "precious" })));
    try std.testing.expect(exists(io, try statePath(h, &.{"elsewhere"})));
    try std.testing.expect(contains(r.out, "notes.txt (not made by mox)"));
    try std.testing.expect(contains(r.out, "elsewhere (not made by mox)"));
    try std.testing.expect(!exists(io, try statePath(h, &.{"coupling"})));
}

test "uninstall: a bin/ or trash/ holding what mox did not make, and any tmp/, is kept and listed, and mox's own are removed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setup(a, io, &tmp);

    // A home directory named as the state directory, marked as mox's.
    try writeRepo(io, &tmp, "homelike/.mox-state", "mox state 1\n");
    try writeRepo(io, &tmp, "homelike/bin/user-script", "#!/bin/sh\n");
    try writeRepo(io, &tmp, "homelike/tmp/notes", "mine\n");
    try writeRepo(io, &tmp, "homelike/trash/old-photos/a.jpg", "jpg\n");
    const home_like = try std.fs.path.join(a, &.{ h.root, "homelike" });
    const foreign = try withState(h, home_like);
    const r = try foreign.run(&.{ "mox", "uninstall", "--purge-trash" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("#!/bin/sh\n", try read(io, a, try statePath(foreign, &.{ "bin", "user-script" })));
    try std.testing.expectEqualStrings("mine\n", try read(io, a, try statePath(foreign, &.{ "tmp", "notes" })));
    try std.testing.expectEqualStrings("jpg\n", try read(io, a, try statePath(foreign, &.{ "trash", "old-photos", "a.jpg" })));
    try std.testing.expect(contains(r.out, try std.fmt.allocPrint(a, "kept {s} (holds user-script, which mox did not make)", .{try statePath(foreign, &.{"bin"})})));
    try std.testing.expect(contains(r.out, try std.fmt.allocPrint(a, "kept {s} (not made by mox)", .{try statePath(foreign, &.{"tmp"})})));
    try std.testing.expect(contains(r.out, try std.fmt.allocPrint(a, "kept {s} (holds old-photos, which mox did not make)", .{try statePath(foreign, &.{"trash"})})));

    // Without the marker, a bin/ of the user's is not mox's.
    for ([_][]const u8{ ".mox-state", "mox.lock", "readers.lock", "readers.gate" }) |n| Io.Dir.cwd().deleteFile(io, try statePath(foreign, &.{n})) catch {};
    const refused = try foreign.run(&.{ "mox", "uninstall" });
    try std.testing.expectEqual(@as(u8, 2), refused.rc);
    try std.testing.expect(contains(refused.err, "is not a mox state directory"));

    // A real state: the scripts' bin/ apply made and a trash generation
    // are mox's, and go; mox stages nothing in a tmp/, so one is kept.
    h = try withState(h, try std.fs.path.join(a, &.{ h.root, "state" }));
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try writeRepo(io, &tmp, "repo/scripts/pre/00-noop.sh", "#!/bin/sh\nexit 0\n");
    try chmodPath(a, try std.fs.path.join(a, &.{ h.repo, "scripts", "pre", "00-noop.sh" }), 0o755);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try statePath(h, &.{ "bin", "mox" })));
    try writeRepo(io, &tmp, "state/tmp/stdin-99999.txt", "in\n");
    try writeRepo(io, &tmp, "state/tmp/brew-installer-99999.sh", "#!/bin/sh\n");
    try writeRepo(io, &tmp, "state/trash/20260101T000000Z-2/src/.old", "old\n");
    const ok = try h.run(&.{ "mox", "uninstall", "--purge-trash" });
    try std.testing.expectEqual(@as(u8, 0), ok.rc);
    for ([_][]const u8{ "bin", "trash" }) |n| try std.testing.expect(!exists(io, try statePath(h, &.{n})));
    try std.testing.expectEqualStrings("in\n", try read(io, a, try statePath(h, &.{ "tmp", "stdin-99999.txt" })));
    try std.testing.expect(contains(ok.out, try std.fmt.allocPrint(a, "kept {s} (not made by mox)", .{try statePath(h, &.{"tmp"})})));
}

/// The top-level entry names of `dir`, sorted; none when it is absent.
fn namesIn(a: std.mem.Allocator, io: Io, dir: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return out.items;
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| try out.append(a, try a.dupe(u8, e.name));
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lt);
    return out.items;
}

/// A home directory named as the state directory: a script of the user's
/// in `bin/`, notes in `v2/`, a photo in `snapshots/`.
fn homeLike(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, h: Harness) !Harness {
    try writeRepo(io, tmp, "homelike/bin/user-script", "#!/bin/sh\n");
    try writeRepo(io, tmp, "homelike/v2/notes", "notes\n");
    try writeRepo(io, tmp, "homelike/trash/photo", "jpg\n");
    try writeRepo(io, tmp, "homelike/.bashrc", "alias l=ls\n");
    return withState(h, try std.fs.path.join(a, &.{ h.root, "homelike" }));
}

fn expectHomeLikeKept(io: Io, a: std.mem.Allocator, h: Harness) !void {
    try std.testing.expectEqualStrings("#!/bin/sh\n", try read(io, a, try statePath(h, &.{ "bin", "user-script" })));
    try std.testing.expectEqualStrings("notes\n", try read(io, a, try statePath(h, &.{ "v2", "notes" })));
    try std.testing.expectEqualStrings("jpg\n", try read(io, a, try statePath(h, &.{ "trash", "photo" })));
    try std.testing.expectEqualStrings("alias l=ls\n", try read(io, a, try statePath(h, &.{".bashrc"})));
}

/// The setup a run that reaches the script runner needs: a managed file and
/// a pre script.
fn withScript(io: Io, a: std.mem.Allocator, tmp: *std.testing.TmpDir, h: Harness) !void {
    try writeRepo(io, tmp, "repo/src/.zshrc", "v1\n");
    try writeRepo(io, tmp, "repo/scripts/pre/00-noop.sh", "#!/bin/sh\nexit 0\n");
    try chmodPath(a, try std.fs.path.join(a, &.{ h.repo, "scripts", "pre", "00-noop.sh" }), 0o755);
}

test "state directory: one that holds no marker is refused by every command, and nothing in it is read, created or removed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setup(a, io, &tmp);
    try withScript(io, a, &tmp, h);
    h = try homeLike(a, io, &tmp, h);
    const names = try namesIn(a, io, h.state);
    const before = try treeOf(a, io, h.state);
    const commands = [_][]const []const u8{
        &.{ "mox", "apply" },
        &.{ "mox", "apply", "--dry-run" },
        &.{ "mox", "status" },
        &.{ "mox", "diff" },
        &.{ "mox", "snapshot" },
        &.{ "mox", "export", try std.fs.path.join(a, &.{ h.root, "out" }) },
        &.{ "mox", "mv", try h.liveOf(".zshrc"), try h.liveOf(".zshrc2") },
        &.{ "mox", "add", try h.liveOf(".zshrc") },
        &.{ "mox", "facts", "set", "x", "y" },
        &.{ "mox", "trigger", "every", "k", "1" },
        &.{ "mox", "uninstall", "--purge-snapshots", "--purge-trash", "--purge-private" },
    };
    for (commands) |argv| {
        const r = try h.run(argv);
        if (r.rc != 2 or !contains(r.err, "is not a mox state directory")) std.debug.print("{s}: rc {d}\n{s}\n", .{ argv[1], r.rc, r.err });
        try std.testing.expectEqual(@as(u8, 2), r.rc);
        try std.testing.expect(contains(r.err, try std.fmt.allocPrint(a, "{s} is not a mox state directory", .{h.state})));
        try std.testing.expect(contains(r.err, "point MOX_STATE_DIR at a dedicated directory"));
        try std.testing.expect(contains(r.err, try std.fmt.allocPrint(a, "  sh:         (umask 077 && printf 'mox state 1\\n' > '{s}/.mox-state')\n", .{h.state})));
        try std.testing.expect(contains(r.err, try std.fmt.allocPrint(a, "  PowerShell: [IO.File]::WriteAllText('{s}/.mox-state', \"mox state 1`n\")\n", .{h.state})));
        const now = try namesIn(a, io, h.state);
        try std.testing.expectEqual(names.len, now.len);
        for (names, now) |x, y| try std.testing.expectEqualStrings(x, y);
        const after = try treeOf(a, io, h.state);
        try std.testing.expectEqual(before.count(), after.count());
        for (before.keys(), before.values()) |k, v| try std.testing.expectEqualStrings(v, after.get(k).?);
    }
    try std.testing.expect(!exists(io, try h.liveOf(".zshrc")));
}

test "state directory: a stray empty mox.lock is no evidence, and one the marker makes mox's keeps every entry mox did not make, through every command" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setup(a, io, &tmp);
    try withScript(io, a, &tmp, h);
    h = try homeLike(a, io, &tmp, h);
    try writeRepo(io, &tmp, "homelike/mox.lock", "");
    const refused = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 2), refused.rc);
    try std.testing.expect(contains(refused.err, "is not a mox state directory"));
    try writeRepo(io, &tmp, "homelike/.mox-state", "mox state 1\n");
    for ([_][]const []const u8{
        &.{ "mox", "status" },
        &.{ "mox", "apply" },
        &.{ "mox", "status" },
        &.{ "mox", "uninstall", "--purge-snapshots", "--purge-trash" },
    }) |argv| {
        const r = try h.run(argv);
        if (std.mem.eql(u8, argv[1], "uninstall")) {
            try std.testing.expectEqual(@as(u8, 0), r.rc);
            try std.testing.expect(contains(r.out, try std.fmt.allocPrint(a, "kept {s} (holds user-script, which mox did not make)", .{try statePath(h, &.{"bin"})})));
            try std.testing.expect(contains(r.out, try std.fmt.allocPrint(a, "kept {s} (holds photo, which mox did not make)", .{try statePath(h, &.{"trash"})})));
            try std.testing.expect(contains(r.out, try std.fmt.allocPrint(a, "kept {s} (holds notes, which mox did not make)", .{try statePath(h, &.{"v2"})})));
        }
        try expectHomeLikeKept(io, a, h);
    }
    try std.testing.expectEqualStrings("v1\n", try read(io, a, try h.liveOf(".zshrc")));
}

test "state directory: a fresh state, an absent or empty one, gets the marker on its first write, and a reader creates nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    _ = try h.run(&.{ "mox", "status" });
    try std.testing.expect(!exists(io, h.state));
    try Io.Dir.cwd().createDirPath(io, h.state);
    _ = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(usize, 0), (try namesIn(a, io, h.state)).len);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const marker = try statePath(h, &.{".mox-state"});
    try std.testing.expectEqualStrings("mox state 1\n", try read(io, a, marker));
    if (builtin.os.tag != .windows) {
        const st = try Io.Dir.cwd().statFile(io, marker, .{});
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "status" })).rc);

    // A private layer set up before the first run under MOX_STATE_DIR is
    // set up with the marker first.
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    const p = try setup(a, io, &tmp2);
    try writeRepo(io, &tmp2, "repo/src/.zshrc", "v1\n");
    try testutil.markState(p);
    try writeRepo(io, &tmp2, "state/private/.p", "private\n");
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("private\n", try read(io, a, try p.liveOf(".p")));
    try std.testing.expect(exists(io, try statePath(p, &.{".mox-state"})));
}

/// `h` with no `MOX_STATE_DIR`: the state directory is mox's default,
/// `$XDG_STATE_HOME/mox`, with `XDG_STATE_HOME` under the test's root.
fn withDefaultState(h: Harness) !Harness {
    const m = try h.a.create(std.process.Environ.Map);
    m.* = try h.env.createMap(h.a);
    _ = m.swapRemove("MOX_STATE_DIR");
    const xdg = try std.fs.path.join(h.a, &.{ h.root, "xdg-state" });
    try m.put("XDG_STATE_HOME", xdg);
    var out = h;
    out.env = .{ .map = m };
    out.state = try std.fs.path.join(h.a, &.{ xdg, "mox" });
    return out;
}

test "state directory: one holding only lock files and OS files is fresh under MOX_STATE_DIR, and the default path is mox's whatever it holds" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    for ([_][]const u8{ "mox.lock", "readers.lock", "readers.gate", ".DS_Store" }) |n| try writeRepo(io, &tmp, try std.fs.path.join(a, &.{ "state", n }), "");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("v1\n", try read(io, a, try h.liveOf(".zshrc")));
    try std.testing.expect(exists(io, try statePath(h, &.{".mox-state"})));

    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    const d = try withDefaultState(try setup(a, io, &tmp2));
    try writeRepo(io, &tmp2, "repo/src/.zshrc", "v1\n");
    try writeRepo(io, &tmp2, "xdg-state/mox/notes.txt", "mine\n");
    try writeRepo(io, &tmp2, "xdg-state/mox/bin/user-script", "#!/bin/sh\n");
    const st = try d.run(&.{ "mox", "status" });
    try std.testing.expect(st.rc != 2);
    try std.testing.expect(!contains(st.err, "is not a mox state directory"));
    try std.testing.expect(!exists(io, try statePath(d, &.{".mox-state"})));
    try std.testing.expectEqual(@as(u8, 0), (try d.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("v1\n", try read(io, a, try d.liveOf(".zshrc")));
    try std.testing.expectEqualStrings("mox state 1\n", try read(io, a, try statePath(d, &.{".mox-state"})));
    try std.testing.expectEqualStrings("mine\n", try read(io, a, try statePath(d, &.{"notes.txt"})));
}

test "state directory: under MOX_STATE_DIR the private layer alone is no evidence, and a directory marked first keeps it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try writeRepo(io, &tmp, "state/private/.p", "private\n");
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(contains(r.err, try std.fmt.allocPrint(a, "{s} is not a mox state directory", .{h.state})));
    try std.testing.expect(!exists(io, try statePath(h, &.{".mox-state"})));
    try std.testing.expect(!exists(io, try h.liveOf(".zshrc")));
    try testutil.markState(h);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("v1\n", try read(io, a, try h.liveOf(".zshrc")));
    try std.testing.expectEqualStrings("private\n", try read(io, a, try statePath(h, &.{ "private", ".p" })));
}

test "state directory: under MOX_STATE_DIR a lock file holding anything but a holder line is foreign" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_][]const u8{ "mox.lock", "readers.lock", "readers.gate" }) |name| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setup(a, io, &tmp);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        try writeRepo(io, &tmp, try std.fs.path.join(a, &.{ "state", name }), "important user data\n");
        const r = try h.run(&.{ "mox", "status" });
        try std.testing.expectEqual(@as(u8, 2), r.rc);
        try std.testing.expect(contains(r.err, "is not a mox state directory"));
        try std.testing.expectEqualStrings("important user data\n", try read(io, a, try statePath(h, &.{name})));
        try std.testing.expect(!exists(io, try statePath(h, &.{".mox-state"})));
    }
    for ([_][]const u8{ "", "999999 - 00000000-0000-0000-0000-000000000000 apply\n" }) |line| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setup(a, io, &tmp);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        try writeRepo(io, &tmp, "state/mox.lock", line);
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try std.testing.expectEqualStrings("v1\n", try read(io, a, try h.liveOf(".zshrc")));
    }
}

test "state directory: under MOX_STATE_DIR one holding only what mox makes beside its record stores is fresh, each in its own form" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const Case = struct { name: []const u8, data: []const u8 };
    const own = [_]Case{
        .{ .name = "state/coupling/graph.json", .data = "{\"v\": 1, \"postings\": {}}" },
        .{ .name = "state/coupling/declines.json", .data = "{\"v\": 1, \"global\": [], \"pairs\": []}" },
        .{ .name = "state/triggers.txt", .data = "seen:k=\nevery:e=1700000000\nhash:/x=0123abcd\n" },
        .{ .name = "state/mox.lock", .data = "" },
        .{ .name = "state/.DS_Store", .data = "" },
        .{ .name = "state/mox-path", .data = "/x\n" },
        .{ .name = "state/zypper.txt", .data = "ripgrep\n" },
        .{ .name = "state/commit-recovery/20240101T000000Z/repo/src/.zshrc", .data = "v0\n" },
        .{ .name = "state/check-0123456789abcdef/.zshrc", .data = "v0\n" },
        .{ .name = "state/check-0123456789abcdef.out", .data = "refused\n" },
    };
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setup(a, io, &tmp);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        for (own) |c| try writeRepo(io, &tmp, c.name, c.data);
        try tmp.dir.createDirPath(io, "state/bin");
        try tmp.dir.symLink(io, "/nonexistent-mox", "state/bin/mox", .{});
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try std.testing.expectEqualStrings("v1\n", try read(io, a, try h.liveOf(".zshrc")));
        try std.testing.expect(exists(io, try statePath(h, &.{".mox-state"})));
    }
    const foreign = [_]Case{
        .{ .name = "state/coupling/graph.json", .data = "my notes" },
        .{ .name = "state/coupling/notes.txt", .data = "{}" },
        .{ .name = "state/triggers.txt", .data = "remember the milk\n" },
        .{ .name = "state/bin/tool", .data = "#!/bin/sh\n" },
        .{ .name = "state/mox-path", .data = "x\n" },
        .{ .name = "state/zypper.txt", .data = "my notes\n" },
        .{ .name = "state/commit-recovery/notes.txt", .data = "x\n" },
        .{ .name = "state/check-0123456789abcdef/sub/x", .data = "x\n" },
    };
    for (foreign) |c| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setup(a, io, &tmp);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        try writeRepo(io, &tmp, c.name, c.data);
        const r = try h.run(&.{ "mox", "apply" });
        if (r.rc != 2) std.debug.print("{s}: rc {d}\n", .{ c.name, r.rc });
        try std.testing.expectEqual(@as(u8, 2), r.rc);
        try std.testing.expect(contains(r.err, "is not a mox state directory"));
    }
}

test "state directory: a marker a newer mox wrote is refused, at the default path too" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |default| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var h = try setup(a, io, &tmp);
        if (default) h = try withDefaultState(h);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        try Io.Dir.cwd().createDirPath(io, h.state);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try statePath(h, &.{".mox-state"}), .data = "mox state 2\n" });
        for ([_][]const []const u8{ &.{ "mox", "status" }, &.{ "mox", "apply" } }) |argv| {
            const r = try h.run(argv);
            try std.testing.expectEqual(@as(u8, 2), r.rc);
            try std.testing.expect(contains(r.err, "newer mox"));
        }
        try std.testing.expect(!exists(io, try h.liveOf(".zshrc")));
        try std.testing.expectEqualStrings("mox state 2\n", try read(io, a, try statePath(h, &.{".mox-state"})));
    }
}

test "state directory: a full uninstall removes the marker last, and one that keeps mox's entries keeps it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const marker = try statePath(h, &.{".mox-state"});
    const kept = try h.run(&.{ "mox", "uninstall" });
    try std.testing.expectEqual(@as(u8, 0), kept.rc);
    try std.testing.expect(exists(io, marker));
    try std.testing.expect(contains(kept.out, try std.fmt.allocPrint(a, "kept {s}", .{marker})));
    const r = try h.run(&.{ "mox", "uninstall", "--purge-snapshots" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, marker));
    const line = try std.fmt.allocPrint(a, "  removed {s}\n", .{marker});
    const at = std.mem.indexOf(u8, r.out, line) orelse return error.MarkerNotRemoved;
    try std.testing.expect(std.mem.indexOf(u8, r.out[at + line.len ..], "  removed ") == null);
    for (try namesIn(a, io, h.state)) |n| {
        const lockish = std.mem.eql(u8, n, "mox.lock") or std.mem.eql(u8, n, "readers.lock") or std.mem.eql(u8, n, "readers.gate");
        if (!lockish) std.debug.print("left: {s}\n", .{n});
        try std.testing.expect(lockish);
    }
}

test "uninstall: a directory named as an OS file inside v2/ or a store is the user's, and keeps it whole" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "state/v2/.DS_Store/photo", "jpg\n");
    try writeRepo(io, &tmp, "state/v2/Thumbs.db", "x");
    const r = try h.run(&.{ "mox", "uninstall", "--purge-snapshots" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("jpg\n", try read(io, a, try statePath(h, &.{ "v2", ".DS_Store", "photo" })));
    try std.testing.expect(contains(r.out, try std.fmt.allocPrint(a, "kept {s} (holds .DS_Store, which mox did not make)", .{try statePath(h, &.{"v2"})})));
}

test "state directory: uninstall keeps the marker while it keeps any entry, mox's or not, and removes it when only lock files and OS files are left" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const marker = try statePath(h, &.{".mox-state"});
    for ([_][]const u8{ "notes.txt", "bin/user-script", "v2/.DS_Store/photo" }) |stray| {
        try writeRepo(io, &tmp, try std.fs.path.join(a, &.{ "state", stray }), "mine\n");
        const r = try h.run(&.{ "mox", "uninstall", "--purge-snapshots", "--purge-trash" });
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(exists(io, marker));
        try std.testing.expect(contains(r.out, try std.fmt.allocPrint(a, "kept {s}", .{marker})));
        try std.testing.expectEqualStrings("mine\n", try read(io, a, try statePath(h, &.{stray})));
        try std.testing.expect(!contains((try h.run(&.{ "mox", "status" })).err, "is not a mox state directory"));
        try Io.Dir.cwd().deleteTree(io, try statePath(h, &.{std.mem.sliceTo(stray, '/')}));
    }
    try writeRepo(io, &tmp, "state/.DS_Store", "x");
    const r = try h.run(&.{ "mox", "uninstall", "--purge-snapshots", "--purge-trash" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, marker));
}

/// Readers that overlap one another, each its own holder as a separate mox
/// would be: a new one every 100 ms holds the readers lock shared for
/// 400 ms, taking it through the gate as mox's readers do, until `stop`.
const Relay = struct {
    io: Io,
    readers: []const u8,
    gate: []const u8,
    stop: std.atomic.Value(bool) = .init(false),
    started: std.atomic.Value(usize) = .init(0),

    fn openLock(io: Io, path: []const u8) !Io.File {
        return Io.Dir.cwd().createFile(io, path, .{ .read = true, .truncate = false });
    }

    fn one(r: *Relay) void {
        const gate = openLock(r.io, r.gate) catch return;
        defer gate.close(r.io);
        gate.lock(r.io, .shared) catch return;
        const f = openLock(r.io, r.readers) catch return;
        defer f.close(r.io);
        f.lock(r.io, .shared) catch return;
        gate.unlock(r.io);
        _ = r.started.fetchAdd(1, .seq_cst);
        r.io.sleep(.fromMilliseconds(400), .awake) catch {};
        f.unlock(r.io);
    }

    fn run(r: *Relay) void {
        var threads: [400]?std.Thread = @splat(null);
        for (&threads) |*t| {
            if (r.stop.load(.seq_cst)) break;
            t.* = std.Thread.spawn(.{}, one, .{r}) catch null;
            r.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        for (threads) |t| if (t) |th| th.join();
    }
};

test "readers: a relay of overlapping readers does not keep uninstall waiting" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    var relay: Relay = .{ .io = io, .readers = try statePath(h, &.{"readers.lock"}), .gate = try statePath(h, &.{"readers.gate"}) };
    const spawner = try std.Thread.spawn(.{}, Relay.run, .{&relay});
    defer spawner.join();
    defer relay.stop.store(true, .seq_cst);
    while (relay.started.load(.seq_cst) < 2) try io.sleep(.fromMilliseconds(20), .awake);

    const t0 = Io.Clock.awake.now(io);
    const r = try h.run(&.{ "mox", "uninstall" });
    const took = t0.durationTo(Io.Clock.awake.now(io)).toMilliseconds();
    relay.stop.store(true, .seq_cst);
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(contains(r.err, "waiting for a running mox command that reads the state"));
    // The relay runs for 40 s; uninstall waits only for the readers that
    // held the lock when it asked.
    try std.testing.expect(took < 10_000);
}

test "readers: recovery that writes waits for a running reader before it folds, deletes or moves a journal" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const jid = try deadJournal(h, .apply, ".zshrc");

    waits = 0;
    waiting_on = try mox.state.lock.foreignReader(io, try statePath(h, &.{"readers.lock"}));
    defer if (waiting_on) |r| r.release();
    mox.state.lock.before_readers_wait = releaseWaitedOn;
    defer mox.state.lock.before_readers_wait = null;
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqual(@as(usize, 1), waits);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.err, "waiting for a running mox command that reads the state"));
    try std.testing.expect(!exists(io, try statePath(h, &.{ "v2", "pending", try std.fmt.allocPrint(a, "{s}.v3.jsonl", .{jid}) })));
}

test "uninstall: a readers lock it cannot take exclusive stops it before it removes or forgets anything" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    for ([_]bool{ false, true }) |purge| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setup(a, io, &tmp);
        try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try writeRepo(io, &tmp, "state/coupling/graph.json", "{}\n");
        mox.state.lock.forced_exclusive_failure = error.Unexpected;
        defer mox.state.lock.forced_exclusive_failure = null;
        const r = if (purge) try h.run(&.{ "mox", "uninstall", "--purge-snapshots" }) else try h.run(&.{ "mox", "uninstall" });
        try std.testing.expectEqual(@as(u8, 2), r.rc);
        try std.testing.expect(contains(r.err, try statePath(h, &.{"readers.lock"})));
        mox.state.lock.forced_exclusive_failure = null;
        try std.testing.expect(exists(io, try statePath(h, &.{ "coupling", "graph.json" })));
        try std.testing.expect(exists(io, try statePath(h, &.{"v2"})));
        try std.testing.expect((try testutil.dumpOf(h)).path(try h.liveOf(".zshrc")) != null);
    }
}

test "paths: a relative MOX_STATE_DIR resolves as the kernel does, through a symlink before `..`" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try setup(a, io, &tmp);
    const real = try std.fs.path.join(a, &.{ h.root, "other", "st" });
    const cwd = try std.fs.path.join(a, &.{ h.root, "cwd" });
    try tmp.dir.createDirPath(io, "other/deep");
    try tmp.dir.createDirPath(io, "cwd");
    try tmp.dir.symLink(io, try std.fs.path.join(a, &.{ h.root, "other", "deep" }), "cwd/lnk", .{ .is_directory = true });
    h = try withState(h, real);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");

    const rel = try withState(h, "lnk/../st");
    try std.testing.expectEqual(@as(u8, 0), (try rel.runIn(cwd, &.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ real, "v2", "current" })));
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ cwd, "st" })));
}

test "readers: doctor shows nothing left for a reader when no reader kept a commit from cleaning up" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    for ([_][]const u8{ "v1\nx\n", "v2\nx\n", "v3\nx\n", "v4\nx\n", "v5\nx\n" }) |v| {
        try writeRepo(io, &tmp, "repo/src/.f", v);
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    }
    // Doctor run under a retention the commits did not prune to finds no
    // cleanup a reader kept from running.
    const m = try h.a.create(std.process.Environ.Map);
    m.* = try h.env.createMap(h.a);
    try m.put("MOX_SNAPSHOT_RETENTION", "1");
    var one = h;
    one.env = .{ .map = m };
    for ([_]Harness{ h, one }) |hh| {
        const d = try hh.run(&.{ "mox", "doctor" });
        try std.testing.expect(!contains(d.out, "left for a reader"));
    }
}

test "commit: a live line holding a resolved value shorter than 8 bytes is never routed, and the reason names the reference, never the value" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_PIN", .value = "4821" }});
    try writeRepo(io, &tmp, "repo/src/.conf", "pin=<secret:env:MOX_TEST_PIN>\n");
    try writeRepo(io, &tmp, "repo/src/notes.txt", "a=1\nz=2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("notes.txt"), .data = "a=1\ncode 4821\nz=2\n" });
    const dry = try h.run(&.{ "mox", "commit", "--dry-run" });
    try std.testing.expect(!contains(dry.out, "4821"));
    try std.testing.expect(!contains(dry.err, "4821"));
    try std.testing.expect(contains(dry.out, "may hold a secret: a line holding the value of <secret:env:MOX_TEST_PIN>"));
    const plain = try h.run(&.{ "mox", "commit", try h.liveOf("notes.txt") });
    try std.testing.expect(!contains(plain.out, "4821"));
    try std.testing.expectEqualStrings("a=1\nz=2\n", try read(io, a, try h.srcOf("notes.txt")));
}

test "add: a file mox wrote a secret into and stopped managing is refused, by line number, after the next apply too, and added once its value is gone or under --cleartext-secrets" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "ADDSECRET-3e" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntok=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try writeRepo(io, &tmp, "repo/src/.two", "a\ntok=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", ".cfg" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", ".two" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\ntok=ADDSECRET-3e\nz\nadded\n" });

    const r = try h.runIn(h.home, &.{ "mox", "add", ".cfg" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(contains(r.err, ".cfg: mox wrote a secret into this file, so adding it would put the value in the repo; line 2 holds a secret mox wrote; line 4 changed since mox wrote it and may hold one. Write its source with the secret's reference, or pass --cleartext-secrets to add it as it is\n"));
    try std.testing.expect(contains(r.err, "mox add: nothing was added\n"));
    try std.testing.expect(!contains(r.err, "ADDSECRET"));
    try std.testing.expect(!exists(io, try h.srcOf(".cfg")));

    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".two"), .data = "a\ntok=\nz\n" });
    const emptied = try h.runIn(h.home, &.{ "mox", "add", ".two" });
    try std.testing.expectEqual(@as(u8, 0), emptied.rc);
    try std.testing.expectEqualStrings("a\ntok=\nz\n", try read(io, a, try h.srcOf(".two")));

    const forced = try h.runIn(h.home, &.{ "mox", "add", "--cleartext-secrets", ".cfg" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    try std.testing.expect(contains(try read(io, a, try h.srcOf(".cfg")), "ADDSECRET-3e"));
}

test "add -r: one file mox wrote a secret into keeps every file of the directory from being added" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "TREEADD-7c" }});
    try writeRepo(io, &tmp, "repo/src/.conf.d/app.cfg", "tok=<secret:env:MOX_TEST_TOKEN>\n");
    try writeRepo(io, &tmp, "repo/src/.conf.d/plain.cfg", "plain\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", ".conf.d/app.cfg" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", ".conf.d/plain.cfg" })).rc);
    const r = try h.runIn(h.home, &.{ "mox", "add", "-r", ".conf.d" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(contains(r.err, "app.cfg: mox wrote a secret into this file"));
    try std.testing.expect(contains(r.err, "mox add: nothing was added\n"));
    try std.testing.expect(!exists(io, try h.srcOf(".conf.d/plain.cfg")));
}

test "add: a link mox planted from a secret and stopped managing is refused, re-pointed or not and in a tree, until mox records the path again or under --cleartext-secrets" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try withSecretFile(a, io, &tmp, "LNKADD-2b3c");
    const h = s.h;
    const live = try h.liveOf("sub/lnk");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"sub/lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/sub/lnk", try std.fmt.allocPrint(a, "/nonexistent/{s}/x\n", .{s.ref}));
    try writeRepo(io, &tmp, "repo/src/sub/plain", "p\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "sub/lnk" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "sub/plain" })).rc);

    const why = try tilde(a, "mox add: ~/sub/lnk: mox planted a link here from a secret, so adding it could put the value in the repo. Write its source with the secret's reference, or pass --cleartext-secrets to add it as it is\n");
    for ([_][]const []const u8{ &.{ "mox", "add", "sub/lnk" }, &.{ "mox", "add", "-r", "sub" } }) |argv| {
        const r = try h.runIn(h.home, argv);
        try std.testing.expectEqual(@as(u8, 1), r.rc);
        try std.testing.expect(contains(r.err, why));
        try std.testing.expect(contains(r.err, "mox add: nothing was added\n"));
        try std.testing.expect(!contains(r.err, "LNKADD-2b3c"));
        try std.testing.expect(!exists(io, try h.srcOf("sub/lnk")));
        try std.testing.expect(!exists(io, try h.srcOf("sub/plain")));
    }

    // mox keeps nothing to tell a re-point from the link it planted.
    try Io.Dir.cwd().deleteFile(io, live);
    try Io.Dir.cwd().symLink(io, "/nonexistent/elsewhere", live, .{});
    const repointed = try h.runIn(h.home, &.{ "mox", "add", "sub/lnk" });
    try std.testing.expectEqual(@as(u8, 1), repointed.rc);
    try std.testing.expect(contains(repointed.err, why));

    const forced = try h.runIn(h.home, &.{ "mox", "add", "--cleartext-secrets", "sub/lnk" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    try std.testing.expect(contains(try read(io, a, try h.srcOf("sub/lnk")), "/nonexistent/elsewhere"));

    // Once mox records the path again, a release of it leaves nothing that
    // refuses.
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"sub/lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/sub/lnk", "/nonexistent/plain-again\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "sub/lnk" })).rc);
    const again = try h.runIn(h.home, &.{ "mox", "add", "sub/lnk" });
    try std.testing.expectEqual(@as(u8, 0), again.rc);
    try std.testing.expect(contains(try read(io, a, try h.srcOf("sub/lnk")), "/nonexistent/plain-again"));
}

test "rollback: two secret lines of one shape holding different values are refused, never swapped" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{ .{ .name = "MOX_TEST_A", .value = "PASS-AAAA" }, .{ .name = "MOX_TEST_B", .value = "PASS-BBBB" } });
    try writeRepo(io, &tmp, "repo/src/.accounts", "[a]\npassword=<secret:env:MOX_TEST_A>\n[b]\npassword=<secret:env:MOX_TEST_B>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.accounts", "[b]\npassword=<secret:env:MOX_TEST_B>\n[a]\npassword=<secret:env:MOX_TEST_A>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const now = try read(io, a, try h.liveOf(".accounts"));
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, ".accounts (not restored: the copy leaves out a secret, and the file it would replace does not hold the same secret lines to fill it from;"));
    try std.testing.expectEqualStrings(now, try read(io, a, try h.liveOf(".accounts")));
}

test "apply --overwrite: a value typed by hand into a secret slot is masked, and the run counts it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "FROMSOURCE" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntoken=<secret:env:MOX_TEST_TOKEN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\ntoken=TYPEDBYHAND\n" });
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!try stateHolds(h, "TYPEDBYHAND"));
    try std.testing.expect(contains(r.out, ".cfg: not kept in the snapshot, since each may hold a secret mox wrote: the value in 1 secret slot(s); rollback fills them from the file it replaces\n"));
}

test "rollback: a partially owned file's copy masked at its owned secret paths is refused once the file is no longer managed in part, never written with the marker" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "OWNEDROLL-1" }});
    try writeRepo(io, &tmp, "repo/src/.config/p.toml", "# mox: own auth\n[auth]\ntoken = \"<secret:env:MOX_TEST_TOKEN>\"\n");
    try Io.Dir.cwd().createDirPath(io, try h.liveOf(".config"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".config/p.toml"), .data = "[other]\nx = 1\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".config/p.toml"), .data = "[other]\nx = 1\n\n[auth]\ntoken = \"mine-77\"\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    const ids = try h.run(&.{ "mox", "snapshot" });
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, ids.out, "\n"), '\n');
    var last: []const u8 = "";
    while (it.next()) |l| last = l;
    const listed = try h.run(&.{ "mox", "snapshot", last });
    try std.testing.expect(contains(listed.out, " (masked at its owned secret paths)\n"));
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", ".config/p.toml" })).rc);
    const before = try read(io, a, try h.liveOf(".config/p.toml"));
    const rb = try h.run(&.{ "mox", "rollback", last });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, "p.toml (not restored: its copy is masked at the owned secret paths of a file mox no longer manages in part;"));
    try std.testing.expectEqualStrings(before, try read(io, a, try h.liveOf(".config/p.toml")));
}

test "apply: the first partial apply of a file mox managed whole with a secret keeps the whole file's masked copy" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "WHOLE-SECRET-5" }});
    try writeRepo(io, &tmp, "repo/src/p.toml", "[rest]\nkey = \"<secret:env:MOX_TEST_TOKEN>\"\n\n[auth]\nuser = \"me\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/p.toml", "# mox: own auth\n[auth]\nuser = \"you\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(!try stateHolds(h, "WHOLE-SECRET-5"));
    try std.testing.expect(try stateHolds(h, "key = \"" ++ redacted_secret ++ "\""));
}

test "add --own: a file mox wrote a secret into and stopped managing is judged whole and refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "OWNADD-2b" }});
    try writeRepo(io, &tmp, "repo/src/q.toml", "[auth]\ntoken = \"<secret:env:MOX_TEST_TOKEN>\"\n\n[ui]\ntheme = \"dark\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "q.toml" })).rc);
    const r = try h.runIn(h.home, &.{ "mox", "add", "--own", "ui", "q.toml" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(contains(r.err, "q.toml: mox wrote a secret into this file, so adding it would put the value in the repo; line 2 holds a secret mox wrote."));
    try std.testing.expect(!contains(r.err, "OWNADD"));
    try std.testing.expect(!exists(io, try h.srcOf("q.toml")));
}

test "apply: a copy whose secret line the new render drops says rollback cannot fill it, and rollback refuses it" {
    const io = std.testing.io;
    for ([_]bool{ false, true }) |edited| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "DROPPED-SECRET" }});
        try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntoken=<secret:env:MOX_TEST_TOKEN>\nz\n");
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        if (edited) try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg"), .data = "a\ntoken=MINE-11\nz\n" });
        try writeRepo(io, &tmp, "repo/src/.cfg", "a\nz\n");
        const note = ".cfg: not kept in the snapshot, since each may hold a secret mox wrote: the value in 1 secret slot(s); rollback cannot fill them, since the file left here does not hold the same secret lines\n";
        const dry = try h.run(if (edited) &.{ "mox", "apply", "--overwrite", "--dry-run" } else &.{ "mox", "apply", "--dry-run" });
        try std.testing.expect(contains(dry.out, ".cfg: would not keep in the snapshot"));
        const r = try h.run(if (edited) &.{ "mox", "apply", "--overwrite" } else &.{ "mox", "apply" });
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(contains(r.out, note));
        try std.testing.expect(!try stateHolds(h, "MINE-11"));
        const rb = try h.run(&.{ "mox", "rollback" });
        try std.testing.expectEqual(@as(u8, 1), rb.rc);
        try std.testing.expect(contains(rb.err, ".cfg (not restored: the copy leaves out a secret, and the file it would replace does not hold the same secret lines to fill it from;"));
    }
}

test "add: a path mox manages is not judged for a secret, and add -r still adds the files beside it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "MANAGED-SECRET" }});
    try writeRepo(io, &tmp, "repo/src/.cfgdir/a.conf", "tok=<secret:env:MOX_TEST_TOKEN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfgdir/b.conf"), .data = "plain\n" });
    const r = try h.runIn(h.home, &.{ "mox", "add", "-r", ".cfgdir" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!contains(r.err, "mox wrote a secret"));
    try std.testing.expectEqualStrings("plain\n", try read(io, a, try h.srcOf(".cfgdir/b.conf")));
}

test "rollback: a typed secret marker in a file mox wrote no secret into is restored as text" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp);
    try writeRepo(io, &tmp, "repo/src/notes.txt", "n\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const typed = "docs say " ++ redacted_secret ++ " here\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("notes.txt"), .data = typed });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    try std.testing.expectEqualStrings(typed, try read(io, a, try h.liveOf("notes.txt")));
}

test "rollback: a masked copy whose live path is now a symlink is refused, naming the link" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "LINKFILL-9" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "a\ntok=<secret:env:MOX_TEST_TOKEN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.cfg", "/nonexistent-target\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".cfg\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(contains(rb.err, ".cfg (not restored: the copy leaves out a secret, and a symlink is there to fill it from;"));
}

test "add: a file mox wrote a secret into whose residue holds no outline is refused whole, under --seed-once and --disown too" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "NOOUTLINE-4" }});
    try writeRepo(io, &tmp, "repo/src/r.toml", "[a]\ntoken = \"<secret:env:MOX_TEST_TOKEN>\"\n\n[b]\nx = 1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    raced_state = h.state;
    try editCurrent(h, struct {
        fn unrecorded(arena_: std.mem.Allocator, g: *mox.state.generation.Generation, p: []const u8) !void {
            const segments = [_]mox.provenance.map.Segment{
                .{ .out_start = 0, .out_len = 1, .origin = .{ .base = .{ .line = 1 } } },
                .{ .out_start = 1, .out_len = 1, .origin = .secret },
                .{ .out_start = 2, .out_len = 3, .origin = .{ .base = .{ .line = 3 } } },
            };
            const bytes = try mox.provenance.map.serialize(arena_, p, &segments, null);
            const store = try mox.state.Store.init(arena_, raced_state);
            g.paths.getPtr(p).?.file.?.provenance_blob = try mox.state.blob.put(arena_, std.testing.io, store.blobs, bytes);
        }
    }.unrecorded, try h.liveOf("r.toml"));
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "r.toml" })).rc);
    for ([_][]const []const u8{
        &.{ "mox", "add", "r.toml" },
        &.{ "mox", "add", "--seed-once", "r.toml" },
        &.{ "mox", "add", "--disown", "b", "r.toml" },
    }) |argv| {
        const r = try h.runIn(h.home, argv);
        try std.testing.expectEqual(@as(u8, 1), r.rc);
        try std.testing.expect(contains(r.err, "r.toml: mox wrote a secret into this file, so adding it would put the value in the repo; mox kept no outline to tell which lines hold it."));
        try std.testing.expect(!contains(r.err, "NOOUTLINE"));
    }
    try std.testing.expect(!exists(io, try h.srcOf("r.toml")));
}

test "add: a file mox wrote a secret into whose provenance cannot be read is refused whole, and its snapshot keeps no line" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "UNREADABLE-7" }});
    try writeRepo(io, &tmp, "repo/src/r.conf", "a\ntok=<secret:env:MOX_TEST_TOKEN>\nz\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const live = try h.liveOf("r.conf");
    for ([_]bool{ false, true }) |gone| {
        raced_state = h.state;
        damage_gone = gone;
        try editCurrent(h, struct {
            fn damage(arena_: std.mem.Allocator, g: *mox.state.generation.Generation, p: []const u8) !void {
                const store = try mox.state.Store.init(arena_, raced_state);
                const h_ = try mox.state.blob.put(arena_, std.testing.io, store.blobs, "not provenance\n");
                if (damage_gone) try Io.Dir.cwd().deleteFile(std.testing.io, try mox.state.blob.pathOf(arena_, store.blobs, h_));
                g.paths.getPtr(p).?.file.?.provenance_blob = h_;
            }
        }.damage, live);
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "a\ntok=UNREADABLE-7\nmine\nz\n" });
        const over = try h.run(&.{ "mox", "apply", "--overwrite" });
        try std.testing.expectEqual(@as(u8, 0), over.rc);
        try std.testing.expect(contains(over.out, "not kept in the snapshot"));
        try std.testing.expect(!testutil.containsAnywhere(a, io, h.state, "UNREADABLE-7"));
    }
    try editCurrent(h, struct {
        fn damage(arena_: std.mem.Allocator, g: *mox.state.generation.Generation, p: []const u8) !void {
            const store = try mox.state.Store.init(arena_, raced_state);
            g.paths.getPtr(p).?.file.?.provenance_blob = try mox.state.blob.put(arena_, std.testing.io, store.blobs, "not provenance\n");
        }
    }.damage, live);
    try std.testing.expectEqual(@as(u8, 0), (try h.runIn(h.home, &.{ "mox", "remove", "r.conf" })).rc);
    const r = try h.runIn(h.home, &.{ "mox", "add", "r.conf" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(contains(r.err, "r.conf: mox wrote a secret into this file, so adding it would put the value in the repo"));
    try std.testing.expect(!exists(io, try h.srcOf("r.conf")));
}

var damage_gone = false;

test "add: a file mox wrote a secret into whose source was deleted, before an apply forgets it, is still refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setupEnv(a, io, &tmp, &.{.{ .name = "MOX_TEST_TOKEN", .value = "DELETED-SRC-77" }});
    try writeRepo(io, &tmp, "repo/src/.cfg", "tok=<secret:env:MOX_TEST_TOKEN>\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try tmp.dir.deleteFile(io, "repo/src/.cfg");
    const r = try h.runIn(h.home, &.{ "mox", "add", ".cfg" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(contains(r.err, ".cfg: mox wrote a secret into this file, so adding it would put the value in the repo; line 1 holds a secret mox wrote."));
    try std.testing.expect(!exists(io, try h.srcOf(".cfg")));
}
