const std = @import("std");
const Env = @import("mox").env.Env;
const mox = @import("mox");

const Io = std.Io;

const builtin = @import("builtin");

/// Setup scripts are shell scripts with an exec bit on POSIX, and PowerShell
/// on Windows -- which has neither a shebang nor an exec bit, and is the
/// dialect mox dispatches there.
const script_ext = if (builtin.os.tag == .windows) ".ps1" else ".sh";

/// A script appending `word` to `log`, spelled for the platform's dialect.
fn appendingScript(a: std.mem.Allocator, log: []const u8, word: []const u8) ![]const u8 {
    if (builtin.os.tag == .windows) {
        return std.fmt.allocPrint(a, "Add-Content -LiteralPath '{s}' -Value '{s}'\n", .{ log, word });
    }
    return std.fmt.allocPrint(a, "#!/bin/sh\nprintf '{s}\\n' >> \"{s}\"\n", .{ word, log });
}

/// Like `appendingScript`, but with a `# mox: when <expr>` gate header placed
/// where the dialect allows it (after the shebang on POSIX, at the top on ps1).
fn gatedScript(a: std.mem.Allocator, log: []const u8, word: []const u8, when_expr: []const u8) ![]const u8 {
    if (builtin.os.tag == .windows) {
        return std.fmt.allocPrint(a, "# mox: when {s}\nAdd-Content -LiteralPath '{s}' -Value '{s}'\n", .{ when_expr, log, word });
    }
    return std.fmt.allocPrint(a, "#!/bin/sh\n# mox: when {s}\nprintf '{s}\\n' >> \"{s}\"\n", .{ when_expr, word, log });
}

/// The process group id a script wrote to `path`.
fn pidIn(a: std.mem.Allocator, io: Io, path: []const u8) !std.posix.pid_t {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64));
    return std.fmt.parseInt(std.posix.pid_t, std.mem.trim(u8, bytes, " \t\r\n"), 10);
}

/// Whether every member of `pgid` is gone within `ms`. A reaped leader keeps
/// the group id alive for as long as a member holds it, so signal 0 to the
/// group is the question, asked until it is answered.
fn groupGone(io: Io, pgid: std.posix.pid_t, ms: i64) bool {
    const started = Io.Clock.awake.now(io);
    while (started.durationTo(Io.Clock.awake.now(io)).toMilliseconds() < ms) {
        std.posix.kill(-pgid, @fromBackingInt(@intCast(0))) catch return true;
        const step: Io.Timeout = .{ .duration = .{ .raw = Io.Duration.fromMilliseconds(10), .clock = .awake } };
        step.sleep(io) catch return false;
    }
    return false;
}

fn writeExecScript(io: Io, dir: Io.Dir, sub: []const u8, content: []const u8, abs_path: []const u8) !void {
    if (std.fs.path.dirname(sub)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = sub, .data = content });
    if (builtin.os.tag == .windows) return; // no exec bit to set
    var zbuf: [4096]u8 = undefined;
    @memcpy(zbuf[0..abs_path.len], abs_path);
    zbuf[abs_path.len] = 0;
    _ = std.c.chmod(@ptrCast(&zbuf), 0o755);
}

/// PowerShell's Add-Content writes CRLF; compare on content, not line endings.
fn expectLoggedLines(expected: []const u8, logged: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    for (logged) |c| {
        if (c != '\r') try buf.append(std.testing.allocator, c);
    }
    try std.testing.expectEqualStrings(expected, buf.items);
}

test "run_scripts: top-level runs, matching gated dir runs, non-matching skipped" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });

    const top = try appendingScript(a, log, "top");
    const on = try appendingScript(a, log, "on");
    const off = try appendingScript(a, log, "off");

    const top_rel = try std.fmt.allocPrint(a, "scripts/00-top{s}", .{script_ext});
    const on_rel = try std.fmt.allocPrint(a, "scripts/gate=on/10-run{s}", .{script_ext});
    const off_rel = try std.fmt.allocPrint(a, "scripts/gate=off/20-skip{s}", .{script_ext});

    try writeExecScript(io, tmp.dir, top_rel, top, try std.fs.path.join(a, &.{ root, top_rel }));
    try writeExecScript(io, tmp.dir, on_rel, on, try std.fs.path.join(a, &.{ root, on_rel }));
    try writeExecScript(io, tmp.dir, off_rel, off, try std.fs.path.join(a, &.{ root, off_rel }));

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });

    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("gate", "on");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);

    try std.testing.expectEqual(@as(usize, 2), result.ran);
    try std.testing.expectEqual(@as(usize, 0), result.failed);

    const logged = try Io.Dir.cwd().readFileAlloc(io, log, a, .limited(4096));
    // Top-level script ran before the gated one; the non-matching dir was skipped.
    try expectLoggedLines("top\non\n", logged);
}

test "run_scripts: a true `# mox: when` header runs, a false one is skipped" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });

    const yes_rel = try std.fmt.allocPrint(a, "scripts/00-yes{s}", .{script_ext});
    const no_rel = try std.fmt.allocPrint(a, "scripts/10-no{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, yes_rel, try gatedScript(a, log, "yes", "os=darwin"), try std.fs.path.join(a, &.{ root, yes_rel }));
    try writeExecScript(io, tmp.dir, no_rel, try gatedScript(a, log, "no", "os=linux"), try std.fs.path.join(a, &.{ root, no_rel }));

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("os", "darwin");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);

    try std.testing.expectEqual(@as(usize, 1), result.ran);
    try std.testing.expectEqual(@as(usize, 1), result.skipped);
    try std.testing.expectEqual(@as(usize, 0), result.failed);

    // The false-header script's side effect never happened.
    const logged = try Io.Dir.cwd().readFileAlloc(io, log, a, .limited(4096));
    try expectLoggedLines("yes\n", logged);
}

test "run_scripts: a header `or` expression runs on the second alternative" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });

    const rel = try std.fmt.allocPrint(a, "scripts/00-alt{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, rel, try gatedScript(a, log, "hit", "os=darwin or os=linux"), try std.fs.path.join(a, &.{ root, rel }));

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("os", "linux");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);

    try std.testing.expectEqual(@as(usize, 1), result.ran);
    try std.testing.expectEqual(@as(usize, 0), result.skipped);
    try expectLoggedLines("hit\n", try Io.Dir.cwd().readFileAlloc(io, log, a, .limited(4096)));
}

test "run_scripts: a malformed `# mox: when` header fails that script, others still run" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });

    // `os=` is a truncated equality: it must fail to parse, not run or skip.
    const bad_rel = try std.fmt.allocPrint(a, "scripts/00-bad{s}", .{script_ext});
    const good_rel = try std.fmt.allocPrint(a, "scripts/10-good{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, bad_rel, try gatedScript(a, log, "bad", "os="), try std.fs.path.join(a, &.{ root, bad_rel }));
    try writeExecScript(io, tmp.dir, good_rel, try gatedScript(a, log, "good", "os=darwin"), try std.fs.path.join(a, &.{ root, good_rel }));

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("os", "darwin");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);

    // Malformed -> failed; the stage continued and ran the well-formed script.
    try std.testing.expectEqual(@as(usize, 1), result.failed);
    try std.testing.expectEqual(@as(usize, 1), result.ran);
    try std.testing.expectEqual(@as(usize, 0), result.skipped);
    try expectLoggedLines("good\n", try Io.Dir.cwd().readFileAlloc(io, log, a, .limited(4096)));
}

test "run_scripts: a header does not bypass a non-matching axis dir" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });

    // The dir tuple (os=linux) does not match; the header (os=darwin) WOULD be
    // true if evaluated -- proving the dir gate still filters before the header.
    const rel = try std.fmt.allocPrint(a, "scripts/os=linux/00-nope{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, rel, try gatedScript(a, log, "nope", "os=darwin"), try std.fs.path.join(a, &.{ root, rel }));

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("os", "darwin");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);

    try std.testing.expectEqual(@as(usize, 0), result.ran);
    // Counted as skipped, not invisible: the gate closing is the reason the
    // script did not run, and a reader has to be able to see that.
    try std.testing.expectEqual(@as(usize, 1), result.skipped);
    try std.testing.expectEqual(@as(usize, 0), result.failed);
    // The script never ran: its log was never created.
    try std.testing.expect(!exists(io, log));
}

test "apply: writes file with parent directory creation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const live_path = try std.fs.path.join(std.testing.allocator, &.{
        cwd, ".zig-cache", "tmp", &tmp.sub_path, "deep", "nested", "file.txt",
    });
    defer std.testing.allocator.free(live_path);

    try mox.apply.write.writeAtomic(io, live_path, "hello world\n", 0o644);

    // Verify file exists with right content.
    const content = try Io.Dir.cwd().readFileAlloc(io, live_path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("hello world\n", content);
}

test "apply: overwrites existing file atomically" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const live_path = try std.fs.path.join(std.testing.allocator, &.{
        cwd, ".zig-cache", "tmp", &tmp.sub_path, "file.txt",
    });
    defer std.testing.allocator.free(live_path);

    try mox.apply.write.writeAtomic(io, live_path, "first\n", 0o644);
    try mox.apply.write.writeAtomic(io, live_path, "second\n", 0o644);

    const content = try Io.Dir.cwd().readFileAlloc(io, live_path, std.testing.allocator, .limited(1024));
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("second\n", content);
}

test "apply: writeAtomic enforces the exact restrictive mode past umask" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const live_path = try std.fs.path.join(std.testing.allocator, &.{
        cwd, ".zig-cache", "tmp", &tmp.sub_path, "id_ed25519",
    });
    defer std.testing.allocator.free(live_path);

    // A 0600 file materializes at 0600; a discarded chmod would leave it at
    // the umask default (typically 0644) and expose the secret. A filesystem
    // with no mode bits cannot express that, and skips rather than asserting a
    // guarantee it does not make.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    try mox.apply.write.writeAtomic(io, live_path, "PRIVATE KEY\n", 0o600);
    const st = try Io.Dir.cwd().statFile(io, live_path, .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
}

test "apply: tmp file does not linger after success" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd = try std.process.currentPathAlloc(io, std.testing.allocator);
    defer std.testing.allocator.free(cwd);
    const base = try std.fs.path.join(std.testing.allocator, &.{
        cwd, ".zig-cache", "tmp", &tmp.sub_path,
    });
    defer std.testing.allocator.free(base);
    const live_path = try std.fs.path.join(std.testing.allocator, &.{ base, "file.txt" });
    defer std.testing.allocator.free(live_path);

    try mox.apply.write.writeAtomic(io, live_path, "hello\n", 0o644);

    // A staging sidecar is named for the writer, so what must hold after a
    // success is that the directory holds none of them at all.
    var dir = try Io.Dir.cwd().openDir(io, base, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| {
        try std.testing.expect(std.mem.indexOf(u8, e.name, ".mox-tmp") == null);
    }
}

fn read(io: Io, a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20));
}

const testutil = @import("testutil.zig");
const tilde = testutil.tilde;
const Cli = testutil.Harness;

fn cliSetup(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir) !Cli {
    return testutil.setup(a, io, tmp, .{});
}

test "apply: a seed-once file seeds when absent, leaves an existing one untouched" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/config.local", .data = "seed = default\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.mox/attributes.toml",
        .data =
        \\["config.local"]
        \\seed_once = true
        \\
        ,
    });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("config.local");

    // Absent -> seeded with the composed content.
    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expectEqualStrings("seed = default\n", try read(io, a, live));

    // User edits the seed; the source composes to something different now.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "seed = user-changed\n" });

    // Present -> left exactly as-is, no drift, exit 0.
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expectEqualStrings("seed = user-changed\n", try read(io, a, live));
}

test "apply+commit: an edited seed-once file is not offered by commit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/notes.txt", .data = "line one\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.mox/attributes.toml",
        .data =
        \\["notes.txt"]
        \\seed_once = true
        \\
        ,
    });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("notes.txt");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "line one\nline two\n" });

    const res = try c.run(&.{ "mox", "commit", "--yes" });
    try std.testing.expectEqual(@as(u8, 0), res.rc);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "notes.txt") == null);
    // The user's live edit is preserved; nothing routed back to source.
    try std.testing.expectEqualStrings("line one\nline two\n", try read(io, a, live));
    try std.testing.expectEqualStrings("line one\n", try read(io, a, try std.fs.path.join(a, &.{ c.repo, "src", "notes.txt" })));
}

test "apply: a file that stops composing to content is removed, its prior content snapshotted" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config/git");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/git/ids.inc",
        .data = "# mox: for e in \"data/ids.toml\"\n[id]\n\tname = <e.k>\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nk = \"one\"\n" });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath(".config/git/ids.inc");

    // Data has a row -> the file materializes.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("[id]\n\tname = one\n", try read(io, a, live));

    // The data empties -> the source now composes to nothing.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(a, &.{ c.repo, "data", "ids.toml" }),
        .data = "ids = []\n",
    });

    // The stale live file is removed (not left behind), and its prior content
    // is snapshotted so rollback can recover it.
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(!exists(io, live));
    try std.testing.expect(try snapshotHas(io, a, c.state, ".config/git/ids.inc", "[id]\n\tname = one\n"));

    // A third apply with the file already gone is a clean no-op.
    const r3 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r3.rc);
    try std.testing.expect(!exists(io, live));
}

test "apply: an external edit between the read and the removal is refused, keeping the file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config/git");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/git/ids.inc",
        .data = "# mox: for e in \"data/ids.toml\"\n[id]\n\tname = <e.k>\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nk = \"one\"\n" });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath(".config/git/ids.inc");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("[id]\n\tname = one\n", try read(io, a, live));

    // The data empties, so this apply reaches the removal.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(a, &.{ c.repo, "data", "ids.toml" }),
        .data = "ids = []\n",
    });

    Interleaved.real = io;
    Interleaved.trigger_dir = try mox.state.dump.displacedStore(a, c.state);
    Interleaved.live_path = live;
    Interleaved.edit = "[id]\n\tname = one\nthe user's own line\n";
    Interleaved.fired = false;
    var vtable: Io.VTable = undefined;
    const raced = try testutil.setup(a, Interleaved.io(&vtable), &tmp, .{});

    const r = try raced.run(&.{ "mox", "apply" });
    try std.testing.expect(Interleaved.fired);
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "changed underneath mox mid-apply") != null);
    // The edit stands byte for byte: the snapshot holds the pre-edit bytes,
    // so an unlink here would have left it nowhere to come back from.
    try std.testing.expectEqualStrings("[id]\n\tname = one\nthe user's own line\n", try read(io, a, live));
}

test "apply: an emptied file the user edited is reported as drift, not silently removed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config/git");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/git/ids.inc",
        .data = "# mox: for e in \"data/ids.toml\"\n[id]\n\tname = <e.k>\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nk = \"one\"\n" });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath(".config/git/ids.inc");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The user edits the live file, THEN the source stops composing content.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "[id]\n\tname = one\nhand edit\n" });
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(a, &.{ c.repo, "data", "ids.toml" }),
        .data = "ids = []\n",
    });

    // Removing it would destroy the user's edit: it is drift, exit 1, file kept.
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), r2.rc);
    try std.testing.expectEqualStrings("[id]\n\tname = one\nhand edit\n", try read(io, a, live));

    // --overwrite removes it, snapshotting the edit first.
    const r3 = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r3.rc);
    try std.testing.expect(!exists(io, live));
    try std.testing.expect(try snapshotHas(io, a, c.state, ".config/git/ids.inc", "[id]\n\tname = one\nhand edit\n"));
}

test "apply: an emptied file whose live path is now a special inode is skipped, its record kept" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config/git");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/git/ids.inc",
        .data = "# mox: for e in \"data/ids.toml\"\n[id]\n\tname = <e.k>\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nk = \"one\"\n" });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath(".config/git/ids.inc");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The data empties, and the live path is replaced by a directory (a
    // non-regular inode -- the FIFO case would block an unguarded read).
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(a, &.{ c.repo, "data", "ids.toml" }),
        .data = "ids = []\n",
    });
    try Io.Dir.cwd().deleteFile(io, live);
    try Io.Dir.cwd().createDirPath(io, live);

    // Apply must not read or remove it (never mox's kind to delete), must not
    // hang, and must leave the applied record intact -- the same as status,
    // which reports it without reading. Removing it (forgetting the record) here
    // would diverge from status.
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, live));
    try std.testing.expect((try Io.Dir.cwd().statFile(io, live, .{})).kind == .directory);
    try std.testing.expect((try testutil.hasRecord(c, live, .file)));
}

fn modeOf(io: Io, path: []const u8) !u32 {
    const st = try Io.Dir.cwd().statFile(io, path, .{});
    return @intCast(st.permissions.toMode() & 0o777);
}

test "apply: an executable source file materializes at 0755 (native, no prefix)" {
    // 0755 rides on the source's native exec bit, which a filesystem without
    // one cannot express.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.local/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.local/bin/weather", .data = "#!/bin/sh\necho sunny\n" });

    const c = try cliSetup(a, io, &tmp);
    const src_bin = try std.fs.path.join(a, &.{ c.repo, "src", ".local", "bin", "weather" });
    try chmod(io, a, src_bin, 0o755);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const live = try c.homePath(".local/bin/weather");
    try std.testing.expectEqual(@as(u32, 0o755), try modeOf(io, live));
}

test "add: an executable live file leaves the source executable so git carries it" {
    // The exec bit rides on the source's native mode; a filesystem without one
    // cannot express it.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath(".local/bin/tool");
    if (std.fs.path.dirname(live)) |d| try Io.Dir.cwd().createDirPath(io, d);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "#!/bin/sh\necho hi\n" });
    try chmod(io, a, live, 0o755);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "add", live })).rc);

    // Source must be 0755 -- git stores 100755 and restores it on clone, so no
    // attributes record is needed for it (0755 is not recorded).
    const src = try std.fs.path.join(a, &.{ c.repo, "src", ".local", "bin", "tool" });
    try std.testing.expectEqual(@as(u32, 0o755), try modeOf(io, src));
}

test "remove then re-add at the same path drops the stale attributes entry" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath(".secret");
    if (std.fs.path.dirname(live)) |d| try Io.Dir.cwd().createDirPath(io, d);

    // Add a 0600 live file -> records mode 0600 in .mox/attributes.toml.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "a\n" });
    try chmod(io, a, live, 0o600);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "add", live })).rc);

    // Remove it: the attributes entry must be dropped, not orphaned.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "remove", ".secret" })).rc);

    // Re-add a PLAIN 0644 file at the same path.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "b\n" });
    try chmod(io, a, live, 0o644);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "add", live })).rc);

    // Delete the live file so apply writes it fresh with the resolved mode.
    // With a stale 0600 entry this would apply 0600; the re-add is 0644.
    try Io.Dir.cwd().deleteFile(io, live);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u32, 0o644), try modeOf(io, live));
}

test "apply: a mode recorded in attributes survives a git-collapsed source stat" {
    // Git collapses 0600 -> 100644 on clone, so the source stats 0644 here;
    // the applied file must still be 0600, read from .mox/attributes.toml.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.ssh");
    // Source on disk is 0644 (what a clone leaves), not 0600.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.ssh/config", .data = "Host x\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.mox/attributes.toml",
        .data =
        \\[".ssh/config"]
        \\mode = "0600"
        \\
        \\[".local/share/ro"]
        \\mode = "0444"
        \\
        ,
    });
    try tmp.dir.createDirPath(io, "repo/src/.local/share");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.local/share/ro", .data = "readonly\n" });

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, try c.homePath(".ssh/config")));
    try std.testing.expectEqual(@as(u32, 0o444), try modeOf(io, try c.homePath(".local/share/ro")));
}

test "apply: an explicit 0600 mode is re-enforced when the live file drifts to 0644" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.ssh");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.ssh/config", .data = "Host x\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.mox/attributes.toml", .data =
        \\[".ssh/config"]
        \\mode = "0600"
        \\
    });

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const live = try c.homePath(".ssh/config");
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, live));

    // Mode drifts (content unchanged); a re-apply heals the EXPLICIT mode.
    try chmod(io, a, live, 0o644);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, live));
}

test "apply: a hand-hardened default-mode file is not re-loosened on unchanged apply" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // No attributes.toml: the mode is the stat default (0644), not explicit.
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.netrc", .data = "machine x\n" });

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const live = try c.homePath(".netrc");
    try std.testing.expectEqual(@as(u32, 0o644), try modeOf(io, live));

    // The user hardens the live file to 0600. A re-apply (content unchanged)
    // must NOT reset it to 0644: the mode was never explicitly declared, so
    // apply leaves a hand-hardened file alone.
    try chmod(io, a, live, 0o600);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u32, 0o600), try modeOf(io, live));
}

fn snapshotHas(io: Io, a: std.mem.Allocator, state_dir: []const u8, rel: []const u8, want: []const u8) !bool {
    const d = try mox.state.dump.load(a, io, .{ .state_dir = state_dir });
    const hash = mox.apply.applied.contentHashHex(want);
    for (d.generations) |g| {
        const e = mox.state.dump.entryOf(g, rel) orelse continue;
        if (e.sha256) |h| if (std.mem.eql(u8, &h, &hash)) return true;
    }
    return false;
}

fn exists(io: Io, path: []const u8) bool {
    Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn isSymlink(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .sym_link;
}

/// True if any file anywhere under `dir` contains `needle`.
fn treeContainsBytes(io: Io, a: std.mem.Allocator, dir: []const u8, needle: []const u8) !bool {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true, .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return false,
        else => return e,
    };
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |entry| {
        const child = try std.fs.path.join(a, &.{ dir, entry.name });
        switch (entry.kind) {
            .directory => if (try treeContainsBytes(io, a, child, needle)) return true,
            .file => {
                const content = Io.Dir.cwd().readFileAlloc(io, child, a, .limited(1 << 20)) catch continue;
                if (std.mem.indexOf(u8, content, needle) != null) return true;
            },
            else => {},
        }
    }
    return false;
}

fn chmod(io: Io, a: std.mem.Allocator, path: []const u8, mode: u32) !void {
    _ = io;
    const z = try a.dupeSentinel(u8, path, 0);
    _ = std.c.chmod(z.ptr, @intCast(mode));
}

test "apply: exact-dir sweep refuses to delete a subtree with an unsnapshottable entry" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The unsnapshottable entry is made so by chmod, which a filesystem with no
    // mode bits does not honour -- the file stays readable and there is nothing
    // for the sweep to refuse. The refusal itself is platform-independent and
    // covered where permissions mean something.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    try tmp.dir.createDirPath(io, "repo/src/.config/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/keep.txt", .data = "keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/.mox-exact", .data = "" });

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // A foreign directory with an unreadable file: it cannot be snapshotted.
    const foreign_dir = try c.homePath(".config/app/oldtool");
    try Io.Dir.cwd().createDirPath(io, foreign_dir);
    const readable = try c.homePath(".config/app/oldtool/readable.txt");
    const locked = try c.homePath(".config/app/oldtool/locked.txt");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = readable, .data = "r\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = locked, .data = "cannot snapshot\n" });
    try chmod(io, a, locked, 0o000);
    defer chmod(io, a, locked, 0o644) catch {};

    // --overwrite would remove a foreign dir, but the unsnapshottable entry must
    // block the delete entirely: the subtree survives, and apply reports it.
    const r = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(exists(io, foreign_dir));
    try std.testing.expect(exists(io, locked));
    try std.testing.expect(exists(io, readable));
}

test "apply: a tracked-but-ignored source is skipped, not written" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config/oldtool");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/oldtool/conf", .data = "x\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.moxignore", .data = ".config/oldtool/\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try c.homePath(".config/oldtool/conf")));
    try std.testing.expect(std.mem.indexOf(u8, r.out, "skipping") != null);
}

test "apply: a whole-file gate naming an out-of-vocabulary os= value warns on the skip" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `macos` never matches (the real axis value is `darwin`), so this file
    // is gated off on every machine -- and always by way of the typo, not a
    // real cross-machine difference.
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: when os=macos\n[gaps]\ninner = 8\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "skipped") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "os=macos") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "macos spells darwin") != null);
}

test "apply: a whole-file gate naming a real os= value that just does not match warns nothing extra" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: when os=linux\n[gaps]\ninner = 8\n" });

    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "skipped") != null);
    try std.testing.expectEqualStrings("", r.err);
}

test "apply: exact prune leaves an ignored live file alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.claude");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/.mox-exact", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/CLAUDE.md", .data = "rules\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.moxignore", .data = ".claude/.credentials.json\n" });

    const c = try cliSetup(a, io, &tmp);
    // A live secret sitting in the exact dir, never applied by mox.
    const secret = try c.homePath(".claude/.credentials.json");
    if (std.fs.path.dirname(secret)) |d| try Io.Dir.cwd().createDirPath(io, d);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = secret, .data = "SECRET\n" });

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, secret));
    try std.testing.expectEqualStrings("SECRET\n", try read(io, a, secret));
}

test "apply: --overwrite exact sweep leaves an ignored direct-child file alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.claude");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/.mox-exact", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/CLAUDE.md", .data = "rules\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.moxignore", .data = ".claude/.credentials.json\n" });

    const c = try cliSetup(a, io, &tmp);
    // A live secret sitting in the exact dir, never applied by mox.
    const secret = try c.homePath(".claude/.credentials.json");
    if (std.fs.path.dirname(secret)) |d| try Io.Dir.cwd().createDirPath(io, d);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = secret, .data = "SECRET\n" });

    // --overwrite would remove any other unmanaged file in this exact dir; the
    // ignored one must survive the actual deletion path, not just be refused.
    const r = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, secret));
    try std.testing.expectEqualStrings("SECRET\n", try read(io, a, secret));
}

test "apply: exact prune leaves an entry ignored only via a dir-only ancestor rule alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The exact dir is nested under `.claude`, which is dir-only ignored. A
    // dir-only rule never matches a leaf checked in isolation (is_dir=false),
    // so this only survives via the ancestor walk in isPathIgnored.
    try tmp.dir.createDirPath(io, "repo/src/.claude/plugins");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/plugins/.mox-exact", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/plugins/marketplace.json", .data = "{}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.moxignore", .data = ".claude/\n" });

    const c = try cliSetup(a, io, &tmp);
    // An untracked, never-applied file directly inside the exact dir.
    const token = try c.homePath(".claude/plugins/token");
    if (std.fs.path.dirname(token)) |d| try Io.Dir.cwd().createDirPath(io, d);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = token, .data = "TOKEN\n" });

    const r = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, token));
    try std.testing.expectEqualStrings("TOKEN\n", try read(io, a, token));
}

test "apply: --overwrite exact sweep refuses a foreign subdir harboring a nested ignored file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.claude");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/.mox-exact", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/CLAUDE.md", .data = "rules\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.moxignore", .data = "secret.txt\n" });

    const c = try cliSetup(a, io, &tmp);
    // A foreign, non-ignored subdir with an innocuous file and a nested
    // ignored file two levels down -- neither the subdir itself nor its
    // direct children match the rule; only the deep descendant does.
    const oldtool_dir = try c.homePath(".claude/oldtool");
    const nested_dir = try c.homePath(".claude/oldtool/sub");
    try Io.Dir.cwd().createDirPath(io, nested_dir);
    const readme = try c.homePath(".claude/oldtool/readme.txt");
    const secret = try c.homePath(".claude/oldtool/sub/secret.txt");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = readme, .data = "notes\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = secret, .data = "SECRET\n" });

    // --overwrite would otherwise remove the whole foreign subtree; the buried
    // ignored file must block the removal of the ENTIRE directory.
    const r = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(exists(io, oldtool_dir));
    try std.testing.expect(exists(io, readme));
    try std.testing.expect(exists(io, secret));
    try std.testing.expectEqualStrings("SECRET\n", try read(io, a, secret));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "UNMANAGED") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "ignored") != null);
}

test "apply: a non-forced foreign subdir harboring a nested ignored file names the true reason, not --overwrite" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.claude");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/.mox-exact", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.claude/CLAUDE.md", .data = "rules\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.moxignore", .data = "secret.txt\n" });

    const c = try cliSetup(a, io, &tmp);
    const nested_dir = try c.homePath(".claude/oldtool/sub");
    try Io.Dir.cwd().createDirPath(io, nested_dir);
    const secret = try c.homePath(".claude/oldtool/sub/secret.txt");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = secret, .data = "SECRET\n" });

    // Without --overwrite, `--overwrite to remove` would be a false promise: forcing
    // this exact directory still refuses (the prior test), so the non-forced
    // message must say so up front instead of sending the reader in a circle.
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(exists(io, secret));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "ignored") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "even with --overwrite") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "--overwrite to remove") == null);
}

test "facts set: a value with a control character is refused, facts file uncorrupted" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    const c = try cliSetup(a, io, &tmp);

    // A newline in the value would inject a second TOML line / break parsing.
    const r = try c.run(&.{ "mox", "facts", "set", "note", "a\nadmin = 1" });
    try std.testing.expect(r.rc != 0);

    // facts.toml must not have been written with the injected content.
    const facts_path = try c.homePath(".config/mox/facts.toml");
    const facts = Io.Dir.cwd().readFileAlloc(io, facts_path, a, .limited(4096)) catch "";
    try std.testing.expect(std.mem.indexOf(u8, facts, "admin = 1") == null);
}

test "apply: refuses while another live process holds the lock" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/notes.txt", .data = "one\n" });

    const c = try cliSetup(a, io, &tmp);

    // A live process (this test) already holds the lock.
    const state = try std.fs.path.join(a, &.{ std.fs.path.dirname(c.repo).?, "state" });
    const held = try mox.state.lock.acquire(a, io, state, .explicit, "apply");
    defer held.acquired.release();

    // apply is the command that installs packages and writes live files, so
    // a second one proceeding is two managers and two writers on one machine.
    // Lock contention is the error code, not the drift one.
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "lock held") != null);
    try std.testing.expect(!exists(io, try c.homePath("notes.txt")));
}

test "facts interview: persist is guarded by the command lock" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    // A bare presence gate makes "profile" a discovered dimension, so the
    // interview has something to (attempt to) persist.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when profile\nx = 1\n# mox: end\n",
    });

    const c = try cliSetup(a, io, &tmp);

    // A live process (this test) already holds the lock.
    const state = try std.fs.path.join(a, &.{ std.fs.path.dirname(c.repo).?, "state" });
    const held = try mox.state.lock.acquire(a, io, state, .explicit, "apply");
    defer held.acquired.release();

    // The interview flow (which would persist the unbound fact) must refuse
    // rather than race the held lock.
    const r = try c.run(&.{ "mox", "facts" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "lock held") != null);
}

/// A corpus-shaped fixture: `holt_backend`/`profile` are value-compared
/// (asked unconditioned, wave 0); `gdrive_account` is captured only under
/// `holt_backend=gdrive`, and the two `onepassword_*` facts only under
/// `profile=work` -- both wave-1-or-never, per the fixpoint asking law.
/// `signing_work_key` is a bare PRESENCE fact conjoined with `profile=work`
/// in the same gate (`when profile=work and signing_work_key`), proving the
/// occurrence-condition law applies to a presence role, not only captures.
fn writeConditionalCorpus(io: Io, tmp: *std.testing.TmpDir) !void {
    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/mox-corpus.conf",
        .data =
        \\profile = <machine.profile | default "personal">
        \\# mox: when holt_backend=gdrive
        \\gdrive_account = <machine.gdrive_account>
        \\# mox: end
        \\# mox: when profile=work
        \\onepassword_account = <machine.onepassword_account>
        \\onepassword_vault = <machine.onepassword_vault>
        \\# mox: end
        \\# mox: when profile=work and signing_work_key
        \\signing_key_path = <machine.signing_key_path>
        \\# mox: end
        \\
        ,
    });
}

test "apply interview: a personal profile with holt_backend declined never asks gdrive_account or the onepassword pair" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeConditionalCorpus(io, &tmp);
    const c = try cliSetup(a, io, &tmp);

    // Wave 0 asks holt_backend then profile (name order); Enter on
    // holt_backend declines (no default), Enter on profile takes its
    // "personal" capture default -- neither unlocks a wave-1 question.
    const r = try c.runWithInput(&.{ "mox", "apply" }, "\n\n");
    try std.testing.expect(std.mem.indexOf(u8, r.out, "gdrive_account") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "onepassword_account") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "onepassword_vault") == null);
    // signing_work_key is conjoined with profile=work: a personal machine
    // never asks it (the occurrence-condition law applied to a presence
    // role, not just a capture).
    try std.testing.expect(std.mem.indexOf(u8, r.out, "signing_work_key") == null);

    const facts = try read(io, a, try c.homePath(".config/mox/facts.toml"));
    try std.testing.expect(std.mem.indexOf(u8, facts, "profile = \"personal\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "holt_backend") == null or std.mem.indexOf(u8, facts, "holt_backend = \"\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "gdrive_account") == null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "onepassword_account") == null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "signing_work_key") == null);
}

test "apply interview: a work answer path asks gdrive_account/onepassword facts newly exposed in the same run" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeConditionalCorpus(io, &tmp);
    const c = try cliSetup(a, io, &tmp);

    // Wave 0: holt_backend=gdrive, profile=work. Wave 1 (fixpoint-exposed in
    // the same run): gdrive_account, onepassword_account, onepassword_vault,
    // signing_work_key, asked in name order (signing_work_key's condition
    // -- profile=work AND its own presence -- resolves once profile=work is
    // bound; declined here so no wave-2 signing_key_path question follows).
    const r = try c.runWithInput(
        &.{ "mox", "apply" },
        "gdrive\nwork\ndrive@example.com\nteam@example.com\nvault-x\n\n",
    );
    try std.testing.expect(std.mem.indexOf(u8, r.out, "gdrive_account") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "onepassword_account") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "onepassword_vault") != null);
    // A work machine's profile=work makes signing_work_key's conjoined
    // condition hold: it is asked (declined here), unlike the personal path.
    try std.testing.expect(std.mem.indexOf(u8, r.out, "signing_work_key") != null);

    const facts = try read(io, a, try c.homePath(".config/mox/facts.toml"));
    try std.testing.expect(std.mem.indexOf(u8, facts, "holt_backend = \"gdrive\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "profile = \"work\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "gdrive_account = \"drive@example.com\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "onepassword_account = \"team@example.com\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "onepassword_vault = \"vault-x\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "signing_work_key = \"\"") != null);
    _ = r.rc;
}

test "apply --defaults: binds each agreed default and declines the rest, non-TTY; a second run asks nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/mox-defaults.conf",
        .data =
        \\# mox: default holt_backend="icloud"
        \\# mox: when holt_backend=gdrive
        \\x = 1
        \\# mox: end
        \\# mox: when signing_key
        \\y = 1
        \\# mox: end
        \\
        ,
    });
    const c = try cliSetup(a, io, &tmp);

    const r1 = try c.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    const facts = try read(io, a, try c.homePath(".config/mox/facts.toml"));
    try std.testing.expect(std.mem.indexOf(u8, facts, "holt_backend = \"icloud\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "signing_key = \"\"") != null);

    // Both dimensions are now bound (holt_backend non-empty, signing_key a
    // persisted decline): nothing left to ask, no unbound-facts notice.
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, r2.err, "unbound facts") == null);
}

test "apply: a dry run never persists interview answers and reports like a non-interactive run" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/x.conf", .data = "# mox: when signing_key\ny = 1\n# mox: end\n" });
    const c = try cliSetup(a, io, &tmp);

    // Scripted stdin present, but --dry-run must still behave like a
    // non-interactive report: nothing is asked or persisted.
    const r = try c.runWithInput(&.{ "mox", "apply", "--dry-run" }, "some-value\n");
    try std.testing.expect(std.mem.indexOf(u8, r.err, "unbound facts: signing_key") != null);
    const facts_path = try c.homePath(".config/mox/facts.toml");
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, facts_path, .{}));
}

test "apply: a non-interactive run with unbound facts prints one stderr notice and does not refuse" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/x.conf",
        .data = "# mox: when signing_key\na = 1\n# mox: end\n# mox: when aaa_fact\nb = 1\n# mox: end\n",
    });
    const c = try cliSetup(a, io, &tmp);

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "mox apply: unbound facts: aaa_fact signing_key\n") != null);
    // Exactly one notice line, not one per dimension.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.err, "unbound facts:"));
}

test "apply: conflicting `# mox: default` declarations for one name are surfaced loudly on stderr, naming both sites" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/a.conf",
        .data = "# mox: default holt_backend=\"icloud\"\n# mox: when holt_backend\nx = 1\n# mox: end\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/b.conf",
        .data = "# mox: default holt_backend=\"gdrive\"\n",
    });
    const c = try cliSetup(a, io, &tmp);

    const r = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expect(std.mem.indexOf(u8, r.err, "conflicting") != null);
    try std.testing.expect(lineHasBoth(r.err, "a.conf", "icloud"));
    try std.testing.expect(lineHasBoth(r.err, "b.conf", "gdrive"));
}

test "apply: script_env rebuilds after a pre-script re-capture, so a post-script's needed fact runs with the fresh value" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.createDirPath(io, "repo/src");

    // Pre-script persists a fact directly into facts.toml -- standing in for
    // `mox facts set` from inside a script, without depending on a real mox
    // binary being on PATH in the test harness.
    const pre_rel = try std.fmt.allocPrint(a, "repo/scripts/pre/00-persist{s}", .{script_ext});
    const pre_content = if (builtin.os.tag == .windows)
        "New-Item -ItemType Directory -Force -Path \"$env:MOX_HOME/.config/mox\" | Out-Null\n" ++
            "Add-Content -LiteralPath \"$env:MOX_HOME/.config/mox/facts.toml\" -Value 'postneeds = \"fresh-value\"'\n"
    else
        "#!/bin/sh\nmkdir -p \"$MOX_HOME/.config/mox\"\nprintf 'postneeds = \"fresh-value\"\\n' >> \"$MOX_HOME/.config/mox/facts.toml\"\n";
    try writeExecScript(io, tmp.dir, pre_rel, pre_content, try std.fs.path.join(a, &.{ root, pre_rel }));

    const log = try std.fs.path.join(a, &.{ root, "seen" });
    const post_rel = try std.fmt.allocPrint(a, "repo/scripts/post/00-consume{s}", .{script_ext});
    const post_content = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(a, "# mox: needs postneeds\nSet-Content -LiteralPath '{s}' -Value \"$env:MOX_FACT_POSTNEEDS\"\n", .{log})
    else
        try std.fmt.allocPrint(a, "#!/bin/sh\n# mox: needs postneeds\nprintf '%s\\n' \"$MOX_FACT_POSTNEEDS\" > \"{s}\"\n", .{log});
    try writeExecScript(io, tmp.dir, post_rel, post_content, try std.fs.path.join(a, &.{ root, post_rel }));

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "blocked") == null);

    try expectLoggedLines("fresh-value\n", try read(io, a, log));
}

test "apply: the not-representable-as-MOX_FACT_* notice prints once per run, not once per re-capture" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.createDirPath(io, "repo/src");
    // `cloud.backend` and `cloud-backend` both sanitize to
    // MOX_FACT_CLOUD_BACKEND -- a projection collision present in
    // facts.toml from the very first capture, unaffected by the pre-script
    // re-capture below, so its notice is the SAME notice both times.
    try tmp.dir.createDirPath(io, "home/.config/mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.config/mox/facts.toml",
        .data = "\"cloud.backend\" = \"gdrive\"\n\"cloud-backend\" = \"dropbox\"\n",
    });

    // A pre-script that persists an unrelated fact, forcing apply's
    // post-pre-stage re-capture (which rebuilds script_env/contracts and
    // would otherwise reprint the same collision notice a second time).
    const pre_rel = try std.fmt.allocPrint(a, "repo/scripts/pre/00-persist{s}", .{script_ext});
    const pre_content = if (builtin.os.tag == .windows)
        "Add-Content -LiteralPath \"$env:MOX_HOME/.config/mox/facts.toml\" -Value 'other = \"x\"'\n"
    else
        "#!/bin/sh\nprintf 'other = \"x\"\\n' >> \"$MOX_HOME/.config/mox/facts.toml\"\n";
    try writeExecScript(io, tmp.dir, pre_rel, pre_content, try std.fs.path.join(a, &.{ root, pre_rel }));

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, r.err, "not representable as MOX_FACT_*"),
    );
}

test "apply: a gate-mismatched script's needs are never evaluated -- no block for an os=windows script on a non-windows machine" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.createDirPath(io, "repo/src");
    const rel = "repo/scripts/pre/os=windows/00-only-windows.sh";
    // Needs a fact that could never resolve on this machine -- would be
    // blocked RED if it were ever evaluated, but the directory tuple never
    // matches a non-windows host, so it must never even be reached.
    try writeExecScript(io, tmp.dir, rel, "#!/bin/sh\n# mox: needs windows_only_thing\necho hi\n", try std.fs.path.join(a, &.{ root, rel }));

    const c = try testutil.setup(a, io, &tmp, .{ .os = "linux" });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // Discovery is machine-independent (over-asking is safe by design), so
    // the interview may still legitimately ask about "windows_only_thing" --
    // what must NOT happen is the script's own contract ever being evaluated
    // for it, since the directory tuple never matches this machine.
    try std.testing.expect(std.mem.indexOf(u8, r.err, "blocked") == null);
}

test "apply: an ungated script's declared need is named unbound even where the src/ gate that also uses it is closed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.createDirPath(io, "repo/src");
    // `op_account` is used in src/ only behind `profile=work`, and this
    // machine answered `personal` -- but the script declaring it runs
    // whatever the profile, so the interview must still ask for it.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when profile=work\nop = <machine.op_account>\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "home/.config/mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/mox/facts.toml", .data = "profile = \"personal\"\n" });

    const rel = try std.fmt.allocPrint(a, "repo/scripts/pre/00-op{s}", .{script_ext});
    const content = if (builtin.os.tag == .windows)
        "# mox: needs op_account\nWrite-Output $env:MOX_FACT_OP_ACCOUNT\n"
    else
        "#!/bin/sh\n# mox: needs op_account\necho \"$MOX_FACT_OP_ACCOUNT\" >/dev/null\n";
    try writeExecScript(io, tmp.dir, rel, content, try std.fs.path.join(a, &.{ root, rel }));

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, r.err, "unbound facts: op_account") != null);
    // Non-interactive, so nothing binds it and the script still blocks --
    // never silently runs without the fact it declared.
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "blocked") != null);
}

test "apply: an ungated script's scanned token is named unbound even where the src/ gate that also uses it is closed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.createDirPath(io, "repo/src");
    // The same shape as the declared-need case above, with no `# mox: needs`
    // head: the token alone is the script's contract, so the fact must still
    // be offered on a machine whose `profile=work` gate is closed.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when profile=work\nop = <machine.op_account>\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "home/.config/mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/mox/facts.toml", .data = "profile = \"personal\"\n" });

    const rel = try std.fmt.allocPrint(a, "repo/scripts/pre/00-op{s}", .{script_ext});
    const content = if (builtin.os.tag == .windows)
        "Write-Output $env:MOX_FACT_OP_ACCOUNT\n"
    else
        "#!/bin/sh\necho \"$MOX_FACT_OP_ACCOUNT\" >/dev/null\n";
    try writeExecScript(io, tmp.dir, rel, content, try std.fs.path.join(a, &.{ root, rel }));

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, r.err, "unbound facts: op_account") != null);
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "blocked") != null);
}

test "apply: fresh-machine incident replica -- a literal $MOX_FACT_PROFILE token with profile unbound blocks RED, non-interactive" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.createDirPath(io, "repo/src");
    // Makes `profile` a real, unconditioned dimension (the original Steam
    // incident's shape: a script reads $MOX_FACT_PROFILE with no `# mox:
    // needs` line at all, relying on the token scan).
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when profile=work\nx = 1\n# mox: end\n",
    });
    const rel = try std.fmt.allocPrint(a, "repo/scripts/pre/00-steam{s}", .{script_ext});
    // apply-e2e fixture scripts must not write to inherited stdout -- under
    // `zig build test --listen` that fd is the build-runner protocol
    // channel, so a fixture that ever actually spawns and prints to it would
    // deadlock the suite. Redirect to /dev/null; the token stays in the text
    // for the token scan to find.
    const content = if (builtin.os.tag == .windows)
        "Write-Output $env:MOX_FACT_PROFILE\n"
    else
        "#!/bin/sh\necho \"$MOX_FACT_PROFILE\" >/dev/null\n";
    try writeExecScript(io, tmp.dir, rel, content, try std.fs.path.join(a, &.{ root, rel }));

    const c = try cliSetup(a, io, &tmp);
    // Non-interactive (no scripted stdin): profile is reported unbound by
    // the interview, never bound -- the script must not silently run.
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "blocked") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "profile") != null);
}

test "apply: fresh-machine incident replica, profile declined -- skipped (declined), green" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when profile=work\nx = 1\n# mox: end\n",
    });
    const rel = try std.fmt.allocPrint(a, "repo/scripts/pre/00-steam{s}", .{script_ext});
    const content = if (builtin.os.tag == .windows)
        "Write-Output $env:MOX_FACT_PROFILE\n"
    else
        "#!/bin/sh\necho \"$MOX_FACT_PROFILE\" >/dev/null\n";
    try writeExecScript(io, tmp.dir, rel, content, try std.fs.path.join(a, &.{ root, rel }));

    const c = try cliSetup(a, io, &tmp);
    // A prior interview already declined `profile` (bound empty): the
    // script must be a green declined-skip, never a guess.
    try tmp.dir.createDirPath(io, "home/.config/mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/mox/facts.toml", .data = "profile = \"\"\n" });

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "blocked") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "skipped (declined)") != null);
}

test "apply: a malformed `# mox: needs` name in a script is a loud diagnostic, not a swallowed discovery failure -- the interview still runs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.createDirPath(io, "repo/src");
    // A genuine, presence-only dimension the interview must still surface.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when signing_key\nx = 1\n# mox: end\n",
    });
    const bad_rel = try std.fmt.allocPrint(a, "repo/scripts/pre/bad{s}", .{script_ext});
    const bad_content = if (builtin.os.tag == .windows)
        "# mox: needs BadName\nWrite-Output hi\n"
    else
        "#!/bin/sh\n# mox: needs BadName\necho hi\n";
    try writeExecScript(io, tmp.dir, bad_rel, bad_content, try std.fs.path.join(a, &.{ root, bad_rel }));

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "needs BadName") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not a valid fact name") != null);
    // The discovery diagnostic never swallowed the rest of the run: the
    // interview still names the unrelated, well-formed dimension.
    try std.testing.expect(std.mem.indexOf(u8, r.err, "unbound facts: signing_key") != null);
}

test "apply: a reserved `# mox: default` name in a source is a loud diagnostic, not a swallowed discovery failure -- the interview still runs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/a.conf",
        .data = "# mox: default os=\"linux\"\n# mox: when signing_key\nx = 1\n# mox: end\n",
    });
    const c = try cliSetup(a, io, &tmp);

    const r = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "default os=") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "reserved") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "unbound facts: signing_key") != null);
}

test "mox facts: discovery diagnostics print the same way apply's do" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/a.conf",
        .data = "# mox: default os=\"linux\"\n",
    });
    const c = try cliSetup(a, io, &tmp);

    const r = try c.run(&.{ "mox", "facts" });
    try std.testing.expect(std.mem.indexOf(u8, r.err, "default os=") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "reserved") != null);
}

test "mox facts: a structurally invalid source tree is a loud non-zero refusal, not a silent success" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.gitconfig", .data = "[user]\n" });
    try tmp.dir.createDirPath(io, "repo/src/.gitconfig.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.gitconfig.d/path=brew", .data = "[gpg]\n" });
    const c = try cliSetup(a, io, &tmp);

    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/facts.toml", .data = "[[facts]]\nname = \"brew_prefix\"\ncandidates = ['/nowhere/at/all']\n" });

    const r = try c.run(&.{ "mox", "facts" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "ReservedAxisName") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "unavailable") != null);
    // A listing the command refuses to finish lists nothing it derives.
    try std.testing.expectEqualStrings("", r.out);

    // apply reports the same failure, via its own richer walkDiag report for
    // the same file, now surfaced from the same tree_error check up front.
    const r_apply = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expect(r_apply.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r_apply.err, "path=brew") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_apply.err, "reserved axis name") != null);
}

test "apply: a structurally invalid source tree fails before scripts/pre ever runs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    // A malformed overlay tuple (an axis value the grammar rejects): the
    // walk fails validating the source tree, before any script runs.
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.gitconfig", .data = "[user]\n" });
    try tmp.dir.createDirPath(io, "repo/src/.gitconfig.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.gitconfig.d/os=.toml", .data = "[gpg]\n" });

    const rel = try std.fmt.allocPrint(a, "repo/scripts/pre/00-sentinel{s}", .{script_ext});
    const content = if (builtin.os.tag == .windows)
        "New-Item -ItemType File -Force -Path \"$env:MOX_HOME/sentinel\" | Out-Null\n"
    else
        "#!/bin/sh\ntouch \"$MOX_HOME/sentinel\"\n";
    try writeExecScript(io, tmp.dir, rel, content, try std.fs.path.join(a, &.{ root, rel }));

    const c = try cliSetup(a, io, &tmp);
    const sentinel = try c.homePath("sentinel");

    const r = try c.run(&.{ "mox", "apply" });
    // A structural tree error is a genuine failure (rc 2), not drift.
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, sentinel, .{}));
}

test "apply: a malformed overlay tuple names the offending file on stderr" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The same malformed-tuple fixture as the ordering test above: an axis
    // value the grammar rejects (empty).
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.gitconfig", .data = "[user]\n" });
    try tmp.dir.createDirPath(io, "repo/src/.gitconfig.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.gitconfig.d/os=.toml", .data = "[gpg]\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "os=.toml") != null);
}

test "apply: scripts/pre still runs before the compose walk on a healthy tree" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });

    try tmp.dir.createDirPath(io, "repo/src");

    // A pre-script writes a NEW managed source file. If pre-stage scripts run
    // before the compose walk, the walk (later in this same run) sees it and
    // applies it; if the walk ran first, this file would not exist yet.
    const rel = try std.fmt.allocPrint(a, "repo/scripts/pre/00-generate{s}", .{script_ext});
    const content = if (builtin.os.tag == .windows)
        "Set-Content -Path \"$env:MOX_REPO/src/generated\" -Value 'seeded'\n"
    else
        "#!/bin/sh\nprintf 'seeded\\n' > \"$MOX_REPO/src/generated\"\n";
    try writeExecScript(io, tmp.dir, rel, content, try std.fs.path.join(a, &.{ root, rel }));

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // Trailing newline shape is the fixture shell's business (PowerShell's
    // Set-Content writes CRLF); the point is that the pre-script's generated
    // file was composed and applied.
    const generated = try read(io, a, try c.homePath("generated"));
    try std.testing.expectEqualStrings("seeded", std.mem.trim(u8, generated, "\r\n"));
}

test "apply/doctor: a leftover data/facts-schema.toml gets one loud never-read notice, from both commands" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/data/facts-schema.toml",
        .data = "[[fact]]\nname = \"never_read\"\nprompt = \"x\"\n",
    });
    const c = try cliSetup(a, io, &tmp);

    const r_apply = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expect(std.mem.indexOf(u8, r_apply.err, "facts-schema.toml exists but is no longer read") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_apply.err, "delete it") != null);
    // Nothing consumes "never_read" anywhere else, so it names no dimension
    // and is never asked about.
    try std.testing.expect(std.mem.indexOf(u8, r_apply.err, "never_read") == null);

    const r_doctor = try c.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, r_doctor.err, "mox doctor: ") != null);
    try std.testing.expect(std.mem.indexOf(u8, r_doctor.err, "facts-schema.toml exists but is no longer read") != null);
}

test "apply: a drifted file never consumes the interview's scripted stdin" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    // A fact-free file to drift, plus a fact-bearing file whose capture falls
    // back to its own default so it composes fine before the fact is ever
    // answered.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/notes.txt", .data = "line one\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "[user]\n\teditor = <machine.editor_name | default \"vim\">\n",
    });
    const c = try cliSetup(a, io, &tmp);

    // First apply: non-interactive, materializes both live files.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // Hand-edit the drift-only file so this run's per-file loop hits drift
    // after the interview has already run.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("notes.txt"), .data = "line one\nedited\n" });

    // One piped stream: the interview reads its one line; apply never prompts
    // for drift, so nothing else is ever read from it.
    const r = try c.runWithInput(&.{ "mox", "apply" }, "emacs\n");
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "notes.txt") != null);

    const facts = try read(io, a, try c.homePath(".config/mox/facts.toml"));
    try std.testing.expect(std.mem.indexOf(u8, facts, "editor_name = \"emacs\"") != null);
    // Drift is skipped, not prompted: the live edit survives untouched.
    try std.testing.expectEqualStrings("line one\nedited\n", try read(io, a, try c.homePath("notes.txt")));
}

test "mox facts: bare output stays 'name = \"value\"' lines, byte-identical, with no dimension left to ask" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    const c = try cliSetup(a, io, &tmp);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "facts", "set", "alpha", "1" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "facts", "set", "beta", "2" })).rc);

    const r = try c.run(&.{ "mox", "facts" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("alpha = \"1\"\nbeta = \"2\"\n", r.out);
}

test "mox facts --report: bound/declined/UNBOUND states, provenance, and a conditioned dimension's asking-condition" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when profile=work\nx = 1\n# mox: end\n" ++
            "# mox: when holt_backend=gdrive\naccount = <machine.gdrive_account>\n# mox: end\n",
    });
    const c = try cliSetup(a, io, &tmp);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "facts", "set", "profile", "work" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "facts", "set", "gdrive_account", "" })).rc);

    const r = try c.run(&.{ "mox", "facts", "--report" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // Sorted by name (gdrive_account, holt_backend, profile), one line each:
    // bound with its value, declined naming its bound-empty state, and an
    // unbound dimension with no value at all.
    try std.testing.expect(std.mem.indexOf(
        u8,
        r.out,
        "gdrive_account: declined (bound empty) (1 source) -- asked when holt_backend=gdrive\n" ++
            "holt_backend: UNBOUND (1 source)\n" ++
            "profile: bound \"work\" (1 source)\n",
    ) != null);
    // Never the bare mode's machine-readable lines.
    try std.testing.expect(std.mem.indexOf(u8, r.out, "= \"") == null);
}

test "mox facts and --report: each derived fact with its value and what bound it, and the unbound ones marked" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.createDirPath(io, "brew");
    try tmp.dir.createDirPath(io, "cargo");
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const brew = try std.fs.path.join(a, &.{ root, "brew" });
    const cargo = try std.fs.path.join(a, &.{ root, "cargo" });
    const missing = try std.fs.path.join(a, &.{ root, "nowhere" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/data/facts.toml",
        .data = try std.fmt.allocPrint(a,
            \\[[facts]]
            \\name = "brew_prefix"
            \\env = "MOX_TEST_BREW_PREFIX"
            \\candidates = ['{s}', '{s}']
            \\
            \\[[facts]]
            \\name = "cargo_home"
            \\env = "MOX_TEST_CARGO_HOME"
            \\candidates = ['{s}']
            \\
            \\[[facts]]
            \\name = "go_root"
            \\env = "MOX_TEST_GOROOT"
            \\candidates = ['{s}']
            \\
        , .{ missing, brew, missing, missing }),
    });
    const c = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{.{ .name = "MOX_TEST_CARGO_HOME", .value = cargo }} });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "facts", "set", "alpha", "1" })).rc);

    // Comment lines, so the listing stays `name = "value"` lines to anything
    // that reads it as facts, and nothing copied from it into facts.toml
    // pins a value the repo derives.
    const bare = try c.run(&.{ "mox", "facts" });
    try std.testing.expectEqual(@as(u8, 0), bare.rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a,
        \\alpha = "1"
        \\# brew_prefix = "{s}" (derived: candidate "{s}")
        \\# cargo_home = "{s}" (derived: env MOX_TEST_CARGO_HOME)
        \\# go_root: unbound (derived: env MOX_TEST_GOROOT is unset or names no directory; no candidate exists: "{s}")
        \\
    , .{ brew, brew, cargo, missing }), bare.out);

    const report = try c.run(&.{ "mox", "facts", "--report" });
    try std.testing.expectEqual(@as(u8, 0), report.rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a,
        \\brew_prefix: derived "{s}" (data/facts.toml: candidate "{s}")
        \\cargo_home: derived "{s}" (data/facts.toml: env MOX_TEST_CARGO_HOME)
        \\go_root: UNBOUND (data/facts.toml: env MOX_TEST_GOROOT is unset or names no directory; no candidate exists: "{s}")
        \\
    , .{ brew, brew, cargo, missing }), report.out);

    // A facts.toml value under the same name is the one in effect, and the
    // derived line says so.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "facts", "set", "cargo_home", "/pinned" })).rc);
    const shadowed = try c.run(&.{ "mox", "facts", "--report" });
    try std.testing.expect(std.mem.indexOf(u8, shadowed.out, try std.fmt.allocPrint(
        a,
        "cargo_home: derived \"{s}\" (data/facts.toml: env MOX_TEST_CARGO_HOME) -- facts.toml's \"/pinned\" is in effect\n",
        .{cargo},
    )) != null);
    const shadowed_bare = try c.run(&.{ "mox", "facts" });
    try std.testing.expect(std.mem.indexOf(u8, shadowed_bare.out, try std.fmt.allocPrint(
        a,
        "# cargo_home = \"{s}\" (derived: env MOX_TEST_CARGO_HOME; facts.toml's value above is in effect)\n",
        .{cargo},
    )) != null);
}

test "mox facts ask: refuses on a non-terminal, both bare and named" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when signing_key\nx = 1\n# mox: end\n",
    });
    const c = try cliSetup(a, io, &tmp);

    const bare = try c.run(&.{ "mox", "facts", "ask" });
    try std.testing.expectEqual(@as(u8, 1), bare.rc);
    try std.testing.expect(std.mem.indexOf(u8, bare.err, "not a terminal") != null);

    const named = try c.run(&.{ "mox", "facts", "ask", "signing_key" });
    try std.testing.expectEqual(@as(u8, 1), named.rc);
    try std.testing.expect(std.mem.indexOf(u8, named.err, "not a terminal") != null);
}

test "mox facts ask <name>: refuses when the name is not a fact this repo's sources consume" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    const c = try cliSetup(a, io, &tmp);

    // Scripted stdin (even unconsumed) passes the interactive gate so the
    // unknown-name refusal itself is reached and tested in isolation.
    const r = try c.runWithInput(&.{ "mox", "facts", "ask", "not_a_thing" }, "\n");
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not_a_thing") != null);
}

test "mox facts ask <name>: re-interviews an already-bound fact, full provenance UX, persists the new answer" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when signing_key\nx = 1\n# mox: end\n",
    });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "facts", "set", "signing_key", "old-value" })).rc);

    const r = try c.runWithInput(&.{ "mox", "facts", "ask", "signing_key" }, "new-value\n");
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "(1 source)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "signing_key") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "signing_key = \"new-value\"\n") != null);

    const facts = try read(io, a, try c.homePath(".config/mox/facts.toml"));
    try std.testing.expect(std.mem.indexOf(u8, facts, "signing_key = \"new-value\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "old-value") == null);
}

test "mox facts ask: bare re-asks unbound and declined dimensions, never an already-bound non-empty one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.gitconfig",
        .data = "# mox: when alpha_key\nx = 1\n# mox: end\n" ++
            "# mox: when beta_key\ny = 1\n# mox: end\n",
    });
    const c = try cliSetup(a, io, &tmp);
    // alpha_key was previously declined (bound empty); beta_key is bound to a
    // real value and must stay untouched.
    try tmp.dir.createDirPath(io, "home/.config/mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.config/mox/facts.toml",
        .data = "alpha_key = \"\"\nbeta_key = \"realval\"\n",
    });

    const r = try c.runWithInput(&.{ "mox", "facts", "ask" }, "newalpha\n");
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "alpha_key") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "beta_key") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "alpha_key = \"newalpha\"\n") != null);

    const facts = try read(io, a, try c.homePath(".config/mox/facts.toml"));
    try std.testing.expect(std.mem.indexOf(u8, facts, "alpha_key = \"newalpha\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts, "beta_key = \"realval\"") != null);
}

test "apply: a resolved secret value is never persisted anywhere in the state dir" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "s3cr3t-value-DO-NOT-LEAK-9f8a7b6c";
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = secret_value ++ "\n" });

    const cwd = try std.process.currentPathAlloc(io, a);
    const secret_abs = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "secret.txt" });
    const src = try std.fmt.allocPrint(
        a,
        "export FOO=bar\n# mox: secret \"file://{s}\"\nexport BAZ=qux\n",
        .{secret_abs},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.zshrc", .data = src });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath(".zshrc");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    // The secret is inlined into the live file (intended).
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), secret_value) != null);

    // It must appear nowhere in mox's own state tree (content cache, snapshots, ...).
    const state = try std.fs.path.join(a, &.{ std.fs.path.dirname(c.repo).?, "state" });
    try std.testing.expect(!try treeContainsBytes(io, a, state, secret_value));
}

test "apply: an inline <secret:URI> value is inlined mid-line but never persisted in state" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "inline-s3cr3t-DO-NOT-LEAK-1a2b3c4d";
    try tmp.dir.createDirPath(io, "repo/src");
    // No trailing newline: a file secret is spliced verbatim, so a mid-line
    // capture must not carry a stray newline into the middle of the line.
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = secret_value });

    const cwd = try std.process.currentPathAlloc(io, a);
    const secret_abs = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "secret.txt" });
    // Mid-line capture surrounded by literal text: the whole line is `.secret`.
    const src = try std.fmt.allocPrint(
        a,
        "export FOO=bar\nexport TOKEN=<secret:file://{s}>-suffix\nexport BAZ=qux\n",
        .{secret_abs},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.zshrc", .data = src });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath(".zshrc");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    // The secret is spliced mid-line into the live file (intended).
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "TOKEN=" ++ secret_value ++ "-suffix") != null);

    // And appears nowhere in mox's own state tree (content cache, snapshots).
    const state = try std.fs.path.join(a, &.{ std.fs.path.dirname(c.repo).?, "state" });
    try std.testing.expect(!try treeContainsBytes(io, a, state, secret_value));
}

test "apply: a secret in a Cat A gitconfig directive region is inlined live but never cached" {
    // A single-layer `.gitconfig` is Cat A, but a `# mox:` directive routes it
    // through Cat B. The resolved secret must inherit `.secret` provenance so
    // its cleartext is kept out of the content cache and snapshots --
    // the Cat A route must not discard the fact that a secret was resolved.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "catA-directive-s3cr3t-DO-NOT-LEAK-7e6d5c4b";
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = secret_value });

    const cwd = try std.process.currentPathAlloc(io, a);
    const secret_abs = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "secret.txt" });
    const src = try std.fmt.allocPrint(
        a,
        "[user]\n\tname = me\n# mox: when os=darwin\n\ttoken = <secret:file://{s}>\n# mox: end\n",
        .{secret_abs},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.gitconfig", .data = src });

    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const live = try c.homePath(".gitconfig");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    // The secret is inlined into the live gitconfig (intended).
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), secret_value) != null);
    // It must appear nowhere in mox's own state tree.
    try std.testing.expect(!try treeContainsBytes(io, a, c.state, secret_value));
}

test "apply: a secret picked by a Cat B `from` region is inlined live but never cached" {
    // The standalone `from` directive arm must honour the picked fragment's
    // secret flag: a fragment carrying an inline `<secret:URI>` makes the file
    // secret-bearing, so its cleartext stays out of the cache.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "from-region-s3cr3t-DO-NOT-LEAK-2f3e4d5c";
    try tmp.dir.createDirPath(io, "repo/src/.zshrc.d/os");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = secret_value });

    const cwd = try std.process.currentPathAlloc(io, a);
    const secret_abs = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "secret.txt" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zshrc",
        .data = "export A=1\n# mox: from \"os\"\nexport TOKEN=none\n# mox: end\n",
    });
    const frag = try std.fmt.allocPrint(a, "export TOKEN=<secret:file://{s}>\n", .{secret_abs});
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.zshrc.d/os/darwin", .data = frag });

    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const live = try c.homePath(".zshrc");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "TOKEN=" ++ secret_value) != null);
    try std.testing.expect(!try treeContainsBytes(io, a, c.state, secret_value));
}

test "apply: a directiveless Cat A file resolves an inline secret and keeps it out of the cache" {
    // A pure structural `.toml` (no `# mox:` directive) must still resolve an
    // inline `<secret:URI>` AND mark itself secret-bearing so the resolved value
    // is excluded from the content cache.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "catA-inline-s3cr3t-DO-NOT-LEAK-9a8b7c6d";
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = secret_value });

    const cwd = try std.process.currentPathAlloc(io, a);
    const secret_abs = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "secret.txt" });
    const src = try std.fmt.allocPrint(a, "[github]\ntoken = \"<secret:file://{s}>\"\n", .{secret_abs});
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/config.toml", .data = src });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("config.toml");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    // The inline secret resolved (no `<SECRET:...>` placeholder left behind).
    const live_bytes = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, live_bytes, secret_value) != null);
    try std.testing.expect(std.mem.indexOf(u8, live_bytes, "<SECRET:") == null);
    try std.testing.expect(!try treeContainsBytes(io, a, c.state, secret_value));
}

test "diff: a rotated secret, marked on both provenances, prints neither resolved value" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const old_secret = "OLD-diff-s3cr3t-DO-NOT-LEAK-1111aaaa";
    const new_secret = "NEW-diff-s3cr3t-DO-NOT-LEAK-2222bbbb";
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = old_secret });

    const cwd = try std.process.currentPathAlloc(io, a);
    const secret_abs = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "secret.txt" });
    const src = try std.fmt.allocPrint(
        a,
        "export FOO=bar\nexport TOKEN=<secret:file://{s}>\nexport BAZ=qux\n",
        .{secret_abs},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.zshrc", .data = src });

    const c = try cliSetup(a, io, &tmp);

    // Apply resolves and writes the old secret, recording secret provenance.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    // Rotate the secret: the composed side now resolves a different value, so
    // the token line drifts and shows up as a diff hunk.
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = new_secret });

    const r = try c.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // Neither the old (live) nor the new (composed) resolved value may reach stdout.
    try std.testing.expect(std.mem.indexOf(u8, r.out, old_secret) == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, new_secret) == null);
    // The secret line is present as a redaction marker.
    try std.testing.expect(std.mem.indexOf(u8, r.out, mox.provenance.map.secret_redaction) != null);
}

fn linkTarget(io: Io, a: std.mem.Allocator, path: []const u8) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().readLink(io, path, &buf);
    return a.dupe(u8, buf[0..n]);
}

/// Assert a symlink at `path` points at `expected`, tolerating the `/`->`\`
/// separator rewrite Windows applies to a stored link target (same rule mox's
/// drift check uses). Falls back to a readable string diff on a real mismatch.
fn expectLinkTarget(io: Io, a: std.mem.Allocator, path: []const u8, expected: []const u8) !void {
    const actual = try linkTarget(io, a, path);
    if (mox.apply.applied.sameSymlinkTarget(expected, actual)) return;
    try std.testing.expectEqualStrings(expected, actual);
}

test "apply: a symlink-flagged source refuses a live regular file as drift, replaces with --overwrite after snapshot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A regular source file whose content is the symlink target, marked
    // `symlink = true` in `.mox/attributes.toml` (no actual symlink in src/).
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/mylink", .data = "/tmp/mox-symlink-target\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.mox/attributes.toml",
        .data =
        \\["mylink"]
        \\symlink = true
        \\
        ,
    });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("mylink");

    // A real, hand-written regular file already lives at the target path.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "hand written user data\n" });

    // First apply: this is unrecorded live content mox never wrote. It must be
    // refused as drift, NOT silently unlinked.
    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "mylink") != null);
    try std.testing.expect(!isSymlink(io, live));
    try std.testing.expectEqualStrings("hand written user data\n", try read(io, a, live));

    // With --overwrite: the original is snapshotted, then replaced by the symlink.
    const r2 = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(isSymlink(io, live));
    try expectLinkTarget(io, a, live, "/tmp/mox-symlink-target");
    const state = try std.fs.path.join(a, &.{ std.fs.path.dirname(c.repo).?, "state" });
    try std.testing.expect(try snapshotHas(io, a, state, "mylink", "hand written user data\n"));
}

test "apply: a symlink target interpolates machine captures before the link is created" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The target is composable: `<machine.home>` must expand before the symlink
    // is planted, so the link points at a concrete, machine-resolved path.
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/nvimlink", .data = "<machine.home>/real-nvim\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.mox/attributes.toml",
        .data =
        \\["nvimlink"]
        \\symlink = true
        \\
        ,
    });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("nvimlink");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(isSymlink(io, live));
    const want = try std.fmt.allocPrint(a, "{s}/real-nvim", .{c.home});
    try expectLinkTarget(io, a, live, want);
}

test "add: a live symlink is captured as a regular source file plus a symlink flag" {
    // Creating a symlink needs a POSIX-class filesystem; where mode bits are
    // absent there is no symlink to capture.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath(".config/nvim");
    if (std.fs.path.dirname(live)) |d| try Io.Dir.cwd().createDirPath(io, d);
    try Io.Dir.cwd().symLink(io, "/opt/dotfiles/nvim", live, .{});

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "add", live })).rc);

    // The source is a regular file whose content is the link target -- no
    // symlink enters the repo.
    const src = try std.fs.path.join(a, &.{ c.repo, "src", ".config", "nvim" });
    try std.testing.expect(!isSymlink(io, src));
    try std.testing.expectEqualStrings("/opt/dotfiles/nvim", try read(io, a, src));

    // ... flagged `symlink = true`, keyed by the portable home-relative key.
    var attrs = try mox.source.attributes.load(a, io, c.repo);
    try std.testing.expect(attrs.symlink(".config/nvim"));
}

test "apply: .mox-exact removes a clean managed leftover and snapshots it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/keep.txt", .data = "keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/old.txt", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/.mox-exact", .data = "" });

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    const keep_live = try c.homePath(".config/app/keep.txt");
    const old_live = try c.homePath(".config/app/old.txt");
    try std.testing.expect(exists(io, old_live));

    // Remove the source for old.txt; it is now a clean managed leftover.
    try Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ c.repo, "src/.config/app/old.txt" }));

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, old_live));
    try std.testing.expect(exists(io, keep_live));

    const state = try std.fs.path.join(a, &.{ std.fs.path.dirname(c.repo).?, "state" });
    try std.testing.expect(try snapshotHas(io, a, state, ".config/app/old.txt", "old\n"));
}

test "apply: .mox-exact refuses a foreign file without --overwrite, removes with it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/keep.txt", .data = "keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/.mox-exact", .data = "" });

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // A foreign file mox never wrote.
    const foreign = try c.homePath(".config/app/foreign.txt");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = foreign, .data = "mine\n" });

    // Refused without --overwrite: nonzero rc, file remains.
    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r1.rc != 0);
    try std.testing.expect(exists(io, foreign));
    try std.testing.expect(std.mem.indexOf(u8, r1.err, "foreign.txt") != null);

    // Removed with --overwrite, and snapshotted.
    const r2 = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(!exists(io, foreign));
    const state = try std.fs.path.join(a, &.{ std.fs.path.dirname(c.repo).?, "state" });
    try std.testing.expect(try snapshotHas(io, a, state, ".config/app/foreign.txt", "mine\n"));
}

test "apply: .mox-exact keeps managed files including a nested managed dir" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config/app/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/keep.txt", .data = "keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/sub/deep.txt", .data = "deep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/.mox-exact", .data = "" });

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    const foreign = try c.homePath(".config/app/bar.txt");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = foreign, .data = "x\n" });

    const r = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, foreign));
    try std.testing.expect(exists(io, try c.homePath(".config/app/keep.txt")));
    try std.testing.expect(exists(io, try c.homePath(".config/app/sub/deep.txt")));
}

test "apply: a path argument writes only that file, leaving another managed file untouched" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.zshrc", .data = "a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.bashrc", .data = "b\n" });

    const c = try cliSetup(a, io, &tmp);
    const zshrc_live = try c.homePath(".zshrc");
    const r = try c.run(&.{ "mox", "apply", zshrc_live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, zshrc_live));
    try std.testing.expect(!exists(io, try c.homePath(".bashrc")));
}

test "apply: an unmanaged path argument exits non-zero reporting not managed, writes nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.zshrc", .data = "a\n" });

    const c = try cliSetup(a, io, &tmp);
    const nope = try c.homePath(".nope");
    const r = try c.run(&.{ "mox", "apply", nope });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not managed") != null);
    try std.testing.expect(!exists(io, try c.homePath(".zshrc")));
}

test "apply: a scoped run skips the .mox-exact prune sweep entirely" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/keep.txt", .data = "keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/app/.mox-exact", .data = "" });

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // A foreign file mox never wrote, inside the exact-marked directory. An
    // unscoped apply would refuse (nonzero rc) without --overwrite; a scoped
    // apply naming only keep.txt must not even look at it.
    const foreign = try c.homePath(".config/app/foreign.txt");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = foreign, .data = "mine\n" });

    const keep_live = try c.homePath(".config/app/keep.txt");
    const r = try c.run(&.{ "mox", "apply", keep_live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, foreign));
}

test "run_scripts: a hung script is killed within the configured timeout" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(std.testing.io, a), ".zig-cache", "tmp", &state_tmp.sub_path, "state" });

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    // Sleeps far past the timeout; bounded by the sleep so a regression fails
    // (script exits 0) rather than hanging.
    try writeExecScript(io, tmp.dir, "scripts/00-hang.sh", "#!/bin/sh\nsleep 5\n", try std.fs.path.join(a, &.{ root, "scripts/00-hang.sh" }));
    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });

    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    var script_env = (try mox.apply.run_scripts.buildScriptEnv(a, std.testing.io, Env{ .process = std.testing.environ }, "/repo", state_dir, "/home", &.{}, true)).map;
    try script_env.put("MOX_SCRIPT_TIMEOUT_MS", "200");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, &script_env, null, &out_aw.writer, &err_aw.writer);

    try std.testing.expectEqual(@as(usize, 0), result.ran);
    try std.testing.expectEqual(@as(usize, 1), result.failed);
}

/// A stream that never moves: every look finds the same stamp.
fn silentStamp(_: ?*anyopaque, _: std.Io) ?u64 {
    return 0;
}

test "run_scripts: a script that goes quiet is named on stderr while it runs, and is not ended for it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const script = try std.fs.path.join(a, &.{ root, "scripts/00-quiet.sh" });
    try writeExecScript(io, tmp.dir, "scripts/00-quiet.sh", "#!/bin/sh\nsleep 1.5\n", script);
    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });

    mox.apply.run_scripts.stall_override = .{ .after_ms = 1000, .poll_ms = 20, .probe = .{ .stampFn = silentStamp } };
    defer mox.apply.run_scripts.stall_override = null;
    var said: std.Io.Writer.Allocating = .init(a);
    mox.apply.run_scripts.stall_out_override = &said.writer;
    defer mox.apply.run_scripts.stall_out_override = null;

    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);

    try std.testing.expectEqual(@as(usize, 1), result.ran);
    try std.testing.expect(try mox.machine.stall.isNoticeRun(a, said.written(), try std.fmt.allocPrint(a, "mox apply: {s}", .{script}), 1000, 1));
    // Through the watch's own writer: nothing of it in the stage's stderr.
    try std.testing.expectEqualStrings("", err_aw.written());
    // Nothing is left staged for a run that is no longer inside the script.
    try std.testing.expectEqualStrings("", mox.machine.job.stagedNote());
}

test "run_scripts: an unparseable MOX_SCRIPT_TIMEOUT_MS warns once and falls back to the default" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(std.testing.io, a), ".zig-cache", "tmp", &state_tmp.sub_path, "state" });

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    // A trivial no-op script, spelled for the platform's dialect (PowerShell
    // has neither a shebang nor `true`; an empty script exits 0 there).
    const noop = if (builtin.os.tag == .windows) "" else "#!/bin/sh\ntrue\n";
    const rel_a = try std.fmt.allocPrint(a, "scripts/00-a{s}", .{script_ext});
    const rel_b = try std.fmt.allocPrint(a, "scripts/01-b{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, rel_a, noop, try std.fs.path.join(a, &.{ root, rel_a }));
    try writeExecScript(io, tmp.dir, rel_b, noop, try std.fs.path.join(a, &.{ root, rel_b }));
    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });

    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    var script_env = (try mox.apply.run_scripts.buildScriptEnv(a, std.testing.io, Env{ .process = std.testing.environ }, "/repo", state_dir, "/home", &.{}, true)).map;
    try script_env.put("MOX_SCRIPT_TIMEOUT_MS", "notanumber");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, &script_env, null, &out_aw.writer, &err_aw.writer);

    try std.testing.expectEqual(@as(usize, 2), result.ran);
    const err = err_aw.written();
    const first = std.mem.indexOf(u8, err, "MOX_SCRIPT_TIMEOUT_MS=notanumber");
    try std.testing.expect(first != null);
    // Resolved once per stage, not once per script: the same (only) match.
    try std.testing.expectEqual(first, std.mem.lastIndexOf(u8, err, "MOX_SCRIPT_TIMEOUT_MS=notanumber"));
}

test "checkTimeoutMs: an unparseable override warns and falls back to the default" {
    const a = std.testing.allocator;
    var map = std.process.Environ.Map.init(a);
    defer map.deinit();
    try map.put("MOX_CHECK_TIMEOUT_MS", "notanumber");

    var err_aw: std.Io.Writer.Allocating = .init(a);
    defer err_aw.deinit();
    const got = mox.apply.run_scripts.checkTimeoutMs(&map, &err_aw.writer);
    try std.testing.expectEqual(mox.apply.run_scripts.default_check_timeout_ms, got);
    try std.testing.expect(std.mem.indexOf(u8, err_aw.written(), "MOX_CHECK_TIMEOUT_MS=notanumber") != null);
}

test "checkTimeoutMs: a well-formed override is used verbatim, no warning" {
    const a = std.testing.allocator;
    var map = std.process.Environ.Map.init(a);
    defer map.deinit();
    try map.put("MOX_CHECK_TIMEOUT_MS", "5000");

    var err_aw: std.Io.Writer.Allocating = .init(a);
    defer err_aw.deinit();
    const got = mox.apply.run_scripts.checkTimeoutMs(&map, &err_aw.writer);
    try std.testing.expectEqual(@as(i64, 5000), got);
    try std.testing.expectEqualStrings("", err_aw.written());
}

test "fact_env: buildScriptEnv's skip set matches source.fact_env.project across a mixed name corpus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(std.testing.io, a), ".zig-cache", "tmp", &state_tmp.sub_path, "state" });

    const names = [_][]const u8{
        "profile",
        "gdrive.account",
        "cloud-backend",
        "cloud_backend", // sanitizes identically to "cloud-backend" -- a deliberate collision
        "\xe6\x97\xa5\xe6\x9c\xac\xe8\xaa\x9e", // non-ASCII
    };
    var facts: [names.len]mox.apply.run_scripts.Fact = undefined;
    for (names, 0..) |n, i| facts[i] = .{ .name = n, .value = "v" };

    var parent = std.process.Environ.Map.init(a);
    const built = try mox.apply.run_scripts.buildScriptEnv(a, std.testing.io, Env{ .map = &parent }, "/repo", state_dir, "/home", &facts, true);
    const projected = try mox.source.fact_env.project(a, &names);

    for (names) |n| {
        var was_skipped = false;
        for (built.skipped) |s| {
            if (std.mem.eql(u8, s, n)) was_skipped = true;
        }
        try std.testing.expectEqual(projected.get(n) == null, was_skipped);
        if (projected.get(n)) |tok| {
            try std.testing.expectEqualStrings("v", built.map.get(tok).?);
        }
    }
}

test "run_scripts: a script sees MOX_HOME and MOX_FACT_* from the built env" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(std.testing.io, a), ".zig-cache", "tmp", &state_tmp.sub_path, "state" });

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const out_file = try std.fs.path.join(a, &.{ root, "seen" });
    const script = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(
            a,
            "Set-Content -LiteralPath '{s}' -Value \"$env:MOX_HOME|$env:MOX_FACT_PROFILE\"\n",
            .{out_file},
        )
    else
        try std.fmt.allocPrint(
            a,
            "#!/bin/sh\nprintf '%s|%s\\n' \"$MOX_HOME\" \"$MOX_FACT_PROFILE\" > \"{s}\"\n",
            .{out_file},
        );
    const env_rel = try std.fmt.allocPrint(a, "scripts/00-env{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, env_rel, script, try std.fs.path.join(a, &.{ root, env_rel }));
    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });

    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    const facts = [_]mox.apply.run_scripts.Fact{.{ .name = "profile", .value = "work" }};
    var script_env = (try mox.apply.run_scripts.buildScriptEnv(a, std.testing.io, Env{ .process = std.testing.environ }, "/repo", state_dir, "/home/tester", &facts, true)).map;

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, &script_env, null, &out_aw.writer, &err_aw.writer);
    try std.testing.expectEqual(@as(usize, 1), result.ran);

    try expectLoggedLines("/home/tester|work\n", try read(io, a, out_file));
}

test "run_scripts: a hung script is terminated at the timeout, not left to block apply" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(std.testing.io, a), ".zig-cache", "tmp", &state_tmp.sub_path, "state" });

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    // Sleeps far longer than the timeout below; bounded (30s, not forever) so a
    // broken kill fails the assertion instead of hanging CI.
    const script = if (builtin.os.tag == .windows)
        "Start-Sleep -Seconds 30\n"
    else
        "#!/bin/sh\nsleep 30\n";
    const rel = try std.fmt.allocPrint(a, "scripts/00-hang{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, rel, script, try std.fs.path.join(a, &.{ root, rel }));
    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });

    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    const facts = [_]mox.apply.run_scripts.Fact{};
    var script_env = (try mox.apply.run_scripts.buildScriptEnv(a, std.testing.io, Env{ .process = std.testing.environ }, "/repo", state_dir, "/home/tester", &facts, true)).map;
    try script_env.put("MOX_SCRIPT_TIMEOUT_MS", "500");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, &script_env, null, &out_aw.writer, &err_aw.writer);

    // The script was terminated at ~500ms, counted failed, and runStage
    // RETURNED rather than blocking for the full 30s sleep.
    try std.testing.expectEqual(@as(usize, 1), result.failed);
    try std.testing.expectEqual(@as(usize, 0), result.ran);
}

test "run_scripts: a script that stops for a terminal this run cannot give is ended, not waited on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), ".zig-cache", "tmp", &state_tmp.sub_path, "state" });

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    // Stops itself the way a `sudo` prompt in a background process group
    // does when it reads the terminal. The suite has no terminal to hand
    // over, so nothing can answer it: the wait must end it rather than sit
    // out the whole bound.
    try writeExecScript(io, tmp.dir, "scripts/00-stop.sh", "#!/bin/sh\nkill -STOP $$\n", try std.fs.path.join(a, &.{ root, "scripts/00-stop.sh" }));
    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });

    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    var script_env = (try mox.apply.run_scripts.buildScriptEnv(a, io, Env{ .process = std.testing.environ }, "/repo", state_dir, "/home", &.{}, true)).map;
    // The default bound stays in force: a regression waits it out, and this
    // assertion is what fails instead of the suite hanging.
    try script_env.put("MOX_SCRIPT_TIMEOUT_MS", "60000");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const started = Io.Clock.awake.now(io);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, &script_env, null, &out_aw.writer, &err_aw.writer);
    const elapsed_ms = started.durationTo(Io.Clock.awake.now(io)).toMilliseconds();

    try std.testing.expect(elapsed_ms < 30_000);
    try std.testing.expectEqual(@as(usize, 0), result.ran);
    try std.testing.expectEqual(@as(usize, 1), result.failed);
    try std.testing.expect(std.mem.indexOf(u8, err_aw.written(), "stopped, and this run has no terminal that could resume it") != null);
}

test "run_scripts: what a timed-out script left running is killed with it" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), ".zig-cache", "tmp", &state_tmp.sub_path, "state" });

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const pid_file = try std.fs.path.join(a, &.{ root, "pgid" });
    // The backgrounded sleep is a group member the script does not wait on:
    // only a kill addressed to the group reaches it. Both sleeps outlast the
    // bound by far, so a survivor is a real leak and not a race.
    const body = try std.fmt.allocPrint(a, "#!/bin/sh\necho $$ > {s}\nsleep 300 &\nsleep 300\n", .{pid_file});
    const script = try std.fs.path.join(a, &.{ root, "scripts/00-leaky.sh" });
    // The first run of a script at a path nothing has run before costs many
    // times every run after it, and the cost is the path's, not the content's.
    // Paid here under no bound at all, by a body that returns, so what the
    // bound below governs is only the leak the test is about: a script killed
    // before its first line ran would leave no pid to look for.
    try writeExecScript(io, tmp.dir, "scripts/00-leaky.sh", "#!/bin/sh\nexit 0\n", script);
    var warm: mox.packages.exec.Process = .{ .io = io };
    _ = try warm.runner().run(a, &.{script});

    try writeExecScript(io, tmp.dir, "scripts/00-leaky.sh", body, script);
    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });

    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    var script_env = (try mox.apply.run_scripts.buildScriptEnv(a, io, Env{ .process = std.testing.environ }, "/repo", state_dir, "/home", &.{}, true)).map;
    // A hundredth of the sleeps it interrupts.
    try script_env.put("MOX_SCRIPT_TIMEOUT_MS", "3000");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, &script_env, null, &out_aw.writer, &err_aw.writer);
    try std.testing.expectEqual(@as(usize, 1), result.failed);

    const pgid = try pidIn(a, io, pid_file);
    try std.testing.expect(groupGone(io, pgid, 30_000));
}

test "init --clone: refuses a non-empty repo dir before touching git" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Pre-populate the repo dir so the clone must refuse.
    try tmp.dir.createDirPath(io, "repo");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/existing.txt", .data = "keep me\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "init", "--clone", "https://example.invalid/does-not-matter.git" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "non-empty") != null);
    // The existing content is untouched.
    try std.testing.expectEqualStrings("keep me\n", try read(io, a, try std.fs.path.join(a, &.{ c.repo, "existing.txt" })));
}

test "status: a symlink target is classified without following the link" {
    // Real symlinks are planted and inspected; needs symlink support.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;

    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/mylink", .data = "/tmp/mox-status-target\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.mox/attributes.toml",
        .data =
        \\["mylink"]
        \\symlink = true
        \\
        ,
    });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("mylink");

    // Apply plants the link; status then reports it clean, exit 0.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const s1 = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), s1.rc);
    try std.testing.expect(std.mem.indexOf(u8, s1.out, "clean") != null);
    try std.testing.expect(std.mem.indexOf(u8, s1.out, "DRIFT") == null);

    // Repoint the link by hand: status flags a problem and exits 1. Reading
    // through the link (the bug) would perpetually mis-classify a valid link.
    std.Io.Dir.cwd().deleteFile(io, live) catch {};
    try Io.Dir.cwd().symLink(io, "/somewhere/else", live, .{});
    const s2 = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), s2.rc);
    try std.testing.expect(std.mem.indexOf(u8, s2.out, "DRIFT") != null);

    // A live DIRECTORY where a symlink is expected must NOT abort status
    // (reading through a dir-link returns error.IsDir); it reports DRIFT.
    std.Io.Dir.cwd().deleteFile(io, live) catch {};
    try Io.Dir.cwd().createDirPath(io, live);
    const s3 = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), s3.rc);
    try std.testing.expect(std.mem.indexOf(u8, s3.out, "DRIFT") != null);
}

test "status: a whole-file compose failure reports the error name and failing item" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A typo'd data source: the same shape diff reports as
    // "compose failed: DataSourceNotFound" plus the failing path.
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.zabbr", .data = "# mox: for entry in nope.toml\n" ++
        "#   abbr <entry.key>\n" ++
        "# mox: end\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "ERROR") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, ".zabbr") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "DataSourceNotFound") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "nope.toml") != null);
}

test "status: a generator compose failure reports the error name and failing item" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen.inc",
        .data = "# mox: for id in \"data/nope.toml\" into \"id-<id.slug>.inc\"\nkey=<id.slug>\n# mox: end\n",
    });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "ERROR") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "gen.inc") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "DataSourceNotFound") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "nope.toml") != null);
}

test "status: a symlink compose failure reports the error name and failing item as a regular file's does" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Each failure twice, once as a symlink source and once as a regular
    // file: a capture naming no machine field, and a `when` with no axis.
    try put(io, &tmp, "repo/src/caplink", "<machine.nosuch>/target\n");
    try put(io, &tmp, "repo/src/capfile", "<machine.nosuch>/target\n");
    try put(io, &tmp, "repo/src/whenlink", "# mox: when\n/tmp/target\n");
    try put(io, &tmp, "repo/src/whenfile", "# mox: when\n/tmp/target\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"caplink\"]\nsymlink = true\n\n[\"whenlink\"]\nsymlink = true\n");

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "  ERROR    ~/capfile (compose failed: UnknownMachineField: machine.nosuch)\n")) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "  ERROR    ~/caplink (compose failed: UnknownMachineField: machine.nosuch)\n")) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "  ERROR    ~/whenfile (compose failed: ExpectedAxisName: line 1: when)\n")) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "  ERROR    ~/whenlink (compose failed: ExpectedAxisName: line 1: when)\n")) != null);
}

// -- generator (`for ... into`) fan-out + prune (data-safety critical) --

/// A generator source at `src/.config/gen.inc` whose body is a single
/// `key=<id.slug>` line, driven by `data/ids.toml`. Rows are the given slugs.
fn writeGenFixture(io: Io, tmp: *std.testing.TmpDir, slugs: []const []const u8) !void {
    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen.inc",
        .data = "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nkey=<id.slug>\n# mox: end\n",
    });
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(std.testing.allocator);
    for (slugs) |s| {
        try body.appendSlice(std.testing.allocator, "[[ids]]\nslug = \"");
        try body.appendSlice(std.testing.allocator, s);
        try body.appendSlice(std.testing.allocator, "\"\n\n");
    }
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = body.items });
}

test "diff generator: diffs what it produces, not the generator itself" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // Freshly applied: the produced files match, so there is nothing to show
    // -- and, critically, no attempt to compose the generator as an ordinary
    // file (which rejects its own `into` clause as IntoOnNonGenerator).
    const clean = try c.run(&.{ "mox", "diff" });
    try std.testing.expect(std.mem.indexOf(u8, clean.err, "compose failed") == null);
    try std.testing.expect(std.mem.indexOf(u8, clean.err, "IntoOnNonGenerator") == null);
    try std.testing.expect(std.mem.indexOf(u8, clean.out, "gen.inc") == null);

    // Edit one produced file: diff must report THAT path, since the generator
    // has no live file of its own to compare.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath(".config/id-a.inc"), .data = "key=EDITED\n" });
    const res = try c.run(&.{ "mox", "diff" });
    try std.testing.expect(std.mem.indexOf(u8, res.err, "compose failed") == null);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "id-a.inc") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "key=EDITED") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.out, "key=a") != null);
    // The untouched sibling row is not reported.
    try std.testing.expect(std.mem.indexOf(u8, res.out, "id-b.inc") == null);
}

test "apply generator: writes one file per row; the generator's own path is not written" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("key=a\n", try read(io, a, try c.homePath(".config/id-a.inc")));
    try std.testing.expectEqualStrings("key=b\n", try read(io, a, try c.homePath(".config/id-b.inc")));
    // The generator source never materializes at its own live path.
    try std.testing.expect(!exists(io, try c.homePath(".config/gen.inc")));
}

test "apply generator: a rendered output matching an ignore rule is skipped, not written" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Two rows: "a" renders to id-a.inc (kept), "b" renders to id-b.inc, which
    // an ignore rule targets directly -- the generator must honor it same as
    // any other tracked source, not shield it from pruning via the keep-set.
    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.moxignore", .data = "id-b.inc\n" });
    const c = try cliSetup(a, io, &tmp);

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("key=a\n", try read(io, a, try c.homePath(".config/id-a.inc")));
    try std.testing.expect(!exists(io, try c.homePath(".config/id-b.inc")));
    try std.testing.expect(std.mem.indexOf(u8, r.out, "skipping") != null);
}

test "apply generator prune: dropping a row removes its file (snapshotted), others intact, unrelated file untouched" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b", "c" });
    const c = try cliSetup(a, io, &tmp);

    // An unrelated, unmanaged file in the same directory must never be touched.
    const keep = try c.homePath(".config/keep.txt");
    if (std.fs.path.dirname(keep)) |d| try Io.Dir.cwd().createDirPath(io, d);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = keep, .data = "precious\n" });

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".config/id-b.inc")));

    // Drop row b, re-apply.
    try writeGenFixture(io, &tmp, &.{ "a", "c" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // b's file is gone; a and c survive; the snapshot holds b's content.
    try std.testing.expect(!exists(io, try c.homePath(".config/id-b.inc")));
    try std.testing.expectEqualStrings("key=a\n", try read(io, a, try c.homePath(".config/id-a.inc")));
    try std.testing.expectEqualStrings("key=c\n", try read(io, a, try c.homePath(".config/id-c.inc")));
    try std.testing.expect(try snapshotHas(io, a, c.state, ".config/id-b.inc", "key=b\n"));

    // The unrelated file is exactly as it was.
    try std.testing.expectEqualStrings("precious\n", try read(io, a, keep));
}

test "apply generator prune: emptying the data source removes every generated file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".config/id-a.inc")));

    // Empty the data (present file, zero rows) -> every leaf pruned.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "ids = []\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    try std.testing.expect(!exists(io, try c.homePath(".config/id-a.inc")));
    try std.testing.expect(!exists(io, try c.homePath(".config/id-b.inc")));
    // The pruned leaves are recoverable.
    try std.testing.expect(try snapshotHas(io, a, c.state, ".config/id-a.inc", "key=a\n"));
}

test "apply generator: truncating the data source to zero bytes fails and keeps existing leaves" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".config/id-a.inc")));
    try std.testing.expect(exists(io, try c.homePath(".config/id-b.inc")));

    // Truncate the data to 0 bytes: the array is now ABSENT (a corrupt/truncated
    // source), not a present-empty `ids = []`. It must fail loudly rather than
    // silently prune every leaf, unlike the emptying-via-`[]` case above.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "" });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);

    // The existing leaves survive untouched -- the failure protected them.
    try std.testing.expectEqualStrings("key=a\n", try read(io, a, try c.homePath(".config/id-a.inc")));
    try std.testing.expectEqualStrings("key=b\n", try read(io, a, try c.homePath(".config/id-b.inc")));
    // Nothing was removed, so nothing was snapshotted.
    try std.testing.expect(!(try snapshotHas(io, a, c.state, ".config/id-a.inc", "key=a\n")));
}

test "apply generator: a for-into mixed with stray top-level content is rejected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    // A stray top-level line precedes the for-into block, so the block is not the
    // whole file. The fan-out would silently drop that content; instead it must
    // fail loudly (IntoOnNonGenerator) and produce nothing.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen.inc",
        .data = "[header]\n# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nkey=<id.slug>\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nslug = \"a\"\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "IntoOnNonGenerator") != null);
    // Nothing fanned out from the rejected generator.
    try std.testing.expect(!exists(io, try c.homePath(".config/id-a.inc")));
}

test "apply generator: mox remove --purge deletes all produced files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".config/id-a.inc")));

    const r = try c.run(&.{ "mox", "remove", "--purge", ".config/gen.inc" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try c.homePath(".config/id-a.inc")));
    try std.testing.expect(!exists(io, try c.homePath(".config/id-b.inc")));
    // The source is trashed (no longer under src).
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ c.repo, "src", ".config", "gen.inc" })));
    // Removal is recoverable.
    try std.testing.expect(try snapshotHas(io, a, c.state, ".config/id-a.inc", "key=a\n"));
}

test "apply generator: a rendered path colliding with a managed file is rejected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen.inc",
        .data = "# mox: for id in \"data/ids.toml\" into \"collide.inc\"\nkey=<id.slug>\n# mox: end\n",
    });
    // A regular managed file at the exact path the generator renders.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/collide.inc", .data = "managed\n" });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nslug = \"only\"\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "collides") != null);
    // The regular managed file keeps its own content (the collision aborts only
    // the generator, which produced nothing).
    try std.testing.expectEqualStrings("managed\n", try read(io, a, try c.homePath(".config/collide.inc")));
}

test "apply generator: into on a nested for inside the body is rejected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen.inc",
        .data = "# mox: for id in \"data/ids.toml\" into \"<id.slug>.inc\"\n" ++
            "# mox: for u in id.urls into \"nested.inc\"\n" ++
            "x=<u>\n" ++
            "# mox: end\n" ++
            "# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nslug = \"a\"\nurls = [\"u\"]\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "IntoOnNestedFor") != null);
}

test "apply generator: private-layer data shadows the committed source" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen.inc",
        .data = "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nkey=<id.slug>\n# mox: end\n",
    });
    // Committed data is empty; the private layer supplies the real rows.
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "" });
    try tmp.dir.createDirPath(io, "state/private/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "state/private/data/ids.toml", .data = "[[ids]]\nslug = \"secret\"\n" });

    const c = try cliSetup(a, io, &tmp);
    try testutil.markState(c);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("key=secret\n", try read(io, a, try c.homePath(".config/id-secret.inc")));
}

test "apply generator: a transient compose failure keeps the prior leaves, deletes nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".config/id-a.inc")));
    try std.testing.expect(exists(io, try c.homePath(".config/id-b.inc")));

    // Delete the data source: composeGenerator errors (a transient failure, as
    // if the source were momentarily unreadable). The existing leaves survive.
    try Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ c.repo, "data", "ids.toml" }));
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0); // the failure is counted, not swallowed

    try std.testing.expectEqualStrings("key=a\n", try read(io, a, try c.homePath(".config/id-a.inc")));
    try std.testing.expectEqualStrings("key=b\n", try read(io, a, try c.homePath(".config/id-b.inc")));
    // Nothing was removed, so nothing was snapshotted.
    try std.testing.expect(!(try snapshotHas(io, a, c.state, ".config/id-a.inc", "key=a\n")));
}

test "apply generator: a failed generator's leaves survive the exact-dir sweep" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    // Mark the generator's target dir exact: a leaf not in the managed set would
    // be swept as unmanaged.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/.mox-exact", .data = "" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".config/id-a.inc")));

    // Data source gone -> compose fails; the leaves must NOT be swept away.
    try Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ c.repo, "data", "ids.toml" }));
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expectEqualStrings("key=a\n", try read(io, a, try c.homePath(".config/id-a.inc")));
    try std.testing.expectEqualStrings("key=b\n", try read(io, a, try c.homePath(".config/id-b.inc")));
}

test "apply generator: a leaf moving between generators is never deleted+recreated" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    // Two generators rendering the SAME path with identical bodies, from two
    // data sources. Whichever produces the row owns the leaf that apply.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/g1.inc",
        .data = "# mox: for id in \"data/d1.toml\" into \"shared-<id.slug>.inc\"\nval=<id.slug>\n# mox: end\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/g2.inc",
        .data = "# mox: for id in \"data/d2.toml\" into \"shared-<id.slug>.inc\"\nval=<id.slug>\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/d1.toml", .data = "[[d1]]\nslug = \"x\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/d2.toml", .data = "d2 = []\n" });

    const c = try cliSetup(a, io, &tmp);
    const shared = try c.homePath(".config/shared-x.inc");

    // Run 1: g1 owns shared-x.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("val=x\n", try read(io, a, shared));

    // Run 2: move x to g2 in one apply. Run 3: move it back. Across the two
    // moves, the dropper is the earlier generator in AT LEAST one of them under
    // any fixed walk order -- the case that used to prune-then-recreate.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/d1.toml", .data = "d1 = []\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/d2.toml", .data = "[[d2]]\nslug = \"x\"\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("val=x\n", try read(io, a, shared));

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/d1.toml", .data = "[[d1]]\nslug = \"x\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/d2.toml", .data = "d2 = []\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("val=x\n", try read(io, a, shared));

    // The file was untouched throughout: no delete+recreate, so no snapshot of
    // it was ever taken.
    try std.testing.expect(!(try snapshotHas(io, a, c.state, ".config/shared-x.inc", "val=x\n")));
}

test "apply generator: mox remove --purge does not delete a leaf another generator owns" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // genB produces shared.inc through a normal apply; its produced set
    // records it.
    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/genB.inc",
        .data = "# mox: for id in \"data/db.toml\" into \"shared.inc\"\nval=<id.slug>\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/db.toml", .data = "[[db]]\nslug = \"b\"\n" });

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const shared = try c.homePath(".config/shared.inc");
    try std.testing.expectEqualStrings("val=b\n", try read(io, a, shared));

    // A second generator genA once produced shared.inc too: it is added
    // failing to compose, so it keeps the produced set its first apply
    // recorded. Removing genA must not delete shared.inc, which genB owns.
    try Io.Dir.rename(tmp.dir, "repo/src/.config/genB.inc", tmp.dir, "genB.inc.away", io);
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/genA.inc",
        .data = "# mox: for id in \"data/da.toml\" into \"shared.inc\"\nval=<id.slug>\n# mox: end\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/da.toml", .data = "[[da]]\nslug = \"b\"\n" });
    _ = try c.run(&.{ "mox", "apply", "--overwrite" });
    try Io.Dir.rename(tmp.dir, "genB.inc.away", tmp.dir, "repo/src/.config/genB.inc", io);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/da.toml", .data = "not toml [[[\n" });
    _ = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqualStrings("val=b\n", try read(io, a, shared));
    try std.testing.expect((try mox.state.dump.load(a, io, .{ .state_dir = c.state })).generator(try c.homePath(".config/genA.inc")) != null);

    const r = try c.run(&.{ "mox", "remove", "--purge", ".config/genA.inc" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // genB's leaf survives, with its content intact.
    try std.testing.expectEqualStrings("val=b\n", try read(io, a, shared));
}

test "apply generator: a leaf drifted into a symlink is pruned without dereferencing it" {
    if (!Io.File.Permissions.has_executable_bit) return; // symlink create is privileged on Windows
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // An external file holding private data; the b leaf drifts into a symlink
    // pointing at it.
    const secret = try c.homePath("external.txt");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = secret, .data = "PRIVATE-DATA\n" });
    const leaf_b = try c.homePath(".config/id-b.inc");
    try Io.Dir.cwd().deleteFile(io, leaf_b);
    try Io.Dir.cwd().symLink(io, secret, leaf_b, .{});

    // Drop row b and re-apply with --overwrite so the prune acts on the drifted leaf.
    try writeGenFixture(io, &tmp, &.{"a"});
    _ = try c.run(&.{ "mox", "apply", "--overwrite" });

    // The link's TARGET file is untouched, and its private content never reached
    // a snapshot (the link was snapshotted AS a link, never dereferenced).
    try std.testing.expectEqualStrings("PRIVATE-DATA\n", try read(io, a, secret));
    try std.testing.expect(!(try treeContainsBytes(io, a, c.state, "PRIVATE-DATA")));
}

test "apply generator: mox remove --purge forgets a leaf that is now a directory, removing nothing there" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // Leaf b is now a directory mox never wrote: never deleted, and its
    // record is forgotten once rather than refused on every run.
    const leaf_b = try c.homePath(".config/id-b.inc");
    try Io.Dir.cwd().deleteFile(io, leaf_b);
    try Io.Dir.cwd().createDirPath(io, leaf_b);

    const r = try c.run(&.{ "mox", "remove", "--purge", ".config/gen.inc" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "now a directory; its record is forgotten") != null);
    try std.testing.expect((try Io.Dir.cwd().statFile(io, leaf_b, .{})).kind == .directory);
    try std.testing.expect(!(try testutil.hasRecord(c, leaf_b, .file)));
}

/// True when some line of `out` contains both `needle_a` and `needle_b` -- used
/// to tie a status label to the path on its own row.
fn lineHasBoth(out: []const u8, needle_a: []const u8, needle_b: []const u8) bool {
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, needle_a) != null and std.mem.indexOf(u8, line, needle_b) != null) return true;
    }
    return false;
}

test "apply generator: an inline secret in a produced leaf is inlined live but never cached, and a dropped row's snapshot omits the cleartext" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "gen-leaf-s3cr3t-DO-NOT-LEAK-4d3c2b1a";
    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = secret_value });

    const cwd = try std.process.currentPathAlloc(io, a);
    const secret_abs = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "secret.txt" });
    const gen_src = try std.fmt.allocPrint(
        a,
        "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nemail=<id.slug>\ntoken=<secret:file://{s}>\n# mox: end\n",
        .{secret_abs},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/gen.inc", .data = gen_src });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nslug = \"a\"\n\n[[ids]]\nslug = \"b\"\n" });

    const c = try cliSetup(a, io, &tmp);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    // The secret is inlined into each produced leaf (intended).
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try c.homePath(".config/id-a.inc")), secret_value) != null);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try c.homePath(".config/id-b.inc")), secret_value) != null);
    // But nowhere in mox's own state tree (content cache, provenance).
    try std.testing.expect(!try treeContainsBytes(io, a, c.state, secret_value));

    // Drop row b and re-apply: b's leaf is pruned (snapshot-first). The pre-delete
    // snapshot must redact the token line, so the cleartext never lands in state.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nslug = \"a\"\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(!exists(io, try c.homePath(".config/id-b.inc")));
    // The dropped leaf IS recoverable (its non-secret line reached a snapshot)...
    try std.testing.expect(try treeContainsBytes(io, a, c.state, "email=b"));
    // ...but the secret's cleartext appears nowhere in state, snapshot included.
    try std.testing.expect(!try treeContainsBytes(io, a, c.state, secret_value));
}

test "status generator: reports clean, DRIFT, and MISSING per produced output" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // Both produced outputs are clean right after apply, and status reports each
    // one on its own line (rc 0, nothing needs attention).
    const clean = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), clean.rc);
    try std.testing.expect(lineHasBoth(clean.out, "clean", "id-a.inc"));
    try std.testing.expect(lineHasBoth(clean.out, "clean", "id-b.inc"));

    // Edit a's leaf (drift) and delete b's leaf (missing); status flags both and
    // exits nonzero.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath(".config/id-a.inc"), .data = "hand-edited\n" });
    try Io.Dir.cwd().deleteFile(io, try c.homePath(".config/id-b.inc"));

    const dirty = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), dirty.rc);
    try std.testing.expect(lineHasBoth(dirty.out, "DRIFT", "id-a.inc"));
    try std.testing.expect(lineHasBoth(dirty.out, "MISSING", "id-b.inc"));
}

test "export generator: renders every row into the export tree statelessly" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);

    const out_dir = try std.fs.path.join(a, &.{ c.root, "export" });
    // Export WITHOUT a prior apply: it must render both rows from the current
    // data alone -- no produced set, no records, no deletion.
    const r = try c.run(&.{ "mox", "export", out_dir });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    try std.testing.expectEqualStrings("key=a\n", try read(io, a, try std.fs.path.join(a, &.{ out_dir, ".config", "id-a.inc" })));
    try std.testing.expectEqualStrings("key=b\n", try read(io, a, try std.fs.path.join(a, &.{ out_dir, ".config", "id-b.inc" })));
    // The generator's own path never lands in the export tree.
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ out_dir, ".config", "gen.inc" })));

    // Stateless: export recorded no produced set and wrote nothing into HOME.
    const gen_live = try c.homePath(".config/gen.inc");
    try std.testing.expect((try testutil.dumpOf(c)).generator(gen_live) == null);
    try std.testing.expect(!exists(io, try c.homePath(".config/id-a.inc")));
}

test "doctor generator: flags a missing data source and a colliding pair, stays silent on a healthy one" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.createDirPath(io, "repo/data");
    // Healthy: present data, distinct rendered paths.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen_ok.inc",
        .data = "# mox: for id in \"data/ok.toml\" into \"ok-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ok.toml", .data = "[[ok]]\nslug = \"a\"\n\n[[ok]]\nslug = \"b\"\n" });
    // Missing data source.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen_missing.inc",
        .data = "# mox: for id in \"data/nope.toml\" into \"m-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n",
    });
    // Two rows collide on one rendered path.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen_collide.inc",
        .data = "# mox: for id in \"data/coll.toml\" into \"same.inc\"\nk=<id.slug>\n# mox: end\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/coll.toml", .data = "[[coll]]\nslug = \"a\"\n\n[[coll]]\nslug = \"b\"\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "doctor" });
    // Generator findings are advisories, and an advisory sets the exit code.
    try std.testing.expectEqual(@as(u8, 1), r.rc);

    try std.testing.expect(lineHasBoth(r.out, "gen_missing.inc", "data source missing"));
    try std.testing.expect(lineHasBoth(r.out, "gen_collide.inc", "two rows render the same path"));
    // The healthy generator is never mentioned (and, with no git tree, no
    // untracked advisory names it either).
    try std.testing.expect(std.mem.indexOf(u8, r.out, "gen_ok.inc") == null);
}

test "apply generator: a loop-level when gate off produces nothing and prunes the prior set" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A generator gated by a loop-level `when os=darwin`, plus an unrelated
    // regular managed file that must be untouched throughout.
    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen.inc",
        .data = "# mox: for id in \"data/ids.toml\" when os=darwin into \"id-<id.slug>.inc\"\nkey=<id.slug>\n# mox: end\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/keep.txt", .data = "unrelated\n" });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nslug = \"a\"\n\n[[ids]]\nslug = \"b\"\n" });

    // Run 1 on darwin: the gate passes, both leaves are produced.
    const c_on = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    try std.testing.expectEqual(@as(u8, 0), (try c_on.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c_on.homePath(".config/id-a.inc")));
    try std.testing.expect(exists(io, try c_on.homePath(".config/id-b.inc")));

    // Run 2 on linux (same tmp/state): the gate is false -> zero files, and the
    // prior set is pruned (snapshot-first), exactly like an empty source.
    const c_off = try testutil.setup(a, io, &tmp, .{ .os = "linux" });
    try std.testing.expectEqual(@as(u8, 0), (try c_off.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(!exists(io, try c_off.homePath(".config/id-a.inc")));
    try std.testing.expect(!exists(io, try c_off.homePath(".config/id-b.inc")));
    // The pruned leaves are recoverable, and the unrelated file was never swept.
    try std.testing.expect(try snapshotHas(io, a, c_off.state, ".config/id-a.inc", "key=a\n"));
    try std.testing.expectEqualStrings("unrelated\n", try read(io, a, try c_off.homePath("keep.txt")));
}

test "apply generator: a top-level for..into sharing the file with another directive is a loud error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Two top-level directives: composeGenerator declines (not a sole for..into),
    // so the normal composer runs and hits the generator loop with `into` set --
    // the IntoOnNonGenerator guard, surfaced loudly rather than silently emitting.
    try tmp.dir.createDirPath(io, "repo/src/.config");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.config/gen.inc",
        .data = "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nkey=<id.slug>\n# mox: end\n" ++
            "# mox: when os=linux\nextra\n# mox: end\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/ids.toml", .data = "[[ids]]\nslug = \"a\"\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "IntoOnNonGenerator") != null);
    // Nothing was fanned out: the generator's rows never materialized.
    try std.testing.expect(!exists(io, try c.homePath(".config/id-a.inc")));
}

test "apply generator: mox mv re-keys the generator's produced set so the old leaves are pruned, not orphaned" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".config/id-a.inc")));

    // Move the generator source into a subdirectory: its leaves now render under
    // the new dir. The old leaves must be pruned (snapshot-first) on the next
    // apply, not left orphaned under the old location.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "mv", ".config/gen.inc", ".config/sub/gen.inc" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // New leaves at the moved location.
    try std.testing.expectEqualStrings("key=a\n", try read(io, a, try c.homePath(".config/sub/id-a.inc")));
    try std.testing.expectEqualStrings("key=b\n", try read(io, a, try c.homePath(".config/sub/id-b.inc")));
    // Old leaves pruned, not orphaned, and recoverable.
    try std.testing.expect(!exists(io, try c.homePath(".config/id-a.inc")));
    try std.testing.expect(!exists(io, try c.homePath(".config/id-b.inc")));
    try std.testing.expect(try snapshotHas(io, a, c.state, ".config/id-a.inc", "key=a\n"));
}

// -- non-interactive drift: skip, collect, and report --

/// Two managed files, applied, then both edited live so both are drifted.
fn writeDriftPair(io: Io, tmp: *std.testing.TmpDir) !void {
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/a.conf", .data = "keep = source\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/b.conf", .data = "full = source\n" });
}

test "apply drift: --overwrite discards the live edit and writes the composed output" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDriftPair(io, &tmp);
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("b.conf"), .data = "damaged\n" });

    const res = try c.run(&.{ "mox", "apply", "--overwrite", try c.homePath("b.conf") });
    try std.testing.expectEqual(@as(u8, 0), res.rc);
    try std.testing.expectEqualStrings("full = source\n", try read(io, a, try c.homePath("b.conf")));
    // The source is never touched by an overwrite.
    try std.testing.expectEqualStrings("full = source\n", try read(io, a, try c.srcOf("b.conf")));
    // A second apply is clean: overwrite converges.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
}

test "apply: an unparseable MOX_SNAPSHOT_RETENTION warns and falls back to the default" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/a.conf", .data = "keep = source\n" });

    const h = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{.{ .name = "MOX_SNAPSHOT_RETENTION", .value = "notanumber" }} });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.homePath("a.conf"), .data = "damaged\n" });

    // --overwrite resolves drift by overwriting, which snapshots first and then
    // prunes -- the site where MOX_SNAPSHOT_RETENTION is read.
    const res = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), res.rc);
    try std.testing.expect(std.mem.indexOf(u8, res.err, "MOX_SNAPSHOT_RETENTION=notanumber") != null);
    try std.testing.expect(std.mem.indexOf(u8, res.err, "using default") != null);
}

test "apply drift: left untouched by default, exit 1, no prompt" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDriftPair(io, &tmp);
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("b.conf"), .data = "mine\n" });

    // Input is available but never read: apply never prompts.
    const res = try c.runWithInput(&.{ "mox", "apply" }, "o\n");
    try std.testing.expectEqual(@as(u8, 1), res.rc);
    try std.testing.expectEqualStrings("mine\n", try read(io, a, try c.homePath("b.conf")));
    try std.testing.expect(std.mem.indexOf(u8, res.out, "1 drifted") != null);
}

test "apply drift: --overwrite is scoped -- an unnamed drifted file stays untouched and still reports" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDriftPair(io, &tmp);
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("a.conf"), .data = "keep = mine\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("b.conf"), .data = "damaged\n" });

    // --overwrite named only b.conf: a scoped apply walks only the named
    // path, so it resolves cleanly without ever touching a.conf.
    const res = try c.run(&.{ "mox", "apply", "--overwrite", try c.homePath("b.conf") });
    try std.testing.expectEqual(@as(u8, 0), res.rc);
    try std.testing.expectEqualStrings("keep = mine\n", try read(io, a, try c.homePath("a.conf")));
    try std.testing.expectEqualStrings("full = source\n", try read(io, a, try c.homePath("b.conf")));

    // An unscoped apply still finds a.conf's drift untouched by the scoped run.
    const full = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), full.rc);
    try std.testing.expect(std.mem.indexOf(u8, full.out, "a.conf") != null);
}

test "apply drift: an unscoped --overwrite resolves every drifted file, exit 0" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDriftPair(io, &tmp);
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("a.conf"), .data = "keep = mine\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("b.conf"), .data = "damaged\n" });

    const res = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), res.rc);
    try std.testing.expectEqualStrings("keep = source\n", try read(io, a, try c.homePath("a.conf")));
    try std.testing.expectEqualStrings("full = source\n", try read(io, a, try c.homePath("b.conf")));
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "status" })).rc);
}

test "apply drift: non-interactive skip-and-report, --dry-run, and --overwrite" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDriftPair(io, &tmp);
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("b.conf"), .data = "mine\n" });

    // No stdin at all: skip and report, never prompt. This is what every
    // script and CI run depends on.
    const plain = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), plain.rc);
    try std.testing.expect(std.mem.indexOf(u8, plain.out, "drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, plain.out, "overwrite: whole file") != null);
    try std.testing.expectEqualStrings("mine\n", try read(io, a, try c.homePath("b.conf")));

    // --dry-run writes nothing and never prompts, even with input available.
    const dry = try c.runWithInput(&.{ "mox", "apply", "--dry-run" }, "o\n");
    try std.testing.expectEqualStrings("mine\n", try read(io, a, try c.homePath("b.conf")));
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "Dry run:") != null);

    // --overwrite overwrites everything with no prompt.
    const forced = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    try std.testing.expectEqualStrings("full = source\n", try read(io, a, try c.homePath("b.conf")));
}

test "apply drift: the report says \"Applied\" for a real run and says nothing of the sort for a dry run" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDriftPair(io, &tmp);
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("b.conf"), .data = "mine\n" });
    // One new source beside the drift, so both runs have exactly one file to
    // write and the report has drift to render its success line above.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/c.conf", .data = "fresh = source\n" });

    const dry = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 1), dry.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "1 drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "Applied ") == null);
    try std.testing.expectError(error.FileNotFound, read(io, a, try c.homePath("c.conf")));

    const real = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), real.rc);
    try std.testing.expect(std.mem.indexOf(u8, real.out, "Applied 1 file. 1 drifted, left untouched") != null);
    try std.testing.expectEqualStrings("fresh = source\n", try read(io, a, try c.homePath("c.conf")));
}

test "apply symlink: a dry run calls an existing correct link unchanged, not a write" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest; // no symlinks
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/mylink", .data = "/tmp/mox-symlink-target\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.mox/attributes.toml",
        .data =
        \\["mylink"]
        \\symlink = true
        \\
        ,
    });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("mylink");

    // Nothing there yet: the plan is a write.
    const first = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), first.rc);
    try std.testing.expect(std.mem.indexOf(u8, first.out, "would symlink") != null);
    try std.testing.expect(std.mem.indexOf(u8, first.out, "Dry run: 1 would be written, 0 would be removed, 0 unchanged") != null);
    try std.testing.expect(!isSymlink(io, live));

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try expectLinkTarget(io, a, live, "/tmp/mox-symlink-target");

    // The link now points exactly where the plan proposes, so the plan must
    // agree with `status` and call it unchanged rather than counting a write.
    const second = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), second.rc);
    try std.testing.expect(std.mem.indexOf(u8, second.out, "would symlink") == null);
    try std.testing.expect(std.mem.indexOf(u8, second.out, "unchanged") != null);
    try std.testing.expect(std.mem.indexOf(u8, second.out, "Dry run: 0 would be written, 0 would be removed, 1 unchanged") != null);
}

test "apply symlink: a dry run reports a foreign link as drift instead of proposing a write" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest; // no symlinks
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/mylink", .data = "/tmp/mox-symlink-target\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.mox/attributes.toml",
        .data =
        \\["mylink"]
        \\symlink = true
        \\
        ,
    });

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("mylink");
    try Io.Dir.cwd().symLink(io, "/tmp/somewhere-else", live, .{});

    const dry = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 1), dry.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "would symlink") == null);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "Dry run: 0 would be written, 0 would be removed, 0 unchanged, 0 skipped, 1 drifted") != null);
    try expectLinkTarget(io, a, live, "/tmp/somewhere-else");
}

test "apply symlink: a target resolved from a secret is masked on every line that prints it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest; // no symlinks
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret = "LINKSECRET77";
    const red = mox.provenance.map.secret_redaction;
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .extra_env = &.{.{ .name = "MOX_TEST_TOKEN", .value = secret }} });
    const live = try h.liveOf("lnk");

    // A file mox wrote, whose source then becomes a link to a secret.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/lnk", .data = "plain\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/lnk", .data = "/nonexistent/<secret:env:MOX_TEST_TOKEN>/x\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.mox/attributes.toml", .data = "[\"lnk\"]\nsymlink = true\n" });

    const Step = struct { argv: []const []const u8, rc: u8 = 0, line: []const u8 };
    const dry = &[_][]const u8{ "mox", "apply", "--dry-run" };
    const real = &[_][]const u8{ "mox", "apply" };
    const steps = [_]Step{
        .{ .argv = dry, .line = "  would replace the file mox wrote at ~/lnk with a symlink -> /nonexistent/" ++ red ++ "/x\n" },
        .{ .argv = real, .line = "  replaced the file mox wrote at ~/lnk with a symlink -> /nonexistent/" ++ red ++ "/x\n" },
        .{ .argv = real, .line = "  unchanged ~/lnk -> /nonexistent/" ++ red ++ "/x\n" },
    };
    for (steps) |s| {
        const r = try h.run(s.argv);
        try std.testing.expectEqual(s.rc, r.rc);
        try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, s.line)) != null);
        try std.testing.expect(std.mem.indexOf(u8, r.out, secret) == null);
        try std.testing.expect(std.mem.indexOf(u8, r.err, secret) == null);
    }
    try expectLinkTarget(io, a, live, "/nonexistent/" ++ secret ++ "/x");

    // A re-point of the link mox planted.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/lnk", .data = "/nonexistent/<secret:env:MOX_TEST_TOKEN>/y\n" });
    const repoint = [_]Step{
        .{ .argv = dry, .line = "  would symlink ~/lnk -> /nonexistent/" ++ red ++ "/y\n" },
        .{ .argv = real, .line = "  symlinked ~/lnk -> /nonexistent/" ++ red ++ "/y\n" },
    };
    for (repoint) |s| {
        const r = try h.run(s.argv);
        try std.testing.expectEqual(s.rc, r.rc);
        try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, s.line)) != null);
        try std.testing.expect(std.mem.indexOf(u8, r.out, secret) == null);
        try std.testing.expect(std.mem.indexOf(u8, r.err, secret) == null);
    }
    try expectLinkTarget(io, a, live, "/nonexistent/" ++ secret ++ "/y");

    // A directory where the link belongs, replaced by --overwrite.
    try Io.Dir.cwd().deleteFile(io, live);
    try tmp.dir.createDirPath(io, "home/lnk");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/lnk/inside.txt", .data = "kept\n" });
    const over = [_]Step{
        .{ .argv = real, .rc = 1, .line = "" },
        .{ .argv = &.{ "mox", "apply", "--overwrite" }, .line = "  symlinked ~/lnk -> /nonexistent/" ++ red ++ "/y (directory backed up)\n" },
    };
    for (over) |s| {
        const r = try h.run(s.argv);
        try std.testing.expectEqual(s.rc, r.rc);
        try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, s.line)) != null);
        try std.testing.expect(std.mem.indexOf(u8, r.out, secret) == null);
        try std.testing.expect(std.mem.indexOf(u8, r.err, secret) == null);
    }

    // A fresh write where nothing stands.
    try Io.Dir.cwd().deleteFile(io, live);
    const fresh = try h.run(real);
    try std.testing.expectEqual(@as(u8, 0), fresh.rc);
    try std.testing.expect(std.mem.indexOf(u8, fresh.out, try tilde(a, "  symlinked ~/lnk -> /nonexistent/" ++ red ++ "/y\n")) != null);
    try std.testing.expect(std.mem.indexOf(u8, fresh.out, secret) == null);
    try std.testing.expect(std.mem.indexOf(u8, fresh.err, secret) == null);
    try expectLinkTarget(io, a, live, "/nonexistent/" ++ secret ++ "/y");
}

test "apply symlink: a secret target is masked where its provenance places the secret, as diff masks it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest; // no symlinks
    const io = std.testing.io;
    const red = mox.provenance.map.secret_redaction;
    const Case = struct { value: []const u8, value2: []const u8 = "unused-second-value", source: []const u8, shown: []const u8 };
    const cases = [_]Case{
        // Blank lines before the target, and lines of the value too short
        // to be found but by their provenance, or to hide beside the text
        // around them: each such line is masked whole.
        .{ .value = "q1\nq2", .source = "\n\n/nonexistent/<secret:env:MOX_TEST_TOKEN>/x\n", .shown = red ++ "\n" ++ red },
        // A value with whitespace at an edge the target trims.
        .{ .value = "  /secret/edge77", .source = "<secret:env:MOX_TEST_TOKEN>/x\n", .shown = red ++ "/x" },
        // A value of several lines.
        .{ .value = "alpha-secret-1\nbravo-secret-2\ncharlie-secret-3", .source = "/nonexistent/<secret:env:MOX_TEST_TOKEN>/x\n", .shown = "/nonexistent/" ++ red ++ "\n" ++ red ++ "\n" ++ red ++ "/x" },
        // The value also spelled literally, on its own line and another.
        .{ .value = "LINKSECRET77", .source = "/nonexistent/<secret:env:MOX_TEST_TOKEN>/LINKSECRET77\nLINKSECRET77/x\n", .shown = "/nonexistent/" ++ red ++ "/" ++ red ++ "\n" ++ red ++ "/x" },
        // A secret wholly in the whitespace the target trims is not in it.
        .{ .value = "   ", .source = "<secret:env:MOX_TEST_TOKEN>\n/nonexistent/plain-target\n", .shown = "/nonexistent/plain-target" },
        // A value the target's trim, or its own lines, cut short, beside
        // another value found on the same line.
        .{ .value = " ab", .source = "<secret:env:MOX_TEST_TOKEN>/<secret:env:MOX_TEST_TOKEN>\n", .shown = red },
        .{ .value = "tok\n", .value2 = "dirname1", .source = "/nonexistent/<secret:env:MOX_TEST_TOKEN2>/<secret:env:MOX_TEST_TOKEN>\n", .shown = red },
        .{ .value = "  ab", .value2 = "longsecretvalue", .source = "<secret:env:MOX_TEST_TOKEN>/<secret:env:MOX_TEST_TOKEN2>\n", .shown = red },
        .{ .value = "  ab\ncd", .value2 = "longvalue9", .source = "<secret:env:MOX_TEST_TOKEN>/<secret:env:MOX_TEST_TOKEN2>\n", .shown = red ++ "\n" ++ red },
        // A short value amid literal text, on its own line and on a line
        // no secret composed.
        .{ .value = "a", .source = "/var/<secret:env:MOX_TEST_TOKEN>\n/plain/a\n", .shown = red ++ "\n" ++ red },
    };
    for (cases) |c| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .extra_env = &.{
            .{ .name = "MOX_TEST_TOKEN", .value = c.value },
            .{ .name = "MOX_TEST_TOKEN2", .value = c.value2 },
        } });
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/lnk", .data = c.source });
        try tmp.dir.createDirPath(io, "repo/.mox");
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/.mox/attributes.toml", .data = "[\"lnk\"]\nsymlink = true\n" });

        const d = try h.run(&.{ "mox", "diff" });
        try std.testing.expectEqual(@as(u8, 0), d.rc);
        const new_side = try std.mem.replaceOwned(u8, a, c.shown, "\n", "\n+");
        try std.testing.expect(std.mem.indexOf(u8, d.out, try std.mem.concat(a, u8, &.{ "\n+symlink -> ", new_side, "\n" })) != null);

        const r = try h.run(&.{ "mox", "apply" });
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(std.mem.indexOf(u8, r.out, try std.mem.concat(a, u8, &.{ try tilde(a, "  symlinked ~/lnk -> "), c.shown, "\n" })) != null);
        for ([_][]const u8{ c.value, c.value2 }) |v| {
            var it = std.mem.splitScalar(u8, v, '\n');
            while (it.next()) |l| {
                const t = std.mem.trim(u8, l, " ");
                if (t.len >= 8) try std.testing.expect(std.mem.indexOf(u8, r.out, t) == null);
            }
        }
    }
}

test "apply symlink: a value another file resolved is masked in a link target no secret composed" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest; // no symlinks
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const red = mox.provenance.map.secret_redaction;
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .extra_env = &.{.{ .name = "MOX_TEST_TOKEN", .value = "LINKSECRET77" }} });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/a.cfg", .data = "token=<secret:env:MOX_TEST_TOKEN>\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/lnk", .data = "/nonexistent/LINKSECRET77/x\n" });
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.mox/attributes.toml", .data = "[\"lnk\"]\nsymlink = true\n" });

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "  symlinked ~/lnk -> /nonexistent/" ++ red ++ "/x\n")) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "LINKSECRET77") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "LINKSECRET77") == null);
    try expectLinkTarget(io, a, try h.liveOf("lnk"), "/nonexistent/LINKSECRET77/x");
}

// Partial ownership: a file with an `own` declaration is patched per
// key-path; everything outside the declared paths belongs to the program
// that also writes the file.

fn writePartialFixture(io: Io, tmp: *std.testing.TmpDir, source: []const u8) !void {
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = source });
}

fn mtimeNs(io: Io, path: []const u8) !i96 {
    const st = try Io.Dir.cwd().statFile(io, path, .{});
    return st.mtime.nanoseconds;
}

test "apply partial: creates a missing live file and the second apply writes nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui.keymap.global\n[tui.keymap.global]\nsubmit = \"enter\"\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");

    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "created") != null);
    try std.testing.expectEqualStrings("[tui.keymap.global]\nsubmit = \"enter\"\n", try read(io, a, live));

    // Idempotent second apply: reported unchanged, file not rewritten.
    const before = try mtimeNs(io, live);
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, r2.out, "unchanged") != null);
    try std.testing.expectEqual(before, try mtimeNs(io, live));
}

test "apply partial: adopts a matching live file, then patches around the program's bytes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui.keymap.global\n[tui.keymap.global]\nsubmit = \"enter\"\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    const program_live =
        \\# program header
        \\model = "gpt"
        \\
        \\[tui.keymap.global]
        \\submit = "enter"
        \\
        \\[state]
        \\count = 42
        \\
    ;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program_live });

    // Live owned content already matches composed: adopted, zero byte change.
    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "adopted") != null);
    try std.testing.expectEqualStrings(program_live, try read(io, a, live));

    // Source changes; the owned span is replaced, every program byte kept.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/app.toml",
        .data = "# mox: own tui.keymap.global\n[tui.keymap.global]\nsubmit = \"ctrl-enter\"\n",
    });
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    const expected =
        \\# program header
        \\model = "gpt"
        \\
        \\[tui.keymap.global]
        \\submit = "ctrl-enter"
        \\
        \\[state]
        \\count = 42
        \\
    ;
    try std.testing.expectEqualStrings(expected, try read(io, a, live));
}

test "apply partial: a symlinked live path patches the target and keeps the link" {
    // Creating a symlink needs a POSIX-class filesystem.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui.keymap.global\n[tui.keymap.global]\nsubmit = \"enter\"\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    const target = try c.homePath("real-app.toml");
    const program_live =
        \\# program header
        \\model = "gpt"
        \\
        \\[tui.keymap.global]
        \\submit = "enter"
        \\
        \\[state]
        \\count = 42
        \\
    ;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = target, .data = program_live });
    try Io.Dir.cwd().symLink(io, "real-app.toml", live, .{});

    // Live owned content matches composed: adopted through the link.
    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "adopted") != null);
    try std.testing.expectEqualStrings(program_live, try read(io, a, target));

    // Source changes: the patch lands on the TARGET, the link survives, and
    // every program byte outside the owned span is kept exactly.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/app.toml",
        .data = "# mox: own tui.keymap.global\n[tui.keymap.global]\nsubmit = \"ctrl-enter\"\n",
    });
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    const expected =
        \\# program header
        \\model = "gpt"
        \\
        \\[tui.keymap.global]
        \\submit = "ctrl-enter"
        \\
        \\[state]
        \\count = 42
        \\
    ;
    const link_st = try Io.Dir.cwd().statFile(io, live, .{ .follow_symlinks = false });
    try std.testing.expect(link_st.kind == .sym_link);
    try std.testing.expectEqualStrings(expected, try read(io, a, target));

    // Idempotent: the next apply rewrites nothing.
    const before = try mtimeNs(io, target);
    const r3 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r3.rc);
    try std.testing.expect(std.mem.indexOf(u8, r3.out, "unchanged") != null);
    try std.testing.expectEqual(before, try mtimeNs(io, target));

    // status classifies through the link.
    const rs = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), rs.rc);
    try std.testing.expect(std.mem.indexOf(u8, rs.out, "clean") != null);
}

test "apply partial: a dangling symlinked live path refuses with the live untouched" {
    // Creating a symlink needs a POSIX-class filesystem.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    try Io.Dir.cwd().symLink(io, "no-such-target.toml", live, .{});

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "dangling symlink") != null);
    // The link is untouched and its target was never created.
    const st = try Io.Dir.cwd().statFile(io, live, .{ .follow_symlinks = false });
    try std.testing.expect(st.kind == .sym_link);
    var buf: [512]u8 = undefined;
    const n = try Io.Dir.cwd().readLink(io, live, &buf);
    try std.testing.expectEqualStrings("no-such-target.toml", buf[0..n]);
    try std.testing.expectError(
        error.FileNotFound,
        Io.Dir.cwd().statFile(io, try c.homePath("no-such-target.toml"), .{ .follow_symlinks = false }),
    );

    // status reports the same refusal shape, never MISSING.
    const rs = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), rs.rc);
    try std.testing.expect(std.mem.indexOf(u8, rs.out, "ERROR") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs.out, "MISSING") == null);
}

test "apply partial: first-contact drift is skipped, --overwrite reasserts the source" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui.keymap.global\n[tui.keymap.global]\nsubmit = \"enter\"\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    const drifted =
        \\theirs = 1
        \\
        \\[tui.keymap.global]
        \\submit = "escape"
        \\
    ;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = drifted });

    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "tui.keymap.global") != null);
    // Both resolutions are named once, in the guidance below the rows.
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "keep your edit:") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "mox commit") != null);
    try std.testing.expectEqualStrings(drifted, try read(io, a, live));

    const r2 = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expectEqualStrings(
        "theirs = 1\n\n[tui.keymap.global]\nsubmit = \"enter\"\n",
        try read(io, a, live),
    );

    // The record now exists, so the next apply is clean.
    const r3 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r3.rc);
    try std.testing.expect(std.mem.indexOf(u8, r3.out, "unchanged") != null);
}

test "apply partial: enforced absence removes through the record and drifts past it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own keep\n# mox: own gone\n[keep]\nk = 1\n\n[gone]\ng = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The source stops populating `gone`; live matches the record there, so
    // enforced absence removes it cleanly.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own keep\n# mox: own gone\n[keep]\nk = 1\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "[gone]") == null);

    // Re-populated: the recorded absence matches live absence, so the table
    // comes back without ceremony.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own keep\n# mox: own gone\n[keep]\nk = 1\n\n[gone]\ng = 2\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "g = 2") != null);

    // Live's `gone` content is edited; unpopulating now differs from the
    // record, so removal is drift until forced.
    const edited = try std.mem.replaceOwned(u8, a, try read(io, a, live), "g = 2", "g = 99");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = edited });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own keep\n# mox: own gone\n[keep]\nk = 1\n" });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "g = 99") != null);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "gone") == null);
}

test "apply partial: a path added to own is first contact, never a silent overwrite" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own alpha\n[alpha]\nx = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The program (or user) grows a [beta] table mox does not own yet.
    const with_beta = try std.mem.concat(a, u8, &.{ try read(io, a, live), "\n[beta]\ntheirs = true\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = with_beta });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // own grows to cover beta with DIFFERENT composed content: first contact
    // for beta alone -> drift, alpha stays record-compared.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/app.toml",
        .data = "# mox: own alpha\n# mox: own beta\n[alpha]\nx = 1\n\n[beta]\ntheirs = false\n",
    });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "beta") != null);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "theirs = true") != null);

    const forced = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "theirs = false") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "x = 1") != null);
}

test "apply partial: an ini own declaration matches sections with the dialect's case rules" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.ini", .data = "# mox: own COLORS\n[colors]\nfg = blue\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try c.homePath("app.ini")), "fg = blue") != null);
}

test "apply partial: a composed leaf outside the declaration refuses the file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\nstray = 1\n\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "stray") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "outside the declared own paths") != null);
    try std.testing.expect(!exists(io, try c.homePath("app.toml")));
}

test "apply partial: an unparseable live file refuses the patch" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "not [ = toml = [\n" });

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "does not parse") != null);
    try std.testing.expectEqualStrings("not [ = toml = [\n", try read(io, a, live));
}

test "apply partial: --dry-run reports would-create and drift without writing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");

    const dry1 = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry1.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry1.out, "would create") != null);
    try std.testing.expect(!exists(io, live));

    // Drifted owned content still reports DRIFT, and still writes nothing.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "[tui]\nk = 9\n" });
    const dry2 = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 1), dry2.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry2.out, "drifted, left untouched") != null);
    try std.testing.expectEqualStrings("[tui]\nk = 9\n", try read(io, a, live));
}

test "apply partial: a gated-off file is untouched and gains no record" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Whole-file gate in the base head, below the ownership declaration.
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n# mox: when os=linux\n[tui]\nk = 1\n" });

    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const live = try c.homePath("app.toml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "[program]\nonly = true\n" });

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "skipped") != null);
    try std.testing.expectEqualStrings("[program]\nonly = true\n", try read(io, a, live));
    try std.testing.expect(!(try testutil.anyRecord(c, .owned)));
}

test "apply partial: a directive-only base composes its owned content from overlays" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The base declares ownership and the machine gate; zero content. The
    // overlay supplies everything the owned paths hold.
    try tmp.dir.createDirPath(io, "repo/src/app.toml.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui.keymap.global\n# mox: when os=darwin\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/app.toml.d/os=darwin.toml",
        .data = "[tui.keymap.global]\nsubmit = \"enter\"\n",
    });

    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const live = try c.homePath("app.toml");

    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expectEqualStrings("[tui.keymap.global]\nsubmit = \"enter\"\n", try read(io, a, live));

    // Idempotent: the second apply writes nothing.
    const before = try mtimeNs(io, live);
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, r2.out, "unchanged") != null);
    try std.testing.expectEqual(before, try mtimeNs(io, live));

    // The program writes outside the owned path; apply preserves its bytes.
    const program = "[tui.keymap.global]\nsubmit = \"enter\"\n\n[state]\ncount = 42\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program });
    const r3 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r3.rc);
    try std.testing.expectEqualStrings(program, try read(io, a, live));
}

test "apply partial: a gated-off directive-only base leaves live and records untouched" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/app.toml.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n# mox: when os=linux\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml.d/os=linux.toml", .data = "[tui]\nk = 1\n" });

    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const live = try c.homePath("app.toml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "[program]\nonly = true\n" });

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "skipped") != null);
    try std.testing.expectEqualStrings("[program]\nonly = true\n", try read(io, a, live));
    try std.testing.expect(!(try testutil.anyRecord(c, .owned)));
}

test "apply partial: a directive-only disown base takes all content from overlays" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Strict JSON needs no base: its attributes entry declares the
    // ownership, and the overlays supply all content.
    try tmp.dir.createDirPath(io, "repo/src/settings.json.d");
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.mox/attributes.toml", .data = "[\"settings.json\"]\ndisown = [\"model\"]\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/settings.json.d/os=darwin.json",
        .data = "{ \"theme\": \"dark\" }\n",
    });

    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const live = try c.homePath("settings.json");

    // A single layer passes through as written.
    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expectEqualStrings("{ \"theme\": \"dark\" }\n", try read(io, a, live));

    // The program writes its disowned key; apply preserves it untouched.
    const program = "{ \"theme\": \"dark\", \"model\": \"opus\" }\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program });
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, r2.out, "unchanged") != null);
    try std.testing.expectEqualStrings(program, try read(io, a, live));
}

test "apply partial: a directive-only yaml base composes its owned content from overlays" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/app.yaml.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.yaml", .data = "# mox: own tui\n" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/app.yaml.d/os=darwin.yaml",
        .data = "tui:\n  submit: enter\n",
    });

    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const live = try c.homePath("app.yaml");

    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expectEqualStrings("tui:\n  submit: enter\n", try read(io, a, live));

    // The program writes outside the owned path; apply preserves its bytes.
    const program = "tui:\n  submit: enter\nstate:\n  count: 42\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program });
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expectEqualStrings(program, try read(io, a, live));
}

test "apply partial: a secret owned value is hashed in state and masked in snapshots" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "partial-s3cr3t-DO-NOT-LEAK-77aa88bb";
    try writePartialFixture(io, &tmp, "# mox: own api\n[api]\ntoken = \"<secret:env:MY_PARTIAL_SECRET>\"\n");
    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MY_PARTIAL_SECRET", .value = secret_value }},
    });
    const live = try c.homePath("app.toml");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), secret_value) != null);
    // The record is a hash: no resolved secret anywhere in state.
    try std.testing.expect((try testutil.anyRecord(c, .owned)));
    try std.testing.expect(!try treeContainsBytes(io, a, c.state, secret_value));

    // A hand edit inside the secret-bearing owned path is drift (hash
    // compare); --overwrite reasserts, and the pre-write snapshot stores the
    // edited value MASKED, never in cleartext.
    const edited = try std.mem.replaceOwned(u8, a, try read(io, a, live), secret_value, "leaked-by-hand");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = edited });
    const skip = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), skip.rc);
    try std.testing.expect(std.mem.indexOf(u8, skip.out, "drifted, left untouched") != null);
    // The whole-scope hash comparison names the owned content, never a
    // sentinel interpolated as a path name.
    try std.testing.expect(std.mem.indexOf(u8, skip.out, "owned content changed") != null);
    try std.testing.expect(std.mem.indexOf(u8, skip.out, "owned path owned content") == null);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), secret_value) != null);
    try std.testing.expect(!try treeContainsBytes(io, a, c.state, "leaked-by-hand"));
    try std.testing.expect(!try treeContainsBytes(io, a, c.state, secret_value));
}

test "apply partial: a shrunk own list on a secret record reasserts as outdated, not drift" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "shrink-s3cr3t-DO-NOT-LEAK-99cc00dd";
    try writePartialFixture(
        io,
        &tmp,
        "# mox: own api\n# mox: own b\n[api]\ntoken = \"<secret:env:MY_SHRINK_SECRET>\"\n\n[b]\nx = 1\n",
    );
    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MY_SHRINK_SECRET", .value = secret_value }},
    });
    const live = try c.homePath("app.toml");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // own shrinks to [api] (b is abandoned), the user edits b live, and the
    // composed secret scope moves on. The record's hash covers the old
    // scope: a stale record, reasserted without consent -- never drift.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/app.toml",
        .data = "# mox: own api\n[api]\ntoken = \"<secret:env:MY_SHRINK_SECRET>\"\nextra = \"new\"\n",
    });
    const edited = try std.mem.replaceOwned(u8, a, try read(io, a, live), "x = 1", "x = 999");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = edited });

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "DRIFT") == null);
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "extra = \"new\"") != null);
    // The abandoned b kept its live edit.
    try std.testing.expect(std.mem.indexOf(u8, after, "x = 999") != null);
    // The new record covers exactly the current own list.
    const rec = (try testutil.dumpOf(c)).path(live).?.owned.?;
    try std.testing.expectEqual(@as(usize, 1), rec.own_paths.len);
    try std.testing.expectEqualStrings("api", rec.own_paths[0]);
}

test "apply: an own declaration the walk rejects reports the target by name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A structured target with an own path the key grammar rejects fails
    // the whole walk: the declaration is unambiguously mox's and broken.
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own \"unterminated\n[t]\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    // A structural walk error is a genuine failure for apply (rc 2); status/
    // diff/commit/rollback below are untouched by the exit-code split.
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "app.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "dotted key path") != null);

    // own combined with disown is a named declaration error in every
    // command that walks, never a raw internal error.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own a\n# mox: disown b\n[a]\n" });
    const mixed_want = "ownership declaration: app.toml: own and disown cannot combine in one head";
    inline for (.{ "apply", "status", "diff", "commit" }) |cmd| {
        const m = try c.run(&.{ "mox", cmd });
        const want_rc: u8 = if (std.mem.eql(u8, cmd, "apply")) 2 else 1;
        try std.testing.expectEqual(want_rc, m.rc);
        try std.testing.expect(std.mem.indexOf(u8, m.err, mixed_want) != null);
    }
    // rollback warns (whole-file restores must still work) and then fails
    // on the missing snapshot.
    const rb = try c.run(&.{ "mox", "rollback", "nope" });
    try std.testing.expect(std.mem.indexOf(u8, rb.err, mixed_want) != null);

    // Overlapping declared paths are refused at the walk, naming both.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n# mox: own tui.keymap\n[tui]\n" });
    const ov = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), ov.rc);
    try std.testing.expect(std.mem.indexOf(u8, ov.err, "ownership declaration: app.toml: tui: overlaps declared path tui.keymap") != null);
    try std.testing.expect(std.mem.indexOf(u8, ov.err, "disjoint subtrees") != null);
}

test "apply: a directive-looking line in an unstructured head fails only that file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Prose that happens to spell a directive: the .md file itself errors,
    // everything else still applies, and the run exits 2 (a genuine failure).
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/notes.md", .data = "# mox: own x\nprose body\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/b.conf", .data = "v1\n" });

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "notes.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "structured") != null);
    try std.testing.expectEqualStrings("v1\n", try read(io, a, try c.homePath("b.conf")));
    try std.testing.expect(!exists(io, try c.homePath("notes.md")));

    // status reports the file as its own ERROR; diff names it on stderr.
    const s = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), s.rc);
    try std.testing.expect(std.mem.indexOf(u8, s.out, "ERROR") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.out, "notes.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.out, "b.conf") != null);
    const d = try c.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(std.mem.indexOf(u8, d.err, "notes.md") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.err, "structured") != null);
}

test "status partial: MISSING, clean, OUTDATED, DRIFT are decided on the owned subtree only" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");

    // No live file yet. Every partial line carries the ownership inventory.
    const missing = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), missing.rc);
    try std.testing.expect(lineHasBoth(missing.out, "MISSING", "app.toml  (own 1)"));

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const clean = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), clean.rc);
    try std.testing.expect(lineHasBoth(clean.out, "clean", "app.toml  (own 1)"));

    // Program noise outside the owned paths never surfaces.
    const noisy = try std.mem.concat(a, u8, &.{ try read(io, a, live), "\n[program]\nstate = 42\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = noisy });
    const still_clean = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), still_clean.rc);
    try std.testing.expect(lineHasBoth(still_clean.out, "clean", "app.toml"));

    // The source moved on while live owned still matches the record.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n[tui]\nk = 2\n" });
    const outdated = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), outdated.rc);
    try std.testing.expect(lineHasBoth(outdated.out, "OUTDATED", "app.toml"));

    // Live owned content edited past the record.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n[tui]\nk = 1\n" });
    const edited = try std.mem.replaceOwned(u8, a, try read(io, a, live), "k = 1", "k = 9");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = edited });
    const drift = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), drift.rc);
    try std.testing.expect(lineHasBoth(drift.out, "DRIFT", "app.toml"));
}

test "status partial: first contact differing from composed is DRIFT, never OUTDATED" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");

    // No record exists; live owned content differs from composed.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "[tui]\nk = 9\n" });
    const r = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(lineHasBoth(r.out, "DRIFT", "app.toml"));
    try std.testing.expect(std.mem.indexOf(u8, r.out, "OUTDATED") == null);

    // Equal to composed adopts cleanly on the next apply: clean.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "[tui]\nk = 1\n" });
    const eq = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), eq.rc);
    try std.testing.expect(lineHasBoth(eq.out, "clean", "app.toml"));
}

test "status partial: a secret record compares by hash and never prints the value" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "status-s3cr3t-DO-NOT-LEAK-11aa22bb";
    try writePartialFixture(io, &tmp, "# mox: own api\n[api]\ntoken = \"<secret:env:MY_STATUS_SECRET>\"\n");
    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MY_STATUS_SECRET", .value = secret_value }},
    });
    const live = try c.homePath("app.toml");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const clean = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), clean.rc);
    try std.testing.expect(lineHasBoth(clean.out, "clean", "app.toml"));

    // A hand edit inside the secret-bearing owned path fails the hash compare.
    const edited = try std.mem.replaceOwned(u8, a, try read(io, a, live), secret_value, "leaked-by-hand");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = edited });
    const drift = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), drift.rc);
    try std.testing.expect(lineHasBoth(drift.out, "DRIFT", "app.toml"));
    try std.testing.expect(std.mem.indexOf(u8, drift.out, secret_value) == null);
    try std.testing.expect(std.mem.indexOf(u8, drift.err, secret_value) == null);
}

test "diff partial: shows only the owned subtree; program keys never appear" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const noisy = try std.mem.concat(a, u8, &.{ try read(io, a, live), "\n[program]\nstate = 42\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = noisy });

    // The owned subtree matches; the program's bytes are not mox's to diff.
    const quiet = try c.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), quiet.rc);
    try std.testing.expectEqualStrings("", quiet.out);

    // The owned content changes: the diff is over the owned subtree as text,
    // labeled with the live path, and still free of program keys.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n[tui]\nk = 2\n" });
    const r = try c.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "app.toml (live)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "k = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "k = 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "program") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "state") == null);
}

test "diff partial: secret keys render masked on both sides" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "diff-s3cr3t-DO-NOT-LEAK-33cc44dd";
    try writePartialFixture(
        io,
        &tmp,
        "# mox: own api\n# mox: own ui\n[api]\ntoken = \"<secret:env:MY_DIFF_SECRET>\"\n\n[ui]\ncolor = \"red\"\n",
    );
    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MY_DIFF_SECRET", .value = secret_value }},
    });
    const live = try c.homePath("app.toml");

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    // Identical owned content, secret included: masked sides compare equal.
    const quiet = try c.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), quiet.rc);
    try std.testing.expectEqualStrings("", quiet.out);

    // The whole [api] section is dropped from live: the composed side shows
    // the section coming back, its body masked, the value nowhere.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "[ui]\ncolor = \"red\"\n" });
    const r = try c.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "= api") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, mox.apply.partial.secret_mask) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, secret_value) == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "token") == null);
}

test "apply partial: a CRLF live file splices and stays idempotent" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    // A live file the program wrote with CRLF line endings throughout.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "[tui]\r\nk = 0\r\n\r\n[program]\r\nstate = 42\r\n" });

    // First contact with differing owned content: reassert with --overwrite.
    const forced = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    const after = try read(io, a, live);
    // The program's CRLF bytes survive verbatim; the owned span is patched.
    try std.testing.expect(std.mem.indexOf(u8, after, "[program]\r\nstate = 42\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "k = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "k = 0") == null);

    // The mixed-EOL result reads back clean: nothing rewritten, bytes stable.
    const again = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), again.rc);
    try std.testing.expect(std.mem.indexOf(u8, again.out, "unchanged") != null);
    try std.testing.expectEqualStrings(after, try read(io, a, live));
}

test "diff partial: a change confined to secret paths prints the no-visible-difference note" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "diff-note-s3cr3t-11aa22bb";
    try writePartialFixture(io, &tmp, "# mox: own api\n[api]\ntoken = \"<secret:env:MY_NOTE_SECRET>\"\n");
    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MY_NOTE_SECRET", .value = secret_value }},
    });
    const live = try c.homePath("app.toml");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The live value rotates in place: raw owned canonicals differ, but the
    // masked sides agree -- the diff must say so instead of staying silent.
    const edited = try std.mem.replaceOwned(u8, a, try read(io, a, live), secret_value, "rotated-elsewhere");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = edited });

    const r = try c.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "app.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "(no visible difference; the owned changes are under secret paths)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, secret_value) == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "rotated-elsewhere") == null);
}

test "diff partial: a value hunk is preceded by its section header" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own alpha\n# mox: own tui\n[alpha]\na = 1\n\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // Only tui.k moves on, so the hunk alone would show a bare scalar line;
    // the render names the enclosing section above it.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own alpha\n# mox: own tui\n[alpha]\na = 1\n\n[tui]\nk = 2\n" });
    const r = try c.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, " = tui\n-  k = 1\n+  k = 2\n") != null);
}

// The `check` hook (partial files): the declared argv runs directly against
// a candidate materialized in a private temp dir; exit 0 installs the file,
// anything else -- or a timeout -- refuses it.

const check_rel = "scripts/check/hook" ++ script_ext;
const check_source = "# mox: own tui\n# mox: check \"" ++ check_rel ++ "\"\n[tui]\nk = 1\n";

fn tmpRoot(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir) ![]const u8 {
    const cwd = try std.process.currentPathAlloc(io, a);
    return std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
}

fn writeChecker(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, content: []const u8) !void {
    const root = try tmpRoot(a, io, tmp);
    const abs = try std.fs.path.join(a, &.{ root, "repo", "scripts", "check", "hook" ++ script_ext });
    try writeExecScript(io, tmp.dir, "repo/" ++ check_rel, content, abs);
}

/// A checker asserting the candidate contract -- MOX_CHECK_FILE exists under
/// MOX_CHECK_DIR with the live basename and holds the owned content -- then
/// logging the candidate path and accepting.
fn acceptingChecker(a: std.mem.Allocator, log: []const u8) ![]const u8 {
    if (builtin.os.tag == .windows) {
        return std.fmt.allocPrint(a,
            \\if (-not (Test-Path -LiteralPath $env:MOX_CHECK_FILE)) {{ exit 1 }}
            \\if ((Split-Path -Leaf $env:MOX_CHECK_FILE) -ne 'app.toml') {{ exit 1 }}
            \\if (-not (Select-String -LiteralPath $env:MOX_CHECK_FILE -Pattern 'tui' -Quiet)) {{ exit 1 }}
            \\if (-not (Test-Path -LiteralPath $env:MOX_CHECK_DIR)) {{ exit 1 }}
            \\Add-Content -LiteralPath '{s}' -Value $env:MOX_CHECK_FILE
            \\exit 0
            \\
        , .{log});
    }
    return std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\[ -f "$MOX_CHECK_FILE" ] || exit 1
        \\case "$MOX_CHECK_FILE" in
        \\"$MOX_CHECK_DIR"/app.toml) ;;
        \\*) exit 1 ;;
        \\esac
        \\grep -q tui "$MOX_CHECK_FILE" || exit 1
        \\printf '%s\n' "$MOX_CHECK_FILE" >> "{s}"
        \\exit 0
        \\
    , .{log});
}

/// Like `acceptingChecker`, but accepts any live basename: used where more
/// than one checked file shares a single checker script.
fn acceptingAnyChecker(a: std.mem.Allocator, log: []const u8) ![]const u8 {
    if (builtin.os.tag == .windows) {
        return std.fmt.allocPrint(a,
            \\if (-not (Test-Path -LiteralPath $env:MOX_CHECK_FILE)) {{ exit 1 }}
            \\if (-not (Select-String -LiteralPath $env:MOX_CHECK_FILE -Pattern 'tui' -Quiet)) {{ exit 1 }}
            \\Add-Content -LiteralPath '{s}' -Value $env:MOX_CHECK_FILE
            \\exit 0
            \\
        , .{log});
    }
    return std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\[ -f "$MOX_CHECK_FILE" ] || exit 1
        \\grep -q tui "$MOX_CHECK_FILE" || exit 1
        \\printf '%s\n' "$MOX_CHECK_FILE" >> "{s}"
        \\exit 0
        \\
    , .{log});
}

test "apply partial check: an accepting hook sees the candidate through its env and the file installs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, check_source);
    const log = try std.fs.path.join(a, &.{ try tmpRoot(a, io, &tmp), "check-log.txt" });
    try writeChecker(a, io, &tmp, try acceptingChecker(a, log));

    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("[tui]\nk = 1\n", try read(io, a, try c.homePath("app.toml")));
    // The checker ran, its env assertions all held, and it saw the candidate.
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, log), "app.toml") != null);
}

test "apply partial check: a rejecting hook refuses the file and reports its output" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, check_source);
    const reject: []const u8 = if (builtin.os.tag == .windows)
        "Write-Output 'custom-rejection-detail'\nexit 3\n"
    else
        "#!/bin/sh\necho \"custom-rejection-detail\"\nexit 3\n";
    try writeChecker(a, io, &tmp, reject);

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    // Creation path: the candidate is refused, so nothing lands live. A check
    // refusal is a genuine failure (rc 2), not drift.
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "check") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "exit 3") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "custom-rejection-detail") != null);
    try std.testing.expect(!exists(io, live));

    // Update path: existing live content is left exactly as it was.
    const program_live = "[tui]\nk = 9\n\n[program]\nstate = 1\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program_live });
    const r2 = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 2), r2.rc);
    try std.testing.expectEqualStrings(program_live, try read(io, a, live));
}

test "apply: stale check staging in state is swept before composing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/a.conf", .data = "x = 1\n" });
    const c = try cliSetup(a, io, &tmp);
    try testutil.markState(c);

    // A crashed run's leftovers: candidate cleartext and its output capture.
    const stale_dir = try std.fs.path.join(a, &.{ c.state, "check-deadbeefdeadbeef" });
    try Io.Dir.cwd().createDirPath(io, stale_dir);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(a, &.{ stale_dir, "app.toml" }),
        .data = "leaked = \"cleartext\"\n",
    });
    const stale_out = try std.mem.concat(a, u8, &.{ stale_dir, ".out" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = stale_out, .data = "old output\n" });

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(!exists(io, stale_dir));
    try std.testing.expect(!exists(io, stale_out));
}

test "apply partial check: the staging dir is private to the user" {
    if (builtin.os.tag == .windows) return; // no unix modes to observe
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, check_source);
    const log = try std.fs.path.join(a, &.{ try tmpRoot(a, io, &tmp), "mode-log.txt" });
    const checker = try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\m=$(stat -c %a "$MOX_CHECK_DIR" 2>/dev/null) || m=$(stat -f %Lp "$MOX_CHECK_DIR")
        \\printf '%s\n' "$m" >> "{s}"
        \\exit 0
        \\
    , .{log});
    try writeChecker(a, io, &tmp, checker);

    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("700", std.mem.trim(u8, try read(io, a, log), " \t\r\n"));
}

test "apply partial check: --skip-scripts runs no check and writes no check-bearing file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, check_source);
    const log = try std.fs.path.join(a, &.{ try tmpRoot(a, io, &tmp), "check-log.txt" });
    try writeChecker(a, io, &tmp, try acceptingChecker(a, log));

    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");

    // --dry-run: no check execution, no write (existing behavior).
    const dry = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "would create") != null);
    try std.testing.expect(!exists(io, live));
    try std.testing.expect(!exists(io, log));

    // --skip-scripts: the check does not run AND the file is not written.
    const skip = try c.run(&.{ "mox", "apply", "--skip-scripts" });
    try std.testing.expectEqual(@as(u8, 0), skip.rc);
    try std.testing.expect(std.mem.indexOf(u8, skip.out, "(check skipped)") != null);
    try std.testing.expect(!exists(io, live));
    try std.testing.expect(!exists(io, log));

    // A full apply validates and installs.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, live));
    try std.testing.expect(exists(io, log));
}

test "apply partial check: a hanging hook is killed within the timeout bound" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, check_source);
    const hang: []const u8 = if (builtin.os.tag == .windows)
        "Start-Sleep -Seconds 30\nexit 0\n"
    else
        "#!/bin/sh\nsleep 30\nexit 0\n";
    try writeChecker(a, io, &tmp, hang);

    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MOX_CHECK_TIMEOUT_MS", .value = "1500" }},
    });
    const started = Io.Clock.real.now(io).toSeconds();
    const r = try c.run(&.{ "mox", "apply" });
    const elapsed = Io.Clock.real.now(io).toSeconds() - started;
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "timed out") != null);
    try std.testing.expect(!exists(io, try c.homePath("app.toml")));
    // Killed by the 1500ms bound, not by the checker's 30s sleep ending.
    try std.testing.expect(elapsed < 20);
}

test "apply partial check: a hook that stops is ended, whatever the bound says" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, check_source);
    // Stops the way a checker reaching for `sudo` does: it writes to a file,
    // never the terminal, so it is never the foreground group and the read
    // stops it. A bound the user disabled leaves nothing to end it.
    try writeChecker(a, io, &tmp, "#!/bin/sh\nkill -STOP $$\n");

    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MOX_CHECK_TIMEOUT_MS", .value = "0" }},
    });
    const started = Io.Clock.real.now(io).toSeconds();
    const r = try c.run(&.{ "mox", "apply" });
    const elapsed = Io.Clock.real.now(io).toSeconds() - started;
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "no terminal that could resume it") != null);
    // The stop is answered at once, and never called a timeout: there is no
    // bound here to time out against.
    try std.testing.expect(std.mem.indexOf(u8, r.err, "timed out") == null);
    try std.testing.expect(elapsed < 30);
    try std.testing.expect(!exists(io, try c.homePath("app.toml")));
}

test "apply partial check: an unparseable MOX_CHECK_TIMEOUT_MS warns exactly once across multiple checked files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = check_source });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/app2.toml",
        .data = "# mox: own tui\n# mox: check \"" ++ check_rel ++ "\"\n[tui]\nk = 1\n",
    });
    const log = try std.fs.path.join(a, &.{ try tmpRoot(a, io, &tmp), "check-log.txt" });
    try writeChecker(a, io, &tmp, try acceptingAnyChecker(a, log));

    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MOX_CHECK_TIMEOUT_MS", .value = "notanumber" }},
    });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try c.homePath("app.toml")));
    try std.testing.expect(exists(io, try c.homePath("app2.toml")));

    // Two checked files, resolved once per apply run: the same (only) match.
    const first = std.mem.indexOf(u8, r.err, "MOX_CHECK_TIMEOUT_MS=notanumber");
    try std.testing.expect(first != null);
    try std.testing.expectEqual(first, std.mem.lastIndexOf(u8, r.err, "MOX_CHECK_TIMEOUT_MS=notanumber"));
}

test "apply partial: a refused ownership invariant recheck writes nothing and says so" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    const program_live = "# hdr\nmodel = \"gpt\"\n\n[tui]\nk = 1\n\n[state]\ncount = 1\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program_live });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The source moves on, so this apply reaches the splice and its recheck.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n[tui]\nk = 2\n" });

    const saved = mox.cli.apply_cmd.test_seam.invariant_refusal;
    mox.cli.apply_cmd.test_seam.invariant_refusal = error.OwnedContentMismatch;
    defer mox.cli.apply_cmd.test_seam.invariant_refusal = saved;

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "invariant check failed") != null);
    try std.testing.expectEqualStrings(program_live, try read(io, a, live));
}

/// An `Io` that overwrites `live_path` with `edit` the first time a file is
/// created under `trigger_dir`, and forwards everything else. The pre-write
/// snapshot is what lands there, so the edit falls in the window between
/// apply's read of the live file and its write -- the one window in which an
/// edit is both overwritten and absent from the snapshot.
const Interleaved = struct {
    var real: Io = undefined;
    var trigger_dir: []const u8 = "";
    var live_path: []const u8 = "";
    var edit: []const u8 = "";
    var fired: bool = false;

    fn createFile(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, opts: Io.Dir.CreateFileOptions) Io.File.OpenError!Io.File {
        const f = try real.vtable.dirCreateFile(userdata, dir, sub_path, opts);
        if (!fired and std.mem.indexOf(u8, sub_path, trigger_dir) != null) {
            fired = true;
            Io.Dir.cwd().writeFile(real, .{ .sub_path = live_path, .data = edit }) catch {};
        }
        return f;
    }

    fn io(vtable: *Io.VTable) Io {
        vtable.* = real.vtable.*;
        vtable.dirCreateFile = createFile;
        return .{ .userdata = real.userdata, .vtable = vtable };
    }
};

test "apply: an external edit between the read and the write is refused, keeping the edit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/notes.txt", .data = "v1\n" });
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("notes.txt");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("v1\n", try read(io, a, live));

    // The source moves on, so this apply overwrites instead of reporting
    // the file unchanged.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/notes.txt", .data = "v2\n" });

    Interleaved.real = io;
    Interleaved.trigger_dir = try mox.state.dump.displacedStore(a, c.state);
    Interleaved.live_path = live;
    Interleaved.edit = "the user's own edit\n";
    Interleaved.fired = false;
    var vtable: Io.VTable = undefined;
    const raced = try testutil.setup(a, Interleaved.io(&vtable), &tmp, .{});

    const r = try raced.run(&.{ "mox", "apply" });
    try std.testing.expect(Interleaved.fired);
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "changed underneath mox mid-apply") != null);
    // The edit stands byte for byte. The snapshot holds the pre-edit bytes,
    // so an overwrite here would have left it nowhere to come back from.
    try std.testing.expectEqualStrings("the user's own edit\n", try read(io, a, live));
}

// Rollback on partial targets: the snapshot's owned subtree is re-patched
// onto the CURRENT live file; the remainder is never whole-file clobbered.

test "rollback partial: re-patches the owned subtree and keeps the program's later writes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    const program_live = "# hdr\nmodel = \"gpt\"\n\n[tui]\nk = 1\n\n[state]\ncount = 1\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program_live });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The source moves on; the write snapshots the pre-write live file.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n[tui]\nk = 2\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "k = 2") != null);

    // The program writes AFTER the snapshot; rollback must not destroy it.
    const grown = try std.mem.concat(a, u8, &.{ try read(io, a, live), "\n[after]\nnew = true\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = grown });

    const ids = try testutil.snapshotIds(c);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    const r = try c.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "re-patched") != null);

    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "k = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "k = 2") == null);
    // The whole CURRENT remainder survives, including the post-snapshot write.
    try std.testing.expect(std.mem.indexOf(u8, after, "model = \"gpt\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "count = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "[after]\nnew = true") != null);

    // The owned record is deliberately left stale: the next apply sees the
    // restored owned content as drift, mirroring whole-file rollback.
    const drift = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), drift.rc);
    try std.testing.expect(std.mem.indexOf(u8, drift.out, "drifted, left untouched") != null);
}

var repatch_stat_fail_target: []const u8 = "";
var repatch_stat_fail_real: *const fn (?*anyopaque, Io.Dir, []const u8, Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat = undefined;

fn repatchFailingStatFile(userdata: ?*anyopaque, dir: Io.Dir, sub_path: []const u8, opts: Io.Dir.StatFileOptions) Io.Dir.StatFileError!Io.File.Stat {
    if (std.mem.eql(u8, sub_path, repatch_stat_fail_target)) return error.Unexpected;
    return repatch_stat_fail_real(userdata, dir, sub_path, opts);
}

test "rollback partial: a live-file stat failure during re-patch propagates instead of degrading the mode to 0644" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    var c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    const program_live = "# hdr\nmodel = \"gpt\"\n\n[tui]\nk = 1\n\n[state]\ncount = 1\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program_live });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n[tui]\nk = 2\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    const ids = try testutil.snapshotIds(c);
    try std.testing.expectEqual(@as(usize, 1), ids.len);

    const before = try read(io, a, live);

    // Every op but statFile on the live target forwards to the real io.
    repatch_stat_fail_target = live;
    repatch_stat_fail_real = io.vtable.dirStatFile;
    var vtable = io.vtable.*;
    vtable.dirStatFile = repatchFailingStatFile;
    c.io = .{ .userdata = io.userdata, .vtable = &vtable };

    const r = try c.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expect(r.rc != 0);
    // The live file is untouched: a refused mode capture must not clobber it.
    try std.testing.expectEqualStrings(before, try read(io, a, live));
}

test "rollback: a broken attributes file blocks neither whole-file restores nor the partial withhold" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/b.conf", .data = "v1\n" });
    const c = try cliSetup(a, io, &tmp);
    const live_b = try c.homePath("b.conf");
    const live_app = try c.homePath("app.toml");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // Both sources move on; the second apply snapshots both live files.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/b.conf", .data = "v2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n[tui]\nk = 2\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The source tree breaks: an own path the key grammar rejects fails the
    // tree walk. Partial detection comes from the owned record, so the
    // whole-file restore proceeds and the partial target is withheld, never
    // whole-file clobbered.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/bad.toml", .data = "# mox: own \"unterminated\n[t]\n" });

    const ids = try testutil.snapshotIds(c);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    const before_app = try read(io, a, live_app);
    const r = try c.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expectEqualStrings("v1\n", try read(io, a, live_b));
    try std.testing.expectEqualStrings(before_app, try read(io, a, live_app));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "warning") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "declaration is unavailable") != null);
}

test "rollback partial: a secret-masked snapshot is refused, live untouched" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const secret_value = "rollback-s3cr3t-DO-NOT-LEAK-55ee66ff";
    try writePartialFixture(io, &tmp, "# mox: own api\n[api]\ntoken = \"<secret:env:MY_ROLLBACK_SECRET>\"\n");
    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MY_ROLLBACK_SECRET", .value = secret_value }},
    });
    const live = try c.homePath("app.toml");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // A hand edit inside the owned path, then a forced reassert: the
    // pre-write snapshot stores the owned values MASKED.
    const edited = try std.mem.replaceOwned(u8, a, try read(io, a, live), secret_value, "edited-by-hand");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = edited });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply", "--overwrite" })).rc);

    const ids = try testutil.snapshotIds(c);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    const before = try read(io, a, live);
    const r = try c.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "masks a secret") != null);
    // The refusal wrote nothing: no placeholder ever lands live.
    try std.testing.expectEqualStrings(before, try read(io, a, live));
    try std.testing.expect(std.mem.indexOf(u8, before, mox.apply.partial.secret_mask) == null);
}

test "rollback partial: a refused ownership invariant recheck writes nothing and says so" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "# hdr\nmodel = \"gpt\"\n\n[tui]\nk = 1\n\n[state]\ncount = 1\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The source moves on; that write snapshots the pre-write live file.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n[tui]\nk = 2\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const before = try read(io, a, live);

    const ids = try testutil.snapshotIds(c);
    try std.testing.expectEqual(@as(usize, 1), ids.len);

    const saved = mox.cli.apply_cmd.test_seam.invariant_refusal;
    mox.cli.apply_cmd.test_seam.invariant_refusal = error.RemainderMismatch;
    defer mox.cli.apply_cmd.test_seam.invariant_refusal = saved;

    const r = try c.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "invariant check failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "re-patched") == null);
    try std.testing.expectEqualStrings(before, try read(io, a, live));
}

test "apply: un-declaring ownership drops the owned record and rollback whole-file restores" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "# mox: own tui\n[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    const program_live = "# hdr\nmodel = \"gpt\"\n\n[tui]\nk = 1\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program_live });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    try std.testing.expect(try testutil.hasRecord(c, live, .owned));

    // Ownership is un-declared: the head lines go, the source captures the
    // whole live file, and the target returns to whole-file management.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = program_live });
    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "unchanged") != null);
    try std.testing.expect(!try testutil.hasRecord(c, live, .owned));
    try std.testing.expect(try testutil.hasRecord(c, live, .file));

    // The source moves on; the write snapshots the pre-write live file.
    const v2 = "# hdr\nmodel = \"gpt\"\n\n[tui]\nk = 2\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = v2 });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings(v2, try read(io, a, live));

    // The stale owned record is gone, so rollback whole-file restores the
    // snapshot instead of withholding it as a partial target.
    const ids = try testutil.snapshotIds(c);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    const r2 = try c.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expectEqualStrings("", r2.err);
    try std.testing.expect(std.mem.indexOf(u8, r2.out, "Restored 1 file(s)") != null);
    try std.testing.expectEqualStrings(program_live, try read(io, a, live));
}

test "apply partial: declaring ownership over a whole-file target drops its whole-file records" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writePartialFixture(io, &tmp, "[tui]\nk = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("app.toml");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    const before = (try testutil.dumpOf(c)).path(live).?;
    try std.testing.expect(before.file.?.cache != null);
    try std.testing.expect(before.provenance != null);

    // The program grows the file, then ownership is declared over [tui]:
    // live owned content matches composed, so the partial apply adopts.
    const grown = "[tui]\nk = 1\n\n[state]\ncount = 42\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = grown });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/app.toml", .data = "# mox: own tui\n[tui]\nk = 1\n" });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "adopted") != null);

    // The owned record replaces the whole-file state entirely: no whole-file
    // record, content cache, or line provenance survives the transition.
    const after = (try testutil.dumpOf(c)).path(live).?;
    try std.testing.expect(after.owned != null);
    try std.testing.expect(after.file == null);
    try std.testing.expect(after.provenance == null);
}

// Disown mode: the whole file is owned EXCEPT the declared subtrees -- the
// settings.json shape, where the user manages nearly everything and the
// program writes a few keys back.

/// A strict-JSON `settings.json` disowning `disown`: strict JSON has no
/// comments, so its declaration is its `.mox/attributes.toml` entry and its
/// source is the JSON alone.
fn writeDisownFixture(io: Io, tmp: *std.testing.TmpDir, disown: []const []const u8, source: []const u8) !void {
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/settings.json", .data = source });
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(std.testing.allocator);
    try buf.appendSlice(std.testing.allocator, "[\"settings.json\"]\ndisown = [");
    for (disown, 0..) |d, i| {
        if (i != 0) try buf.appendSlice(std.testing.allocator, ", ");
        try buf.append(std.testing.allocator, '"');
        for (d) |ch| {
            if (ch == '"' or ch == '\\') try buf.append(std.testing.allocator, '\\');
            try buf.append(std.testing.allocator, ch);
        }
        try buf.append(std.testing.allocator, '"');
    }
    try buf.appendSlice(std.testing.allocator, "]\n");
    try tmp.dir.createDirPath(io, "repo/.mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.mox/attributes.toml", .data = buf.items });
}

const disown_source =
    \\{
    \\  "theme": "dark",
    \\  "editor": "nvim"
    \\}
    \\
;

test "apply disown: creates, adopts the program's key, and never drifts on its writes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDisownFixture(io, &tmp, &.{"model"}, disown_source);
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("settings.json");

    // Creation: the live file is the composed text, no mox syntax in it.
    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expectEqualStrings("{\n  \"theme\": \"dark\",\n  \"editor\": \"nvim\"\n}\n", try read(io, a, live));
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "mox:") == null);

    // The program writes its key: clean, nothing to do, no byte changes.
    const program_live = "{\n  \"theme\": \"dark\",\n  \"editor\": \"nvim\",\n  \"model\": \"test-model-4.1\"\n}\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program_live });
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, r2.out, "unchanged") != null);
    try std.testing.expectEqualStrings(program_live, try read(io, a, live));
    const s = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), s.rc);
    try std.testing.expect(std.mem.indexOf(u8, s.out, "clean") != null);

    // The source moves on: the user keys reassert, the program's key
    // survives byte-for-byte.
    try writeDisownFixture(io, &tmp, &.{"model"}, "{\n  \"theme\": \"light\",\n  \"editor\": \"nvim\"\n}\n");
    const r3 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r3.rc);
    const after = try read(io, a, live);
    try std.testing.expectEqualStrings("{\n  \"theme\": \"light\",\n  \"editor\": \"nvim\",\n  \"model\": \"test-model-4.1\"\n}\n", after);

    // A later program rewrite of its key still never drifts.
    const rewritten = try std.mem.replaceOwned(u8, a, after, "test-model-4.1", "test-model-4.5");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = rewritten });
    const r4 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r4.rc);
    try std.testing.expect(std.mem.indexOf(u8, r4.out, "unchanged") != null);
    try std.testing.expectEqualStrings(rewritten, try read(io, a, live));
}

test "apply disown: a user-key live edit drifts and --overwrite reasserts around the program's key" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDisownFixture(io, &tmp, &.{"model"}, disown_source);
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("settings.json");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = live,
        .data = "{\n  \"theme\": \"hand-edited\",\n  \"editor\": \"nvim\",\n  \"model\": \"test-model-4.1\"\n}\n",
    });
    const skip = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), skip.rc);
    try std.testing.expect(std.mem.indexOf(u8, skip.out, "drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, skip.out, "theme") != null);

    const forced = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    try std.testing.expectEqualStrings(
        "{\n  \"theme\": \"dark\",\n  \"editor\": \"nvim\",\n  \"model\": \"test-model-4.1\"\n}\n",
        try read(io, a, live),
    );
}

test "apply disown: grown and shrunk disown lists keep first-contact consent" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDisownFixture(io, &tmp, &.{"model"},
        \\{
        \\  "theme": "dark",
        \\  "survey": {"seen": 1}
        \\}
        \\
    );
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("settings.json");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The program rewrites survey; the list GROWS to disown it (and the
    // source drops it): the protected set grew, content there simply stops
    // being compared -- no drift, no consent needed.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = live,
        .data = "{\n  \"theme\": \"dark\",\n  \"survey\": {\"seen\": 99},\n  \"model\": \"m1\"\n}\n",
    });
    try writeDisownFixture(io, &tmp, &.{ "model", "survey" }, "{\n  \"theme\": \"dark\"\n}\n");
    const grown = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), grown.rc);
    try std.testing.expect(std.mem.indexOf(u8, grown.err, "DRIFT") == null);
    const after_grown = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after_grown, "\"seen\": 99") != null);
    try std.testing.expect(std.mem.indexOf(u8, after_grown, "\"model\": \"m1\"") != null);

    // The list SHRINKS: model becomes owned content the composed source
    // does not define. Its live content is first contact -- drift, never a
    // silent removal; --overwrite removes it.
    try writeDisownFixture(io, &tmp, &.{"survey"}, "{\n  \"theme\": \"dark\"\n}\n");
    const shrunk = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), shrunk.rc);
    try std.testing.expect(std.mem.indexOf(u8, shrunk.out, "drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, shrunk.out, "model") != null);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "model") != null);

    const forced = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "model") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"seen\": 99") != null);
}

test "diff disown: shows the owned complement only; the program's key never appears" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDisownFixture(io, &tmp, &.{"model"}, disown_source);
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("settings.json");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = live,
        .data = "{\n  \"theme\": \"edited\",\n  \"editor\": \"nvim\",\n  \"model\": \"private-model-x\"\n}\n",
    });

    const r = try c.run(&.{ "mox", "diff" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "\"edited\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "\"dark\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "private-model-x") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "model") == null);

    // The status line carries the disown inventory annotation.
    const s = try c.run(&.{ "mox", "status" });
    try std.testing.expect(lineHasBoth(s.out, "DRIFT", "settings.json  (disown 1)"));
}

test "rollback disown: re-patches the owned complement and keeps the program's later writes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDisownFixture(io, &tmp, &.{"model"}, disown_source);
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("settings.json");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // Program writes its key; the source moves on and reasserts (snapshot
    // taken of the pre-write live file).
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = live,
        .data = "{\n  \"theme\": \"dark\",\n  \"editor\": \"nvim\",\n  \"model\": \"m-old\"\n}\n",
    });
    try writeDisownFixture(io, &tmp, &.{"model"}, "{\n  \"theme\": \"light\",\n  \"editor\": \"nvim\"\n}\n");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The program writes again AFTER the snapshot.
    const later = try std.mem.replaceOwned(u8, a, try read(io, a, live), "m-old", "m-new");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = later });

    const ids = try testutil.snapshotIds(c);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    const r = try c.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "re-patched") != null);

    // The owned complement is back at its snapshot state; the program's
    // LATER write survives.
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"theme\": \"dark\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "m-new") != null);
}

test "apply partial: a BOM-prefixed source declares ownership and never leaks a directive" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The BOM belongs to the file: the directive after it must still be
    // recognized, and compose keeps the BOM while stripping the directive.
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/theme.ini",
        .data = "\xEF\xBB\xBF# mox: own colors\n[colors]\nfg = red\n",
    });
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("theme.ini");
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = live,
        .data = "[colors]\nfg = red\n\n[state]\ncount = 1\n",
    });

    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "adopted") != null);

    // The source moves on: the owned section reasserts, the program section
    // survives, and no directive or BOM ever reaches the live file.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/theme.ini",
        .data = "\xEF\xBB\xBF# mox: own colors\n[colors]\nfg = blue\n",
    });
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "blue") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "count = 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "mox:") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "\xEF\xBB\xBF") == null);
}

test "apply disown: a shrunk disown list on a secret record is first contact, never silent removal" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDisownFixture(io, &tmp, &.{ "model", "survey" }, "{\n  \"theme\": \"dark\",\n  \"token\": \"<secret:env:MY_DISOWN_S1>\"\n}\n");
    const c = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{
            .{ .name = "MY_DISOWN_S1", .value = "disown-s3cr3t-one" },
            .{ .name = "MY_DISOWN_S2", .value = "disown-s3cr3t-two" },
        },
    });
    const live = try c.homePath("settings.json");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The program writes both of its keys.
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = live,
        .data = "{\n  \"theme\": \"dark\",\n  \"token\": \"disown-s3cr3t-one\",\n  \"model\": \"m1\",\n  \"survey\": {\"seen\": 9}\n}\n",
    });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The disown list SHRINKS past survey while the secret rotates. The
    // program's survey content is newly owned first contact: consent is
    // required, never a silent removal under the stale hash scope.
    try writeDisownFixture(io, &tmp, &.{"model"}, "{\n  \"theme\": \"dark\",\n  \"token\": \"<secret:env:MY_DISOWN_S2>\"\n}\n");
    const skip = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), skip.rc);
    try std.testing.expect(std.mem.indexOf(u8, skip.out, "drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, skip.out, "survey") != null);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "survey") != null);

    // --overwrite removes it, keeps the still-disowned model, rotates the secret.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply", "--overwrite" })).rc);
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "survey") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"model\": \"m1\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "disown-s3cr3t-two") != null);
}

const json_mod = @import("json");

test "apply disown: a nested disowned path with an unpopulated ancestor survives the lifecycle" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The composed source never defines survey; the program creates it live
    // mid-lifecycle. Reassertion must keep the leaf at its declared path.
    try writeDisownFixture(io, &tmp, &.{"survey.state"}, "{\n  \"theme\": \"dark\"\n}\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("settings.json");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("{\n  \"theme\": \"dark\"\n}\n", try read(io, a, live));

    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = live,
        .data = "{\n  \"theme\": \"dark\",\n  \"survey\": {\n    \"state\": 1\n  }\n}\n",
    });
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, r2.out, "unchanged") != null);

    try writeDisownFixture(io, &tmp, &.{"survey.state"}, "{\n  \"theme\": \"light\"\n}\n");
    const r3 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r3.rc);
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"theme\": \"light\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"state\": 1") != null);
    // Strict JSON, and the leaf still lives at its declared path.
    const parsed = try json_mod.parse(a, after, .{});
    try std.testing.expect(parsed.object.get("survey").?.object.get("state") != null);

    // The cycle is stable: another apply writes nothing.
    const r4 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r4.rc);
    try std.testing.expect(std.mem.indexOf(u8, r4.out, "unchanged") != null);
}

test "apply disown: a composed source defining content under a disowned path refuses only that file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDisownFixture(io, &tmp, &.{"model"}, "{\n  \"theme\": \"dark\",\n  \"model\": \"x\"\n}\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/b.conf", .data = "v1\n" });
    const c = try cliSetup(a, io, &tmp);

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "defines content under disowned path model") != null);
    try std.testing.expect(!exists(io, try c.homePath("settings.json")));
    try std.testing.expectEqualStrings("v1\n", try read(io, a, try c.homePath("b.conf")));
}

test "rollback disown: a suffix run of disowned members re-patches through the snapshot splice" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDisownFixture(io, &tmp, &.{ "editor", "\"the model\"" }, "{\n  \"theme\": \"dark\"\n}\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("settings.json");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The program writes its keys as the object's suffix; the source moves
    // on and reasserts (snapshot taken of the pre-write live file).
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = live,
        .data = "{\n  \"theme\": \"dark\",\n  \"editor\": \"nvim\",\n  \"the model\": \"m-old\"\n}\n",
    });
    try writeDisownFixture(io, &tmp, &.{ "editor", "\"the model\"" }, "{\n  \"theme\": \"light\"\n}\n");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // The program writes again AFTER the snapshot.
    const later = try std.mem.replaceOwned(u8, a, try read(io, a, live), "m-old", "m-new");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = later });

    const ids = try testutil.snapshotIds(c);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    const r = try c.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "re-patched") != null);

    // The owned complement is back at its snapshot state around BOTH
    // protected members, the program's later write survives, and the result
    // is strict JSON.
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"theme\": \"dark\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "\"editor\": \"nvim\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "m-new") != null);
    _ = try json_mod.parse(a, after, .{});
}

test "apply generator sweep: deleting the generator source prunes its set and forgets the generator" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{ "a", "b" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".config/id-a.inc")));

    // Delete the SOURCE directly (git rm / editor), not via `mox remove`.
    try tmp.dir.deleteFile(io, "repo/src/.config/gen.inc");
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try c.homePath(".config/id-a.inc")));
    try std.testing.expect(!exists(io, try c.homePath(".config/id-b.inc")));

    // The generator is forgotten with it: a third apply removes nothing.
    const again = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), again.rc);
    try std.testing.expect(std.mem.indexOf(u8, again.out, "0 removed") != null);
    try std.testing.expect(std.mem.indexOf(u8, again.out, "  removed ") == null);
}

test "apply generator sweep: a source that stops being a generator prunes the old set" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeGenFixture(io, &tmp, &.{"a"});
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".config/id-a.inc")));

    // The directive line is deleted; the file is now an ordinary managed file
    // that materializes at its own path. Its old produced set must not linger.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.config/gen.inc", .data = "plain\n" });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try c.homePath(".config/id-a.inc")));
    try std.testing.expectEqualStrings("plain\n", try read(io, a, try c.homePath(".config/gen.inc")));
}

test "apply completions: stubs land at home; a dropped row prunes its stub" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.zcomp");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zcomp/completions.gen",
        .data = "# mox: completions zsh \"data/completions.toml\"\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/completions.toml", .data = "[[completions]]\nname = \"herdr\"\ncommand = \"herdr completion\"\n\n[[completions]]\nname = \"mox\"\ncommand = \"mox completion\"\nzsh_dispatch = \"_mox_complete\"\n" });
    const c = try cliSetup(a, io, &tmp);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const herdr = try read(io, a, try c.homePath(".zcomp/_herdr"));
    try std.testing.expect(std.mem.indexOf(u8, herdr, "compdef _herdr herdr\n_herdr \"$@\"\n") != null);
    try std.testing.expect(exists(io, try c.homePath(".zcomp/_mox")));
    try std.testing.expect(!exists(io, try c.homePath(".zcomp/completions.gen")));

    // Drop the mox row: its stub is pruned on the next apply.
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/completions.toml", .data = "[[completions]]\nname = \"herdr\"\ncommand = \"herdr completion\"\n" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".zcomp/_herdr")));
    try std.testing.expect(!exists(io, try c.homePath(".zcomp/_mox")));
}

test "apply generator sweep: a parse-broken generator keeps its set until fixed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.zcomp");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zcomp/completions.gen",
        .data = "# mox: completions zsh \"data/completions.toml\"\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/completions.toml", .data = "[[completions]]\nname = \"tool\"\ncommand = \"tool completion\"\n" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".zcomp/_tool")));

    // A one-character syntax slip: the file is undecided this run, so its
    // produced set must survive the orphan sweep.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zcomp/completions.gen",
        .data = "# mox: completions zsh data/completions.toml\n",
    });
    const broken = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(broken.rc != 0);
    try std.testing.expect(exists(io, try c.homePath(".zcomp/_tool")));

    // Fixing the directive regenerates without churn.
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zcomp/completions.gen",
        .data = "# mox: completions zsh \"data/completions.toml\"\n",
    });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".zcomp/_tool")));
}

test "apply generator sweep: deleting a completions source prunes its stubs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.zcomp");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zcomp/completions.gen",
        .data = "# mox: completions zsh \"data/completions.toml\"\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/completions.toml", .data = "[[completions]]\nname = \"tool\"\ncommand = \"tool completion\"\n" });
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try c.homePath(".zcomp/_tool")));

    try tmp.dir.deleteFile(io, "repo/src/.zcomp/completions.gen");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(!exists(io, try c.homePath(".zcomp/_tool")));
}

test "apply completions: stray content beside the directive is a loud error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.zcomp");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zcomp/completions.gen",
        .data = "# mox: completions zsh \"data/completions.toml\"\nstray\n",
    });
    try tmp.dir.createDirPath(io, "repo/data");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/data/completions.toml", .data = "[[completions]]\nname = \"tool\"\ncommand = \"tool completion\"\n" });
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "CompletionsOnNonGenerator") != null);
}

test "apply completions: an unknown shell names the accepted set" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src/.zcomp");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zcomp/completions.gen",
        .data = "# mox: completions tcsh \"data/completions.toml\"\n",
    });
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "UnknownShell") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "accepted shells: fish, zsh, bash, powershell") != null);
}

test "apply: a when clause on replace from is refused and the message names the two ways to gate" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zshrc",
        .data = "# mox: replace from \"profile\" when profile=work\nbody\n# mox: end\n",
    });
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "compose failed: WhenOnReplaceFrom") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "`replace from` already picks its fragment by the axes in the region's filenames, so a `when` on it would decide nothing: name the axes on the fragments instead, or gate with `replace \"<path>\" when <axis>`") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "failing item: line 1: replace from \"profile\" when profile=work") != null);
}

test "apply: a path= gate is refused as a reserved axis name, any value" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zshrc",
        .data = "# mox: when path=brew\nbad\n# mox: end\n",
    });
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "ReservedAxisName") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "reserved axis name") != null);
}

test "apply: a .d/ overlay filename naming path= is refused as a reserved axis name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.gitconfig", .data = "[user]\n" });
    try tmp.dir.createDirPath(io, "repo/src/.gitconfig.d");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.gitconfig.d/path=brew", .data = "[gpg]\n" });
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "path=brew") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "reserved axis name") != null);
}

test "apply: a bare fact-presence gate on a name that used to be a path= member composes without error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `path=` no longer exists; `brew_prefix` is now an ordinary (unbound,
    // absent any registry) fact name, gated with a plain bare-presence
    // check -- composes cleanly, the gate simply false.
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zshrc",
        .data = "# mox: when brew_prefix\nok\n# mox: end\n",
    });
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, r.err, "ReservedAxisName") == null);
    try std.testing.expectEqual(@as(u8, 0), r.rc);
}

test "run_scripts: a closed gate directory is reported, a container directory is not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });

    const on_rel = try std.fmt.allocPrint(a, "scripts/gate=on/10-run{s}", .{script_ext});
    const off_rel = try std.fmt.allocPrint(a, "scripts/gate=off/20-skip{s}", .{script_ext});
    // Not an axis tuple: a container, nobody's business, and it must stay quiet.
    const lib_rel = try std.fmt.allocPrint(a, "scripts/helpers/lib{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, on_rel, try appendingScript(a, log, "on"), try std.fs.path.join(a, &.{ root, on_rel }));
    try writeExecScript(io, tmp.dir, off_rel, try appendingScript(a, log, "off"), try std.fs.path.join(a, &.{ root, off_rel }));
    try writeExecScript(io, tmp.dir, lib_rel, try appendingScript(a, log, "lib"), try std.fs.path.join(a, &.{ root, lib_rel }));

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("gate", "on");

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);

    try std.testing.expectEqual(@as(usize, 1), result.ran);
    // A gate that closed silently is indistinguishable from a script that was
    // never there, so it is reported and counted like any other skip.
    try std.testing.expectEqual(@as(usize, 1), result.skipped);
    const out = out_aw.written();
    try std.testing.expect(std.mem.indexOf(u8, out, "gate=off") != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "helpers") == null);
}

test "run_scripts: a non-executable file in a stage says so" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no exec bit
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    // Every regular file in a stage is spawned, so a stray doc fails the run.
    try tmp.dir.createDirPath(io, "scripts");
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/README.md", .data = "# notes\n" });

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };

    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);

    try std.testing.expectEqual(@as(usize, 1), result.failed);
    try std.testing.expect(std.mem.indexOf(u8, err_aw.written(), "not executable") != null);
}

test "run_scripts: a subdirectory named like a tuple but not one is named and counted as failed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });
    const bad_rel = try std.fmt.allocPrint(a, "scripts/gate=on!/10-run{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, bad_rel, try appendingScript(a, log, "bad"), try std.fs.path.join(a, &.{ root, bad_rel }));

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("gate", "on");
    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);
    try std.testing.expectEqual(@as(usize, 0), result.ran);
    try std.testing.expectEqual(@as(usize, 0), result.skipped);
    try std.testing.expectEqual(@as(usize, 1), result.failed);
    try std.testing.expect(std.mem.indexOf(u8, err_aw.written(), "gate=on!: named like an axis tuple but not one") != null);
    try std.testing.expect(std.Io.Dir.cwd().access(io, log, .{}) == error.FileNotFound);
}

test "run_scripts: a closed gate holds executables only, like an open one" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no exec bit
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });
    const off_rel = try std.fmt.allocPrint(a, "scripts/gate=off/10-skip{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, off_rel, try appendingScript(a, log, "off"), try std.fs.path.join(a, &.{ root, off_rel }));
    try tmp.dir.writeFile(io, .{ .sub_path = "scripts/gate=off/README.md", .data = "# notes\n" });

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("gate", "on");
    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);
    try std.testing.expectEqual(@as(usize, 1), result.skipped);
    try std.testing.expectEqual(@as(usize, 1), result.failed);
    try std.testing.expect(std.mem.indexOf(u8, err_aw.written(), "README.md: not executable") != null);
    try std.testing.expect(std.mem.indexOf(u8, out_aw.written(), "README.md") == null);
}

test "run_scripts: an unreadable gate directory is a failed script, not an aborted run" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no mode bits to close it with
    if (std.c.getuid() == 0) return error.SkipZigTest; // root reads anything
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });
    const on_rel = try std.fmt.allocPrint(a, "scripts/gate=on/10-run{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, on_rel, try appendingScript(a, log, "on"), try std.fs.path.join(a, &.{ root, on_rel }));
    const gate_dir = try std.fs.path.join(a, &.{ root, "scripts", "gate=on" });
    try chmodPath(gate_dir, 0o000);
    defer chmodPath(gate_dir, 0o755) catch {};

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("gate", "on");
    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);
    try std.testing.expectEqual(@as(usize, 1), result.failed);
    try std.testing.expect(std.mem.indexOf(u8, err_aw.written(), "cannot read the gated scripts directory") != null);
}

test "run_scripts: an unreadable gate directory that is closed is reported the same way" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no mode bits to close it with
    if (std.c.getuid() == 0) return error.SkipZigTest; // root reads anything
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });
    const on_rel = try std.fmt.allocPrint(a, "scripts/gate=on/10-run{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, on_rel, try appendingScript(a, log, "on"), try std.fs.path.join(a, &.{ root, on_rel }));
    const gate_dir = try std.fs.path.join(a, &.{ root, "scripts", "gate=on" });
    try chmodPath(gate_dir, 0o000);
    defer chmodPath(gate_dir, 0o755) catch {};

    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("gate", "off");
    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);
    try std.testing.expectEqual(@as(usize, 1), result.failed);
    try std.testing.expect(std.mem.indexOf(u8, err_aw.written(), "gate=on") != null);
}

fn chmodPath(abs: []const u8, mode: u16) !void {
    var zbuf: [4096]u8 = undefined;
    @memcpy(zbuf[0..abs.len], abs);
    zbuf[abs.len] = 0;
    if (std.c.chmod(@ptrCast(&zbuf), mode) != 0) return error.ChmodFailed;
}

test "run_scripts: gate directories are run or reported in their sorted order" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const log = try std.fs.path.join(a, &.{ root, "log" });
    const run = try appendingScript(a, log, "run");
    const later = try appendingScript(a, log, "later");
    const closed_rel = try std.fmt.allocPrint(a, "scripts/gate=aaa/10-skip{s}", .{script_ext});
    const open_rel = try std.fmt.allocPrint(a, "scripts/gate=mmm/10-run{s}", .{script_ext});
    const closed2_rel = try std.fmt.allocPrint(a, "scripts/gate=zzz/10-skip{s}", .{script_ext});
    try writeExecScript(io, tmp.dir, closed_rel, run, try std.fs.path.join(a, &.{ root, closed_rel }));
    try writeExecScript(io, tmp.dir, open_rel, later, try std.fs.path.join(a, &.{ root, open_rel }));
    try writeExecScript(io, tmp.dir, closed2_rel, run, try std.fs.path.join(a, &.{ root, closed2_rel }));

    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    try bindings.put("gate", "mmm");
    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    const result = try mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, null, null, &out_aw.writer, &err_aw.writer);
    try std.testing.expectEqual(@as(usize, 1), result.ran);
    try std.testing.expectEqual(@as(usize, 2), result.skipped);

    // The report follows the directory order: aaa skipped, mmm ran, zzz skipped.
    const out = out_aw.written();
    const aaa = std.mem.indexOf(u8, out, "gate=aaa") orelse return error.TestExpectedAaa;
    const mmm = std.mem.indexOf(u8, out, "gate=mmm") orelse return error.TestExpectedMmm;
    const zzz = std.mem.indexOf(u8, out, "gate=zzz") orelse return error.TestExpectedZzz;
    try std.testing.expect(aaa < mmm and mmm < zzz);
}

// The status summary line: what the table above it adds up to, and the fact
// the exit code is decided by.

test "status: the summary line names every label the table printed, and leads with the exit code's own count" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/keep.conf", .data = "keep\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/edited.conf", .data = "mine\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/moved.conf", .data = "old\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/gated.conf", .data = "# mox: when os=darwin\nnever here\n" });
    const c = try testutil.setup(a, io, &tmp, .{ .os = "linux" });

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    // Nothing outstanding: the line still accounts for every printed row.
    const clean = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), clean.rc);
    try std.testing.expect(std.mem.indexOf(u8, clean.out, "  Nothing to do. 3 clean, 1 gated.\n") != null);

    // One of each actionable label, in table order.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("edited.conf"), .data = "hand edit\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/moved.conf", .data = "new\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/fresh.conf", .data = "fresh\n" });

    const r = try c.run(&.{ "mox", "status" });
    errdefer std.debug.print("stdout was:\n{s}\n", .{r.out});
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "  3 need attention: 1 OUTDATED, 1 DRIFT, 1 MISSING. 1 clean, 1 gated.\n") != null);

    // Under --drift the clean and gated rows were never printed, so the line
    // does not claim them.
    const d = try c.run(&.{ "mox", "status", "--drift" });
    try std.testing.expectEqual(@as(u8, 1), d.rc);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "  3 need attention: 1 OUTDATED, 1 DRIFT, 1 MISSING.\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "clean") == null);

    // Neither machine format carries it: both are parsed, not read.
    const j = try c.run(&.{ "mox", "status", "--json" });
    try std.testing.expect(std.mem.indexOf(u8, j.out, "need attention") == null);
    const p = try c.run(&.{ "mox", "status", "--porcelain" });
    try std.testing.expect(std.mem.indexOf(u8, p.out, "need attention") == null);
}

test "status: a clean --drift run says nothing at all, summary included" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeDriftPair(io, &tmp);
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    const d = try c.run(&.{ "mox", "status", "--drift" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expectEqualStrings("", d.out);
}

test "diff: a secret directive added since the last apply never prints its freshly resolved value" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const new_secret = "ADDED-diff-s3cr3t-DO-NOT-LEAK-5555eeee";
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = new_secret });
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zshrc",
        .data = "export FOO=bar\nexport TOKEN=plaintext-placeholder\nexport BAZ=qux\n",
    });

    const c = try cliSetup(a, io, &tmp);

    // Applied while the token line was plain: the live file holds cleartext
    // and the persisted provenance marks nothing secret.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    const cwd = try std.process.currentPathAlloc(io, a);
    const secret_abs = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "secret.txt" });
    const src = try std.fmt.allocPrint(
        a,
        "export FOO=bar\nexport TOKEN=<secret:file://{s}>\nexport BAZ=qux\n",
        .{secret_abs},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.zshrc", .data = src });

    // Only the composed side is secret now, so the composed-side mask alone
    // has to carry the redaction.
    const r = try c.run(&.{ "mox", "diff" });
    errdefer std.debug.print("stdout was:\n{s}\nstderr was:\n{s}\n", .{ r.out, r.err });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, new_secret) == null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, new_secret) == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, mox.provenance.map.secret_redaction) != null);
}

test "diff: a secret directive dropped since the last apply never prints the resolved value still live" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const old_secret = "DROPPED-diff-s3cr3t-DO-NOT-LEAK-6666ffff";
    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret.txt", .data = old_secret });

    const cwd = try std.process.currentPathAlloc(io, a);
    const secret_abs = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "secret.txt" });
    const src = try std.fmt.allocPrint(
        a,
        "export FOO=bar\nexport TOKEN=<secret:file://{s}>\nexport BAZ=qux\n",
        .{secret_abs},
    );
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/.zshrc", .data = src });

    const c = try cliSetup(a, io, &tmp);

    // Applied while the token line was a secret: the live file holds the
    // resolved value and the persisted provenance marks that line secret.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);

    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/src/.zshrc",
        .data = "export FOO=bar\nexport TOKEN=plaintext-placeholder\nexport BAZ=qux\n",
    });

    // Only the live side is secret now, so the live-side mask alone has to
    // carry the redaction.
    const r = try c.run(&.{ "mox", "diff" });
    errdefer std.debug.print("stdout was:\n{s}\nstderr was:\n{s}\n", .{ r.out, r.err });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, old_secret) == null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, old_secret) == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, mox.provenance.map.secret_redaction) != null);
}

/// A script that records `record` among the trigger records pending for its
/// run, as `mox trigger` does under apply, then exits `code`.
fn pendingRecordScript(a: std.mem.Allocator, record: []const u8, code: u8) ![]const u8 {
    if (builtin.os.tag == .windows) {
        return std.fmt.allocPrint(a, "Add-Content -LiteralPath $env:MOX_TRIGGER_PENDING -Value '{s}'\nexit {d}\n", .{ record, code });
    }
    return std.fmt.allocPrint(a, "#!/bin/sh\nprintf '%s\\n' '{s}' >> \"$MOX_TRIGGER_PENDING\"\nexit {d}\n", .{ record, code });
}

/// Runs the one script at `rel` (under `tmp`'s scripts dir) through runStage
/// with a real script environment whose state dir is `state_dir`.
fn runTriggerScript(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, rel: []const u8, body: []const u8, state_dir: []const u8) !mox.apply.run_scripts.Result {
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    try writeExecScript(io, tmp.dir, rel, body, try std.fs.path.join(a, &.{ root, rel }));
    const scripts_dir = try std.fs.path.join(a, &.{ root, "scripts" });
    var bindings = std.StringHashMap([]const u8).init(a);
    var bindings_r: mox.dsl.resolver.Resolver = .{ .live = &.{ .bindings = &bindings } };
    var script_env = (try mox.apply.run_scripts.buildScriptEnv(a, io, Env{ .process = std.testing.environ }, "/repo", state_dir, "/home", &.{}, false)).map;
    var out_aw: std.Io.Writer.Allocating = .init(a);
    var err_aw: std.Io.Writer.Allocating = .init(a);
    return mox.apply.run_scripts.runStage(a, io, scripts_dir, "scripts", &bindings_r, &script_env, null, &out_aw.writer, &err_aw.writer);
}

fn readOrEmpty(io: Io, a: std.mem.Allocator, path: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => e,
    };
}

test "run_scripts: a script's trigger records count once it exits 0" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), ".zig-cache", "tmp", &state_tmp.sub_path });

    const rel = try std.fmt.allocPrint(a, "scripts/00-setup{s}", .{script_ext});
    const result = try runTriggerScript(a, io, &tmp, rel, try pendingRecordScript(a, "seen:setup=", 0), state_dir);
    try std.testing.expectEqual(@as(usize, 1), result.ran);

    const state_text = try readOrEmpty(io, a, try std.fs.path.join(a, &.{ state_dir, "triggers.txt" }));
    try std.testing.expect(std.mem.indexOf(u8, state_text, "seen:setup=") != null);
    try std.testing.expectEqualStrings("", try readOrEmpty(io, a, try std.fs.path.join(a, &.{ state_dir, "triggers.pending" })));
}

test "run_scripts: a failed script's trigger records are dropped, so the next apply runs it again" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), ".zig-cache", "tmp", &state_tmp.sub_path });
    try Io.Dir.cwd().createDirPath(io, state_dir);
    const state_path = try std.fs.path.join(a, &.{ state_dir, "triggers.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = state_path, .data = "seen:earlier=\n" });

    const rel = try std.fmt.allocPrint(a, "scripts/00-setup{s}", .{script_ext});
    const result = try runTriggerScript(a, io, &tmp, rel, try pendingRecordScript(a, "seen:setup=", 1), state_dir);
    try std.testing.expectEqual(@as(usize, 1), result.failed);

    try std.testing.expectEqualStrings("seen:earlier=\n", try readOrEmpty(io, a, state_path));
    try std.testing.expectEqualStrings("", try readOrEmpty(io, a, try std.fs.path.join(a, &.{ state_dir, "triggers.pending" })));
    var s = try mox.trigger.state.State.loadOrEmpty(a, io, state_path);
    try std.testing.expect(try s.checkSeenVersion(a, "setup"));
}

test "run_scripts: pending trigger records a crashed run left behind are cleared before a script runs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var state_tmp = std.testing.tmpDir(.{});
    defer state_tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state_dir = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), ".zig-cache", "tmp", &state_tmp.sub_path });
    try Io.Dir.cwd().createDirPath(io, state_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ state_dir, "triggers.pending" }), .data = "seen:stale=\n" });

    const noop = if (builtin.os.tag == .windows) "" else "#!/bin/sh\ntrue\n";
    const rel = try std.fmt.allocPrint(a, "scripts/00-noop{s}", .{script_ext});
    const result = try runTriggerScript(a, io, &tmp, rel, noop, state_dir);
    try std.testing.expectEqual(@as(usize, 1), result.ran);

    try std.testing.expect(std.mem.indexOf(u8, try readOrEmpty(io, a, try std.fs.path.join(a, &.{ state_dir, "triggers.txt" })), "stale") == null);
    try std.testing.expectEqualStrings("", try readOrEmpty(io, a, try std.fs.path.join(a, &.{ state_dir, "triggers.pending" })));
}

test "trigger: under apply's pending path a check writes the pending records, by hand the state file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const plain = try cliSetup(a, io, &tmp);
    const pending = try std.fs.path.join(a, &.{ plain.state, "triggers.pending" });
    const state_path = try std.fs.path.join(a, &.{ plain.state, "triggers.txt" });
    const under_apply = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{.{ .name = "MOX_TRIGGER_PENDING", .value = pending }} });

    const r1 = try under_apply.run(&.{ "mox", "trigger", "seen-version", "k" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    const r2 = try under_apply.run(&.{ "mox", "trigger", "seen-version", "k" });
    try std.testing.expectEqual(@as(u8, 1), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, try readOrEmpty(io, a, pending), "seen:k=") != null);
    try std.testing.expectEqualStrings("", try readOrEmpty(io, a, state_path));

    const r3 = try plain.run(&.{ "mox", "trigger", "seen-version", "k" });
    try std.testing.expectEqual(@as(u8, 0), r3.rc);
    try std.testing.expect(std.mem.indexOf(u8, try readOrEmpty(io, a, state_path), "seen:k=") != null);
}

// Strict JSON sources, attribute-held directives, and validation of every
// layer and output.

fn put(io: Io, tmp: *std.testing.TmpDir, sub: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(sub)) |parent| try tmp.dir.createDirPath(io, parent);
    try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = content });
}

test "strict json: the attribute form of a directive head applies a valid file with no mox syntax" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/s.json", "{\n  \"b\": 2\n}\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"s.json\"]\ndisown = [\"a\"]\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const live = try read(io, a, try c.homePath("s.json"));
    try std.testing.expectEqualStrings("{\n  \"b\": 2\n}\n", live);
    _ = try json_mod.parse(a, live, .{});
}

test "strict json: a note comment, an inline comment and a trailing comma are ERRORs in every command, with location and hint" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/b.json", "// just a note\n{\"a\": 1}\n");
    try put(io, &tmp, "repo/src/c.json", "{\n  \"a\": 1 // note\n}\n");
    try put(io, &tmp, "repo/src/d.json", "{ \"b\": 1, }\n");
    try put(io, &tmp, "repo/src/ok.conf", "fine\n");
    const c = try cliSetup(a, io, &tmp);

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/b.json"), "src/b.json:1:1: comments not allowed in strict json; remove the comment, or set format = \"jsonc\""));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/c.json"), "src/c.json:2:10:"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/d.json"), "src/d.json:1:9: trailing comma not allowed in strict json; remove the trailing comma"));
    // Nothing of an invalid file reaches the live tree; the rest applies.
    try std.testing.expect(!exists(io, try c.homePath("b.json")));
    try std.testing.expect(!exists(io, try c.homePath("c.json")));
    try std.testing.expect(!exists(io, try c.homePath("d.json")));
    try std.testing.expectEqualStrings("fine\n", try read(io, a, try c.homePath("ok.conf")));

    const s = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), s.rc);
    try std.testing.expect(lineHasBoth(s.out, "ERROR", "src/d.json:1:9: trailing comma"));

    const d = try c.run(&.{ "mox", "diff" });
    try std.testing.expect(lineHasBoth(d.err, try tilde(a, "ERROR   ~/c.json"), "src/c.json:2:10:"));

    const out = try std.fs.path.join(a, &.{ c.root, "export" });
    const e = try c.run(&.{ "mox", "export", out });
    try std.testing.expectEqual(@as(u8, 2), e.rc);
    try std.testing.expect(lineHasBoth(e.err, try tilde(a, "ERROR   ~/b.json"), "src/b.json:1:1:"));
}

test "strict json: a leading directive is refused naming the attributes key that replaces it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body = "{\"theme\": \"dark\"}\n";
    try put(io, &tmp, "repo/src/.config/conf.d/app.json", "// mox: disown model\n// mox: disown \"auto mode\"\n" ++ body);
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/.config/conf.d/app.json"), "src/.config/conf.d/app.json:1:1: mox directive \"disown\" in strict JSON, which has no comments; declare it in .mox/attributes.toml as below and remove the comments)"));
    try std.testing.expect(!exists(io, try c.homePath(".config/conf.d/app.json")));

    // The entry printed under the ERROR row is pasted as is.
    var entry: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, r.err, '\n');
    var after = false;
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, try tilde(a, "ERROR   ~/.config/conf.d/app.json")) != null) {
            after = true;
            continue;
        }
        if (!after) continue;
        if (!std.mem.startsWith(u8, line, "      ")) break;
        try entry.appendSlice(a, line);
        try entry.append(a, '\n');
    }
    try std.testing.expectEqualStrings("      [\".config/conf.d/app.json\"]\n      disown = [\"model\", \"\\\"auto mode\\\"\"]\n", entry.items);
    try put(io, &tmp, "repo/.mox/attributes.toml", entry.items);
    try put(io, &tmp, "repo/src/.config/conf.d/app.json", body);
    const r2 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(exists(io, try c.homePath(".config/conf.d/app.json")));
}

test "strict json: a string spelling a directive is content and applies verbatim" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src = "{\"desc\": \"// mox: own x\"}\n";
    try put(io, &tmp, "repo/src/s.json", src);
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings(src, try read(io, a, try c.homePath("s.json")));
}

test "format = jsonc: a commented .json applies verbatim, and status, diff and export agree" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const src = "{\n  // tabs\n  \"a\": 1,\n}\n";
    try put(io, &tmp, "repo/src/.config/Code/settings.json", src);
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\".config/Code/settings.json\"]\nformat = \"jsonc\"\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings(src, try read(io, a, try c.homePath(".config/Code/settings.json")));
    const s = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), s.rc);
    try std.testing.expect(std.mem.indexOf(u8, s.out, "ERROR") == null);
    const d = try c.run(&.{ "mox", "diff" });
    try std.testing.expectEqualStrings("", d.out);
    try std.testing.expectEqualStrings("", d.err);
    const out = try std.fs.path.join(a, &.{ c.root, "export" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "export", out })).rc);
    try std.testing.expectEqualStrings(src, try read(io, a, try std.fs.path.join(a, &.{ out, ".config", "Code", "settings.json" })));
}

test "format = jsonc: a partial target keeps the program's comments through apply and rollback" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/s.json", "// mox: own a\n{\n  \"a\": 1\n}\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"s.json\"]\nformat = \"jsonc\"\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("s.json");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "{\n  // the program's note\n  \"a\": 1,\n  \"b\": 2,\n}\n" });
    const r1 = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.out, "adopted") != null);

    try put(io, &tmp, "repo/src/s.json", "// mox: own a\n{\n  \"a\": 2\n}\n");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const patched = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, patched, "\"a\": 2") != null);
    try std.testing.expect(std.mem.indexOf(u8, patched, "// the program's note") != null);
    try std.testing.expect(std.mem.indexOf(u8, (try c.run(&.{ "mox", "status" })).out, "ERROR") == null);

    const ids = try testutil.snapshotIds(c);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    const rb = try c.run(&.{ "mox", "rollback", ids[0] });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    const back = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, back, "\"a\": 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, back, "// the program's note") != null);
}

test ".jsonc: ownership under a head directive patches a commented live file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/tsconfig.jsonc", "// mox: own compilerOptions\n{\n  \"compilerOptions\": {\"strict\": true}\n}\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("tsconfig.jsonc");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "{\n  /* kept */\n  \"include\": [\"src\"],\n}\n" });
    const r = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "/* kept */") != null);
    const v = try json_mod.parse(a, after, .{ .dialect = .jsonc });
    try std.testing.expect(v.object.get("compilerOptions").?.object.get("strict").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, after, "mox:") == null);
}

test "strict json: a commented live file of a partial target is refused with the jsonc hint" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/s.json", "{\"a\": 1}\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"s.json\"]\nown = [\"a\"]\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("s.json");
    const program = "{\n  // program\n  \"a\": 1\n}\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = program });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/s.json (live ~/s.json:2:3: does not parse as json; remove the comment, or set format = \"jsonc\""), "; the live file does not parse, and mox cannot patch what it cannot preserve)"));
    try std.testing.expectEqualStrings(program, try read(io, a, live));
}

test "validation: a layer that does not parse names its line, matching this machine or not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/app.toml", "a = 1\n");
    try put(io, &tmp, "repo/src/app.toml.d/os=zzz.toml", "b = 1\nc = = 2\n");
    try put(io, &tmp, "repo/src/c.yaml", "k: [1\n");
    try put(io, &tmp, "repo/src/c.ini", "[s\nk = 1\n");
    try put(io, &tmp, "repo/src/.gitconfig", "x = 1\n[user]\n\tname = me\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/app.toml"), "src/app.toml.d/os=zzz.toml:2:"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/c.yaml"), "src/c.yaml:"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/c.ini"), "src/c.ini:1:"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/.gitconfig"), "src/.gitconfig:1:"));
}

test "validation: a stripped head keeps the line a base error names the line the source has it on" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/app.toml", "# mox: own a\n# mox: own b\n[a]\nk = = 1\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/app.toml"), "src/app.toml:4:"));
}

test "validation: capture-bearing and region-bearing TOML layers are checked once their captures are written" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Invalid alone, valid once expanded.
    try put(io, &tmp, "repo/data/u.toml", "port = 8080\nname = \"say \\\"hi\\\"\"\n");
    try put(io, &tmp, "repo/src/ok.toml", "port = <data.u.port>\nlabel = \"<machine.os | default \"x\">\"\n");
    // Alternate regions repeat a key; one of them composes.
    try put(io, &tmp, "repo/src/regions.toml", "# mox: when os=zzz\nk = 1\n# mox: end\n# mox: when not os=zzz\nk = 2\n# mox: end\n");
    // A quoted capture of an authored data value holding a quote: the data
    // is template text, spliced as written, so the layer does not parse.
    try put(io, &tmp, "repo/src/bad.toml", "a = 1\n");
    try put(io, &tmp, "repo/src/bad.toml.d/os=" ++ host_os ++ ".toml", "b = \"<data.u.name>\"\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try c.homePath("ok.toml")), "port = 8080") != null);
    try std.testing.expectEqualStrings("k = 2\n", try read(io, a, try c.homePath("regions.toml")));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/bad.toml"), "src/bad.toml.d/os=" ++ host_os ++ ".toml:1:"));
}

const host_os = switch (builtin.os.tag) {
    .macos => "darwin",
    else => @tagName(builtin.os.tag),
};

test "validation: an include fragment is never parsed alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/.gitconfig", "[user]\n\tname = me\n# mox: include \"signing.inc\"\n");
    try put(io, &tmp, "repo/src/.gitconfig.d/signing.inc", "\tsigningkey = ABC\n");
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("[user]\n\tname = me\n\tsigningkey = ABC\n", try read(io, a, try c.homePath(".gitconfig")));
}

test "validation: a secret directive's lines are written only where a line starts outside every string, heredoc and block" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/.zshrc", "cat <<EOF > ~/.k\n# mox: secret \"env:MOX_TEST_TOKEN\"\nEOF\n");
    try put(io, &tmp, "repo/src/app.toml", "a = 1\n# mox: secret \"env:MOX_TEST_LINES\"\nb = 2\n");
    const c = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{
        .{ .name = "MOX_TEST_TOKEN", .value = "s3cr3t $value" },
        .{ .name = "MOX_TEST_LINES", .value = "token = \"s3cr3t" },
    } });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, ".zshrc:2: the value of # mox: secret \"env:MOX_TEST_TOKEN\" cannot be written in the file: it does not start a line outside every string, heredoc and block; move the directive out of it") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "app.toml:2: the value of # mox: secret \"env:MOX_TEST_LINES\" cannot be written in the file: its lines leave the file inside a string, heredoc or block") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "s3cr3t") == null);
    try std.testing.expect(!exists(io, try c.homePath(".zshrc")));
    try std.testing.expect(!exists(io, try c.homePath("app.toml")));
}

test "apply: a secret directive's whole lines at the top level of a TOML file are written as they are" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/app.toml", "a = 1\n# mox: secret \"env:MOX_TEST_LINES\"\nb = 2\n");
    const c = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{.{ .name = "MOX_TEST_LINES", .value = "token = \"s3\\\"cr3t\"\n[t]\nk = 1" }} });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("a = 1\ntoken = \"s3\\\"cr3t\"\n[t]\nk = 1\nb = 2\n", try read(io, a, try c.homePath("app.toml")));
}

test "validation: a secret in a bare TOML value is refused before it is written, and never quoted" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/app.toml", "a = 1\ntoken = <secret:env:MOX_TEST_TOKEN>\n");
    const c = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{.{ .name = "MOX_TEST_TOKEN", .value = "s3cr3t value" }} });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "app.toml:2: the value of <secret:env:MOX_TEST_TOKEN> cannot be written in a bare TOML value") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "s3cr3t") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "s3cr3t") == null);
    try std.testing.expect(!exists(io, try c.homePath("app.toml")));
}

test "validation: a duplicate JSON key in a merge layer, or made by a key capture, is an ERROR naming the key" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/m.json", "{\"a\": 1}\n");
    try put(io, &tmp, "repo/src/m.json.d/os=" ++ host_os ++ ".json", "{\"b\": 1, \"b\": 2}\n");
    try put(io, &tmp, "repo/src/k.json", "{\"<machine.os>\": 1, \"" ++ host_os ++ "\": 2}\n");
    // A single layer with no key capture is the program's to judge.
    try put(io, &tmp, "repo/src/single.json", "{\"a\": 1, \"a\": 2}\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = host_os });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/m.json"), "src/m.json.d/os=" ++ host_os ++ ".json:1:10: duplicate key \"b\""));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/k.json"), "composed output line 1 from src/k.json: duplicate key \"" ++ host_os ++ "\""));
    try std.testing.expectEqualStrings("{\"a\": 1, \"a\": 2}\n", try read(io, a, try c.homePath("single.json")));
}

test "validation: a bare-key ini file merges, patches partially and commits" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/my.ini", "[mysqld]\nskip-networking\nport = 3306\n");
    try put(io, &tmp, "repo/src/my.ini.d/os=" ++ host_os ++ ".ini", "[client]\nprotocol = tcp\n");
    try put(io, &tmp, "repo/src/part.ini", "# mox: own mysqld\n[mysqld]\nskip-networking\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = host_os });
    const part = try c.homePath("part.ini");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = part, .data = "[mysqld]\nskip-networking\n\n[other]\nbare-flag\n" });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const merged = try read(io, a, try c.homePath("my.ini"));
    try std.testing.expect(std.mem.indexOf(u8, merged, "skip-networking") != null);
    try std.testing.expect(std.mem.indexOf(u8, merged, "protocol = tcp") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "adopted") != null);

    // An edit of the merged file commits back into the layer that wins it.
    try testutil.gitTracked(io, a, c.repo);
    const live = try c.homePath("my.ini");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = try std.mem.replaceOwned(u8, a, merged, "port = 3306", "port = 3307") });
    const cm = try c.run(&.{ "mox", "commit", "--yes" });
    try std.testing.expectEqual(@as(u8, 0), cm.rc);
    try std.testing.expectEqualStrings("[mysqld]\nskip-networking\nport = 3307\n", try read(io, a, try std.fs.path.join(a, &.{ c.repo, "src", "my.ini" })));
}

test "validation: an empty partial render is exempt, and a jsonc region layer is checked on its output only" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Every region gated off: the partial render is empty, "mox owns nothing".
    try put(io, &tmp, "repo/src/p.jsonc", "// mox: own a\n// mox: when os=zzz\n{\"a\": 1}\n// mox: end\n");
    // Alternate regions repeat a key: no document until one is chosen.
    try put(io, &tmp, "repo/src/r.jsonc", "{\n// mox: when os=zzz\n  \"a\": 1\n// mox: end\n// mox: when not os=zzz\n  \"a\": 2\n// mox: end\n}\n");
    const c = try cliSetup(a, io, &tmp);
    const p_live = try c.homePath("p.jsonc");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p_live, .data = "{\"program\": true}\n" });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "ERROR") == null);
    try std.testing.expectEqualStrings("{\"program\": true}\n", try read(io, a, p_live));
    try std.testing.expectEqualStrings("{\n  \"a\": 2\n}\n", try read(io, a, try c.homePath("r.jsonc")));
}

test "attributes: a bad entry is that file's error and every other file applies" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/a.toml", "x = 1\n");
    try put(io, &tmp, "repo/src/b.json", "{}\n");
    try put(io, &tmp, "repo/src/c.json", "{}\n");
    try put(io, &tmp, "repo/src/ok.conf", "fine\n");
    try put(io, &tmp, "repo/.mox/attributes.toml",
        \\["a.toml"]
        \\own = ["x"]
        \\
        \\["b.json"]
        \\format = "yaml"
        \\
        \\["c.json"]
        \\check = ["x"]
        \\
    );
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/a.toml"), "write it as a head directive in the file"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/b.json"), "format = \"jsonc\" is the only format value"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/c.json"), "check requires own or disown"));
    try std.testing.expectEqualStrings("fine\n", try read(io, a, try c.homePath("ok.conf")));
    const s = try c.run(&.{ "mox", "status" });
    try std.testing.expect(lineHasBoth(s.out, "ERROR", "a.toml"));
}

test "attributes: own, disown, check, when and defaults each take effect for a strict-JSON target" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/own.json", "{\"a\": 1}\n");
    try put(io, &tmp, "repo/src/disown.json", "{\"user\": 1}\n");
    try put(io, &tmp, "repo/src/gated.json", "{\"g\": 1}\n");
    try put(io, &tmp, "repo/src/checked.json", "{\"tui\": 1}\n");
    try put(io, &tmp, "repo/.mox/attributes.toml",
        \\["checked.json"]
        \\own = ["tui"]
        \\check = ["scripts/check/hook
    ++ script_ext ++
        \\"]
        \\
        \\["disown.json"]
        \\disown = ["program"]
        \\
        \\["gated.json"]
        \\when = "profile=work"
        \\defaults = { profile = "work" }
        \\
        \\["own.json"]
        \\own = ["a", "gone"]
        \\
    );
    const c = try cliSetup(a, io, &tmp);
    const log = try std.fs.path.join(a, &.{ c.root, "check.log" });
    try writeExecScript(io, tmp.dir, "repo/" ++ check_rel, try acceptingAnyChecker(a, log), try std.fs.path.join(a, &.{ c.repo, "scripts", "check", "hook" ++ script_ext }));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("own.json"), .data = "{\"a\": 1, \"keep\": 2}\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("disown.json"), .data = "{\"user\": 1, \"program\": 9}\n" });

    const r = try c.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // own: only the declared paths are mox's; an unpopulated one is absent.
    try std.testing.expectEqualStrings("{\"a\": 1, \"keep\": 2}\n", try read(io, a, try c.homePath("own.json")));
    // disown: the program's key survives.
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try c.homePath("disown.json")), "\"program\": 9") != null);
    // defaults: the interview bound the declared default, and when held.
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try c.homePath(".config/mox/facts.toml")), "profile = \"work\"") != null);
    try std.testing.expectEqualStrings("{\"g\": 1}\n", try read(io, a, try c.homePath("gated.json")));
    // check: the hook ran against the candidate.
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, log), "checked.json") != null);
    try std.testing.expect(exists(io, try c.homePath("checked.json")));
}

test "attributes: a when that does not hold leaves the strict-JSON target untouched" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/gated.json", "{\"g\": 1}\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"gated.json\"]\nwhen = \"os=zzz\"\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try c.homePath("gated.json")));
    try std.testing.expect(lineHasBoth((try c.run(&.{ "mox", "status" })).out, "GATED", "gated.json"));
}

test "attributes: an attribute gate is in the axis inventory export --as reads" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/gated.json", "{\"g\": 1}\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"gated.json\"]\nwhen = \"profile=work\"\n");
    const c = try cliSetup(a, io, &tmp);
    const out = try std.fs.path.join(a, &.{ c.root, "export" });
    const r = try c.run(&.{ "mox", "export", "--as", "profile=work", out });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "no source names") == null);
    try std.testing.expectEqualStrings("{\"g\": 1}\n", try read(io, a, try std.fs.path.join(a, &.{ out, "gated.json" })));
}

test "bases: a strict-JSON target needs no base, a {} base composes, and an empty base is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/nobase.json.d/os=" ++ host_os ++ ".json", "{\"a\": 1}\n");
    try put(io, &tmp, "repo/src/nobase.json.d/os=" ++ host_os ++ "+arch=" ++ @tagName(builtin.cpu.arch) ++ ".json", "{\"b\": 2}\n");
    try put(io, &tmp, "repo/src/braces.json", "{}\n");
    try put(io, &tmp, "repo/src/braces.json.d/os=" ++ host_os ++ ".json", "{\"c\": 3}\n");
    try put(io, &tmp, "repo/src/empty.json", "");
    try put(io, &tmp, "repo/src/empty.json.d/os=" ++ host_os ++ ".json", "{\"d\": 4}\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = host_os, .arch = @tagName(builtin.cpu.arch) });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expectEqualStrings("{\n  \"a\": 1,\n  \"b\": 2\n}\n", try read(io, a, try c.homePath("nobase.json")));
    try std.testing.expectEqualStrings("{\n  \"c\": 3\n}\n", try read(io, a, try c.homePath("braces.json")));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/empty.json"), "src/empty.json:1:1: unexpected end of input; an empty file is not JSON: write {}"));
    try std.testing.expect(!exists(io, try c.homePath("empty.json")));
}

test "captures in JSON: a value is escaped, a default works inside a string, and a data scalar keeps its type" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/data/u.toml", "port = 8080\nratio = 0.5\non = true\nname = \"C:\\\\Users\\\\me \\\"x\\\"\"\nnum_text = \"42\"\n");
    try put(io, &tmp, "repo/src/s.json",
        \\{
        \\  "port": "<data.u.port>",
        \\  "ratio": "<data.u.ratio>",
        \\  "on": "<data.u.on>",
        \\  "name": "<data.u.name>",
        \\  "num_text": "<data.u.num_text>",
        \\  "chain": "<data.u.nope | data.u.port>",
        \\  "fallback": "<data.u.nope | default \"8\">",
        \\  "mixed": "port <data.u.port>",
        \\  "env": "<env.MOX_TEST_PATH>",
        \\  "<data.u.num_text>": "key"
        \\}
        \\
    );
    const c = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{.{ .name = "MOX_TEST_PATH", .value = "C:\\Program Files\\x" }} });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const live = try read(io, a, try c.homePath("s.json"));
    const v = try json_mod.parse(a, live, .{});
    try std.testing.expectEqual(@as(i64, 8080), v.object.get("port").?.integer);
    try std.testing.expectEqual(@as(f64, 0.5), v.object.get("ratio").?.float);
    try std.testing.expect(v.object.get("on").?.bool);
    try std.testing.expectEqualStrings("C:\\Users\\me \"x\"", v.object.get("name").?.string);
    try std.testing.expectEqualStrings("42", v.object.get("num_text").?.string);
    try std.testing.expectEqualStrings("8080", v.object.get("chain").?.string);
    try std.testing.expectEqualStrings("8", v.object.get("fallback").?.string);
    try std.testing.expectEqualStrings("port 8080", v.object.get("mixed").?.string);
    try std.testing.expectEqualStrings("C:\\Program Files\\x", v.object.get("env").?.string);
    try std.testing.expectEqualStrings("key", v.object.get("42").?.string);
}

test "captures in JSON: a capture-free file is byte-identical, and a secret URI is decoded before it resolves" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const plain = "{\"a\": \"\\/x\\u00e9 <b>\", \"c\":[1,2]}\n";
    try put(io, &tmp, "repo/src/plain.json", plain);
    if (builtin.os.tag != .windows) {
        try put(io, &tmp, "repo/src/sec.json", "{\"t\": \"<secret:cmd:printf \\\"%s\\\" ok>\"}\n");
    }
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings(plain, try read(io, a, try c.homePath("plain.json")));
    if (builtin.os.tag != .windows) {
        try std.testing.expectEqualStrings("{\"t\": \"ok\"}\n", try read(io, a, try c.homePath("sec.json")));
    }
}

test "captures in JSON: a bare capture is refused with the hint for its kind" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/data/u.toml", "port = 1\n");
    try put(io, &tmp, "repo/src/d.json", "{\"port\": <data.u.port>}\n");
    try put(io, &tmp, "repo/src/m.json", "{\"os\": <machine.os>}\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/d.json"), "src/d.json:1:10:"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/d.json"), "; quote it: a quoted single data capture emits its typed value)"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/m.json"), "; quote it)"));
}

test "private: attributes hold for a private-only path, and only mode for a repo path, beating the automatic 0600" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/shared.json", "{\"a\": 1}\n");
    try put(io, &tmp, "repo/src/other.json", "{\"b\": 1}\n");
    try put(io, &tmp, "state/private/mine.json", "{\"m\": 1, \"program\": 0}\n");
    try put(io, &tmp, "state/private/shared.json.d/os=" ++ host_os ++ ".json", "{\"tok\": \"<secret:pass://p/token>\"}\n");
    try put(io, &tmp, "state/private/other.json.d/os=" ++ host_os ++ ".json", "{\"c\": 2}\n");
    try put(io, &tmp, "state/private/.mox/attributes.toml",
        \\["mine.json"]
        \\disown = ["program"]
        \\
        \\["other.json"]
        \\when = "os=zzz"
        \\
        \\["shared.json"]
        \\mode = "0640"
        \\
    );
    // A stand-in `pass`, so the dedicated-manager secret resolves and would
    // restrict the file to 0600.
    const root = try tmpRoot(a, io, &tmp);
    const stub = try std.fs.path.join(a, &.{ root, "stubbin" });
    try writeExecScript(io, tmp.dir, "stubbin/pass", "#!/bin/sh\nprintf 't\\n'\n", try std.fs.path.join(a, &.{ stub, "pass" }));
    const path = try std.fmt.allocPrint(a, "{s}:{s}", .{ stub, std.testing.environ.getAlloc(a, "PATH") catch "" });
    const c = try testutil.setup(a, io, &tmp, .{ .os = host_os, .extra_env = &.{.{ .name = "PATH", .value = path }} });
    try testutil.markState(c);
    const mine = try c.homePath("mine.json");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = mine, .data = "{\"m\": 1, \"program\": 5}\n" });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    // The private-only path's own attributes hold.
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, mine), "\"program\": 5") != null);
    // A private mode on a repo path wins, over the automatic 0600 too.
    try std.testing.expectEqual(@as(u32, 0o640), try modeOf(io, try c.homePath("shared.json")));
    // Any other private key on a repo path is that file's error.
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/other.json"), "only mode may be set for a path the repo manages"));
    // The private attributes file is no source.
    try std.testing.expect(!exists(io, try c.homePath(".mox/attributes.toml")));
}

test "private: a base at a repo path is refused naming both, and an overlay into a disowned path names the overlay" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/.myrc", "repo\n");
    try put(io, &tmp, "state/private/.myrc", "private\n");
    try put(io, &tmp, "repo/src/s.json", "{\"a\": 1}\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"s.json\"]\ndisown = [\"model\"]\n");
    try put(io, &tmp, "state/private/s.json.d/os=" ++ host_os ++ ".json", "{\"model\": \"mine\"}\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = host_os });
    try testutil.markState(c);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/.myrc"), "a private base at a path the repo manages"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/.myrc"), "src/.myrc"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/s.json"), "private overlay"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/s.json"), "os=" ++ host_os ++ ".json defines content under disowned path model"));
    try std.testing.expect(!exists(io, try c.homePath(".myrc")));
}

test "private: a gate and defaults in private attributes reach fact discovery" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "repo/src");
    try put(io, &tmp, "state/private/p.json", "{\"p\": 1}\n");
    try put(io, &tmp, "state/private/.mox/attributes.toml", "[\"p.json\"]\nwhen = \"site=home\"\ndefaults = { site = \"home\" }\n");
    const c = try cliSetup(a, io, &tmp);
    try testutil.markState(c);
    const r = try c.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try c.homePath(".config/mox/facts.toml")), "site = \"home\"") != null);
    try std.testing.expectEqualStrings("{\"p\": 1}\n", try read(io, a, try c.homePath("p.json")));
}

test "captures in JSON: a JSONC loop expands its row captures per token, leaving a multi-line comment alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/data/kv.toml", "[[kv]]\nk = \"a\\\"b\"\nv = \"C:\\\\x\"\n\n[[kv]]\nk = \"c\"\nv = \"d\"\n");
    try put(io, &tmp, "repo/src/s.jsonc",
        \\{
        \\  /* rows below; this
        \\     <machine.os> stays as written */
        \\  // mox: for e in "data/kv.toml"
        \\  "<e.k>": "<e.v>",
        \\  // mox: end
        \\  "end": true
        \\}
        \\
    );
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const live = try read(io, a, try c.homePath("s.jsonc"));
    try std.testing.expect(std.mem.indexOf(u8, live, "<machine.os> stays as written") != null);
    const v = try json_mod.parse(a, live, .{ .dialect = .jsonc });
    try std.testing.expectEqualStrings("C:\\x", v.object.get("a\"b").?.string);
    try std.testing.expectEqualStrings("d", v.object.get("c").?.string);
    try std.testing.expect(v.object.get("end").?.bool);
}

test "captures in JSON: a key capture stays a string, and a duplicate it makes in a loop is reported" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/data/kv.toml", "[[kv]]\nk = \"same\"\n\n[[kv]]\nk = \"same\"\n");
    try put(io, &tmp, "repo/src/s.jsonc", "{\n// mox: for e in \"data/kv.toml\"\n  \"<e.k>\": 1,\n// mox: end\n  \"z\": 0\n}\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/s.jsonc"), "duplicate key \"same\""));
}

test "validation: a secret in a bare TOML value is refused naming its reason, and a duplicate key from a secret capture is never printed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/app.toml", "a = 1\ntoken = <secret:env:MOX_TEST_TOKEN>\n");
    try put(io, &tmp, "repo/src/d.json", "{\n\"<secret:env:MOX_TEST_TOKEN>\": 1,\n\"hunter2\": 2\n}\n");
    try put(io, &tmp, "repo/src/e.json", "{\"a\\n\\\"b\": 1, \"a\\n\\\"b\": 2, \"<machine.os>\": 3}\n");
    const c = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{.{ .name = "MOX_TEST_TOKEN", .value = "hunter2" }} });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "hunter2") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "app.toml:2: the value of <secret:env:MOX_TEST_TOKEN> cannot be written in a bare TOML value") != null);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/d.json"), "duplicate key <redacted>"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/e.json"), "duplicate key \"a\\n\\\"b\""));
}

test "apply: each layer of a merge has its captures written before the merge reads it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/data/u.toml", "port = 8080\n");
    try put(io, &tmp, "repo/src/app.toml", "a = 1\nd = \"<env.MOX_T_UNSET | default \"z\">\"\n");
    try put(io, &tmp, "repo/src/app.toml.d/os=" ++ host_os ++ ".toml", "b = 2\nport = <data.u.port>\n");
    try put(io, &tmp, "repo/src/c.yaml", "a: \"<env.MOX_T_BOOL>\"\nb: 1\n");
    try put(io, &tmp, "repo/src/c.yaml.d/os=" ++ host_os ++ ".yaml", "b: 2\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = host_os, .extra_env = &.{.{ .name = "MOX_T_BOOL", .value = "true" }} });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("a = 1\nd = \"z\"\nb = 2\nport = 8080\n", try read(io, a, try c.homePath("app.toml")));
    try std.testing.expectEqualStrings("a: \"true\"\nb: 2\n", try read(io, a, try c.homePath("c.yaml")));
}

test "validation: a merged layer that does not parse once its captures are written names its own line, and holds back a secret" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/app.toml", "a = 1\n");
    try put(io, &tmp, "repo/src/app.toml.d/os=" ++ host_os ++ ".toml", "t = \"\"\"<secret:env:MOX_TEST_TOKEN>\"\"\"\nb = = 2\n");
    try put(io, &tmp, "repo/src/c.yaml", "a: \"<env.MOX_T_LINES>\"\nb: [1\n");
    try put(io, &tmp, "repo/src/c.yaml.d/os=" ++ host_os ++ ".yaml", "c: 1\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = host_os, .extra_env = &.{
        .{ .name = "MOX_TEST_TOKEN", .value = "s3cr3t\nvalue" },
        .{ .name = "MOX_T_LINES", .value = "x" },
    } });
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/app.toml"), "src/app.toml.d/os=" ++ host_os ++ ".toml:2:"));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "src/c.yaml: an unclosed flow collection, so mox cannot tell where its captures sit") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "s3cr3t") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "TomlParseError") == null);
}

test "validation: no byte of a resolved secret reaches any command's output when its file does not parse" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/t1.toml", "[\"<secret:env:MOX_SEC1>\"]\nx = {a=1}\nx.b = 2\n");
    try put(io, &tmp, "repo/src/t2.toml", "\"<secret:env:MOX_SEC2>\" = 1\ntokzq = 2\n");
    try put(io, &tmp, "repo/src/t3.json", "{\"<secret:env:MOX_SEC3>\": 1, \"a\": <data.u.n>}\n");
    try put(io, &tmp, "repo/src/t4.toml", "k = \"\"\"<secret:env:MOX_SEC4>\"\"\"\n");
    try put(io, &tmp, "repo/src/t5.json", "{\"<secret:env:MOX_SEC3>\": 1, \"<secret:env:MOX_SEC3>\": 2}\n");
    try put(io, &tmp, "repo/data/u.toml", "n = 1\n");
    const c = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{
        .{ .name = "MOX_SEC1", .value = "s3cr3tval" },
        .{ .name = "MOX_SEC2", .value = "tokzq" },
        .{ .name = "MOX_SEC3", .value = "qu'o\"te\\bsq" },
        .{ .name = "MOX_SEC4", .value = "ml\"\"\"\nzzml = = \n" },
    } });
    const secrets = [_][]const u8{ "s3cr3tval", "qu'o", "te\\bsq", "zzml" };
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/t1.toml"), "composed output line 3 from src/t1.toml: does not parse as toml"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/t2.toml"), "duplicate key <redacted>"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/t5.json"), "duplicate key <redacted>"));
    for ([_][]const []const u8{ &.{"apply"}, &.{"diff"}, &.{"status"}, &.{ "commit", "--dry-run" } }) |args| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, "mox");
        try argv.appendSlice(a, args);
        const res = try c.run(argv.items);
        for (secrets) |sec| {
            if (std.mem.indexOf(u8, res.out, sec) != null or std.mem.indexOf(u8, res.err, sec) != null) {
                std.debug.print("{s} leaked {s}:\n{s}\n{s}\n", .{ args[0], sec, res.out, res.err });
                return error.SecretLeaked;
            }
        }
        try std.testing.expect(std.mem.indexOf(u8, res.out, "tokzq") == null and std.mem.indexOf(u8, res.err, "tokzq") == null);
    }
}

test "json capture: a TOML inf is a compose error naming its key, and a float follows the JavaScript number form" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/data/n.toml", "big = 1e300\nhuge = inf\nhalf = 0.5\n");
    try put(io, &tmp, "repo/src/ok.json", "{\"b\": \"<data.n.big>\", \"h\": \"<data.n.half>\"}\n");
    try put(io, &tmp, "repo/src/bad.json", "{\"x\": \"<data.n.huge>\"}\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "~/bad.json"), "NotRepresentableInJson"));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "data.n.huge is inf, not representable in JSON") != null);
    try std.testing.expectEqualStrings("{\"b\": 1e+300, \"h\": 0.5}\n", try read(io, a, try c.homePath("ok.json")));
}

test "validation: a partial target's live file that does not parse never quotes its resolved secret" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/app.json", "{\"token\": \"<secret:env:MOX_SEK>\"}\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"app.json\"]\nown = [\"token\"]\n");
    const c = try testutil.setup(a, io, &tmp, .{ .extra_env = &.{.{ .name = "MOX_SEK", .value = "hunter2zz" }} });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("app.json"), .data = "{\"mine\": 1, \"token\": hunter2zz}\n" });
    for ([_][]const []const u8{ &.{"apply"}, &.{"diff"}, &.{"status"}, &.{ "commit", "--dry-run" }, &.{"rollback"} }) |args| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, "mox");
        try argv.appendSlice(a, args);
        const res = try c.run(argv.items);
        if (std.mem.indexOf(u8, res.out, "hunter2zz") != null or std.mem.indexOf(u8, res.err, "hunter2zz") != null) {
            std.debug.print("{s} leaked:\n{s}\n{s}\n", .{ args[0], res.out, res.err });
            return error.SecretLeaked;
        }
    }
}

test "add: the not-strict warning quotes nothing of the captured file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/.keep", "k\n");
    const c = try cliSetup(a, io, &tmp);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("t.json"), .data = "{\"t\": ghp_SECRETVALUE}\n" });
    const r = try c.run(&.{ "mox", "add", "~/t.json" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not strict JSON (src/t.json:1:7: does not parse as json)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "ghp_SECRETVALUE") == null);
}

test "capture: text interpolation renders every data type exactly as before typed JSON captures existed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Expected bytes are what mox rendered before captures were typed.
    try put(io, &tmp, "repo/data/n.toml", "i = 42\nneg = -7\nf1 = 0.0001\nf2 = 100000.0\nf3 = 1e300\nf4 = -0.0\nf5 = 1.5\nf6 = 3.0\nf7 = 1e-7\nf8 = 123456789.125\nf9 = 0.1\nb = true\ns = \"str\"\nd = 1979-05-27T07:32:00Z\nld = 1979-05-27\nlt = 07:32:00\n");
    try put(io, &tmp, "repo/src/.vals", "i=<data.n.i>\nneg=<data.n.neg>\nf1=<data.n.f1>\nf2=<data.n.f2>\nf3=<data.n.f3>\nf4=<data.n.f4>\nf5=<data.n.f5>\nf6=<data.n.f6>\nf7=<data.n.f7>\nf8=<data.n.f8>\nf9=<data.n.f9>\nb=<data.n.b>\ns=<data.n.s>\nd=<data.n.d>\nld=<data.n.ld>\nlt=<data.n.lt>\n");
    try put(io, &tmp, "repo/src/num.json", "{\"f1\": \"<data.n.f1>\", \"f2\": \"<data.n.f2>\", \"f3\": \"<data.n.f3>\", \"f4\": \"<data.n.f4>\", \"f6\": \"<data.n.f6>\", \"f7\": \"<data.n.f7>\", \"f8\": \"<data.n.f8>\", \"i\": \"<data.n.i>\"}\n");
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("i=42\nneg=-7\nf1=0.0001\nf2=100000.0\nf3=1000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000.0\nf4=-0.0\nf5=1.5\nf6=3.0\nf7=0.0000001\nf8=123456789.125\nf9=0.1\nb=true\ns=str\nd=1979-05-27T07:32:00Z\nld=1979-05-27\nlt=07:32:00\n", try read(io, a, try c.homePath(".vals")));
    // A typed JSON number follows JavaScript's Number-to-string rule.
    try std.testing.expectEqualStrings("{\"f1\": 0.0001, \"f2\": 100000, \"f3\": 1e+300, \"f4\": 0, \"f6\": 3, \"f7\": 1e-7, \"f8\": 123456789.125, \"i\": 42}\n", try read(io, a, try c.homePath("num.json")));
}

test "validation: a symlink source or a generator template is never parsed as its key's format" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var attrs: std.ArrayList(u8) = .empty;
    for ([_][]const u8{ "c.json", "c.jsonc", "c.toml" }) |name| {
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}", .{name}), "/etc/hosts");
        try attrs.print(a, "[\"{s}\"]\nsymlink = true\n\n", .{name});
    }
    try put(io, &tmp, "repo/.mox/attributes.toml", attrs.items);
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try put(io, &tmp, "repo/src/g.json", "// mox: for id in \"data/ids.toml\" into \"id-<id.slug>.json\"\n{\"id\": \"<id.slug>\"}\n// mox: end\n");
    try put(io, &tmp, "repo/src/g.jsonc", "// mox: for id in \"data/ids.toml\" into \"id-<id.slug>.jsonc\"\n{\"id\": \"<id.slug>\"}\n// mox: end\n");
    try put(io, &tmp, "repo/src/g.toml", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.toml\"\nid = \"<id.slug>\"\n# mox: end\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    if (r.rc != 0) {
        std.debug.print("{s}\n{s}\n", .{ r.out, r.err });
        return error.Refused;
    }
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for ([_][]const u8{ "c.json", "c.jsonc", "c.toml" }) |name| {
        try std.testing.expectEqualStrings("/etc/hosts", buf[0..try Io.Dir.cwd().readLink(io, try c.homePath(name), &buf)]);
    }
    try std.testing.expectEqualStrings("{\"id\": \"a\"}\n", try read(io, a, try c.homePath("id-a.json")));
    try std.testing.expectEqualStrings("id = \"a\"\n", try read(io, a, try c.homePath("id-a.toml")));
    for ([_][]const u8{ "status", "diff" }) |cmd| {
        const s = try c.run(&.{ "mox", cmd });
        try std.testing.expect(std.mem.indexOf(u8, s.out, "ERROR") == null and std.mem.indexOf(u8, s.err, "ERROR") == null);
    }
}

test "validation: a live file's parse error never prints its bytes, owned or not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/app.json", "{\"theme\": \"dark\"}\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"app.json\"]\nown = [\"theme\"]\n");
    try put(io, &tmp, "repo/src/w.toml", "a = 1\n");
    try put(io, &tmp, "repo/src/w.toml.d/os=" ++ host_os ++ ".toml", "b = 2\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = host_os });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("app.json"), .data = "{\"theme\": \"dark\", \"oauth\": ghp_USERTOKEN123}\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("w.toml"), .data = "a = 1\nb = ghp_WHOLETOKEN456\n" });
    for ([_][]const []const u8{ &.{"apply"}, &.{"diff"}, &.{"status"}, &.{ "commit", "--dry-run" }, &.{"rollback"} }) |args| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, "mox");
        try argv.appendSlice(a, args);
        const res = try c.run(argv.items);
        for ([_][]const u8{ "ghp_USERTOKEN123", "ghp_WHOLETOKEN456" }) |tok| {
            // diff shows a whole file's live lines by design; only a parse
            // error is held to fixed text.
            if (std.mem.eql(u8, args[0], "diff") and std.mem.eql(u8, tok, "ghp_WHOLETOKEN456")) continue;
            if (std.mem.indexOf(u8, res.out, tok) != null or std.mem.indexOf(u8, res.err, tok) != null) {
                std.debug.print("{s} leaked {s}:\n{s}\n{s}\n", .{ args[0], tok, res.out, res.err });
                return error.LiveBytesLeaked;
            }
        }
    }
}

test "add: a recursive add warns per file that is not strict JSON" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try put(io, &tmp, "repo/src/.keep", "k\n");
    const c = try cliSetup(a, io, &tmp);
    try Io.Dir.cwd().createDirPath(io, try c.homePath(".config/x"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath(".config/x/t.json"), .data = "{\"t\": 1,}\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath(".config/x/ok.json"), .data = "{\"t\": 1}\n" });
    const r = try c.run(&.{ "mox", "add", "-r", "~/.config/x" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "t.json: warning: not strict JSON (src/.config/x/t.json:1:8: does not parse as json; remove the trailing comma)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "ok.json: warning") == null);
}

test "apply: every mention of a delete, rename or overwrite primitive sits where it was judged (an accidental-path guard)" {
    // Lists, by file and function, every mention outside a test block of a
    // primitive that deletes, renames or overwrites a path. A new mention, or
    // one more in a listed function, fails until it is judged and listed. It
    // guards against a removal path added by accident, not against one hidden
    // on purpose: a call through an alias declared elsewhere, or built at
    // comptime, passes it. Of the listed sites only live_remove's `remove`
    // deletes a live path; write.zig's atomic write renames onto its own
    // target, snapshot.zig's restore puts a snapshot back, and the rest work on
    // mox's own state, the repo, a temp file or the mox binary. Out of scope:
    // a removal done by a spawned process, and a call reached through
    // `@field` with a string literal.
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const io = std.testing.io;

    const allowed = [_]struct { []const u8, []const u8, usize }{
        .{ "src/apply/live_remove.zig", "remove", 2 },
        .{ "src/apply/run_scripts.zig", "moxBinDir", 2 },
        .{ "src/apply/run_scripts.zig", "runCheck", 1 },
        .{ "src/apply/run_scripts.zig", "sweepCheckDirs", 2 },
        .{ "src/apply/snapshot.zig", "restoreFile", 1 },
        .{ "src/apply/snapshot.zig", "restoreLink", 1 },
        .{ "src/apply/write.zig", "writeAtomic", 2 },
        .{ "src/apply/write.zig", "writeAtomicImpl", 4 },
        .{ "src/apply/write.zig", "writeAtomicPartial", 2 },
        .{ "src/classify/impact.zig", "seededThisAndState", 1 },
        .{ "src/classify/impact.zig", "writeFile", 2 },
        .{ "src/classify/synth.zig", "hazardOf", 1 },
        .{ "src/cli/add.zig", "addDisownFile", 1 },
        .{ "src/cli/add.zig", "addFile", 2 },
        .{ "src/cli/add.zig", "addOwnFile", 1 },
        .{ "src/cli/apply.zig", "applyPartialFile", 1 },
        .{ "src/cli/apply.zig", "applyPass", 2 },
        .{ "src/cli/apply.zig", "applyRegularFile", 1 },
        .{ "src/cli/apply.zig", "bootstrapBackends", 1 },
        .{ "src/cli/apply.zig", "partialCheckAccepts", 3 },
        .{ "src/cli/apply.zig", "updateRecords", 1 },
        .{ "src/cli/commit.zig", "acceptedHolder", 2 },
        .{ "src/cli/commit.zig", "commitOpened", 3 },
        .{ "src/cli/commit.zig", "couplingCandidates", 12 },
        .{ "src/cli/commit.zig", "forgetHeld", 1 },
        .{ "src/cli/commit.zig", "replaceTokens", 2 },
        .{ "src/cli/commit.zig", "restore", 3 },
        .{ "src/cli/commit.zig", "rowPathFault", 4 },
        .{ "src/cli/commit.zig", "runCouplingSim", 1 },
        .{ "src/cli/commit.zig", "saveRecovery", 1 },
        .{ "src/cli/commit.zig", "simulateCouplingImpact", 1 },
        .{ "src/cli/commit.zig", "simulateWrite", 1 },
        .{ "src/cli/commit.zig", "writeLayer", 1 },
        .{ "src/cli/commit.zig", "writePlan", 2 },
        .{ "src/cli/commit_struct.zig", "applyToLayer", 1 },
        .{ "src/cli/doctor.zig", "staleFacts", 3 },
        .{ "src/cli/export.zig", "run", 2 },
        .{ "src/cli/fileops.zig", "copyTree", 1 },
        .{ "src/cli/init.zig", "initFresh", 1 },
        .{ "src/cli/mv.zig", "run", 2 },
        .{ "src/cli/remove.zig", "removeOpened", 2 },
        .{ "src/cli/rollback.zig", "repatchPartial", 1 },
        .{ "src/cli/uninstall.zig", "deleteEntry", 2 },
        .{ "src/cli/update.zig", "classifyStatus", 3 },
        .{ "src/cli/update.zig", "setupFixture", 1 },
        .{ "src/cli/upgrade.zig", "installBinary", 1 },
        .{ "src/cli/upgrade.zig", "replaceBinary", 9 },
        .{ "src/cli/upgrade.zig", "run", 1 },
        .{ "src/cli/upgrade.zig", "stageAsset", 1 },
        .{ "src/cli/upgrade.zig", "writeSums", 1 },
        .{ "src/compose/catB.zig", "emitDirective", 1 },
        .{ "src/coupling/store.zig", "writeJson", 1 },
        .{ "src/dsl/ast.zig", "exprEqual", 1 },
        .{ "src/dsl/driver.zig", "parseFileImpl", 2 },
        .{ "src/dsl/parser.zig", "parseLineDirective", 1 },
        .{ "src/dsl/parser.zig", "parseRegionOpener", 1 },
        .{ "src/machine/dimensions.zig", "recordDirectiveAxes", 1 },
        .{ "src/machine/dimensions.zig", "recurseDirective", 1 },
        .{ "src/machine/dimensions.zig", "writeFile", 2 },
        .{ "src/machine/facts.zig", "factsPathAlloc", 1 },
        .{ "src/machine/interview.zig", "persist", 1 },
        .{ "src/machine/interview.zig", "remove", 1 },
        .{ "src/machine/job.zig", "writtenToStderr", 1 },
        .{ "src/packages/bootstrap.zig", "fetchVerified", 3 },
        .{ "src/packages/bootstrap.zig", "run", 1 },
        .{ "src/packages/brew.zig", "alias", 1 },
        .{ "src/packages/brew.zig", "installedWith", 1 },
        .{ "src/packages/exec.zig", "answer", 2 },
        .{ "src/packages/exec.zig", "removePrivateDir", 1 },
        .{ "src/packages/exec.zig", "spawn", 2 },
        .{ "src/packages/ledger.zig", "add", 1 },
        .{ "src/packages/manifest.zig", "expectRefusal", 1 },
        .{ "src/packages/plugin.zig", "bootstrapImpl", 2 },
        .{ "src/packages/seen.zig", "replace", 3 },
        .{ "src/packages/windows.zig", "installedExplicitImpl", 1 },
        .{ "src/packages/write.zig", "append", 2 },
        .{ "src/packages/write.zig", "editRow", 1 },
        .{ "src/packages/write.zig", "put", 1 },
        .{ "src/packages/write.zig", "seededManifest", 1 },
        .{ "src/secret/resolver.zig", "resolveCmdViaScript", 2 },
        .{ "src/source/attributes.zig", "loadText", 1 },
        .{ "src/source/attributes.zig", "write", 2 },
        .{ "src/source/axes.zig", "addDirective", 1 },
        .{ "src/source/axes.zig", "axesOfSingleFile", 1 },
        .{ "src/source/axes.zig", "recurseDirective", 1 },
        .{ "src/source/axes.zig", "writeFile", 2 },
        .{ "src/source/ignore/load.zig", "stripConditional", 1 },
        .{ "src/state/blob.zig", "put", 1 },
        .{ "src/state/durable.zig", "moveAside", 1 },
        .{ "src/state/durable.zig", "moveWindows", 1 },
        .{ "src/state/durable.zig", "renameNoReplace", 3 },
        .{ "src/state/durable.zig", "renameReplace", 2 },
        .{ "src/state/durable.zig", "writeFile", 5 },
        .{ "src/state/id.zig", "claimFrom", 1 },
        .{ "src/state/journal.zig", "begin", 1 },
        .{ "src/state/lock.zig", "acquire", 2 },
        .{ "src/state/lock.zig", "openReaders", 1 },
        .{ "src/state/lock.zig", "release", 1 },
        .{ "src/state/marker.zig", "mark", 1 },
        .{ "src/state/recovery.zig", "commit", 3 },
        .{ "src/state/recovery.zig", "recover", 7 },
        .{ "src/state/recovery.zig", "writeGeneration", 1 },
        .{ "src/state/retention.zig", "afterCommit", 2 },
        .{ "src/state/retention.zig", "collect", 1 },
        .{ "src/state/retention.zig", "noteDeferred", 1 },
        .{ "src/state/root.zig", "purgeHistory", 1 },
        .{ "src/trigger/state.zig", "save", 2 },
        .{ "src/trigger/state.zig", "settlePending", 2 },
    };

    var src = try Io.Dir.cwd().openDir(io, @import("source_options").src_dir, .{ .iterate = true });
    defer src.close(io);
    var found = std.StringHashMap(usize).init(a);
    var walker = try src.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const rel = try std.mem.replaceOwned(u8, a, entry.path, "\\", "/");
        const name = try std.fmt.allocPrint(a, "src/{s}", .{rel});
        const text = try entry.dir.readFileAlloc(io, entry.basename, a, .limited(16 * 1024 * 1024));
        try countMentions(a, text, name, &found);
    }
    var bad = false;
    var it = found.iterator();
    while (it.next()) |e| {
        var want: usize = 0;
        for (allowed) |al| {
            if (std.mem.eql(u8, try std.fmt.allocPrint(a, "{s}\t{s}", .{ al[0], al[1] }), e.key_ptr.*)) want = al[2];
        }
        if (e.value_ptr.* != want) {
            std.debug.print("\n{s}: {d} mentions, {d} listed\n", .{ e.key_ptr.*, e.value_ptr.*, want });
            bad = true;
        }
    }
    for (allowed) |al| {
        if (!found.contains(try std.fmt.allocPrint(a, "{s}\t{s}", .{ al[0], al[1] }))) {
            std.debug.print("\n{s}\t{s}: listed, but mentions none\n", .{ al[0], al[1] });
            bad = true;
        }
    }
    try std.testing.expect(!bad);
}

/// Count, into `found` by "file\tfunction", each mention in `text` (the
/// source file `name`) of a delete, rename or overwrite primitive outside a
/// test block.
fn countMentions(a: std.mem.Allocator, text: []const u8, name: []const u8, found: *std.StringHashMap(usize)) !void {
    var func: []const u8 = "(top)";
    // A test block ends where its braces balance, so a one-line test
    // hides nothing after it.
    var test_depth: ?i64 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (test_depth == null and (std.mem.startsWith(u8, line, "test ") or std.mem.startsWith(u8, line, "test{"))) test_depth = 0;
        if (test_depth) |*d| {
            d.* += braceBalance(try codeOf(a, std.mem.trim(u8, line, " \t\r")));
            if (d.* <= 0) test_depth = null;
            continue;
        }
        const t = std.mem.trim(u8, line, " \t\r");
        if (std.mem.startsWith(u8, t, "\\\\")) continue;
        if (fnName(t)) |n| func = n;
        const code = try codeOf(a, t);
        var i: usize = 0;
        while (i < code.len) {
            if (!(std.ascii.isAlphabetic(code[i]) or code[i] == '_')) {
                i += 1;
                continue;
            }
            var k = i;
            while (k < code.len and (std.ascii.isAlphanumeric(code[k]) or code[k] == '_')) k += 1;
            const qualified_c = i >= 2 and code[i - 1] == '.' and code[i - 2] == 'c' and (i == 2 or !(std.ascii.isAlphanumeric(code[i - 3]) or code[i - 3] == '_'));
            const writing_open = std.mem.eql(u8, code[i..k], "openFile") and (std.mem.indexOf(u8, code, ".write_only") != null or std.mem.indexOf(u8, code, ".read_write") != null);
            if (isOverwritePrimitive(code[i..k]) or writing_open or (qualified_c and std.mem.eql(u8, code[i..k], "remove"))) {
                const key = try std.fmt.allocPrint(a, "{s}\t{s}", .{ name, func });
                const gop = try found.getOrPut(key);
                if (!gop.found_existing) gop.value_ptr.* = 0;
                gop.value_ptr.* += 1;
            }
            i = k;
        }
    }
}

/// The lines, outside test blocks and comments, that read one of
/// `names` without `builtin.is_test` on the same line; a declaration
/// `pub var <name>` and the functions `helpers` names, which only tests
/// call, are not reads.
fn unguardedSeams(a: std.mem.Allocator, text: []const u8, names: []const []const u8, helpers: []const []const u8) ![]const usize {
    var out: std.ArrayList(usize) = .empty;
    var func: []const u8 = "(top)";
    var test_depth: ?i64 = null;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        n += 1;
        if (test_depth == null and (std.mem.startsWith(u8, line, "test ") or std.mem.startsWith(u8, line, "test{"))) test_depth = 0;
        if (test_depth) |*d| {
            d.* += braceBalance(try codeOf(a, std.mem.trim(u8, line, " \t\r")));
            if (d.* <= 0) test_depth = null;
            continue;
        }
        const t = std.mem.trim(u8, line, " \t\r");
        if (fnName(t)) |f| func = f;
        const code = try codeOf(a, t);
        if (std.mem.indexOf(u8, code, "builtin.is_test") != null) continue;
        const helper = for (helpers) |h| {
            if (std.mem.eql(u8, h, func)) break true;
        } else false;
        if (helper) continue;
        for (names) |name| {
            var from: usize = 0;
            while (std.mem.indexOfPos(u8, code, from, name)) |at| : (from = at + name.len) {
                const end = at + name.len;
                if (at > 0 and (std.ascii.isAlphanumeric(code[at - 1]) or code[at - 1] == '_')) continue;
                if (end < code.len and (std.ascii.isAlphanumeric(code[end]) or code[end] == '_')) continue;
                if (std.mem.startsWith(u8, code, "pub var ")) continue;
                try out.append(a, n);
            }
        }
    }
    return out.items;
}

test "apply: every test override is read only in a test build" {
    const io = std.testing.io;
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const names = [_][]const u8{
        "environ_override",       "stdin_override",     "cwd_override",           "package_runner_override",
        "brew_prefixes_override", "elevation_override", "admin_refresh_override", "stall_override",
        "stall_out_override",
    };
    var src = try Io.Dir.cwd().openDir(io, @import("source_options").src_dir, .{ .iterate = true });
    defer src.close(io);
    var bad = false;
    var walker = try src.walk(a);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.basename, ".zig")) continue;
        const text = try entry.dir.readFileAlloc(io, entry.basename, a, .limited(16 * 1024 * 1024));
        for (try unguardedSeams(a, text, &names, &.{"runUpgrade"})) |line| {
            std.debug.print("\nsrc/{s}:{d}: a test override read outside a test build\n", .{ entry.path, line });
            bad = true;
        }
    }
    try std.testing.expect(!bad);
}

test "apply: the primitive scanner sees past a one-line test and counts every variant" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var found = std.StringHashMap(usize).init(a);
    try countMentions(a,
        \\test "x" {}
        \\fn after() void {
        \\    _ = std.c.unlinkat(0, "p", 0);
        \\    _ = std.c.remove("p");
        \\    _ = Io.Dir.cwd().openFile(io, p, .{ .mode = .write_only });
        \\    f.setEndPos(0) catch {};
        \\    const del = Io.Dir.deleteFile; _ = del;
        \\}
    , "src/x.zig", &found);
    try std.testing.expectEqual(@as(usize, 5), found.get("src/x.zig\tafter").?);
}

/// True for an identifier naming a primitive that deletes, renames or
/// overwrites a path, aliases and variants included.
fn isOverwritePrimitive(ident: []const u8) bool {
    for ([_][]const u8{ "deleteFile", "deleteDir", "deleteTree", "rename", "createFile", "writeFile", "writeAtomic" }) |p| {
        if (std.mem.startsWith(u8, ident, p)) return true;
    }
    for ([_][]const u8{ "renamePreserve", "copyFile", "createFileAtomic", "replace", "symLinkAtomic", "setLength", "updateFile", "unlink", "unlinkat", "ftruncate", "setEndPos" }) |x| {
        if (std.mem.eql(u8, ident, x)) return true;
    }
    return false;
}

fn braceBalance(code: []const u8) i64 {
    return @as(i64, @intCast(std.mem.count(u8, code, "{"))) - @as(i64, @intCast(std.mem.count(u8, code, "}")));
}

/// `t` with its string and character literals emptied and its comment cut.
fn codeOf(a: std.mem.Allocator, t: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < t.len) {
        const c = t[i];
        if (c == '/' and i + 1 < t.len and t[i + 1] == '/') break;
        if (c == '"') {
            i += 1;
            while (i < t.len and t[i] != '"') : (i += 1) {
                if (t[i] == '\\') i += 1;
            }
            i += 1;
            try out.appendSlice(a, "\"\"");
            continue;
        }
        if (c == '\'') {
            if (std.mem.indexOfScalarPos(u8, t, i + 1, '\'')) |j| if (j - i <= 4) {
                i = j + 1;
                try out.appendSlice(a, "' '");
                continue;
            };
        }
        try out.append(a, c);
        i += 1;
    }
    return out.items;
}

/// The name a line declaring a function gives it, or null.
fn fnName(t: []const u8) ?[]const u8 {
    var rest = t;
    for ([_][]const u8{ "pub ", "export ", "inline " }) |p| {
        if (std.mem.startsWith(u8, rest, p)) rest = rest[p.len..];
    }
    if (std.mem.startsWith(u8, rest, "inline ")) rest = rest["inline ".len..];
    if (!std.mem.startsWith(u8, rest, "fn ")) return null;
    rest = rest["fn ".len..];
    var n: usize = 0;
    while (n < rest.len and (std.ascii.isAlphanumeric(rest[n]) or rest[n] == '_')) n += 1;
    return if (n == 0) null else rest[0..n];
}

/// A generator g wrote Id-a and Id-b, Id-b was edited, then g left the tree
/// and h took over Id-a without having been applied yet.
fn handoffSetup(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir) !Cli {
    try put(io, tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n[[ids]]\nslug = \"b\"\n");
    try put(io, tmp, "repo/data2/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try put(io, tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"Id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    const c = try cliSetup(a, io, tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath(".config/Id-b.inc"), .data = "k=b\nedited\n" });
    try tmp.dir.deleteFile(io, "repo/src/.config/g.inc");
    try put(io, tmp, "repo/src/.config/h.inc", "# mox: for id in \"data2/ids.toml\" into \"Id-<id.slug>.inc\"\nk=<id.slug> from h\n# mox: end\n");
    return c;
}

test "apply: a named file another generator now produces is never removed as an orphan" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try handoffSetup(a, io, &tmp);
    const id_a = try c.homePath(".config/Id-a.inc");

    const preview = try c.run(&.{ "mox", "apply", "--dry-run", id_a });
    try std.testing.expectEqual(@as(u8, 2), preview.rc);
    try std.testing.expect(std.mem.indexOf(u8, preview.out, "would remove") == null);
    const r = try c.run(&.{ "mox", "apply", id_a });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "h.inc generates it") != null);
    try std.testing.expectEqualStrings("k=a\n", try read(io, a, id_a));
}

test "commit: a named file another generator now produces routes to that generator, not a release" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try handoffSetup(a, io, &tmp);
    const id_a = try c.homePath(".config/Id-a.inc");
    _ = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqualStrings("k=a from h\n", try read(io, a, id_a));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = id_a, .data = "k=a from h\nuserline\n" });

    const r = try c.run(&.{ "mox", "commit", "--yes", id_a });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "released") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "src/.config/h.inc") != null);
    // Still mox's: the next apply judges it against h's output.
    const s = try c.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, s.out, "Id-a.inc") != null);
}

test "apply and commit: a .moxignore'd file of a gone generator is left alone when named" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try handoffSetup(a, io, &tmp);
    try put(io, &tmp, "repo/.moxignore", ".config/Id-b.inc\n");
    const id_b = try c.homePath(".config/Id-b.inc");

    const r = try c.run(&.{ "mox", "apply", "--overwrite", id_b });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "matched by .moxignore, left alone") != null);
    try std.testing.expectEqualStrings("k=b\nedited\n", try read(io, a, id_b));

    const cm = try c.run(&.{ "mox", "commit", "--yes", id_b });
    try std.testing.expectEqual(@as(u8, 0), cm.rc);
    try std.testing.expect(std.mem.indexOf(u8, cm.out, "released") == null);
    try std.testing.expect(std.mem.indexOf(u8, cm.out, "matched by .moxignore, left alone") != null);
    // Its record stands: a later full apply still leaves it alone.
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("k=b\nedited\n", try read(io, a, id_b));
}

test "apply: a symlink of every key format honours a false when gate" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/.mox/attributes.toml",
        \\["a.json"]
        \\symlink = true
        \\
        \\["b.json"]
        \\symlink = true
        \\
        \\["c.toml"]
        \\symlink = true
        \\
        \\["d.yaml"]
        \\symlink = true
        \\
    );
    try put(io, &tmp, "repo/src/a.json", "// mox: when os=plan9\n/etc/hosts\n");
    try put(io, &tmp, "repo/src/b.json", "// mox: when os=plan9\n/etc/hosts\n");
    try put(io, &tmp, "repo/src/c.toml", "# mox: when os=plan9\n/etc/hosts\n");
    try put(io, &tmp, "repo/src/d.yaml", "# mox: when os=plan9\n/etc/hosts\n");
    const c = try cliSetup(a, io, &tmp);

    const st = try c.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, st.out, "0 clean, 4 gated") != null);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    for ([_][]const u8{ "a.json", "b.json", "c.toml", "d.yaml" }) |k| {
        try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, try std.fmt.allocPrint(a, "skipped ~/{s} (axis-gated off)", .{k}))) != null);
        try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try c.homePath(k), .{ .follow_symlinks = false }));
    }
}

test "generator: a JSON-family file escapes and types its captures, and one that does not parse fails alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\nq = \"x\\\"y\\\\z\"\n");
    try put(io, &tmp, "repo/data/u.toml", "n = 5\n");
    try put(io, &tmp, "repo/src/g.json", "// mox: for id in \"data/ids.toml\" into \"id-<id.slug>.json\"\n{\"q\": \"<id.q>\", \"n\": \"<data.u.n>\"}\n// mox: end\n");
    try put(io, &tmp, "repo/src/g.jsonc", "// mox: for id in \"data/ids.toml\" into \"j-<id.slug>.jsonc\"\n{\"q\": \"<id.q>\", // kept\n\"n\": \"<data.u.n>\"}\n// mox: end\n");
    try put(io, &tmp, "repo/src/bad.json", "// mox: for id in \"data/ids.toml\" into \"bad-<id.slug>.json\"\n// a comment\n{\"id\": \"<id.slug>\",}\n// mox: end\n");
    if (builtin.os.tag != .windows) {
        try put(io, &tmp, "repo/src/s.json", "// mox: for id in \"data/ids.toml\" into \"s-<id.slug>.json\"\n{\"s\": \"<secret:cmd:printf \\\"%s\\\" 'p\\\"w'>\"}\n// mox: end\n");
    }
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);

    try std.testing.expectEqualStrings("{\"q\": \"x\\\"y\\\\z\", \"n\": 5}\n", try read(io, a, try c.homePath("id-a.json")));
    try std.testing.expectEqualStrings("{\"q\": \"x\\\"y\\\\z\", // kept\n\"n\": 5}\n", try read(io, a, try c.homePath("j-a.jsonc")));
    if (builtin.os.tag != .windows) {
        try std.testing.expectEqualStrings("{\"s\": \"p\\\"w\"}\n", try read(io, a, try c.homePath("s-a.json")));
    }
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/bad-a.json"), "composed output line 1 from src/bad.json"));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try c.homePath("bad-a.json"), .{}));
    const st = try c.run(&.{ "mox", "status" });
    try std.testing.expect(lineHasBoth(st.out, try tilde(a, "ERROR    ~/bad-a.json"), "src/bad.json"));
}

test "generator: a JSON template types a bare capture and a whole-string loop capture" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"s\"\nb = \"1\"\nq = \"1\"\n[[ids]]\nslug = \"i\"\nb = 1\nq = 1\n[[ids]]\nslug = \"t\"\nb = true\nq = true\n");
    try put(io, &tmp, "repo/src/g.json", "// mox: for id in \"data/ids.toml\" into \"id-<id.slug>.json\"\n{\"bare\": <id.b>, \"quoted\": \"<id.q>\"}\n// mox: end\n");
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("{\"bare\": \"1\", \"quoted\": \"1\"}\n", try read(io, a, try c.homePath("id-s.json")));
    try std.testing.expectEqualStrings("{\"bare\": 1, \"quoted\": 1}\n", try read(io, a, try c.homePath("id-i.json")));
    try std.testing.expectEqualStrings("{\"bare\": true, \"quoted\": true}\n", try read(io, a, try c.homePath("id-t.json")));
}

test "commit: a named .moxignore'd path whose source left the tree is left alone" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/src/.keep", "k\n");
    try put(io, &tmp, "repo/src/.gone", "g\n");
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try tmp.dir.deleteFile(io, "repo/src/.gone");
    try put(io, &tmp, "repo/.moxignore", ".gone\n");
    const live = try c.homePath(".gone");
    const r = try c.run(&.{ "mox", "commit", "--yes", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "matched by .moxignore, left alone") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "released") == null);
    try std.testing.expect((try testutil.hasRecord(c, live, .file)));
}

test "status: a partial target whose live file does not parse gives its location" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/src/p.toml", "# mox: own a\na = 1\n");
    const c = try cliSetup(a, io, &tmp);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath("p.toml"), .data = "a = = 1\n" });
    const st = try c.run(&.{ "mox", "status" });
    try std.testing.expect(lineHasBoth(st.out, try tilde(a, "ERROR    ~/p.toml"), try tilde(a, "live ~/p.toml:1:5: does not parse as toml")));
}

test "generator: a JSON template's string row value expands its own captures, a secret included" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\ndir = \"<machine.os>/bin\"\ntok = \"<secret:cmd:printf hunter2>\"\nbd = \"<machine.os>/b\"\nbt = \"<secret:cmd:printf hunter3>\"\n");
    try put(io, &tmp, "repo/src/g.json", "// mox: for id in \"data/ids.toml\" into \"id-<id.slug>.json\"\n{\"dir\": \"<id.dir>\", \"tok\": \"<id.tok>\", \"bd\": <id.bd>, \"bt\": <id.bt>}\n// mox: end\n");
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    const os = @tagName(builtin.os.tag);
    const want = try std.fmt.allocPrint(a, "{{\"dir\": \"{s}/bin\", \"tok\": \"hunter2\", \"bd\": \"{s}/b\", \"bt\": \"hunter3\"}}\n", .{ if (std.mem.eql(u8, os, "macos")) "darwin" else os, if (std.mem.eql(u8, os, "macos")) "darwin" else os });
    try std.testing.expectEqualStrings(want, try read(io, a, try c.homePath("id-a.json")));
    // The secret is kept out of mox's own content cache.
    try std.testing.expect((try testutil.dumpOf(c)).path(try c.homePath("id-a.json")).?.file.?.cache == null);
}

test "generator: a literal duplicate key is passed as written, one a key capture made is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\nk = \"x\"\n");
    try put(io, &tmp, "repo/src/lit.json", "// mox: for id in \"data/ids.toml\" into \"lit-<id.slug>.json\"\n{\"a\": 1, \"a\": 2}\n// mox: end\n");
    try put(io, &tmp, "repo/src/cap.json", "// mox: for id in \"data/ids.toml\" into \"cap-<id.slug>.json\"\n{\"<id.k>\": 1, \"x\": 2}\n// mox: end\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqualStrings("{\"a\": 1, \"a\": 2}\n", try read(io, a, try c.homePath("lit-a.json")));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/cap-a.json"), "duplicate key"));
}

test "attributes: a symlink takes no directive key, whatever its key; its directives live in its head" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"l.json\"]\nsymlink = true\nwhen = \"os=plan9\"\n");
    try put(io, &tmp, "repo/src/l.json", "/etc/hosts\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/l.json"), "when is a directive key, which a symlink takes as a head directive in its source"));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try c.homePath("l.json"), .{ .follow_symlinks = false }));
}

/// Flag each of `keys` `symlink = true` in the fixture repo's attributes.
fn putSymlinkAttrs(io: Io, a: std.mem.Allocator, tmp: *std.testing.TmpDir, keys: []const []const u8) !void {
    var attrs: std.ArrayList(u8) = .empty;
    for (keys) |k| try attrs.print(a, "[\"{s}\"]\nsymlink = true\n\n", .{k});
    try put(io, tmp, "repo/.mox/attributes.toml", attrs.items);
}

/// The target of the link at `key` under `c`'s HOME, or null when no link
/// sits there.
fn linkAt(io: Io, a: std.mem.Allocator, c: Cli, key: []const u8) !?[]const u8 {
    const path = try c.homePath(key);
    if (!isSymlink(io, path)) return null;
    return try linkTarget(io, a, path);
}

test "symlink: a binary-extension key's head when gates its link, as any key's does" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{ "off.png", "on.png" });
    try put(io, &tmp, "repo/src/off.png", "# mox: when os=linux\n/tmp/mox-off\n");
    try put(io, &tmp, "repo/src/on.png", "# mox: when os=darwin\n/tmp/mox-on\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });

    const st = try c.run(&.{ "mox", "status" });
    try std.testing.expect(lineHasBoth(st.out, "GATED", try tilde(a, "~/off.png")));
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "skipped ~/off.png (axis-gated off)")) != null);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try c.homePath("off.png"), .{ .follow_symlinks = false }));
    try std.testing.expectEqualStrings("/tmp/mox-on", (try linkAt(io, a, c, "on.png")).?);
}

test "symlink: a capture in a binary-extension key's target expands" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{"icon.png"});
    try put(io, &tmp, "repo/src/icon.png", "<machine.home>/real-icon\n");
    const c = try cliSetup(a, io, &tmp);

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/real-icon", .{c.home}), (try linkAt(io, a, c, "icon.png")).?);
}

test "symlink: a shell-keyed target takes a capture as plain text, a space in HOME included" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{ "run.sh", "x.fish", "x.ps1" });
    for ([_][]const u8{ "run.sh", "x.fish", "x.ps1" }) |k| {
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}", .{k}), try std.fmt.allocPrint(a, "<machine.home>/bin/{s}\n", .{k}));
    }
    const plain = try cliSetup(a, io, &tmp);
    const spaced = try std.fs.path.join(a, &.{ plain.root, "my home" });
    try Io.Dir.cwd().createDirPath(io, spaced);
    const c = try plain.otherHome(spaced);

    const r = try c.run(&.{ "mox", "apply" });
    if (r.rc != 0) {
        std.debug.print("{s}\n{s}\n", .{ r.out, r.err });
        return error.Refused;
    }
    for ([_][]const u8{ "run.sh", "x.fish", "x.ps1" }) |k| {
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/bin/{s}", .{ spaced, k }), (try linkAt(io, a, c, k)).?);
    }
}

test "symlink: an axis overlay is an alternative link target, whatever the key" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const keys = [_][]const u8{ "mylink", "thing.xyz", "conf.toml", "x.json", "run.sh" };
    const overlays = [_][]const u8{ "os=darwin", "os=darwin", "os=darwin.toml", "os=darwin.json", "os=darwin.sh" };
    try putSymlinkAttrs(io, a, &tmp, &keys);
    for (keys, overlays) |k, o| {
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}", .{k}), "/tmp/mox-base\n");
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}.d/{s}", .{ k, o }), try std.fmt.allocPrint(a, "/tmp/mox-darwin-{s}\n", .{k}));
    }
    const mac = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const lin = try (try testutil.setup(a, io, &tmp, .{ .os = "linux" })).otherMachine("linux");

    const r = try mac.run(&.{ "mox", "apply" });
    if (r.rc != 0) {
        std.debug.print("{s}\n{s}\n", .{ r.out, r.err });
        return error.Refused;
    }
    try std.testing.expectEqual(@as(u8, 0), (try lin.run(&.{ "mox", "apply" })).rc);
    for (keys) |k| {
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "/tmp/mox-darwin-{s}", .{k}), (try linkAt(io, a, mac, k)).?);
        try std.testing.expectEqualStrings("/tmp/mox-base", (try linkAt(io, a, lin, k)).?);
    }
    try std.testing.expectEqual(@as(u8, 0), (try mac.run(&.{ "mox", "status" })).rc);
}

test "symlink: a binary-extension key with an overlay keeps linking the alternative it picks" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{"icon.png"});
    try put(io, &tmp, "repo/src/icon.png", "/tmp/mox-base\n");
    try put(io, &tmp, "repo/src/icon.png.d/os=darwin.png", "/tmp/mox-darwin\n");
    const mac = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const lin = try (try testutil.setup(a, io, &tmp, .{ .os = "linux" })).otherMachine("linux");

    try std.testing.expectEqual(@as(u8, 0), (try mac.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try lin.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("/tmp/mox-darwin", (try linkAt(io, a, mac, "icon.png")).?);
    try std.testing.expectEqualStrings("/tmp/mox-base", (try linkAt(io, a, lin, "icon.png")).?);
}

test "symlink: an alternative whose own head when is false falls back to a less specific one" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{ "icon.png", "mylink" });
    for ([_][]const u8{ "icon.png", "mylink" }) |k| {
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}", .{k}), "/tmp/mox-base\n");
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}.d/os=darwin", .{k}), "/tmp/mox-darwin\n");
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}.d/os=darwin+arch=sparc", .{k}), "# mox: when arch=sparc\n/tmp/mox-never\n");
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}.d/os=darwin+profile=work", .{k}), "# mox: when profile=home\n/tmp/mox-gated\n");
    }
    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "facts", "set", "profile", "work" })).rc);

    const r = try c.run(&.{ "mox", "apply" });
    if (r.rc != 0) {
        std.debug.print("{s}\n{s}\n", .{ r.out, r.err });
        return error.Refused;
    }
    // The most specific alternative here is the profile=work overlay, whose
    // own head is false: the os=darwin overlay is next.
    for ([_][]const u8{ "icon.png", "mylink" }) |k| {
        try std.testing.expectEqualStrings("/tmp/mox-darwin", (try linkAt(io, a, c, k)).?);
    }
    try put(io, &tmp, "repo/src/icon.png.d/os=darwin", "# mox: when profile=home\n/tmp/mox-darwin\n");
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("/tmp/mox-base", (try linkAt(io, a, c, "icon.png")).?);
}

test "symlink: a base's head when conditions the base alone, so an overlay links where it is off" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{ "icon.png", "mylink" });
    for ([_][]const u8{ "icon.png", "mylink" }) |k| {
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}", .{k}), "# mox: when os=linux\n/tmp/mox-linux\n");
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}.d/os=darwin.png", .{k}), "/tmp/mox-darwin\n");
    }
    const mac = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });
    const lin = try (try testutil.setup(a, io, &tmp, .{ .os = "linux" })).otherMachine("linux");
    const win = try (try testutil.setup(a, io, &tmp, .{ .os = "windows" })).otherMachine("windows");

    for ([_]Cli{ mac, lin, win }) |m| {
        const r = try m.run(&.{ "mox", "apply" });
        if (r.rc != 0) {
            std.debug.print("{s}\n{s}\n", .{ r.out, r.err });
            return error.Refused;
        }
    }
    for ([_][]const u8{ "icon.png", "mylink" }) |k| {
        try std.testing.expectEqualStrings("/tmp/mox-darwin", (try linkAt(io, a, mac, k)).?);
        try std.testing.expectEqualStrings("/tmp/mox-linux", (try linkAt(io, a, lin, k)).?);
        try std.testing.expect((try linkAt(io, a, win, k)) == null);
    }
}

test "symlink: a source with only axis overlays is planted as a link" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{ "icon.png", "mylink" });
    try put(io, &tmp, "repo/src/icon.png.d/os=darwin.png", "/tmp/mox-darwin\n");
    try put(io, &tmp, "repo/src/mylink.d/os=darwin", "<machine.home>/darwin\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });

    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("/tmp/mox-darwin", (try linkAt(io, a, c, "icon.png")).?);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/darwin", .{c.home}), (try linkAt(io, a, c, "mylink")).?);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "status" })).rc);
}

test "symlink: a structured key's head is read in the symlink's own marker" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{ "a.jsonc", "b.jsonc", "c.cmd" });
    try put(io, &tmp, "repo/src/a.jsonc", "# mox: when os=linux\n/tmp/mox-a\n");
    try put(io, &tmp, "repo/src/b.jsonc", "# mox: when os=darwin\n/tmp/mox-b\n");
    try put(io, &tmp, "repo/src/c.cmd", "rem mox: when os=linux\n/tmp/mox-c\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });

    const st = try c.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, st.out, "ERROR") == null);
    try std.testing.expect(lineHasBoth(st.out, "GATED", try tilde(a, "~/a.jsonc")));
    try std.testing.expect(lineHasBoth(st.out, "GATED", try tilde(a, "~/c.cmd")));
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect((try linkAt(io, a, c, "a.jsonc")) == null);
    try std.testing.expect((try linkAt(io, a, c, "c.cmd")) == null);
    try std.testing.expectEqualStrings("/tmp/mox-b", (try linkAt(io, a, c, "b.jsonc")).?);
}

test "symlink: no alternative applying here names every bad value in the gates that closed" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{"icon.png"});
    try put(io, &tmp, "repo/src/icon.png", "# mox: when os=macos\n/tmp/mox-base\n");
    try put(io, &tmp, "repo/src/icon.png.d/os=darwin.png", "# mox: when arch=x64 or os=macos\n/tmp/mox-darwin\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin", .arch = "aarch64" });

    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "skipped ~/icon.png (axis-gated off)")) != null);
    // Each bad value once, though two gates name one of them.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.err, "bad-axis-value os=macos"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.err, "bad-axis-value arch=x64"));
    try std.testing.expect((try linkAt(io, a, c, "icon.png")) == null);
}

test "symlink: own, disown or check in a symlink's head is that file's error, whatever its key, and the run goes on" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const heads = [_][]const u8{ "# mox: own foo\n", "# mox: disown foo\n", "# mox: check \"true\"\n", "# mox: check true\n" };
    const keys = [_][]const u8{ "mylink", "icon.png", "x.json", "x.toml" };
    var names: std.ArrayList([]const u8) = .empty;
    for (heads, 0..) |head, i| for (keys) |k| {
        const name = try std.fmt.allocPrint(a, "h{d}{s}", .{ i, k });
        try names.append(a, name);
        try put(io, &tmp, try std.fmt.allocPrint(a, "repo/src/{s}", .{name}), try std.fmt.allocPrint(a, "{s}/tmp/mox-x\n", .{head}));
    };
    try putSymlinkAttrs(io, a, &tmp, names.items);
    try put(io, &tmp, "repo/src/.plain", "plain\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });

    const st = try c.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), st.rc);
    for (names.items) |n| {
        try std.testing.expect(lineHasBoth(st.out, try tilde(a, try std.fmt.allocPrint(a, "ERROR    ~/{s} ", .{n})), "own, disown and check do not apply to a symlink"));
    }
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expectEqualStrings("plain\n", try read(io, a, try c.homePath(".plain")));
    for (names.items) |n| {
        try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try c.homePath(n), .{ .follow_symlinks = false }));
    }
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "diff" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "commit", "--yes" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "facts" })).rc);
    const dr = try c.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, dr.out, "could not be read") == null);
}

test "symlink: an overlay's head is refused where its tuple matches, and nowhere else" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const repo_keys = [_][]const u8{ "a.png", "b.png", "c.png", "m.png", "x.lua", "bl.png", "p.png" };
    try putSymlinkAttrs(io, a, &tmp, &repo_keys);
    try put(io, &tmp, "repo/src/a.png", "/tmp/mox-a\n");
    try put(io, &tmp, "repo/src/a.png.d/os=darwin.png", "# mox: own a\n/tmp/mox-d\n");
    try put(io, &tmp, "repo/src/b.png", "/tmp/mox-b\n");
    try put(io, &tmp, "repo/src/b.png.d/os=darwin.png", "# mox: check \"true\"\n/tmp/mox-d\n");
    try put(io, &tmp, "repo/src/c.png", "/tmp/mox-c\n");
    try put(io, &tmp, "repo/src/c.png.d/os=darwin.png", "# mox: disown a\n/tmp/mox-d\n");
    // Matched but outranked by the more specific overlay: still read.
    try put(io, &tmp, "repo/src/m.png", "/tmp/mox-m\n");
    try put(io, &tmp, "repo/src/m.png.d/os=darwin.png", "# mox: own a\n/tmp/mox-d\n");
    try put(io, &tmp, "repo/src/m.png.d/os=darwin+arch=aarch64.png", "/tmp/mox-d-arm\n");
    // `--` is a `.lua` key's marker, so this gate would land in the target.
    try put(io, &tmp, "repo/src/x.lua", "/tmp/mox-x\n");
    try put(io, &tmp, "repo/src/x.lua.d/os=darwin", "# mox: when os=linux\n/tmp/mox-d\n");
    try put(io, &tmp, "repo/src/bl.png.d/os=linux.png", "/tmp/mox-bl\n");
    try put(io, &tmp, "repo/src/bl.png.d/os=darwin.png", "# mox: own a\n/tmp/mox-d\n");
    try put(io, &tmp, "repo/src/p.png", "/tmp/mox-p\n");
    try put(io, &tmp, "repo/src/.plain", "plain\n");
    const private_files = [_][2][]const u8{
        .{ "p.png.d/os=darwin.png", "# mox: own a\n/tmp/mox-pd\n" },
        .{ "pl.png", "/tmp/mox-pl\n" },
        .{ "pl.png.d/os=darwin.png", "# mox: own a\n/tmp/mox-pd\n" },
        .{ ".mox/attributes.toml", "[\"pl.png\"]\nsymlink = true\n" },
    };
    const mac = try testutil.setup(a, io, &tmp, .{ .os = "darwin", .arch = "aarch64" });
    const lin = try (try testutil.setup(a, io, &tmp, .{ .os = "linux", .arch = "aarch64" })).otherMachine("linux");
    for ([_]Cli{ mac, lin }) |m| {
        try testutil.markState(m);
        for (private_files) |f| {
            const path = try std.fs.path.join(a, &.{ m.state, "private", f[0] });
            try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(path).?);
            try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = f[1] });
        }
    }

    // Where no overlay of theirs matches, each links its base as before.
    const r = try lin.run(&.{ "mox", "apply" });
    if (r.rc != 0) {
        std.debug.print("{s}\n{s}\n", .{ r.out, r.err });
        return error.Refused;
    }
    const want = [_][2][]const u8{
        .{ "a.png", "/tmp/mox-a" }, .{ "b.png", "/tmp/mox-b" },   .{ "c.png", "/tmp/mox-c" },
        .{ "m.png", "/tmp/mox-m" }, .{ "x.lua", "/tmp/mox-x" },   .{ "bl.png", "/tmp/mox-bl" },
        .{ "p.png", "/tmp/mox-p" }, .{ "pl.png", "/tmp/mox-pl" },
    };
    for (want) |kv| try std.testing.expectEqualStrings(kv[1], (try linkAt(io, a, lin, kv[0])).?);
    try std.testing.expectEqual(@as(u8, 0), (try lin.run(&.{ "mox", "status" })).rc);

    // Where one matches, that file is refused, naming the overlay; the run
    // goes on.
    const st = try mac.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), st.rc);
    const ra = try mac.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), ra.rc);
    try std.testing.expectEqualStrings("plain\n", try read(io, a, try mac.homePath(".plain")));
    const own = ": own, disown and check do not apply to a symlink";
    const wrong = ": a head directive or whole-file gate is spelled with a comment marker other than this file's own";
    const refused = [_][2][]const u8{
        .{ "a.png", "/repo/src/a.png.d/os=darwin.png" ++ own },
        .{ "b.png", "/repo/src/b.png.d/os=darwin.png" ++ own },
        .{ "c.png", "/repo/src/c.png.d/os=darwin.png" ++ own },
        .{ "m.png", "/repo/src/m.png.d/os=darwin.png" ++ own },
        .{ "x.lua", "/repo/src/x.lua.d/os=darwin" ++ wrong },
        .{ "bl.png", "/repo/src/bl.png.d/os=darwin.png" ++ own },
        .{ "p.png", "/state/private/p.png.d/os=darwin.png" ++ own },
        .{ "pl.png", "/state/private/pl.png.d/os=darwin.png" ++ own },
    };
    for (refused) |kv| {
        try std.testing.expect(lineHasBoth(st.out, "ERROR", try tilde(a, try std.fmt.allocPrint(a, "~/{s}", .{kv[0]}))));
        try std.testing.expect(lineHasBoth(ra.err, try tilde(a, try std.fmt.allocPrint(a, "~/{s}: compose failed: OverlayHeadRefused", .{kv[0]})), ""));
        try std.testing.expect(std.mem.indexOf(u8, ra.err, kv[1]) != null);
        try std.testing.expect((try linkAt(io, a, mac, kv[0])) == null);
    }
}

test "facts: a symlink's gates are discovered in its own marker, in every alternative" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try putSymlinkAttrs(io, a, &tmp, &.{ "x.json", "y.png" });
    try put(io, &tmp, "repo/src/x.json", "# mox: when zzbase=work\n/tmp/mox-x\n");
    try put(io, &tmp, "repo/src/y.png.d/os=darwin.png", "# mox: when zzovl=yes\n<machine.zzcap>/y\n");
    const c = try testutil.setup(a, io, &tmp, .{ .os = "darwin" });

    const r = try c.run(&.{ "mox", "facts", "--report" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // The overlay is asked under both readings of its name, as compose
    // matches it under either.
    try std.testing.expect(std.mem.indexOf(u8, r.out, "zzbase: UNBOUND (1 source)\n" ++
        "zzcap: UNBOUND (1 source) -- asked when os=darwin and zzovl=yes or os=darwin.png and zzovl=yes\n" ++
        "zzovl: UNBOUND (1 source) -- asked when os=darwin or os=darwin.png\n") != null);
}

test "status and diff: a file a live generator no longer produces is shown as apply would remove it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"public\"\n[[ids]]\nslug = \"two\"\n[[ids]]\nslug = \"three\"\n");
    try put(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"Id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    const c = try cliSetup(a, io, &tmp);
    try std.testing.expectEqual(@as(u8, 0), (try c.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try c.homePath(".config/Id-three.inc"), .data = "k=three\nmine\n" });
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"public\"\n");

    const st = try c.run(&.{ "mox", "status" });
    try std.testing.expect(lineHasBoth(st.out, "STALE", try tilde(a, "~/.config/Id-two.inc (its generator no longer produces it)")));
    try std.testing.expect(lineHasBoth(st.out, "DRIFT", try tilde(a, "~/.config/Id-three.inc (its generator no longer produces it)")));
    const d = try c.run(&.{ "mox", "diff" });
    try std.testing.expect(std.mem.indexOf(u8, d.out, "-k=two") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "mine") == null);
    const dry = try c.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would remove ~/.config/Id-two.inc")) != null);
}

test "apply and status: an unreadable source is labelled the same way by both" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/src/.r", "r\n");
    try put(io, &tmp, "state/private/.secret", "s\n");
    const c = try cliSetup(a, io, &tmp);
    try testutil.markState(c);
    const src = try std.fs.path.join(a, &.{ c.state, "private", ".secret" });
    try Io.Dir.cwd().setFilePermissions(io, src, Io.File.Permissions.fromMode(0o000), .{});
    defer Io.Dir.cwd().setFilePermissions(io, src, Io.File.Permissions.fromMode(0o644), .{}) catch {};
    const st = try c.run(&.{ "mox", "status" });
    try std.testing.expect(lineHasBoth(st.out, try tilde(a, "~/.secret"), "compose failed: AccessDenied"));
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "~/.secret"), "compose failed: AccessDenied"));
}

test "captures in JSON: a default with raw or escaped quotes is one capture, in .json, .jsonc and a generator" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/src/raw.json", "{\"o\": \"<machine.nosuch | default \"z\">\"}\n");
    try put(io, &tmp, "repo/src/esc.json", "{\"o\": \"<machine.nosuch | default \\\"z\\\">\"}\n");
    try put(io, &tmp, "repo/src/raw.jsonc", "// c\n{\"o\": \"<machine.nosuch | default \"z\">\"}\n");
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try put(io, &tmp, "repo/src/g.json", "// mox: for id in \"data/ids.toml\" into \"g-<id.slug>.json\"\n{\"o\": \"<machine.nosuch | default \"z\">\"}\n// mox: end\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("{\"o\": \"z\"}\n", try read(io, a, try c.homePath("raw.json")));
    try std.testing.expectEqualStrings("{\"o\": \"z\"}\n", try read(io, a, try c.homePath("esc.json")));
    try std.testing.expectEqualStrings("// c\n{\"o\": \"z\"}\n", try read(io, a, try c.homePath("raw.jsonc")));
    try std.testing.expectEqualStrings("{\"o\": \"z\"}\n", try read(io, a, try c.homePath("g-a.json")));
}

test "generator: a leaf that does not parse names that a bare capture's default is a JSON string" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try put(io, &tmp, "repo/src/g.json", "// mox: for id in \"data/ids.toml\" into \"g-<id.slug>.json\"\n{\"n\": <id.nm | default \"null\">,}\n// mox: end\n");
    try put(io, &tmp, "repo/src/ok.json", "// mox: for id in \"data/ids.toml\" into \"ok-<id.slug>.json\"\n{\"n\": <id.nm | default \"null\">}\n// mox: end\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/g-a.json"), "a bare capture's default is written as a JSON string"));
    try std.testing.expectEqualStrings("{\"n\": \"null\"}\n", try read(io, a, try c.homePath("ok-a.json")));
}

test "generator: with a key capture, only a duplicate the capture made is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\nk = \"y\"\n");
    try put(io, &tmp, "repo/src/g.json", "// mox: for id in \"data/ids.toml\" into \"g-<id.slug>.json\"\n{\"<id.k>\": 1, \"a\": 1, \"a\": 2}\n// mox: end\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("{\"y\": 1, \"a\": 1, \"a\": 2}\n", try read(io, a, try c.homePath("g-a.json")));
}

test "generator: each file is checked in the format its own path names, its jsonc attribute honoured" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n[[ids]]\nslug = \"b\"\n");
    try put(io, &tmp, "repo/src/.config/g.jsonc", "// mox: for id in \"data/ids.toml\" into \"x-<id.slug>.json\"\n{\"k\": \"<id.slug>\" /* note */}\n// mox: end\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\".config/x-b.json\"]\nformat = \"jsonc\"\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/.config/x-a.json"), "set format = \"jsonc\" for [\".config/x-a.json\"] in .mox/attributes.toml"));
    try std.testing.expectEqualStrings("{\"k\": \"b\" /* note */}\n", try read(io, a, try c.homePath(".config/x-b.json")));
}

test "attributes: an ownership key where ownership is not possible is not allowed, a gate points to the head" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\"l.json\"]\nsymlink = true\nown = [\"a\"]\n\n[\".zshrc\"]\nown = [\"a\"]\n\n[\".bashrc\"]\nwhen = \"os=plan9\"\n");
    try put(io, &tmp, "repo/src/l.json", "/etc/hosts\n");
    try put(io, &tmp, "repo/src/.zshrc", "z\n");
    try put(io, &tmp, "repo/src/.bashrc", "b\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/l.json"), "own is not allowed on this target"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/.zshrc"), "own is not allowed on this target"));
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/.bashrc"), "when is a directive key, which only a strict-JSON target takes; write it as a head directive in the file"));
}

test "partial: a live YAML file with a repeated key is refused in fixed text, never written back" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/src/c.yaml", "# mox: own a\na: 1\n");
    const c = try cliSetup(a, io, &tmp);
    const live = try c.homePath("c.yaml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "a: 0\nb: hunter2\nb: 3\n" });
    const r = try c.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "ERROR   ~/c.yaml"), try tilde(a, "live ~/c.yaml:3:1: duplicate key <redacted>")));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "hunter2") == null);
    try std.testing.expectEqualStrings("a: 0\nb: hunter2\nb: 3\n", try read(io, a, live));
}

test "generator: a secret in the into path is a compose error naming its position, never a file name" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\ntok = \"<secret:cmd:printf hunter3>\"\n");
    try put(io, &tmp, "repo/src/d.inc", "# mox: for id in \"data/ids.toml\" into \"id-<secret:cmd:printf hunter2>.inc\"\nk=<id.slug>\n# mox: end\n");
    try put(io, &tmp, "repo/src/n.inc", "# mox: for id in \"data/ids.toml\" into \"n-<id.slug>-<id.tok>.inc\"\nk=<id.slug>\n# mox: end\n");
    const c = try cliSetup(a, io, &tmp);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(lineHasBoth(r.err, try tilde(a, "~/d.inc"), "SecretInGeneratedPath"));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "the into path's capture at column 4 resolves a secret") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "the into path's capture at column 13 resolves a secret") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "hunter") == null);
    var dir = try Io.Dir.cwd().openDir(io, c.home, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |e| try std.testing.expect(std.mem.indexOf(u8, e.name, "hunter") == null);
}

test "attributes: an entry that matches no source is a warning in status and apply" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(io, &tmp, "repo/src/.r", "r\n");
    try put(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try put(io, &tmp, "repo/src/.config/g.json", "// mox: for id in \"data/ids.toml\" into \"x-<id.slug>.json\"\n{}\n// mox: end\n");
    try put(io, &tmp, "repo/.mox/attributes.toml", "[\".config/x-a.json\"]\nformat = \"jsonc\"\n\n[\".gone\"]\nmode = \"0600\"\n\n[\".r\"]\nmode = \"0600\"\n");
    const c = try cliSetup(a, io, &tmp);
    const st = try c.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, st.out, "WARN    attributes entry [\".gone\"] matches no source") != null);
    try std.testing.expect(std.mem.indexOf(u8, st.out, "x-a.json\"] matches no source") == null);
    try std.testing.expect(std.mem.indexOf(u8, st.out, "[\".r\"] matches") == null);
    const r = try c.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "WARN    attributes entry [\".gone\"] matches no source") != null);
}
