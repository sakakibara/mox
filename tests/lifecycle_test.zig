const std = @import("std");
const builtin = @import("builtin");
const mox = @import("mox");

const Io = std.Io;

const exe_options = @import("exe_options");
const testutil = @import("testutil.zig");
const Harness = testutil.Harness;
const tilde = testutil.tilde;
const containsAnywhere = testutil.containsAnywhere;

fn setup(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, editor: ?[]const u8) !Harness {
    return testutil.setup(a, io, tmp, .{ .create_repo_src = true, .editor = editor });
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

fn chmodPath(a: std.mem.Allocator, path: []const u8, mode: u32) !void {
    const z = try a.dupeSentinel(u8, path, 0);
    _ = std.c.chmod(z.ptr, @intCast(mode));
}

/// Write an executable script at `sub` (relative to tmp) with mode 0o755.
/// `abs` is its absolute path, needed because std.c.chmod takes an absolute
/// NUL-terminated path.
fn writeExecScript(io: Io, tmp: *std.testing.TmpDir, sub: []const u8, content: []const u8, abs: []const u8) !void {
    if (std.fs.path.dirname(sub)) |parent| try tmp.dir.createDirPath(io, parent);
    try tmp.dir.writeFile(io, .{ .sub_path = sub, .data = content });
    if (builtin.os.tag == .windows) return; // no exec bit to set
    var zbuf: [4096]u8 = undefined;
    @memcpy(zbuf[0..abs.len], abs);
    zbuf[abs.len] = 0;
    _ = std.c.chmod(@ptrCast(&zbuf), 0o755);
}

/// What the stand-in editor recorded. `echo` ends the line; `printf` does not.
fn editedPath(recorded: []const u8) []const u8 {
    return std.mem.trimEnd(u8, recorded, "\r\n");
}

/// A stand-in $EDITOR that records the path it was handed, written in the
/// platform's own script dialect. Windows has no shebang, and a batch file is
/// not itself spawnable, so it goes through cmd -- which mox reaches because
/// $EDITOR may carry arguments (`code -w`), split on whitespace.
const FakeEditor = struct {
    /// What $EDITOR is set to.
    command: []const u8,

    fn install(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, root: []const u8, marker: []const u8) !FakeEditor {
        if (builtin.os.tag == .windows) {
            // PowerShell, not a batch file: cmd splits a batch parameter on '='
            // as well as on spaces, and an overlay is named `os=darwin`, so %1
            // would arrive cut at `os`.
            const abs = try std.fs.path.join(a, &.{ root, "fake-editor.ps1" });
            const body = try std.fmt.allocPrint(
                a,
                "Set-Content -LiteralPath '{s}' -NoNewline -Value $args[0]\r\n",
                .{marker},
            );
            try writeExecScript(io, tmp, "fake-editor.ps1", body, abs);
            return .{ .command = try std.fmt.allocPrint(a, "powershell -NoProfile -File {s}", .{abs}) };
        }
        const abs = try std.fs.path.join(a, &.{ root, "fake-editor.sh" });
        const body = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf '%s' \"$1\" > \"{s}\"\n", .{marker});
        try writeExecScript(io, tmp, "fake-editor.sh", body, abs);
        return .{ .command = abs };
    }

    /// An editor that REWRITES the file it opens, rather than only recording
    /// which one it was handed. `--apply` is only observable through a source
    /// that actually changed, so proving it needs an editor that edits.
    fn installWriter(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, root: []const u8, content: []const u8) !FakeEditor {
        if (builtin.os.tag == .windows) {
            const abs = try std.fs.path.join(a, &.{ root, "fake-writer.ps1" });
            // Backtick-n is LF, and -NoNewline suppresses the CRLF Set-Content
            // would otherwise append -- the composed bytes must not depend on
            // which platform ran the fixture.
            const body = try std.fmt.allocPrint(
                a,
                "Set-Content -LiteralPath $args[0] -NoNewline -Value \"{s}`n\"\r\n",
                .{content},
            );
            try writeExecScript(io, tmp, "fake-writer.ps1", body, abs);
            return .{ .command = try std.fmt.allocPrint(a, "powershell -NoProfile -File {s}", .{abs}) };
        }
        const abs = try std.fs.path.join(a, &.{ root, "fake-writer.sh" });
        const body = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf '{s}\\n' > \"$1\"\n", .{content});
        try writeExecScript(io, tmp, "fake-writer.sh", body, abs);
        return .{ .command = abs };
    }
};

test "edit --apply: the edit reaches the live file; without it the live file stays stale" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const editor = try FakeEditor.installWriter(a, io, &tmp, root, "first");

    const h = try setup(a, io, &tmp, editor.command);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "original\n");
    _ = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqualStrings("original\n", try read(io, a, try h.liveOf(".zshrc")));

    // Plain edit: the source moves, the live file deliberately does not.
    const plain = try h.run(&.{ "mox", "edit", ".zshrc" });
    try std.testing.expectEqual(@as(u8, 0), plain.rc);
    try std.testing.expectEqualStrings("first\n", try read(io, a, try h.srcOf(".zshrc")));
    try std.testing.expectEqualStrings("original\n", try read(io, a, try h.liveOf(".zshrc")));

    // --apply carries THIS edit the rest of the way, in one command: the
    // editor now writes different bytes, so a stale apply would show.
    _ = try FakeEditor.installWriter(a, io, &tmp, root, "second");
    const applied = try h.run(&.{ "mox", "edit", "--apply", ".zshrc" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);
    try std.testing.expectEqualStrings("second\n", try read(io, a, try h.srcOf(".zshrc")));
    try std.testing.expectEqualStrings("second\n", try read(io, a, try h.liveOf(".zshrc")));
}

test "diff: a drifted file shows its hunk, a clean file shows nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\nb\nc\n");

    // Apply writes the live file from the current source.
    _ = try h.run(&.{ "mox", "apply" });

    // No source change yet: diff is clean.
    const clean = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), clean.rc);
    try std.testing.expectEqualStrings("", clean.out);

    // Change the source so composed now differs from the live file.
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\nB\nc\n");
    const drifted = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), drifted.rc);
    try std.testing.expect(std.mem.indexOf(u8, drifted.out, "-b\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, drifted.out, "+B\n") != null);

    // --stat summarizes instead of printing hunks.
    const stat = try h.run(&.{ "mox", "diff", "--stat" });
    try std.testing.expectEqual(@as(u8, 0), stat.rc);
    try std.testing.expect(std.mem.indexOf(u8, stat.out, "+1 -1") != null);
}

test "diff: a file whose source now composes to nothing shows the live content as removed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/git/ids.inc", "# mox: for e in \"data/ids.toml\"\n[id]\n\tname = <e.k>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nk = \"one\"\n");
    _ = try h.run(&.{ "mox", "apply" });

    // The data empties: the source composes to nothing, so apply would remove
    // the file -- diff shows its live content on the removed side.
    try writeRepo(io, &tmp, "repo/data/ids.toml", "ids = []\n");
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "-\tname = one\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "+\tname = one\n") == null);
}

test "diff: a symlink source shows the link apply would plant or re-point, and nothing once it is in place" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/target-a\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    const live = try h.liveOf("lnk");
    const header = try std.fmt.allocPrint(a, "--- {s} (live)\n+++ {s} (composed)\n", .{ live, live });

    const fresh = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), fresh.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,0 +1,1 @@\n+symlink -> /nonexistent/target-a\n" }), fresh.out);

    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const same = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), same.rc);
    try std.testing.expectEqualStrings("", same.out);

    // The link mox planted is never shown: mox keeps no record of whether
    // its target held a secret.
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/target-b\n");
    const moved = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), moved.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,1 @@\n-" ++ mox.provenance.map.line_redaction ++ "\n+symlink -> /nonexistent/target-b\n" }), moved.out);
    const stat = try h.run(&.{ "mox", "diff", "--stat" });
    try std.testing.expectEqual(@as(u8, 0), stat.rc);
    try std.testing.expectEqualStrings(try tilde(a, " ~/lnk | +1 -1\n 1 file(s) changed, +1 -1\n"), stat.out);
}

test "diff: a link the user re-pointed, or a file, directory or FIFO where the link belongs, shows what apply --overwrite puts there" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/target-a\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const live = try h.liveOf("lnk");
    const header = try std.fmt.allocPrint(a, "--- {s} (live)\n+++ {s} (composed)\n", .{ live, live });
    const shown = try tilde(a, "~/lnk");

    try Io.Dir.cwd().deleteFile(io, live);
    try Io.Dir.cwd().symLink(io, "/nonexistent/mine", live, .{});
    try std.testing.expect(lineWith((try h.run(&.{ "mox", "status" })).out, "DRIFT", shown));
    const relinked = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), relinked.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,1 @@\n-" ++ mox.provenance.map.line_redaction ++ "\n+symlink -> /nonexistent/target-a\n" }), relinked.out);

    try Io.Dir.cwd().deleteFile(io, live);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "hello\nworld\n" });
    try std.testing.expect(lineWith((try h.run(&.{ "mox", "status" })).out, "DRIFT", shown));
    const file = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), file.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,2 +1,1 @@\n-hello\n-world\n+symlink -> /nonexistent/target-a\n" }), file.out);
    const stat = try h.run(&.{ "mox", "diff", "--stat" });
    try std.testing.expectEqualStrings(try tilde(a, " ~/lnk | +1 -2\n 1 file(s) changed, +1 -2\n"), stat.out);

    try Io.Dir.cwd().deleteFile(io, live);
    try writeRepo(io, &tmp, "home/lnk/inside.txt", "kept\n");
    try std.testing.expect(lineWith((try h.run(&.{ "mox", "status" })).out, "DRIFT", shown));
    const dir = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), dir.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,1 @@\n-directory\n+symlink -> /nonexistent/target-a\n" }), dir.out);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expectEqualStrings("/nonexistent/target-a", try linkTarget(io, a, live));
    try std.testing.expectEqualStrings("", (try h.run(&.{ "mox", "diff" })).out);

    try Io.Dir.cwd().deleteFile(io, live);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, live, 0), 0o644));
    var guard = try FifoGuard.start(a, io, live);
    defer guard.stop(io);
    const fifo = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), fifo.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,1 @@\n-named_pipe\n+symlink -> /nonexistent/target-a\n" }), fifo.out);
}

test "diff: a link target resolved from a secret is masked on both sides, and in a file printed before it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .extra_env = &.{.{ .name = "MOX_TEST_TOKEN", .value = "LINKSECRET77" }} });
    try writeRepo(io, &tmp, "repo/src/a.cfg", "a=1\n");
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/<secret:env:MOX_TEST_TOKEN>/x\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/<secret:env:MOX_TEST_TOKEN>/y\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("a.cfg"), .data = "a=1\ncopy=LINKSECRET77\n" });
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "LINKSECRET77") == null);
    try std.testing.expect(std.mem.indexOf(u8, d.err, "LINKSECRET77") == null);
    const red = mox.provenance.map.secret_redaction;
    try std.testing.expect(std.mem.indexOf(u8, d.out, "-copy=" ++ red ++ "\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "-" ++ mox.provenance.map.line_redaction ++ "\n+symlink -> /nonexistent/" ++ red ++ "/y\n") != null);
}

test "diff: a secret of several short lines in a link target after blank lines is masked on every line" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Lines this short are found by the target's provenance alone, which
    // must still name them once the blank lines before the target are gone.
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .extra_env = &.{.{ .name = "MOX_TEST_TOKEN", .value = "q1\nq2" }} });
    try writeRepo(io, &tmp, "repo/src/lnk", "\n\n/nonexistent/<secret:env:MOX_TEST_TOKEN>/x\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    const red = mox.provenance.map.secret_redaction;
    try std.testing.expect(std.mem.indexOf(u8, d.out, "@@ -1,0 +1,2 @@\n+symlink -> " ++ red ++ "\n+" ++ red ++ "\n") != null);
}

test "diff: a regular file's secret line is masked at its values as the file holds them, not as a link target holds them" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // `ab`, the first value trimmed, is no form of a file's: `tab` is left
    // as it is, and the line is shown in part. The JSON value is found by
    // its escaped form.
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .extra_env = &.{
        .{ .name = "MOX_TEST_A", .value = "  ab" },
        .{ .name = "MOX_TEST_B", .value = "longsecretvalue" },
        .{ .name = "MOX_TEST_Q", .value = "ab\"cd-quoted" },
    } });
    try writeRepo(io, &tmp, "repo/src/app.conf", "x=1\nv=<secret:env:MOX_TEST_A>/<secret:env:MOX_TEST_B>/tab\ny=1\n");
    try writeRepo(io, &tmp, "repo/src/app.json", "{\n  \"pw\": \"<secret:env:MOX_TEST_Q>\",\n  \"n\": 1\n}\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const conf = try h.liveOf("app.conf");
    const json = try h.liveOf("app.json");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = conf, .data = "x=1\nv=  ab/longsecretvalue/tab2\ny=1\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = json, .data = "{\n  \"pw\": \"ab\\\"cd-quoted-2\",\n  \"n\": 1\n}\n" });

    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    const red = mox.provenance.map.secret_redaction;
    const want = try std.fmt.allocPrint(a, "--- {s} (live)\n+++ {s} (composed)\n@@ -2,1 +2,1 @@\n-{s}\n+v={s}/{s}/tab\n" ++
        "--- {s} (live)\n+++ {s} (composed)\n@@ -2,1 +2,1 @@\n-  \"pw\": \"{s}\",\n+  \"pw\": \"{s}\",\n", .{ conf, conf, mox.provenance.map.line_redaction, red, red, json, json, red, red });
    try std.testing.expectEqualStrings(want, d.out);
}

test "diff: a live file it cannot read is reported, at a link's path as the link replacing it, and every other file still diffs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (std.c.geteuid() == 0) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/target-a\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/b.conf", "b\n");
    try writeRepo(io, &tmp, "repo/src/z.conf", "z\n");
    try writeRepo(io, &tmp, "home/lnk", "private\n");
    try writeRepo(io, &tmp, "home/b.conf", "mine\n");
    try chmodPath(a, try h.liveOf("lnk"), 0o000);
    try chmodPath(a, try h.liveOf("b.conf"), 0o000);

    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), d.rc);
    try std.testing.expect(std.mem.indexOf(u8, d.err, try tilde(a, "mox diff: ~/lnk: read failed: ")) != null);
    try std.testing.expect(std.mem.indexOf(u8, d.err, try tilde(a, "mox diff: ~/b.conf: read failed: ")) != null);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "@@ -1,1 +1,1 @@\n-file (unreadable)\n+symlink -> /nonexistent/target-a\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "+z\n") != null);
    const stat = try h.run(&.{ "mox", "diff", "--stat" });
    try std.testing.expectEqual(@as(u8, 0), stat.rc);
    try std.testing.expectEqualStrings(try tilde(a, " ~/lnk | +1 -1\n ~/z.conf | +1 -0\n 2 file(s) changed, +2 -1\n"), stat.out);
}

test "diff: a change between a file and a link shows when the file's text is the link's line" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/target-a\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    const live = try h.liveOf("lnk");
    const header = try std.fmt.allocPrint(a, "--- {s} (live)\n+++ {s} (composed)\n", .{ live, live });
    const stat_row = try tilde(a, " ~/lnk | +1 -1\n 1 file(s) changed, +1 -1\n");

    // A file where the link belongs.
    try writeRepo(io, &tmp, "home/lnk", "symlink -> /nonexistent/target-a\n");
    try std.testing.expect(lineWith((try h.run(&.{ "mox", "status" })).out, "DRIFT", try tilde(a, "~/lnk")));
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,1 @@\n-symlink -> /nonexistent/target-a\n+symlink -> /nonexistent/target-a\n" }), (try h.run(&.{ "mox", "diff" })).out);
    try std.testing.expectEqualStrings(stat_row, (try h.run(&.{ "mox", "diff", "--stat" })).out);

    // A file where the link mox planted is.
    try Io.Dir.cwd().deleteFile(io, live);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
    try writeRepo(io, &tmp, "repo/src/lnk", "symlink -> /nonexistent/target-a\n");
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,1 @@\n-" ++ mox.provenance.map.line_redaction ++ "\n+symlink -> /nonexistent/target-a\n" }), (try h.run(&.{ "mox", "diff" })).out);
    try std.testing.expectEqualStrings(stat_row, (try h.run(&.{ "mox", "diff", "--stat" })).out);
}

test "diff: a link apply leaves in place under a symlinked directory is reported, not diffed" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    try writeRepo(io, &tmp, "repo/src/dir/lnk", "/nonexistent/target-a\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"dir/lnk\"]\nsymlink = true\n");
    try tmp.dir.createDirPath(io, "elsewhere");
    try Io.Dir.cwd().symLink(io, try std.fs.path.join(a, &.{ h.root, "elsewhere" }), try h.liveOf("dir"), .{ .is_directory = true });

    // Planting goes through the symlinked directory, as apply does.
    const fresh = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(std.mem.indexOf(u8, fresh.out, "+symlink -> /nonexistent/target-a\n") != null);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    // Replacing the link there is refused, so diff shows apply's reason.
    try writeRepo(io, &tmp, "repo/src/dir/lnk", "/nonexistent/target-b\n");
    const moved = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), moved.rc);
    try std.testing.expectEqualStrings("", moved.out);
    try std.testing.expect(std.mem.indexOf(u8, moved.err, try tilde(a, "mox diff: ~/dir/lnk: left in place: a parent directory is a symlink\n")) != null);
    const forced = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expect(std.mem.indexOf(u8, forced.out, try tilde(a, "~/dir/lnk: left in place: a parent directory is a symlink")) != null);
    try std.testing.expectEqualStrings("/nonexistent/target-a", try linkTarget(io, a, try std.fs.path.join(a, &.{ h.root, "elsewhere", "lnk" })));

    // Composing to nothing, it is not removed there either.
    try writeRepo(io, &tmp, "repo/src/dir/lnk", "# mox: when os=linux\n/nonexistent/target-b\n");
    const gated = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), gated.rc);
    try std.testing.expectEqualStrings("", gated.out);
    try std.testing.expect(std.mem.indexOf(u8, gated.err, try tilde(a, "mox diff: ~/dir/lnk: left in place: a parent directory is a symlink\n")) != null);
    const kept = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, kept.out, try tilde(a, "~/dir/lnk: left in place: a parent directory is a symlink")) != null);
    try std.testing.expectEqualStrings("/nonexistent/target-a", try linkTarget(io, a, try std.fs.path.join(a, &.{ h.root, "elsewhere", "lnk" })));
}

test "diff: a file mox wrote whose source becomes a symlink shows the link replacing it, edited or not" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    try writeRepo(io, &tmp, "repo/src/lnk", "/nonexistent/target-a\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    const live = try h.liveOf("lnk");
    const header = try std.fmt.allocPrint(a, "--- {s} (live)\n+++ {s} (composed)\n", .{ live, live });
    const shown = try tilde(a, "~/lnk");

    // Edited, it is drift that apply keeps: diff shows what --overwrite puts
    // there, as for a drifted file.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "mine\n" });
    try std.testing.expect(lineWith((try h.run(&.{ "mox", "status" })).out, "DRIFT", shown));
    const edited = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), edited.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,1 @@\n-mine\n+symlink -> /nonexistent/target-a\n" }), edited.out);
    try std.testing.expectEqual(@as(u8, 1), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("mine\n", try read(io, a, live));

    // As mox wrote it, apply replaces it with the link.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "/nonexistent/target-a\n" });
    try std.testing.expect(lineWith((try h.run(&.{ "mox", "status" })).out, "OUTDATED", shown));
    const unedited = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), unedited.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,1 @@\n-/nonexistent/target-a\n+symlink -> /nonexistent/target-a\n" }), unedited.out);
    try std.testing.expectEqualStrings(try tilde(a, " ~/lnk | +1 -1\n 1 file(s) changed, +1 -1\n"), (try h.run(&.{ "mox", "diff", "--stat" })).out);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("/nonexistent/target-a", try linkTarget(io, a, live));
    try std.testing.expectEqualStrings("", (try h.run(&.{ "mox", "diff" })).out);
}

test "diff: a link mox planted whose source composes to nothing shows as removed, as a file does, and re-pointed or replaced by a file as --overwrite removes it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin", .extra_env = &.{.{ .name = "MOX_TEST_TOKEN", .value = "LINKSECRET77" }} });
    const planted = "/nonexistent/target-a\n";
    const gated = "# mox: when os=linux\n/nonexistent/target-a\n";
    try writeRepo(io, &tmp, "repo/src/f.conf", "hello\n");
    try writeRepo(io, &tmp, "repo/src/s.conf", "tok=<secret:env:MOX_TEST_TOKEN>\n");
    try writeRepo(io, &tmp, "repo/src/lnk", planted);
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"lnk\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/f.conf", "# mox: when os=linux\nhello\n");
    try writeRepo(io, &tmp, "repo/src/lnk", gated);
    const conf = try h.liveOf("f.conf");
    const live = try h.liveOf("lnk");
    const shown = try tilde(a, "~/lnk");
    const header = try std.fmt.allocPrint(a, "--- {s} (live)\n+++ {s} (composed)\n", .{ live, live });
    const conf_gone = try std.fmt.allocPrint(a, "--- {s} (live)\n+++ {s} (composed)\n@@ -1,1 +1,0 @@\n-hello\n", .{ conf, conf });
    const link_gone = try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,0 @@\n-" ++ mox.provenance.map.line_redaction ++ "\n" });

    // As mox planted it, apply removes the link, as it removes the file.
    try std.testing.expect(lineWith((try h.run(&.{ "mox", "status" })).out, "STALE", shown));
    const both = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), both.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ conf_gone, link_gone }), both.out);
    try std.testing.expectEqualStrings(try tilde(a, " ~/f.conf | +0 -1\n ~/lnk | +0 -1\n 2 file(s) changed, +0 -2\n"), (try h.run(&.{ "mox", "diff", "--stat" })).out);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(!exists(io, conf));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, live, .{ .follow_symlinks = false }));
    try std.testing.expectEqualStrings("", (try h.run(&.{ "mox", "diff" })).out);

    // Re-pointed, the link is drift that apply keeps, and diff shows what
    // --overwrite does there: it removes the link.
    try writeRepo(io, &tmp, "repo/src/lnk", planted);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/lnk", gated);
    try Io.Dir.cwd().deleteFile(io, live);
    try Io.Dir.cwd().symLink(io, "/nonexistent/mine", live, .{});
    try std.testing.expect(lineWith((try h.run(&.{ "mox", "status" })).out, "DRIFT", shown));
    const repointed = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), repointed.rc);
    try std.testing.expectEqualStrings(link_gone, repointed.out);
    try std.testing.expectEqual(@as(u8, 1), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("/nonexistent/mine", try linkTarget(io, a, live));
    try std.testing.expectEqualStrings(link_gone, (try h.run(&.{ "mox", "diff" })).out);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, live, .{ .follow_symlinks = false }));
    try std.testing.expectEqualStrings("", (try h.run(&.{ "mox", "diff" })).out);

    // So is a file in its place, masked as any live file is.
    try writeRepo(io, &tmp, "repo/src/lnk", planted);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/lnk", gated);
    try Io.Dir.cwd().deleteFile(io, live);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "mine=LINKSECRET77\n" });
    try std.testing.expect(lineWith((try h.run(&.{ "mox", "status" })).out, "DRIFT", shown));
    const file = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), file.rc);
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ header, "@@ -1,1 +1,0 @@\n-mine=" ++ mox.provenance.map.secret_redaction ++ "\n" }), file.out);
    try std.testing.expect(std.mem.indexOf(u8, file.err, "LINKSECRET77") == null);
    try std.testing.expectEqualStrings(try tilde(a, " ~/lnk | +0 -1\n 1 file(s) changed, +0 -1\n"), (try h.run(&.{ "mox", "diff", "--stat" })).out);
    try std.testing.expectEqual(@as(u8, 1), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("mine=LINKSECRET77\n", try read(io, a, live));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(!exists(io, live));
    try std.testing.expectEqualStrings("", (try h.run(&.{ "mox", "diff" })).out);
}

test "diff --color=always colors +/- lines; --color=never and the non-TTY default do not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\nb\nc\n");
    _ = try h.run(&.{ "mox", "apply" });
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\nB\nc\n");

    const colored = try h.run(&.{ "mox", "diff", "--color=always" });
    try std.testing.expectEqual(@as(u8, 0), colored.rc);
    try std.testing.expect(std.mem.indexOf(u8, colored.out, "\x1b[31m") != null);
    try std.testing.expect(std.mem.indexOf(u8, colored.out, "\x1b[32m") != null);

    const never = try h.run(&.{ "mox", "diff", "--color=never" });
    try std.testing.expectEqual(@as(u8, 0), never.rc);
    try std.testing.expect(std.mem.indexOf(u8, never.out, "\x1b[") == null);

    // The harness's captured stdout is not a real TTY, so the default `auto`
    // flag stays off with no `--color` given at all.
    const default = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), default.rc);
    try std.testing.expect(std.mem.indexOf(u8, default.out, "\x1b[") == null);
}

test "status: an ignored tracked file is not reported" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/oldtool/conf", "x\n");
    try writeRepo(io, &tmp, "repo/.moxignore", ".config/oldtool/\n");

    const r = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "oldtool") == null);
}

test "status: a path argument limits output to that file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\n");
    try writeRepo(io, &tmp, "repo/src/.bashrc", "b\n");

    const live = try h.liveOf(".zshrc");
    const r = try h.run(&.{ "mox", "status", live });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, ".zshrc") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, ".bashrc") == null);

    // No-arg behavior is unchanged: both files are reported.
    const all = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, all.out, ".zshrc") != null);
    try std.testing.expect(std.mem.indexOf(u8, all.out, ".bashrc") != null);
}

test "status: an unmanaged path argument exits non-zero reporting not managed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\n");

    const nope = try h.liveOf(".nope");
    const r = try h.run(&.{ "mox", "status", nope });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not managed") != null);
}

test "status: no probe-log section when the run probed no tool= or env= name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\n");

    const r = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "probed:") == null);
}

test "status: the tool probe log names every tool= name this run asked, misses highlighted" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const bin_dir = try std.fs.path.join(a, &.{ root, "bin" });
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/fd", .data = "" });

    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{.{ .name = "PATH", .value = bin_dir }},
    });
    try writeRepo(io, &tmp, "repo/src/.has-fd", "# mox: when tool=fd\nyes\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.has-hedrr", "# mox: when tool=hedrr\nyes\n# mox: end\n");

    const r = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "tool probed: fd present, hedrr ABSENT\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "env probed:") == null);
}

test "status: the env probe log names every env= name this run asked, misses highlighted" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{.{ .name = "MOX_STATUS_PROBE_VAR", .value = "1" }},
    });
    try writeRepo(io, &tmp, "repo/src/.has-var", "# mox: when env=MOX_STATUS_PROBE_VAR\nyes\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.no-var", "# mox: when env=MOX_STATUS_PROBE_TYPO\nyes\n# mox: end\n");

    const r = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(
        u8,
        r.out,
        "env probed: MOX_STATUS_PROBE_TYPO ABSENT, MOX_STATUS_PROBE_VAR present\n",
    ) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "tool probed:") == null);
}

test "status: a run probing both axes prints tool then env under one blank-line lead-in" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const bin_dir = try std.fs.path.join(a, &.{ root, "bin" });
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/fd", .data = "" });

    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{
            .{ .name = "PATH", .value = bin_dir },
            .{ .name = "MOX_STATUS_PROBE_VAR", .value = "1" },
        },
    });
    try writeRepo(io, &tmp, "repo/src/.has-fd", "# mox: when tool=fd\nyes\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.has-hedrr", "# mox: when tool=hedrr\nyes\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.has-var", "# mox: when env=MOX_STATUS_PROBE_VAR\nyes\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.no-var", "# mox: when env=MOX_STATUS_PROBE_TYPO\nyes\n# mox: end\n");

    const r = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(
        u8,
        r.out,
        "\ntool probed: fd present, hedrr ABSENT\n" ++
            "env probed: MOX_STATUS_PROBE_TYPO ABSENT, MOX_STATUS_PROBE_VAR present\n",
    ) != null);
}

test "status: no unbound-facts section when the repo has no dimensions" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\n");

    const r = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "unbound facts:") == null);
}

test "status: an unbound, unconditioned dimension gets its own section with provenance, after the probe log" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.gitconfig", "# mox: when profile=work\n[core]\n\tx = 1\n# mox: end\n");

    const r = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "\nunbound facts:\n  profile (1 source)\n") != null);
}

test "status: a bound fact is never listed as unbound" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.gitconfig", "# mox: when profile=work\n[core]\n\tx = 1\n# mox: end\n");
    try tmp.dir.createDirPath(io, "home/.config/mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/mox/facts.toml", .data = "profile = \"work\"\n" });

    const r = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "unbound facts:") == null);
}

test "diff: a path argument limits the stat summary to that file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\nb\nc\n");
    try writeRepo(io, &tmp, "repo/src/.bashrc", "x\ny\nz\n");
    _ = try h.run(&.{ "mox", "apply" });

    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\nB\nc\n");
    try writeRepo(io, &tmp, "repo/src/.bashrc", "x\nY\nz\n");

    const live = try h.liveOf(".zshrc");
    const r = try h.run(&.{ "mox", "diff", "--stat", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, ".zshrc") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, ".bashrc") == null);
}

test "diff: an unmanaged path argument exits non-zero reporting not managed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\n");

    const nope = try h.liveOf(".nope");
    const r = try h.run(&.{ "mox", "diff", nope });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not managed") != null);
}

test "__complete: the managed-file dynamic resolver offers every managed live path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\n");
    try writeRepo(io, &tmp, "repo/src/.bashrc", "b\n");

    const r = try h.run(&.{ "mox", "__complete", "status", "" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const zshrc = try h.liveOf(".zshrc");
    const bashrc = try h.liveOf(".bashrc");
    try std.testing.expect(std.mem.indexOf(u8, r.out, zshrc) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, bashrc) != null);
}

test "edit: base name launches $EDITOR on the source; unmanaged errors with a candidate" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const marker = try std.fs.path.join(a, &.{ root, "edited-path" });
    const editor = try FakeEditor.install(a, io, &tmp, root, marker);

    const h = try setup(a, io, &tmp, editor.command);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "hello\n");

    const r = try h.run(&.{ "mox", "edit", ".zshrc" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    // The editor was invoked with the absolute source path.
    const edited = editedPath(try read(io, a, marker));
    const src_abs = try h.srcOf(".zshrc");
    try std.testing.expectEqualStrings(src_abs, edited);

    // An unmanaged name errors and reports the candidate source path.
    const miss = try h.run(&.{ "mox", "edit", ".nope" });
    try std.testing.expectEqual(@as(u8, 1), miss.rc);
    try std.testing.expect(std.mem.indexOf(u8, miss.err, "not managed") != null);
}

test "edit: --axis resolves the matching overlay file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const marker = try std.fs.path.join(a, &.{ root, "edited-path" });
    const editor = try FakeEditor.install(a, io, &tmp, root, marker);

    const h = try setup(a, io, &tmp, editor.command);
    try writeRepo(io, &tmp, "repo/src/.gitconfig", "[user]\n");
    try writeRepo(io, &tmp, "repo/src/.gitconfig.d/os=darwin", "[user]\n  name = mac\n");

    const r = try h.run(&.{ "mox", "edit", ".gitconfig", "--axis", "os=darwin" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const edited = editedPath(try read(io, a, marker));
    const overlay_abs = try h.srcOf(".gitconfig.d/os=darwin");
    try std.testing.expectEqualStrings(overlay_abs, edited);
}

test "edit --axis: a dotted hostname value names its own overlay" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const marker = try std.fs.path.join(a, &.{ root, "edited-path" });
    const editor = try FakeEditor.install(a, io, &tmp, root, marker);

    const h = try setup(a, io, &tmp, editor.command);
    try writeRepo(io, &tmp, "repo/src/.gitconfig", "[user]\n");
    // Both overlays are needed to discriminate: with only the dotted one,
    // reading the tuple as a filename strips `.local` on BOTH sides and the
    // wrong reading still finds it. The sibling is what the stripped reading
    // resolves to, so opening it is the failure this pins.
    try writeRepo(io, &tmp, "repo/src/.gitconfig.d/hostname=studio", "[user]\n  name = stripped\n");
    try writeRepo(io, &tmp, "repo/src/.gitconfig.d/hostname=studio.local", "[user]\n  name = studio\n");

    const r = try h.run(&.{ "mox", "edit", ".gitconfig", "--axis", "hostname=studio.local" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const edited = editedPath(try read(io, a, marker));
    const overlay_abs = try h.srcOf(".gitconfig.d/hostname=studio.local");
    try std.testing.expectEqualStrings(overlay_abs, edited);
}

test "export --facts: every way the file can be wrong names the file and the key" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "x = 1\n");
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });

    // A reserved name: the user named this file, so the message must too,
    // rather than the generic "facts.toml" label the diagnostic carries.
    try writeRepo(io, &tmp, "reserved.toml", "tool = \"x\"\n");
    const reserved = try std.fs.path.join(a, &.{ h.root, "reserved.toml" });
    const r1 = try h.run(&.{ "mox", "export", "--facts", reserved, out });
    try std.testing.expectEqual(@as(u8, 2), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.err, "reserved.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r1.err, "\"tool\"") != null);

    // A directory is not a facts file; the absence guard only checked existence.
    const dir = try std.fs.path.join(a, &.{ h.root, "adir" });
    try Io.Dir.cwd().createDirPath(io, dir);
    const r2 = try h.run(&.{ "mox", "export", "--facts", dir, out });
    try std.testing.expectEqual(@as(u8, 2), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, r2.err, "is a directory") != null);

    // A non-string row binds nothing, so a gate naming it never matches --
    // which composes a tree missing whole regions if nobody says so.
    try writeRepo(io, &tmp, "nonstr.toml", "profile = 42\n");
    const nonstr = try std.fs.path.join(a, &.{ h.root, "nonstr.toml" });
    const r3 = try h.run(&.{ "mox", "export", "--facts", nonstr, out });
    try std.testing.expectEqual(@as(u8, 0), r3.rc);
    try std.testing.expect(std.mem.indexOf(u8, r3.err, "profile") != null);
    try std.testing.expect(std.mem.indexOf(u8, r3.err, "not a string") != null);

    // Malformed TOML, and a file that cannot be read, name the file too.
    try writeRepo(io, &tmp, "broken.toml", "profile = \n");
    const broken = try std.fs.path.join(a, &.{ h.root, "broken.toml" });
    const r4 = try h.run(&.{ "mox", "export", "--facts", broken, out });
    try std.testing.expectEqual(@as(u8, 2), r4.rc);
    try std.testing.expect(std.mem.indexOf(u8, r4.err, "broken.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r4.err, "not valid TOML") != null);
    if (builtin.os.tag != .windows and std.c.getuid() != 0) {
        try writeRepo(io, &tmp, "sealed.toml", "profile = \"work\"\n");
        const sealed = try std.fs.path.join(a, &.{ h.root, "sealed.toml" });
        try chmodPath(a, sealed, 0o000);
        defer chmodPath(a, sealed, 0o644) catch {};
        const r5 = try h.run(&.{ "mox", "export", "--facts", sealed, out });
        try std.testing.expectEqual(@as(u8, 2), r5.rc);
        try std.testing.expect(std.mem.indexOf(u8, r5.err, "sealed.toml") != null);
    }
}

test "export --facts: a path that is not there refuses instead of composing factless" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.mailrc", "# mox: when profile=work\nfrom = <machine.email>\n# mox: end\n");

    // Tolerating this would compose every gate false and report success --
    // a mistyped path that silently bakes the wrong tree.
    const missing = try std.fs.path.join(a, &.{ h.root, "no-such-facts.toml" });
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", "--facts", missing, out });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "no facts file at") != null);
    try std.testing.expect(!exists(io, out));
}

test "export: <out> and --facts expand a tilde, and refuse the spellings that cannot" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.mailrc", "# mox: when profile=work\nfrom = me\n# mox: end\n");
    try writeRepo(io, &tmp, "home/myfacts.toml", "profile = \"work\"\n");

    // A shell expands a bare tilde, but a quoted one, a PowerShell argument
    // and a non-shell caller all deliver it verbatim -- and the run's cwd is
    // HOME here, so a literal `~` directory would land beside the facts file.
    const r = try h.run(&.{ "mox", "export", "--facts", "~/myfacts.toml", "~/baked" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try h.liveOf("~")));
    try std.testing.expectEqualStrings("from = me\n", try read(io, a, try std.fs.path.join(a, &.{ h.home, "baked", ".mailrc" })));

    // The `=` spelling is the same argument, so it expands the same way.
    const eq = try h.run(&.{ "mox", "export", "--facts=~/myfacts.toml", "~/baked2" });
    try std.testing.expectEqual(@as(u8, 0), eq.rc);
    try std.testing.expectEqualStrings("from = me\n", try read(io, a, try std.fs.path.join(a, &.{ h.home, "baked2", ".mailrc" })));

    // A tilde that names no home mox can resolve is refused, never turned
    // into a directory whose first component is a literal `~`.
    const other = try h.run(&.{ "mox", "export", "~other/baked" });
    try std.testing.expectEqual(@as(u8, 2), other.rc);
    try std.testing.expect(std.mem.indexOf(u8, other.err, "'~user' is not supported") != null);
    try std.testing.expect(!exists(io, try h.liveOf("~other")));

    const bad_facts = try h.run(&.{ "mox", "export", "--facts", "~other/f.toml", "~/baked3" });
    try std.testing.expectEqual(@as(u8, 2), bad_facts.rc);
    try std.testing.expect(std.mem.indexOf(u8, bad_facts.err, "'~user' is not supported") != null);
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.home, "baked3" })));

    // A `--facts` path that is not there names the path mox resolved, not the
    // tilde it was handed.
    const missing = try h.run(&.{ "mox", "export", "--facts", "~/no-such.toml", "~/baked4" });
    try std.testing.expectEqual(@as(u8, 2), missing.rc);
    try std.testing.expect(std.mem.indexOf(u8, missing.err, "no facts file at") != null);
    try std.testing.expect(std.mem.indexOf(u8, missing.err, "~") == null);
}

test "export bakes the same bytes apply writes to live" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=1\nexport B=2\n");
    try writeRepo(io, &tmp, "repo/src/.config/app/conf", "k = v\n");

    _ = try h.run(&.{ "mox", "apply" });

    const out_dir = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", out_dir });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    // Every exported file byte-matches the live file apply produced.
    const files = [_][]const u8{ ".zshrc", ".config/app/conf" };
    for (files) |rel| {
        const live = try read(io, a, try h.liveOf(rel));
        const baked = try read(io, a, try std.fs.path.join(a, &.{ out_dir, rel }));
        try std.testing.expectEqualStrings(live, baked);
    }
}

/// Absolute path of the sole child inside a directory (used to find the one
/// timestamped trash generation). Errors if the dir is missing or empty.
fn soleChild(io: Io, a: std.mem.Allocator, dir_abs: []const u8) ![]const u8 {
    var dir = try Io.Dir.cwd().openDir(io, dir_abs, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    if (try it.next(io)) |e| return std.fs.path.join(a, &.{ dir_abs, e.name });
    return error.EmptyDir;
}

test "mv: renames base and its overlay dir, trashing the old source" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "base\n");
    try writeRepo(io, &tmp, "repo/src/.zshrc.d/os=darwin", "mac\n");

    const r = try h.run(&.{ "mox", "mv", ".zshrc", ".bashrc" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    try std.testing.expect(!exists(io, try h.srcOf(".zshrc")));
    try std.testing.expect(exists(io, try h.srcOf(".bashrc")));
    // Overlay dir moved with the base (overlay preserved).
    try std.testing.expect(exists(io, try h.srcOf(".bashrc.d/os=darwin")));

    // The old source is recoverable in the trash.
    const trash_gen = try soleChild(io, a, try std.fs.path.join(a, &.{ h.state, "trash" }));
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ trash_gen, "src/.zshrc" })));
}

test "mv: refuses upfront when the destination overlay dir exists (no half-move)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "base\n");
    try writeRepo(io, &tmp, "repo/src/.zshrc.d/os=darwin", "mac\n");
    // A base-less orphan overlay dir already sits at the destination.
    try writeRepo(io, &tmp, "repo/src/.bashrc.d/os=linux", "other\n");

    const r = try h.run(&.{ "mox", "mv", ".zshrc", ".bashrc" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);

    // Nothing moved: the source base and its overlay are untouched, and the
    // destination base was never created.
    try std.testing.expect(exists(io, try h.srcOf(".zshrc")));
    try std.testing.expect(exists(io, try h.srcOf(".zshrc.d/os=darwin")));
    try std.testing.expect(!exists(io, try h.srcOf(".bashrc")));
}

test "remove: trashes source recoverably and leaves the live file orphaned" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "content\n");
    _ = try h.run(&.{ "mox", "apply" });

    const r = try h.run(&.{ "mox", "remove", ".zshrc" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    // Source gone, live file still present (orphaned).
    try std.testing.expect(!exists(io, try h.srcOf(".zshrc")));
    try std.testing.expect(exists(io, try h.liveOf(".zshrc")));

    // Recoverable in the trash.
    const trash_gen = try soleChild(io, a, try std.fs.path.join(a, &.{ h.state, "trash" }));
    const recovered = try read(io, a, try std.fs.path.join(a, &.{ trash_gen, "src/.zshrc" }));
    try std.testing.expectEqualStrings("content\n", recovered);
}

test "remove --purge deletes the live file after snapshotting it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "content\n");
    _ = try h.run(&.{ "mox", "apply" });

    const r = try h.run(&.{ "mox", "remove", ".zshrc", "--purge" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try h.liveOf(".zshrc")));

    // A snapshot of the purged live file exists (recoverable via rollback).
    const ids = try testutil.snapshotIds(h);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    try std.testing.expect(try testutil.snapshotHolds(h, ids[0], ".zshrc", "content\n"));
}

test "remove: an unknown attributes.toml key refuses with the friendly schema message, not a raw error name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "content\n");
    // A typo'd key (`seed_one` for `seed_once`): the raw zig error name
    // (`UnknownAttributeKey`) must never reach the user.
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".zshrc\"]\nseed_one = true\n");

    const r = try h.run(&.{ "mox", "remove", ".zshrc" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "attributes.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "seed_one") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "schema") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "UnknownAttributeKey") == null);
}

test "mv: an unknown attributes.toml key refuses with the friendly schema message, not a raw error name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "content\n");
    // A typo'd key (`seed_one` for `seed_once`): the raw zig error name
    // (`UnknownAttributeKey`) must never reach the user.
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".zshrc\"]\nseed_one = true\n");

    const r = try h.run(&.{ "mox", "mv", ".zshrc", ".bashrc" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "attributes.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "seed_one") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "schema") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "UnknownAttributeKey") == null);
}

test "add -r: a coupling-graph persistence failure warns once for the whole walk" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try tmp.dir.createDirPath(io, "home/.config/app");
    // Three files, so a per-file warning is distinguishable from one warning
    // for the walk -- with one file the two are the same output.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/app/a.conf", .data = "a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/app/b.conf", .data = "b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/app/c.conf", .data = "c\n" });

    try testutil.markState(h);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ h.state, "coupling" }), .data = "" });

    const r = try h.run(&.{ "mox", "add", "-r", ".config/app" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, r.err, "mox add: coupling graph not updated"));
}

test "add -r: adds every non-junk file under a live dir, skipping junk" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try tmp.dir.createDirPath(io, "home/.config/app/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/app/a.conf", .data = "a\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/app/sub/b.conf", .data = "b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/app/.DS_Store", .data = "junk" });

    const r = try h.run(&.{ "mox", "add", "-r", ".config/app" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Added 2 file(s)") != null);

    try std.testing.expect(exists(io, try h.srcOf(".config/app/a.conf")));
    try std.testing.expect(exists(io, try h.srcOf(".config/app/sub/b.conf")));
    // Junk was not added.
    try std.testing.expect(!exists(io, try h.srcOf(".config/app/.DS_Store")));
}

test "add -r: ignore file refuses sensitive paths, adds the rest" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);

    // A live ~/.claude-like tree under the harness home.
    try writeRepo(io, &tmp, "home/.claude/CLAUDE.md", "rules\n");
    try writeRepo(io, &tmp, "home/.claude/.credentials.json", "SECRET\n");
    try writeRepo(io, &tmp, "home/.claude/projects/p.jsonl", "{}\n");
    // Repo ignore file.
    try writeRepo(io, &tmp, "repo/.moxignore", ".claude/.credentials.json\n.claude/projects/\n");

    // A shell would have expanded `~/.claude` to this absolute path already.
    const dir = try h.homePath(".claude");
    const r = try h.run(&.{ "mox", "add", "-r", dir });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    // The good file is now a source; the secret and the ignored dir are not.
    try std.testing.expect(exists(io, try h.srcOf(".claude/CLAUDE.md")));
    try std.testing.expect(!exists(io, try h.srcOf(".claude/.credentials.json")));
    try std.testing.expect(!exists(io, try h.srcOf(".claude/projects/p.jsonl")));
}

test "add -r --force overrides the rule naming the directory, never the rules inside it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/.claude/CLAUDE.md", "rules\n");
    try writeRepo(io, &tmp, "home/.claude/.credentials.json", "SECRET\n");
    // The directory itself is ignored, and so is a secret inside it.
    try writeRepo(io, &tmp, "repo/.moxignore", ".claude/\n.claude/.credentials.json\n");

    const dir = try h.homePath(".claude");

    // Without --force the named directory is refused outright.
    const refused = try h.run(&.{ "mox", "add", "-r", dir });
    try std.testing.expectEqual(@as(u8, 1), refused.rc);
    try std.testing.expect(std.mem.indexOf(u8, refused.err, "matches an ignore rule") != null);

    // With it, the rule naming THAT directory is overridden and the walk
    // proceeds -- but every rule inside the tree still holds. One flag must
    // never sweep a subtree past the ignore list; widening this is how a
    // credential reaches a repo.
    const forced = try h.run(&.{ "mox", "add", "-r", "--force", dir });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    try std.testing.expect(exists(io, try h.srcOf(".claude/CLAUDE.md")));
    try std.testing.expect(!exists(io, try h.srcOf(".claude/.credentials.json")));
}

test "add -r: a missing directory fails with not found instead of adding nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const r = try h.run(&.{ "mox", "add", "-r", ".config/no-such-dir" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not found") != null);
}

test "add -r: a file argument is refused as not a directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");

    const r = try h.run(&.{ "mox", "add", "-r", "notes.txt" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not a directory (drop --recursive for a single file)") != null);
    try std.testing.expect(!exists(io, try h.srcOf("notes.txt")));
}

test "add -r: rebuilds the coupling graph after a bulk add" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // `sharedalias` clears the tokenizer's length/entropy filters and occurs
    // in both files, so it must survive the co-occurrence filter.
    try tmp.dir.createDirPath(io, "home/.config/app");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/app/a.conf", .data = "name = sharedalias\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/app/b.conf", .data = "name = sharedalias\n" });

    const r = try h.run(&.{ "mox", "add", "-r", ".config/app" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    // The graph was rebuilt once over the bulk add, so both new sources'
    // tokens are indexed for the next commit's coupling pass.
    const graph_path = try std.fs.path.join(a, &.{ h.state, "coupling", "graph.json" });
    try std.testing.expect(exists(io, graph_path));
    const graph = try read(io, a, graph_path);
    try std.testing.expect(std.mem.indexOf(u8, graph, "sharedalias") != null);
    try std.testing.expect(std.mem.indexOf(u8, graph, "a.conf") != null);
    try std.testing.expect(std.mem.indexOf(u8, graph, "b.conf") != null);
}

test "add: a relative path resolves against the current directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");

    const r = try h.run(&.{ "mox", "add", "notes.txt" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try h.srcOf("notes.txt")));
}

test "add/add -r: home comes from USERPROFILE when HOME names none" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // What a Windows machine looks like: USERPROFILE alone names the home.
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .home_var = "USERPROFILE" });
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");
    try writeRepo(io, &tmp, "home/.config/app/a.conf", "x\n");

    const r = try h.run(&.{ "mox", "add", "notes.txt" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try h.srcOf("notes.txt")));

    const rt = try h.run(&.{ "mox", "add", "-r", ".config/app" });
    try std.testing.expectEqual(@as(u8, 0), rt.rc);
    try std.testing.expect(exists(io, try h.srcOf(".config/app/a.conf")));
}

test "add: an empty HOME is unset, not an empty home" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // HOME present but empty must fall through to USERPROFILE, never read as
    // a home of "" -- which would key every capture off the filesystem root.
    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .home_var = "USERPROFILE",
        .extra_env = &.{.{ .name = "HOME", .value = "" }},
    });
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");

    const r = try h.run(&.{ "mox", "add", "notes.txt" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try h.srcOf("notes.txt")));
}

test "add/add -r: refuse when no variable names a home, rather than taking the root for it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .home_var = null });
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");
    const live = try std.fs.path.join(a, &.{ h.home, "notes.txt" });

    const r = try h.run(&.{ "mox", "add", live });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "USERPROFILE") != null);
    try std.testing.expect(!exists(io, try h.srcOf("notes.txt")));

    const rt = try h.run(&.{ "mox", "add", "-r", h.home });
    try std.testing.expectEqual(@as(u8, 1), rt.rc);
    try std.testing.expect(std.mem.indexOf(u8, rt.err, "USERPROFILE") != null);
}

test "path args: `not managed` names the path it looked for, when that is not what was typed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/.zshrc", "z\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "add", ".zshrc" })).rc);
    try tmp.dir.createDirPath(io, "home/.config/app");

    // The mistake a cwd-relative rule invites: a spelling that used to mean
    // HOME's file, typed from somewhere else. Saying only "not managed"
    // leaves the reader looking at the right file and the wrong directory.
    const app_dir = try h.homePath(".config/app");
    const r = try h.runIn(app_dir, &.{ "mox", "status", ".zshrc" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, ".zshrc: not managed") != null);
    const looked = try std.fmt.allocPrint(a, "looked for ~{c}.config{c}app{c}.zshrc", .{
        std.fs.path.sep, std.fs.path.sep, std.fs.path.sep,
    });
    try std.testing.expect(std.mem.indexOf(u8, r.err, looked) != null);

    // An absolute argument already says where it looked; no echo of itself.
    const abs = try h.homePath("nope.conf");
    const r2 = try h.run(&.{ "mox", "status", abs });
    try std.testing.expectEqual(@as(u8, 1), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, r2.err, "looked for") == null);
}

test "path args: a bare name is the current directory's file, not HOME's of the same name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // The same basename in two directories: only the cwd's may be captured.
    try writeRepo(io, &tmp, "home/notes.txt", "home copy\n");
    try writeRepo(io, &tmp, "home/.config/app/notes.txt", "app copy\n");

    const app_dir = try h.homePath(".config/app");
    const r = try h.runIn(app_dir, &.{ "mox", "add", "notes.txt" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    try std.testing.expectEqualStrings(
        "app copy\n",
        try read(io, a, try h.srcOf(".config/app/notes.txt")),
    );
    try std.testing.expect(!exists(io, try h.srcOf("notes.txt")));
}

test "path args: `..` reaches a sibling directory, as it does in a shell" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/.config/fish/config.fish", "set -x\n");
    try tmp.dir.createDirPath(io, "home/.config/nvim");

    const nvim_dir = try h.homePath(".config/nvim");
    const r = try h.runIn(nvim_dir, &.{ "mox", "add", "../fish/config.fish" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try h.srcOf(".config/fish/config.fish")));
}

test "path args: `~/x` expands when the shell did not, from any directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");
    try tmp.dir.createDirPath(io, "home/.config/app");

    // Quoting stops a shell expanding the tilde, so mox receives it verbatim.
    const app_dir = try h.homePath(".config/app");
    const r = try h.runIn(app_dir, &.{ "mox", "add", "~/notes.txt" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try h.srcOf("notes.txt")));
}

test "path args: `~user` is refused, naming the unsupported form" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const r = try h.run(&.{ "mox", "add", "~root/.zshrc" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "~user") != null);
    // Never silently treated as a directory literally named `~root`.
    try std.testing.expect(!exists(io, try h.srcOf("~root/.zshrc")));
}

test "path args: a name managed only under HOME is not managed from elsewhere" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "add", "notes.txt" })).rc);
    try tmp.dir.createDirPath(io, "home/.config/app");

    // `notes.txt` is managed at HOME, and names nothing here.
    const app_dir = try h.homePath(".config/app");
    const r = try h.runIn(app_dir, &.{ "mox", "status", "notes.txt" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not managed") != null);
}

test "add: an unknown attributes.toml key refuses with the friendly schema message, not a raw error name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // A symlink capture unconditionally records into attributes.toml
    // (`symlink = true`), so it always reaches the load this exercises.
    const link = try h.homePath("link.conf");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/real.conf", .data = "x\n" });
    try Io.Dir.cwd().symLink(io, "real.conf", link, .{});
    // A typo'd key (`seed_one` for `seed_once`): the raw zig error name
    // (`UnknownAttributeKey`) must never reach the user.
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"link.conf\"]\nseed_one = true\n");

    const r = try h.run(&.{ "mox", "add", "link.conf" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "attributes.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "seed_one") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "schema") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "UnknownAttributeKey") == null);
}

test "add: a coupling-graph persistence failure warns, but the add itself still succeeds" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");

    // A plain FILE where the coupling dir belongs: saveGraph's createDirPath
    // fails, so the rebuild this add triggers cannot persist.
    try testutil.markState(h);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ h.state, "coupling" }), .data = "" });

    const r = try h.run(&.{ "mox", "add", "notes.txt" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try h.srcOf("notes.txt")));
    try std.testing.expect(std.mem.indexOf(u8, r.err, "coupling graph not updated") != null);
}

test "add --own: a relative path resolves against the current directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/app.toml", "keep = 1\n\n[mine]\nx = 2\n");

    const r = try h.run(&.{ "mox", "add", "--own", "mine", "app.toml" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const src = try read(io, a, try h.srcOf("app.toml"));
    try std.testing.expect(std.mem.indexOf(u8, src, "# mox: own mine") != null);
}

test "add: a ./-spelled path records the canonical attribute key; apply restores its mode" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/priv.txt", "secret\n");
    const live = try h.homePath("priv.txt");
    try chmodPath(a, live, 0o600);

    const r = try h.run(&.{ "mox", "add", "./priv.txt" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try h.srcOf("priv.txt")));

    // The mode is keyed by the canonical spelling the source walk derives,
    // not by the `./`-spelled add argument.
    var attrs = try mox.source.attributes.load(a, io, h.repo);
    try std.testing.expectEqual(@as(u32, 0o600), attrs.mode("priv.txt").?);
    try std.testing.expect(attrs.mode("./priv.txt") == null);

    // Losing the live file and re-applying restores the recorded 0600.
    try Io.Dir.cwd().deleteFile(io, live);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const st = try Io.Dir.cwd().statFile(io, live, .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
}

test "edit/remove: a ./-spelled name resolves to the managed file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const marker = try std.fs.path.join(a, &.{ root, "edited-path" });
    const editor = try FakeEditor.install(a, io, &tmp, root, marker);

    const h = try setup(a, io, &tmp, editor.command);
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "add", "notes.txt" })).rc);

    const re = try h.run(&.{ "mox", "edit", "./notes.txt" });
    try std.testing.expectEqual(@as(u8, 0), re.rc);
    try std.testing.expectEqualStrings(try h.srcOf("notes.txt"), editedPath(try read(io, a, marker)));

    const rr = try h.run(&.{ "mox", "remove", "./notes.txt" });
    try std.testing.expectEqual(@as(u8, 0), rr.rc);
    try std.testing.expect(!exists(io, try h.srcOf("notes.txt")));
}

test "add: notes a secret-looking file that is not ignored" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/.ssh/deploy.pem", "KEY\n");
    const live = try h.homePath(".ssh/deploy.pem");

    const r = try h.run(&.{ "mox", "add", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "looks like a secret") != null);
    // It is still added (non-blocking).
    try std.testing.expect(exists(io, try h.srcOf(".ssh/deploy.pem")));
}

test "add: refuses an ignored path with a hint; --force overrides" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/.ssh/id_rsa", "PRIVATE\n");
    try writeRepo(io, &tmp, "repo/.moxignore", ".ssh/id_rsa\n");
    const live = try h.homePath(".ssh/id_rsa");

    const refused = try h.run(&.{ "mox", "add", live });
    try std.testing.expectEqual(@as(u8, 1), refused.rc);
    try std.testing.expect(std.mem.indexOf(u8, refused.err, "matches an ignore rule") != null);
    try std.testing.expect(!exists(io, try h.srcOf(".ssh/id_rsa")));

    const forced = try h.run(&.{ "mox", "add", live, "--force" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    try std.testing.expect(exists(io, try h.srcOf(".ssh/id_rsa")));
}

test "add: refuses a path under a dir-only ignored ancestor; --force overrides" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/.claude/projects/session.jsonl", "{}\n");
    // A dir-only rule: isIgnored alone would miss a leaf checked in isolation
    // (dir_only is skipped when is_dir is false), so this only refuses via the
    // ancestor-aware isPathIgnored.
    try writeRepo(io, &tmp, "repo/.moxignore", ".claude/projects/\n");
    const live = try h.homePath(".claude/projects/session.jsonl");

    const refused = try h.run(&.{ "mox", "add", live });
    try std.testing.expectEqual(@as(u8, 1), refused.rc);
    try std.testing.expect(std.mem.indexOf(u8, refused.err, "matches an ignore rule") != null);
    try std.testing.expect(!exists(io, try h.srcOf(".claude/projects/session.jsonl")));

    const forced = try h.run(&.{ "mox", "add", live, "--force" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    try std.testing.expect(exists(io, try h.srcOf(".claude/projects/session.jsonl")));
}

/// Point the provenance of `live` at bytes that do not parse.
fn damageProvenance(h: Harness, live: []const u8) !void {
    const store = try mox.state.Store.init(h.a, h.state);
    var g = (try mox.state.recovery.readGeneration(h.a, h.io, store, try testutil.currentId(h), null)).?;
    g.paths.getPtr(live).?.file.?.provenance_blob = try mox.state.blob.put(h.a, h.io, store.blobs, "not provenance\n");
    try mox.state.recovery.writeGeneration(h.a, h.io, store, g);
}

test "doctor: detects a malformed state file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "ok\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try damageProvenance(h, try h.liveOf(".zshrc"));

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "bad-provenance") != null);
}

test "doctor: an attributes.toml that is not valid TOML stops the report with exit 2" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "ok\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "not valid toml [[[\n");

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "mox doctor: .mox/attributes.toml:1:") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "healthy") == null);
}

test "doctor: a conventional `.d` config dir is healthy, not an orphan" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // `conf.d/` has no base file `conf` and no axis overlays, so it is a plain
    // config directory whose files are managed in their own right -- the shape
    // every real dotfiles repo has (fish conf.d, profile.d, sources.list.d).
    try writeRepo(io, &tmp, "repo/src/.config/fish/conf.d/abbreviations.fish", "abbr -a -- e nvim\n");

    try testutil.gitTracked(io, a, h.repo);
    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "conf.d") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "healthy") != null);
}

test "doctor: a gate that can never hold is a never-materializes advisory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "linux" });
    // `os` holds one value per configuration, so this gate is off everywhere.
    try writeRepo(io, &tmp, "repo/src/.config/broken.toml", "# mox: when os=macos and os=linux\nkey = 1\n");
    // Gated for a different OS: still materializes under that OS's config, so
    // it is not a finding on this machine.
    try writeRepo(io, &tmp, "repo/src/.config/mac-only.toml", "# mox: when os=macos\nkey = 1\n");

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "never-materializes src/.config/broken.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "mac-only") == null);
    try std.testing.expectEqual(@as(u8, 1), r.rc);
}

test "doctor: a symlink's gates, in its own marker and in every alternative, are in the axis inventory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "linux" });
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"x.json\"]\nsymlink = true\n\n[\"y.png\"]\nsymlink = true\n");
    // Each links on a machine whose profile is work, so neither is a finding.
    try writeRepo(io, &tmp, "repo/src/x.json", "# mox: when profile=work\n/tmp/mox-x\n");
    try writeRepo(io, &tmp, "repo/src/y.png.d/os=linux.png", "# mox: when profile=work\n/tmp/mox-y\n");

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "never-materializes") == null);
}

test "doctor: a presence-fact gate is not a never-materializes false positive" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "linux" });
    // Gated on a presence fact this machine lacks: it materializes on a machine
    // that has the fact, so it must not be flagged as never-materializing.
    try writeRepo(io, &tmp, "repo/src/.config/gpg.toml", "# mox: when signing_key\nkey = 1\n");

    try testutil.gitTracked(io, a, h.repo);
    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "never-materializes") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "healthy") != null);
    try std.testing.expectEqual(@as(u8, 0), r.rc);
}

test "doctor: a bound fact nothing in the repo consumes is an unused-fact advisory, and the rc says so" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "ok\n");
    const facts_path = try h.homePath(".config/mox/facts.toml");
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(facts_path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = facts_path, .data = "leftover_fact = \"x\"\n" });

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "unused-fact leftover_fact (bound but unused by this repo)") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "advisory item(s) need attention") != null);
}

test "doctor: a bound fact this repo's sources actually consume is never flagged unused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.gitconfig", "# mox: when profile=work\n[core]\n\tx = 1\n# mox: end\n");
    const facts_path = try h.homePath(".config/mox/facts.toml");
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(facts_path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = facts_path, .data = "profile = \"work\"\n" });

    try testutil.gitTracked(io, a, h.repo);
    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "unused-fact") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "healthy") != null);
}

test "doctor: an unused fact close to an unbound dimension's name bridges as a probable rename" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // "persona" (unbound dimension) vs "personb" (bound, unused): edit
    // distance 1, both well past the length guard.
    try writeRepo(io, &tmp, "repo/src/.gitconfig", "# mox: when persona\n[core]\n\tx = 1\n# mox: end\n");
    const facts_path = try h.homePath(".config/mox/facts.toml");
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(facts_path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = facts_path, .data = "personb = \"x\"\n" });

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(
        u8,
        r.out,
        "unused-fact personb (bound but unused; unbound \"persona\" -- renamed? mox facts set persona <value>)",
    ) != null);
}

/// `git init` in `repo`, so doctor's git-backed untracked-source check has a
/// working tree to query. Skips the test when git is unavailable.
fn gitInit(io: Io, a: std.mem.Allocator, repo: []const u8) !void {
    const r = std.process.run(a, io, .{ .argv = &.{ "git", "init", repo } }) catch return error.SkipZigTest;
    switch (r.term) {
        .exited => |code| if (code != 0) return error.SkipZigTest,
        else => return error.SkipZigTest,
    }
}

test "doctor: an untracked source is an advisory -- reported, and the rc says so" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "ok\n");
    try gitInit(io, a, h.repo);

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "untracked src/.zshrc") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "1 advisory item(s)") != null);
    // An advisory is something mox reports for a human to act on, never
    // something it remediates; it still sets the exit code so CI can gate.
    try std.testing.expectEqual(@as(u8, 1), r.rc);
}

test "apply: an unknown attributes.toml key refuses loudly instead of silently dropping it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/app.local", "x\n");
    // A typo'd key (`seed_one` for `seed_once`): silently dropping it would
    // apply and overwrite what the user meant to protect.
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".config/app.local\"]\nseed_one = true\n");

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "attributes.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "seed_one") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "schema") != null);
}

test "doctor --fix rebuilds malformed provenance for tracked files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "a\nb\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try damageProvenance(h, try h.liveOf(".zshrc"));

    try testutil.gitTracked(io, a, h.repo);
    const fixed = try h.run(&.{ "mox", "doctor", "--fix" });
    try std.testing.expect(std.mem.indexOf(u8, fixed.out, "rebuilt provenance") != null);

    // A follow-up plain report is healthy: the record parses again.
    const after = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(u8, 0), after.rc);
    try std.testing.expect(std.mem.indexOf(u8, after.out, "bad-provenance") == null);
}

test "doctor: flags a tracked source that matches an ignore rule" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/oldtool/conf", "x\n");
    try writeRepo(io, &tmp, "repo/.moxignore", ".config/oldtool/\n");

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "oldtool") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "ignore") != null);
    // An advisory is not auto-remediable, but it does gate the rc: a check
    // nobody can fail on is a check that goes unread.
    try std.testing.expectEqual(@as(u8, 1), r.rc);
}

test "doctor: a file ignored only under a `when`-gate for another machine is not flagged" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "linux" });
    try writeRepo(io, &tmp, "repo/src/.config/gh.ps1", "x\n");
    // Ignored only on darwin -- this machine is pinned to linux, so the rule
    // does not apply here and gh.ps1 is intentionally per-machine gated, not
    // a real tracked-vs-ignored contradiction.
    try writeRepo(io, &tmp, "repo/.moxignore", "# mox: when os=darwin\n.config/gh.ps1\n# mox: end\n");

    try testutil.gitTracked(io, a, h.repo);
    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "tracked-and-ignored") == null);
    try std.testing.expectEqual(@as(u8, 0), r.rc);
}

test "init --clone --apply: clones the repo and applies it in one command" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A source repo with a committed src/ tree to clone from.
    try writeRepo(io, &tmp, "source/src/.zshrc", "hello from clone\n");
    const cwd = try std.process.currentPathAlloc(io, a);
    const source = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "source" });
    try testutil.gitTracked(io, a, source);

    // Empty repo dir (no create_repo_src) so init --clone is allowed. Off
    // macOS, so the clone does not first look for the Command Line Tools.
    const h = try testutil.setup(a, io, &tmp, .{ .os = "linux" });

    const r = try h.run(&.{ "mox", "init", "--clone", source, "--apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // Cloned AND applied in one step: the live file is written.
    try std.testing.expectEqualStrings("hello from clone\n", try read(io, a, try h.homePath(".zshrc")));
    // With --apply, the "review then apply" prompt is suppressed.
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Review the repository") == null);
}

test "init: scaffolds a starter .moxignore" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Empty repo dir (no create_repo_src) so init builds it fresh.
    const h = try testutil.setup(a, io, &tmp, .{});

    const r = try h.run(&.{ "mox", "init" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const moxignore_path = try std.fs.path.join(a, &.{ h.repo, ".moxignore" });
    const body = try read(io, a, moxignore_path);
    try std.testing.expect(std.mem.indexOf(u8, body, ".credentials.json") != null);
}

test "uninstall: removes state, preserves private and trash and the source repo" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "content\n");
    _ = try h.run(&.{ "mox", "apply" });
    // Seed a private-layer file and a trash generation.
    try writeRepo(io, &tmp, "state/private/.gitconfig.d/machine=x", "secret\n");
    try writeRepo(io, &tmp, "state/trash/20260101T000000Z/src/.old", "recoverable\n");

    const r = try h.run(&.{ "mox", "uninstall" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    // Tracked state removed.
    try std.testing.expectEqual(@as(usize, 0), (try testutil.dumpOf(h)).paths.len);
    // Private and trash preserved (trash needs confirmation; test is non-interactive).
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ h.state, "private" })));
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ h.state, "trash" })));
    // The source repo is never touched.
    try std.testing.expect(exists(io, try h.srcOf(".zshrc")));
}

test "uninstall --purge-private --purge-trash removes both" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "content\n");
    _ = try h.run(&.{ "mox", "apply" });
    try writeRepo(io, &tmp, "state/private/keep", "secret\n");
    try writeRepo(io, &tmp, "state/trash/20260101T000000Z/x", "old\n");

    const r = try h.run(&.{ "mox", "uninstall", "--purge-private", "--purge-trash" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.state, "private" })));
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.state, "trash" })));
    try std.testing.expect(exists(io, try h.srcOf(".zshrc")));
}

/// Every entry under `root` as sorted `kind relpath\ncontent` records: a
/// manifest of the whole tree, so comparing it across an operation catches any
/// entry that operation created, modified, or removed.
///
/// Every kind is recorded, not just regular files: a directory named for the
/// machine is a leak even when empty, and git stores a symlink as a blob whose
/// content is its raw target string, so a target commits a value exactly as a
/// file body does. A symlink is recorded by that raw target, never followed,
/// and its record is tagged so it can never collide with a file of the same
/// content.
fn treeManifest(a: std.mem.Allocator, io: Io, root: []const u8) ![]const u8 {
    var dir = try Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();

    var records: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |entry| {
        const record = switch (entry.kind) {
            .file => blk: {
                const content = try dir.readFileAlloc(io, entry.path, a, .limited(1 << 20));
                break :blk try std.fmt.allocPrint(a, "file {s}\n{s}\n", .{ entry.path, content });
            },
            .directory => try std.fmt.allocPrint(a, "dir {s}\n", .{entry.path}),
            .sym_link => blk: {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const n = try dir.readLink(io, entry.path, &buf);
                break :blk try std.fmt.allocPrint(a, "symlink {s}\n{s}\n", .{ entry.path, buf[0..n] });
            },
            else => |k| try std.fmt.allocPrint(a, "{t} {s}\n", .{ k, entry.path }),
        };
        try records.append(a, record);
    }
    std.mem.sort([]const u8, records.items, {}, struct {
        fn lessThan(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.lessThan);
    return std.mem.concat(a, u8, records.items);
}

test "apply: nothing about this machine is written outside it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });

    // A file that gates on one fact and interpolates another: the two shapes
    // that published a value before.
    try writeRepo(io, &tmp, "repo/src/.gitconfig", "[user]\n" ++
        "# mox: when signing_key\n" ++
        "\tsigningkey = <machine.signing_key>\n" ++
        "# mox: end\n" ++
        "\temail = <machine.email>\n");

    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "facts", "set", "signing_key", "ssh-ed25519 CANARYKEY" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "facts", "set", "email", "canary@example.invalid" })).rc);

    const before = try treeManifest(a, io, h.repo);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    // The repo is the shared, committed thing. Nothing of the machine is in it:
    // neither fact's value, and -- since apply left the tree exactly as the user
    // wrote it -- no record naming the facts this machine binds either.
    try std.testing.expect(!containsAnywhere(a, io, h.repo, "CANARYKEY"));
    try std.testing.expect(!containsAnywhere(a, io, h.repo, "canary@example.invalid"));
    try std.testing.expectEqualStrings(before, try treeManifest(a, io, h.repo));

    const machines = try std.fs.path.join(a, &.{ h.repo, "machines" });
    try std.testing.expect(!exists(io, machines));

    // The composed live file did receive both facts: the assertions above hold
    // because nothing about the machine reaches the repo, not because the facts
    // went unused.
    const live = try read(io, a, try h.liveOf(".gitconfig"));
    try std.testing.expect(std.mem.indexOf(u8, live, "CANARYKEY") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "canary@example.invalid") != null);
}

test "facts probe: a present tool prints its path, exits 0" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const bin_dir = try std.fs.path.join(a, &.{ root, "bin" });
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/fd", .data = "" });

    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{.{ .name = "PATH", .value = bin_dir }},
    });

    const r = try h.run(&.{ "mox", "facts", "probe", "tool=fd" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.startsWith(u8, r.out, "present "));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, r.out, "\n"), "fd"));
}

test "facts probe: an absent tool prints absent, exits 1" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    const r = try h.run(&.{ "mox", "facts", "probe", "tool=definitely-not-installed-xyz" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expectEqualStrings("absent\n", r.out);
}

test "facts probe: a present env var prints its value, exits 0" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{.{ .name = "MOX_FACTS_PROBE_VAR", .value = "hello" }},
    });
    const r = try h.run(&.{ "mox", "facts", "probe", "env=MOX_FACTS_PROBE_VAR" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("present hello\n", r.out);
}

test "facts probe: an unset env var prints absent, exits 1" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    const r = try h.run(&.{ "mox", "facts", "probe", "env=MOX_FACTS_PROBE_MISSING" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expectEqualStrings("absent\n", r.out);
}

test "facts probe: a set-but-empty env var reads as unset, same as env= axis evaluation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{.{ .name = "MOX_FACTS_PROBE_EMPTY", .value = "" }},
    });
    const r = try h.run(&.{ "mox", "facts", "probe", "env=MOX_FACTS_PROBE_EMPTY" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expectEqualStrings("absent\n", r.out);
}

test "facts probe: a malformed argument (no '=') is a usage error naming the syntax" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    const r = try h.run(&.{ "mox", "facts", "probe", "fd" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "usage") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "tool=") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "env=") != null);
}

test "facts probe: an unknown axis is a usage error naming tool and env" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    const r = try h.run(&.{ "mox", "facts", "probe", "path=brew_prefix" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "path") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "tool") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "env") != null);
}

test "apply: an unset USER/USERNAME warns instead of silently interpolating \"unknown\"" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.createDirPath(io, "repo/src");
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const home = try std.fs.path.join(a, &.{ root, "home" });
    const repo = try std.fs.path.join(a, &.{ root, "repo" });
    const state = try std.fs.path.join(a, &.{ root, "state" });

    // No USER/USERNAME entry at all -- unlike testutil.setup, which always
    // defines USER, so this is the only way to reach the fallback.
    var map = std.process.Environ.Map.init(a);
    try map.put("HOME", home);
    try map.put("MOX_REPO", repo);
    try map.put("MOX_STATE_DIR", state);
    const map_ptr = try a.create(std.process.Environ.Map);
    map_ptr.* = map;
    const h: Harness = .{ .a = a, .io = io, .env = .{ .map = map_ptr }, .root = root, .home = home, .repo = repo, .state = state };

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "username could not be determined") != null);
}

test "apply and facts: a non-string facts.toml value is dropped loudly, not silently" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    const facts_path = try h.homePath(".config/mox/facts.toml");
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(facts_path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = facts_path, .data = "profile = 1\n" });

    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "facts.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "profile") != null);

    const facts_out = try h.run(&.{ "mox", "facts" });
    try std.testing.expect(std.mem.indexOf(u8, facts_out.err, "profile") != null);
}

test "apply and facts: a facts.toml key named for a multi-value axis errors loudly, naming the reserved set" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    const facts_path = try h.homePath(".config/mox/facts.toml");
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(facts_path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = facts_path, .data = "tool = \"x\"\n" });

    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(applied.rc != 0);
    // The remediation message -- which key collided and the reserved set --
    // reaches apply's own diagnostic, not just the bare error name main
    // would otherwise print with no remediation at all.
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "tool") != null);
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "reserved axis names (tool, env, path)") != null);

    const facts_out = try h.run(&.{ "mox", "facts" });
    try std.testing.expectEqual(@as(u8, 1), facts_out.rc);
    try std.testing.expect(std.mem.indexOf(u8, facts_out.err, "tool") != null);
    try std.testing.expect(std.mem.indexOf(u8, facts_out.err, "tool, env, path") != null);
}

test "apply and doctor: a legacy extras.toml prints one notice; its tools still resolve lazily" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const bin_dir = try std.fs.path.join(a, &.{ root, "bin" });
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/zk", .data = "" });

    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{.{ .name = "PATH", .value = bin_dir }},
    });
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n" ++
        "# mox: when tool=zk\n" ++
        "export HAS_ZK=1\n" ++
        "# mox: end\n");

    const extras_path = try h.homePath(".config/mox/extras.toml");
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(extras_path).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = extras_path, .data = "tools = [\"zk\"]\n" });

    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, applied.err, "extras.toml"));
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "no longer read") != null);

    // "zk" resolves purely because it is on PATH: extras.toml being present
    // (and unread) neither seeds it nor is required for it to resolve.
    const live = try read(io, a, try h.liveOf(".testrc"));
    try std.testing.expect(std.mem.indexOf(u8, live, "export HAS_ZK=1") != null);

    const doctored = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, doctored.err, "extras.toml"));
}

test "apply: no extras.toml present prints no notice" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "extras.toml") == null);

    const doctored = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, doctored.err, "extras.toml") == null);
}

test "apply: a data/facts.toml-derived fact binds a gate, a quoted comparison, and a <machine.X> capture" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const candidate = try std.fs.path.join(a, &.{ root, "home", ".customtool" });
    try writeRepo(io, &tmp, "repo/data/facts.toml", try std.fmt.allocPrint(
        a,
        "[[facts]]\nname = \"customtool_home\"\ncandidates = ['{s}']\n",
        .{candidate},
    ));
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n" ++
        "# mox: when customtool_home\n" ++
        "export HAS_HOME=1\n" ++
        "# mox: end\n" ++
        "# mox: when customtool_home=\"nope\"\n" ++
        "export WRONG_VALUE=1\n" ++
        "# mox: end\n" ++
        "path=<machine.customtool_home>\n");

    const h = try setup(a, io, &tmp, null);
    // The candidate does not exist yet: every gate reads false, the bare
    // capture errors (an unbound fact has no `| default` here to rescue it).
    const before = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), before.rc);

    try tmp.dir.createDirPath(io, "home/.customtool");
    const after = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), after.rc);

    const live = try read(io, a, try h.liveOf(".testrc"));
    try std.testing.expect(std.mem.indexOf(u8, live, "export HAS_HOME=1") != null);
    try std.testing.expect(std.mem.indexOf(u8, live, "export WRONG_VALUE=1") == null);
    try std.testing.expect(std.mem.indexOf(u8, live, candidate) != null);
}

test "apply: a pre-script's axis-relevant change is visible to compose in the same apply" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Gated on the derived `cargo_home` fact's bare presence, which binds
    // only once ~/.cargo exists.
    try writeRepo(io, &tmp, "repo/data/facts.toml", "[[facts]]\nname = \"cargo_home\"\ncandidates = [\"~/.cargo\"]\n");
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n" ++
        "# mox: when cargo_home\n" ++
        "export HAS_CARGO=1\n" ++
        "# mox: end\n");

    // A pre-script that creates ~/.cargo. Without re-capturing machine state
    // after the pre-stage, this apply composes with the gate still off.
    const ext = if (builtin.os.tag == .windows) ".ps1" else ".sh";
    const body = if (builtin.os.tag == .windows)
        "New-Item -ItemType Directory -Force -Path \"$env:MOX_HOME\\.cargo\" | Out-Null\n"
    else
        "#!/bin/sh\nmkdir -p \"$MOX_HOME/.cargo\"\n";
    const sub = try std.fmt.allocPrint(a, "repo/scripts/pre/00-cargo{s}", .{ext});
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const abs = try std.fs.path.join(a, &.{ root, sub });
    try writeExecScript(io, &tmp, sub, body, abs);

    const h = try setup(a, io, &tmp, null);
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.home, ".cargo" })));

    _ = try h.run(&.{ "mox", "apply" });

    // The gate flipped within the same apply, and the dir really was created.
    const live = try read(io, a, try h.liveOf(".testrc"));
    try std.testing.expect(std.mem.indexOf(u8, live, "export HAS_CARGO=1") != null);
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ h.home, ".cargo" })));
}

test "apply: a pre-script that installs an unwatched tool is gated on in the same apply" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // This file only materializes once the lazy probe sees "herdr" on PATH,
    // and only after the pre-script installs it.
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n" ++
        "# mox: when tool=herdr\n" ++
        "export HAS_HERDR=1\n" ++
        "# mox: end\n");

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const bin_dir = try std.fs.path.join(a, &.{ root, "toolbin" });

    // A pre-script that drops a plain file named "herdr" into a directory
    // already on $PATH -- the real system PATH is preserved alongside it so
    // the script's own `mkdir`/`New-Item` still resolve.
    const real_path = (mox.env.Env{ .process = std.testing.environ }).getAlloc(a, "PATH") catch "";
    const test_path = if (real_path.len > 0)
        try std.fmt.allocPrint(a, "{s}{c}{s}", .{ bin_dir, std.fs.path.delimiter, real_path })
    else
        bin_dir;

    const ext = if (builtin.os.tag == .windows) ".ps1" else ".sh";
    const body = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(
            a,
            "New-Item -ItemType Directory -Force -Path \"{s}\" | Out-Null\nSet-Content -LiteralPath \"{s}\\herdr\" -NoNewline -Value ''\n",
            .{ bin_dir, bin_dir },
        )
    else
        try std.fmt.allocPrint(a, "#!/bin/sh\nmkdir -p \"{s}\"\ntouch \"{s}/herdr\"\n", .{ bin_dir, bin_dir });
    const sub = try std.fmt.allocPrint(a, "repo/scripts/pre/00-herdr{s}", .{ext});
    const abs = try std.fs.path.join(a, &.{ root, sub });
    try writeExecScript(io, &tmp, sub, body, abs);

    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{.{ .name = "PATH", .value = test_path }},
    });
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ bin_dir, "herdr" })));

    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);

    // The gate flipped within the same apply, and the file really was created.
    const live = try read(io, a, try h.liveOf(".testrc"));
    try std.testing.expect(std.mem.indexOf(u8, live, "export HAS_HERDR=1") != null);
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ bin_dir, "herdr" })));
}

test "apply: a pre-script that installs into cargo_home/bin (never on PATH) is gated on in the same apply" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // "cargotool" never touches $PATH: the only way this row materializes
    // is the `data/paths.toml`-registered `<machine.cargo_home>/bin`
    // directory joining the probe search space.
    try writeRepo(io, &tmp, "repo/data/facts.toml", "[[facts]]\nname = \"cargo_home\"\nenv = \"CARGO_HOME\"\n");
    try writeRepo(io, &tmp, "repo/data/paths.toml", "[[paths]]\ndir = \"<machine.cargo_home>/bin\"\n");
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n" ++
        "# mox: when tool=cargotool\n" ++
        "export HAS_CARGOTOOL=1\n" ++
        "# mox: end\n");

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const cargo_home = try std.fs.path.join(a, &.{ root, "fakecargo" });
    const cargo_bin = try std.fs.path.join(a, &.{ cargo_home, "bin" });

    // CARGO_HOME must already exist for the `data/facts.toml` row to accept
    // it (an `env` override must name an existing dir to win); the
    // pre-script is what creates `bin/` and drops the "installed" binary
    // into it, mid-apply.
    try tmp.dir.createDirPath(io, "fakecargo");

    const ext = if (builtin.os.tag == .windows) ".ps1" else ".sh";
    const body = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(
            a,
            "New-Item -ItemType Directory -Force -Path \"{s}\" | Out-Null\nSet-Content -LiteralPath \"{s}\\cargotool\" -NoNewline -Value ''\n",
            .{ cargo_bin, cargo_bin },
        )
    else
        try std.fmt.allocPrint(a, "#!/bin/sh\nmkdir -p \"{s}\"\ntouch \"{s}/cargotool\"\n", .{ cargo_bin, cargo_bin });
    const sub = try std.fmt.allocPrint(a, "repo/scripts/pre/00-cargotool{s}", .{ext});
    const abs = try std.fs.path.join(a, &.{ root, sub });
    try writeExecScript(io, &tmp, sub, body, abs);

    // Real system PATH is preserved (so the script's own mkdir/touch still
    // resolve) but never carries the cargo bin dir: the row can only
    // materialize through the tool-home layer, not a widened PATH.
    const real_path = (mox.env.Env{ .process = std.testing.environ }).getAlloc(a, "PATH") catch "";
    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{
            .{ .name = "CARGO_HOME", .value = cargo_home },
            .{ .name = "PATH", .value = real_path },
        },
    });
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ cargo_bin, "cargotool" })));

    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);

    // The gate flipped within the same apply, and the binary really was
    // dropped into cargo_home/bin -- never onto $PATH.
    const live = try read(io, a, try h.liveOf(".testrc"));
    try std.testing.expect(std.mem.indexOf(u8, live, "export HAS_CARGOTOOL=1") != null);
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ cargo_bin, "cargotool" })));
    try std.testing.expect(std.mem.indexOf(u8, real_path, "fakecargo") == null);
}

test "apply: a pre-script names an arbitrary dir via $MOX_PATH; gates true same apply, post script sees it on PATH" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // "mypathtool" lives in a directory that is neither on $PATH nor any
    // detected tool home: only the explicit $MOX_PATH channel can
    // make it visible.
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n" ++
        "# mox: when tool=mypathtool\n" ++
        "export HAS_MYPATHTOOL=1\n" ++
        "# mox: end\n");

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const target_dir = try std.fs.path.join(a, &.{ root, "arbitrary-install-dir" });
    const marker = try std.fs.path.join(a, &.{ root, "post-saw-path.txt" });

    const ext = if (builtin.os.tag == .windows) ".ps1" else ".sh";
    const pre_body = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(
            a,
            "New-Item -ItemType Directory -Force -Path \"{s}\" | Out-Null\n" ++
                "Set-Content -LiteralPath \"{s}\\mypathtool\" -NoNewline -Value ''\n" ++
                "Add-Content -LiteralPath $env:MOX_PATH -Value \"{s}\"\n",
            .{ target_dir, target_dir, target_dir },
        )
    else
        try std.fmt.allocPrint(
            a,
            "#!/bin/sh\nmkdir -p \"{s}\"\ntouch \"{s}/mypathtool\"\necho \"{s}\" >> \"$MOX_PATH\"\n",
            .{ target_dir, target_dir, target_dir },
        );
    const pre_sub = try std.fmt.allocPrint(a, "repo/scripts/pre/00-moxpath{s}", .{ext});
    const pre_abs = try std.fs.path.join(a, &.{ root, pre_sub });
    try writeExecScript(io, &tmp, pre_sub, pre_body, pre_abs);

    // A post script writes "yes"/"no" to a marker depending on whether the
    // pre stage's $MOX_PATH addition shows up on ITS OWN PATH -- the
    // "subsequent scripts" half of the $MOX_PATH channel's contract.
    const post_body = if (builtin.os.tag == .windows)
        try std.fmt.allocPrint(
            a,
            "if ($env:PATH -split ';' -contains \"{s}\") {{ Set-Content -LiteralPath \"{s}\" -NoNewline -Value 'yes' }} else {{ Set-Content -LiteralPath \"{s}\" -NoNewline -Value 'no' }}\n",
            .{ target_dir, marker, marker },
        )
    else
        try std.fmt.allocPrint(
            a,
            "#!/bin/sh\ncase \":$PATH:\" in\n  *\":{s}:\"*) echo yes > \"{s}\" ;;\n  *) echo no > \"{s}\" ;;\nesac\n",
            .{ target_dir, marker, marker },
        );
    const post_sub = try std.fmt.allocPrint(a, "repo/scripts/post/00-checkpath{s}", .{ext});
    const post_abs = try std.fs.path.join(a, &.{ root, post_sub });
    try writeExecScript(io, &tmp, post_sub, post_body, post_abs);

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ target_dir, "mypathtool" })));

    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);

    // The gate flipped within the same apply...
    const live = try read(io, a, try h.liveOf(".testrc"));
    try std.testing.expect(std.mem.indexOf(u8, live, "export HAS_MYPATHTOOL=1") != null);
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ target_dir, "mypathtool" })));
    // ...and the post script's own PATH carried the addition.
    const saw = try read(io, a, marker);
    try std.testing.expectEqualStrings("yes", std.mem.trimEnd(u8, saw, "\r\n"));
}

test "apply: a relative $MOX_PATH line is a loud per-line warning, not a silent skip" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n");

    const ext = if (builtin.os.tag == .windows) ".ps1" else ".sh";
    const body = if (builtin.os.tag == .windows)
        "Add-Content -LiteralPath $env:MOX_PATH -Value 'not/absolute'\n"
    else
        "#!/bin/sh\necho 'not/absolute' >> \"$MOX_PATH\"\n";
    const sub = try std.fmt.allocPrint(a, "repo/scripts/pre/00-badpath{s}", .{ext});
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const abs = try std.fs.path.join(a, &.{ root, sub });
    try writeExecScript(io, &tmp, sub, body, abs);

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);

    try std.testing.expect(std.mem.indexOf(u8, applied.err, "MOX_PATH") != null);
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "not/absolute") != null);
    try std.testing.expect(std.mem.indexOf(u8, applied.err, ":1:") != null);
}

// Partial-ownership lifecycle: onboarding via `add --own` and the partial
// semantics of add -r, remove, mv, export, and doctor.

test "add --own: extracts raw spans with comments, preserves attribute comments, apply adopts cleanly" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const live_content =
        \\model = "gpt"
        \\
        \\[tui.keymap.global]
        \\# prefer plain enter
        \\submit = "enter"
        \\
        \\[state]
        \\count = 1
        \\
    ;
    try writeRepo(io, &tmp, "home/app.toml", live_content);
    // The attributes file is user-authored and carries no ownership; the
    // declaration lands in the new source's head instead.
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "# hand-maintained attributes\n[\".ssh/config\"]\nmode = \"0600\"\n");

    const live = try h.liveOf("app.toml");
    const r = try h.run(&.{ "mox", "add", "--own", "tui.keymap.global", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "own: 1 key-path") != null);
    // model and state stay the program's; tui is an owned ancestor.
    try std.testing.expect(std.mem.indexOf(u8, r.out, "2 top-level live entries remain unowned") != null);

    // The source is the head declaration plus the RAW span: the user's
    // comment survives verbatim. The span ends at the table's last content
    // line, so the blank line that trailed it stays with the live remainder.
    const src = try read(io, a, try h.srcOf("app.toml"));
    try std.testing.expectEqualStrings("# mox: own tui.keymap.global\n[tui.keymap.global]\n# prefer plain enter\nsubmit = \"enter\"\n", src);

    const attrs = try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" }));
    try std.testing.expect(std.mem.indexOf(u8, attrs, "# hand-maintained attributes") != null);
    try std.testing.expect(std.mem.indexOf(u8, attrs, "mode = \"0600\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, attrs, "own") == null);

    // Extracted == live owned content, so the first apply adopts cleanly and
    // changes no live byte.
    const apply = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), apply.rc);
    try std.testing.expect(std.mem.indexOf(u8, apply.out, "adopted") != null);
    try std.testing.expectEqualStrings(live_content, try read(io, a, live));
}

test "add --own: a symlinked live path captures through the link; apply patches the target" {
    // Creating a symlink needs a POSIX-class filesystem.
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const live_content =
        \\model = "gpt"
        \\
        \\[tui.keymap.global]
        \\submit = "enter"
        \\
    ;
    try writeRepo(io, &tmp, "home/real-app.toml", live_content);
    const live = try h.liveOf("app.toml");
    const target = try h.liveOf("real-app.toml");
    try Io.Dir.cwd().symLink(io, "real-app.toml", live, .{});

    // Onboards through the link: the target's bytes are captured, the live
    // path stays the link.
    const r = try h.run(&.{ "mox", "add", "--own", "tui.keymap.global", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const src = try read(io, a, try h.srcOf("app.toml"));
    try std.testing.expectEqualStrings("# mox: own tui.keymap.global\n[tui.keymap.global]\nsubmit = \"enter\"\n", src);

    // First apply adopts; a source change then patches the TARGET while the
    // link survives.
    const r1 = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own tui.keymap.global\n[tui.keymap.global]\nsubmit = \"ctrl-enter\"\n");
    const r2 = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    const link_st = try Io.Dir.cwd().statFile(io, live, .{ .follow_symlinks = false });
    try std.testing.expect(link_st.kind == .sym_link);
    try std.testing.expectEqualStrings(
        "model = \"gpt\"\n\n[tui.keymap.global]\nsubmit = \"ctrl-enter\"\n",
        try read(io, a, target),
    );

    // A dangling link still refuses, with nothing captured.
    const dangling = try h.liveOf("dangling.toml");
    try Io.Dir.cwd().symLink(io, "no-such.toml", dangling, .{});
    const bad = try h.run(&.{ "mox", "add", "--own", "x", dangling });
    try std.testing.expectEqual(@as(u8, 1), bad.rc);
    try std.testing.expect(std.mem.indexOf(u8, bad.err, "dangling symlink") != null);
    try std.testing.expect(!exists(io, try h.srcOf("dangling.toml")));
}

test "apply: a machine facts file that is a directory is named, not surfaced as an error name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "base\n");
    try tmp.dir.createDirPath(io, "home/.config/mox/facts.toml");
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "facts.toml: is a directory") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "IsDir") == null);
}

test "apply: a machine facts file over the size limit is named, not surfaced as an error name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "base\n");
    try tmp.dir.createDirPath(io, "home/.config/mox");
    const big = try a.alloc(u8, (128 << 10));
    @memset(big, 'a');
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/mox/facts.toml", .data = big });
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "facts.toml: larger than the 64 KiB") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "StreamTooLong") == null);
}

test "apply: a machine facts file behind an unreadable directory is named, not surfaced as an error name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    if (builtin.os.tag == .windows or std.c.getuid() == 0) return; // a 0o000 dir is not a barrier here
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "base\n");
    try tmp.dir.createDirPath(io, "home/.config/mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/mox/facts.toml", .data = "profile = \"work\"\n" });
    const cfg = try std.fs.path.join(a, &.{ h.root, "home", ".config", "mox" });
    try chmodPath(a, cfg, 0o000);
    defer chmodPath(a, cfg, 0o755) catch {};
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "facts.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "cannot read") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "AccessDenied") == null);
}

test "edit: the editor is spawned under the environment mox was given, not the process's own" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const marker = try std.fs.path.join(a, &.{ root, "editor-env" });

    // A stand-in $EDITOR that records the value of a variable only the
    // environment mox supplies carries; the process running the test does not.
    const editor = if (builtin.os.tag == .windows) cmd: {
        const abs = try std.fs.path.join(a, &.{ root, "env-editor.ps1" });
        const body = try std.fmt.allocPrint(a, "Set-Content -LiteralPath '{s}' -NoNewline -Value $env:MOX_PROBE_EDIT\r\n", .{marker});
        try writeExecScript(io, &tmp, "env-editor.ps1", body, abs);
        break :cmd try std.fmt.allocPrint(a, "powershell -NoProfile -File {s}", .{abs});
    } else cmd: {
        const abs = try std.fs.path.join(a, &.{ root, "env-editor.sh" });
        const body = try std.fmt.allocPrint(a, "#!/bin/sh\nprintf '%s' \"$MOX_PROBE_EDIT\" > \"{s}\"\n", .{marker});
        try writeExecScript(io, &tmp, "env-editor.sh", body, abs);
        break :cmd abs;
    };

    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .editor = editor,
        .extra_env = &.{.{ .name = "MOX_PROBE_EDIT", .value = "under-mox-env" }},
    });
    try writeRepo(io, &tmp, "repo/src/.zshrc", "original\n");

    const r = try h.run(&.{ "mox", "edit", ".zshrc" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("under-mox-env", std.mem.trimEnd(u8, try read(io, a, marker), "\r\n"));
}

test "add --own: a declared path absent from the live file is an error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/app.toml", "present = 1\n");
    const live = try h.liveOf("app.toml");

    const r = try h.run(&.{ "mox", "add", "--own", "missing.table", live });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "missing.table") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "--own-absent") != null);
    // Nothing was captured or recorded.
    try std.testing.expect(!exists(io, try h.srcOf("app.toml")));
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })));
}

test "add --own-absent: the declared path flows to enforced absence" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/app.toml", "[keep]\nk = 1\n\n[gone]\ng = 1\n");
    const live = try h.liveOf("app.toml");

    const r = try h.run(&.{ "mox", "add", "--own", "keep", "--own-absent", "gone", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const src = try read(io, a, try h.srcOf("app.toml"));
    try std.testing.expect(std.mem.indexOf(u8, src, "# mox: own keep\n# mox: own gone\n") != null);
    // The absent path contributed no content to the source body.
    try std.testing.expect(std.mem.indexOf(u8, src, "[gone]") == null);

    // Live still holds [gone] and no record exists: first contact for the
    // enforced absence, so removal is drift until forced.
    const drift = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), drift.rc);
    try std.testing.expect(std.mem.indexOf(u8, drift.out, "drifted, left untouched") != null);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, live), "[gone]") != null);

    const forced = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), forced.rc);
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "[gone]") == null);
    try std.testing.expect(std.mem.indexOf(u8, after, "k = 1") != null);
}

test "add --own --gate: the gate line follows the directives and a matching machine patches" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    const live_content = "[tui]\nsubmit = \"enter\"\n\n[state]\ncount = 1\n";
    try writeRepo(io, &tmp, "home/app.toml", live_content);
    const live = try h.liveOf("app.toml");

    const r = try h.run(&.{ "mox", "add", "--own", "tui", "--gate", "os=darwin", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // The gate holds on this machine: no warning.
    try std.testing.expect(std.mem.indexOf(u8, r.err, "does not hold") == null);
    // The head is the ownership directives, then the whole-file gate.
    const src = try read(io, a, try h.srcOf("app.toml"));
    try std.testing.expect(std.mem.startsWith(u8, src, "# mox: own tui\n# mox: when os=darwin\n[tui]\n"));

    // The gate holds here: first apply adopts, and a source change patches
    // the owned span while the program's remainder survives byte-for-byte.
    const adopt = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), adopt.rc);
    try std.testing.expect(std.mem.indexOf(u8, adopt.out, "adopted") != null);

    const changed = try std.mem.replaceOwned(u8, a, src, "\"enter\"", "\"tab\"");
    try writeRepo(io, &tmp, "repo/src/app.toml", changed);
    const apply = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), apply.rc);
    const after = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, after, "submit = \"tab\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, after, "[state]\ncount = 1\n") != null);
    // No directive line reaches the live file.
    try std.testing.expect(std.mem.indexOf(u8, after, "mox:") == null);
}

test "add --own --gate: a machine where the gate fails leaves the live file untouched" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "linux" });
    const live_content = "[tui]\nsubmit = \"enter\"\n";
    try writeRepo(io, &tmp, "home/app.toml", live_content);
    const live = try h.liveOf("app.toml");

    const r = try h.run(&.{ "mox", "add", "--own", "tui", "--gate", "os=darwin", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // The add succeeds, but the user is told this machine will skip the file.
    try std.testing.expect(std.mem.indexOf(u8, r.err, "gate `os=darwin` does not hold on this machine; the file will not apply here until the axis is bound") != null);

    const apply = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), apply.rc);
    try std.testing.expect(std.mem.indexOf(u8, apply.out, "skipped") != null);
    try std.testing.expectEqualStrings(live_content, try read(io, a, live));
    // No owned record exists for the gated-off target.
    try std.testing.expect(!(try testutil.anyRecord(h, .owned)));

    // status reports the gated partial with its inventory annotation.
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), s.rc);
    try std.testing.expect(std.mem.indexOf(u8, s.out, "GATED") != null);
    try std.testing.expect(std.mem.indexOf(u8, s.out, "app.toml  (own 1)") != null);
}

test "add --disown --gate: a strict-JSON target records its declaration and gate as attributes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/settings.json", "{\n  \"theme\": \"dark\",\n  \"model\": \"m\"\n}\n");
    const live = try h.liveOf("settings.json");

    const r = try h.run(&.{ "mox", "add", "--disown", "model", "--gate", "tool=codex", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // The source is the owned complement as strict JSON, no mox syntax.
    const src = try read(io, a, try h.srcOf("settings.json"));
    try std.testing.expectEqualStrings("{\n  \"theme\": \"dark\"\n}\n", src);
    _ = try json_mod.parse(a, src, .{});
    try std.testing.expectEqualStrings(
        "[\"settings.json\"]\ndisown = [\"model\"]\nwhen = \"tool=codex\"\n",
        try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })),
    );
}

test "add --gate: a malformed expression or a gate without ownership is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/app.toml", "[tui]\nk = 1\n");
    const live = try h.liveOf("app.toml");

    // A dropped `or`: refused with the parser's diagnostic, nothing written.
    const bad = try h.run(&.{ "mox", "add", "--own", "tui", "--gate", "os=darwin os=linux", live });
    try std.testing.expectEqual(@as(u8, 1), bad.rc);
    try std.testing.expect(std.mem.indexOf(u8, bad.err, "os=darwin os=linux") != null);
    try std.testing.expect(std.mem.indexOf(u8, bad.err, "UnexpectedTrailingTokens") != null);
    try std.testing.expect(!exists(io, try h.srcOf("app.toml")));

    // --gate gates the created partial source; a whole-file add has none.
    // Declared on the command, so the parser refuses it as a usage error (2)
    // before the body runs, and the reason comes from the declaration.
    const alone = try h.run(&.{ "mox", "add", "--gate", "os=darwin", live });
    try std.testing.expectEqual(@as(u8, 2), alone.rc);
    try std.testing.expect(std.mem.indexOf(
        u8,
        alone.err,
        "--gate requires one of --own, --own-absent, --disown (it gates the created partial source)",
    ) != null);
    try std.testing.expect(!exists(io, try h.srcOf("app.toml")));
}

test "add: a whole-file add of a partially owned target is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/app.toml", "[tui]\nk = 1\n");
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own tui\n[tui]\nk = 1\n");

    const r = try h.run(&.{ "mox", "add", try h.liveOf("app.toml") });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "partially owned") != null);
    try std.testing.expectEqualStrings("# mox: own tui\n[tui]\nk = 1\n", try read(io, a, try h.srcOf("app.toml")));
}

test "add -r: a partially owned target is skipped with an explicit reason" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/cfg/app.toml", "[tui]\nk = 1\n");
    try writeRepo(io, &tmp, "home/cfg/plain.txt", "text\n");
    try writeRepo(io, &tmp, "repo/src/cfg/app.toml", "# mox: own tui\n[tui]\nk = 1\n");

    const dir = try std.fs.path.join(a, &.{ h.home, "cfg" });
    const r = try h.run(&.{ "mox", "add", "-r", dir });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "partially owned") != null);
    try std.testing.expect(exists(io, try h.srcOf("cfg/plain.txt")));
    // The partial source keeps its declaration; nothing overwrote it.
    try std.testing.expectEqualStrings("# mox: own tui\n[tui]\nk = 1\n", try read(io, a, try h.srcOf("cfg/app.toml")));
}

test "remove: --purge is refused on a partial target; plain remove forgets the owned record" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own tui\n[tui]\nk = 1\n");
    _ = try h.run(&.{ "mox", "apply" });

    const live = try h.liveOf("app.toml");
    try std.testing.expect(try testutil.hasRecord(h, live, .owned));

    const purge = try h.run(&.{ "mox", "remove", "app.toml", "--purge" });
    try std.testing.expectEqual(@as(u8, 1), purge.rc);
    try std.testing.expect(std.mem.indexOf(u8, purge.err, "--purge is refused") != null);
    // Nothing was touched by the refusal.
    try std.testing.expect(exists(io, live));
    try std.testing.expect(exists(io, try h.srcOf("app.toml")));

    const r = try h.run(&.{ "mox", "remove", "app.toml" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // Live file untouched (both regions), source trashed, and the owned
    // record forgotten so a later re-add is first contact again.
    try std.testing.expect(exists(io, live));
    try std.testing.expect(!exists(io, try h.srcOf("app.toml")));
    try std.testing.expect(!try testutil.hasRecord(h, live, .owned));
}

test "mv: a partial target moves no state, and the next apply leaves the old live file in place" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own tui\n[tui]\nk = 1\n");
    _ = try h.run(&.{ "mox", "apply" });

    const old_live = try h.liveOf("app.toml");
    const new_live = try h.liveOf("app2.toml");

    const r = try h.run(&.{ "mox", "mv", "app.toml", "app2.toml" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "leaves the old live file in place, no longer managed") != null);

    // The declaration travels inside the renamed source file; no record moves.
    const moved = try read(io, a, try h.srcOf("app2.toml"));
    try std.testing.expect(std.mem.indexOf(u8, moved, "# mox: own tui") != null);
    try std.testing.expect(try testutil.hasRecord(h, old_live, .owned));
    try std.testing.expect(!try testutil.hasRecord(h, new_live, .owned));

    // A live file at the new path holding the content is first contact,
    // adopted; the old file stays, its record forgotten.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = new_live, .data = try read(io, a, old_live) });
    const apply = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), apply.rc);
    try std.testing.expect(std.mem.indexOf(u8, apply.out, "adopted") != null);
    try std.testing.expect(std.mem.indexOf(u8, apply.out, try tilde(a, "left ~/app.toml in place (no longer managed)")) != null);
    try std.testing.expect(exists(io, old_live));
    try std.testing.expect(!try testutil.hasRecord(h, old_live, .owned));
    try std.testing.expect(try testutil.hasRecord(h, new_live, .owned));
}

test "export: a partial target bakes its canonical owned serialization" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const source = "[tui]\nk = 1\n";
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own tui\n" ++ source);

    const out_dir = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", out_dir });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    // The export is the owned contract in canonical form, not a whole file.
    const doc = try mox.apply.partial.OwnedDoc.parse(a, .toml, source);
    const paths = [_]mox.source.tree.OwnPath{
        .{ .raw = "tui", .segments = try mox.source.keypath.parse(a, "tui") },
    };
    const want = try mox.apply.canonical.canonicalOwned(a, &doc, &paths);
    const baked = try read(io, a, try std.fs.path.join(a, &.{ out_dir, "app.toml" }));
    try std.testing.expectEqualStrings(want, baked);
}

test "add --disown: the live file minus the program's spans becomes the source, comments kept" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const live_content =
        \\{
        \\  // the user's theme
        \\  "theme": "dark",
        \\  "model": "test-model-4.1",
        \\  "editor": "nvim"
        \\}
        \\
    ;
    try writeRepo(io, &tmp, "home/settings.json", live_content);
    const live = try h.liveOf("settings.json");

    const bad = try h.run(&.{ "mox", "add", "--disown", "model", "--own", "theme", live });
    // A declared conflict: refused by the parser as a usage error (2).
    try std.testing.expectEqual(@as(u8, 2), bad.rc);
    try std.testing.expect(std.mem.indexOf(u8, bad.err, "own and disown are exclusive per file") != null);

    const r = try h.run(&.{ "mox", "add", "--disown", "model", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "disown: 1 key-path") != null);

    // The source is the raw complement under the declaration: the user's
    // comment survives, the program's key is gone.
    const src = try read(io, a, try h.srcOf("settings.json"));
    try std.testing.expect(std.mem.indexOf(u8, src, "// mox: disown model") != null);
    try std.testing.expect(std.mem.indexOf(u8, src, "// the user's theme") != null);
    try std.testing.expect(std.mem.indexOf(u8, src, "model") != null); // the directive names it
    try std.testing.expect(std.mem.indexOf(u8, src, "test-model-4.1") == null);

    // First apply adopts cleanly and changes no live byte.
    const apply = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), apply.rc);
    try std.testing.expect(std.mem.indexOf(u8, apply.out, "adopted") != null);
    try std.testing.expectEqualStrings(live_content, try read(io, a, live));
}

test "add --disown: an extraction that cannot re-apply is refused with nothing written" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // The whole live file is the disowned subtree: the complement is empty,
    // and an indented block span cannot be re-applied into an empty
    // document. The add-time round-trip gate must refuse UP FRONT instead
    // of writing a source that fails on every later apply.
    try writeRepo(io, &tmp, "home/data.yaml", "survey:\n  state: 1\n");
    const live = try h.liveOf("data.yaml");

    const r = try h.run(&.{ "mox", "add", "--disown", "survey.state", live });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "does not re-apply cleanly") != null);
    try std.testing.expect(!exists(io, try h.srcOf("data.yaml")));
    // The live file is untouched.
    try std.testing.expectEqualStrings("survey:\n  state: 1\n", try read(io, a, live));
}

test "add --disown: a declared path absent from the live file is an error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/settings.json", "{\n  \"theme\": \"dark\"\n}\n");
    const live = try h.liveOf("settings.json");

    const r = try h.run(&.{ "mox", "add", "--disown", "model", live });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "model") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not present") != null);
    try std.testing.expect(!exists(io, try h.srcOf("settings.json")));
}

const json_mod = @import("json");

test "add --disown: a suffix run of members with a quoted key extracts and applies cleanly" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const live_content = "{\n  \"theme\": \"dark\",\n  \"editor\": \"nvim\",\n  \"the model\": \"m1\"\n}\n";
    try writeRepo(io, &tmp, "home/settings.json", live_content);
    const live = try h.liveOf("settings.json");

    // Disowning the object's LAST TWO members must not leave the preceding
    // member's separator dangling in the extracted source.
    const r = try h.run(&.{ "mox", "add", "--disown", "editor", "--disown", "\"the model\"", live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const src = try read(io, a, try h.srcOf("settings.json"));
    try std.testing.expectEqualStrings("{\n  \"theme\": \"dark\"\n}\n", src);
    try std.testing.expectEqualStrings(
        "[\"settings.json\"]\ndisown = [\"editor\", \"\\\"the model\\\"\"]\n",
        try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })),
    );

    // With the program keys present, the first apply adopts byte-for-byte.
    const adopt = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), adopt.rc);
    try std.testing.expect(std.mem.indexOf(u8, adopt.out, "adopted") != null);
    try std.testing.expectEqualStrings(live_content, try read(io, a, live));

    // A reassert splices the live spans back in and the result is STRICT
    // JSON -- no dangling separator ever reaches the live file.
    try writeRepo(io, &tmp, "repo/src/settings.json", "{\n  \"theme\": \"light\"\n}\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const patched = try read(io, a, live);
    try std.testing.expect(std.mem.indexOf(u8, patched, "\"theme\": \"light\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, patched, "\"the model\": \"m1\"") != null);
    _ = try json_mod.parse(a, patched, .{});

    // With the program keys ABSENT the spans contribute nothing: the live
    // file is exactly the composed text, still strict JSON.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "{\n  \"theme\": \"light\"\n}\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const absent = try read(io, a, live);
    try std.testing.expectEqualStrings("{\n  \"theme\": \"light\"\n}\n", absent);
    _ = try json_mod.parse(a, absent, .{});
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

/// Bounds every FIFO-guard e2e below. With the kind guard intact no command
/// ever opens the FIFO, and this loop just polls `done`. If a regression made
/// a command open the FIFO for reading, that open blocks waiting for a
/// writer -- the loop connects one and closes it, so the blocked open
/// returns, the read sees immediate EOF, and the test FAILS on its
/// assertions instead of hanging CI. A hard wall-clock cap aborts the test
/// process if the command still has not returned.
fn fifoRelief(io: Io, path_z: [*:0]const u8, done: *std.atomic.Value(bool)) void {
    var waited_ms: u64 = 0;
    while (!done.load(.acquire)) {
        const fd = std.c.open(path_z, .{ .ACCMODE = .WRONLY, .NONBLOCK = true });
        if (fd >= 0) _ = std.c.close(fd);
        io.sleep(.fromMilliseconds(10), .awake) catch {};
        waited_ms += 10;
        if (waited_ms > 60_000) {
            std.debug.print("fifoRelief: command still running after 60s; aborting\n", .{});
            std.process.exit(1);
        }
    }
}

const FifoGuard = struct {
    done: *std.atomic.Value(bool),
    fut: Io.Future(void),

    fn start(a: std.mem.Allocator, io: Io, fifo_abs: []const u8) !FifoGuard {
        const done = try a.create(std.atomic.Value(bool));
        done.* = .init(false);
        const path_z = try a.dupeSentinel(u8, fifo_abs, 0);
        return .{ .done = done, .fut = io.async(fifoRelief, .{ io, path_z.ptr, done }) };
    }

    fn stop(self: *FifoGuard, io: Io) void {
        self.done.store(true, .release);
        self.fut.await(io);
    }
};

test "add: a FIFO is refused as not a regular file, never opened" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no FIFOs
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const fifo = try h.homePath("pipe.toml");
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, fifo, 0), 0o644));
    var guard = try FifoGuard.start(a, io, fifo);
    defer guard.stop(io);

    const r = try h.run(&.{ "mox", "add", fifo });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not a regular file") != null);
    try std.testing.expect(!exists(io, try h.srcOf("pipe.toml")));

    // The partial route refuses the same way, before any extraction read.
    const own = try h.run(&.{ "mox", "add", "--own", "tui", fifo });
    try std.testing.expectEqual(@as(u8, 1), own.rc);
    try std.testing.expect(std.mem.indexOf(u8, own.err, "not a regular file") != null);
}

test "add: refuses while another live process holds the lock" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/notes.txt", "n\n");

    // A live process (this test) already holds the lock.
    const held = try mox.state.lock.acquire(a, io, h.state, .explicit, "apply");
    defer held.acquired.release();

    const r = try h.run(&.{ "mox", "add", "notes.txt" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "lock held") != null);
    try std.testing.expect(!exists(io, try h.srcOf("notes.txt")));
}

test "add -r: a directory outside HOME is refused at the top level" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "elsewhere/x.conf", "x\n");
    const outside = try std.fs.path.join(a, &.{ h.root, "elsewhere" });

    const r = try h.run(&.{ "mox", "add", "-r", outside });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "outside HOME") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Added") == null);
}

test "add -r: captures a symlink, reports a FIFO as skipped with a reason" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no FIFOs
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/.config/app/a.conf", "a\n");
    const link = try h.homePath(".config/app/link.conf");
    try Io.Dir.cwd().symLink(io, "a.conf", link, .{});
    const fifo = try h.homePath(".config/app/pipe");
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, fifo, 0), 0o644));
    var guard = try FifoGuard.start(a, io, fifo);
    defer guard.stop(io);

    const r = try h.run(&.{ "mox", "add", "-r", ".config/app" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Added 2 file(s); 1 skipped, 0 failed") != null);
    const skip_line = try std.fmt.allocPrint(
        a,
        "skipping ~{c}.config{c}app{c}pipe (not a regular file)",
        .{ std.fs.path.sep, std.fs.path.sep, std.fs.path.sep },
    );
    try std.testing.expect(std.mem.indexOf(u8, r.out, skip_line) != null);

    // The symlink was captured like single add captures it: a regular source
    // file holding the target string, flagged in attributes.
    try std.testing.expectEqualStrings("a.conf", try read(io, a, try h.srcOf(".config/app/link.conf")));
    var attrs = try mox.source.attributes.load(a, io, h.repo);
    try std.testing.expect(attrs.symlink(".config/app/link.conf"));
    try std.testing.expect(!exists(io, try h.srcOf(".config/app/pipe")));
}

test "apply: a FIFO at a live path is reported, never opened, and the run continues" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no FIFOs
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // A whole-file target whose live path is a FIFO, a partial target whose
    // live path is a FIFO, and a healthy sibling that must still be written.
    try writeRepo(io, &tmp, "repo/src/.zshrc", "ok\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml", "# mox: own tui\n[tui]\nx = 1\n");
    try writeRepo(io, &tmp, "repo/src/healthy.conf", "fine\n");
    const fifo_whole = try h.homePath(".zshrc");
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, fifo_whole, 0), 0o644));
    try tmp.dir.createDirPath(io, "home/.config");
    const fifo_partial = try h.homePath(".config/app.toml");
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, fifo_partial, 0), 0o644));
    var g1 = try FifoGuard.start(a, io, fifo_whole);
    defer g1.stop(io);
    var g2 = try FifoGuard.start(a, io, fifo_partial);
    defer g2.stop(io);

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not a regular file") != null);
    // Both FIFO targets are reported individually, and neither was replaced.
    try std.testing.expect(std.mem.indexOf(u8, r.err, ".zshrc") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "app.toml") != null);
    const st = try Io.Dir.cwd().statFile(io, fifo_whole, .{ .follow_symlinks = false });
    try std.testing.expect(st.kind == .named_pipe);
    // The stray FIFOs did not brick the run: the sibling still landed.
    try std.testing.expectEqualStrings("fine\n", try read(io, a, try h.liveOf("healthy.conf")));
}

test "status and diff: a FIFO at a live path is an ERROR line, never opened" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no FIFOs
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "ok\n");
    try writeRepo(io, &tmp, "repo/src/healthy.conf", "fine\n");
    const fifo = try h.homePath(".zshrc");
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, fifo, 0), 0o644));
    var guard = try FifoGuard.start(a, io, fifo);
    defer guard.stop(io);

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), st.rc);
    // Rows name a file the way a human reads it: contracted against HOME.
    const err_line = try std.fmt.allocPrint(a, "ERROR    ~{c}.zshrc", .{std.fs.path.sep});
    try std.testing.expect(std.mem.indexOf(u8, st.out, err_line) != null);
    // The healthy sibling still reports (MISSING: not applied yet).
    try std.testing.expect(std.mem.indexOf(u8, st.out, "healthy.conf") != null);

    const df = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 0), df.rc);
    try std.testing.expect(std.mem.indexOf(u8, df.err, "not a regular file") != null);
    // The sibling still diffs (absent live vs composed).
    try std.testing.expect(std.mem.indexOf(u8, df.out, "healthy.conf") != null);
}

test "commit: a FIFO at a recorded live path is manual, never opened, and exits 1" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no FIFOs
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "ok\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    // The applied regular file was replaced by a FIFO out from under mox.
    const live = try h.liveOf(".zshrc");
    try Io.Dir.cwd().deleteFile(io, live);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, live, 0), 0o644));
    var guard = try FifoGuard.start(a, io, live);
    defer guard.stop(io);

    const manual = try std.fmt.allocPrint(a, "  manual: ~{c}.zshrc (not a regular file)\n", .{std.fs.path.sep});
    const dry = try h.run(&.{ "mox", "commit", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 1), dry.rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\nmox commit: 0 routable, 0 coupled, 1 manual (report only; run without --dry-run on a terminal to apply)\n", .{manual}), dry.out);
    try std.testing.expectEqualStrings("", dry.err);
    const r = try h.run(&.{ "mox", "commit", "--yes" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\nmox commit: 0 routed, 0 coupled, 1 manual\n", .{manual}), r.out);
    try std.testing.expectEqualStrings("", r.err);
    // The source is untouched.
    try std.testing.expectEqualStrings("ok\n", try read(io, a, try h.srcOf(".zshrc")));
}

test "commit: a FIFO at a recorded generator leaf is manual, never opened, and exits 1" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no FIFOs
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/gen.inc", "# mox: for entry in \"data/entries.toml\" into \"id-<entry.slug>.inc\"\nkey=<entry.value>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/entries.toml", "[[entries]]\nslug = \"a\"\nvalue = \"1\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    const live = try h.liveOf("id-a.inc");
    try Io.Dir.cwd().deleteFile(io, live);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, live, 0), 0o644));
    var guard = try FifoGuard.start(a, io, live);
    defer guard.stop(io);

    const r = try h.run(&.{ "mox", "commit", "--yes" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "  manual: ~{c}id-a.inc (not a regular file)\n\nmox commit: 0 routed, 0 coupled, 1 manual\n", .{std.fs.path.sep}), r.out);
    try std.testing.expectEqualStrings("", r.err);
    try std.testing.expectEqualStrings("[[entries]]\nslug = \"a\"\nvalue = \"1\"\n", try read(io, a, try std.fs.path.join(a, &.{ h.repo, "data", "entries.toml" })));
}

test "commit: a FIFO at a recorded symlink path is manual, never opened, and exits 1" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no FIFOs
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/mylink", "/tmp/mox-old-target\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"mylink\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    const live = try h.liveOf("mylink");
    try Io.Dir.cwd().deleteFile(io, live);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(try a.dupeSentinel(u8, live, 0), 0o644));
    var guard = try FifoGuard.start(a, io, live);
    defer guard.stop(io);

    const manual = try std.fmt.allocPrint(a, "  manual: ~{c}mylink (not a regular file)\n", .{std.fs.path.sep});
    const dry = try h.run(&.{ "mox", "commit", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 1), dry.rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\nmox commit: 0 routable, 0 coupled, 1 manual (report only; run without --dry-run on a terminal to apply)\n", .{manual}), dry.out);
    try std.testing.expectEqualStrings("", dry.err);
    const r = try h.run(&.{ "mox", "commit", "--yes" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\nmox commit: 0 routed, 0 coupled, 1 manual\n", .{manual}), r.out);
    try std.testing.expectEqualStrings("", r.err);
    try std.testing.expectEqualStrings("/tmp/mox-old-target\n", try read(io, a, try h.srcOf("mylink")));
}

test "doctor: an attributes entry no managed target derives is an advisory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.ssh/config", "Host x\n");
    // One entry a managed target derives, one orphan (a `./`-era remnant).
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml",
        \\["./old.conf"]
        \\mode = "0600"
        \\
        \\[".ssh/config"]
        \\mode = "0600"
        \\
    );

    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "orphaned-attribute ./old.conf") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "orphaned-attribute .ssh/config") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "advisory item(s)") != null);
}

// Repo-reach and remote-edge commands. `mox path` and `mox git` are pure
// reach; `publish` and `update` drive a real git remote, so those build a
// bare repo and a clone inside the harness root -- nothing here ever touches
// a network remote.

/// Environment for the fixture's own git calls: no ambient user config, no
/// terminal prompt, and a ceiling so git cannot walk up into mox's own
/// checkout (the harness root lives inside it).
fn gitEnv(h: Harness) !std.process.Environ.Map {
    var m = std.process.Environ.Map.init(h.a);
    try m.put("PATH", std.testing.environ.getAlloc(h.a, "PATH") catch "");
    try m.put("HOME", h.root);
    try m.put("GIT_CEILING_DIRECTORIES", h.root);
    try m.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try m.put("GIT_CONFIG_SYSTEM", "/dev/null");
    try m.put("GIT_TERMINAL_PROMPT", "0");
    if (@import("builtin").os.tag == .windows) {
        try m.put("PATHEXT", std.testing.environ.getAlloc(h.a, "PATHEXT") catch "");
        try m.put("SystemRoot", std.testing.environ.getAlloc(h.a, "SystemRoot") catch "");
    }
    return m;
}

fn git(h: Harness, dir: []const u8, argv: []const []const u8) !std.process.RunResult {
    var env = try gitEnv(h);
    return std.process.run(h.a, h.io, .{ .argv = argv, .cwd = .{ .path = dir }, .environ_map = &env });
}

fn gitOk(h: Harness, dir: []const u8, argv: []const []const u8) !void {
    const r = try git(h, dir, argv);
    switch (r.term) {
        .exited => |c| if (c != 0) {
            std.debug.print("git {s} failed in {s}: {s}\n", .{ argv[1], dir, r.stderr });
            return error.GitFailed;
        },
        else => return error.GitFailed,
    }
}

fn requireGit(h: Harness) !void {
    _ = std.process.run(h.a, h.io, .{ .argv = &.{ "git", "--version" } }) catch |e| switch (e) {
        error.FileNotFound => return error.SkipZigTest,
        else => return e,
    };
}

/// Make `h.repo` a git clone of a bare remote under the harness root, with a
/// committed `src/` so publish and update have history to move.
///
/// Identity is set in the repo's local config so no ambient one is consulted.
/// Ambient *config* cannot reach here at all: mox spawns git with the
/// environment the harness handed it, whose HOME is the isolated one, so git
/// finds no `~/.gitconfig` -- and therefore none of the operator's commit
/// signing or credential helpers.
fn gitRepo(h: Harness, tmp: *std.testing.TmpDir) ![]const u8 {
    try requireGit(h);
    const remote = try std.fs.path.join(h.a, &.{ h.root, "remote.git" });
    try gitOk(h, h.root, &.{ "git", "init", "-q", "--bare", "-b", "main", remote });
    try gitOk(h, h.root, &.{ "git", "init", "-q", "-b", "main", h.repo });
    try gitOk(h, h.repo, &.{ "git", "config", "user.email", "mox-test@example.invalid" });
    try gitOk(h, h.repo, &.{ "git", "config", "user.name", "mox test" });
    // Git for Windows defaults core.autocrlf=true, which rewrites LF to CRLF
    // on checkout -- the fixture would then be asserting git's platform
    // default rather than what mox composed.
    try gitOk(h, h.repo, &.{ "git", "config", "core.autocrlf", "false" });
    try gitOk(h, h.repo, &.{ "git", "remote", "add", "origin", remote });
    try writeRepo(h.io, tmp, "repo/src/.zshrc", "export A=1\n");
    try gitOk(h, h.repo, &.{ "git", "add", "--", "src/.zshrc" });
    try gitOk(h, h.repo, &.{ "git", "commit", "-qm", "init" });
    try gitOk(h, h.repo, &.{ "git", "push", "-q", "-u", "origin", "main" });
    return remote;
}

/// A clone of `remote` standing in for a second machine.
fn otherClone(h: Harness, remote: []const u8, name: []const u8) ![]const u8 {
    const dir = try std.fs.path.join(h.a, &.{ h.root, name });
    try gitOk(h, h.root, &.{ "git", "clone", "-q", remote, dir });
    try gitOk(h, dir, &.{ "git", "config", "user.email", "mox-test@example.invalid" });
    try gitOk(h, dir, &.{ "git", "config", "user.name", "mox test" });
    try gitOk(h, dir, &.{ "git", "config", "core.autocrlf", "false" });
    return dir;
}

fn headSubject(h: Harness, dir: []const u8) ![]const u8 {
    const r = try git(h, dir, &.{ "git", "log", "-1", "--pretty=%s" });
    return std.mem.trim(u8, r.stdout, " \t\r\n");
}

test "path: stdout is the repo dir alone, so cd $(mox path) works" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);

    const r = try h.run(&.{ "mox", "path" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // Exactly the path and a newline: no `~` contraction, no second line,
    // nothing command substitution would carry into a cd.
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{h.repo}), r.out);
}

/// Run the built mox binary as a real subprocess, under the harness's own
/// environment. `mox git` inherits stdio to hand git the terminal, which is
/// observable only from outside this test process -- in-process, git's output
/// would land in the build runner's protocol stream rather than anywhere a
/// test can read.
fn runExe(h: Harness, argv: []const []const u8) !std.process.RunResult {
    var env = try gitEnv(h);
    return runExeEnv(h, &env, argv);
}

/// The built mox binary's absolute path. The build emits a path relative to
/// the build root, and a child runs with cwd HOME, so it has to be absolutized
/// against the test process's own directory before it means anything there.
fn builtMox(h: Harness) ![]const u8 {
    if (std.fs.path.isAbsolute(exe_options.mox_exe)) return exe_options.mox_exe;
    return std.fs.path.join(h.a, &.{ try std.process.currentPathAlloc(h.io, h.a), exe_options.mox_exe });
}

/// `runExe` with a caller-prepared environment. A backend or editor stub has
/// to be on the PATH of the process that spawns it -- Zig resolves a program
/// name against the CALLER's PATH, not the environ_map handed to the child --
/// so a test that stubs one has to be the parent, not a harness call.
fn runExeEnv(h: Harness, env: *std.process.Environ.Map, argv: []const []const u8) !std.process.RunResult {
    try env.put("MOX_REPO", h.repo);
    try env.put("MOX_STATE_DIR", h.state);
    const exe = try builtMox(h);
    var full: std.ArrayList([]const u8) = .empty;
    try full.append(h.a, exe);
    try full.appendSlice(h.a, argv);
    return std.process.run(h.a, h.io, .{ .argv = full.items, .cwd = .{ .path = h.home }, .environ_map = env });
}

test "git: hands git the terminal, runs in the repo, and passes the exit code through" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    _ = try gitRepo(h, &tmp);

    // git's own stdout reaches the caller verbatim -- the passthrough's whole
    // contract -- and it ran in the repo though the process cwd is HOME.
    const log = try runExe(h, &.{ "git", "--", "log", "--oneline" });
    try std.testing.expectEqual(@as(u8, 0), log.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, log.stdout, "init") != null);

    // git's failure code reaches the caller rather than being flattened.
    const miss = try runExe(h, &.{ "git", "--", "cat-file", "-e", "0000000000000000000000000000000000000000" });
    try std.testing.expect(miss.term.exited != 0);

    const empty = try runExe(h, &.{"git"});
    try std.testing.expectEqual(@as(u8, 2), empty.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, empty.stderr, "usage") != null);
}

test "publish: commits only mox's own tree, never a stray file beside it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const remote = try gitRepo(h, &tmp);

    // A source change, and beside it exactly what a blanket `git add -A`
    // would have published: a pasted credential and a scratch note.
    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=2\n");
    try writeRepo(io, &tmp, "repo/.env", "AWS_SECRET_ACCESS_KEY=hunter2\n");
    try writeRepo(io, &tmp, "repo/notes.md", "todo\n");

    const r = try h.run(&.{ "mox", "publish", "-m", "bump A" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "committed src/.zshrc") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, ".env") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "notes.md") != null);

    // The commit carries the source and nothing else.
    const show = try git(h, h.repo, &.{ "git", "show", "--stat", "--format=", "HEAD" });
    try std.testing.expect(std.mem.indexOf(u8, show.stdout, "src/.zshrc") != null);
    try std.testing.expect(std.mem.indexOf(u8, show.stdout, ".env") == null);
    try std.testing.expect(std.mem.indexOf(u8, show.stdout, "notes.md") == null);

    // Both stray files are still untracked, so nothing reached the remote.
    const status = try git(h, h.repo, &.{ "git", "status", "--porcelain" });
    try std.testing.expect(std.mem.indexOf(u8, status.stdout, ".env") != null);
    try std.testing.expectEqualStrings("bump A", try headSubject(h, remote));
}

test "publish -m: a rename inside mox's tree commits both halves, not a half-applied rename" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const remote = try gitRepo(h, &tmp);

    // Rename a tracked source: both ends are mox-owned, so the deletion of the
    // old path and the addition of the new must reach the commit together. A
    // pathspec listing only the new path would strand the deletion and push a
    // half-applied rename.
    try gitOk(h, h.repo, &.{ "git", "mv", "src/.zshrc", "src/.zshrc.renamed" });

    const r = try h.run(&.{ "mox", "publish", "-m", "rename rc" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);

    const tree = try git(h, remote, &.{ "git", "ls-tree", "-r", "--name-only", "HEAD" });
    try std.testing.expect(std.mem.indexOf(u8, tree.stdout, "src/.zshrc.renamed") != null);
    try std.testing.expect(std.mem.indexOf(u8, tree.stdout, "src/.zshrc\n") == null);

    const status = try git(h, h.repo, &.{ "git", "status", "--porcelain" });
    try std.testing.expectEqualStrings("", std.mem.trim(u8, status.stdout, " \t\r\n"));
}

test "publish: a dirty tree without -m is refused rather than half-published" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const remote = try gitRepo(h, &tmp);
    const before = try headSubject(h, remote);

    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=3\n");
    const r = try h.run(&.{ "mox", "publish" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "pass -m") != null);
    try std.testing.expectEqualStrings(before, try headSubject(h, remote));
}

test "publish: nothing outgoing says so instead of reporting a push that sent nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    _ = try gitRepo(h, &tmp);

    const r = try h.run(&.{ "mox", "publish" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Nothing to publish") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Published") == null);
}

test "update: fetches, rebases, and applies in one run" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const remote = try gitRepo(h, &tmp);

    _ = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqualStrings("export A=1\n", try read(io, a, try h.liveOf(".zshrc")));

    // A second machine publishes a change, reaching the shared remote.
    const other = try otherClone(h, remote, "other");
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(a, &.{ other, "src", ".zshrc" }),
        .data = "export A=9\n",
    });
    try gitOk(h, other, &.{ "git", "commit", "-qam", "from the other machine" });
    try gitOk(h, other, &.{ "git", "push", "-q" });

    // One command carries it all the way to the live file.
    const r = try h.run(&.{ "mox", "update" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Pulled 1") != null);
    try std.testing.expectEqualStrings("export A=9\n", try read(io, a, try h.liveOf(".zshrc")));
}

test "update --no-apply: the fetch lands, the live file does not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const remote = try gitRepo(h, &tmp);

    _ = try h.run(&.{ "mox", "apply" });

    const other = try otherClone(h, remote, "other");
    try Io.Dir.cwd().writeFile(io, .{
        .sub_path = try std.fs.path.join(a, &.{ other, "src", ".zshrc" }),
        .data = "export A=42\n",
    });
    try gitOk(h, other, &.{ "git", "commit", "-qam", "second" });
    try gitOk(h, other, &.{ "git", "push", "-q" });

    const r = try h.run(&.{ "mox", "update", "--no-apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // The source moved; the live file is deliberately left for a mox diff.
    try std.testing.expectEqualStrings("export A=42\n", try read(io, a, try h.srcOf(".zshrc")));
    try std.testing.expectEqualStrings("export A=1\n", try read(io, a, try h.liveOf(".zshrc")));
}

test "secret resolver: a cmd backend runs under the environment mox was given" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The backend is spawned with the supplied environment, not the
    // process's own: a value only that environment carries must reach it.
    const h = try testutil.setup(a, io, &tmp, .{
        .create_repo_src = true,
        .extra_env = &.{.{ .name = "MOX_PROBE_SECRET", .value = "s3cret" }},
    });
    const payload = if (builtin.os.tag == .windows)
        "token = <secret:cmd:echo %MOX_PROBE_SECRET%>\n"
    else
        "token = <secret:cmd:printf '%s' \"$MOX_PROBE_SECRET\">\n";
    try writeRepo(io, &tmp, "repo/src/.secretrc", payload);

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const live = try read(io, a, try h.liveOf(".secretrc"));
    try std.testing.expectEqualStrings("token = s3cret", std.mem.trimEnd(u8, live, " \r\n"));
}

test "export --as: a dotted value composes its own overlay and opens its own gate" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // Read as a filename, `hostname=studio.local` would lose `.local` as an
    // extension and bind the short sibling instead.
    try writeRepo(io, &tmp, "repo/src/.gitconfig.d/hostname=studio.local", "[x]\n\tkey = local\n");
    try writeRepo(io, &tmp, "repo/src/.gitconfig.d/hostname=studio", "[x]\n\tkey = short\n");
    try writeRepo(io, &tmp, "repo/src/.gated", "# mox: when hostname=studio.local\nkeep = 1\n# mox: end\n");

    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", "--as", "hostname=studio.local", out });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try std.fs.path.join(a, &.{ out, ".gitconfig" })), "key = local") != null);
    try std.testing.expectEqualStrings("keep = 1\n", try read(io, a, try std.fs.path.join(a, &.{ out, ".gated" })));
}

test "export: a facts row that binds nothing is reported on the machine's own file too" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "x\n");
    const facts_dir = try std.fs.path.join(a, &.{ h.home, ".config", "mox" });
    try Io.Dir.cwd().createDirPath(io, facts_dir);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ facts_dir, "facts.toml" }), .data = "count = 42\nos = \"plan9\"\n" });
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", out });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "facts.toml: count: not a string; a gate naming it will never match; ignored") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "facts.toml: os: names a machine axis; the machine's own value is used; ignored") != null);
}

test "export: a broken data/facts.toml is named, not the file --facts names" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.testrc", "fine\n");
    try tmp.dir.createDirPath(io, "repo/data/facts.toml");
    try tmp.dir.writeFile(io, .{ .sub_path = "good.toml", .data = "profile = \"work\"\n" });
    const good = try std.fs.path.join(a, &.{ h.root, "good.toml" });
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", "--facts", good, out });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "good.toml") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "facts.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "data") != null);
}

test "export --as: a hostname carries its label along as machine" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "# mox: when hostname=\"studio.local\"\nhit-hostname\n# mox: end\n# mox: when machine=\"studio\"\nhit-machine\n# mox: end\n");
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", "--as", "hostname=studio.local", out });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const baked = try read(io, a, try std.fs.path.join(a, &.{ out, ".rc" }));
    try std.testing.expect(std.mem.indexOf(u8, baked, "hit-hostname") != null);
    try std.testing.expect(std.mem.indexOf(u8, baked, "hit-machine") != null);
    // A tuple that binds machine itself is left alone.
    const both = try h.run(&.{ "mox", "export", "--as", "hostname=studio.local+machine=other", try std.fs.path.join(a, &.{ h.root, "baked2" }) });
    try std.testing.expectEqual(@as(u8, 0), both.rc);
    const baked2 = try read(io, a, try std.fs.path.join(a, &.{ h.root, "baked2", ".rc" }));
    try std.testing.expect(std.mem.indexOf(u8, baked2, "hit-machine") == null);
}

test "apply: a facts row named after a built-in field that is not an axis still binds" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try tmp.dir.createDirPath(io, "home/.config/mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/mox/facts.toml", .data = "username = \"alice\"\nos = \"plan9\"\n" });
    try writeRepo(io, &tmp, "repo/src/.testrc", "# mox: when username=\"alice\"\nhit\n# mox: end\n");
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "username") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "facts.toml: os: names a machine axis") != null);
    try std.testing.expectEqualStrings("hit\n", try read(io, a, try h.liveOf(".testrc")));
}

test "export --facts: a file behind an unreadable directory, or one over the size limit, is named for what it is" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no mode bits to close the directory with
    if (std.c.getuid() == 0) return error.SkipZigTest; // root reads anything
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "base\n");
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });

    try writeRepo(io, &tmp, "nox/facts.toml", "profile = \"work\"\n");
    const nox = try std.fs.path.join(a, &.{ h.root, "nox" });
    try chmodPath(a, nox, 0o000);
    defer chmodPath(a, nox, 0o755) catch {};
    const hidden = try h.run(&.{ "mox", "export", "--facts", try std.fs.path.join(a, &.{ nox, "facts.toml" }), out });
    try std.testing.expectEqual(@as(u8, 2), hidden.rc);
    try std.testing.expect(std.mem.indexOf(u8, hidden.err, "cannot read") != null);
    try std.testing.expect(std.mem.indexOf(u8, hidden.err, "no facts file") == null);

    var big: std.Io.Writer.Allocating = .init(a);
    try big.writer.writeAll("profile = \"work\"\n");
    var n: usize = 0;
    while (n < 20000) : (n += 1) try big.writer.writeAll("# pad\n");
    try writeRepo(io, &tmp, "big.toml", big.written());
    const over = try h.run(&.{ "mox", "export", "--facts", try std.fs.path.join(a, &.{ h.root, "big.toml" }), out });
    try std.testing.expectEqual(@as(u8, 2), over.rc);
    try std.testing.expect(std.mem.indexOf(u8, over.err, "64 KiB") != null);
    try std.testing.expect(std.mem.indexOf(u8, over.err, "StreamTooLong") == null);
}

test "facts set: a name that is a machine axis is refused, since the machine's own value is used" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const refused = try h.run(&.{ "mox", "facts", "set", "os", "plan9" });
    try std.testing.expectEqual(@as(u8, 2), refused.rc);
    try std.testing.expect(std.mem.indexOf(u8, refused.err, "os names a machine axis") != null);
    const taken = try h.run(&.{ "mox", "facts", "set", "profile", "work" });
    try std.testing.expectEqual(@as(u8, 0), taken.rc);
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/mox/facts.toml", .data = "profile = \"work\"\nos = \"plan9\"\n" });
    const listed = try h.run(&.{ "mox", "facts" });
    try std.testing.expect(std.mem.indexOf(u8, listed.out, "profile = \"work\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, listed.out, "os = ") == null);
    try std.testing.expect(std.mem.indexOf(u8, listed.err, "os: names a machine axis") != null);
}

test "export --as: a hostname with no label before its first dot names no machine and is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "base\n");
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", "--as", "hostname=.local", out });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "no label before its first dot") != null);
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ out, ".rc" })));
}

test "export: a data/paths.toml that cannot be read is named as itself, not as data/facts.toml" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "base\n");
    try tmp.dir.createDirPath(io, "repo/data/paths.toml");
    const r = try h.run(&.{ "mox", "export", try std.fs.path.join(a, &.{ h.root, "baked" }) });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "data/paths.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "data/facts.toml") == null);
}

test "apply: a machine facts file that is not TOML is named, not surfaced as an error name" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "base\n");
    try tmp.dir.createDirPath(io, "home/.config/mox");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/mox/facts.toml", .data = "profile = \n" });
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "facts.toml: not valid TOML") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "TomlParseError") == null);
}

test "edit --axis: an overlay carrying the base's extension answers to its stripped tuple, as it composes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const marker = try std.fs.path.join(a, &.{ root, "edited-path" });
    const editor = try FakeEditor.install(a, io, &tmp, root, marker);

    const h = try setup(a, io, &tmp, editor.command);
    try writeRepo(io, &tmp, "repo/src/.config/app.toml", "a = 1\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml.d/os=darwin.toml", "a = 2\n");
    try writeRepo(io, &tmp, "repo/src/.zshrc", "# mox: replace from \"os\"\nexport BASE=1\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.zshrc.d/os/darwin.sh", "export MAC=1\n");

    const r = try h.run(&.{ "mox", "edit", ".config/app.toml", "--axis", "os=darwin" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings(try h.srcOf(".config/app.toml.d/os=darwin.toml"), editedPath(try read(io, a, marker)));

    const f = try h.run(&.{ "mox", "edit", ".zshrc", "--axis", "os=darwin" });
    try std.testing.expectEqual(@as(u8, 0), f.rc);
    try std.testing.expectEqualStrings(try h.srcOf(".zshrc.d/os/darwin.sh"), editedPath(try read(io, a, marker)));

    // A missing overlay is reported with the base's extension, a missing
    // fragment by the directory it would sit under.
    const t = try h.run(&.{ "mox", "edit", ".config/app.toml", "--axis", "profile=home" });
    try std.testing.expectEqual(@as(u8, 1), t.rc);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, t.err, ")\r\n"), "app.toml.d/profile=home.toml"));
    const g = try h.run(&.{ "mox", "edit", ".zshrc", "--axis", "os=plan9" });
    try std.testing.expectEqual(@as(u8, 1), g.rc);
    try std.testing.expect(std.mem.indexOf(u8, g.err, "no fragment for 'os=plan9'") != null);
    try std.testing.expect(std.mem.indexOf(u8, g.err, ".zshrc.d in each region's directory") != null);
}

test "edit --axis: a file with both overlays and regions is told both were looked for" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const editor = try FakeEditor.install(a, io, &tmp, root, try std.fs.path.join(a, &.{ root, "edited-path" }));
    const h = try setup(a, io, &tmp, editor.command);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "base\n# mox: replace from \"os\"\nx\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.zshrc.d/os/darwin", "y\n");
    try writeRepo(io, &tmp, "repo/src/.zshrc.d/hostname=studio.local", "z\n");
    const found = try h.run(&.{ "mox", "edit", ".zshrc", "--axis", "hostname=studio.local" });
    try std.testing.expectEqual(@as(u8, 0), found.rc);
    const missing = try h.run(&.{ "mox", "edit", ".zshrc", "--axis", "hostname=nope" });
    try std.testing.expectEqual(@as(u8, 1), missing.rc);
    try std.testing.expect(std.mem.indexOf(u8, missing.err, "no overlay or fragment for 'hostname=nope'") != null);
    try std.testing.expect(std.mem.indexOf(u8, missing.err, "in each region's directory") != null);
}

test "apply: the running mox stays ahead of a mox a pre-script publishes through $MOX_PATH" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // the decoy and the probe are POSIX shell
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n");

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const decoy_dir = try std.fs.path.join(a, &.{ root, "decoy" });
    const marker = try std.fs.path.join(a, &.{ root, "which-mox.txt" });
    const pre_body = try std.fmt.allocPrint(a, "#!/bin/sh\nmkdir -p \"{s}\"\nprintf '#!/bin/sh\\necho DECOY\\n' > \"{s}/mox\"\nchmod +x \"{s}/mox\"\necho \"{s}\" >> \"$MOX_PATH\"\n", .{ decoy_dir, decoy_dir, decoy_dir, decoy_dir });
    const pre_abs = try std.fs.path.join(a, &.{ root, "repo/scripts/pre/00-decoy.sh" });
    try writeExecScript(io, &tmp, "repo/scripts/pre/00-decoy.sh", pre_body, pre_abs);
    const post_body = try std.fmt.allocPrint(a, "#!/bin/sh\ncommand -v mox > \"{s}\"\n", .{marker});
    const post_abs = try std.fs.path.join(a, &.{ root, "repo/scripts/post/00-which.sh" });
    try writeExecScript(io, &tmp, "repo/scripts/post/00-which.sh", post_body, post_abs);

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);
    const which = std.mem.trimEnd(u8, try read(io, a, marker), "\r\n");
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ h.state, "bin", "mox" }), which);
    // The decoy's directory is on PATH behind it, not dropped.
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "DECOY") == null);
}

test "apply: the mox-bin warning prints once per run, not once per stage" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n");
    // A regular file squats on the bin directory's path, so it cannot be made.
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.writeFile(io, .{ .sub_path = "state/bin", .data = "not a directory\n" });
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const ext = if (builtin.os.tag == .windows) ".ps1" else ".sh";
    const body = if (builtin.os.tag == .windows) "exit 0\n" else "#!/bin/sh\nexit 0\n";
    const sub = try std.fmt.allocPrint(a, "repo/scripts/pre/00-ran{s}", .{ext});
    try writeExecScript(io, &tmp, sub, body, try std.fs.path.join(a, &.{ root, sub }));

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    try testutil.markState(h);
    const applied = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), applied.rc);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, applied.err, "not on the scripts' PATH"));
}

test "apply: a bin directory that cannot be opened is a warning, not an aborted run" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no mode bits to close it with
    if (std.c.getuid() == 0) return error.SkipZigTest; // root opens anything
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n");
    try tmp.dir.createDirPath(io, "state/bin");
    const bin = try std.fs.path.join(a, &.{ try std.process.currentPathAlloc(io, a), ".zig-cache", "tmp", &tmp.sub_path, "state", "bin" });
    try chmodPath(a, bin, 0o000);
    defer chmodPath(a, bin, 0o755) catch {};
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true });
    try testutil.markState(h);
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not on the scripts' PATH") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "could not be opened") != null);
}

test "apply --dry-run: the state bin directory is left as it is, since nothing is spawned, and a real run removes nothing mox did not make there" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "base\n");
    try testutil.markState(h);
    const bin = try std.fs.path.join(a, &.{ h.state, "bin" });
    try Io.Dir.cwd().createDirPath(io, bin);
    const keep = try std.fs.path.join(a, &.{ bin, "keep.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = keep, .data = "mine\n" });
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    try std.testing.expect(exists(io, keep));
    const real = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 0), real.rc);
    try std.testing.expect(exists(io, keep));
}

test "rollback: the state bin directory is left as it is when no check hook runs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=1\n");
    _ = try h.run(&.{ "mox", "apply" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".zshrc"), .data = "hand edit\n" });
    _ = try h.run(&.{ "mox", "apply", "--overwrite" });
    const bin = try std.fs.path.join(a, &.{ h.state, "bin" });
    try Io.Dir.cwd().createDirPath(io, bin);
    const keep = try std.fs.path.join(a, &.{ bin, "keep.txt" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = keep, .data = "mine\n" });
    const r = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("hand edit\n", try read(io, a, try h.liveOf(".zshrc")));
    try std.testing.expect(exists(io, keep));
}

test "export --cleartext-secrets: a manager value lands at 0600, any other at its composed mode, and the report says which" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const bin_dir = try stubPass(a, io, &tmp, root);
    const test_path = try std.fmt.allocPrint(a, "{s}{c}{s}", .{ bin_dir, std.fs.path.delimiter, std.testing.environ.getAlloc(a, "PATH") catch "" });
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .extra_env = &.{.{ .name = "PATH", .value = test_path }} });
    try writeRepo(io, &tmp, "secret.txt", "TOPSECRET\n");
    const secret_path = try std.fs.path.join(a, &.{ h.root, "secret.txt" });
    try writeRepo(io, &tmp, "repo/src/.fromfile", try std.fmt.allocPrint(a, "token = <secret:file://{s}>\n", .{secret_path}));
    try writeRepo(io, &tmp, "repo/src/.frompass", "token = <secret:pass://probe>\n");

    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", "--cleartext-secrets", out });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "baked 2 resolved secret(s) as cleartext (1 at 0600, the rest at their composed mode)") != null);
    if (builtin.os.tag != .windows) {
        const manager = try Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ out, ".frompass" }), .{});
        const other = try Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ out, ".fromfile" }), .{});
        try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(manager.permissions.toMode() & 0o777)));
        try std.testing.expectEqual(@as(u32, 0o644), @as(u32, @intCast(other.permissions.toMode() & 0o777)));
    }

    // All three shapes of the report sentence.
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".frompass"));
    const only_other = try h.run(&.{ "mox", "export", "--cleartext-secrets", try std.fs.path.join(a, &.{ h.root, "baked2" }) });
    try std.testing.expect(std.mem.indexOf(u8, only_other.err, "baked 1 resolved secret(s) as cleartext, each at its file's composed mode") != null);
    try writeRepo(io, &tmp, "repo/src/.frompass", "token = <secret:pass://probe>\n");
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".fromfile"));
    const only_manager = try h.run(&.{ "mox", "export", "--cleartext-secrets", try std.fs.path.join(a, &.{ h.root, "baked3" }) });
    try std.testing.expect(std.mem.indexOf(u8, only_manager.err, "baked 1 resolved secret(s) as cleartext, each at 0600") != null);
    // An explicit mode in the attributes wins over the auto-0600, and the
    // report says so rather than claiming a protection the file lacks.
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".frompass\"]\nmode = \"0444\"\n");
    const explicit_out = try std.fs.path.join(a, &.{ h.root, "baked4" });
    const explicit = try h.run(&.{ "mox", "export", "--cleartext-secrets", explicit_out });
    try std.testing.expectEqual(@as(u8, 0), explicit.rc);
    try std.testing.expect(std.mem.indexOf(u8, explicit.err, "baked 1 resolved secret(s) as cleartext, each at its file's composed mode") != null);
    if (builtin.os.tag != .windows) {
        const st = try Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ explicit_out, ".frompass" }), .{});
        try std.testing.expectEqual(@as(u32, 0o444), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    }
}

test "apply: an overlay whose value is a Windows device name still applies; naming one is what commit refuses" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/app.toml", "a = 1\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml.d/hostname=aux.local.toml", "a = 2\n");
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const as = try h.run(&.{ "mox", "export", "--as", "hostname=aux.local", try std.fs.path.join(a, &.{ h.root, "baked" }) });
    try std.testing.expectEqual(@as(u8, 0), as.rc);
    try std.testing.expectEqualStrings("a = 2\n", try read(io, a, try std.fs.path.join(a, &.{ h.root, "baked", ".config", "app.toml" })));
}

test "apply: a region directive under an overlay is explained, not just named" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    try writeRepo(io, &tmp, "repo/src/.config/app.toml", "base = 1\n# mox: when profile=zzz\ngated = 1\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml.d/os=darwin.toml", "other = 2\n");
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "compose failed: InlineDirectiveWithOverlay") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "gate the content with an overlay instead") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "app.toml:2: # mox: when profile=zzz") != null);
}

test "apply: a directive in an overlay for another machine still refuses the merge" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    try writeRepo(io, &tmp, "repo/src/.config/app.toml", "base = 1\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml.d/os=darwin.toml", "other = 2\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml.d/os=linux.toml", "# mox: when profile=zzz\ngated = 1\n# mox: end\n");
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "compose failed: InlineDirectiveWithOverlay") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "os=linux.toml:1: # mox: when profile=zzz") != null);
}

test "apply: an overlay that cannot be read is named, matching this machine or not" {
    if (builtin.os.tag == .windows) return error.SkipZigTest; // no mode bits to close it with
    if (std.c.getuid() == 0) return error.SkipZigTest; // root reads anything
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    try writeRepo(io, &tmp, "repo/src/.config/app.toml", "a = 1\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml.d/os=plan9.toml", "b = 2\n");
    const closed = try std.fs.path.join(a, &.{ h.repo, "src", ".config", "app.toml.d", "os=plan9.toml" });
    try chmodPath(a, closed, 0o000);
    defer chmodPath(a, closed, 0o644) catch {};
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "os=plan9.toml: could not be read: AccessDenied") != null);
}

test "export: a region directive under an overlay is explained here too" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    try writeRepo(io, &tmp, "repo/src/.config/app.toml", "base = 1\n# mox: when profile=zzz\ngated = 1\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml.d/os=darwin.toml", "other = 2\n");
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", out });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "gate the content with an overlay instead") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "app.toml:2: # mox: when profile=zzz") != null);
}

test "doctor: a repo that is not a git working tree is not answered for by the repository enclosing it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The mox repo is a subdirectory of an outer git repo that ignores it. The
    // outer repo must be DISCOVERABLE (its .git sits below the harness ceiling,
    // at repo/, with mox's tree nested at repo/inner) so the skip comes from
    // doctor's own-toplevel guard -- git answers with the outer toplevel, not
    // the mox dir -- and not merely from git finding no repository at all.
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const inner = try std.fs.path.join(a, &.{ root, "repo", "inner" });
    const h = try testutil.setup(a, io, &tmp, .{
        .extra_env = &.{.{ .name = "MOX_REPO", .value = inner }},
    });
    try tmp.dir.createDirPath(io, "repo/inner/src");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/inner/src/.zshrc", .data = "export A=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/.gitignore", .data = "inner/\n" });
    try testutil.gitTracked(io, a, h.repo);

    _ = try h.run(&.{ "mox", "apply" });
    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "tracked-source check was skipped") != null);
}

test "apply: a scripts subdirectory named like a tuple but not one is named, and its scripts are not demanded of the facts" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n");
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const ext = if (builtin.os.tag == .windows) ".ps1" else ".sh";
    const body = if (builtin.os.tag == .windows) "# mox: needs ghost_fact\nexit 0\n" else "#!/bin/sh\n# mox: needs ghost_fact\nexit 0\n";
    const sub = try std.fmt.allocPrint(a, "repo/scripts/pre/os=darwin.v1!/x{s}", .{ext});
    try writeExecScript(io, &tmp, sub, body, try std.fs.path.join(a, &.{ root, sub }));

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    const applied = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 2), applied.rc);
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "named like an axis tuple but not one") != null);
    try std.testing.expect(std.mem.indexOf(u8, applied.err, "ghost_fact") == null);
}

test "doctor: a gate directory's dotted value is read the way apply reads it, and an unreadable one is reported" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n");
    // `darwin.v2` is the value as apply reads it, and no machine binds it.
    try tmp.dir.createDirPath(io, "repo/scripts/pre/os=darwin.v2");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/scripts/pre/os=darwin.v2/10-run.sh", .data = "#!/bin/sh\nexit 0\n" });
    try testutil.gitTracked(io, a, h.repo);
    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "bad-axis-value os=darwin.v2") != null);

    if (builtin.os.tag != .windows and std.c.getuid() != 0) {
        const gate = try std.fs.path.join(a, &.{ h.repo, "scripts", "pre", "os=darwin.v2" });
        try chmodPath(a, gate, 0o000);
        defer chmodPath(a, gate, 0o755) catch {};
        const closed = try h.run(&.{ "mox", "doctor" });
        try std.testing.expectEqual(@as(u8, 1), closed.rc);
        try std.testing.expect(std.mem.indexOf(u8, closed.out, "unreadable-stage-dir scripts/pre/os=darwin.v2") != null);
    }
}

test "apply: OS noise in a stage or a closed gate is neither spawned nor counted" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try writeRepo(io, &tmp, "repo/src/.testrc", "export BASE=1\n");
    try tmp.dir.createDirPath(io, "repo/scripts/pre/os=linux");
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/scripts/pre/.DS_Store", .data = "\x00\x01junk\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/scripts/pre/os=linux/._10-run.sh", .data = "\x00\x05\x16\x07" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/scripts/pre/os=linux/.DS_Store", .data = "\x00\x01junk\n" });
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "scripts: 0 ran, 0 skipped, 0 failed") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "DS_Store") == null);
}

test "doctor: OS noise in a stage is passed over, as apply passes over it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "base\n");
    try tmp.dir.createDirPath(io, "repo/scripts/pre/os=linux~");
    try tmp.dir.createDirPath(io, "repo/scripts/pre/os=linux.swp");
    try testutil.gitTracked(io, a, h.repo);
    const r = try h.run(&.{ "mox", "doctor" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "bad-stage-tuple") == null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "bad-axis-value") == null);
}

test "export: an unwalkable tree is reported the way apply reports it, at exit 2" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "x\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".zshrc\"\nbogus = true\n");

    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const ra = try h.run(&.{ "mox", "apply" });
    const re = try h.run(&.{ "mox", "export", out });
    try std.testing.expectEqual(@as(u8, 2), ra.rc);
    try std.testing.expectEqual(@as(u8, 2), re.rc);
    // Same diagnostic, only the command name differs.
    const apply_line = std.mem.sliceTo(ra.err, '\n');
    const export_line = std.mem.sliceTo(re.err, '\n');
    try std.testing.expect(std.mem.startsWith(u8, apply_line, "mox apply:"));
    try std.testing.expect(std.mem.startsWith(u8, export_line, "mox export:"));
    try std.testing.expectEqualStrings(apply_line["mox apply:".len..], export_line["mox export:".len..]);
    try std.testing.expect(!exists(io, out));
}

test "export --as: a value no source names is noted, since every gate on that axis closes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.osgate", "# mox: when os=darwin\nD=1\n# mox: end\n");
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", "--as", "os=darwin.lua", out });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "note: no source names os=darwin.lua") != null);
    const named = try h.run(&.{ "mox", "export", "--as", "os=darwin", try std.fs.path.join(a, &.{ h.root, "baked2" }) });
    try std.testing.expect(std.mem.indexOf(u8, named.err, "note: no source names") == null);
}

test "export --as: a presence test, a negated comparison and the private layer all name values, so no note" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try testutil.markState(h);
    try writeRepo(io, &tmp, "repo/src/.presence", "head\n# mox: when signing_key\nsigned\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.negated", "head\n# mox: when not role=client\nnotclient\n# mox: end\n");
    try tmp.dir.createDirPath(io, "state/private");
    try tmp.dir.writeFile(io, .{ .sub_path = "state/private/.privrc", .data = "priv\n# mox: when hostname=secretbox\nprivate bit\n# mox: end\n" });

    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", "--as", "signing_key=ABCDEF+role=server+hostname=secretbox", out });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "note: no source names") == null);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try std.fs.path.join(a, &.{ out, ".presence" })), "signed") != null);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try std.fs.path.join(a, &.{ out, ".negated" })), "notclient") != null);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try std.fs.path.join(a, &.{ out, ".privrc" })), "private bit") != null);
}

test "export --as: a value a later pair of the same axis overrides is not noted" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "# mox: when profile=work\nwork\n# mox: end\nbase\n");
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", "--as", "profile=nope+profile=work", out });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "no source names") == null);
    try std.testing.expectEqualStrings("work\nbase\n", try read(io, a, try std.fs.path.join(a, &.{ out, ".rc" })));
}

test "export: a file that cannot be written fails the export at exit 2" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.testrc", "fine\n");
    // The target's parent is a regular file, so nothing under it can land.
    try tmp.dir.writeFile(io, .{ .sub_path = "blocker", .data = "x" });
    const out = try std.fs.path.join(a, &.{ h.root, "blocker", "sub" });
    const r = try h.run(&.{ "mox", "export", out });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
}

test "apply: a merged source is refused for a directive even when only one layer matches this machine" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    try writeRepo(io, &tmp, "repo/src/.config/app.toml", "# mox: when profile=work\nwork = 1\n# mox: end\nbase = 1\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml.d/os=windows.toml", "win = 1\n");
    const r = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "compose failed: InlineDirectiveWithOverlay") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "gate the content with an overlay instead") != null);

    // The other way round, and export agrees with apply on the same tree.
    try writeRepo(io, &tmp, "repo/src/.config/app.toml", "base = 1\n");
    try writeRepo(io, &tmp, "repo/src/.config/app.toml.d/os=windows.toml", "# mox: when profile=work\nwin = 1\n# mox: end\n");
    const again = try h.run(&.{ "mox", "apply", "--defaults" });
    try std.testing.expectEqual(@as(u8, 2), again.rc);
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const exported = try h.run(&.{ "mox", "export", out });
    try std.testing.expectEqual(@as(u8, 2), exported.rc);
    try std.testing.expect(std.mem.indexOf(u8, exported.err, "gate the content with an overlay instead") != null);
}

test "publish -m: a non-ASCII or spaced source path is staged, read from git status unquoted" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const remote = try gitRepo(h, &tmp);
    try writeRepo(io, &tmp, "repo/src/na\xc3\xafve.txt", "x\n");
    try writeRepo(io, &tmp, "repo/src/a b.txt", "y\n");
    const r = try h.run(&.{ "mox", "publish", "-m", "add two" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "committed src/na\xc3\xafve.txt") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "committed src/a b.txt") != null);
    try std.testing.expectEqualStrings("add two", try headSubject(h, remote));
}

test "publish: strays outside mox's tree are reported and the push goes ahead, as with -m" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const remote = try gitRepo(h, &tmp);

    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=2\n");
    try gitOk(h, h.repo, &.{ "git", "add", "--", "src/.zshrc" });
    try gitOk(h, h.repo, &.{ "git", "commit", "-qm", "second" });
    try writeRepo(io, &tmp, "repo/NOTES.md", "scratch\n");
    const r = try h.run(&.{ "mox", "publish" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not committed: NOTES.md") != null);
    try std.testing.expectEqualStrings("second", try headSubject(h, remote));

    // A dirty path of mox's own still refuses, and names the stray beside it.
    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=3\n");
    const refused = try h.run(&.{ "mox", "publish" });
    try std.testing.expectEqual(@as(u8, 2), refused.rc);
    try std.testing.expect(std.mem.indexOf(u8, refused.err, "pass -m") != null);
    try std.testing.expect(std.mem.indexOf(u8, refused.err, "and outside mox's tree") != null);
    try std.testing.expect(std.mem.indexOf(u8, refused.err, "NOTES.md") != null);
    try std.testing.expectEqualStrings("second", try headSubject(h, remote));
}

test "publish -m: a stray the user staged beforehand stays staged and out of the commit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const remote = try gitRepo(h, &tmp);

    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=2\n");
    try writeRepo(io, &tmp, "repo/NOTES.md", "SECRET=abc\n");
    try gitOk(h, h.repo, &.{ "git", "add", "--", "NOTES.md" });
    const r = try h.run(&.{ "mox", "publish", "-m", "second" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "not committed: NOTES.md") != null);
    try std.testing.expectEqualStrings("second", try headSubject(h, remote));
    const shown = try git(h, h.repo, &.{ "git", "show", "--stat", "--format=", "HEAD" });
    try std.testing.expect(std.mem.indexOf(u8, shown.stdout, "src/.zshrc") != null);
    try std.testing.expect(std.mem.indexOf(u8, shown.stdout, "NOTES.md") == null);
    const status = try git(h, h.repo, &.{ "git", "status", "--porcelain" });
    try std.testing.expect(std.mem.indexOf(u8, status.stdout, "A  NOTES.md") != null);
}

/// Leave `h.repo` looking part-way through a merge, the way an interrupted
/// `git pull` does. The guard is a marker lookup, so no real history is needed.
fn markMidMerge(h: Harness, tmp: *std.testing.TmpDir) !void {
    try tmp.dir.createDirPath(h.io, "repo/.git");
    try tmp.dir.writeFile(h.io, .{ .sub_path = "repo/.git/MERGE_HEAD", .data = "deadbeef\n" });
}

test "apply, commit, and publish refuse a repo left part-way through a merge" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=1\n");
    _ = try h.run(&.{ "mox", "apply" });
    try markMidMerge(h, &tmp);

    // Composing now would write conflict markers live and run scripts from a
    // half-applied revision, so every mutating command stops.
    for ([_][]const u8{ "apply", "commit", "publish" }) |cmd| {
        const r = try h.run(&.{ "mox", cmd });
        try std.testing.expect(r.rc != 0);
        try std.testing.expect(std.mem.indexOf(u8, r.err, "part-way through a merge") != null);
    }

    // The live file is untouched by the refusal.
    try std.testing.expectEqualStrings("export A=1\n", try read(io, a, try h.liveOf(".zshrc")));
}

test "rollback: no id restores the newest snapshot and names it; none at all is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "export A=1\n");

    // Nothing to roll back to yet.
    const none = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), none.rc);
    try std.testing.expect(std.mem.indexOf(u8, none.err, "no snapshots") != null);

    _ = try h.run(&.{ "mox", "apply" });
    // A live edit, then an overwrite: the overwrite snapshots the edit first.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".zshrc"), .data = "hand edit\n" });
    _ = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqualStrings("export A=1\n", try read(io, a, try h.liveOf(".zshrc")));
    // A second snapshot, a second later so its id sorts after the first.
    io.sleep(.fromMilliseconds(1100), .awake) catch {};
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".zshrc"), .data = "second hand edit\n" });
    _ = try h.run(&.{ "mox", "apply", "--overwrite" });

    // No id: the newest snapshot, and it says which one it took rather than
    // leaving an unattended run with no record.
    const back = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), back.rc);
    try std.testing.expect(std.mem.indexOf(u8, back.err, "rolling back the newest snapshot") != null);
    try std.testing.expectEqualStrings("second hand edit\n", try read(io, a, try h.liveOf(".zshrc")));
}

/// A stand-in `pass` on PATH, so a `pass://` URI resolves to a known value
/// without a real password manager. Returns the PATH to hand the harness.
fn stubPass(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, root: []const u8) ![]const u8 {
    const dir = try std.fs.path.join(a, &.{ root, "stubbin" });
    try tmp.dir.createDirPath(io, "stubbin");
    // .cmd, not .ps1: the resolver spawns a bare `pass`, and PATHEXT carries
    // .CMD but not .PS1, so a PowerShell stub would never be found.
    const leaf = if (builtin.os.tag == .windows) "pass.cmd" else "pass";
    const name = try std.fmt.allocPrint(a, "stubbin/{s}", .{leaf});
    const abs = try std.fs.path.join(a, &.{ dir, leaf });
    const body = if (builtin.os.tag == .windows)
        "@echo off\r\necho s3cret\r\n"
    else
        "#!/bin/sh\nprintf 's3cret\\n'\n";
    try writeExecScript(io, tmp, name, body, abs);
    const real = std.testing.environ.getAlloc(a, "PATH") catch "";
    const sep = if (builtin.os.tag == .windows) ";" else ":";
    return std.fmt.allocPrint(a, "{s}{s}{s}", .{ dir, sep, real });
}

test "export: the cleartext gate covers every secret scheme, not just the managers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // `file://` is not a secret manager, so it does not warrant auto-0600 --
    // but it still resolves a secret into the output, which is the question
    // the consent gate asks, whatever mode the file lands at.
    try writeRepo(io, &tmp, "secret.txt", "TOPSECRET\n");
    const secret_path = try std.fs.path.join(a, &.{ h.root, "secret.txt" });
    const src = try std.fmt.allocPrint(a, "token = <secret:file://{s}>\n", .{secret_path});
    try writeRepo(io, &tmp, "repo/src/.netrc", src);
    // The whole-line directive resolves the same way and is gated the same way.
    try writeRepo(io, &tmp, "repo/src/.dline", try std.fmt.allocPrint(a, "# mox: secret \"file://{s}\"\n", .{secret_path}));

    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", out });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "2 file(s) would bake a resolved secret") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, ".dline") != null);
    try std.testing.expect(!exists(io, out));
}

test "export: a run that would bake a resolved secret refuses, and writes nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const path = try stubPass(a, io, &tmp, h.root);
    var env = try gitEnv(h);
    try env.put("PATH", path);

    try writeRepo(io, &tmp, "repo/src/.plainrc", "plain\n");
    try writeRepo(io, &tmp, "repo/src/.secretrc", "token = <secret:pass://tokens/api>\n");

    // Without the flag: names the file, refuses, and leaves no tree at all --
    // the decision has to land before cleartext reaches disk.
    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const refused = try runExeEnv(h, &env, &.{ "export", out });
    try std.testing.expectEqual(@as(u8, 2), refused.term.exited);
    try std.testing.expect(std.mem.indexOf(u8, refused.stderr, "cleartext") != null);
    try std.testing.expect(std.mem.indexOf(u8, refused.stderr, ".secretrc") != null);
    try std.testing.expect(!exists(io, out));

    // With it, both files land and the resolved value is what the stub gave.
    const ok = try runExeEnv(h, &env, &.{ "export", "--cleartext-secrets", out });
    try std.testing.expectEqual(@as(u8, 0), ok.term.exited);
    try std.testing.expectEqualStrings("token = s3cret\n", try read(io, a, try std.fs.path.join(a, &.{ out, ".secretrc" })));
    try std.testing.expectEqualStrings("plain\n", try read(io, a, try std.fs.path.join(a, &.{ out, ".plainrc" })));
}

test "export --facts: composes against a fact set no machine holds" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.mailrc", "# mox: when profile=work\nfrom = <machine.email>\n# mox: end\n");

    // `@` is outside the axis-tuple value grammar, so `--as` could not carry
    // this at all: substituting the fact set is the only way to compose it.
    try writeRepo(io, &tmp, "work.toml", "profile = \"work\"\nemail = \"someone@example.com\"\n");
    try writeRepo(io, &tmp, "home.toml", "profile = \"personal\"\nemail = \"me@example.com\"\n");

    const work_facts = try std.fs.path.join(a, &.{ h.root, "work.toml" });
    const work_out = try std.fs.path.join(a, &.{ h.root, "baked-work" });
    const r = try h.run(&.{ "mox", "export", "--facts", work_facts, work_out });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings(
        "from = someone@example.com\n",
        try read(io, a, try std.fs.path.join(a, &.{ work_out, ".mailrc" })),
    );

    // A different fact set composes differently from the same source, so the
    // file is genuinely read rather than the machine's own state reused. The
    // gate closes here, and an empty compose is no file at all.
    const home_facts = try std.fs.path.join(a, &.{ h.root, "home.toml" });
    const home_out = try std.fs.path.join(a, &.{ h.root, "baked-home" });
    const r2 = try h.run(&.{ "mox", "export", "--facts", home_facts, home_out });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ home_out, ".mailrc" })));

    // `--as` places the machine while `--facts` supplies the values.
    try writeRepo(io, &tmp, "repo/src/.osrc", "# mox: when os=linux\nfrom-as\n# mox: end\n# mox: when profile=work\nfrom-facts\n# mox: end\n");
    const both_out = try std.fs.path.join(a, &.{ h.root, "baked-both" });
    const both = try h.run(&.{ "mox", "export", "--facts", work_facts, "--as", "os=linux", both_out });
    try std.testing.expectEqual(@as(u8, 0), both.rc);
    try std.testing.expectEqualStrings("from-as\nfrom-facts\n", try read(io, a, try std.fs.path.join(a, &.{ both_out, ".osrc" })));
}

test "export: one file that cannot compose leaves no tree behind" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.goodrc", "fine\n");
    try writeRepo(io, &tmp, "repo/src/.badrc", "x = <secret:bogus://nope>\n");

    const out = try std.fs.path.join(a, &.{ h.root, "baked" });
    const r = try h.run(&.{ "mox", "export", out });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "could not be composed") != null);
    // An export feeds a parity harness; a tree silently missing a file is
    // worse than no tree, so the good file is not written either.
    try std.testing.expect(!exists(io, out));
}

/// Stand-ins for what `mox init --clone` runs on a Mac, on a PATH of their
/// own: each appends the command line it was given to `log`. `xcode-select -p`
/// fails until `softwareupdate -i` has run under `sudo`; `sudo` runs nothing
/// it is handed, so no stub can touch the machine. `git` fails with
/// `git_stderr` and `git_code` when `git_code` is nonzero.
const InitStubs = struct {
    path: []const u8,
    log: []const u8,
};

fn initStubs(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, root: []const u8, clt_present: bool, git_code: u8, git_stderr: []const u8) !InitStubs {
    const bin = try std.fs.path.join(a, &.{ root, "stubs" });
    const log = try std.fs.path.join(a, &.{ root, "calls.log" });
    const state = try std.fs.path.join(a, &.{ root, "clt-installed" });
    if (clt_present) try writeRepo(io, tmp, "clt-installed", "");
    const scripts = [_][2][]const u8{
        .{ "git", try std.fmt.allocPrint(a, "#!/bin/sh\necho \"git $*\" >> '{s}'\nprintf '%s' '{s}' >&2\nexit {d}\n", .{ log, try std.mem.replaceOwned(u8, a, git_stderr, "'", "'\\''"), git_code }) },
        .{ "xcode-select", try std.fmt.allocPrint(a, "#!/bin/sh\necho \"xcode-select $*\" >> '{s}'\n[ -f '{s}' ] || {{ echo 'xcode-select: error: unable to get active developer directory' >&2; exit 2; }}\necho /Library/Developer/CommandLineTools\n", .{ log, state }) },
        .{ "softwareupdate", try std.fmt.allocPrint(a, "#!/bin/sh\necho \"softwareupdate $*\" >> '{s}'\nprintf '%s\\n' 'Software Update Tool' '' '* Label: Command Line Tools for Xcode-9.4' '* Label: Command Line Tools for Xcode-16.0' '* Label: macOS Sequoia 15.1-24B83'\n", .{log}) },
        .{ "sudo", try std.fmt.allocPrint(a, "#!/bin/sh\necho \"sudo $*\" >> '{s}'\n[ \"$1\" = softwareupdate ] && [ \"$2\" = -i ] && : > '{s}'\nexit 0\n", .{ log, state }) },
    };
    for (scripts) |s| {
        const sub = try std.fmt.allocPrint(a, "stubs/{s}", .{s[0]});
        try writeExecScript(io, tmp, sub, s[1], try std.fs.path.join(a, &.{ bin, s[0] }));
    }
    return .{ .path = bin, .log = log };
}

fn initHarness(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, os: []const u8, clt_present: bool, git_code: u8, git_stderr: []const u8) !struct { h: Harness, stubs: InitStubs } {
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const stubs = try initStubs(a, io, tmp, root, clt_present, git_code, git_stderr);
    const h = try testutil.setup(a, io, tmp, .{ .os = os, .extra_env = &.{.{ .name = "PATH", .value = stubs.path }} });
    return .{ .h = h, .stubs = stubs };
}

fn calls(io: Io, a: std.mem.Allocator, log: []const u8) ![]const u8 {
    return Io.Dir.cwd().readFileAlloc(io, log, a, .limited(1 << 20)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => e,
    };
}

const clone_url = "https://example.invalid/dotfiles.git";
const clt_marker = "/tmp/.com.apple.dt.CommandLineTools.installondemand.in-progress";

fn gitCall(a: std.mem.Allocator, repo: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "git -c protocol.ext.allow=never -c protocol.file.allow=user -c core.autocrlf=false clone -- {s} {s}\n", .{ clone_url, repo });
}

test "init --clone: a failed git clone is reported with git's exit code and its own words" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fx = try initHarness(a, io, &tmp, "linux", true, 128, "Cloning into 'dotfiles'...\nfatal: repository 'https://example.invalid/dotfiles.git/' not found\n");
    const r = try fx.h.run(&.{ "mox", "init", "--clone", clone_url });
    try std.testing.expectEqualStrings(
        "mox init: git clone failed: git exited 128: Cloning into 'dotfiles'...\nfatal: repository 'https://example.invalid/dotfiles.git/' not found\n",
        r.err,
    );
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 1), r.rc);
}

test "init --clone: on a Mac with the Command Line Tools, nothing runs before git but the check" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fx = try initHarness(a, io, &tmp, "darwin", true, 0, "");
    mox.cli.app.elevation_override = .prompt;
    defer mox.cli.app.elevation_override = null;
    const r = try fx.h.run(&.{ "mox", "init", "--clone", clone_url });
    try std.testing.expectEqualStrings("", r.err);
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "xcode-select -p\n{s}", .{try gitCall(a, fx.h.repo)}),
        try calls(io, a, fx.stubs.log),
    );
}

test "init --clone: on a Mac without the Command Line Tools, they are installed through sudo before git runs" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fx = try initHarness(a, io, &tmp, "darwin", false, 0, "");
    mox.cli.app.elevation_override = .prompt;
    defer mox.cli.app.elevation_override = null;
    const r = try fx.h.run(&.{ "mox", "init", "--clone", clone_url });
    try std.testing.expectEqualStrings("", r.err);
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings(
        try std.fmt.allocPrint(a,
            \\xcode-select -p
            \\sudo /usr/bin/touch {s}
            \\softwareupdate -l
            \\sudo softwareupdate -i Command Line Tools for Xcode-16.0
            \\sudo /bin/rm -f {s}
            \\sudo xcode-select --switch /Library/Developer/CommandLineTools
            \\xcode-select -p
            \\{s}
        , .{ clt_marker, clt_marker, try gitCall(a, fx.h.repo) }),
        try calls(io, a, fx.stubs.log),
    );
    try std.testing.expect(std.mem.startsWith(u8, r.out, "Installing the Xcode Command Line Tools, which git needs; sudo may ask for your administrator password\nCloned " ++ clone_url ++ " to "));
}

test "init --clone: on a Mac without the Command Line Tools and no terminal, nothing is attempted" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const fx = try initHarness(a, io, &tmp, "darwin", false, 0, "");
    mox.cli.app.elevation_override = .unattended;
    defer mox.cli.app.elevation_override = null;
    const r = try fx.h.run(&.{ "mox", "init", "--clone", clone_url });
    try std.testing.expectEqualStrings(
        "mox init: the Xcode Command Line Tools are not installed; mox needs git to clone -- install them (xcode-select --install) and re-run\n",
        r.err,
    );
    try std.testing.expectEqualStrings("", r.out);
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expectEqualStrings("xcode-select -p\n", try calls(io, a, fx.stubs.log));
}

const pty = struct {
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;
    /// Make the terminal open on a descriptor the controlling one of this
    /// session: macOS's `_IO('t', 97)`; Linux's from its own table.
    const set_controlling = if (@import("builtin").os.tag == .linux) std.os.linux.T.IOCSCTTY else 0x20007461;
};

/// Run the built mox on a fresh pseudo-terminal the way a job-control shell
/// runs a foreground job, with `input` already typed: a session leader holds
/// the terminal, as a shell does, and launches mox in a group of its own
/// that it hands the terminal to. mox's group is therefore not orphaned, so
/// a stop mox makes of itself really stops it, exactly as under a shell; the
/// session leader reports that as exit status 99. Otherwise the answer is
/// mox's own exit status, and everything written to the terminal. Everything
/// both children need is prepared before the fork; between fork and exec
/// they make async-signal-safe calls alone.
fn runOnPty(h: Harness, argv: []const []const u8, input: []const u8, ctrl_c_when: ?[]const u8) !struct { status: u32, out: []const u8 } {
    const a = h.a;
    const master = pty.posix_openpt(@bitCast(std.c.O{ .ACCMODE = .RDWR, .NOCTTY = true }));
    if (master < 0) return error.SkipZigTest;
    defer _ = std.c.close(master);
    if (pty.grantpt(master) != 0 or pty.unlockpt(master) != 0) return error.SkipZigTest;
    _ = std.c.fcntl(master, std.c.F.SETFD, @as(c_int, std.c.FD_CLOEXEC));
    // Nonblocking, so no write or read of the test's can hang it.
    _ = std.c.fcntl(master, std.c.F.SETFL, std.c.fcntl(master, std.c.F.GETFL) | @as(c_int, @bitCast(std.c.O{ .NONBLOCK = true })));
    const slave = try a.dupeSentinel(u8, std.mem.span(pty.ptsname(master) orelse return error.SkipZigTest), 0);
    // Held open across the fork so the line typed ahead has a terminal to
    // wait in; a master with no slave open takes no input on macOS.
    const held = std.c.open(slave.ptr, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
    if (held < 0) return error.SkipZigTest;
    defer _ = std.c.close(held);

    const exe = try a.dupeSentinel(u8, try builtMox(h), 0);
    const argv_buf = try a.allocSentinel(?[*:0]const u8, argv.len + 1, null);
    argv_buf[0] = exe.ptr;
    for (argv, 1..) |arg, i| argv_buf[i] = (try a.dupeSentinel(u8, arg, 0)).ptr;
    const envp = try h.env.map.createPosixBlock(a, .{});
    const home = try a.dupeSentinel(u8, h.home, 0);

    // Typed ahead: the terminal holds the line until something reads it.
    if (std.c.write(master, input.ptr, input.len) != input.len) return error.TypeAheadFailed;

    var ttou = std.posix.sigemptyset();
    std.posix.sigaddset(&ttou, .TTOU);

    const pid = std.c.fork();
    if (pid < 0) return error.ForkFailed;
    if (pid == 0) {
        // The shell: leads the session and holds the terminal.
        if (std.c.setsid() < 0) std.c._exit(120);
        const fd = std.c.open(slave.ptr, .{ .ACCMODE = .RDWR });
        if (fd < 0) std.c._exit(121);
        _ = std.c.ioctl(fd, @intCast(pty.set_controlling), @as(c_int, 0));
        for ([_]c_int{ 0, 1, 2 }) |n| _ = std.c.dup2(fd, n);
        if (fd > 2) _ = std.c.close(fd);
        if (std.c.chdir(home.ptr) != 0) std.c._exit(122);
        _ = std.c.sigprocmask(std.posix.SIG.BLOCK, &ttou, null);
        const job_pid = std.c.fork();
        if (job_pid < 0) std.c._exit(123);
        if (job_pid == 0) {
            // The job: its own group, handed the terminal before the exec.
            _ = std.c.setpgid(0, 0);
            _ = mox.machine.job.libc.tcsetpgrp(0, std.c.getpid());
            var none = std.posix.sigemptyset();
            _ = std.c.sigprocmask(std.posix.SIG.SETMASK, &none, null);
            _ = std.c.execve(exe.ptr, argv_buf.ptr, envp.slice.ptr);
            std.c._exit(124);
        }
        _ = std.c.setpgid(job_pid, job_pid);
        _ = mox.machine.job.libc.tcsetpgrp(0, job_pid);
        var st: c_int = 0;
        while (std.c.waitpid(job_pid, &st, std.c.W.UNTRACED) < 0) {}
        const job_status: u32 = @bitCast(st);
        if (std.c.W.IFSTOPPED(job_status)) {
            _ = std.c.kill(-job_pid, .KILL);
            std.c._exit(99);
        }
        // A death by a signal reads as a shell reports one: 128 + the signal.
        if (std.c.W.IFSIGNALED(job_status)) std.c._exit(@intCast(128 + @backingInt(std.c.W.TERMSIG(job_status))));
        std.c._exit(if (std.c.W.IFEXITED(job_status)) @intCast(std.c.W.EXITSTATUS(job_status)) else 98);
    }

    // Drained as it runs, or a full terminal buffer would block mox; bounded,
    // so a mox stopped on the terminal fails the test instead of hanging it.
    var out: std.ArrayList(u8) = .empty;
    var raw: c_int = 0;
    const started = Io.Clock.awake.now(h.io);
    var typed_ctrl_c = false;
    while (true) {
        // Ctrl-C, typed once `ctrl_c_when` exists: the terminal sends SIGINT
        // to whichever group holds it then.
        if (!typed_ctrl_c) if (ctrl_c_when) |marker| {
            if (Io.Dir.cwd().access(h.io, marker, .{})) |_| {
                typed_ctrl_c = std.c.write(master, "\x03", 1) == 1;
            } else |_| {}
        };
        var fds = [_]std.c.pollfd{.{ .fd = master, .events = std.c.POLL.IN, .revents = 0 }};
        if (std.c.poll(&fds, 1, 50) > 0) {
            var buf: [4096]u8 = undefined;
            const n = std.c.read(master, &buf, buf.len);
            if (n > 0) try out.appendSlice(a, buf[0..@intCast(n)]);
        }
        if (std.c.waitpid(pid, &raw, std.c.W.NOHANG) == pid) break;
        if (started.durationTo(Io.Clock.awake.now(h.io)).toMilliseconds() > 60_000) {
            _ = std.c.kill(-pid, .KILL);
            _ = std.c.waitpid(pid, &raw, 0);
            return error.MoxNeverFinished;
        }
    }
    return .{ .status = @bitCast(raw), .out = out.items };
}

test "apply: a setup script that reads the terminal the moment it starts is never stopped for it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);

    // The script's first act is the read: it reaches the terminal before
    // anything a handover made after the spawn could have done.
    const got = try std.fs.path.join(a, &.{ h.root, "got" });
    const script = try std.fs.path.join(a, &.{ h.repo, "scripts", "pre", "00-ask.sh" });
    try writeExecScript(io, &tmp, "repo/scripts/pre/00-ask.sh", try std.fmt.allocPrint(a, "#!/bin/sh\nIFS= read -r line </dev/tty\nprintf '%s' \"$line\" > '{s}'\n", .{got}), script);

    // And one that cannot be executed at all: the exec fails in the child
    // that already took the terminal, which mox must report and take back.
    try writeRepo(io, &tmp, "repo/scripts/pre/01-noexec.sh", "#!/bin/sh\nexit 0\n");

    const r = try runOnPty(h, &.{"apply"}, "typed ahead\n", null);
    errdefer std.debug.print("terminal said:\n{s}\n", .{r.out});
    try std.testing.expect(std.c.W.IFEXITED(r.status));
    // 99 is mox found stopped: the script read the terminal before its
    // group held it, and mox answered that stop as the user's Ctrl-Z.
    try std.testing.expectEqual(@as(u32, 2), std.c.W.EXITSTATUS(r.status));
    try std.testing.expectEqualStrings("typed ahead", try read(io, a, got));
    try std.testing.expect(std.mem.indexOf(u8, r.out, "01-noexec.sh: not executable") != null);
    // The run went on to its summary with the terminal back in its hands.
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Applied:") != null);
}

test "apply: an install that reads the terminal the moment it starts is never stopped for it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);

    // A plugin whose install reads the terminal first, as a manager asking
    // for confirmation would; its rows arrive on stdin, so the terminal is
    // reached through /dev/tty.
    const got = try std.fs.path.join(a, &.{ h.root, "got" });
    const plugin = try std.fs.path.join(a, &.{ h.repo, "scripts", "backends", "ttyread" });
    try writeExecScript(io, &tmp, "repo/scripts/backends/ttyread", try std.fmt.allocPrint(a,
        \\#!/bin/sh
        \\cmd=${{1:-}}
        \\case "$cmd" in
        \\available) exit 0 ;;
        \\id) IFS= read -r l; printf '%s\n' "$l" | sed -n 's/^{{ *name = "\([^"]*\)".*/\1/p' ;;
        \\list) [ -f '{s}' ] && echo probe; exit 0 ;;
        \\install) IFS= read -r line </dev/tty; printf '%s' "$line" > '{s}' ;;
        \\declare) printf 'name = "%s"\n' "$2" ;;
        \\*) exit 64 ;;
        \\esac
        \\
    , .{ got, got }), plugin);
    try writeRepo(io, &tmp, "repo/data/packages/shared.toml", "backend = \"ttyread\"\n\n[[packages]]\nname = \"probe\"\n");

    const r = try runOnPty(h, &.{"apply"}, "typed ahead\n", null);
    errdefer std.debug.print("terminal said:\n{s}\n", .{r.out});
    try std.testing.expect(std.c.W.IFEXITED(r.status));
    // 99 is mox found stopped on the install's read of the terminal.
    try std.testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(r.status));
    try std.testing.expectEqualStrings("typed ahead", try read(io, a, got));
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Packages: 1 installed, 0 failed") != null);
}

test "apply: Ctrl-C during a setup script ends the run naming it, and the lock it leaves blocks no later run" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);

    // The first run waits in the script until Ctrl-C; the next finds the
    // marker it left and goes straight through.
    const marker = try std.fs.path.join(a, &.{ h.root, "waiting" });
    const script = try std.fs.path.join(a, &.{ h.repo, "scripts", "pre", "00-wait.sh" });
    try writeExecScript(io, &tmp, "repo/scripts/pre/00-wait.sh", try std.fmt.allocPrint(a, "#!/bin/sh\n[ -f '{s}' ] && exit 0\ntouch '{s}'\nsleep 30\n", .{ marker, marker }), script);

    const first = try runOnPty(h, &.{"apply"}, "", marker);
    errdefer std.debug.print("terminal said:\n{s}\n", .{first.out});
    // mox dies of the interrupt, as it would had the Ctrl-C reached it.
    try std.testing.expectEqual(@as(u32, 128 + 2), std.c.W.EXITSTATUS(first.status));
    try std.testing.expect(std.mem.indexOf(u8, first.out, try std.fmt.allocPrint(a, "mox apply: interrupted while running {s}; it may have been left part-done", .{script})) != null);
    // A death by a signal runs nothing deferred, so the lock stays behind...
    const lock = try std.fs.path.join(a, &.{ h.state, "mox.lock" });
    try Io.Dir.cwd().access(io, lock, .{});

    // ...and names a process that is gone, which the next run takes over.
    const second = try runOnPty(h, &.{"apply"}, "", null);
    errdefer std.debug.print("second run said:\n{s}\n", .{second.out});
    try std.testing.expectEqual(@as(u32, 0), std.c.W.EXITSTATUS(second.status));
    try std.testing.expect(std.mem.indexOf(u8, second.out, "Applied:") != null);
}

test "apply: a setup script ended by a hangup of the terminal it holds ends the run, naming it" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);

    // When the terminal goes away (an ssh session closing), the kernel sends
    // SIGHUP to the group holding it -- the script's, not mox's. The script
    // here takes that signal itself, at the same place.
    const script = try std.fs.path.join(a, &.{ h.repo, "scripts", "pre", "00-hangup.sh" });
    try writeExecScript(io, &tmp, "repo/scripts/pre/00-hangup.sh", "#!/bin/sh\nkill -HUP $$\nsleep 30\n", script);
    // Would run next, had the apply gone on without its terminal.
    const after = try std.fs.path.join(a, &.{ h.root, "went-on" });
    try writeExecScript(io, &tmp, "repo/scripts/pre/01-after.sh", try std.fmt.allocPrint(a, "#!/bin/sh\ntouch '{s}'\n", .{after}), try std.fs.path.join(a, &.{ h.repo, "scripts", "pre", "01-after.sh" }));

    const r = try runOnPty(h, &.{"apply"}, "", null);
    errdefer std.debug.print("terminal said:\n{s}\n", .{r.out});
    // mox dies of the hangup too, as it would had it reached mox.
    try std.testing.expectEqual(@as(u32, 128 + 1), std.c.W.EXITSTATUS(r.status));
    try std.testing.expect(std.mem.indexOf(u8, r.out, try std.fmt.allocPrint(a, "mox apply: interrupted while running {s}; it may have been left part-done", .{script})) != null);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, after, .{}));
}

test "add: a .json holding comments is recorded as format = jsonc, saying why; a trailing comma alone is not" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/vscode.json", "{\n  // editor\n  \"a\": 1\n}\n");
    try writeRepo(io, &tmp, "home/comma.json", "{ \"b\": 1, }\n");
    const r1 = try h.run(&.{ "mox", "add", try h.liveOf("vscode.json") });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expect(std.mem.indexOf(u8, r1.err, "it has comments, so format = \"jsonc\" is recorded") != null);
    const r2 = try h.run(&.{ "mox", "add", try h.liveOf("comma.json") });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, r2.err, "jsonc") == null);
    try std.testing.expectEqualStrings(
        "[\"vscode.json\"]\nformat = \"jsonc\"\n",
        try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })),
    );
    // The commented file now applies as written; the trailing comma is the
    // strict target's error.
    const ap = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), ap.rc);
    try std.testing.expect(std.mem.indexOf(u8, ap.err, "remove the trailing comma") != null);
    try std.testing.expect(std.mem.indexOf(u8, ap.err, "vscode.json") == null);
}

test "add --own: a target whose attributes say jsonc takes that dialect before any source exists" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"settings.json\"]\nformat = \"jsonc\"\n");
    try writeRepo(io, &tmp, "home/settings.json", "{\n  \"a\": 1,\n  \"b\": 2\n}\n");
    const r = try h.run(&.{ "mox", "add", "--own", "a", try h.liveOf("settings.json") });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const src = try read(io, a, try h.srcOf("settings.json"));
    try std.testing.expect(std.mem.startsWith(u8, src, "// mox: own a\n"));

    // The same capture of a strict-JSON target declares in attributes.
    try writeRepo(io, &tmp, "home/strict.json", "{\n  \"a\": 1,\n  \"b\": 2\n}\n");
    const r2 = try h.run(&.{ "mox", "add", "--own", "a", try h.liveOf("strict.json") });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expect(std.mem.indexOf(u8, try read(io, a, try h.srcOf("strict.json")), "//") == null);
    try std.testing.expectEqualStrings(
        "[\"settings.json\"]\nformat = \"jsonc\"\n\n[\"strict.json\"]\nown = [\"a\"]\n",
        try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })),
    );
}

test "add --own --own-absent: a strict-JSON target writes every path into own, and its source is JSON" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "home/s.json", "{\n  \"a\": 1,\n  \"b\": 2\n}\n");
    const r = try h.run(&.{ "mox", "add", "--own", "a", "--own-absent", "gone", try h.liveOf("s.json") });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    const src = try read(io, a, try h.srcOf("s.json"));
    try std.testing.expect(std.mem.indexOf(u8, src, "mox:") == null);
    _ = try json_mod.parse(a, src, .{});
    try std.testing.expectEqualStrings(
        "[\"s.json\"]\nown = [\"a\", \"gone\"]\n",
        try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })),
    );
    const ap = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), ap.rc);
    try std.testing.expect(std.mem.indexOf(u8, ap.out, "adopted") != null);
}

test "add: a whole-file add over a target whose attributes declare ownership is refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/s.json", "{\"a\": 1}\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"s.json\"]\ndisown = [\"model\"]\n");
    try writeRepo(io, &tmp, "home/s.json", "{\"a\": 1, \"model\": \"x\"}\n");
    const r = try h.run(&.{ "mox", "add", try h.liveOf("s.json") });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "partially owned") != null);
}

test "add: a capture that would rewrite a commented attributes file is refused before anything is written" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const attrs = "# kept by hand\n[\".ssh/config\"]\nmode = \"0600\"\n";
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", attrs);
    try writeRepo(io, &tmp, "home/vscode.json", "{\n  // editor\n  \"a\": 1\n}\n");
    const r = try h.run(&.{ "mox", "add", try h.liveOf("vscode.json") });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "comments here would be lost; remove them") != null);
    try std.testing.expect(!exists(io, try h.srcOf("vscode.json")));
    try std.testing.expectEqualStrings(attrs, try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })));
}

// Sources that leave the tree: a record names its repo, and every machine's
// apply converges a path no source manages any more.

fn lineWith(out: []const u8, a_: []const u8, b_: []const u8) bool {
    var lines = std.mem.splitScalar(u8, out, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, a_) != null and std.mem.indexOf(u8, line, b_) != null) return true;
    }
    return false;
}

test "stale: a deleted source is STALE and diffed as removed, apply removes it snapshot-first, and an edited one is drift" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.gone", "bye\n");
    try writeRepo(io, &tmp, "repo/src/.edited", "mine\n");
    try writeRepo(io, &tmp, "repo/src/.kept", "stays\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".gone"));
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".edited"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".edited"), .data = "mine, edited\n" });

    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), s.rc);
    try std.testing.expect(lineWith(s.out, "STALE", try tilde(a, "~/.gone")));
    try std.testing.expect(lineWith(s.out, "DRIFT", try tilde(a, "~/.edited")));
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(std.mem.indexOf(u8, d.out, "-bye\n") != null);

    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would remove ~/.gone (no longer managed)")) != null);
    try std.testing.expect(exists(io, try h.liveOf(".gone")));

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "removed ~/.gone (no longer managed)")) != null);
    try std.testing.expect(!exists(io, try h.liveOf(".gone")));
    try std.testing.expectEqualStrings("mine, edited\n", try read(io, a, try h.liveOf(".edited")));
    try std.testing.expectEqualStrings("stays\n", try read(io, a, try h.liveOf(".kept")));
    const snaps = try testutil.snapshotIds(h);
    try std.testing.expect((try testutil.snapshotEntry(h, snaps[snaps.len - 1], ".gone")) != null);

    // The guidance names the edited path, and only naming it removes it.
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "mox apply --overwrite ~/.edited")) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "mox commit ~/.edited")) != null);
    try std.testing.expectEqual(@as(u8, 1), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expectEqualStrings("mine, edited\n", try read(io, a, try h.liveOf(".edited")));
    const named = try h.run(&.{ "mox", "apply", "--overwrite", "~/.edited" });
    try std.testing.expectEqual(@as(u8, 0), named.rc);
    try std.testing.expect(std.mem.indexOf(u8, named.out, try tilde(a, "removed ~/.edited (no longer managed)")) != null);
    try std.testing.expect(!exists(io, try h.liveOf(".edited")));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "status" })).rc);
}

test "stale: commit of an edited stale path keeps the edit and releases it here" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.edited", "mine\n");
    try writeRepo(io, &tmp, "repo/src/.other", "o\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".edited"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".edited"), .data = "mine, edited\n" });

    const bad = try h.run(&.{ "mox", "commit", "~/.edited", "~/.nowhere" });
    try std.testing.expectEqual(@as(u8, 1), bad.rc);
    try std.testing.expect((try testutil.hasRecord(h, try h.liveOf(".edited"), .file)));
    const dry = try h.run(&.{ "mox", "commit", "--dry-run", "~/.edited" });
    try std.testing.expectEqual(@as(u8, 1), dry.rc);
    try std.testing.expect((try testutil.hasRecord(h, try h.liveOf(".edited"), .file)));
    // Without --yes off a terminal, commit only reports.
    const report = try h.run(&.{ "mox", "commit", "~/.edited" });
    try std.testing.expectEqual(@as(u8, 1), report.rc);
    // Named beside a managed file with nothing to commit, it still exits 1.
    const mixed = try h.run(&.{ "mox", "commit", "~/.edited", "~/.other" });
    try std.testing.expectEqual(@as(u8, 1), mixed.rc);
    try std.testing.expect(std.mem.indexOf(u8, report.out, try tilde(a, "would release ~/.edited")) != null);
    try std.testing.expect((try testutil.hasRecord(h, try h.liveOf(".edited"), .file)));
    // A run that aborts on a prompt releases nothing.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".other"), .data = "o, edited\n" });
    const strict = try h.run(&.{ "mox", "commit", "--abort-on-prompt", "~/.edited", "~/.other" });
    try std.testing.expectEqual(@as(u8, 2), strict.rc);
    try std.testing.expect((try testutil.hasRecord(h, try h.liveOf(".edited"), .file)));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".other"), .data = "o\n" });
    const c = try h.run(&.{ "mox", "commit", "--yes", "~/.edited" });
    try std.testing.expectEqual(@as(u8, 0), c.rc);
    try std.testing.expect(std.mem.indexOf(u8, c.out, try tilde(a, "released ~/.edited on this machine")) != null);
    try std.testing.expect(!(try testutil.hasRecord(h, try h.liveOf(".edited"), .file)));
    try std.testing.expectEqualStrings("mine, edited\n", try read(io, a, try h.liveOf(".edited")));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "status" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("mine, edited\n", try read(io, a, try h.liveOf(".edited")));
}

test "stale: a gated-off file, an ignored path, and a run that cannot judge every file sweep nothing" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // Gated off, a partially owned file is left as it is, its record kept.
    try writeRepo(io, &tmp, "repo/src/gated.toml", "# mox: own a\n# mox: when profile=work\n[a]\nk = 1\n");
    try writeRepo(io, &tmp, "home/.config/mox/facts.toml", "profile = \"work\"\n");
    try writeRepo(io, &tmp, "repo/src/.ignored", "ig\n");
    try writeRepo(io, &tmp, "repo/src/.moved", "m\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    // A gate is not removal.
    try writeRepo(io, &tmp, "home/.config/mox/facts.toml", "profile = \"home\"\n");
    // An ignored path is never removed.
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".ignored"));
    try writeRepo(io, &tmp, "repo/.moxignore", ".ignored\n");
    // A move whose new source fails to compose sweeps nothing this run.
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".moved"));
    try writeRepo(io, &tmp, "repo/src/.moved2", "# mox: when (\nm\n");

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(exists(io, try h.liveOf(".ignored")));
    try std.testing.expect(exists(io, try h.liveOf(".moved")));

    // A scoped apply sweeps nothing either.
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".moved2"));
    const scoped = try h.run(&.{ "mox", "apply", "gated.toml" });
    try std.testing.expect(scoped.rc != 2);
    try std.testing.expect(exists(io, try h.liveOf(".moved")));

    // The next full run converges: the moved file goes, the gated and the
    // ignored ones stay.
    const full = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), full.rc);
    try std.testing.expect(!exists(io, try h.liveOf(".moved")));
    try std.testing.expect(exists(io, try h.liveOf(".ignored")));
    try std.testing.expect(exists(io, try h.liveOf("gated.toml")));
    try std.testing.expect(std.mem.indexOf(u8, full.out, "gated.toml in place") == null);
    try std.testing.expect((try testutil.hasRecord(h, try h.liveOf("gated.toml"), .owned)));
}

test "stale: a failed generator's leaves and a private-walk failure sweep nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/gen.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try writeRepo(io, &tmp, "repo/src/.old", "o\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const leaf = try h.liveOf(".config/id-a.inc");
    try std.testing.expect(exists(io, leaf));

    // The generator breaks while another source is deleted: nothing goes.
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]\n");
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".old"));
    try std.testing.expectEqual(@as(u8, 2), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, leaf));
    try std.testing.expect(exists(io, try h.liveOf(".old")));

    // A private layer that does not walk stops the run before any sweep.
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try tmp.dir.createDirPath(io, "state/private");
    try tmp.dir.symLink(io, "/nonexistent", "state/private/bad", .{});
    try std.testing.expect((try h.run(&.{ "mox", "apply" })).rc != 0);
    try std.testing.expect(exists(io, try h.liveOf(".old")));
}

test "stale: another MOX_REPO sweeps nothing of this repo's, its generators included" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.mine", "a\n");
    try writeRepo(io, &tmp, "repo/src/.config/gen.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    // Another repo, the same state directory.
    try writeRepo(io, &tmp, "other/src/.theirs", "b\n");
    const other = try h.otherRepo(try std.fs.path.join(a, &.{ h.root, "other" }));
    try std.testing.expectEqual(@as(u8, 0), (try other.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("a\n", try read(io, a, try h.liveOf(".mine")));
    try std.testing.expect(exists(io, try h.liveOf(".config/id-a.inc")));
}

test "stale: the same file as a managed path is forgotten, nothing removed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/a.conf", "x\n");
    try writeRepo(io, &tmp, "repo/src/b.conf", "x\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    // b.conf becomes a second name of a.conf, the way a case-only rename on
    // a case-insensitive filesystem leaves one file under two spellings.
    try Io.Dir.cwd().deleteFile(io, try h.liveOf("b.conf"));
    try testutil.hardLink(a, io, &tmp, "home/a.conf", "home/b.conf");
    try Io.Dir.cwd().deleteFile(io, try h.srcOf("b.conf"));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try h.liveOf("b.conf")));
    try std.testing.expect(!(try testutil.hasRecord(h, try h.liveOf("b.conf"), .file)));

    // A real case-only rename, where the filesystem folds case.
    try writeRepo(io, &tmp, "repo/src/Case.conf", "c\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const folds = blk: {
        Io.Dir.cwd().access(io, try h.liveOf("case.conf"), .{}) catch break :blk false;
        break :blk true;
    };
    if (folds) {
        try Io.Dir.rename(Io.Dir.cwd(), try h.srcOf("Case.conf"), Io.Dir.cwd(), try h.srcOf("case.conf"), io);
        try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
        try std.testing.expectEqualStrings("c\n", try read(io, a, try h.liveOf("case.conf")));
    }
}

test "stale: an owned file is left in place and forgotten, and a symlink is removed even when dangling" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own a\n[a]\nk = 1\n");
    try writeRepo(io, &tmp, "repo/src/link", "/nonexistent/target\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"link\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(try testutil.hasRecord(h, try h.liveOf("app.toml"), .owned));

    try Io.Dir.cwd().deleteFile(io, try h.srcOf("app.toml"));
    try Io.Dir.cwd().deleteFile(io, try h.srcOf("link"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(s.out, "STALE", try tilde(a, "~/app.toml")));
    try std.testing.expect(lineWith(s.out, "STALE", try tilde(a, "~/link")));
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(lineWith(d.out, "--- ", try h.liveOf("link")));
    try std.testing.expect(std.mem.indexOf(u8, d.out, "-" ++ mox.provenance.map.line_redaction ++ "\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "/nonexistent/target") == null);
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "left ~/app.toml in place (no longer managed)")) != null);
    try std.testing.expect(exists(io, try h.liveOf("app.toml")));
    try std.testing.expect(!try testutil.hasRecord(h, try h.liveOf("app.toml"), .owned));
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "removed ~/link (no longer managed)")) != null);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try h.liveOf("link"), .{ .follow_symlinks = false }));
    // Reported once: nothing is left to say.
    const again = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, again.out, "no longer managed") == null);
}

test "stale: an unchanged apply gives an owned record another repo wrote this run's part, in place" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    // Another repo wrote the owned record, the same state directory.
    try writeRepo(io, &tmp, "other/src/app.toml", "# mox: own a\n[a]\nk = 1\n");
    const other = try h.otherRepo(try std.fs.path.join(a, &.{ h.root, "other" }));
    try std.testing.expectEqual(@as(u8, 0), (try other.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own a\n[a]\nk = 1\n");

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, r.out, "unchanged") != null);

    // The record now names this repo and HOME, so it goes once its source
    // does.
    try Io.Dir.cwd().deleteFile(io, try h.srcOf("app.toml"));
    const gone = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, gone.out, try tilde(a, "left ~/app.toml in place (no longer managed)")) != null);
}

test "stale: a live path holding a newline is refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/a\nb", "x\n");
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "a live path holding a newline cannot be recorded") != null);
    try std.testing.expect(!exists(io, try h.liveOf("a\nb")));
}

test "mv: carries every attribute key, and refuses a move its keys cannot follow" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/s.json", "{}\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"s.json\"]\nmode = \"0600\"\ndisown = [\"model\"]\nwhen = \"os=zzz\"\n");
    const bad = try h.run(&.{ "mox", "mv", "s.json", "s.toml" });
    try std.testing.expectEqual(@as(u8, 1), bad.rc);
    try std.testing.expect(std.mem.indexOf(u8, bad.err, "cannot move to s.toml") != null);
    try std.testing.expect(exists(io, try h.srcOf("s.json")));

    const ok = try h.run(&.{ "mox", "mv", "s.json", "t.json" });
    try std.testing.expectEqual(@as(u8, 0), ok.rc);
    try std.testing.expectEqualStrings(
        "[\"t.json\"]\nmode = \"0600\"\ndisown = [\"model\"]\nwhen = \"os=zzz\"\n",
        try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })),
    );
}

test "mv: another machine's next apply removes the old file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.old", "same\n");
    const b = try h.otherMachine("b");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try b.run(&.{ "mox", "apply" })).rc);

    const mv = try h.run(&.{ "mox", "mv", ".old", ".new" });
    try std.testing.expectEqual(@as(u8, 0), mv.rc);
    try std.testing.expect(std.mem.indexOf(u8, mv.out, "the next apply removes the old live file") != null);

    for ([_]testutil.Harness{ h, b }) |m| {
        try std.testing.expectEqual(@as(u8, 0), (try m.run(&.{ "mox", "apply" })).rc);
        try std.testing.expect(!exists(io, try m.homePath(".old")));
        try std.testing.expectEqualStrings("same\n", try read(io, a, try m.homePath(".new")));
    }
}

test "remove: a tombstone keeps every machine's live file; --purge leaves none, so other machines remove theirs" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.kept", "k\n");
    try writeRepo(io, &tmp, "repo/src/.purged", "p\n");
    const third = try h.otherMachine("third");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try third.run(&.{ "mox", "apply" })).rc);

    const r = try h.run(&.{ "mox", "remove", ".kept" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("[\".kept\"]\nreleased = true\n", try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", "--purge", ".purged" })).rc);
    try std.testing.expectEqualStrings("[\".kept\"]\nreleased = true\n", try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })));

    // The third machine keeps the released file and forgets it; its unedited
    // copy of the purged one goes.
    const s = try third.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(s.out, "STALE", try tilde(a, "~/.purged")));
    try std.testing.expect(std.mem.indexOf(u8, s.out, ".kept") == null);
    try std.testing.expectEqual(@as(u8, 0), (try third.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("k\n", try read(io, a, try third.homePath(".kept")));
    try std.testing.expect(!(try testutil.hasRecord(third, try third.homePath(".kept"), .file)));
    try std.testing.expect(!exists(io, try third.homePath(".purged")));

    // doctor does not report the tombstone as an orphaned entry.
    const doc = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, doc.out, ".kept") == null);
}

test "remove: a source beside a tombstone is an ERROR, and add or mv onto a released path clears it" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const attrs_path = try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" });
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try writeRepo(io, &tmp, "repo/src/.b", "b\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", ".a" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "remove", ".b" })).rc);

    // A source back at a released path without `mox add` is that file's error.
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineWith(r.err, "ERROR", "released, but a source exists: run mox add to manage it again, or delete the source"));
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".a"));

    // add clears it.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "add", try h.liveOf(".a") })).rc);
    try std.testing.expectEqualStrings("[\".b\"]\nreleased = true\n", try read(io, a, attrs_path));
    // mv onto a released path clears it.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "mv", ".a", ".b" })).rc);
    try std.testing.expect(!exists(io, attrs_path));
}

test "remove: a private-only file is forgotten here, with no tombstone, and its private attributes go" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try testutil.markState(h);
    try writeRepo(io, &tmp, "state/private/.mine", "m\n");
    try writeRepo(io, &tmp, "state/private/.mox/attributes.toml", "[\".mine\"]\nmode = \"0600\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const r = try h.run(&.{ "mox", "remove", ".mine" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "Removed private/.mine (trashed to ") != null);
    const trash_gen = try soleChild(io, a, try std.fs.path.join(a, &.{ h.state, "trash" }));
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ trash_gen, "private", ".mine" })));
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })));
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.state, "private", ".mox", "attributes.toml" })));
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.state, "private", ".mine" })));
    try std.testing.expect(exists(io, try h.liveOf(".mine")));
    try std.testing.expect(!(try testutil.hasRecord(h, try h.liveOf(".mine"), .file)));
}

test "remove: a released generator's leaves stay and are forgotten on every machine" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/gen.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    const other = try h.otherMachine("other");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try other.run(&.{ "mox", "apply" })).rc);

    const r = try h.run(&.{ "mox", "remove", ".config/gen.inc" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "1 generated file(s) left in place") != null);
    try std.testing.expect(exists(io, try h.liveOf(".config/id-a.inc")));

    try std.testing.expectEqual(@as(u8, 0), (try other.run(&.{ "mox", "apply" })).rc);
    const leaf = try other.homePath(".config/id-a.inc");
    try std.testing.expect(exists(io, leaf));
    try std.testing.expect(!(try testutil.hasRecord(other, leaf, .file)));
    if ((try testutil.dumpOf(other)).generator(try other.homePath(".config/gen.inc"))) |g| try std.testing.expectEqual(@as(usize, 0), g.produced.len);
}

test "mv and remove: a rewrite of a commented attributes file is refused before anything moves" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const attrs = "# hand note\n[\".a\"]\nmode = \"0600\"\n";
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", attrs);
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try writeRepo(io, &tmp, "repo/src/.b", "b\n");
    const mv = try h.run(&.{ "mox", "mv", ".a", ".c" });
    try std.testing.expectEqual(@as(u8, 1), mv.rc);
    try std.testing.expect(std.mem.indexOf(u8, mv.err, "comments here would be lost; remove them") != null);
    try std.testing.expect(exists(io, try h.srcOf(".a")));
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.state, "trash" })));
    const rm = try h.run(&.{ "mox", "remove", ".b" });
    try std.testing.expectEqual(@as(u8, 1), rm.rc);
    try std.testing.expect(std.mem.indexOf(u8, rm.err, "comments here would be lost; remove them") != null);
    try std.testing.expect(exists(io, try h.srcOf(".b")));
    try std.testing.expectEqualStrings(attrs, try read(io, a, try std.fs.path.join(a, &.{ h.repo, ".mox", "attributes.toml" })));
}

test "private: an attributes entry for a repo path holds with no private file there" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try testutil.markState(h);
    try writeRepo(io, &tmp, "repo/src/.ssh/config", "Host x\n");
    try writeRepo(io, &tmp, "repo/src/.other", "o\n");
    try writeRepo(io, &tmp, "state/private/.mox/attributes.toml", "[\".ssh/config\"]\nmode = \"0600\"\n\n[\".other\"]\nreleased = true\n");
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    const st = try Io.Dir.cwd().statFile(io, try h.liveOf(".ssh/config"), .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    try std.testing.expect(lineWith(r.err, try tilde(a, "ERROR   ~/.other"), "only mode may be set for a path the repo manages"));
}

test "mv and remove: a file the private layer still varies is refused before anything moves" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try testutil.markState(h);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "base\n");
    try writeRepo(io, &tmp, "state/private/.zshrc.d/os=darwin", "mine\n");
    const mv = try h.run(&.{ "mox", "mv", ".zshrc", ".bashrc" });
    try std.testing.expectEqual(@as(u8, 1), mv.rc);
    try std.testing.expect(std.mem.indexOf(u8, mv.err, "the private layer still varies this file") != null);
    try std.testing.expect(exists(io, try h.srcOf(".zshrc")));
    const rm = try h.run(&.{ "mox", "remove", ".zshrc" });
    try std.testing.expectEqual(@as(u8, 1), rm.rc);
    try std.testing.expect(std.mem.indexOf(u8, rm.err, "the private layer still varies this file") != null);
    try std.testing.expect(exists(io, try h.srcOf(".zshrc")));
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ h.state, "trash" })));
}

test "stale: a broken attributes entry with no source is an ERROR, and nothing is swept" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.kept", "k\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".kept"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".kept\"]\nrelased = true\n");
    try writeRepo(io, &tmp, "state/private/.mox/attributes.toml", "[\".mine\"]\nbogus = 1\n");

    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(s.out, "ERROR", try tilde(a, "~/.kept (.mox/attributes.toml")));
    try std.testing.expect(lineWith(s.out, "ERROR", try tilde(a, "~/.mine (private .mox/attributes.toml")));
    try std.testing.expect(!lineWith(s.out, "STALE", try tilde(a, "~/.kept")));
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expect(lineWith(r.err, try tilde(a, "ERROR   ~/.kept"), ".mox/attributes.toml"));
    try std.testing.expectEqualStrings("k\n", try read(io, a, try h.liveOf(".kept")));
    try std.testing.expect((try testutil.hasRecord(h, try h.liveOf(".kept"), .file)));
    const e = try h.run(&.{ "mox", "export", try std.fs.path.join(a, &.{ h.root, "out" }) });
    try std.testing.expect(e.rc != 0);
    try std.testing.expect(lineWith(e.err, try tilde(a, "ERROR   ~/.kept"), ".mox/attributes.toml"));
    try std.testing.expect(lineWith(e.err, try tilde(a, "ERROR   ~/.mine"), "private .mox/attributes.toml"));
}

test "stale: a failed write at a moved path keeps the old path's file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".blocker"), .data = "not a dir\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "mv", ".a", ".blocker/a" })).rc);
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 2), r.rc);
    try std.testing.expectEqualStrings("a\n", try read(io, a, try h.liveOf(".a")));
}

test "stale: a directory the tree now plants as a symlink into the repo loses nothing inside the repo, and rollback refuses to restore through it" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/nvim/init.lua", "x\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    try Io.Dir.cwd().deleteTree(io, try h.srcOf(".config/nvim"));
    try writeRepo(io, &tmp, "repo/nvim/init.lua", "x\n");
    try writeRepo(io, &tmp, "repo/src/.config/nvim", try std.fs.path.join(a, &.{ h.repo, "nvim" }));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".config/nvim\"]\nsymlink = true\n");
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(s.out, "STALE", "a parent directory is a symlink"));
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(lineWith(r.out, try tilde(a, "~/.config/nvim/init.lua"), "left in place: a parent directory is a symlink"));
    try std.testing.expectEqualStrings("x\n", try read(io, a, try std.fs.path.join(a, &.{ h.repo, "nvim", "init.lua" })));
    try std.testing.expect(!(try testutil.hasRecord(h, try h.liveOf(".config/nvim/init.lua"), .file)));

    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(lineWith(rb.err, try tilde(a, "~/.config/nvim/init.lua"), "not restored: a parent directory is a symlink; the snapshot copy is at"));
    try std.testing.expect(lineWith(rb.err, try tilde(a, "~/.config/nvim (not restored: a symlink sits where the snapshot has a directory"), " keeps it under key .config/nvim)"));
    try std.testing.expectEqualStrings("x\n", try read(io, a, try std.fs.path.join(a, &.{ h.repo, "nvim", "init.lua" })));
}

test "stale: a hand-made symlinked parent pointing outside HOME keeps the file it reaches" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/nvim/init.lua", "x\n");
    try writeRepo(io, &tmp, "repo/src/.keep", "keep\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    try Io.Dir.cwd().deleteTree(io, try h.srcOf(".config"));
    const code = try std.fs.path.join(a, &.{ h.repo, "..", "code", "nvim" });
    try Io.Dir.cwd().createDirPath(io, code);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ code, "init.lua" }), .data = "x\n" });
    try Io.Dir.cwd().deleteTree(io, try h.liveOf(".config/nvim"));
    try Io.Dir.cwd().symLink(io, code, try h.liveOf(".config/nvim"), .{});

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(lineWith(r.out, try tilde(a, "~/.config/nvim/init.lua"), "left in place: a parent directory is a symlink"));
    try std.testing.expectEqualStrings("x\n", try read(io, a, try std.fs.path.join(a, &.{ code, "init.lua" })));
}

test "generated: a dropped leaf below a symlinked directory is kept and forgotten" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/g/gen.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nkey=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    const ext = try std.fs.path.join(a, &.{ h.repo, "..", "ext" });
    try Io.Dir.cwd().rename(try h.liveOf(".config/g"), Io.Dir.cwd(), ext, io);
    try Io.Dir.cwd().symLink(io, ext, try h.liveOf(".config/g"), .{});
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"b\"\n");

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(lineWith(r.out, "id-a.inc", "left in place: a parent directory is a symlink"));
    try std.testing.expectEqualStrings("key=a\n", try read(io, a, try std.fs.path.join(a, &.{ ext, "id-a.inc" })));
    try std.testing.expect(!(try testutil.hasRecord(h, try h.liveOf(".config/g/id-a.inc"), .file)));
}

test "symlinked parent: a file that composes to nothing, an exact dir and a purge keep what the link reaches" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/t/ids.inc", "# mox: for e in \"data/ids.toml\"\nname = <e.k>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nk = \"one\"\n");
    try writeRepo(io, &tmp, "repo/src/.config/x/keep.txt", "keep\n");
    try writeRepo(io, &tmp, "repo/src/.config/x/.mox-exact", "");
    try writeRepo(io, &tmp, "repo/src/.config/p/f", "p\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    const ext = try std.fs.path.join(a, &.{ h.repo, "..", "ext" });
    try Io.Dir.cwd().createDirPath(io, ext);
    for ([_][]const u8{ "t", "x", "p" }) |d| {
        const moved = try std.fs.path.join(a, &.{ ext, d });
        try Io.Dir.cwd().rename(try h.liveOf(try std.fs.path.join(a, &.{ ".config", d })), Io.Dir.cwd(), moved, io);
        try Io.Dir.cwd().symLink(io, moved, try h.liveOf(try std.fs.path.join(a, &.{ ".config", d })), .{});
    }
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ ext, "x", "foreign" }), .data = "f\n" });
    try writeRepo(io, &tmp, "repo/data/ids.toml", "ids = []\n");

    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expect(lineWith(r.out, try tilde(a, "~/.config/t/ids.inc"), "left in place: a parent directory is a symlink"));
    try std.testing.expect(lineWith(r.out, ".config/x/", "left in place: a parent directory is a symlink"));
    try std.testing.expectEqualStrings("name = one\n", try read(io, a, try std.fs.path.join(a, &.{ ext, "t", "ids.inc" })));
    try std.testing.expectEqualStrings("f\n", try read(io, a, try std.fs.path.join(a, &.{ ext, "x", "foreign" })));

    const p = try h.run(&.{ "mox", "remove", "--purge", ".config/p/f" });
    try std.testing.expectEqual(@as(u8, 1), p.rc);
    try std.testing.expect(std.mem.indexOf(u8, p.err, "--purge is refused: a parent directory is a symlink") != null);
    try std.testing.expect(exists(io, try h.srcOf(".config/p/f")));
    try std.testing.expectEqualStrings("p\n", try read(io, a, try std.fs.path.join(a, &.{ ext, "p", "f" })));
}

test "diff: a broken attributes entry is a refusal, exit 1, with or without a source" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".a\"]\nbogus = 1\n");
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 1), d.rc);
    try std.testing.expect(lineWith(d.err, "ERROR", try tilde(a, "~/.a")));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".nosource\"]\nbogus = 1\n");
    const d2 = try h.run(&.{ "mox", "diff" });
    try std.testing.expectEqual(@as(u8, 1), d2.rc);
    try std.testing.expect(lineWith(d2.err, "ERROR", try tilde(a, "~/.nosource")));
}

test "attributes: a directive key on a non-JSON target is named, and a TOML error has its line" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/app.toml", "a = 1\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"app.toml\"]\ndisown = [\"a\"]\n");
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(s.out, try tilde(a, "~/app.toml"), "disown is a directive key, which only a strict-JSON target takes"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"app.toml\"]\nmode = \"0600\"\nmode =\n");
    const r = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, r.err, "mox status: .mox/attributes.toml:3:") != null);
}

test "add: a .json file with a trailing comma is captured with a warning naming its line" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("t.json"), .data = "{\n  \"a\": 1,\n}\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("ok.json"), .data = "{\"a\": 1}\n" });
    const r = try h.run(&.{ "mox", "add", "~/t.json" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(lineWith(r.err, "warning: not strict JSON (src/t.json:2:9: does not parse as json; remove the trailing comma", "apply refuses it until it parses"));
    const ok = try h.run(&.{ "mox", "add", "~/ok.json" });
    try std.testing.expect(std.mem.indexOf(u8, ok.err, "warning") == null);
}

test "apply: leaves of a generator that left the tree, or no longer produced, count as removed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n\n[[ids]]\nslug = \"b\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    const pruned = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, pruned.out, ", 1 removed,") != null);
    if (builtin.os.tag != .windows) try std.testing.expect(std.mem.indexOf(u8, pruned.out, try tilde(a, "removed ~/.config/id-b.inc (generated, no longer produced)")) != null);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/g.inc"));
    const orphan = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, orphan.out, ", 1 removed,") != null);
    try std.testing.expect(!exists(io, try h.liveOf(".config/id-a.inc")));
}

test "remove: a tombstone whose case differs from the record still keeps the file on a case-insensitive system" {
    if (builtin.os.tag != .macos and builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.Foo", "f\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".Foo"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".foo\"]\nreleased = true\n");
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, s.out, "STALE") == null);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("f\n", try read(io, a, try h.liveOf(".Foo")));
    try std.testing.expect(!(try testutil.hasRecord(h, try h.liveOf(".Foo"), .file)));
}

test "stale: a run under another HOME sharing the state directory sweeps none of the first run's files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "z\n");
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const outer = try h.otherHome(std.fs.path.dirname(h.home).?);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/g.inc"));
    const r = try outer.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("z\n", try read(io, a, try h.liveOf(".zshrc")));
    try std.testing.expect(exists(io, try h.liveOf(".config/id-a.inc")));
}

test "remove: a generator tombstone whose case differs keeps its leaves on a case-insensitive system" {
    if (builtin.os.tag != .macos and builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/g/Gen.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/g/Gen.inc"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".config/g/gen.inc\"]\nreleased = true\n");
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(exists(io, try h.liveOf(".config/g/id-a.inc")));
    try std.testing.expect(std.mem.indexOf(u8, r.out, "matches nothing mox manages") == null);
}

test "remove: a tombstone that matches nothing is a warning until apply has seen it once" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.kept", "k\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".nothing\"]\nreleased = true\n");
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(s.out, "WARN", try tilde(a, "released ~/.nothing matches nothing mox manages")));
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(lineWith(r.out, "WARN", try tilde(a, "released ~/.nothing matches nothing mox manages")));
    const again = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, again.out, "matches nothing") == null);
    const s2 = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, s2.out, "matches nothing") == null);
    // Another repo sharing the state directory has not seen its own.
    try writeRepo(io, &tmp, "repo2/src/.kept", "k\n");
    try writeRepo(io, &tmp, "repo2/.mox/attributes.toml", "[\".nothing\"]\nreleased = true\n");
    const s3 = try (try h.otherRepo(try std.fs.path.join(a, &.{ h.root, "repo2" }))).run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(s3.out, "WARN", "matches nothing mox manages"));
}

test "rollback: a live path that is now a symlink keeps the link and names the snapshot copy" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.rc", "one\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.rc", "two\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".rc"));
    try Io.Dir.cwd().symLink(io, "/etc/hosts", try h.liveOf(".rc"), .{});
    const r = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    try std.testing.expect(lineWith(r.err, try tilde(a, "~/.rc"), "not restored: it is a symlink mox did not plant; the snapshot copy is at"));
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqualStrings("/etc/hosts", buf[0..try Io.Dir.cwd().readLink(io, try h.liveOf(".rc"), &buf)]);
}

test "status and diff preview the files of a generator that left the tree" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n\n[[ids]]\nslug = \"b\"\n");
    try writeRepo(io, &tmp, "repo/src/.other", "o\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/g.inc"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".config/id-b.inc"), .data = "edited\n" });
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), s.rc);
    try std.testing.expect(lineWith(s.out, "STALE", try tilde(a, "~/.config/id-a.inc (its generator left the tree)")));
    try std.testing.expect(lineWith(s.out, "DRIFT", try tilde(a, "~/.config/id-b.inc (its generator left the tree)")));
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(std.mem.indexOf(u8, d.out, "-k=a") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "edited") == null);
}

test "private: an attributes file that is not valid TOML is located and every command exits 2" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try writeRepo(io, &tmp, "state/private/.mox/attributes.toml", "[\".mine\"]\nmode =\n");
    for ([_][]const u8{ "apply", "status", "diff", "commit" }) |cmd| {
        const r = try h.run(&.{ "mox", cmd });
        try std.testing.expectEqual(@as(u8, 2), r.rc);
        const want = try std.fmt.allocPrint(a, "mox {s}: private .mox/attributes.toml:2:", .{cmd});
        if (std.mem.indexOf(u8, r.err, want) == null) {
            std.debug.print("{s}\n", .{r.err});
            return error.NotLocated;
        }
    }
}

test "rollback: a symlink mox planted is restored over, a user's link is not" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // A re-pointed managed symlink rolls back to its old target.
    try writeRepo(io, &tmp, "repo/src/link", "/tmp/t1");
    try writeRepo(io, &tmp, "repo/src/.rc", "one\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"link\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/link", "/tmp/t2");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const r1 = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), r1.rc);
    try std.testing.expectEqualStrings("/tmp/t1", buf[0..try Io.Dir.cwd().readLink(io, try h.liveOf("link"), &buf)]);

    // A file replaced by a managed symlink rolls back to the file.
    try writeRepo(io, &tmp, "repo/src/.rc", "/tmp/t3");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"link\"]\nsymlink = true\n\n[\".rc\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    const r2 = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expectEqualStrings("one\n", try read(io, a, try h.liveOf(".rc")));

    // A link the user made is still refused.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".rc"));
    try Io.Dir.cwd().symLink(io, "/etc/hosts", try h.liveOf(".rc"), .{});
    const r3 = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), r3.rc);
    try std.testing.expectEqualStrings("/etc/hosts", buf[0..try Io.Dir.cwd().readLink(io, try h.liveOf(".rc"), &buf)]);
}

test "orphans: status, diff and apply --dry-run judge an orphaned generator's files alike, honouring .moxignore" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/src/.config/kept.inc", "# mox: for id in \"data/ids.toml\" into \"kp-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n\n[[ids]]\nslug = \"b\"\n\n[[ids]]\nslug = \"c\"\n\n[[ids]]\nslug = \"d\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    // g.inc leaves the tree: a stays clean, b is edited, c becomes a symlink,
    // d is ignored. kept.inc is ignored as a source: apply still walks it.
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/g.inc"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".config/id-b.inc"), .data = "edited\n" });
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".config/id-c.inc"));
    try Io.Dir.cwd().symLink(io, "/etc/hosts", try h.liveOf(".config/id-c.inc"), .{});
    try writeRepo(io, &tmp, "repo/.moxignore", ".config/id-d.inc\n.config/kept.inc\n");

    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(s.out, "STALE", try tilde(a, "~/.config/id-a.inc (its generator left the tree)")));
    try std.testing.expect(lineWith(s.out, "DRIFT", try tilde(a, "~/.config/id-b.inc (its generator left the tree)")));
    try std.testing.expect(lineWith(s.out, "DRIFT", try tilde(a, "~/.config/id-c.inc (its generator left the tree)")));
    try std.testing.expect(std.mem.indexOf(u8, s.out, "id-d.inc") == null);
    try std.testing.expect(std.mem.indexOf(u8, try testutil.withoutTmpPath(h, s.out), "kp-") == null);
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(std.mem.indexOf(u8, d.out, "-k=a") != null);
    try std.testing.expect(std.mem.indexOf(u8, try testutil.withoutTmpPath(h, d.out), "kp-") == null);
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would remove ~/.config/id-a.inc (generated, no longer produced)")) != null);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would remove ~/.config/id-b.inc")) == null);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would remove ~/.config/id-c.inc")) == null);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would remove ~/.config/id-d.inc")) == null);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would remove ~/.config/kp-")) == null);
    _ = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(!exists(io, try h.liveOf(".config/id-a.inc")));
    try std.testing.expectEqualStrings("k=d\n", try read(io, a, try h.liveOf(".config/id-d.inc")));
    try std.testing.expect(exists(io, try h.liveOf(".config/kp-a.inc")));
}

test "orphans: a generator recorded under an aliased HOME is left alone" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try writeRepo(io, &tmp, "repo/src/.other", "o\n");
    // HOME spelled through a symlinked ancestor, as /tmp is to /private/tmp.
    const alias_root = try std.fs.path.join(a, &.{ h.root, "aliasroot" });
    try Io.Dir.cwd().symLink(io, h.root, alias_root, .{});
    const alias = try std.fs.path.join(a, &.{ alias_root, std.fs.path.basename(h.home) });
    const aliased = try h.otherHome(alias);
    try std.testing.expectEqual(@as(u8, 0), (try aliased.run(&.{ "mox", "apply" })).rc);

    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/g.inc"));
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "a parent directory is a symlink") == null);
    const dump = try mox.state.dump.load(a, io, .{ .state_dir = h.state });
    try std.testing.expect(dump.generator(try std.fs.path.join(a, &.{ alias, ".config", "g.inc" })) != null);
}

test "attributes: a repo or private attributes file that is not valid TOML exits 2 in every command" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".new"), .data = "n\n" });
    const cmds = [_][]const []const u8{ &.{"apply"}, &.{"status"}, &.{"diff"}, &.{"commit"}, &.{"doctor"}, &.{ "add", "~/.new" }, &.{ "edit", "~/.a" }, &.{"facts"} };
    for ([_][]const u8{ "repo/.mox/attributes.toml", "state/private/.mox/attributes.toml" }) |where| {
        for ([_]bool{ false, true }) |as_dir| {
            const full = try std.fs.path.join(a, &.{ h.root, where });
            if (as_dir) try Io.Dir.cwd().createDirPath(io, full) else try writeRepo(io, &tmp, where, "[\".a\"]\nmode =\n");
            const want = if (as_dir) "attributes.toml: it is a directory" else "attributes.toml:2:";
            for (cmds) |args| {
                var argv: std.ArrayList([]const u8) = .empty;
                try argv.append(a, "mox");
                try argv.appendSlice(a, args);
                const r = try h.run(argv.items);
                if (r.rc != 2 or std.mem.indexOf(u8, r.err, want) == null) {
                    std.debug.print("{s} {s}: rc {d}\n{s}\n{s}\n", .{ where, args[0], r.rc, r.out, r.err });
                    return error.WrongExit;
                }
                try std.testing.expect(std.mem.indexOf(u8, r.out, "rebuilt provenance") == null);
            }
            const rb = try h.run(&.{ "mox", "rollback" });
            try std.testing.expect(std.mem.indexOf(u8, rb.err, "whole-file restores proceed") != null or std.mem.indexOf(u8, rb.err, "no snapshots") != null);
            if (as_dir) try Io.Dir.cwd().deleteTree(io, full) else try Io.Dir.cwd().deleteFile(io, full);
        }
    }
    const fix = try h.run(&.{ "mox", "doctor", "--rebuild-provenance" });
    try std.testing.expect(fix.rc != 2);
}

test "facts: an unconsumed default from a strict-JSON target's attributes names its attributes entry" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/s.json", "{\"a\": 1}\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"s.json\"]\ndefaults = { lonely = \"x\" }\n");
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(std.mem.indexOf(u8, r.err, "`defaults = { lonely = ... }` in the .mox/attributes.toml entry for") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "# mox: default lonely") == null);
}

test "rollback: a partial target since turned into a managed symlink is never patched through the link" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/c.yaml", "# mox: own a\na: 1\n");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("c.yaml"), .data = "a: 0\nb: keep\n" });
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);

    const outside = try std.fs.path.join(a, &.{ h.root, "outside.yaml" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = outside, .data = "a: 9\n" });
    try writeRepo(io, &tmp, "repo/src/c.yaml", outside);
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"c.yaml\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expect(!(try testutil.hasRecord(h, try h.liveOf("c.yaml"), .owned)));

    _ = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqualStrings("a: 9\n", try read(io, a, outside));
}

test "apply: a managed symlink turned partial replaces its own link, leaving the file it pointed at alone" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    const inrepo = try std.fs.path.join(a, &.{ h.repo, "shared", "c.toml" });
    try writeRepo(io, &tmp, "repo/shared/c.toml", "a = 0\nb = \"keep\"\n");
    try writeRepo(io, &tmp, "repo/src/c.toml", inrepo);
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"c.toml\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);

    try writeRepo(io, &tmp, "repo/src/c.toml", "# mox: own a\na = 1\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("a = 0\nb = \"keep\"\n", try read(io, a, inrepo));
    const st = try Io.Dir.cwd().statFile(io, try h.liveOf("c.toml"), .{ .follow_symlinks = false });
    try std.testing.expect(st.kind == .file);
    try std.testing.expectEqualStrings("a = 1\n", try read(io, a, try h.liveOf("c.toml")));
}

test "apply partial: a user's symlink is patched through and rolled back through the same link" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own a\na = 1\n");
    const target = try h.liveOf("real-app.toml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = target, .data = "a = 1\nb = \"prog\"\n" });
    try Io.Dir.cwd().symLink(io, "real-app.toml", try h.liveOf("app.toml"), .{});
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own a\na = 2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("a = 2\nb = \"prog\"\n", try read(io, a, target));
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    try std.testing.expectEqualStrings("a = 1\nb = \"prog\"\n", try read(io, a, target));
    const st = try Io.Dir.cwd().statFile(io, try h.liveOf("app.toml"), .{ .follow_symlinks = false });
    try std.testing.expect(st.kind == .sym_link);
}

test "generated: a case-only rename of a generated file keeps the file on a case-insensitive system" {
    if (builtin.os.tag != .macos and builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"Id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("k=a\n", try read(io, a, try h.liveOf(".config/id-a.inc")));
    // A generator gone entirely while another produces the same file by case.
    try writeRepo(io, &tmp, "repo/src/.config/h.inc", "# mox: for id in \"data/ids.toml\" into \"ID-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/g.inc"));
    const r2 = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r2.rc);
    try std.testing.expectEqualStrings("k=a\n", try read(io, a, try h.liveOf(".config/ID-a.inc")));
}

test "orphans: an edited file of a gone generator is removed by a named --overwrite, or kept by a named commit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try setup(a, io, &tmp, null);
    try testutil.markState(h);
    const tmpl = "# mox: for id in \"data/ids.toml\" into \"{s}-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n";
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", try std.fmt.allocPrint(a, tmpl, .{"r"}));
    try writeRepo(io, &tmp, "state/private/.config/p.inc", try std.fmt.allocPrint(a, tmpl, .{"p"}));
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n\n[[ids]]\nslug = \"b\"\n");
    try writeRepo(io, &tmp, "state/private/data/ids.toml", "[[ids]]\nslug = \"a\"\n\n[[ids]]\nslug = \"b\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/g.inc"));
    try Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ h.state, "private", ".config", "p.inc" }));
    for ([_][]const u8{ "r-a", "r-b", "p-a", "p-b" }) |n| {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(try std.fmt.allocPrint(a, ".config/{s}.inc", .{n})), .data = "edited\n" });
    }
    const s = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(s.out, "DRIFT", try tilde(a, "~/.config/r-a.inc (its generator left the tree)")));
    try std.testing.expect(lineWith(s.out, "DRIFT", try tilde(a, "~/.config/p-a.inc (its generator left the tree)")));

    for ([_][]const u8{ "r-a", "p-a" }) |n| {
        const name = try std.fmt.allocPrint(a, "~/.config/{s}.inc", .{n});
        const r = try h.run(&.{ "mox", "apply", "--overwrite", name });
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(!exists(io, try h.liveOf(try std.fmt.allocPrint(a, ".config/{s}.inc", .{n}))));
    }
    for ([_][]const u8{ "r-b", "p-b" }) |n| {
        const name = try std.fmt.allocPrint(a, "~/.config/{s}.inc", .{n});
        const r = try h.run(&.{ "mox", "commit", "--yes", name });
        try std.testing.expectEqual(@as(u8, 0), r.rc);
        try std.testing.expect(std.mem.indexOf(u8, r.out, "its generator left the tree, so mox forgets it") != null);
        try std.testing.expectEqualStrings("edited\n", try read(io, a, try h.liveOf(try std.fmt.allocPrint(a, ".config/{s}.inc", .{n}))));
    }
    const s2 = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, s2.out, "its generator left the tree") == null);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect(exists(io, try h.liveOf(".config/r-b.inc")));
}

/// A symlink mox planted at ~/.config/c.toml, pointing into the repo, whose
/// source then became a file: `own` makes it a partial target.
fn plantedThenFile(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, own: bool) !struct { h: Harness, inrepo: []const u8 } {
    const h = try setup(a, io, tmp, null);
    const inrepo = try std.fs.path.join(a, &.{ h.repo, "shared", "c.toml" });
    try writeRepo(io, tmp, "repo/shared/c.toml", "a = 0\nb = \"keep\"\n");
    try writeRepo(io, tmp, "repo/src/.config/c.toml", inrepo);
    try writeRepo(io, tmp, "repo/.mox/attributes.toml", "[\".config/c.toml\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, tmp, "repo/src/.config/c.toml", if (own) "# mox: own a\na = 1\n" else "a = 1\n");
    try writeRepo(io, tmp, "repo/.mox/attributes.toml", "");
    return .{ .h = h, .inrepo = inrepo };
}

fn linkTarget(io: Io, a: std.mem.Allocator, path: []const u8) ![]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().readLink(io, path, &buf);
    return a.dupe(u8, buf[0..n]);
}

test "apply: a planted link behind a symlinked directory is never removed, and the file fails" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try plantedThenFile(a, io, &tmp, false);
    const h = s.h;
    // The user moves ~/.config elsewhere and links it back.
    const elsewhere = try std.fs.path.join(a, &.{ h.root, "elsewhere" });
    try Io.Dir.rename(Io.Dir.cwd(), try h.liveOf(".config"), Io.Dir.cwd(), elsewhere, io);
    try Io.Dir.cwd().symLink(io, elsewhere, try h.liveOf(".config"), .{});
    const moved = try std.fs.path.join(a, &.{ elsewhere, "c.toml" });

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, st.out, try tilde(a, "ERROR    ~/.config/c.toml (left in place: a parent directory is a symlink)")) != null);
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(dry.rc, r.rc);
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, "a parent directory is a symlink") != null);
    try std.testing.expectEqualStrings(s.inrepo, try linkTarget(io, a, moved));
    try std.testing.expectEqualStrings("a = 0\nb = \"keep\"\n", try read(io, a, s.inrepo));
    // Nothing was taken, so rollback has nothing it would refuse.
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expect(std.mem.indexOf(u8, rb.err, "ERROR") == null);
    try std.testing.expectEqualStrings(s.inrepo, try linkTarget(io, a, moved));
}

test "rollback: a planted link it puts back is drift, replaced only by --overwrite and never written through" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try plantedThenFile(a, io, &tmp, true);
    const h = s.h;
    const live = try h.liveOf(".config/c.toml");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    try std.testing.expectEqualStrings(s.inrepo, try linkTarget(io, a, live));

    // What rollback replaced, the file apply wrote, is kept in its own
    // snapshot, which a bare rollback never picks.
    const kept = std.mem.indexOf(u8, rb.out, "is kept in snapshot ") orelse return error.TestExpectedKeptSnapshot;
    const after = rb.out[kept + "is kept in snapshot ".len ..];
    const undo_id = after[0 .. std.mem.indexOfScalar(u8, after, ' ') orelse after.len];
    const sl = try h.run(&.{ "mox", "snapshot" });
    try std.testing.expect(std.mem.indexOf(u8, sl.out, "(what rolling back") != null);

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(st.out, "DRIFT", try tilde(a, "~/.config/c.toml")));
    const plain = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), plain.rc);
    try std.testing.expectEqualStrings(s.inrepo, try linkTarget(io, a, live));
    try std.testing.expectEqualStrings("a = 0\nb = \"keep\"\n", try read(io, a, s.inrepo));

    const r = try h.run(&.{ "mox", "apply", "--overwrite" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("a = 0\nb = \"keep\"\n", try read(io, a, s.inrepo));
    const kind = (try Io.Dir.cwd().statFile(io, live, .{ .follow_symlinks = false })).kind;
    try std.testing.expect(kind == .file);
    try std.testing.expectEqualStrings("a = 1\n", try read(io, a, live));

    // The kept snapshot is rolled back only when named.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback", undo_id })).rc);
}

test "rollback: a user's link it puts back reads as drift, never re-pointed or swept" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const real = try std.fs.path.join(a, &.{ h.root, "elsewhere-real" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = real, .data = "user data\n" });
    const live = try h.liveOf(".foo");
    try Io.Dir.cwd().symLink(io, real, live, .{});
    try writeRepo(io, &tmp, "repo/src/.keep", "k\n");
    try writeRepo(io, &tmp, "repo/src/.foo", try std.fs.path.join(a, &.{ h.root, "treet", "x" }));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".foo\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    try std.testing.expectEqualStrings(real, try linkTarget(io, a, live));

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(st.out, "DRIFT", try tilde(a, "~/.foo")));
    try std.testing.expectEqual(@as(u8, 1), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings(real, try linkTarget(io, a, live));

    // Its source leaves the tree: nothing of the user's is swept.
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".foo"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings(real, try linkTarget(io, a, live));
    try std.testing.expectEqualStrings("user data\n", try read(io, a, real));
}

/// Links `names`, each planted from a source naming one file, on a darwin
/// machine and on a linux one sharing the repo; then every source gains a
/// head `when os=linux`, so it composes to nothing on darwin alone.
fn gatedOffLinks(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, names: []const []const u8) !struct { h: Harness, linux: Harness, target: []const u8 } {
    const h = try testutil.setup(a, io, tmp, .{ .create_repo_src = true, .os = "darwin" });
    const linux = try (try testutil.setup(a, io, tmp, .{ .create_repo_src = true, .os = "linux" })).otherMachine("linux");
    const target = try std.fs.path.join(a, &.{ h.root, "target" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = target, .data = "t\n" });
    var attrs: std.ArrayList(u8) = .empty;
    for (names) |n| {
        try writeRepo(io, tmp, try std.fmt.allocPrint(a, "repo/src/{s}", .{n}), try std.fmt.allocPrint(a, "{s}\n", .{target}));
        try attrs.print(a, "[\"{s}\"]\nsymlink = true\n\n", .{n});
    }
    try writeRepo(io, tmp, "repo/.mox/attributes.toml", attrs.items);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try linux.run(&.{ "mox", "apply" })).rc);
    for (names) |n| {
        try writeRepo(io, tmp, try std.fmt.allocPrint(a, "repo/src/{s}", .{n}), try std.fmt.allocPrint(a, "# mox: when os=linux\n{s}\n", .{target}));
    }
    return .{ .h = h, .linux = linux, .target = target };
}

test "apply: a link mox planted is removed once its source composes to nothing, as status and the dry run say, and rollback puts it back" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try gatedOffLinks(a, io, &tmp, &.{"mylink"});
    const h = s.h;
    const live = try h.liveOf("mylink");

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), st.rc);
    try std.testing.expect(lineWith(st.out, "STALE", try tilde(a, "~/mylink")));
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would remove ~/mylink (composes to nothing)")) != null);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "1 would be removed") != null);
    try std.testing.expectEqualStrings(s.target, try linkTarget(io, a, live));

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "removed ~/mylink (composes to nothing)")) != null);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, live, .{ .follow_symlinks = false }));
    try std.testing.expect(!try testutil.hasRecord(h, live, .link));
    try std.testing.expectEqualStrings("t\n", try read(io, a, s.target));
    const gone = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), gone.rc);
    try std.testing.expect(lineWith(gone.out, "GATED", try tilde(a, "~/mylink")));

    // Where the gate holds, the link stays as it was.
    const lin = try s.linux.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), lin.rc);
    try std.testing.expect(std.mem.indexOf(u8, lin.out, try tilde(a, "unchanged ~/mylink -> ")) != null);
    try std.testing.expectEqualStrings(s.target, try linkTarget(io, a, try s.linux.liveOf("mylink")));

    // rollback puts the link back, and apply leaves it there, as it leaves a
    // restored file whose source composes to nothing.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    try std.testing.expectEqualStrings(s.target, try linkTarget(io, a, live));
    const back = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 0), back.rc);
    try std.testing.expect(lineWith(back.out, "GATED", try tilde(a, "~/mylink")));
    const again = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), again.rc);
    try std.testing.expect(std.mem.indexOf(u8, again.out, try tilde(a, "skipped ~/mylink (axis-gated off)")) != null);
    try std.testing.expectEqualStrings(s.target, try linkTarget(io, a, live));
}

test "apply: what stands where a link mox planted was is kept when its source composes to nothing, and only an edit is drift" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try gatedOffLinks(a, io, &tmp, &.{ "repointed", "file", "dir" });
    const h = s.h;
    const mine = try std.fs.path.join(a, &.{ h.root, "mine" });
    try Io.Dir.cwd().deleteFile(io, try h.liveOf("repointed"));
    try Io.Dir.cwd().symLink(io, mine, try h.liveOf("repointed"), .{});
    try Io.Dir.cwd().deleteFile(io, try h.liveOf("file"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf("file"), .data = "my own\n" });
    try Io.Dir.cwd().deleteFile(io, try h.liveOf("dir"));
    try Io.Dir.cwd().createDirPath(io, try h.liveOf("dir"));
    // A link mox never planted, where a source that never composed here points.
    try writeRepo(io, &tmp, "repo/src/never", try std.fmt.allocPrint(a, "# mox: when os=linux\n{s}\n", .{s.target}));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"repointed\"]\nsymlink = true\n\n[\"file\"]\nsymlink = true\n\n[\"dir\"]\nsymlink = true\n\n[\"never\"]\nsymlink = true\n");
    try Io.Dir.cwd().symLink(io, mine, try h.liveOf("never"), .{});

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), st.rc);
    try std.testing.expect(lineWith(st.out, "DRIFT", try tilde(a, "~/repointed")));
    try std.testing.expect(lineWith(st.out, "DRIFT", try tilde(a, "~/file")));
    try std.testing.expect(lineWith(st.out, "GATED", try tilde(a, "~/dir")));
    try std.testing.expect(lineWith(st.out, "GATED", try tilde(a, "~/never")));
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 1), dry.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "would remove") == null);
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), r.rc);
    // Each row says what stands there, on one line at the default width.
    try std.testing.expect(lineWith(r.out, try tilde(a, "~/repointed  no longer composed; re-pointed"), "overwrite: remove the link"));
    try std.testing.expect(lineWith(r.out, try tilde(a, "~/file       no longer composed; now a file"), "overwrite: remove the file"));
    try std.testing.expect(std.mem.indexOf(u8, r.out, "0 removed") != null);
    try std.testing.expectEqualStrings(mine, try linkTarget(io, a, try h.liveOf("repointed")));
    try std.testing.expectEqualStrings("my own\n", try read(io, a, try h.liveOf("file")));
    try std.testing.expect((try Io.Dir.cwd().statFile(io, try h.liveOf("dir"), .{ .follow_symlinks = false })).kind == .directory);
    try std.testing.expectEqualStrings(mine, try linkTarget(io, a, try h.liveOf("never")));

    // The drift report's own resolution removes the re-pointed link, snapshot
    // first, and touches nothing else.
    const ow = try h.run(&.{ "mox", "apply", "--overwrite", try h.liveOf("repointed") });
    try std.testing.expectEqual(@as(u8, 0), ow.rc);
    try std.testing.expect(std.mem.indexOf(u8, ow.out, try tilde(a, "removed ~/repointed (composes to nothing)")) != null);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try h.liveOf("repointed"), .{ .follow_symlinks = false }));
    try std.testing.expectEqualStrings("my own\n", try read(io, a, try h.liveOf("file")));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    try std.testing.expectEqualStrings(mine, try linkTarget(io, a, try h.liveOf("repointed")));
}

test "stale: a link whose source left the tree, and a report beside a gated link's row, read as they did" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .os = "darwin" });
    const target = try std.fs.path.join(a, &.{ h.root, "target" });
    try writeRepo(io, &tmp, "repo/src/.keep", "k\n");
    try writeRepo(io, &tmp, "repo/src/.lnk", target);
    try writeRepo(io, &tmp, "repo/src/gl", target);
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".lnk\"]\nsymlink = true\n\n[\"gl\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".lnk"));
    try Io.Dir.cwd().symLink(io, try std.fs.path.join(a, &.{ h.root, "mine" }), try h.liveOf(".lnk"), .{});
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".lnk"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\"gl\"]\nsymlink = true\n");

    // The stale sweep's row and guidance, byte for byte.
    const alone = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), alone.rc);
    try std.testing.expect(std.mem.indexOf(u8, alone.out, try tilde(a,
        \\
        \\  1 drifted, left untouched -- nothing was overwritten.
        \\
        \\    ~/.lnk  no longer composed; edited  overwrite: remove the file
        \\
        \\  take the repo's version:  mox apply --overwrite ~/.lnk
        \\  keep your edit:           mox commit ~/.lnk
        \\
    )) != null);

    // Beside a gated link's new row, the stale row keeps its text and scope
    // and the guidance is the report's usual one.
    try writeRepo(io, &tmp, "repo/src/gl", try std.fmt.allocPrint(a, "# mox: when os=linux\n{s}\n", .{target}));
    try Io.Dir.cwd().deleteFile(io, try h.liveOf("gl"));
    try Io.Dir.cwd().symLink(io, try std.fs.path.join(a, &.{ h.root, "mine2" }), try h.liveOf("gl"), .{});
    const mixed = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), mixed.rc);
    try std.testing.expect(lineWith(mixed.out, try tilde(a, "~/.lnk  no longer composed; edited "), " overwrite: remove the file"));
    try std.testing.expect(lineWith(mixed.out, try tilde(a, "~/gl    no longer composed; re-pointed  "), "overwrite: remove the link"));
    try std.testing.expect(std.mem.endsWith(u8, mixed.out,
        \\
        \\  take the repo's version:  mox apply --overwrite <path>
        \\  keep your edit:           mox commit <path>
        \\  see the full list:        mox status
        \\
    ));
}

test "stale: a record whose path is now a directory mox never wrote is forgotten once, never refused" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.keep", "k\n");
    try writeRepo(io, &tmp, "repo/src/.cfg", "c\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".cfg"));
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".cfg"));
    try Io.Dir.cwd().createDirPath(io, try h.liveOf(".cfg"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg/mine"), .data = "m\n" });

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "~/.cfg: now a directory; its record is forgotten")) != null);
    const again = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), again.rc);
    try std.testing.expect(std.mem.indexOf(u8, again.out, "now a directory") == null);
    try std.testing.expectEqualStrings("m\n", try read(io, a, try h.liveOf(".cfg/mine")));
}

const private_refusal = "is unavailable but held sources before; restore it, or run `mox private retire` to stop expecting it";

/// Every path under `root` with its bytes or link target: what a refused
/// run must leave exactly as it was.
fn fsImage(a: std.mem.Allocator, io: Io, root: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return "";
    defer dir.close(io);
    var walker = try dir.walk(a);
    defer walker.deinit();
    var lines: std.ArrayList([]const u8) = .empty;
    while (try walker.next(io)) |e| {
        const line = switch (e.kind) {
            .file => if (testutil.isMoxBinCopy(e))
                try std.fmt.allocPrint(a, "{s} (mox)", .{e.path})
            else
                try std.fmt.allocPrint(a, "{s} {s}", .{ e.path, try e.dir.readFileAlloc(io, e.basename, a, .limited(1 << 20)) }),
            .sym_link => blk: {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const n = try e.dir.readLink(io, e.basename, &buf);
                break :blk try std.fmt.allocPrint(a, "{s} -> {s}", .{ e.path, buf[0..n] });
            },
            else => try std.fmt.allocPrint(a, "{s}/", .{e.path}),
        };
        try lines.append(a, line);
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn f(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.f);
    for (lines.items) |l| {
        try out.appendSlice(a, l);
        try out.append(a, '\n');
    }
    return out.items;
}

/// Every composing command refuses with exit 2 and changes nothing.
fn expectRefused(h: Harness, a: std.mem.Allocator, io: Io) !void {
    const before_home = try fsImage(a, io, h.home);
    const before_state = try fsImage(a, io, h.state);
    for ([_][]const []const u8{
        &.{ "mox", "apply" },
        &.{ "mox", "apply", "--dry-run" },
        &.{ "mox", "status" },
        &.{ "mox", "diff" },
        &.{ "mox", "commit", "--yes" },
        &.{ "mox", "export", try std.fs.path.join(a, &.{ h.root, "out" }) },
        &.{ "mox", "mv", ".r", ".r2" },
        &.{ "mox", "remove", ".r" },
    }) |argv| {
        const r = try h.run(argv);
        if (r.rc != 2 or std.mem.indexOf(u8, r.err, private_refusal) == null) {
            std.debug.print("\n{s} {s}: rc={d}\n{s}\n", .{ argv[1], if (argv.len > 2) argv[2] else "", r.rc, r.err });
            return error.TestExpectedRefusal;
        }
    }
    try std.testing.expectEqualStrings(before_home, try fsImage(a, io, h.home));
    try std.testing.expectEqualStrings(before_state, try fsImage(a, io, h.state));
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ h.root, "out" }), .{}));
}

test "private layer: once it held sources, every composing command refuses while it is unavailable" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try testutil.markState(h);
    try writeRepo(io, &tmp, "repo/src/.r", "r\n");
    try writeRepo(io, &tmp, "repo/src/.tok", "token=abc\n");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"public\"\n");
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"Id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    try writeRepo(io, &tmp, "state/private/.pa", "pa\n");
    try writeRepo(io, &tmp, "state/private/data/ids.toml", "[[ids]]\nslug = \"public\"\n[[ids]]\nslug = \"secrethost\"\n");
    try writeRepo(io, &tmp, "state/private/.mox/attributes.toml", "[\".tok\"]\nmode = \"0600\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    // A first reader creates the lock files every later reader opens.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "status" })).rc);
    const priv = try std.fs.path.join(a, &.{ h.state, "private" });

    // Only junk left: a .DS_Store and an evicted iCloud placeholder.
    try Io.Dir.cwd().rename(priv, Io.Dir.cwd(), try std.fs.path.join(a, &.{ h.root, "away" }), io);
    try writeRepo(io, &tmp, "state/private/.DS_Store", "x");
    try writeRepo(io, &tmp, "state/private/..pa.icloud", "x");
    try expectRefused(h, a, io);
    // Empty.
    try Io.Dir.cwd().deleteTree(io, priv);
    try Io.Dir.cwd().createDirPath(io, priv);
    try expectRefused(h, a, io);
    // Absent.
    try Io.Dir.cwd().deleteTree(io, priv);
    try expectRefused(h, a, io);
    try std.testing.expectEqualStrings("k=secrethost\n", try read(io, a, try h.liveOf(".config/Id-secrethost.inc")));
    try std.testing.expectEqualStrings("pa\n", try read(io, a, try h.liveOf(".pa")));

    // Rollback warns, and doctor reports it.
    const d = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, d.out, "is unavailable but held sources before") != null);
}

test "private retire: after it, a missing private layer reads as absent again" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try testutil.markState(h);
    try writeRepo(io, &tmp, "repo/src/.r", "r\n");
    try writeRepo(io, &tmp, "state/private/.pa", "pa\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteTree(io, try std.fs.path.join(a, &.{ h.state, "private" }));
    try std.testing.expectEqual(@as(u8, 2), (try h.run(&.{ "mox", "apply" })).rc);

    const dry = try h.run(&.{ "mox", "private", "retire", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    try std.testing.expectEqual(@as(u8, 2), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "private", "retire" })).rc);
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    // The private-only file's source left the tree: removed, snapshot first.
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try h.liveOf(".pa"), .{}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    try std.testing.expectEqualStrings("pa\n", try read(io, a, try h.liveOf(".pa")));
}

test "private layer: one that never held a source is not expected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try testutil.markState(h);
    try writeRepo(io, &tmp, "repo/src/.r", "r\n");
    try writeRepo(io, &tmp, "state/private/.DS_Store", "x");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteTree(io, try std.fs.path.join(a, &.{ h.state, "private" }));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
}

test "status, diff and apply --dry-run preview a planted link's replacement as the write apply makes" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try plantedThenFile(a, io, &tmp, true);
    const h = s.h;

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, st.out, try tilde(a, "OUTDATED ~/.config/c.toml  (own 1) (replace the symlink mox planted with a file)")) != null);
    try std.testing.expect(std.mem.indexOf(u8, st.out, "DRIFT") == null);
    const d = try h.run(&.{ "mox", "diff" });
    try std.testing.expect(std.mem.indexOf(u8, d.out, "-" ++ mox.provenance.map.line_redaction ++ "\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, d.out, "+a = 1") != null);
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would replace the symlink mox planted at ~/.config/c.toml with a file")) != null);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "1 would be written") != null);
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "1 written") != null);
}

/// A whole file mox wrote at ~/.config/f, whose source then became a symlink
/// to a path outside the repo; `edit` changes the live file first.
fn writtenThenLink(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, edit: bool) !struct { h: Harness, live: []const u8, target: []const u8 } {
    const h = try setup(a, io, tmp, null);
    try writeRepo(io, tmp, "repo/src/.config/f", "written\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const live = try h.liveOf(".config/f");
    if (edit) try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "edited\n" });
    const target = try std.fs.path.join(a, &.{ h.root, "elsewhere" });
    try writeRepo(io, tmp, "repo/src/.config/f", target);
    try writeRepo(io, tmp, "repo/.mox/attributes.toml", "[\".config/f\"]\nsymlink = true\n");
    return .{ .h = h, .live = live, .target = target };
}

test "apply: a file mox wrote whose source becomes a symlink is replaced by the link, and rollback restores the file" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try writtenThenLink(a, io, &tmp, false);
    const h = s.h;

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, st.out, try tilde(a, "OUTDATED ~/.config/f (replace the file mox wrote with a symlink)")) != null);
    try std.testing.expect(std.mem.indexOf(u8, st.out, "DRIFT") == null);
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 0), dry.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would replace the file mox wrote at ~/.config/f with a symlink -> ")) != null);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "1 would be written") != null);
    try std.testing.expectEqualStrings("written\n", try read(io, a, s.live));

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expect(std.mem.indexOf(u8, r.out, try tilde(a, "replaced the file mox wrote at ~/.config/f with a symlink -> ")) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "1 written") != null);
    try std.testing.expectEqualStrings(s.target, try linkTarget(io, a, s.live));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "status" })).rc);

    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    const kind = (try Io.Dir.cwd().statFile(io, s.live, .{ .follow_symlinks = false })).kind;
    try std.testing.expect(kind == .file);
    try std.testing.expectEqualStrings("written\n", try read(io, a, s.live));
}

test "apply: an edited file mox wrote whose source becomes a symlink is drift, and --overwrite replaces it snapshot first" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try writtenThenLink(a, io, &tmp, true);
    const h = s.h;

    // Commit has no target to keep from a file, so the report offers only
    // the overwrite.
    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expectEqual(@as(u8, 1), st.rc);
    try std.testing.expect(lineWith(st.out, "DRIFT", try tilde(a, "~/.config/f")));
    try std.testing.expect(lineWith(st.out, "not a symlink", "overwrite: replace with the link"));
    try std.testing.expect(std.mem.indexOf(u8, st.out, try tilde(a, "take the repo's version:  mox apply --overwrite ~/.config/f\n")) != null);
    try std.testing.expect(std.mem.indexOf(u8, st.out, "mox commit") == null);
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expectEqual(@as(u8, 1), dry.rc);
    try std.testing.expect(std.mem.indexOf(u8, dry.out, "would replace") == null);
    const plain = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 1), plain.rc);
    try std.testing.expect(std.mem.indexOf(u8, plain.out, "mox commit") == null);
    try std.testing.expectEqualStrings("edited\n", try read(io, a, s.live));

    const r = try h.run(&.{ "mox", "apply", "--overwrite", s.live });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings(s.target, try linkTarget(io, a, s.live));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    try std.testing.expectEqualStrings("edited\n", try read(io, a, s.live));
}

test "apply: a link that cannot be removed fails that one file and the run goes on" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try plantedThenFile(a, io, &tmp, false);
    const h = s.h;
    try writeRepo(io, &tmp, "repo/src/zz.txt", "zz\n");
    const dir = try h.liveOf(".config");
    try Io.Dir.cwd().setFilePermissions(io, dir, Io.File.Permissions.fromMode(0o555), .{});
    defer Io.Dir.cwd().setFilePermissions(io, dir, Io.File.Permissions.fromMode(0o755), .{}) catch {};
    // Root may unlink anything; the case is about a refused unlink.
    if (std.c.geteuid() == 0) return error.SkipZigTest;

    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expect(r.rc != 0);
    try std.testing.expect(std.mem.indexOf(u8, r.err, try tilde(a, "~/.config/c.toml: could not remove")) != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "1 written") != null);
    try std.testing.expect(std.mem.indexOf(u8, r.out, "1 failed") != null);
    try std.testing.expectEqualStrings("zz\n", try read(io, a, try h.liveOf("zz.txt")));
    try std.testing.expectEqualStrings(s.inrepo, try linkTarget(io, a, try h.liveOf(".config/c.toml")));
}

test "apply: a dropped file that is a hard link to a managed one is forgotten, not removed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/keep.txt", "same\n");
    try writeRepo(io, &tmp, "repo/src/gone.txt", "same\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    // gone.txt becomes another name for keep.txt, then leaves the tree.
    try tmp.dir.deleteFile(io, "home/gone.txt");
    try testutil.hardLink(a, io, &tmp, "home/keep.txt", "home/gone.txt");
    try tmp.dir.deleteFile(io, "repo/src/gone.txt");

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expect(std.mem.indexOf(u8, st.out, "gone.txt") == null);
    const r = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), r.rc);
    try std.testing.expectEqualStrings("same\n", try read(io, a, try h.liveOf("gone.txt")));
    try std.testing.expectEqualStrings("same\n", try read(io, a, try h.liveOf("keep.txt")));
}

test "add --own and --disown: a live file that does not parse is refused with its location, no byte of it printed" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.keep", "");
    const live = try h.liveOf("x.toml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "a = = hunter2\n" });
    for ([_][]const u8{ "--own", "--disown" }) |flag| {
        const r = try h.run(&.{ "mox", "add", flag, "a", live });
        try std.testing.expectEqual(@as(u8, 1), r.rc);
        try std.testing.expect(std.mem.indexOf(u8, r.err, try tilde(a, "live ~/x.toml:1:5: does not parse as toml")) != null);
        try std.testing.expect(std.mem.indexOf(u8, r.err, "hunter2") == null);
    }
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, try h.srcOf("x.toml"), .{}));
}

test "rollback: the link it put back is rolled back again by its own snapshot" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try plantedThenFile(a, io, &tmp, false);
    const h = s.h;
    const live = try h.liveOf(".config/c.toml");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    const kept = std.mem.indexOf(u8, rb.out, "is kept in snapshot ") orelse return error.TestExpectedKeptSnapshot;
    const after = rb.out[kept + "is kept in snapshot ".len ..];
    const undo_id = after[0 .. std.mem.indexOfScalar(u8, after, ' ') orelse after.len];
    const back = try h.run(&.{ "mox", "rollback", undo_id });
    try std.testing.expectEqual(@as(u8, 0), back.rc);
    try std.testing.expect((try Io.Dir.cwd().statFile(io, live, .{ .follow_symlinks = false })).kind == .file);
    try std.testing.expectEqualStrings("a = 1\n", try read(io, a, live));
    try std.testing.expectEqualStrings("a = 0\nb = \"keep\"\n", try read(io, a, s.inrepo));
}

test "rollback: an entry that cannot be restored is that entry's error, and the rest are restored" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".foo"), .data = "old foo\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".bar"), .data = "old bar\n" });
    try writeRepo(io, &tmp, "repo/src/.foo", "repo foo\n");
    try writeRepo(io, &tmp, "repo/src/.bar", "repo bar\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".bar"));
    try Io.Dir.cwd().createDirPath(io, try h.liveOf(".bar"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".bar/inner"), .data = "precious\n" });

    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 1), rb.rc);
    try std.testing.expect(lineWith(rb.err, "ERROR", try tilde(a, "~/.bar (not restored:")));
    try std.testing.expectEqualStrings("old foo\n", try read(io, a, try h.liveOf(".foo")));
    try std.testing.expectEqualStrings("precious\n", try read(io, a, try h.liveOf(".bar/inner")));
    try std.testing.expect(std.mem.indexOf(u8, rb.out, "is kept in snapshot ") != null);
}

test "rollback: a link already as the snapshot has it is not counted as restored" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/t1", "1\n");
    try writeRepo(io, &tmp, "repo/t2", "2\n");
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".foo\"]\nsymlink = true\n");
    try writeRepo(io, &tmp, "repo/src/.foo", try std.fs.path.join(a, &.{ h.repo, "t1" }));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.foo", try std.fs.path.join(a, &.{ h.repo, "t2" }));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    // Back to t1 by hand: the snapshot's link is already there.
    try Io.Dir.cwd().deleteFile(io, try h.liveOf(".foo"));
    try Io.Dir.cwd().symLink(io, try std.fs.path.join(a, &.{ h.repo, "t1" }), try h.liveOf(".foo"), .{});
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expect(std.mem.indexOf(u8, rb.out, "Restored 0 file(s)") != null);
}

test "exact dir: --overwrite of a foreign directory keeps its links and empty directories for rollback" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.cfg/.mox-exact", "");
    try writeRepo(io, &tmp, "repo/src/.cfg/a", "a\n");
    const real = try std.fs.path.join(a, &.{ h.root, "real" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = real, .data = "user data\n" });
    try Io.Dir.cwd().createDirPath(io, try h.liveOf(".cfg/foreign/sub"));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = try h.liveOf(".cfg/foreign/file"), .data = "f\n" });
    try Io.Dir.cwd().symLink(io, real, try h.liveOf(".cfg/foreign/link"), .{});

    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, try h.liveOf(".cfg/foreign"), .{}));
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().readLink(io, try h.liveOf(".cfg/foreign/link"), &buf);
    try std.testing.expectEqualStrings(real, buf[0..n]);
    try std.testing.expect((try Io.Dir.cwd().statFile(io, try h.liveOf(".cfg/foreign/sub"), .{})).kind == .directory);
    try std.testing.expectEqualStrings("f\n", try read(io, a, try h.liveOf(".cfg/foreign/file")));
}

test "generated: a file of a generator where mox planted a link replaces the link, and the previews agree" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const real = try std.fs.path.join(a, &.{ h.root, "real" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = real, .data = "k=a\n" });
    try writeRepo(io, &tmp, "repo/src/.keep", "k\n");
    try writeRepo(io, &tmp, "repo/src/.config/Id-a.inc", real);
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "[\".config/Id-a.inc\"]\nsymlink = true\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try Io.Dir.cwd().deleteFile(io, try h.srcOf(".config/Id-a.inc"));
    try writeRepo(io, &tmp, "repo/.mox/attributes.toml", "");
    try writeRepo(io, &tmp, "repo/data/ids.toml", "[[ids]]\nslug = \"a\"\n");
    try writeRepo(io, &tmp, "repo/src/.config/g.inc", "# mox: for id in \"data/ids.toml\" into \"Id-<id.slug>.inc\"\nk=<id.slug>\n# mox: end\n");
    const leaf = try h.liveOf(".config/Id-a.inc");

    const st = try h.run(&.{ "mox", "status" });
    try std.testing.expect(lineWith(st.out, "OUTDATED", try tilde(a, "~/.config/Id-a.inc (replace the symlink mox planted with a file)")));
    try std.testing.expect(std.mem.indexOf(u8, st.out, "STALE") == null);
    const dry = try h.run(&.{ "mox", "apply", "--dry-run" });
    try std.testing.expect(std.mem.indexOf(u8, dry.out, try tilde(a, "would replace the symlink mox planted at ~/.config/Id-a.inc with a file")) != null);
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expect((try Io.Dir.cwd().statFile(io, leaf, .{ .follow_symlinks = false })).kind == .file);
    try std.testing.expectEqualStrings("k=a\n", try read(io, a, real));
    // Rollback puts the planted link back.
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "rollback" })).rc);
    try std.testing.expect((try Io.Dir.cwd().statFile(io, leaf, .{ .follow_symlinks = false })).kind == .sym_link);
}

test "add: a captured file that does not parse in its own format warns with its location and fixed text" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.keep", "");
    const y = try h.liveOf("c.yaml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = y, .data = "a: hunter2\na: 2\n" });
    const ry = try h.run(&.{ "mox", "add", y });
    try std.testing.expectEqual(@as(u8, 0), ry.rc);
    try std.testing.expect(std.mem.indexOf(u8, ry.err, "warning: does not parse as yaml (src/c.yaml:2:1:") != null);
    try std.testing.expect(std.mem.indexOf(u8, ry.err, "hunter2") == null);
    const t = try h.liveOf("c.toml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = t, .data = "a = 1\na = 2\n" });
    const rt = try h.run(&.{ "mox", "add", t });
    try std.testing.expect(std.mem.indexOf(u8, rt.err, "warning: does not parse as toml (src/c.toml:2:") != null);
}

test "rollback: re-patching a partial target keeps the live file in rollback's own snapshot first" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    const live = try h.liveOf("app.toml");
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = live, .data = "a = 0\nb = \"prog\"\n" });
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own a\na = 1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply", "--overwrite" })).rc);
    try writeRepo(io, &tmp, "repo/src/app.toml", "# mox: own a\na = 2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try std.testing.expectEqualStrings("a = 2\nb = \"prog\"\n", try read(io, a, live));
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    try std.testing.expectEqualStrings("a = 1\nb = \"prog\"\n", try read(io, a, live));
    const kept = std.mem.indexOf(u8, rb.out, "is kept in snapshot ") orelse return error.TestExpectedKeptSnapshot;
    const after = rb.out[kept + "is kept in snapshot ".len ..];
    const undo_id = after[0 .. std.mem.indexOfScalar(u8, after, ' ') orelse after.len];
    try std.testing.expect(try testutil.snapshotHolds(h, undo_id, "app.toml", "a = 2\nb = \"prog\"\n"));
}

test "rollback: a file whose secret mox does not store is restored with the secret filled from the file it replaces" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.netrc", "user x\n# mox: secret \"cmd:printf hunter2\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.netrc", "user y\n# mox: secret \"cmd:printf hunter2\"\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const live = try h.liveOf(".netrc");
    try std.testing.expectEqualStrings("user y\nhunter2\n", try read(io, a, live));
    const rb = try h.run(&.{ "mox", "rollback" });
    try std.testing.expectEqual(@as(u8, 0), rb.rc);
    try std.testing.expect(lineWith(rb.out, try tilde(a, "~/.netrc"), "secret slots filled from the file it replaced"));
    try std.testing.expectEqualStrings("user x\nhunter2\n", try read(io, a, live));
}

test "snapshot ids: MOX_TEST_CLOCK sets them in a -Dtest-clock build and nowhere else" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const h = try testutil.setup(a, io, &tmp, .{ .create_repo_src = true, .extra_env = &.{.{ .name = "MOX_TEST_CLOCK", .value = "1783671300" }} });
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v1\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "v2\n");
    try std.testing.expectEqual(@as(u8, 0), (try h.run(&.{ "mox", "apply" })).rc);
    const ids = try testutil.snapshotIds(h);
    try std.testing.expectEqual(@as(usize, 1), ids.len);
    // The second run's id carries the second the clock gives, with a suffix
    // when the first run took it.
    try std.testing.expectEqual(mox.state.id.takes_test_clock, std.mem.startsWith(u8, ids[0], "20260710T081500Z"));
}

test "apply: a run killed in its file phase leaves a journal the next run folds, what it displaced and wrote recorded" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    // The check hook of the last file kills mox, once, after the first file
    // replaced what was there.
    const marker = try std.fs.path.join(a, &.{ h.root, "killed" });
    try writeRepo(io, &tmp, "home/.a", "before mox\n");
    try writeRepo(io, &tmp, "repo/src/.a", "a\n");
    try writeRepo(io, &tmp, "repo/src/zz.toml", "# mox: own k\n# mox: check \"scripts/check/kill.sh\"\n[k]\nv = 1\n");
    try writeExecScript(io, &tmp, "repo/scripts/check/kill.sh", try std.fmt.allocPrint(a, "#!/bin/sh\n[ -f '{s}' ] && exit 0\ntouch '{s}'\nkill -9 $PPID\nexit 1\n", .{ marker, marker }), try std.fs.path.join(a, &.{ h.repo, "scripts", "check", "kill.sh" }));

    var env = try h.env.createMap(a);
    const killed = try runExeEnv(h, &env, &.{ "apply", "--overwrite" });
    try std.testing.expect(killed.term == .signal);
    try std.testing.expectEqualStrings("a\n", try read(io, a, try h.liveOf(".a")));
    try std.testing.expect(exists(io, marker));

    // Nothing was committed, yet a reader sees the dead run's journal folded:
    // the snapshot of what it replaced.
    try std.testing.expect((try testutil.dumpOf(h)).path(try h.liveOf(".a")) == null);
    const listed = try h.run(&.{ "mox", "snapshot" });
    const id = std.mem.trim(u8, listed.out, " \n");
    try std.testing.expect(mox.state.id.isId(id));
    const held = try h.run(&.{ "mox", "snapshot", id });
    try std.testing.expect(std.mem.indexOf(u8, held.out, ".a file ") != null);

    // The next apply finds .a as it would have written it, so only the fold
    // records what it replaced.
    const again = try h.run(&.{ "mox", "apply" });
    try std.testing.expectEqual(@as(u8, 0), again.rc);
    try std.testing.expect(try testutil.hasRecord(h, try h.liveOf(".a"), .file));
    try std.testing.expect(try testutil.hasRecord(h, try h.liveOf("zz.toml"), .owned));
    try std.testing.expect(try testutil.snapshotHolds(h, id, ".a", "before mox\n"));
    try testutil.gitTracked(io, a, h.repo);
    const doc = try h.run(&.{ "mox", "doctor" });
    try std.testing.expect(std.mem.indexOf(u8, doc.out, try std.fmt.allocPrint(a, "recovered {s}", .{id})) != null);
}

test "uninstall: at a terminal, a state it cannot open is refused before it asks anything" {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = try setup(a, io, &tmp, null);
    try writeRepo(io, &tmp, "repo/src/.zshrc", "content\n");
    try writeRepo(io, &tmp, "state/trash/20260101T000000Z/src/.old", "recoverable\n");
    try writeRepo(io, &tmp, "state/v2/current", "20260101T000000Z\n");
    try writeRepo(io, &tmp, "state/v2/gen/20260101T000000Z.json", "{\"v\":3}");
    try testutil.markState(h);
    var env = try gitEnv(h);
    try env.put("MOX_REPO", h.repo);
    try env.put("MOX_STATE_DIR", h.state);
    const exe = try builtMox(h);
    // `script` gives the command a terminal; stdin at EOF answers no.
    const argv: []const []const u8 = if (builtin.os.tag == .macos)
        &.{ "/usr/bin/script", "-q", "/dev/null", exe, "uninstall" }
    else
        &.{ "script", "-qec", try std.fmt.allocPrint(a, "'{s}' uninstall", .{exe}), "/dev/null" };
    const r = std.process.run(a, io, .{ .argv = argv, .cwd = .{ .path = h.home }, .environ_map = &env }) catch return error.SkipZigTest;
    const said = try std.mem.concat(a, u8, &.{ r.stdout, r.stderr });
    try std.testing.expect(std.mem.indexOf(u8, said, "state written by a newer mox (v3)") != null);
    try std.testing.expect(std.mem.indexOf(u8, said, "? [y/N]") == null);
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ h.state, "trash" })));
}
