//! Shared CLI-driving harness for mox's integration tests: builds an
//! isolated HOME/MOX_REPO/MOX_STATE_DIR under the test's tmp dir and runs
//! argv through mox's cli-zig dispatcher, capturing stdout/stderr/exit code.

const std = @import("std");
const builtin = @import("builtin");
const mox = @import("mox");

const Io = std.Io;

pub const repeat = mox.testutil.repeat;

pub const RunResult = struct { rc: u8, out: []const u8, err: []const u8 };

pub const Harness = struct {
    a: std.mem.Allocator,
    io: Io,
    env: mox.env.Env,
    root: []const u8,
    home: []const u8,
    repo: []const u8,
    state: []const u8,

    /// Runs `argv` (including the program name, e.g. `&.{"mox","apply"}`)
    /// through `mox.cli.app.run`. `loadContext` reads the process
    /// environment off a process-global singleton rather than a per-call
    /// parameter (see cli/app.zig), so `h.env` is installed there for the
    /// duration of this one call and restored after. Tests run
    /// single-threaded and sequentially, so this swap-and-restore is
    /// race-free.
    pub fn run(h: Harness, argv: []const []const u8) !RunResult {
        return h.runWithInput(argv, null);
    }

    /// `run`, from `cwd` rather than the isolated HOME: a command resolves a
    /// non-absolute path argument against it, so this is what places a test
    /// somewhere else in the tree.
    pub fn runIn(h: Harness, cwd: []const u8, argv: []const []const u8) !RunResult {
        return h.runFrom(cwd, argv, null);
    }

    /// `run`, with `stdin` (when non-null) scripting the command's interactive
    /// prompts: it stands in for the process's stdin and drives the command
    /// down its terminal path, so a prompt-only branch (choosing a
    /// non-default candidate) is reachable from a test.
    pub fn runWithInput(h: Harness, argv: []const []const u8, stdin: ?[]const u8) !RunResult {
        return h.runFrom(h.home, argv, stdin);
    }

    /// The isolated HOME is the default `cwd` because the process's own is the
    /// checkout the tests run from, which shares nothing with the tree a test
    /// builds. Overriding it rather than moving the process keeps that choice
    /// per-run: a cwd is process-global, and every test beside this one would
    /// see the move.
    fn runFrom(h: Harness, cwd: []const u8, argv: []const []const u8, stdin: ?[]const u8) !RunResult {
        var out_aw: Io.Writer.Allocating = .init(h.a);
        var err_aw: Io.Writer.Allocating = .init(h.a);

        const saved = mox.cli.app.environ_override;
        mox.cli.app.environ_override = h.env;
        defer mox.cli.app.environ_override = saved;

        const saved_cwd = mox.cli.app.cwd_override;
        mox.cli.app.cwd_override = cwd;
        defer mox.cli.app.cwd_override = saved_cwd;

        // A run never reaches the suite's own terminal or root: whatever
        // elevates is unattended unless a test says otherwise.
        const saved_elevation = mox.cli.app.elevation_override;
        if (saved_elevation == null) mox.cli.app.elevation_override = .unattended;
        defer mox.cli.app.elevation_override = saved_elevation;
        const saved_refresh = mox.cli.app.admin_refresh_override;
        if (saved_refresh == null) mox.cli.app.admin_refresh_override = .{ .run = noRefresh };
        defer mox.cli.app.admin_refresh_override = saved_refresh;
        // Nor the identity of the machine running the suite: every run is
        // the same machine unless a test names another.
        const saved_identity = mox.cli.app.identity_override;
        if (saved_identity == null) mox.cli.app.identity_override = .{ .known = test_identity };
        defer mox.cli.app.identity_override = saved_identity;

        var reader: Io.Reader = if (stdin) |s| .fixed(s) else undefined;
        const saved_stdin = mox.cli.app.stdin_override;
        mox.cli.app.stdin_override = if (stdin == null) null else &reader;
        defer mox.cli.app.stdin_override = saved_stdin;

        const rc = try mox.cli.app.run(h.a, h.io, argv, &mox.cli.app.command_table, &out_aw.writer, &err_aw.writer);
        return .{ .rc = rc, .out = try out_aw.toOwnedSlice(), .err = try err_aw.toOwnedSlice() };
    }

    pub fn liveOf(h: Harness, name: []const u8) ![]u8 {
        return std.fs.path.join(h.a, &.{ h.home, name });
    }

    /// `rel` is a key (`.gitconfig.d/os=darwin`), so it joins natively rather
    /// than splicing a '/'-separated tail onto a '\'-separated root.
    pub fn srcOf(h: Harness, rel: []const u8) ![]u8 {
        const native_rel = try h.a.dupe(u8, rel);
        std.mem.replaceScalar(u8, native_rel, '/', std.fs.path.sep);
        return std.fs.path.join(h.a, &.{ h.repo, "src", native_rel });
    }

    pub fn homePath(h: Harness, name: []const u8) ![]u8 {
        return mox.source.path.joinKeyOnto(h.a, h.home, name);
    }

    /// Another machine sharing this repo: its own HOME and state directory
    /// under `<root>/<name>/`.
    pub fn otherMachine(h: Harness, name: []const u8) !Harness {
        const home = try std.fs.path.join(h.a, &.{ h.root, name, "home" });
        const state = try std.fs.path.join(h.a, &.{ h.root, name, "state" });
        try Io.Dir.cwd().createDirPath(h.io, home);
        return h.withEnv(&.{ .{ .name = "HOME", .value = home }, .{ .name = "MOX_STATE_DIR", .value = state } }, home, h.repo, state);
    }

    /// This machine's state under another HOME, `home`.
    pub fn otherHome(h: Harness, home: []const u8) !Harness {
        return h.withEnv(&.{.{ .name = "HOME", .value = home }}, home, h.repo, h.state);
    }

    /// This machine applying another repo: `MOX_REPO` names `repo`.
    pub fn otherRepo(h: Harness, repo: []const u8) !Harness {
        return h.withEnv(&.{.{ .name = "MOX_REPO", .value = repo }}, h.home, repo, h.state);
    }

    fn withEnv(h: Harness, set: []const EnvPair, home: []const u8, repo: []const u8, state: []const u8) !Harness {
        const map_ptr = try h.a.create(std.process.Environ.Map);
        map_ptr.* = try h.env.createMap(h.a);
        for (set) |e| try map_ptr.put(e.name, e.value);
        var out = h;
        out.env = .{ .map = map_ptr };
        out.home = home;
        out.repo = repo;
        out.state = state;
        return out;
    }
};

fn noRefresh(_: ?*anyopaque, _: Io) void {}

/// The identity every run has unless a test names another.
pub const test_identity = "mox-test-machine";

/// `text` with each `~/...` path spelled with the platform separator, as
/// mox displays a path under home.
pub fn tilde(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    if (std.fs.path.sep == '/') return text;
    const out = try a.dupe(u8, text);
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, out, i, "~/")) |at| {
        var j = at + 1;
        while (j < out.len and std.mem.indexOfScalar(u8, " \n\t:'\"),;", out[j]) == null) : (j += 1) {
            if (out[j] == '/') out[j] = std.fs.path.sep;
        }
        i = j;
    }
    return out;
}

/// The state dump of `h`'s state directory, its flags asked of `h`'s repo
/// and HOME.
pub fn dumpOf(h: Harness) !mox.state.dump.Dump {
    return mox.state.dump.load(h.a, h.io, .{ .state_dir = h.state, .parts = &.{.{ .repo = h.repo, .home = h.home }} });
}

pub const RecordKind = enum { file, owned, link };

/// True when `h`'s state records `live` as `kind`.
pub fn hasRecord(h: Harness, live: []const u8, kind: RecordKind) !bool {
    const p = (try dumpOf(h)).path(live) orelse return false;
    return switch (kind) {
        .file => p.file != null,
        .owned => p.owned != null,
        .link => p.link != null,
    };
}

/// True when `h`'s state records any path as `kind`.
pub fn anyRecord(h: Harness, kind: RecordKind) !bool {
    for ((try dumpOf(h)).paths) |p| {
        const there = switch (kind) {
            .file => p.file != null,
            .owned => p.owned != null,
            .link => p.link != null,
        };
        if (there) return true;
    }
    return false;
}

/// The entry snapshot `id` holds for the HOME-relative `key`, or null.
pub fn snapshotEntry(h: Harness, id: []const u8, key: []const u8) !?mox.state.dump.Entry {
    for ((try dumpOf(h)).generations) |g| {
        if (std.mem.eql(u8, g.id, id)) return mox.state.dump.entryOf(g, key);
    }
    return null;
}

/// True when snapshot `id` holds `content` for the HOME-relative `key`.
pub fn snapshotHolds(h: Harness, id: []const u8, key: []const u8, content: []const u8) !bool {
    const e = (try snapshotEntry(h, id, key)) orelse return false;
    const hash = e.sha256 orelse return false;
    return std.mem.eql(u8, &hash, &mox.apply.applied.contentHashHex(content));
}

/// The ids of the snapshots `h`'s state holds, oldest first.
pub fn snapshotIds(h: Harness) ![]const []const u8 {
    return (try dumpOf(h)).ids(h.a);
}

/// Mark `h`'s state directory as mox's, as a run that made it would have,
/// for a test that puts files there before its first command.
pub fn markState(h: Harness) !void {
    try mox.state.marker.mark(h.a, h.io, h.state);
}

/// The id `current` names in `h`'s state.
pub fn currentId(h: Harness) ![]const u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(h.io, try std.fs.path.join(h.a, &.{ h.state, "v2", "current" }), h.a, .limited(4096));
    const line = std.mem.trim(u8, bytes, " \n");
    return line[0 .. std.mem.indexOfScalar(u8, line, ' ') orelse line.len];
}

/// Rewrite the current generation of `h`'s state through `edit`, as a
/// damaged store would hold it.
pub fn editCurrent(h: Harness, edit: *const fn (std.mem.Allocator, *mox.state.generation.Generation, []const u8) anyerror!void, live: []const u8) !void {
    const store = try mox.state.Store.init(h.a, h.state);
    var g = (try mox.state.recovery.readGeneration(h.a, h.io, store, try currentId(h), null)).?;
    try edit(h.a, &g, live);
    try mox.state.recovery.writeGeneration(h.a, h.io, store, g);
}

/// Make `h`'s state what an earlier mox left: generation `id`, version 2,
/// current, with `paths` and `displaced` as its maps' members, JSON in
/// which `{part}` stands for this run's part.
pub fn earlierState(h: Harness, id: []const u8, paths: []const u8, displaced: []const u8) !void {
    try earlierGeneration(h, id, null, paths, displaced);
    try Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ h.state, "v2", "current" }), .data = try std.fmt.allocPrint(h.a, "{s}\n", .{id}) });
}

/// Write generation `id`, version 2, as an earlier mox wrote it, with
/// `parent`, and `paths` and `displaced` as in `earlierState`; `current`
/// is left as it is.
pub fn earlierGeneration(h: Harness, id: []const u8, parent: ?[]const u8, paths: []const u8, displaced: []const u8) !void {
    try markState(h);
    const part = try mox.state.draft.partOf(h.a, h.io, h.repo, h.home);
    const hex = try h.a.dupe(u8, &part.hex);
    const parent_json = if (parent) |p| try std.fmt.allocPrint(h.a, "\"{s}\"", .{p}) else "null";
    const gen = try std.fmt.allocPrint(h.a, "{{\"v\":2,\"id\":\"{s}\",\"parent\":{s},\"kind\":\"apply\",\"run_kind\":\"apply\",\"undoes\":null,\"parts\":{{\"{s}\":{{\"repo\":\"{s}\",\"home\":\"{s}\"}}}},\"flags\":{{}},\"paths\":{{{s}}},\"residue\":{{}},\"generators\":{{}},\"displaced\":{{{s}}}}}\n", .{
        id,
        parent_json,
        hex,
        try mox.apply.applied.pctEncode(h.a, part.info.repo),
        try mox.apply.applied.pctEncode(h.a, part.info.home),
        try std.mem.replaceOwned(u8, h.a, paths, "{part}", hex),
        try std.mem.replaceOwned(u8, h.a, displaced, "{part}", hex),
    });
    const gen_dir = try std.fs.path.join(h.a, &.{ h.state, "v2", "gen" });
    try Io.Dir.cwd().createDirPath(h.io, gen_dir);
    try Io.Dir.cwd().writeFile(h.io, .{ .sub_path = try std.fs.path.join(h.a, &.{ gen_dir, try std.fmt.allocPrint(h.a, "{s}.json", .{id}) }), .data = gen });
}

/// True when the filesystem holding `dir` folds case, as macOS and Windows
/// volumes do by default.
pub fn foldsCase(h: Harness, dir: []const u8) !bool {
    const probe = try std.fs.path.join(h.a, &.{ dir, "CaseProbe" });
    try Io.Dir.cwd().writeFile(h.io, .{ .sub_path = probe, .data = "" });
    defer Io.Dir.cwd().deleteFile(h.io, probe) catch {};
    Io.Dir.cwd().access(h.io, try std.fs.path.join(h.a, &.{ dir, "caseprobe" }), .{}) catch return false;
    return true;
}

/// An earlier mox's record of a link at `live` to `target`, planted from
/// the source keyed `key`, as a member of `earlierState`'s `paths`.
pub fn earlierLink(h: Harness, live: []const u8, key: []const u8, target: []const u8, rolled_back: bool) ![]const u8 {
    return std.fmt.allocPrint(h.a, "\"{s}\":{{\"part\":\"{{part}}\",\"source_key\":\"{s}\",\"kind\":\"link\",\"link\":{{\"target\":\"{s}\",\"rolled_back\":{}}}}}", .{
        try mox.state.generation.encodeKey(h.a, live),
        key,
        try mox.apply.applied.pctEncode(h.a, target),
        rolled_back,
    });
}

/// `out` with the harness's temporary directory written as `<tmp>`, its full
/// path in either separator and then its random name, so a short needle
/// cannot match a path in it by chance, wherever the checkout lives.
pub fn withoutTmpPath(h: Harness, out: []const u8) ![]const u8 {
    const spellings = [_][]const u8{
        h.root,
        try std.mem.replaceOwned(u8, h.a, h.root, "\\", "/"),
        try std.mem.replaceOwned(u8, h.a, h.root, "/", "\\"),
        std.fs.path.basename(h.root),
    };
    var s = out;
    for (spellings) |p| s = try std.mem.replaceOwned(u8, h.a, s, p, "<tmp>");
    return s;
}

/// True when `e`, walked from a state directory, is the copy of the running
/// mox that `moxBinDir` keeps there on Windows. Under test that copy is the
/// test binary, which holds every literal the tests spell.
pub fn isMoxBinCopy(e: Io.Dir.Walker.Entry) bool {
    const rs = mox.apply.run_scripts;
    if (rs.bin_entry_kind != .file or e.kind != .file) return false;
    return std.mem.eql(u8, e.basename, rs.bin_entry_name) and
        std.mem.eql(u8, std.fs.path.dirname(e.path) orelse "", rs.bin_dir_name);
}

/// True when any file under `root` contains `needle`, or any symlink under it
/// has `needle` in its target. Used to assert that nothing of a machine reaches
/// the shared repo -- git stores a symlink as a blob whose content is the raw
/// target string, so a target carries a value into a commit exactly as a file
/// body does. Targets are read, never resolved.
pub fn containsAnywhere(a: std.mem.Allocator, io: Io, root: []const u8, needle: []const u8) bool {
    var dir = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var walker = dir.walk(a) catch return false;
    defer walker.deinit();
    while (walker.next(io) catch null) |entry| {
        switch (entry.kind) {
            .file => {
                const content = dir.readFileAlloc(io, entry.path, a, .limited(1 << 20)) catch continue;
                if (std.mem.indexOf(u8, content, needle) != null) return true;
            },
            .sym_link => {
                var buf: [std.fs.max_path_bytes]u8 = undefined;
                const n = dir.readLink(io, entry.path, &buf) catch continue;
                if (std.mem.indexOf(u8, buf[0..n], needle) != null) return true;
            },
            else => {},
        }
    }
    return false;
}

/// A second name `new` for the file at `old`, both relative to `tmp`. std's
/// `Io.Dir.hardLink` answers OperationUnsupported on Windows, whose file
/// systems link all the same, so there the link is made by CreateHardLinkW.
pub fn hardLink(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, old: []const u8, new: []const u8) !void {
    if (builtin.os.tag != .windows) return Io.Dir.hardLink(tmp.dir, old, tmp.dir, new, io, .{});
    const cwd = try std.process.currentPathAlloc(io, a);
    const base = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const old_w = try std.unicode.wtf8ToWtf16LeAllocZ(a, try windowsPath(a, base, old));
    const new_w = try std.unicode.wtf8ToWtf16LeAllocZ(a, try windowsPath(a, base, new));
    if (!CreateHardLinkW(new_w, old_w, null).toBool()) return error.HardLinkFailed;
}

fn windowsPath(a: std.mem.Allocator, base: []const u8, sub: []const u8) ![]const u8 {
    const joined = try std.fs.path.join(a, &.{ base, sub });
    std.mem.replaceScalar(u8, joined, '/', '\\');
    return joined;
}

extern "kernel32" fn CreateHardLinkW(
    lpFileName: [*:0]const u16,
    lpExistingFileName: [*:0]const u16,
    lpSecurityAttributes: ?*anyopaque,
) callconv(.winapi) std.os.windows.BOOL;

pub const EnvPair = struct { name: []const u8, value: []const u8 };

pub const SetupOpts = struct {
    editor: ?[]const u8 = null,
    /// Which variable names the home directory, or null to name it in neither.
    /// A Windows machine commonly sets only `USERPROFILE`, so the lookup order
    /// is pinned here rather than left to depend on which runner builds this.
    home_var: ?[]const u8 = "HOME",
    /// Extra environment entries visible to the command under test (e.g. a
    /// value an `env:` secret URI resolves).
    extra_env: []const EnvPair = &.{},
    /// lifecycle_test.zig's fixtures assume `repo/src` exists up front;
    /// apply_test.zig/commit_test.zig create it themselves per-test (some
    /// exercise the "source tree not found" path), so this defaults off.
    create_repo_src: bool = false,
    /// Pins the machine's os/arch axis regardless of the build target, so a
    /// fixture that reasons about os-gated configurations is hermetic across
    /// runners. Null leaves the host's real value.
    os: ?[]const u8 = null,
    arch: ?[]const u8 = null,
};

/// Make `repo` a git working tree with every file committed, so doctor's
/// tracked-source check runs and finds nothing untracked. git runs under a
/// synthetic environment that reads no config of the operator's; a step
/// that fails fails the test, and only a git that cannot be spawned skips it.
pub fn gitTracked(io: Io, a: std.mem.Allocator, repo: []const u8) !void {
    var map = std.process.Environ.Map.init(a);
    try map.put("PATH", std.testing.environ.getAlloc(a, "PATH") catch "");
    try map.put("HOME", repo);
    const no_config = try std.fmt.allocPrint(a, "{s}.no-gitconfig", .{repo});
    try map.put("GIT_CONFIG_GLOBAL", no_config);
    try map.put("GIT_CONFIG_SYSTEM", no_config);
    if (@import("builtin").os.tag == .windows) {
        try map.put("PATHEXT", std.testing.environ.getAlloc(a, "PATHEXT") catch "");
        try map.put("SystemRoot", std.testing.environ.getAlloc(a, "SystemRoot") catch "");
        try map.put("ComSpec", std.testing.environ.getAlloc(a, "ComSpec") catch "");
    }
    const steps = [_][]const []const u8{
        &.{ "git", "init", "-q", repo },
        &.{ "git", "-C", repo, "add", "-A" },
        &.{ "git", "-C", repo, "-c", "user.name=mox test", "-c", "user.email=mox-test@example.invalid", "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", "fixture" },
    };
    for (steps) |argv| {
        const r = std.process.run(a, io, .{ .argv = argv, .environ_map = &map }) catch |e| switch (e) {
            error.FileNotFound => return error.SkipZigTest,
            else => return e,
        };
        switch (r.term) {
            .exited => |code| if (code != 0) return error.GitFixtureStepFailed,
            else => return error.GitFixtureStepFailed,
        }
    }
}

pub fn setup(a: std.mem.Allocator, io: Io, tmp: *std.testing.TmpDir, opts: SetupOpts) !Harness {
    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const home = try std.fs.path.join(a, &.{ root, "home" });
    const repo = try std.fs.path.join(a, &.{ root, "repo" });
    const state = try std.fs.path.join(a, &.{ root, "state" });
    try tmp.dir.createDirPath(io, "home");
    if (opts.create_repo_src) try tmp.dir.createDirPath(io, "repo/src");

    var map = std.process.Environ.Map.init(a);
    // mox spawns git with the environment it was itself given, so a synthetic
    // one still has to be able to FIND git. PATH is the only entry carried
    // over from the real environment; everything else stays isolated, which is
    // what keeps a test's git off the operator's ~/.gitconfig (and so off
    // their commit signing and credential helpers).
    try map.put("PATH", std.testing.environ.getAlloc(a, "PATH") catch "");
    // A fixture repo is a git working tree only when a test makes it one:
    // git must not discover the checkout the suite itself runs inside.
    try map.put("GIT_CEILING_DIRECTORIES", root);
    if (@import("builtin").os.tag == .windows) {
        // Resolving a bare `git` to `git.exe` is PATHEXT's job, and much of
        // Windows' own process startup wants SystemRoot. A synthetic
        // environment that omits them cannot spawn anything at all.
        try map.put("PATHEXT", std.testing.environ.getAlloc(a, "PATHEXT") catch "");
        try map.put("SystemRoot", std.testing.environ.getAlloc(a, "SystemRoot") catch "");
        try map.put("ComSpec", std.testing.environ.getAlloc(a, "ComSpec") catch "");
    }
    if (opts.home_var) |v| try map.put(v, home);
    try map.put("USER", "tester");
    // Windows has no gethostname(); `machine.state.capture` reads COMPUTERNAME
    // from this same isolated environ instead, so it must be seeded here too,
    // or every test's hostname_fallback would spuriously flip true there.
    try map.put("COMPUTERNAME", "TESTHOST");
    try map.put("MOX_REPO", repo);
    try map.put("MOX_STATE_DIR", state);
    if (opts.editor) |e| try map.put("EDITOR", e);
    if (opts.os) |os| try map.put("MOX_OS", os);
    if (opts.arch) |arch| try map.put("MOX_ARCH", arch);
    for (opts.extra_env) |e| try map.put(e.name, e.value);
    // The Env borrows the map, so it must outlive this call.
    const map_ptr = try a.create(std.process.Environ.Map);
    map_ptr.* = map;

    return .{ .a = a, .io = io, .env = .{ .map = map_ptr }, .root = root, .home = home, .repo = repo, .state = state };
}

const testing = std.testing;

// Canaries: confirm the cli-zig-driven Harness.run reproduces the old
// dispatcher's command-body output byte-for-byte on a few representative
// paths (an env-sensitive read command, a not-found error, and an invalid-
// input error) before trusting it for the full apply/commit/lifecycle
// suites' 88 call sites.

test "canary: mox status against an empty isolated repo reports source-tree-not-found on stderr, rc 1" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const h = try setup(a, testing.io, &tmp, .{});
    const got = try h.run(&.{ "mox", "status" });
    try testing.expectEqual(@as(u8, 1), got.rc);
    try testing.expectEqualStrings("", got.out);
    const want_src_dir = try std.fs.path.join(a, &.{ h.repo, "src" });
    const want = try std.fmt.allocPrint(a, "mox status: source tree not found at {s}\n", .{want_src_dir});
    try testing.expectEqualStrings(want, got.err);
}

test "canary: mox add against a path that does not exist reports not-found on stderr, rc 1" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const h = try setup(a, testing.io, &tmp, .{});
    const missing = try h.homePath("nope.txt");
    const got = try h.run(&.{ "mox", "add", missing });
    try testing.expectEqual(@as(u8, 1), got.rc);
    try testing.expectEqualStrings("", got.out);
    // Human output names a path the way a human reads it, contracted to `~`.
    const want = try std.fmt.allocPrint(a, "mox add: ~{c}nope.txt: not found\n", .{std.fs.path.sep});
    try testing.expectEqualStrings(want, got.err);
}

test "canary: mox secret with an invalid URI reports the parse error on stderr, rc 1" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const h = try setup(a, testing.io, &tmp, .{});
    const got = try h.run(&.{ "mox", "secret", "not-a-uri" });
    try testing.expectEqual(@as(u8, 1), got.rc);
    try testing.expectEqualStrings("", got.out);
    try testing.expect(std.mem.startsWith(u8, got.err, "mox secret: invalid URI: "));
}
