const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli");
const app = @import("app.zig");
const lock_mod = @import("lock.zig");
const tty = @import("tty.zig");
const style = @import("style.zig");
const drift_report = @import("drift_report.zig");
const mox = @import("../root.zig");
const scope = @import("scope.zig");
const edit = @import("edit.zig");
const fileops = @import("fileops.zig");
const display = @import("display.zig");
const state_cli = @import("state.zig");
const State = mox.state.Draft;

pub const Spec = struct {
    dry_run: cli.Flag(.{ .help = "report only, write nothing" }),
    overwrite: cli.Flag(.{ .help = "overwrite drifted files" }),
    skip_scripts: cli.Flag(.{ .help = "compose and write files, run no scripts; also installs no packages" }),
    defaults: cli.Flag(.{ .help = "never prompt: bind each unbound fact's default, decline the rest" }),
    color: cli.Opt(style.ColorFlag, .{ .default = "auto", .value_name = "color", .help = "auto|always|never" }),
    paths: cli.Rest(.{ .help = "limit to these files (default: all)", .complete = .{ .dynamic = "managed-file" } }),
};

pub fn run(ctx: *app.Ctx, a: cli.Args(Spec)) anyerror!u8 {
    if (try attributesFailure(ctx, "mox apply")) return 2;
    return applyImpl(ctx, a.overwrite, a.dry_run, a.skip_scripts, a.defaults, a.color orelse .auto, a.paths, null);
}

/// `machine.state.captureWith`, reporting a `ReservedFactName` (a custom fact
/// or `data/facts.toml` row colliding with a reserved axis or built-in
/// field) or a malformed `data/facts.toml` row the same way `mox facts` does,
/// instead of letting the bare error name reach main's generic handler --
/// apply is where users actually hit this, not just `mox facts`. Null return
/// means the caller already reported and should fail the run; any other
/// error still propagates.
fn captureOrReport(ctx: *app.Ctx, env: mox.env.Env, repo_dir: []const u8, private_dir: []const u8) !?mox.machine.state.MachineState {
    var diag: mox.machine.diag.Diag = .{};
    const facts_path = ctx.context.?.paths.facts_path;
    return mox.machine.state.captureWith(ctx.alloc, ctx.io, env, repo_dir, private_dir, .{ .diag = &diag }) catch |e| switch (e) {
        error.ReservedFactName => {
            try ctx.err.print("mox apply: {s}: {s}\n", .{ facts_path, diag.capture() orelse "a fact name collides with a reserved axis name" });
            return null;
        },
        error.ReservedFactsRowName => {
            try ctx.err.print("mox apply: {s}\n", .{
                diag.capture() orelse "a fact name collides with a reserved axis name",
            });
            return null;
        },
        error.TomlParseError => {
            try ctx.err.print("mox apply: cannot parse {s}: not valid TOML\n", .{facts_path});
            return null;
        },
        error.IsDir => {
            try ctx.err.print("mox apply: cannot read {s}: is a directory\n", .{facts_path});
            return null;
        },
        error.StreamTooLong => {
            try ctx.err.print("mox apply: cannot read {s}: larger than the 64 KiB a facts file may be\n", .{facts_path});
            return null;
        },
        error.MalformedFactsRow => {
            try ctx.err.print("mox apply: {s}\n", .{
                diag.capture() orelse "a data/facts.toml row is malformed",
            });
            return null;
        },
        error.AccessDenied, error.PermissionDenied => {
            try ctx.err.print("mox apply: cannot read {s}\n", .{facts_path});
            return null;
        },
        else => return e,
    };
}

/// The line under a `compose failed` report that says what to do about the
/// errors a user can act on; apply and export print the same one.
pub fn explainComposeError(w: *std.Io.Writer, prefix: []const u8, e: anyerror) !void {
    switch (e) {
        error.NotRepresentableInJson => try w.print("{s}:   JSON has no inf or nan: store a finite number, or a TOML string to emit a string\n", .{prefix}),
        error.UnknownShell => try w.print("{s}:   accepted shells: fish, zsh, bash, powershell\n", .{prefix}),
        error.ReservedAxisName => try w.print("{s}:   \"path\" is a reserved axis name; the path= axis no longer exists\n", .{prefix}),
        error.SecretEmpty => try w.print("{s}:   the backend answered with nothing; refusing to write an empty credential over a working one (check the entry exists and is populated)\n", .{prefix}),
        error.InlineDirectiveWithOverlay => try w.print("{s}:   an inline directive in a file merged from .d/ overlays is only a comment there: gate the content with an overlay instead, or keep the file single-layer\n", .{prefix}),
        error.WhenOnReplaceFrom => try w.print("{s}:   `replace from` already picks its fragment by the axes in the region's filenames, so a `when` on it would decide nothing: name the axes on the fragments instead, or gate with `replace \"<path>\" when <axis>`\n", .{prefix}),
        error.OverlayOnTextFile => try w.print("{s}:   a text file has no layer merge to fold an axis-named .d/ overlay into, so that layer would compose nowhere: move its content into a `<name>.d/<region>/` fragment a region directive picks, or gate it with `when <axis>`\n", .{prefix}),
        error.OverlayOnGenerator => try w.print("{s}:   a generator's own path never materializes, so an axis-named .d/ overlay beside it would compose nowhere: gate the loop itself with `for ... when <axis>`, or move the per-machine part into the data source\n", .{prefix}),
        else => {},
    }
}

/// Walk the source tree, reporting a structural failure (a malformed
/// ownership declaration, an invalid `.mox/attributes.toml` entry, a
/// reserved or malformed overlay axis tuple, ...) with the offending file
/// rather than a bare error name. Shared by the up-front
/// `discovery.tree_error` check (before the interview or any script has run)
/// and the compose pass's own walk, so both report the same failure the same
/// way. Null return means the caller already reported and should fail the
/// run; any other error still propagates.
pub fn walkTreeOrReport(ctx: *app.Ctx, cmd: []const u8, src_dir: []const u8, home: []const u8) !?mox.source.tree.ManagedTree {
    var walk_diag: mox.source.tree.Diag = .{};
    return mox.source.tree.walkDiag(ctx.alloc, ctx.io, src_dir, home, &walk_diag) catch |e| switch (e) {
        error.FileNotFound => {
            try ctx.err.print("{s}: source tree not found at {s}\n", .{ cmd, src_dir });
            try ctx.err.writeAll("Run 'mox init' first.\n");
            return null;
        },
        error.OwnOnSeedOnce,
        error.OwnOnGenerator,
        error.OwnAndDisown,
        error.OwnPathOverlap,
        error.InvalidOwnPath,
        error.InvalidCheckDirective,
        error.CheckWithoutOwnership,
        => {
            try ctx.err.print("{s}: ownership declaration: {s}: {s}\n", .{
                cmd,
                walk_diag.capture() orelse "?",
                mox.apply.owned.ownDiagText(e),
            });
            return null;
        },
        error.TomlParseError,
        => {
            try ctx.err.print("{s}: {s}\n", .{ cmd, try mox.source.attributes.parseFailure(ctx.alloc, ctx.io, ctx.context.?.paths.repo_dir) });
            return null;
        },
        error.ReservedAxisName => {
            try ctx.err.print("{s}: overlay filename: {s}: \"path\" is a reserved axis name; the path= axis no longer exists\n", .{
                cmd,
                walk_diag.capture() orelse "?",
            });
            return null;
        },
        error.InvalidEntry => {
            try ctx.err.print("{s}: overlay filename: {s}: malformed axis tuple\n", .{
                cmd,
                walk_diag.capture() orelse "?",
            });
            return null;
        },
        else => return e,
    };
}

/// The apply pipeline, callable with explicit flags so `mox init --apply` can
/// run it right after a clone. `run` is the thin CLI wrapper over it. `paths`
/// limits the run to those managed files (empty: every file); when non-empty
/// the `.mox-exact` prune sweep is skipped entirely, since it reasons about
/// the whole tree and a scoped apply must touch only the named files.
///
/// Non-interactive: apply never prompts. It writes every clean file, skips
/// every drifted one (no write, no snapshot, no record), and reports the
/// drift set at the end. `force` (`--overwrite`) writes through drift instead
/// of skipping it, scoped to `paths` when given. Returns 0 (clean), 1 (drift
/// was skipped, or a package is astray or removed, and needs a decision), or
/// 2 (a genuine failure -- see the exit-code split in `applyPass`). `held` is
/// a keepalive the caller already holds a sudo credential with (`init`'s
/// Command Line Tools install); a bootstrap that elevates runs on it instead
/// of asking again, and the caller stops it.
pub fn applyImpl(ctx: *app.Ctx, force: bool, dry_run: bool, skip_scripts_arg: bool, defaults: bool, color: style.ColorFlag, paths: []const []const u8, held: ?*mox.packages.admin.Keepalive) anyerror!u8 {
    if (try privateRefusal(ctx, "mox apply")) return 2;
    return applyPass(ctx, force, dry_run, skip_scripts_arg, defaults, color, paths, held);
}

fn applyPass(
    ctx: *app.Ctx,
    force: bool,
    dry_run: bool,
    skip_scripts_arg: bool,
    defaults_only: bool,
    color: style.ColorFlag,
    paths: []const []const u8,
    held: ?*mox.packages.admin.Keepalive,
) anyerror!u8 {
    const context = ctx.context.?;
    // What a run ended by a signal says it was in the middle of begins with
    // this.
    mox.machine.job.run_name = "mox apply";
    // Skip setup scripts (also implied by --dry-run) for fast, side-effect-
    // free file-only applies; scripts may install packages or hit the network.
    const skip_scripts = dry_run or skip_scripts_arg;

    // Lock contention exits with the error code, not the drift code: another
    // apply must finish or be cleared first, not a decision the user resolves.
    const lk = switch (try lock_mod.acquireForCommand(ctx, "apply", 2)) {
        .lock => |l| l,
        .exit => |rc| return rc,
    };
    defer lk.release();
    const st = (try state_cli.open(ctx, .{ .run_kind = .apply, .writes = !dry_run, .locked = true })) orelse return 2;
    // Every exit after the first write commits what the run did.
    defer _ = state_cli.commit(ctx, st, .{}) catch false;
    if (!dry_run and try mox.private.layer.holdsSource(ctx.alloc, ctx.io, context.paths.private_dir)) try st.notePrivate();

    // Composing from a work tree stopped mid-merge would write its conflict
    // markers into live files and run setup scripts from a half-applied
    // revision. Refuse whatever put the repo there -- mox update, a hand-run
    // git pull, a rebase left open in another terminal.
    if (try mox.source.vcs.inProgress(ctx.alloc, ctx.io, context.paths.repo_dir)) |operation| {
        try ctx.err.print(
            "mox apply: {s} is part-way through a {s}; finish or abort it first (a conflicted source composes its markers into live files)\n",
            .{ context.paths.repo_dir, operation },
        );
        return 2;
    }

    // Stale check-hook staging holds candidate cleartext (a crash skipped
    // the deferred cleanup); sweep before anything composes so a leftover
    // never survives past this run.
    mox.apply.run_scripts.sweepCheckDirs(ctx.alloc, ctx.io, context.paths.state_dir);

    // The facts interview below reads scripted stdin (a test) or a real
    // terminal; apply itself never prompts, so nothing else touches this.
    const scripted_input = if (builtin.is_test) app.stdin_override else null;
    var stdin_buf: [4096]u8 = undefined;
    var stdin_reader: std.Io.File.Reader = .initStreaming(.stdin(), ctx.io, &stdin_buf);
    const shared_stdin: *std.Io.Reader = scripted_input orelse &stdin_reader.interface;

    // Every drifted unit this run skips (or, under `force`, overwrites through
    // -- collected here just the same, since a scoped `--overwrite` may still
    // leave OTHER paths drifted). Printed as one deterministic report at the
    // end; never fed anywhere mid-run, so ordering never depends on flush
    // timing.
    var units: std.ArrayList(mox.apply.drift.Unit) = .empty;
    // Generators already folded into one `generated_set` unit this run, so a
    // second drifted leaf (or a prune/orphan refusal) under the same
    // generator does not add a second row.
    var reported_generators: std.StringHashMap(void) = .init(ctx.alloc);

    var m_state = (try captureOrReport(ctx, context.env, context.paths.repo_dir, context.paths.private_dir)) orelse return 2;
    var bindings_map = try mox.machine.bindings.fromMachineState(ctx.alloc, m_state);
    var live_ctx: mox.dsl.resolver.Resolver.Live = m_state.liveResolver(&bindings_map);
    var bindings: mox.dsl.resolver.Resolver = .{ .live = &live_ctx };
    for (m_state.skipped_fact_keys) |k| {
        try ctx.err.print("mox apply: facts.toml: {s}: {s}; ignored\n", .{ k.name, k.reason });
    }
    if (m_state.hostname_fallback) {
        try ctx.err.writeAll("mox apply: hostname could not be determined; using \"unknown\"\n");
    }
    if (m_state.username_fallback) {
        try ctx.err.writeAll("mox apply: username could not be determined; using \"unknown\"\n");
    }
    if (try mox.machine.state.extrasNotice(ctx.alloc, ctx.io, m_state.xdg_config_home)) |notice| {
        try ctx.err.print("mox apply: {s}\n", .{notice});
    }
    if (try mox.machine.state.schemaLeftoverNotice(ctx.alloc, ctx.io, context.paths.repo_dir)) |notice| {
        try ctx.err.print("mox apply: {s}\n", .{notice});
    }

    // Config-space discovery: every custom fact ("dimension") the repo's own
    // sources consume, replacing the deleted hand-maintained schema file.
    // Structural anomalies (a malformed capture/needs name, a reserved
    // `# mox: default`) are loud per-site diagnostics, never a swallowed
    // failure; `discover` itself has no blanket catch, so an actual
    // OOM/IO-class error here propagates like any other.
    const discovery = try mox.machine.dimensions.discover(ctx.alloc, ctx.io, context.paths.repo_dir, context.paths.private_dir);
    try mox.machine.dimensions.writeDiagnostics(ctx.err, "mox apply: ", discovery.diagnostics, discovery.default_diagnostics);
    // A structurally invalid source tree must fail here, before the interview
    // persists anything and before scripts/pre runs a single script: neither
    // is safe to act on a repo the walk cannot even validate. Re-walking with
    // a diagnostic is the same cost `discover` already paid to learn
    // `tree_error` was non-null, so this is not new work on the healthy path.
    if (discovery.tree_error != null) {
        const src_dir = try std.fs.path.join(ctx.alloc, &.{ context.paths.repo_dir, "src" });
        _ = (try walkTreeOrReport(ctx, "mox apply", src_dir, m_state.home)) orelse return 2;
    }

    // Facts interview: resolve every eligible unbound dimension, persist the
    // answers, and re-capture so this apply already composes with them.
    // Interactive on a real terminal (or scripted stdin in a test); `mox
    // apply --defaults` never prompts and binds each dimension's agreed
    // default (or declines it); `--dry-run` and a plain non-interactive run
    // never persist -- there is no global refusal here, only a report: a
    // script that actually needs an unresolved fact is the script-contract
    // check's problem to block, not this pass's to refuse wholesale.
    const interactive_interview = (scripted_input != null or tty.isInteractive(0)) and !dry_run;
    const interview_mode: mox.machine.interview.Mode = blk: {
        if (dry_run) break :blk .report_only;
        if (defaults_only) break :blk .defaults;
        if (interactive_interview) break :blk .{ .interactive = .{ .input = shared_stdin, .out = ctx.out } };
        break :blk .report_only;
    };
    const interview = try mox.machine.interview.walkDimensions(ctx.alloc, discovery.dimensions, &bindings, interview_mode);
    if (interview.answers.len > 0) {
        try mox.machine.interview.persist(ctx.alloc, ctx.io, context.paths.facts_path, interview.answers);
        m_state = (try captureOrReport(ctx, context.env, context.paths.repo_dir, context.paths.private_dir)) orelse return 2;
        bindings_map = try mox.machine.bindings.fromMachineState(ctx.alloc, m_state);
        live_ctx = m_state.liveResolver(&bindings_map);
    }
    try mox.machine.interview.writeUnboundNotice(ctx.err, "mox apply: ", interview.unbound);

    var secret_cache = mox.secret.cache.Cache.init(ctx.alloc);
    const secrets: mox.compose.catB.SecretCtx = .{ .env = context.env, .cache = &secret_cache };
    st.secrets = &secret_cache;

    // Setup scripts inherit mox's environment plus MOX_REPO/MOX_STATE_DIR/
    // MOX_HOME and every fact as MOX_FACT_<UPPERCASE_NAME>, so a bootstrap
    // script can branch on the same facts that gate the file layer.
    //
    // `data/facts.toml`'s declared rows (for a derived fact's remediation
    // text) are stable for the whole run -- a repo file, not machine state --
    // so this loads once; `script_env`/`contracts` below are rebuilt after
    // every re-capture: a post-script must see a pre-script's fresh facts,
    // both as env and for its own availability check.
    const derived_rows = try mox.machine.derived_facts.declaredRows(ctx.alloc, ctx.io, context.paths.repo_dir, context.paths.private_dir);
    var script_env: std.process.Environ.Map = undefined;
    var contracts: mox.apply.run_scripts.Contracts = undefined;
    // Threaded through every `refreshScriptStage` call so its unrepresentable-
    // fact notice prints once per run, not once per re-capture, when the
    // skipped set does not change.
    var notified_skipped: []const []const u8 = &.{};
    var notified_mox_bin = false;
    var mox_bin_dir: ?[]const u8 = null;
    try refreshScriptStage(ctx, context, m_state, discovery, derived_rows, &script_env, &contracts, &notified_skipped, &notified_mox_bin, &mox_bin_dir, !dry_run);

    // Resolved once per apply run (not per checked partial file): an
    // unparseable override would otherwise warn once per file checked.
    const check_timeout_ms = mox.apply.run_scripts.checkTimeoutMs(&script_env, ctx.err);

    // $MOX_PATH: a private per-run file every setup script
    // gets, for naming an install directory mox would otherwise never see
    // (neither $PATH nor this repo's data/paths.toml registry). Created empty up front --
    // dies with the run, same private-temp-area treatment as the
    // MOX_CHECK_FILE/MOX_CHECK_DIR staging below.
    const mox_path_file = try mox.apply.mox_path.filePath(ctx.alloc, context.paths.state_dir);
    try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = mox_path_file, .data = "" });
    defer std.Io.Dir.cwd().deleteFile(ctx.io, mox_path_file) catch {};
    try script_env.put("MOX_PATH", mox_path_file);
    var mox_path_reader: mox.apply.mox_path.Reader = .{ .path = mox_path_file };
    // Every directory named via $MOX_PATH so far this run: threaded into
    // check hooks below, which build their own env map straight from
    // `context.env` rather than sharing `script_env`, so they see the same
    // widened PATH later setup scripts do.
    var mox_path_dirs: std.ArrayList([]const u8) = .empty;

    // Pre-stage scripts run before any file compose+write. Used for
    // bootstrap (package install, mise/brew/scoop setup, etc.). Scripts
    // run on every apply; expensive work is guarded inside the script via
    // `mox trigger`.
    const pre_dir = try std.fs.path.join(ctx.alloc, &.{ context.paths.repo_dir, "scripts", "pre" });
    const pre_result = if (skip_scripts)
        mox.apply.run_scripts.Result{}
    else
        try mox.apply.run_scripts.runStage(ctx.alloc, ctx.io, pre_dir, "scripts/pre", &bindings, &script_env, &contracts, ctx.out, ctx.err);

    // A pre-script may install a tool or create a directory a `data/facts.toml`
    // row derives a fact from, or publish a directory through $MOX_PATH.
    // Re-capture so the package gates, the files, and every later script
    // see the machine as the pre stage left it, not as it began -- the
    // first-apply staleness the design exists to eliminate. `script_env`/
    // `contracts` are rebuilt in lockstep: a post-script must see and be
    // judged against exactly the facts this re-capture just bound, not the
    // pre-stage's stale projection.
    var recapture: Recapture = .{
        .ctx = ctx,
        .context = context,
        .discovery = discovery,
        .derived_rows = derived_rows,
        .m_state = &m_state,
        .bindings_map = &bindings_map,
        .live_ctx = &live_ctx,
        .script_env = &script_env,
        .contracts = &contracts,
        .notified_skipped = &notified_skipped,
        .notified_mox_bin = &notified_mox_bin,
        .mox_bin_dir = &mox_bin_dir,
        .mox_path_file = mox_path_file,
        .mox_path_reader = &mox_path_reader,
        .mox_path_dirs = &mox_path_dirs,
        .refresh_bin = !dry_run,
    };
    if (pre_result.ran > 0) {
        if (!try recapture.run()) return 2;
    }

    // Packages ride the same gate as setup scripts: both mutate the machine
    // beyond its files, and a run that asked for neither (`--skip-scripts`,
    // or a path-scoped apply that names files) installs nothing.
    const pkg_counts = if (skip_scripts_arg or paths.len > 0)
        PackageCounts{}
    else
        try applyPackages(ctx, context, &bindings, dry_run, &script_env, &mox_path_dirs, held);

    // A failed batch may have landed some of its rows, so the machine is
    // re-read after any attempt, not only after a clean success; an installer
    // that ran changed the machine even with no row to install, and even
    // where the manager it was fetched for is still not there.
    if (pkg_counts.installed > 0 or pkg_counts.attempted > 0 or pkg_counts.landed > 0 or pkg_counts.bootstrap_ran > 0) {
        if (!try recapture.run()) return 2;
    }
    // $MOX_PATH additions named since the last fold: into this run's probe
    // search space and into PATH for every later script and check hook.
    try foldMoxPathAdditions(ctx, &mox_path_reader, m_state, &script_env, &mox_path_dirs, mox_bin_dir);

    const src_dir = try std.fs.path.join(ctx.alloc, &.{ context.paths.repo_dir, "src" });
    const base_tree = (try walkTreeOrReport(ctx, "mox apply", src_dir, m_state.home)) orelse return 2;

    const tree = (try mergePrivate(ctx, "mox apply", base_tree)) orelse return 2;

    const ruleset = try mox.source.ignore.load.load(ctx.alloc, ctx.io, context.paths.repo_dir, &bindings, &m_state);
    const home = m_state.home;

    const scoped = paths.len > 0;
    var files: []const mox.source.tree.ManagedFile = tree.files;
    // A named path whose source left the tree is judged by the stale sweep
    // alone; every other named path must be managed.
    var stale_named: std.StringHashMap(void) = .init(ctx.alloc);
    // A named file of a generator that left the tree, with that generator.
    var orphan_named: std.StringHashMap([]const u8) = .init(ctx.alloc);
    if (scoped) {
        const cands = try mox.apply.stale.candidatesOf(ctx.alloc, st, home, tree);
        var tree_live: std.StringHashMap(void) = .init(ctx.alloc);
        for (tree.files) |f| try tree_live.put(f.live_path, {});
        var managed_paths: std.ArrayList([]const u8) = .empty;
        for (paths) |p| {
            const live = edit.liveTarget(ctx.alloc, home, context.cwd, p) catch {
                try managed_paths.append(ctx.alloc, p);
                continue;
            };
            if (fileops.findByLive(tree, live) != null) {
                try managed_paths.append(ctx.alloc, p);
            } else if (try scope.generatorProducing(ctx.alloc, ctx.io, tree.files, &bindings, &m_state, secrets, live)) |gen| {
                try ctx.err.print("mox apply: {f}: not managed; {f} generates it, so name that file to apply it\n", .{ display.of(live, home), display.of(gen.live_path, home) });
                return 2;
            } else if (mox.apply.stale.at(cands, live) != null) {
                try stale_named.put(live, {});
            } else if (try mox.apply.generated.orphanGeneratorOf(ctx.alloc, st, &tree_live, live)) |m| {
                try orphan_named.put(live, m);
            } else try managed_paths.append(ctx.alloc, p);
        }
        var diag: scope.Diag = .{};
        files = scope.filterTree(ctx.alloc, ctx.io, tree.files, home, context.cwd, managed_paths.items, &diag) catch |e| switch (e) {
            error.NotManaged => {
                try ctx.err.print("mox apply: {s}: not managed\n", .{diag.capture().?});
                if (diag.captureResolved()) |r|
                    try ctx.err.print("mox apply:   looked for {f}\n", .{display.of(r, home)});
                return 2;
            },
            error.OutOfMemory => return e,
            else => |f| {
                _ = try edit.reportTarget(ctx.err, "mox apply", diag.capture().?, f);
                return 2;
            },
        };
    }

    var counts: Counts = .{};
    // Drift the classifier could not scope to a `Unit` -- a foreign entry in
    // a `.mox-exact` directory, an orphaned generator's leaf -- still counts
    // toward `counts.drift` (the exit code) but names no path for a report
    // row; threaded to the renderer separately so exit 1 always carries a
    // stdout explanation even when nothing here got its own row.
    var unrowed_drift: usize = 0;

    var snapshotted = false;

    // Every live path a generator produces this apply: added to the exact-sweep
    // managed set (so a generated leaf is not swept as unmanaged) and used to
    // detect a rendered path colliding with another producer.
    var produced: std.StringHashMap(void) = .init(ctx.alloc);
    // Regular managed targets, for the generator collision check.
    var regular_live: std.StringHashMap(void) = .init(ctx.alloc);
    for (files) |f| try regular_live.put(f.live_path, {});
    // Every generator seen this run (succeeded or failed), so pruning and
    // recording produced sets happen AFTER all generators have composed.
    // This makes the keep set global and order-independent instead of
    // "producers seen so far".
    var gen_states: std.ArrayList(GenState) = .empty;
    var compose_failed: std.ArrayList([]const u8) = .empty;

    // A tombstone that matches nothing here is reported before any record
    // changes, so this run's own sweep cannot hide it.
    if (!scoped) for (try mox.apply.stale.unmatchedTombstones(ctx.alloc, st, tree)) |u|
        try printUnmatched(ctx.out, u, home);

    // A broken attributes entry no source claims may be a mistyped
    // tombstone: its path is an error, never a source that left the tree.
    if (!scoped) for (tree.entry_errors) |e| {
        try ctx.err.print("  ERROR   {f} ({s})\n", .{ display.of(e.live_path, home), e.err });
        counts.fail += 1;
    };
    for (files) |file| {
        // Every line about this file names it the way a human reads it; the
        // real path is still what gets composed, snapshotted, and written.
        const shown = try display.alloc(ctx.alloc, file.live_path, home);
        // A head declaration the walk could not honor is this file's error
        // alone; everything else still applies.
        if (file.head_error.len > 0) {
            try ctx.err.print("  ERROR   {s} ({s})\n", .{ shown, file.head_error });
            counts.fail += 1;
            continue;
        }
        // A record names its live path on one line.
        if (std.mem.indexOfScalar(u8, file.live_path, '\n') != null) {
            try ctx.err.print("  ERROR   {s} (a live path holding a newline cannot be recorded)\n", .{shown});
            counts.fail += 1;
            try compose_failed.append(ctx.alloc, file.live_path);
            continue;
        }

        // A GENERATOR (`for ... into`) fans out to N files instead of writing
        // its own path. Each output flows through the SAME per-file write path
        // as a normal file. Pruning the prior set and recording the produced
        // set are deferred to a second pass against the global keep set below.
        if (try applyGenerator(ctx, st, file, &bindings, &m_state, secrets, force, dry_run, &units, &reported_generators, &counts, &snapshotted, &produced, &regular_live, &gen_states, &ruleset, home)) continue;

        // A tracked source matching an ignore rule (itself or a containing
        // directory) is never composed or written.
        const rel = try mox.source.path.liveKeyRelToHome(ctx.alloc, home, file.live_path);
        if (ruleset.isPathIgnored(rel, false)) {
            try ctx.out.print("  skipping {s} (ignored)\n", .{shown});
            continue;
        }

        // Seed-once files (recorded in `.mox/attributes.toml`) are written only
        // when the live path is absent. An existing one is left exactly as the
        // user has it and is never composed, drift-checked, or recorded.
        if (file.create_once) {
            const present = blk: {
                std.Io.Dir.cwd().access(ctx.io, file.live_path, .{}) catch break :blk false;
                break :blk true;
            };
            if (present) {
                counts.unchanged += 1;
                try ctx.out.print("  present {s} (seed-once)\n", .{shown});
                continue;
            }
        }

        var prov: std.ArrayList(mox.provenance.map.Segment) = .empty;
        var diag: mox.compose.interp.Diag = .{};
        const composed = mox.compose.composeFileTracked(ctx.alloc, ctx.io, file, &bindings, &m_state, secrets, &prov, &diag) catch |e| {
            if (e == error.FormatViolation) {
                const rep_ = mox.compose.validate.splitReport(diag.capture() orelse "?");
                try ctx.err.print("  ERROR   {s} ({s})\n", .{ shown, rep_.head });
                try mox.compose.validate.writeMore(ctx.err, rep_.more);
            } else {
                try ctx.err.print("mox apply: {s}: compose failed: {s}\n", .{ shown, @errorName(e) });
                try explainComposeError(ctx.err, "mox apply", e);
                if (diag.capture()) |cap|
                    try ctx.err.print("mox apply:   failing item: {s}\n", .{cap});
            }
            counts.fail += 1;
            // A file that fails to compose is undecided this run: it may be a
            // generator with a transient syntax slip, and the orphan sweep
            // must not treat its produced set as abandoned.
            try compose_failed.append(ctx.alloc, file.live_path);
            continue;
        };

        if (composed) |bytes| {
            if (file.is_symlink) {
                const link = try mox.provenance.map.linkTarget(ctx.alloc, bytes, prov.items);
                const target = link.target;
                const secret_target = mox.provenance.map.hasSecret(link.segments);
                // Every value resolved so far, the link's own among them.
                const shown_target = try mox.provenance.shapes.linkShown(ctx.alloc, target, link.segments, try secret_cache.values(ctx.alloc));
                // A record the composition matches takes its mark before any
                // rule below reads it.
                if (!dry_run) try st.remarkLink(file.live_path, target, secret_target);

                // Inspect the live path WITHOUT following the link, so an
                // existing regular file / dir / different symlink is protected
                // by the same drift + snapshot guard regular files get.
                const site = mox.apply.applied.inspectSymSite(ctx.io, ctx.alloc, file.live_path);
                const recorded = st.readSymlink(file.live_path);
                const written = try mox.apply.removable.writtenFile(ctx.alloc, ctx.io, st, context.paths.home, file.live_path);
                const disposition = mox.apply.drift.symlinkDisposition(site, recorded, target, written != null);

                if (disposition == .unchanged) {
                    counts.unchanged += 1;
                    if (!dry_run) try st.recordLink(file.live_path, target, link.segments, file.source_base_path);
                    try ctx.out.print("  unchanged {s} -> {s}\n", .{ shown, shown_target });
                    continue;
                }
                if (disposition == .drift and !force) {
                    counts.drift += 1;
                    if (mox.apply.drift.symlink(file.live_path, site, recorded, target, written != null)) |u| try units.append(ctx.alloc, u);
                    continue;
                }
                if (dry_run) {
                    counts.ok += 1;
                    if (written != null) {
                        try ctx.out.print("  would replace the file mox wrote at {s} with a symlink -> {s}\n", .{ shown, shown_target });
                    } else try ctx.out.print("  would symlink {s} -> {s}\n", .{ shown, shown_target });
                    switch (site) {
                        .other => {
                            const live = written orelse snapshotContentForSite(ctx.io, ctx.alloc, file.live_path, site);
                            if (try st.droppedOf(file.live_path, try st.copyOf(file.live_path, live), .link)) |x|
                                try state_cli.printDropped(ctx.out, display.of(file.live_path, context.paths.home), x, context.paths.home, true);
                        },
                        .symlink => try noteLinkNotKept(ctx, file.live_path, try st.linkNotKeptAs(file.live_path, target, secret_target)),
                        .directory => for (try mox.apply.snapshot.treeLinks(ctx.alloc, ctx.io, file.live_path)) |l|
                            try noteLinkNotKept(ctx, l.live, try st.linkNotKept(l.live)),
                        .absent => {},
                    }
                    continue;
                }
                if (site == .directory) {
                    // Snapshot the whole directory tree before deleting it: a
                    // descendant with no recoverable byte representation (a
                    // fifo/socket/device, or an unreadable entry) refuses the
                    // replace with nothing touched, rather than destroying a
                    // tree `mox rollback` could only partially restore.
                    if (!try replaceLive(ctx, st, file.live_path, shown, .tree, .{}, &counts, &snapshotted)) continue;
                    if (std.fs.path.dirname(file.live_path)) |parent| {
                        std.Io.Dir.cwd().createDirPath(ctx.io, parent) catch {};
                    }
                    const planting = if (secret_target) try st.notePlanting(file.live_path, .{ .sha256 = mox.apply.applied.linkHash(target), .secret = true }) else null;
                    std.Io.Dir.cwd().symLink(ctx.io, target, file.live_path, .{}) catch |e| {
                        if (planting) |p| try st.unnotePlanting(file.live_path, p);
                        try ctx.err.print("mox apply: {s}: symlink failed: {s}\n", .{ shown, @errorName(e) });
                        counts.fail += 1;
                        continue;
                    };
                    try st.recordLink(file.live_path, target, link.segments, file.source_base_path);
                    counts.ok += 1;
                    try ctx.out.print("  symlinked {s} -> {s} (directory backed up)\n", .{ shown, shown_target });
                    continue;
                }
                // Snapshot whatever is there before destroying it, and refuse
                // the replace if the snapshot cannot be taken.
                if (disposition != .fresh_write and site != .absent) {
                    // A live symlink is snapshotted AS a symlink so rollback
                    // restores a link, not a file holding the target text.
                    // The file mox wrote is replaced only while it still
                    // holds the bytes judged unedited.
                    const snap: mox.apply.live_remove.Snap, const expect: ?[]const u8 = if (written) |judged| .{ .{ .file = judged }, judged } else switch (site) {
                        .symlink => |old_target| .{ .{ .link = old_target }, null },
                        else => .{ .{ .file = snapshotContentForSite(ctx.io, ctx.alloc, file.live_path, site) }, null },
                    };
                    if (!try replaceLive(ctx, st, file.live_path, shown, snap, .{ .expect = expect, .next = .link }, &counts, &snapshotted)) continue;
                }

                if (std.fs.path.dirname(file.live_path)) |parent| {
                    std.Io.Dir.cwd().createDirPath(ctx.io, parent) catch {};
                }
                const planting = if (secret_target) try st.notePlanting(file.live_path, .{ .sha256 = mox.apply.applied.linkHash(target), .secret = true }) else null;
                std.Io.Dir.cwd().symLink(ctx.io, target, file.live_path, .{}) catch |e| {
                    if (planting) |p| try st.unnotePlanting(file.live_path, p);
                    try ctx.err.print("mox apply: {s}: symlink failed: {s}\n", .{ shown, @errorName(e) });
                    counts.fail += 1;
                    continue;
                };
                try st.recordLink(file.live_path, target, link.segments, file.source_base_path);
                counts.ok += 1;
                if (written != null) {
                    try ctx.out.print("  replaced the file mox wrote at {s} with a symlink -> {s}\n", .{ shown, shown_target });
                } else try ctx.out.print("  symlinked {s} -> {s}\n", .{ shown, shown_target });
            } else if (file.own_paths.len > 0) {
                if (!try dropPlantedLink(ctx, st, file.live_path, dry_run, force, &units, &counts, &snapshotted)) continue;
                try applyPartialFile(ctx, st, .{
                    .file = file,
                    .bytes = bytes,
                    .prov_items = prov.items,
                    .manager_secret = diag.manager_secret,
                    .force = force,
                    .dry_run = dry_run,
                    .skip_scripts = skip_scripts,
                    .units = &units,
                    .check_timeout_ms = check_timeout_ms,
                    .extra_path_dirs = mox_path_dirs.items,
                    .mox_bin_dir = mox_bin_dir,
                    .source_key = file.source_base_path,
                }, &counts, &snapshotted);
            } else {
                if (!try dropPlantedLink(ctx, st, file.live_path, dry_run, force, &units, &counts, &snapshotted)) continue;
                try applyRegularFile(ctx, st, .{
                    .source_key = file.source_base_path,
                    .live_path = file.live_path,
                    .bytes = bytes,
                    .prov_items = prov.items,
                    .manager_secret = diag.manager_secret,
                    .mode = file.mode,
                    .mode_explicit = file.mode_explicit,
                    .create_once = file.create_once,
                    .units = &units,
                    .force = force,
                    .dry_run = dry_run,
                }, &counts, &snapshotted);
            }
        } else {
            try omitFile(ctx, st, file, &bindings, force, dry_run, &units, &counts, &snapshotted);
        }
    }

    // The GLOBAL keep/protected set, computed ONCE after every generator has
    // composed and written, so it does not depend on walk order: every current
    // generator output, every regular managed target, and every FAILED
    // generator's PRIOR leaves. A transient compose failure must delete nothing
    // -- its old files stay both on disk (protected here from the exact sweep)
    // and tracked (its produced set is left intact below). A leaf handed from
    // one generator to another is owned by whichever produces it this run, so
    // the generator that dropped it never prunes it.
    var keep_set: std.StringHashMap(void) = .init(ctx.alloc);
    {
        var rit = regular_live.keyIterator();
        while (rit.next()) |p| try keep_set.put(p.*, {});
        var pit = produced.keyIterator();
        while (pit.next()) |p| try keep_set.put(p.*, {});
        for (gen_states.items) |g| {
            if (g.succeeded) continue;
            for (g.prior) |leaf| try keep_set.put(leaf, {});
        }
    }

    // Every path a generator's produced set lists, before this run rewrites or
    // drops any: the stale-record sweep below never touches one.
    const produced_leaves = try st.allLeaves();
    const tree_links = try mox.apply.stale.managedLinks(ctx.alloc, tree.files);
    var kept_list: std.ArrayList([]const u8) = .empty;
    var kept_it = keep_set.keyIterator();
    while (kept_it.next()) |k| try kept_list.append(ctx.alloc, k.*);
    const kept_inodes = try mox.apply.stale.inodesOf(ctx.alloc, ctx.io, kept_list.items);

    // Second pass: prune each SUCCEEDED generator's dropped leaves against the
    // global keep, then record its current set. A failed generator prunes
    // nothing and keeps its old produced set. `mute_drift_message` suppresses
    // the per-leaf DRIFT line: a refused, still-in-tree generator folds into
    // the ONE `generated_set` unit below instead of a per-leaf row.
    for (gen_states.items) |g| {
        if (!g.succeeded) continue;
        const prune = try mox.apply.generated.pruneStale(ctx.alloc, ctx.io, .{
            .st = st,
            .home = context.paths.home,
            .force = force,
            .dry_run = dry_run,
            .mute_drift_message = true,
            .links = &tree_links,
            .kept_inodes = &kept_inodes,
        }, g.prior, &keep_set, ctx.out, ctx.err);
        counts.removed += prune.removed;
        if (prune.removed > 0 and !dry_run) snapshotted = true;
        counts.fail += prune.error_refused;
        // Counted once per generator, not once per refused-prune leaf, to
        // match the ONE unit this folds into below.
        if (prune.drift_refused > 0 and !reported_generators.contains(g.live_path)) {
            try reported_generators.put(g.live_path, {});
            try units.append(ctx.alloc, mox.apply.drift.generatedSet(g.live_path));
            counts.drift += 1;
        }
        if (!dry_run) try st.setProduced(g.live_path, g.current, g.source_key);
    }

    // The sweeps below remove files whose source left the tree. A run that
    // could not judge or write every file -- scoped, or with any failure so
    // far -- sweeps nothing: a failure at a moved path must not remove the
    // old path's file before the new one is written.
    const sweep_ok = blk: {
        if (scoped or counts.fail > 0 or compose_failed.items.len > 0) break :blk false;
        for (files) |f| if (f.head_error.len > 0) break :blk false;
        for (gen_states.items) |g| if (!g.succeeded) break :blk false;
        break :blk true;
    };
    const released_live = try mox.apply.stale.releasedSet(ctx.alloc, tree.released);

    // Third pass: sweep the generators that left the tree (source
    // deleted outside `mox remove`, or the file no longer parses as a
    // generator). Known = every walked generator this run, succeeded or
    // failed, plus any file with a head error (its nature is undecided this
    // run). Never on a scoped apply -- an unwalked generator is not an
    // orphan. An orphaned generator has no live entry in the managed-file
    // tree to scope an `--overwrite <path>` to, so its drift-class refusals
    // count toward the exit code but do not add a report row; the existing
    // per-leaf message (kept, unmuted) is the only place this surfaces.
    if (sweep_ok) {
        var scan: mox.apply.generated.OrphanScan = .init(ctx.alloc);
        var kit = keep_set.keyIterator();
        while (kit.next()) |p| try scan.kept(p.*);
        for (gen_states.items) |g| try scan.walked(g.live_path);
        for (files) |f| if (f.head_error.len > 0) try scan.walked(f.live_path);
        for (compose_failed.items) |p| try scan.walked(p);
        const orphan_opts = try orphanOptions(ctx, st, tree, &ruleset, force, dry_run);
        const plan = try mox.apply.generated.planOrphans(ctx.alloc, ctx.io, orphan_opts, &scan);
        const swept = try mox.apply.generated.sweepOrphans(ctx.alloc, ctx.io, orphan_opts, plan, ctx.out, ctx.err);
        counts.removed += swept.removed;
        if (swept.removed > 0 and !dry_run) snapshotted = true;
        counts.fail += swept.error_refused;
        counts.drift += swept.drift_refused;
        unrowed_drift += swept.drift_refused;
    }
    // A full run sweeps every stale path but removes an edited one only when
    // a scoped run names it; a scoped run sweeps only the stale paths it names.
    if (orphan_named.count() > 0 and counts.fail == 0) {
        var opts = try orphanOptions(ctx, st, tree, &ruleset, force, dry_run);
        opts.keep = &keep_set;
        opts.kept_inodes = &kept_inodes;
        var oit = orphan_named.iterator();
        while (oit.next()) |e| {
            const res = try mox.apply.generated.removeNamedLeaf(ctx.alloc, ctx.io, opts, e.value_ptr.*, e.key_ptr.*, ctx.out, ctx.err);
            counts.removed += res.removed;
            if (res.removed > 0 and !dry_run) snapshotted = true;
            counts.fail += res.error_refused;
            if (res.drift_refused > 0) {
                counts.drift += res.drift_refused;
                try units.append(ctx.alloc, mox.apply.drift.vanished(e.key_ptr.*));
            }
        }
    }
    if (sweep_ok or (stale_named.count() > 0 and counts.fail == 0)) {
        var tree_keep: std.StringHashMap(void) = .init(ctx.alloc);
        for (tree.files) |f| try tree_keep.put(f.live_path, {});
        for (produced_leaves) |leaf| try tree_keep.put(leaf, {});
        var pit = produced.keyIterator();
        while (pit.next()) |p| try tree_keep.put(p.*, {});
        try sweepStale(ctx, st, .{
            .keep = &tree_keep,
            .tree = tree.files,
            .released = &released_live,
            .ruleset = &ruleset,
            .force = force and scoped,
            .only = if (scoped) &stale_named else null,
            .dry_run = dry_run,
        }, &units, &counts, &snapshotted);
    }
    if (!scoped) try warnUnmatchedEntries(ctx, ctx.out, tree, &produced);
    if (!scoped and !dry_run) try mox.apply.stale.markTombstones(st, tree.released);

    // Exact-directory sweep: after every managed file is written, remove live
    // entries in `.mox-exact` directories that mox did not produce. The global
    // keep set is the managed set: a generated leaf (current, or a failed
    // generator's prior) is protected and never swept. An exact-dir entry has
    // no kind in the classifier's taxonomy and no scopeable path in the
    // managed-file tree, so a foreign file refused here counts toward the
    // exit code but, like an orphaned generator, does not add a report row.
    var exact_result = mox.apply.exact.Result{};
    if (!scoped and tree.exact_dirs.len > 0) {
        var managed_live: std.ArrayList([]const u8) = .empty;
        var kit = keep_set.keyIterator();
        while (kit.next()) |p| try managed_live.append(ctx.alloc, p.*);
        exact_result = try mox.apply.exact.enforce(
            ctx.alloc,
            ctx.io,
            tree.exact_dirs,
            managed_live.items,
            .{
                .st = st,
                .home = context.paths.home,
                .force = force,
                .dry_run = dry_run,
                .links = &tree_links,
            },
            ctx.out,
            ctx.err,
            &ruleset,
            context.paths.home,
        );
        counts.removed += exact_result.removed;
        if (exact_result.removed > 0 and !dry_run) snapshotted = true;
        counts.fail += exact_result.error_refused;
        counts.drift += exact_result.drift_refused;
        unrowed_drift += exact_result.drift_refused;
    }

    var prune_keep: ?usize = null;
    if (snapshotted) {
        prune_keep = blk: {
            const v = context.env.get(ctx.alloc, "MOX_SNAPSHOT_RETENTION") orelse break :blk @as(usize, 10);
            const parsed = std.fmt.parseInt(usize, v, 10) catch parse_err: {
                try ctx.err.print("mox apply: MOX_SNAPSHOT_RETENTION={s}: not an integer; using default (10)\n", .{v});
                break :parse_err 10;
            };
            // Never prune below 1: this run just took a snapshot, and deleting
            // it in the same apply would leave the write non-rollbackable.
            break :blk @max(@as(usize, 1), parsed);
        };
    }
    // The commit point: every record is in before the post-stage scripts.
    if (!try state_cli.commit(ctx, st, .{ .prune_keep = prune_keep })) return 2;

    // Post-stage scripts run after all files are written. Used for
    // service reloads, theme cache rebuilds, fish_update_completions, etc.
    const post_dir = try std.fs.path.join(ctx.alloc, &.{ context.paths.repo_dir, "scripts", "post" });
    const post_result = if (skip_scripts)
        mox.apply.run_scripts.Result{}
    else
        try mox.apply.run_scripts.runStage(ctx.alloc, ctx.io, post_dir, "scripts/post", &bindings, &script_env, &contracts, ctx.out, ctx.err);
    // $MOX_PATH additions the post stage named: no script or check hook runs
    // after this in the same apply, but folding them in keeps the run's
    // bookkeeping (probe search space, PATH) consistent regardless of stage.
    try foldMoxPathAdditions(ctx, &mox_path_reader, m_state, &script_env, &mox_path_dirs, mox_bin_dir);

    if (dry_run) {
        try ctx.out.print(
            "\nDry run: {d} would be written, {d} would be removed, {d} unchanged, {d} skipped, {d} drifted, {d} failed; scripts not run\n",
            .{ counts.ok, counts.removed, counts.unchanged, counts.skip, counts.drift, counts.fail },
        );
        if (pkg_counts.in_use) {
            // The failures a plan can already have -- a probe that did not
            // answer, a row whose absent manager cannot be bootstrapped -- are
            // the plan's own, so they are counted here as the real run counts
            // its own. A plan that says only what it would install reads clean
            // to anyone not watching stderr.
            if (pkg_counts.would_bootstrap > 0) {
                try ctx.out.print(
                    "Packages: {d} would be installed, {d} failed, after bootstrapping {d} manager(s)",
                    .{ pkg_counts.would, pkg_counts.failed, pkg_counts.would_bootstrap },
                );
            } else {
                try ctx.out.print(
                    "Packages: {d} would be installed, {d} failed",
                    .{ pkg_counts.would, pkg_counts.failed },
                );
            }
            if (pkg_counts.astray > 0) try ctx.out.print(", {d} astray", .{pkg_counts.astray});
            if (pkg_counts.removed > 0) try ctx.out.print(", {d} removed", .{pkg_counts.removed});
            if (pkg_counts.unchecked > 0) try ctx.out.print(", {d} unchecked", .{pkg_counts.unchecked});
            try ctx.out.writeAll("\n");
        }
    } else {
        try ctx.out.print(
            "\nApplied: {d} written, {d} removed, {d} unchanged, {d} skipped, {d} drifted, {d} failed; scripts: {d} ran, {d} skipped, {d} failed, {d} blocked, {d} declined\n",
            .{
                counts.ok,                                counts.removed,                             counts.unchanged,
                counts.skip,                              counts.drift,                               counts.fail,
                pre_result.ran + post_result.ran,         pre_result.skipped + post_result.skipped,   pre_result.failed + post_result.failed,
                pre_result.blocked + post_result.blocked, pre_result.declined + post_result.declined,
            },
        );
        if (pkg_counts.in_use) {
            try ctx.out.print("Packages: {d} installed, {d} failed", .{ pkg_counts.installed, pkg_counts.failed });
            // A marked row is neither installed nor failed, and calling it
            // installed would say mox put a package on a machine that already
            // had it. What the mark left behind is the adapter's to say and
            // differs by manager -- apt, dnf, pacman and brew record who asked
            // for the package, winget records nothing -- so the summary says
            // only what holds for every one of them, and the per-row messages
            // say the rest.
            if (pkg_counts.marked > 0) try ctx.out.print(
                ", {d} already on the machine",
                .{pkg_counts.marked},
            );
            if (pkg_counts.astray > 0) try ctx.out.print(", {d} astray", .{pkg_counts.astray});
            if (pkg_counts.removed > 0) try ctx.out.print(", {d} removed", .{pkg_counts.removed});
            if (pkg_counts.unchecked > 0) try ctx.out.print(", {d} unchecked", .{pkg_counts.unchecked});
            if (pkg_counts.attempted > 0) try ctx.out.print(
                " ({d} row(s) in failed batches may have landed)",
                .{pkg_counts.attempted},
            );
            if (pkg_counts.landed > 0) try ctx.out.print(
                " ({d} row(s) in failed batches landed)",
                .{pkg_counts.landed},
            );
            try ctx.out.writeAll("\n");
        }
    }

    const sty = style.Style{ .on = style.enabled(
        tty.isInteractive(1),
        context.env.get(ctx.alloc, "NO_COLOR") != null,
        color,
    ) };
    try drift_report.render(ctx.alloc, ctx.out, units.items, .{
        .written = if (dry_run) null else counts.ok,
        .unrowed = unrowed_drift,
        .home = m_state.home,
        .sty = sty,
        .width = tty.terminalWidth(80),
    });

    // A blocked script (its fact contract could not be resolved), a compose
    // failure, an unwritable target, or lock contention is a genuine failure:
    // rc 2. Drift left untouched (skipped, not forced), or a package left
    // astray or removed for a decision, is a normal, actionable non-success:
    // rc 1. Neither: rc 0.
    const error_class = counts.fail + pre_result.failed + post_result.failed +
        pre_result.blocked + post_result.blocked + pkg_counts.failed;
    if (error_class > 0) return 2;
    if (counts.drift > 0 or pkg_counts.astray > 0 or pkg_counts.removed > 0) return 1;
    return 0;
}

/// Install any declared manager this machine does not have. mox fetches and
/// digest-verifies the installer; the backend only runs what mox hands it.
/// A bin dir the backend reports goes on mox's own PATH view for the rest of
/// this run: a child's PATH is never used to resolve its argv[0], so a
/// freshly installed `/home/linuxbrew/.linuxbrew/bin` reaches the probes and
/// installs that follow only through it. Returns how many were installed and
/// how many failed: a manager that will not install is a genuine failure,
/// not a reason to press on quietly installing nothing. Also returns the
/// names of the managers whose installer it ran, whatever came of it: a
/// record of what this machine held through a manager just installed afresh
/// describes a manager that is gone, so it is not in effect for them.
///
/// An installer is believed only as far as the manager it was supposed to
/// leave behind: the probe is asked again afterwards, and one that still
/// answers absent is this row's failure, whatever the installer exited.
///
/// An installer that elevates without prompting (brew's on macOS) runs only
/// after `sudo -v` has cached a credential on the terminal; `keepalive` is
/// then started and keeps it fresh until the caller stops it. One already
/// active holds a credential, so nothing is asked.
fn bootstrapBackends(
    ctx: *app.Ctx,
    context: app.Context,
    pkg_backends: *app.PackageBackends,
    registry: mox.packages.backend.Registry,
    m: mox.packages.manifest.Manifest,
    bindings: *const mox.dsl.resolver.Resolver,
    script_env: *std.process.Environ.Map,
    pkg_env: *std.process.Environ.Map,
    mox_path_dirs: *std.ArrayList([]const u8),
    keepalive: *mox.packages.admin.Keepalive,
) !struct { bootstrapped: usize, ran: usize, failed: usize, failed_backends: []const []const u8, ran_backends: []const []const u8 } {
    const machine_os = mox.machine.state.osAxis(ctx.alloc, context.env);
    var bootstrapped: usize = 0;
    var ran: usize = 0;
    var failed: usize = 0;
    var failed_names: std.ArrayList([]const u8) = .empty;
    // Every manager whose installer was started, whatever came of it: what
    // the machine held through it before may be gone. A bootstrap that
    // adopted a manager already here ran nothing, so it is not among them.
    var ran_names: std.ArrayList([]const u8) = .empty;
    for (m.bootstrap) |b| {
        if (!try bootstrapGateHolds(ctx.alloc, b, bindings)) continue;
        const backend = registry.find(b.backend) orelse {
            try ctx.err.print(
                "mox apply: {s}: bootstrap names no backend \"{s}\"\n",
                .{ b.label, b.backend },
            );
            try ctx.err.flush();
            failed += 1;
            try failed_names.append(ctx.alloc, b.backend);
            continue;
        };
        // Not runnable here: the machine that can run it bootstraps it.
        if (backend.inert) continue;
        // A probe that fails is reported once, by the report that follows;
        // nothing is bootstrapped on a manager mox could not ask about.
        const present = backend.available(ctx.alloc) catch continue;
        // Only a manager that is not there is installed; one that is there
        // but cannot answer is a broken install to repair, which the report
        // says by name, not something to install over.
        if (present != .absent) continue;
        if (!backend.canBootstrap()) {
            try ctx.err.print(
                "mox apply: {s}: {s} declares an installer but its backend cannot bootstrap\n",
                .{ b.label, b.backend },
            );
            try ctx.err.flush();
            failed += 1;
            try failed_names.append(ctx.alloc, b.backend);
            continue;
        }

        try ctx.out.print("  bootstrapping   {s}\n", .{b.backend});
        // In a directory of this run's own, 0700: no other process can
        // replace a verified installer between the digest check and the
        // shell that runs it.
        const staging = try mox.packages.exec.privateDir(ctx.alloc, ctx.io, pkg_backends.tempDir());
        defer mox.packages.exec.removePrivateDir(ctx.io, staging);
        const installer_name = try std.fmt.allocPrint(ctx.alloc, "{s}-installer-{d}{s}", .{ b.backend, mox.packages.exec.processId(), backend.installer_extension });
        const path = mox.packages.bootstrap.fetchVerified(
            ctx.alloc,
            ctx.io,
            pkg_backends.runner(),
            staging,
            installer_name,
            .{ .url = b.url, .sha256 = b.sha256 },
        ) catch |e| {
            try ctx.err.print("mox apply: {s}: bootstrap failed: {s}\n", .{ b.backend, try mox.packages.exec.failureText(ctx.alloc, e, pkg_backends.captureTimeoutMs(), "MOX_SCRIPT_TIMEOUT_MS", pkg_backends.captureTimeoutMs()) });
            try ctx.err.flush();
            failed += 1;
            try failed_names.append(ctx.alloc, b.backend);
            continue;
        };
        defer std.Io.Dir.cwd().deleteFile(ctx.io, path) catch {};
        // Staged like an install's: a run the user interrupts from here on
        // ends inside sudo or the installer, and nothing deferred would say
        // so.
        mox.machine.job.stageNote(try std.fmt.allocPrint(ctx.alloc, "mox apply: interrupted bootstrapping {s}; its installer may have left it partly installed\n", .{b.backend}));
        defer mox.machine.job.clearNote();
        var unattended_admin = false;
        if (backend.bootstrap_elevates_on) |os| if (std.mem.eql(u8, os, machine_os)) switch (app.elevation()) {
            .root => {},
            .unattended => unattended_admin = true,
            .prompt => if (!keepalive.active()) {
                try ctx.out.print("  sudo            {s}'s installer needs administrator access; sudo may ask for your password\n", .{b.backend});
                if (try primeSudo(ctx, pkg_backends, b.backend)) |why| {
                    try ctx.err.print("mox apply: {s}: bootstrap needs administrator access: {s}\n", .{ b.backend, why });
                    try ctx.err.flush();
                    failed += 1;
                    try failed_names.append(ctx.alloc, b.backend);
                    continue;
                }
                keepalive.start(ctx.io, mox.packages.admin.refresh_interval_ms, (if (builtin.is_test) app.admin_refresh_override else null) orelse mox.packages.admin.sudo_refresh);
            },
        };
        const bin_dir = backend.bootstrap(ctx.alloc, path) catch |e| {
            if (backend.bootstrapRanInstaller()) try ran_names.append(ctx.alloc, b.backend);
            const why = if (e == error.BootstrapInstallerFailed and backend.installerExit() != null)
                if (unattended_admin)
                    try std.fmt.allocPrint(ctx.alloc, "the installer exited {d}; it needs administrator access: run mox from a terminal so sudo can ask for the password, or cache a sudo timestamp first", .{backend.installerExit().?})
                else
                    try std.fmt.allocPrint(ctx.alloc, "the installer exited {d}", .{backend.installerExit().?})
            else
                try mox.packages.exec.failureText(ctx.alloc, e, pkg_backends.installTimeoutMs(), "MOX_INSTALL_TIMEOUT_MS", pkg_backends.captureTimeoutMs());
            try ctx.err.print("mox apply: {s}: bootstrap failed: {s}\n", .{ b.backend, why });
            try ctx.err.flush();
            failed += 1;
            try failed_names.append(ctx.alloc, b.backend);
            continue;
        };
        if (backend.bootstrapRanInstaller()) try ran_names.append(ctx.alloc, b.backend);
        // The bootstrap ran an installer or adopted a manager already here,
        // whatever it left behind: the machine or PATH may have changed, so
        // the run captures it again even where the manager is still not
        // there.
        ran += 1;
        if (bin_dir) |dir| {
            if (!std.fs.path.isAbsolute(dir) or (std.Io.Dir.cwd().access(ctx.io, dir, .{}) catch null) == null) {
                try ctx.err.print("mox apply: {s}: bootstrap reported a bin dir that is not an absolute existing directory: {s}\n", .{ b.backend, dir });
                try ctx.err.flush();
                failed += 1;
                try failed_names.append(ctx.alloc, b.backend);
                continue;
            }
            // On PATH for the probes that follow, and registered with the
            // run's PATH additions so the re-capture that this install
            // triggers folds it back in for the post scripts and check hooks.
            try script_env.put("PATH", try mox.apply.mox_path.prependToPath(ctx.alloc, script_env.get("PATH"), &.{dir}));
            try pkg_env.put("PATH", try mox.apply.mox_path.prependToPath(ctx.alloc, pkg_env.get("PATH"), &.{dir}));
            try mox_path_dirs.append(ctx.alloc, dir);
            try ctx.out.print("  on PATH         {s}\n", .{dir});
        }
        // The installer's own exit says only that it ran. A manager that is
        // still not there installs nothing this run, and reporting it as
        // bootstrapped would have the rows below handed to a manager that
        // just answered absent -- and every later apply fetch and run the
        // installer again over the same nothing.
        const after = backend.available(ctx.alloc) catch |e| {
            try ctx.err.print(
                "mox apply: {s}: its installer ran, but the manager could not be probed afterwards: {s}\n",
                .{ b.backend, mox.packages.exec.errorText(e) },
            );
            try ctx.err.flush();
            failed += 1;
            try failed_names.append(ctx.alloc, b.backend);
            continue;
        };
        if (after == .absent) {
            try ctx.err.print(
                "mox apply: {s}: its installer exited 0 but the manager is still absent; run the installer by hand to see why nothing landed\n",
                .{b.backend},
            );
            try ctx.err.flush();
            failed += 1;
            try failed_names.append(ctx.alloc, b.backend);
            continue;
        }
        bootstrapped += 1;
    }
    return .{ .bootstrapped = bootstrapped, .ran = ran, .failed = failed, .failed_backends = failed_names.items, .ran_backends = ran_names.items };
}

/// `sudo -v` on the terminal, so an installer that only asks `sudo -n` finds
/// a cached credential. Null when it succeeded, else why it did not.
fn primeSudo(ctx: *app.Ctx, pkg_backends: *app.PackageBackends, backend: []const u8) !?[]const u8 {
    const res = pkg_backends.runner().streamStep(ctx.alloc, &mox.packages.admin.prime_argv, try std.fmt.allocPrint(ctx.alloc, "sudo, for {s}'s installer", .{backend})) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return try mox.packages.exec.failureText(ctx.alloc, e, pkg_backends.installTimeoutMs(), "MOX_INSTALL_TIMEOUT_MS", pkg_backends.captureTimeoutMs()),
    };
    if (res.timed_out) return try mox.packages.exec.failureText(ctx.alloc, error.TimedOut, pkg_backends.installTimeoutMs(), "MOX_INSTALL_TIMEOUT_MS", pkg_backends.captureTimeoutMs());
    if (!res.ok) return try std.fmt.allocPrint(ctx.alloc, "sudo -v exited {d}", .{res.code});
    return null;
}

fn bootstrapFailedFor(failed: []const []const u8, backend: []const u8) bool {
    for (failed) |f| {
        if (std.mem.eql(u8, f, backend)) return true;
    }
    return false;
}

/// A bootstrap row with no gate is unconditional; one gated to another OS
/// must never run here.
fn bootstrapGateHolds(
    arena: std.mem.Allocator,
    b: mox.packages.manifest.BootstrapRow,
    bindings: *const mox.dsl.resolver.Resolver,
) !bool {
    const src = b.when orelse return true;
    const expr = try mox.dsl.axis.parseString(arena, src);
    return mox.dsl.axis.evaluate(expr, bindings);
}

/// What one apply did to this machine's packages.
const PackageCounts = struct {
    in_use: bool = false,
    /// Managers installed from their declared installer: the machine changed
    /// even when no row was left to install.
    bootstrapped: usize = 0,
    /// Bootstraps that ran an installer or adopted a manager already here,
    /// the ones that left their manager absent included: either may have
    /// changed the machine or PATH whether or not the manager is now there.
    bootstrap_ran: usize = 0,
    installed: usize = 0,
    /// Rows converged without an install: the package was on the machine
    /// already and only its manager's record of who asked for it changed.
    marked: usize = 0,
    /// Rows handed to a backend whose batch then failed: some may have
    /// landed, so the machine must be re-read as if they had.
    attempted: usize = 0,
    /// Rows of a failed batch the adapter found on the machine afterwards:
    /// known to have landed, so the machine must be re-read.
    landed: usize = 0,
    would: usize = 0,
    would_bootstrap: usize = 0,
    failed: usize = 0,
    /// Installed rows their manager holds astray, left as they are: the
    /// repair can uninstall, and mox never does.
    astray: usize = 0,
    /// Desired rows this machine held and lost, not installed again: an
    /// uninstall the manifest does not know of yet is left for a decision.
    removed: usize = 0,
    /// Installed rows, or whole backends, not judged for being held astray.
    /// Said, and counted in nothing else: what apply installs is known all
    /// the same.
    unchecked: usize = 0,
};

/// Install every package the manifest declares and this machine lacks,
/// except one this machine was seen holding and has lost: that one was
/// uninstalled here, most likely on purpose, and is withheld and named for
/// `mox commit` to settle rather than installed again.
///
/// Runs after the pre stage and its re-capture, so a gate on a tool or
/// fact a pre-script provided holds here; what it installs or bootstraps
/// triggers a re-capture of its own, so a package installed here is a tool
/// the post scripts see, exactly like one a script installed.
///
/// Never uninstalls. An untracked package is reported by `mox status` and
/// reconciled by `mox commit`; nothing here removes one. A real run then
/// records, per backend, the desired packages verified on the machine
/// (`seen.zig`), which is what tells a later lost one apart from one this
/// machine never had.
fn applyPackages(
    ctx: *app.Ctx,
    context: app.Context,
    bindings: *const mox.dsl.resolver.Resolver,
    dry_run: bool,
    script_env: *std.process.Environ.Map,
    mox_path_dirs: *std.ArrayList([]const u8),
    held: ?*mox.packages.admin.Keepalive,
) !PackageCounts {
    var diag: mox.packages.manifest.Diag = .{};
    const manifest = mox.packages.manifest.load(
        ctx.alloc,
        ctx.io,
        context.paths.repo_dir,
        context.paths.private_dir,
        &diag,
    ) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            if (diag.capture()) |cap| {
                try ctx.err.print("mox apply: packages: {s}\n", .{cap});
                try ctx.err.flush();
            } else {
                try ctx.err.print("mox apply: packages: {s}\n", .{mox.packages.exec.errorText(e)});
                try ctx.err.flush();
            }
            return .{ .in_use = true, .failed = 1 };
        },
    };
    if (!manifest.inUse()) return .{};

    // What every backend and plugin here runs under: apply's script
    // environment plus this run's recursion marker, which a setup script has
    // no business carrying. A copy rather than the map itself, so the marker
    // stays inside the package pass; `bootstrapBackends` widens the PATH of
    // both, so an installed manager's bin dir still reaches the probes that
    // follow in this same run.
    const pkg_env = try ctx.alloc.create(std.process.Environ.Map);
    pkg_env.* = try script_env.clone(ctx.alloc);
    try app.putPackagesDepth(ctx.alloc, pkg_env, context.env);

    var pkg_backends: app.PackageBackends = .{};
    const registry = pkg_backends.registry(
        ctx.alloc,
        ctx.io,
        context.paths.state_dir,
        context.paths.state_origin,
        context.paths.home,
        pkg_env,
        context.paths.repo_dir,
        true,
        ctx.out,
        ctx.err,
        &diag,
    ) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            if (diag.capture()) |cap| {
                try ctx.err.print("mox apply: packages: {s}\n", .{cap});
                try ctx.err.flush();
            } else {
                try ctx.err.print("mox apply: packages: {s}\n", .{mox.packages.exec.errorText(e)});
                try ctx.err.flush();
            }
            return .{ .in_use = true, .failed = 1 };
        },
    };
    for (pkg_backends.notes) |note| try ctx.out.print("  note            {s}\n", .{note});
    // A notice about a quiet install names the run it belongs to.
    pkg_backends.proc.command = "mox apply";

    // Checked before any bootstrap runs: a manifest that every other
    // command refuses must not get an installer downloaded and executed
    // on its behalf first.
    mox.packages.validate.all(ctx.alloc, manifest, registry, &diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            if (diag.capture()) |cap| {
                try ctx.err.print("mox apply: packages: {s}\n", .{cap});
                try ctx.err.flush();
            } else {
                try ctx.err.print("mox apply: packages: {s}\n", .{mox.packages.exec.errorText(e)});
                try ctx.err.flush();
            }
            return .{ .in_use = true, .failed = 1 };
        },
    };

    // A manager that is not installed makes every row naming it inert, so the
    // manifest's own declaration cannot come true. Bootstrapping runs BEFORE
    // availability is probed for the drift report, so a manager installed here
    // is used by this same apply rather than the next one. A dry run performs
    // no bootstrap, but plans as though it had, so what it lists is what the
    // real run would install.
    var bootstrapped: usize = 0;
    var bootstrap_ran: usize = 0;
    var bootstrap_failed: usize = 0;
    var failed_backends: []const []const u8 = &.{};
    var ran_backends: []const []const u8 = &.{};
    var would_bootstrap: std.ArrayList([]const u8) = .empty;
    // Held from the bootstrap that cached a credential until the installs
    // below are done, whichever way this function leaves.
    var own_keepalive: mox.packages.admin.Keepalive = .{};
    defer own_keepalive.stop();
    if (!dry_run) {
        const done = try bootstrapBackends(ctx, context, &pkg_backends, registry, manifest, bindings, script_env, pkg_env, mox_path_dirs, held orelse &own_keepalive);
        bootstrapped = done.bootstrapped;
        bootstrap_ran = done.ran;
        bootstrap_failed = done.failed;
        failed_backends = done.failed_backends;
        ran_backends = done.ran_backends;
    } else {
        for (manifest.bootstrap) |b| {
            if (!try bootstrapGateHolds(ctx.alloc, b, bindings)) continue;
            // Validated against the registry when the manifest was read.
            const backend = registry.find(b.backend).?;
            if (backend.inert) continue;
            const present = backend.available(ctx.alloc) catch |e| {
                try ctx.err.print("mox apply: {s}: available failed: {s}\n", .{ b.backend, mox.packages.exec.errorText(e) });
                try ctx.err.flush();
                bootstrap_failed += 1;
                continue;
            };
            if (present != .absent) continue;
            if (!backend.canBootstrap()) {
                try ctx.err.print(
                    "mox apply: {s}: {s} declares an installer but its backend cannot bootstrap\n",
                    .{ b.label, b.backend },
                );
                try ctx.err.flush();
                bootstrap_failed += 1;
                continue;
            }
            try ctx.out.print("  would bootstrap {s}\n", .{b.backend});
            try would_bootstrap.append(ctx.alloc, b.backend);
        }
    }

    // A manager whose installer ran here may be a new install, so what the
    // record says this machine held through the one before it is not in
    // effect, even where the installer then failed.
    var machine: mox.packages.seen.Machine = .{
        .arena = ctx.alloc,
        .io = ctx.io,
        .runner = pkg_backends.runner(),
        .env = pkg_env,
        .fixed = if (builtin.is_test) app.identity_override else null,
    };
    const loaded = mox.packages.seen.load(ctx.alloc, ctx.io, context.paths.state_dir, &machine, registry.backends, ran_backends) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try ctx.err.print("mox apply: packages: the records of what this machine held could not be read: {s}\n", .{mox.packages.exec.errorText(e)});
            try ctx.err.flush();
            return .{ .in_use = true, .failed = 1 };
        },
    };

    const rep = mox.packages.report.fromManifest(
        ctx.alloc,
        manifest,
        registry,
        bindings,
        would_bootstrap.items,
        .judge,
        loaded.seen,
        &diag,
    ) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            if (diag.capture()) |cap| {
                try ctx.err.print("mox apply: packages: {s}\n", .{cap});
                try ctx.err.flush();
            } else {
                try ctx.err.print("mox apply: packages: {s}\n", .{mox.packages.exec.errorText(e)});
                try ctx.err.flush();
            }
            return .{ .in_use = true, .failed = 1 };
        },
    };
    for (rep.notes) |note| try ctx.out.print("  note            {s}\n", .{note});
    // A manager that cannot answer cannot be converged: say which, and fail
    // the run rather than report success over a machine left as it was.
    for (rep.broken) |b| {
        if (b.code) |code| {
            try ctx.err.print(
                "mox apply: {s}: {s} exited {d}; its packages were left alone\n",
                .{ b.backend, b.probe, code },
            );
        } else {
            try ctx.err.print(
                "mox apply: {s}: {s}: {s}; its packages were left alone\n",
                .{ b.backend, b.probe, b.why },
            );
        }
        try ctx.err.flush();
    }
    var counts: PackageCounts = .{
        .in_use = true,
        .bootstrapped = bootstrapped,
        .bootstrap_ran = bootstrap_ran,
        .failed = bootstrap_failed + rep.broken.len,
        .would_bootstrap = would_bootstrap.items.len,
    };
    if (!dry_run) try warnLowSpace(ctx, &pkg_backends, registry, rep, failed_backends);
    for (rep.backends) |b| {
        // Installs go ahead: what is missing is known all the same.
        if (b.unchecked) |why| try ctx.err.print(
            "mox apply: {s}: whether its installed packages are held astray is unknown: {s}\n",
            .{ b.backend, why },
        );
        for (b.drift.astray) |s| {
            try ctx.err.print(
                "mox apply: {s}: {s} is {s}; mox never uninstalls, so it was left as it is; to fix: {s}\n",
                .{ b.backend, s.row.name, s.why, s.fix },
            );
            counts.astray += 1;
        }
        for (b.drift.unchecked) |u| {
            try ctx.err.print(
                "mox apply: {s}: whether {s} is held astray is unknown: {s}\n",
                .{ b.backend, u.row.name, u.why },
            );
        }
        for (b.drift.removed) |r| {
            try ctx.err.print(
                "mox apply: {s}: {s} is not installed here any more, so it was not reinstalled; mox commit can remove its row, keep it off this machine, or have the next apply install it\n",
                .{ b.backend, r.row.name },
            );
            counts.removed += 1;
        }
        counts.unchecked += @intFromBool(b.unchecked != null) + b.drift.unchecked.len;
    }
    try ctx.err.flush();
    var installed_here: std.ArrayList([]const u8) = .empty;
    for (rep.backends) |b| {
        if (b.drift.missing.len == 0) continue;
        const backend = registry.find(b.backend) orelse continue;
        // The report assumed this manager would be there; its bootstrap
        // failed above, which is already the run's failure, and an install
        // through a manager that is not there would only add noise.
        if (bootstrapFailedFor(failed_backends, b.backend)) continue;

        var rows: std.ArrayList(mox.packages.manifest.Row) = .empty;
        for (b.drift.missing) |m| {
            if (dry_run) {
                try ctx.out.print("  would install   {s} {s}\n", .{ b.backend, m.row.name });
                counts.would += 1;
                continue;
            }
            try ctx.out.print("  installing      {s} {s}\n", .{ b.backend, m.row.name });
            try rows.append(ctx.alloc, m.row);
        }
        // A real install asks the manager whether each row names a package it
        // has, and refuses the ones it has none for. That check refreshes an
        // index and elevates, neither of which a dry run may do, so what it
        // would refuse is listed here as what it would install: said plainly,
        // rather than left to be discovered by the apply that follows.
        if (dry_run) {
            if (backend.install_check) |what| try ctx.out.print(
                "  note            a dry run leaves these rows unchecked against {s}; a real apply checks them there, and marks or refuses a row those checks say not to install\n",
                .{what},
            );
            continue;
        }
        if (rows.items.len == 0) continue;

        try installRows(ctx, &pkg_backends, backend, b.backend, rows.items, &counts);
        try installed_here.append(ctx.alloc, b.backend);
    }

    // An install can undo what a backend recorded for a package it did not
    // install: brew upgrading a declared keg-only formula as another's
    // dependency records the new keg as installed on request no longer
    // (`FormulaInstaller#install_dependency` reads the old flag only through
    // a linked keg, which a keg-only formula has none of). So each backend
    // that installed is asked again, and a row it held before and holds no
    // longer goes back through its install, which for an installed package
    // is the adapter's own way of recording it.
    const after = if (installed_here.items.len > 0) try restoreRegressed(ctx, &pkg_backends, registry, manifest, bindings, rep, installed_here.items, &counts) else null;
    if (!dry_run) try updateRecords(ctx, context, registry, &machine, loaded, rep, after, installed_here.items);
    return counts;
}

/// Write each backend's record of what this machine held: what it held and
/// some row still declares, plus what is desired here and verified
/// installed -- by the read after the installs where one covered the
/// backend, else by the read before. A backend whose installer ran this run
/// held nothing in effect, so its record starts afresh, even where the
/// bootstrap failed: the manager the report read is the one the installer
/// left. A backend that is assumed, broken, or whose record is not writable
/// keeps its record as it is, and so does every backend when the machine's
/// identity could not be read, which is said once. A write that fails is
/// said and fails nothing: the packages are installed.
fn updateRecords(
    ctx: *app.Ctx,
    context: app.Context,
    registry: mox.packages.backend.Registry,
    machine: *mox.packages.seen.Machine,
    loaded: mox.packages.seen.Loaded,
    before: mox.packages.report.Report,
    after: ?mox.packages.report.Report,
    installed_here: []const []const u8,
) !void {
    for (before.backends) |b| {
        if (b.assumed) continue;
        const backend = registry.find(b.backend) orelse continue;
        if (!backend.canTellPresent()) continue;
        const state = loaded.stateOf(b.backend) orelse continue;
        var installed = b.explicit;
        if (containsName(installed_here, b.backend)) if (after) |a| for (a.backends) |ab| {
            if (std.mem.eql(u8, ab.backend, b.backend)) installed = ab.explicit;
        };
        const ids = try mox.packages.seen.next(ctx.alloc, loaded.seen.of(b.backend) orelse &.{}, b.declared_ids, b.desired_ids, installed);
        // Nothing to write and nothing there to empty: the identity need
        // not be read for it.
        if (ids.len == 0 and !state.exists) continue;
        if (!state.writable) {
            if (try machine.failureNote()) |note| try ctx.out.print("  note            {s}\n", .{note});
            continue;
        }
        const owner = try machine.owner() orelse {
            if (try machine.failureNote()) |note| try ctx.out.print("  note            {s}\n", .{note});
            return;
        };
        mox.packages.seen.replace(ctx.alloc, ctx.io, context.paths.state_dir, b.backend, &owner, ids) catch |e| {
            if (e == error.OutOfMemory) return e;
            const p = try mox.packages.seen.path(ctx.alloc, context.paths.state_dir, b.backend, &owner);
            try ctx.err.print("mox apply: {s}: the record of the packages this machine held could not be updated: {s}\n", .{ b.backend, try mox.packages.seen.unwritableWhy(ctx.alloc, p, e) });
            try ctx.err.flush();
        };
    }
}

/// Hand `rows` to `backend` in one batch and count what came of it.
fn installRows(
    ctx: *app.Ctx,
    pkg_backends: *app.PackageBackends,
    backend: mox.packages.backend.Backend,
    name: []const u8,
    rows: []const mox.packages.manifest.Row,
    counts: *PackageCounts,
) !void {
    // The whole set goes to the adapter at once: a manager that resolves
    // a batch in one pass (apt, pacman) must not be driven one package at
    // a time. The adapter streams its own output, so which package failed
    // is on the terminal from the manager itself.
    var batch_failed = false;
    // An install is where a run that is killed leaves the machine in a
    // state nothing recorded: the ledger and the manifest are written
    // after it, and a signal that ends mox runs no deferred code at all.
    // Staged before the spawn, so the death itself can say what was in
    // flight; dropped again the moment the batch is over.
    mox.machine.job.stageNote(try interruptNote(ctx.alloc, name));
    backend.install(ctx.alloc, rows) catch |e| {
        // A batch that never got as far as running its manager did not
        // fail to install: it failed before an install was attempted, and
        // saying otherwise sends the reader looking for a manager that
        // was never asked anything.
        const spawned = backend.installSpawned();
        try ctx.err.print(
            "mox apply: {s}: {s}: {s}\n",
            .{
                name,
                if (spawned) "install failed" else "install did not run",
                try mox.packages.exec.failureText(ctx.alloc, e, pkg_backends.installTimeoutMs(), "MOX_INSTALL_TIMEOUT_MS", pkg_backends.captureTimeoutMs()),
            },
        );
        try ctx.err.flush();
        batch_failed = true;
        counts.failed += 1;
        // The adapter is asked whether its manager ran, rather than its
        // error read: a check that runs before the install fails in the
        // same ways the install does. One that then read the machine
        // back says what landed, and there is nothing left to hedge.
        if (spawned) {
            if (backend.installLanded()) |landed| {
                counts.landed += landed;
            } else {
                counts.attempted += rows.len - backend.installRefused() - backend.installMarked() - backend.installUnmarked();
            }
        }
    };
    mox.machine.job.clearNote();
    // A row the adapter refused, or one whose mark did not take, is a
    // failure of that row alone: the rows beside it were installed, so
    // counting the batch instead would report work that happened as work
    // that did not. A marked row converged whatever the batch did after
    // it: the mark ran to completion before any install was asked for.
    const refused = backend.installRefused();
    const marked = backend.installMarked();
    const unmarked = backend.installUnmarked();
    counts.failed += refused + unmarked;
    counts.marked += marked;
    if (!batch_failed) counts.installed += rows.len - refused - marked - unmarked;
}

/// Ask each backend in `backends` again what it holds, and hand back to its
/// install every desired row it held when `before` was taken and holds no
/// longer. Returns that read, or null when it could not be made. It puts no
/// record in effect: a row `before` judged removed is not one an install
/// unrecorded, and reads as missing here.
fn restoreRegressed(
    ctx: *app.Ctx,
    pkg_backends: *app.PackageBackends,
    registry: mox.packages.backend.Registry,
    manifest: mox.packages.manifest.Manifest,
    bindings: *const mox.dsl.resolver.Resolver,
    before: mox.packages.report.Report,
    backends: []const []const u8,
    counts: *PackageCounts,
) !?mox.packages.report.Report {
    var diag: mox.packages.manifest.Diag = .{};
    const after = mox.packages.report.fromManifest(ctx.alloc, manifest, registry, bindings, &.{}, .reconcile, .none, &diag) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try ctx.err.print(
                "mox apply: packages: what the installs left could not be read back, so a package they unrecorded is not restored this run: {s}\n",
                .{diag.capture() orelse mox.packages.exec.errorText(e)},
            );
            try ctx.err.flush();
            return null;
        },
    };
    // A backend the second report could not read is said by name: the rows
    // it may have unrecorded stay so, and the next status shows them.
    unread: for (backends) |name| {
        for (after.backends) |b| if (std.mem.eql(u8, b.backend, name)) continue :unread;
        for (after.broken) |br| {
            if (!std.mem.eql(u8, br.backend, name)) continue;
            if (br.code) |code| {
                try ctx.err.print("mox apply: {s}: what its installs left could not be read back, so a package they unrecorded is not restored this run: {s} exited {d}\n", .{ name, br.probe, code });
            } else {
                try ctx.err.print("mox apply: {s}: what its installs left could not be read back, so a package they unrecorded is not restored this run: {s}: {s}\n", .{ name, br.probe, br.why });
            }
            continue :unread;
        }
        try ctx.err.print("mox apply: {s}: what its installs left could not be read back, so a package they unrecorded is not restored this run\n", .{name});
    }
    try ctx.err.flush();
    for (after.backends) |b| {
        if (!containsName(backends, b.backend)) continue;
        const backend = registry.find(b.backend) orelse continue;
        var was_missing = std.StringHashMap(void).init(ctx.alloc);
        for (before.backends) |prev| {
            if (!std.mem.eql(u8, prev.backend, b.backend)) continue;
            for (prev.drift.missing) |m| try was_missing.put(m.id, {});
            for (prev.drift.removed) |m| try was_missing.put(m.id, {});
        }
        var rows: std.ArrayList(mox.packages.manifest.Row) = .empty;
        for (b.drift.missing) |m| {
            if (was_missing.contains(m.id)) continue;
            try ctx.out.print("  restoring       {s} {s} (an install above left it unrecorded)\n", .{ b.backend, m.row.name });
            try rows.append(ctx.alloc, m.row);
        }
        if (rows.items.len > 0) try installRows(ctx, pkg_backends, backend, b.backend, rows.items, counts);
    }
    return after;
}

fn containsName(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// Say which volume the installs about to run write to is short of space,
/// before the first of them: an install that runs out of disk can fail
/// part-way or hang, and the warning is the one moment to say so. Only the
/// backends with rows to install are asked, and the check never stops one.
fn warnLowSpace(
    ctx: *app.Ctx,
    pkg_backends: *app.PackageBackends,
    registry: mox.packages.backend.Registry,
    rep: mox.packages.report.Report,
    failed_backends: []const []const u8,
) !void {
    var paths: std.ArrayList([]const u8) = .empty;
    for (rep.backends) |b| {
        if (b.drift.missing.len == 0) continue;
        if (bootstrapFailedFor(failed_backends, b.backend)) continue;
        const backend = registry.find(b.backend) orelse continue;
        var rows: std.ArrayList(mox.packages.manifest.Row) = .empty;
        for (b.drift.missing) |m| try rows.append(ctx.alloc, m.row);
        const wanted = backend.spacePaths(ctx.alloc, rows.items) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => continue,
        };
        next: for (wanted) |p| {
            for (paths.items) |have| if (std.mem.eql(u8, have, p)) continue :next;
            try paths.append(ctx.alloc, p);
        }
    }
    if (paths.items.len == 0) return;
    const min_free = mox.packages.space.default_min_free_bytes;
    const lows = try mox.packages.space.lowVolumes(ctx.alloc, pkg_backends.runner(), paths.items, min_free, ctx.err, "mox apply");
    try mox.packages.space.warn(ctx.err, "mox apply", lows, min_free);
    try ctx.err.flush();
}

/// The sentence an apply killed while it is inside a backend's installs but
/// between the calls that hold the terminal leaves behind: nothing is
/// part-way then, and each install that finished stays. A call that holds
/// the terminal stages its own, naming itself (`exec.Runner.streamNamed`).
fn interruptNote(arena: std.mem.Allocator, backend: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "mox apply: interrupted between the {s} installs; each one that finished stays installed\n", .{backend});
}

/// True when `a` and `b` name the same facts in the same order (the order
/// `buildScriptEnv` produces `skipped` in, itself derived from
/// `m_state.custom_facts`'s stable order) -- good enough to tell "the same
/// notice as last time" from "a re-capture actually changed the skipped
/// set", without needing to sort either side.
fn sameSkippedNames(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

/// Rebuild `script_env`/`contracts` in lockstep from `m_state`'s current
/// `custom_facts`: every re-capture must rebuild both, never just the
/// environment -- an availability check against a stale projection would
/// silently disagree with what the script itself just received.
fn refreshScriptStage(
    ctx: *app.Ctx,
    context: app.Context,
    m_state: mox.machine.state.MachineState,
    discovery: mox.machine.dimensions.Discovery,
    derived_rows: []const mox.machine.derived_facts.DeclaredRow,
    script_env: *std.process.Environ.Map,
    contracts: *mox.apply.run_scripts.Contracts,
    notified_skipped: *[]const []const u8,
    notified_mox_bin: *bool,
    mox_bin_dir: *?[]const u8,
    refresh_bin: bool,
) !void {
    const script_facts = try ctx.alloc.alloc(mox.apply.run_scripts.Fact, m_state.custom_facts.len);
    for (m_state.custom_facts, 0..) |f, i| script_facts[i] = .{ .name = f.name, .value = f.value };
    const script_env_result = try mox.apply.run_scripts.buildScriptEnv(
        ctx.alloc,
        ctx.io,
        context.env,
        context.paths.repo_dir,
        context.paths.state_dir,
        context.paths.home,
        script_facts,
        refresh_bin,
    );
    mox_bin_dir.* = script_env_result.mox_bin_dir;
    // Both notices print once per run, not once per `refreshScriptStage`
    // call: a re-capture between pre- and post-stage rebuilds the same
    // notice from the same inputs far more often than they actually change,
    // and repeating an unchanged notice only trains the reader to skip past
    // it.
    if (script_env_result.mox_bin_unavailable) |why| {
        if (!notified_mox_bin.*) {
            try ctx.err.print("mox apply: warning: the running mox is not on the scripts' PATH: {s}\n", .{why});
            try ctx.err.flush();
            notified_mox_bin.* = true;
        }
    }
    if (script_env_result.skipped.len > 0 and !sameSkippedNames(script_env_result.skipped, notified_skipped.*)) {
        try ctx.err.print("mox apply: fact name(s) not representable as MOX_FACT_*, skipped from script env:", .{});
        try ctx.err.flush();
        for (script_env_result.skipped) |name| try ctx.err.print(" {s}", .{name});
        try ctx.err.writeAll("\n");
        notified_skipped.* = script_env_result.skipped;
    }
    script_env.* = script_env_result.map;
    contracts.* = try mox.apply.run_scripts.buildContracts(
        ctx.alloc,
        discovery.dimensions,
        discovery.scripts,
        derived_rows,
        script_facts,
        script_env_result.skipped,
        script_env,
    );
}

/// Re-read the machine after something changed it mid-run, and rebuild what
/// depends on that reading: the bindings every gate resolves through, the
/// scripts' environment and contracts, and the PATH view that carries every
/// directory published or bootstrapped so far. Returns false when the
/// capture itself failed (already reported).
const Recapture = struct {
    ctx: *app.Ctx,
    context: app.Context,
    discovery: mox.machine.dimensions.Discovery,
    derived_rows: []const mox.machine.derived_facts.DeclaredRow,
    m_state: *mox.machine.state.MachineState,
    bindings_map: *std.StringHashMap([]const u8),
    live_ctx: *mox.dsl.resolver.Resolver.Live,
    script_env: *std.process.Environ.Map,
    contracts: *mox.apply.run_scripts.Contracts,
    notified_skipped: *[]const []const u8,
    notified_mox_bin: *bool,
    mox_bin_dir: *?[]const u8,
    mox_path_file: []const u8,
    mox_path_reader: *mox.apply.mox_path.Reader,
    mox_path_dirs: *std.ArrayList([]const u8),
    refresh_bin: bool,

    fn run(self: *Recapture) !bool {
        const ctx = self.ctx;
        self.m_state.* = (try captureOrReport(ctx, self.context.env, self.context.paths.repo_dir, self.context.paths.private_dir)) orelse return false;
        // Directories published through $MOX_PATH or bootstrapped this run
        // are on no PATH the fresh capture can see: every probe, derived
        // fact and script after this point must still see them.
        const new_dirs = try self.mox_path_reader.readNew(ctx.alloc, ctx.io, ctx.err);
        try self.mox_path_dirs.appendSlice(ctx.alloc, new_dirs);
        if (self.m_state.tool_probe) |tp| tp.extend(self.mox_path_dirs.items);
        self.bindings_map.* = try mox.machine.bindings.fromMachineState(ctx.alloc, self.m_state.*);
        self.live_ctx.* = self.m_state.liveResolver(self.bindings_map);
        try refreshScriptStage(ctx, self.context, self.m_state.*, self.discovery, self.derived_rows, self.script_env, self.contracts, self.notified_skipped, self.notified_mox_bin, self.mox_bin_dir, self.refresh_bin);
        try self.script_env.put("MOX_PATH", self.mox_path_file);
        try prependPathDirs(ctx, self.script_env, self.mox_path_dirs.items, self.mox_bin_dir.*);
        return true;
    }
};

/// Fold whatever a just-finished stage appended to `$MOX_PATH` into
/// this run: widen `m_state`'s tool probe so a `tool=` gate sees it for the
/// rest of the run, and prepend it to `script_env`'s `PATH` so a later
/// script or check hook's own PATH lookups do too. `dirs_so_far` accumulates
/// across stages so it can be handed to a partial file's check hook, which
/// builds its own env map straight from `context.env` rather than sharing
/// `script_env`. A stage with nothing new (the common case) touches neither.
fn foldMoxPathAdditions(
    ctx: *app.Ctx,
    reader: *mox.apply.mox_path.Reader,
    m_state: mox.machine.state.MachineState,
    script_env: *std.process.Environ.Map,
    dirs_so_far: *std.ArrayList([]const u8),
    mox_bin_dir: ?[]const u8,
) !void {
    const new_dirs = try reader.readNew(ctx.alloc, ctx.io, ctx.err);
    if (new_dirs.len == 0) return;
    if (m_state.tool_probe) |tp| tp.extend(new_dirs);
    try prependPathDirs(ctx, script_env, new_dirs, mox_bin_dir);
    try dirs_so_far.appendSlice(ctx.alloc, new_dirs);
}

/// Put `dirs` ahead on the scripts' PATH, with the running mox ahead of them
/// all: a `mox` beside a tool in a published dir must not displace it for
/// later scripts.
fn prependPathDirs(
    ctx: *app.Ctx,
    script_env: *std.process.Environ.Map,
    dirs: []const []const u8,
    mox_bin_dir: ?[]const u8,
) !void {
    if (dirs.len == 0) return;
    try script_env.put("PATH", try mox.apply.mox_path.prependToPath(ctx.alloc, script_env.get("PATH"), dirs));
    if (mox_bin_dir) |dir| {
        try script_env.put("PATH", try mox.apply.mox_path.prependToPath(ctx.alloc, script_env.get("PATH"), &.{dir}));
    }
}

/// A file just skipped as axis-gated off: when its whole-file gate (for a
/// symlink, the head gate of each alternative that closed under `bindings`)
/// names an `os=`/`arch=` literal outside the closed set
/// `machine.state.capture` can ever bind (e.g. `macos` instead of `darwin`),
/// warn -- such a gate can never match any real machine, silently. Scoped to
/// the whole-file gate alone; a region gate or an overlay tuple is `mox
/// doctor`'s repo-wide sweep to catch. Best-effort: any failure to re-read or
/// re-parse the file it just skipped leaves the plain skip line as the only
/// output.
fn warnBadWholeFileGateAxis(ctx: *app.Ctx, file: mox.source.tree.ManagedFile, bindings: *const mox.dsl.resolver.Resolver) !void {
    const expr = (mox.compose.wholeFileGateAxisExpr(ctx.alloc, ctx.io, file, bindings) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    }) orelse return;
    const ax = try mox.source.axes.ofAxisExpr(ctx.alloc, expr);
    const os_values = ax.valuesFor("os");
    for (os_values, 0..) |v, i| {
        if (mox.machine.state.isValidOsValue(v.value) or namedBefore(os_values, i)) continue;
        const hint = if (std.mem.eql(u8, v.value, "macos")) " -- macos spells darwin" else "";
        try ctx.err.print("mox apply:   bad-axis-value os={s} (not a recognized os; darwin/linux/windows are the common ones{s})\n", .{ v.value, hint });
    }
    const arch_values = ax.valuesFor("arch");
    for (arch_values, 0..) |v, i| {
        if (mox.machine.state.isValidArchValue(v.value) or namedBefore(arch_values, i)) continue;
        try ctx.err.print("mox apply:   bad-axis-value arch={s} (not a recognized arch; aarch64/x86_64 are the common ones)\n", .{v.value});
    }
}

/// True when `values[i]` is a value an earlier one already names, so a
/// literal several gates spell is advised once.
fn namedBefore(values: []const mox.source.axes.Value, i: usize) bool {
    for (values[0..i]) |v| {
        if (std.mem.eql(u8, v.value, values[i].value)) return true;
    }
    return false;
}

/// One generator's state carried from the compose+write pass to the deferred
/// prune and record pass. `current` is the set produced this run (empty when
/// the generator failed); `prior` is its recorded produced set. A failed
/// generator is pruned against nothing and its produced set is left intact.
const GenState = struct {
    live_path: []const u8,
    source_key: []const u8,
    prior: []const []const u8,
    current: []const []const u8,
    succeeded: bool,
};

/// Apply-loop tally, threaded into the per-file writer so a generator's N
/// outputs update the same counters as a normal file.
const Counts = struct {
    ok: usize = 0,
    unchanged: usize = 0,
    skip: usize = 0,
    /// Files removed because their source now composes to nothing.
    removed: usize = 0,
    /// Drifted units skipped (or, when a scoped `--overwrite` names other
    /// paths, left drifted): one per `whole_file`/`owned_key`/
    /// `symlink_target` unit, and once per `generated_set` even when many
    /// leaves under it drifted.
    drift: usize = 0,
    fail: usize = 0,
};

/// Handle a managed file that composed to `null`: it does not materialize on
/// this machine, because a whole-file gate is off or a directive-bearing
/// template rendered empty. When mox previously wrote a whole file or planted
/// a link here, remove it (snapshot-first) so an emptied template or a gated
/// link leaves nothing behind; a live copy the user changed, or a link
/// re-pointed or replaced by a file, is drift, reported and kept unless
/// forced. A path with no such record (an owned partial file, or a file mox
/// never wrote) is left untouched.
fn omitFile(
    ctx: *app.Ctx,
    st: *State,
    file: mox.source.tree.ManagedFile,
    bindings: *const mox.dsl.resolver.Resolver,
    force: bool,
    dry_run: bool,
    units: *std.ArrayList(mox.apply.drift.Unit),
    counts: *Counts,
    snapshotted: *bool,
) !void {
    const context = ctx.context.?;
    const live_path = file.live_path;
    const shown = try display.alloc(ctx.alloc, live_path, context.paths.home);
    // A whole-file gate off means "no file here on this machine"; an empty
    // render of an ungated template means "nothing left to write". Only the
    // latter can be kept as an empty file, so only it earns the keep-empty hint.
    const gated = (mox.compose.wholeFileGateAxisExpr(ctx.alloc, ctx.io, file, bindings) catch null) != null;

    // Judged before the reads below, which follow a link.
    if (try mox.apply.removable.appliedLink(ctx.alloc, ctx.io, st, context.paths.home, live_path)) |verdict| {
        if (try omitLink(ctx, st, live_path, shown, verdict, force, dry_run, units, counts, snapshotted)) return;
    }

    // Guard the live read, like every other live-read site: a FIFO/socket/
    // device/directory where a managed file was must never be opened (a FIFO
    // would block the whole apply) or removed (not mox's kind to delete).
    // Mirror status, which reports it and changes nothing -- so the two agree.
    if (mox.apply.write.guardLiveRead(ctx.io, live_path) == .special) {
        counts.skip += 1;
        try ctx.out.print("  skipped {s} (not a regular file)\n", .{shown});
        return;
    }

    const recorded = st.read(live_path);
    if (recorded != null and mox.apply.parent_link.through(ctx.io, context.paths.home, live_path, null)) {
        if (!dry_run) try st.forgetWholeFile(live_path);
        counts.skip += 1;
        try ctx.out.print("  {s}: {s}\n", .{ shown, mox.apply.parent_link.reason });
        return;
    }
    const live: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(ctx.io, live_path, ctx.alloc, .limited(64 * 1024 * 1024)) catch null;

    // Nothing of mox's whole-file writing to remove: no record (a symlink, an
    // owned file, or a path mox never wrote), or the live file is already gone.
    if (recorded == null or live == null) {
        if (live == null and recorded != null and !dry_run) {
            // mox's file is already gone: drop the stale record so a later
            // apply stops reconsidering it.
            try st.forgetWholeFile(live_path);
        }
        counts.skip += 1;
        if (gated) {
            try ctx.out.print("  skipped {s} (axis-gated off)\n", .{shown});
        } else {
            try ctx.out.print("  skipped {s} (composes to nothing)\n", .{shown});
        }
        try warnBadWholeFileGateAxis(ctx, file, bindings);
        return;
    }

    // A file mox wrote still sits here. Remove it only if it still matches what
    // mox last wrote; an edited copy is drift -- removing it would lose the edit.
    const live_hash = mox.apply.applied.contentHashHex(live.?);
    const edited = !std.mem.eql(u8, &recorded.?, &live_hash);
    if (edited and !force) {
        counts.drift += 1;
        try units.append(ctx.alloc, mox.apply.drift.vanished(live_path));
        return;
    }

    if (dry_run) {
        counts.removed += 1;
        try ctx.out.print("  would remove {s} (composes to nothing)\n", .{shown});
        return;
    }

    // Snapshot the prior content (secrets masked) before removing, and
    // refuse if the snapshot cannot be taken -- symmetric with an overwrite.
    if (!try replaceLive(ctx, st, live_path, shown, .{ .file = live.? }, .{ .expect = live }, counts, snapshotted)) return;
    try st.forgetWholeFile(live_path);
    counts.removed += 1;
    try ctx.out.print("  removed {s} (composes to nothing)\n", .{shown});
    if (!gated) try ctx.out.print("    add \"# mox: keep-empty\" to keep it as an empty file\n", .{});
}

/// `omitFile` where mox last applied a link, as `removable.judge` rules: the
/// link mox planted is removed, snapshot first, and its record dropped; a
/// re-pointed link or a file in its place is drift, removed only when
/// forced; a directory there, or nothing, has the record forgotten. False
/// when the caller goes on as for a path with no link record.
fn omitLink(ctx: *app.Ctx, st: *State, live_path: []const u8, shown: []const u8, verdict: mox.apply.removable.Verdict, force: bool, dry_run: bool, units: *std.ArrayList(mox.apply.drift.Unit), counts: *Counts, snapshotted: *bool) !bool {
    const found: mox.apply.removable.Found = switch (verdict) {
        .remove => |f| f,
        .drift => |d| if (force) d.found else {
            counts.drift += 1;
            try units.append(ctx.alloc, mox.apply.drift.vanishedLink(live_path, if (d.found == .link) .repointed else .now_file));
            return true;
        },
        // The link stays on disk: released, as a stale one is.
        .linked_parent => {
            if (!dry_run) try st.release(live_path);
            counts.skip += 1;
            try ctx.out.print("  {s}: {s}\n", .{ shown, mox.apply.parent_link.reason });
            return true;
        },
        .gone, .now_dir => {
            if (!dry_run) try st.forgetSymlink(live_path);
            return false;
        },
        .refused, .kept, .same_file, .ignored, .leave => return false,
    };
    if (dry_run) {
        counts.removed += 1;
        try ctx.out.print("  would remove {s} (composes to nothing)\n", .{shown});
        if (found == .link) try noteLinkNotKept(ctx, live_path, try st.linkNotKept(live_path));
        return true;
    }
    const snap: mox.apply.live_remove.Snap, const expect: ?[]const u8 = switch (found) {
        .link => |target| .{ .{ .link = target }, null },
        .file => |live| .{ .{ .file = live }, live },
    };
    if (!try replaceLive(ctx, st, live_path, shown, snap, .{ .expect = expect }, counts, snapshotted)) return true;
    try st.forgetSymlink(live_path);
    counts.removed += 1;
    try ctx.out.print("  removed {s} (composes to nothing)\n", .{shown});
    return true;
}

const StaleInput = struct {
    /// Live paths the tree and every generator's produced set name.
    keep: *const std.StringHashMap(void),
    tree: []const mox.source.tree.ManagedFile,
    /// Live paths `.mox/attributes.toml` released, through `stale.foldCase`.
    released: *const std.StringHashMap(void),
    ruleset: *const mox.source.ignore.match.RuleSet,
    force: bool,
    /// When set, only these stale paths are judged.
    only: ?*const std.StringHashMap(void) = null,
    dry_run: bool,
};

/// True after saying so when this repo and HOME expect a private layer
/// that is unavailable, or the state cannot be read to say whether they do:
/// every command that composes then exits 2 before it writes or removes
/// anything.
pub fn privateRefusal(ctx: *app.Ctx, cmd: []const u8) !bool {
    const context = ctx.context orelse return false;
    switch (try mox.state.expectsPrivate(ctx.alloc, ctx.io, context.paths.state_dir, context.paths.state_origin, context.paths.repo_dir, context.paths.home)) {
        .expects => |e| if (!e) return false,
        .refused => |why| {
            try ctx.err.writeAll(why);
            return true;
        },
        .unsupported => |errno| {
            try lock_mod.printUnsupported(ctx, errno);
            return true;
        },
    }
    if (try mox.private.layer.holdsSource(ctx.alloc, ctx.io, context.paths.private_dir)) return false;
    try ctx.err.print("{s}: private layer {f} is unavailable but held sources before; restore it, or run `mox private retire` to stop expecting it\n", .{ cmd, display.of(context.paths.private_dir, context.paths.home) });
    return true;
}

/// Warn, in `out`, of each attributes entry -- the repo's or the private
/// layer's -- that names neither a managed file nor one a generator
/// produces (`produced`, live paths). A tombstone and an entry that breaks
/// the schema are reported elsewhere.
pub fn warnUnmatchedEntries(ctx: *app.Ctx, out: *std.Io.Writer, tree: mox.source.tree.ManagedTree, produced: *const std.StringHashMap(void)) !void {
    const context = ctx.context.?;
    var managed = std.StringHashMap(void).init(ctx.alloc);
    for (tree.files) |f| try managed.put(f.live_path, {});
    for (tree.entry_errors) |e| try managed.put(e.live_path, {});
    for ([_]struct { []const u8, []const u8 }{ .{ context.paths.repo_dir, "attributes" }, .{ context.paths.private_dir, "private attributes" } }) |layer| {
        const attrs = mox.source.attributes.load(ctx.alloc, ctx.io, layer[0]) catch continue;
        var keys: std.ArrayList([]const u8) = .empty;
        var it = attrs.map.iterator();
        while (it.next()) |e| {
            if (e.value_ptr.released or e.value_ptr.err.len > 0) continue;
            try keys.append(ctx.alloc, e.key_ptr.*);
        }
        std.mem.sort([]const u8, keys.items, {}, struct {
            fn f(_: void, x: []const u8, y: []const u8) bool {
                return std.mem.lessThan(u8, x, y);
            }
        }.f);
        for (keys.items) |key| {
            const live = try mox.source.path.joinKeyOnto(ctx.alloc, context.paths.home, key);
            if (managed.contains(live) or produced.contains(live)) continue;
            try out.print("  WARN    {s} entry [\"{s}\"] matches no source\n", .{ layer[1], key });
        }
    }
}

/// True after naming an attributes file, the repo's or the private
/// layer's, that cannot be read or is not valid TOML: every command but
/// rollback then exits 2.
pub fn attributesFailure(ctx: *app.Ctx, cmd: []const u8) !bool {
    const context = ctx.context orelse return false;
    for ([_][2][]const u8{ .{ context.paths.repo_dir, ".mox/attributes.toml" }, .{ context.paths.private_dir, "private .mox/attributes.toml" } }) |f| {
        if (try mox.source.attributes.unusable(ctx.alloc, ctx.io, f[0], f[1])) |why| {
            try ctx.err.print("{s}: {s}\n", .{ cmd, why });
            return true;
        }
    }
    return false;
}

/// The options every orphan sweep and its preview judge with.
pub fn orphanOptions(ctx: *app.Ctx, st: *State, tree: mox.source.tree.ManagedTree, ruleset: *const mox.source.ignore.match.RuleSet, force: bool, dry_run: bool) !mox.apply.generated.Options {
    const context = ctx.context.?;
    const released_live = try ctx.alloc.create(std.StringHashMap(void));
    released_live.* = try mox.apply.stale.releasedSet(ctx.alloc, tree.released);
    const links = try ctx.alloc.create(std.StringHashMap(void));
    links.* = try mox.apply.stale.managedLinks(ctx.alloc, tree.files);
    return .{
        .st = st,
        .home = context.paths.home,
        .force = force,
        .dry_run = dry_run,
        .released_live = released_live,
        .links = links,
        .ruleset = ruleset,
    };
}

/// Record in `scan` what status and diff learned of `live` by composing it
/// as a generator, the way apply's run records it: a generator's files
/// that no ignore rule matches are kept, a failed one's prior files too.
pub fn scanGenerator(ctx: *app.Ctx, st: *const State, scan: *mox.apply.generated.OrphanScan, ruleset: *const mox.source.ignore.match.RuleSet, live: []const u8, gen_out: anyerror!?[]mox.compose.catB.GeneratedFile) !void {
    const context = ctx.context.?;
    const outs = (gen_out catch {
        try scan.failed(st, live);
        return;
    }) orelse return;
    try scan.walked(live);
    for (outs) |o| {
        const rel = try mox.source.path.liveKeyRelToHome(ctx.alloc, context.paths.home, o.live_path);
        if (!ruleset.isPathIgnored(rel, false)) try scan.kept(o.live_path);
    }
}

/// The repo tree with the private layer merged, or null after naming where
/// the private attributes file is not valid TOML: every command then exits 2.
pub fn mergePrivate(ctx: *app.Ctx, cmd: []const u8, base_tree: mox.source.tree.ManagedTree) !?mox.source.tree.ManagedTree {
    const context = ctx.context.?;
    return mox.private.layer.merge(ctx.alloc, ctx.io, base_tree, context.paths.private_dir, context.paths.home) catch |e| switch (e) {
        error.TomlParseError => {
            try ctx.err.print("{s}: {s}\n", .{ cmd, try mox.source.attributes.parseFailureNamed(ctx.alloc, ctx.io, context.paths.private_dir, "private .mox/attributes.toml") });
            return null;
        },
        else => return e,
    };
}

/// What `replaceLive` hands `live_remove` about the path it clears, as
/// `live_remove.Ctx` reads them.
const Clearing = struct {
    expect: ?[]const u8 = null,
    next: mox.state.Next = .gone,
};

/// Clear `live_path` through `live_remove` before mox writes something of
/// another kind there. False after reporting why it could not be cleared:
/// that file is skipped or failed, and the run goes on.
fn replaceLive(ctx: *app.Ctx, st: *State, live_path: []const u8, shown: []const u8, snap: mox.apply.live_remove.Snap, how: Clearing, counts: *Counts, snapshotted: *bool) !bool {
    const context = ctx.context.?;
    switch (mox.apply.live_remove.remove(ctx.alloc, ctx.io, .{ .home = context.paths.home, .st = st, .expect = how.expect, .next = how.next }, live_path, snap)) {
        .removed => {
            snapshotted.* = true;
            return true;
        },
        .left => |why| {
            counts.skip += 1;
            try ctx.out.print("  {s}: {s}\n", .{ shown, why });
            return false;
        },
        .failed => |why| {
            counts.fail += 1;
            try ctx.err.print("mox apply: {s}: {s}\n", .{ shown, why });
            return false;
        },
        .changed => {
            snapshotted.* = true;
            counts.fail += 1;
            try ctx.err.print("  CONFLICT {s} (changed underneath mox mid-apply; re-run 'mox apply')\n", .{shown});
            return false;
        },
    }
}

/// Say, for a dry run, that the snapshot of the link at `live_path` would
/// keep no target of it, for the reason `why` gives; nothing when it would.
fn noteLinkNotKept(ctx: *app.Ctx, live_path: []const u8, why: ?mox.state.generation.LinkReason) !void {
    const reason = why orelse return;
    const home = ctx.context.?.paths.home;
    try state_cli.printDropped(ctx.out, display.of(live_path, home), .{ .live = live_path, .lines = 0, .slots = 0, .link = reason }, home, true);
}

/// Replace the symlink mox planted at `live_path` (its target is the one
/// the symlink record holds) when the target is now a file: the link is
/// judged like any removal, then snapshotted, unlinked and forgotten, so the
/// file is written in its place and never through it into the file it
/// pointed at. A link the user made, or one mox planted that now points
/// elsewhere, is left for the write to handle as before.
/// False when the caller must not go on to write the file: the link could
/// not be removed (reported, and counted failed), or under
/// `dry_run` the replacement has been reported as the file's write.
fn dropPlantedLink(ctx: *app.Ctx, st: *State, live_path: []const u8, dry_run: bool, force: bool, units: *std.ArrayList(mox.apply.drift.Unit), counts: *Counts, snapshotted: *bool) !bool {
    const context = ctx.context.?;
    const shown = try display.alloc(ctx.alloc, live_path, context.paths.home);
    // A planted link rollback put back is drift: only --overwrite replaces
    // it, and nothing writes through it.
    if (try st.rolledBackLink(live_path)) |target| {
        if (!force) {
            counts.drift += 1;
            try units.append(ctx.alloc, .{ .path = live_path, .kind = .whole_file, .first_contact = true });
            return false;
        }
        if (dry_run) {
            counts.ok += 1;
            try ctx.out.print("  would replace the symlink rollback put back at {s} with a file\n", .{shown});
            try noteLinkNotKept(ctx, live_path, try st.linkNotKept(live_path));
            return false;
        }
        if (!try replaceLive(ctx, st, live_path, shown, .{ .link = target }, .{}, counts, snapshotted)) return false;
        try st.forget(live_path);
        try ctx.out.print("  replaced the symlink rollback put back at {s} with a file\n", .{shown});
        return true;
    }
    const verdict = (try mox.apply.removable.plantedLink(ctx.alloc, ctx.io, st, context.paths.home, live_path)) orelse return true;
    switch (verdict) {
        .remove => |found| {
            if (dry_run) {
                counts.ok += 1;
                try ctx.out.print("  would replace the symlink mox planted at {s} with a file\n", .{shown});
                try noteLinkNotKept(ctx, live_path, try st.linkNotKept(live_path));
                return false;
            }
            if (!try replaceLive(ctx, st, live_path, shown, .{ .link = found.link }, .{}, counts, snapshotted)) return false;
            try st.forget(live_path);
            try ctx.out.print("  replaced the symlink mox planted at {s} with a file\n", .{shown});
            return true;
        },
        // The link is outside HOME's own tree now: mox can neither remove it
        // nor write the file, so the file fails until the directory is fixed.
        .linked_parent => {
            counts.fail += 1;
            try ctx.err.print("mox apply: {s}: {s}\n", .{ shown, mox.apply.parent_link.reason });
            return false;
        },
        else => return true,
    }
}

/// One tombstone this machine cannot match, as status and apply print it.
pub fn printUnmatched(out: *std.Io.Writer, u: mox.apply.stale.Unmatched, home: []const u8) !void {
    try out.print("  WARN    released {f} matches nothing mox manages", .{display.of(u.live_path, home)});
    if (u.managed) |m| try out.print("; managed {f} differs from it only in case", .{display.of(m, home)});
    try out.writeAll("\n");
}

/// Converge files whose source left the tree: an unedited whole file or
/// symlink mox wrote is removed snapshot-first, an edited one is drift, one
/// already gone is forgotten, and a partially owned one is left in place
/// with its records forgotten. A released path is forgotten and never
/// removed; an ignored one is left alone; the same file as a managed path
/// (a case-only rename) is forgotten, nothing removed.
fn sweepStale(ctx: *app.Ctx, st: *State, in: StaleInput, units: *std.ArrayList(mox.apply.drift.Unit), counts: *Counts, snapshotted: *bool) !void {
    const context = ctx.context.?;
    const stale = mox.apply.stale;
    const home = context.paths.home;
    const cands = try stale.find(ctx.alloc, st, home, in.keep);
    if (cands.len == 0) return;
    var live_paths: std.ArrayList([]const u8) = .empty;
    for (in.tree) |f| try live_paths.append(ctx.alloc, f.live_path);
    var inodes = try stale.inodesOf(ctx.alloc, ctx.io, live_paths.items);
    const links = try stale.managedLinks(ctx.alloc, in.tree);
    const jc: mox.apply.removable.Ctx = .{ .home = home, .keep = in.keep, .kept = &inodes, .ruleset = in.ruleset, .links = &links };
    for (cands) |c| {
        if (in.only) |only| if (!only.contains(c.live_path)) continue;
        const shown = try display.alloc(ctx.alloc, c.live_path, home);
        if (in.released.contains(try mox.apply.stale.foldCase(ctx.alloc, c.live_path))) {
            if (!in.dry_run) try st.release(c.live_path);
            continue;
        }
        switch (try mox.apply.removable.judge(ctx.alloc, ctx.io, jc, c.live_path, mox.apply.removable.wroteOf(c))) {
            .kept => {},
            .ignored => if (in.only != null) try ctx.out.print("  {s}: matched by .moxignore, left alone\n", .{shown}),
            .gone => if (!in.dry_run) try forgetAll(st, c.live_path),
            .same_file => |twin| if (!in.dry_run) {
                try st.forgetSameFile(c.live_path, twin);
                try st.forgetProvenance(c.live_path);
            },
            .now_dir => if (!in.dry_run) {
                try forgetAll(st, c.live_path);
                try ctx.out.print("  {s}: now a directory; its record is forgotten\n", .{shown});
            },
            .linked_parent => {
                if (!in.dry_run) try st.release(c.live_path);
                try ctx.out.print("  {s}: {s}\n", .{ shown, mox.apply.parent_link.reason });
            },
            .refused => |why| {
                try ctx.err.print("mox apply: {s}: no longer managed and {s}\n", .{ shown, why });
                counts.fail += 1;
            },
            .leave => {
                if (in.dry_run) {
                    try ctx.out.print("  would leave {s} in place (no longer managed)\n", .{shown});
                } else {
                    try st.release(c.live_path);
                    try ctx.out.print("  left {s} in place (no longer managed)\n", .{shown});
                }
            },
            .drift => |d| if (!in.force) {
                counts.drift += 1;
                try units.append(ctx.alloc, mox.apply.drift.vanished(c.live_path));
            } else try removeStale(ctx, st, c, in, d.found, shown, counts, snapshotted),
            .remove => |f| try removeStale(ctx, st, c, in, f, shown, counts, snapshotted),
        }
    }
}

/// Remove one stale file or symlink as it was judged, snapshotting it first.
fn removeStale(ctx: *app.Ctx, st: *State, c: mox.apply.stale.Candidate, in: StaleInput, found: mox.apply.removable.Found, shown: []const u8, counts: *Counts, snapshotted: *bool) !void {
    if (in.dry_run) {
        counts.removed += 1;
        try ctx.out.print("  would remove {s} (no longer managed)\n", .{shown});
        if (found == .link) try noteLinkNotKept(ctx, c.live_path, try st.linkNotKept(c.live_path));
        return;
    }
    const snap: mox.apply.live_remove.Snap, const expect: ?[]const u8 = switch (found) {
        .link => |target| .{ .{ .link = target }, null },
        .file => |live| .{ .{ .file = live }, live },
    };
    if (!try replaceLive(ctx, st, c.live_path, shown, snap, .{ .expect = expect }, counts, snapshotted)) return;
    try forgetAll(st, c.live_path);
    counts.removed += 1;
    try ctx.out.print("  removed {s} (no longer managed)\n", .{shown});
}

/// Forget every record kind mox keeps for `live_path`, provenance included.
fn forgetAll(st: *State, live_path: []const u8) !void {
    try st.forget(live_path);
    try st.forgetProvenance(live_path);
}

/// Inputs to `applyRegularFile`: everything the per-file write path needs that
/// differs between a normal managed file and one generator output.
const RegularInput = struct {
    /// The key of the source the composed file came from.
    source_key: []const u8,
    live_path: []const u8,
    bytes: []const u8,
    prov_items: []const mox.provenance.map.Segment,
    manager_secret: bool,
    mode: u32,
    mode_explicit: bool,
    create_once: bool,
    force: bool,
    dry_run: bool,
    /// Every drifted unit this run collects, for the end-of-run report.
    units: *std.ArrayList(mox.apply.drift.Unit),
    /// Set when this write is one leaf of a generator's produced set: drift
    /// here folds into ONE `generated_set` unit scoped to `gen_scope` (the
    /// generator's own live path) instead of a per-leaf `whole_file` unit --
    /// a leaf path is not in the managed-file tree, so it cannot be
    /// `--overwrite`-scoped on its own. `gen_reported` dedupes repeat leaves
    /// of the same generator against a unit already added this run.
    gen_scope: ?[]const u8 = null,
    gen_reported: ?*std.StringHashMap(void) = null,
};

/// Write one composed regular file through the drift guard, pre-overwrite
/// snapshot, TOCTOU re-check, atomic write, and its record and provenance.
/// Shared by the normal apply loop and every generator output, so the
/// 1:1 write/snapshot/state machinery is not duplicated.
fn applyRegularFile(ctx: *app.Ctx, st: *State, in: RegularInput, counts: *Counts, snapshotted: *bool) !void {
    const context = ctx.context.?;
    const shown = try display.alloc(ctx.alloc, in.live_path, context.paths.home);
    // Kind guard BEFORE any open: a FIFO/socket/device at the live path would
    // block or misfire the read below, so it is reported and never opened.
    switch (mox.apply.write.guardLiveRead(ctx.io, in.live_path)) {
        .readable, .absent => {},
        .special => |k| {
            try ctx.err.print("mox apply: {s}: not a regular file ({s}); not written\n", .{ shown, @tagName(k) });
            counts.fail += 1;
            return;
        },
    }
    // A file whose composition inlined a resolved secret must NOT have its
    // cleartext cached: the content cache and snapshots are secret-aware.
    // The hash record is still stored (preimage-resistant).
    const contains_secret = mox.provenance.map.hasSecret(in.prov_items);
    // A dedicated-manager (op://|pass://) secret auto-restricts the file to
    // 0600 when it has no explicit mode. An explicit attribute mode overrides.
    const eff_mode = mox.apply.write.secretRestrictedMode(in.manager_secret, in.mode_explicit, in.mode, currentMode(ctx.io, in.live_path));
    const live: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(ctx.io, in.live_path, ctx.alloc, .limited(64 * 1024 * 1024)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => {
            try ctx.err.print("mox apply: {s}: read failed: {s}\n", .{ shown, @errorName(e) });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
    };
    const recorded = st.read(in.live_path);

    const disposition = mox.apply.applied.classify(recorded, live, in.bytes);
    switch (disposition) {
        .drift => if (!in.force) {
            if (in.gen_scope) |gen_live_path| {
                // No per-leaf row, and no per-leaf count: the whole generator
                // collapses to one unit, counted once regardless of how many
                // of its leaves drifted.
                const reported = in.gen_reported.?;
                if (!reported.contains(gen_live_path)) {
                    try reported.put(gen_live_path, {});
                    try in.units.append(ctx.alloc, mox.apply.drift.generatedSet(gen_live_path));
                    counts.drift += 1;
                }
            } else {
                counts.drift += 1;
                if (mox.apply.drift.wholeFile(in.live_path, recorded, live, in.bytes)) |u| {
                    try in.units.append(ctx.alloc, u);
                }
            }
            return;
        },
        .unchanged => {
            counts.unchanged += 1;
            if (!in.dry_run) {
                // Content matches, so writeAtomic never runs; heal drift of an
                // EXPLICITLY attributed mode. A default mode is left alone.
                if ((in.mode_explicit or in.manager_secret) and !liveIsSymlink(ctx.io, in.live_path)) {
                    mox.apply.write.setMode(in.live_path, eff_mode) catch |e| {
                        try ctx.err.print("mox apply: {s}: could not enforce mode: {s}\n", .{ shown, @errorName(e) });
                        try ctx.err.flush();
                    };
                }
                // A stale owned record from a formerly partial path would make
                // rollback withhold this file's whole-file restores forever.
                try st.forgetOwned(in.live_path);
                try st.record(in.live_path, in.bytes, in.source_key);
                if (!contains_secret) {
                    try st.recordContent(in.live_path, in.bytes);
                }
                try st.persistProvenance(in.live_path, in.bytes, in.prov_items);
            }
            try ctx.out.print("  unchanged {s}\n", .{shown});
            return;
        },
        .fresh_write, .safe_overwrite => {},
    }

    if (in.dry_run) {
        counts.ok += 1;
        try ctx.out.print("  would write {s}\n", .{shown});
        if (disposition != .fresh_write) {
            const next: mox.state.Next = .{ .file = .{ .bytes = in.bytes, .segments = in.prov_items } };
            if (try st.droppedOf(in.live_path, try st.copyOf(in.live_path, live.?), next)) |x|
                try state_cli.printDropped(ctx.out, display.of(in.live_path, context.paths.home), x, context.paths.home, true);
        }
        return;
    }
    // About to replace existing content: snapshot it first, masked when mox
    // wrote a secret into it, and refuse the overwrite if the snapshot
    // cannot be taken.
    if (disposition != .fresh_write) {
        st.keepPrior(context.paths.home, in.live_path, live.?, .{ .file = .{ .bytes = in.bytes, .segments = in.prov_items } }) catch |e| {
            try ctx.err.print("mox apply: {s}: snapshot failed, not overwriting: {s}\n", .{ shown, @errorName(e) });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        };
        snapshotted.* = true;
    }
    // TOCTOU guard: re-read right before the write to detect an interleaved
    // external edit that is not in the snapshot.
    if (!liveMatchesInitial(ctx.io, ctx.alloc, in.live_path, live)) {
        try ctx.err.print("  CONFLICT {s} (changed underneath mox mid-apply; re-run 'mox apply')\n", .{shown});
        counts.fail += 1;
        return;
    }
    mox.apply.write.writeAtomic(ctx.io, in.live_path, in.bytes, eff_mode) catch |e| {
        try ctx.err.print("mox apply: {s}: write failed: {s}\n", .{ shown, @errorName(e) });
        try ctx.err.flush();
        counts.fail += 1;
        return;
    };
    if (!in.create_once) {
        try st.forgetOwned(in.live_path);
        try st.record(in.live_path, in.bytes, in.source_key);
        if (!contains_secret) {
            try st.recordContent(in.live_path, in.bytes);
        }
        try st.persistProvenance(in.live_path, in.bytes, in.prov_items);
    }
    counts.ok += 1;
    try ctx.out.print("  {s} {s}\n", .{ if (in.create_once) "seeded" else "wrote", shown });
}

/// Inputs to `applyPartialFile`: the composed text plus everything the
/// partial pipeline needs from the managed file and the apply flags.
const PartialInput = struct {
    file: mox.source.tree.ManagedFile,
    bytes: []const u8,
    prov_items: []const mox.provenance.map.Segment,
    manager_secret: bool,
    force: bool,
    dry_run: bool,
    skip_scripts: bool,
    /// Every drifted unit this run collects, for the end-of-run report.
    units: *std.ArrayList(mox.apply.drift.Unit),
    /// The check hook's wall-clock bound, resolved once per apply run.
    check_timeout_ms: i64,
    /// Directories named via `$MOX_PATH` by a stage that already ran
    /// this apply, prepended onto the check hook's PATH. Empty outside
    /// `mox apply` (rollback names no scripts, so it passes none).
    extra_path_dirs: []const []const u8 = &.{},
    mox_bin_dir: ?[]const u8 = null,
    /// The key of the source the owned record comes from.
    source_key: []const u8,
};

/// Run a partial file's `check` hook against `candidate`, materialized
/// in a private temp dir under the live basename. The child gets
/// MOX_CHECK_FILE and MOX_CHECK_DIR, runs with cwd at the repo root, and is
/// bounded by `timeout_ms` (the caller resolves MOX_CHECK_TIMEOUT_MS once per
/// run, not once per call, so a junk override warns exactly once). Returns
/// true on acceptance; any other outcome reports the refusal (with the
/// child's tail output), bumps `fail_count`, and returns false. Public
/// because rollback runs the same hook before re-patching a partial target.
/// `extra_path_dirs` is prepended onto the child's PATH -- empty for
/// rollback, which names no scripts of its own.
pub fn partialCheckAccepts(ctx: *app.Ctx, check_argv: []const []const u8, live_path: []const u8, candidate: []const u8, timeout_ms: i64, fail_count: *usize, extra_path_dirs: []const []const u8, mox_bin_dir: ?[]const u8) !bool {
    const context = ctx.context.?;
    const shown = try display.alloc(ctx.alloc, live_path, context.paths.home);
    // Keyed by live path: the state lock serializes applies, so no two runs
    // race on it, and a crash's leftover is overwritten on the next apply.
    const path_hash = mox.apply.applied.contentHashHex(live_path);
    const check_dir = try std.fs.path.join(ctx.alloc, &.{
        context.paths.state_dir, try std.mem.concat(ctx.alloc, u8, &.{ "check-", path_hash[0..16] }),
    });
    // The temp dir holds only the candidate (a checker may list it); the
    // output capture sits beside it.
    const out_path = try std.mem.concat(ctx.alloc, u8, &.{ check_dir, ".out" });
    const cand_path = try std.fs.path.join(ctx.alloc, &.{ check_dir, std.fs.path.basename(live_path) });
    const materialized = blk: {
        // The staging dir holds candidate cleartext (possibly a resolved
        // secret): created private to the user, and re-tightened in case a
        // crashed run's leftover dir is being adopted.
        const perms: std.Io.File.Permissions = if (std.Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;
        _ = std.Io.Dir.cwd().createDirPathStatus(ctx.io, check_dir, perms) catch break :blk false;
        mox.apply.write.setMode(check_dir, 0o700) catch break :blk false;
        std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = cand_path, .data = candidate }) catch break :blk false;
        break :blk true;
    };
    defer std.Io.Dir.cwd().deleteTree(ctx.io, check_dir) catch {};
    defer std.Io.Dir.cwd().deleteFile(ctx.io, out_path) catch {};
    if (!materialized) {
        try ctx.err.print("  ERROR   {s} (check {s} could not run: candidate not materialized)\n", .{ shown, check_argv[0] });
        try ctx.err.flush();
        fail_count.* += 1;
        return false;
    }

    var env_map = try context.env.createMap(ctx.alloc);
    try env_map.put("MOX_CHECK_FILE", cand_path);
    try env_map.put("MOX_CHECK_DIR", check_dir);
    if (extra_path_dirs.len > 0) {
        try env_map.put("PATH", try mox.apply.mox_path.prependToPath(ctx.alloc, env_map.get("PATH"), extra_path_dirs));
    }
    if (mox_bin_dir) |dir| {
        try env_map.put("PATH", try mox.apply.mox_path.prependToPath(ctx.alloc, env_map.get("PATH"), &.{dir}));
    }

    const res = mox.apply.run_scripts.runCheck(ctx.alloc, ctx.io, context.paths.repo_dir, check_argv, &env_map, out_path, timeout_ms) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.err.print("  ERROR   {s} (check {s} could not run: {s})\n", .{ shown, check_argv[0], @errorName(e) });
            try ctx.err.flush();
            fail_count.* += 1;
            return false;
        },
    };
    const why = res.refusal orelse return true;
    try ctx.err.print("  ERROR   {s} (check {s} refused the candidate: {s})\n", .{ shown, check_argv[0], why });
    try ctx.err.flush();
    if (res.tail.len > 0) {
        try ctx.err.print("mox apply:   check output:\n{s}", .{res.tail});
        try ctx.err.flush();
        if (res.tail[res.tail.len - 1] != '\n') try ctx.err.writeAll("\n");
    }
    fail_count.* += 1;
    return false;
}

/// Test seam, declared only in a test build: the shipped binary has no
/// `invariant_refusal` to reach, so the branch below reaching it would not
/// compile were it ever analyzed outside one.
pub const test_seam = if (builtin.is_test) struct {
    /// Makes a passing ownership invariant recheck report this error instead.
    pub var invariant_refusal: ?mox.apply.partial.VerifyError = null;
} else struct {};

/// `verdict` as the write path sees it, which a test build's seam can turn
/// from a pass into a refusal. No source or live file spells a shape that
/// makes the real recheck reject -- every shape it catches, the splice running
/// before it refuses first -- so a test reaches the refusal branch of a write
/// path only from there. `verdict` itself is evaluated identically either way.
pub fn invariantVerdict(verdict: mox.apply.partial.VerifyError!void) mox.apply.partial.VerifyError!void {
    try verdict;
    if (builtin.is_test) {
        if (test_seam.invariant_refusal) |forced| return forced;
    }
}

/// Write one partially owned file: compose is already done, so this runs
/// the declaration check, the per-path drift rule against the owned record,
/// the span splice with its invariant, the masked snapshot, and the
/// race-checked atomic write. Partial drift is skip-and-report; `--overwrite`
/// (or a scoped `--overwrite`) reasserts.
fn applyPartialFile(ctx: *app.Ctx, st: *State, in: PartialInput, counts: *Counts, snapshotted: *bool) !void {
    const context = ctx.context.?;
    const partial_mod = mox.apply.partial;
    const canon_mod = mox.apply.canonical;
    const owned_mod = mox.apply.owned;
    const live_path = in.file.live_path;
    const shown = try display.alloc(ctx.alloc, live_path, context.paths.home);
    const own_paths = in.file.own_paths;
    // The walk only attaches own_paths to structured targets.
    const format = in.file.format.?;

    const mode: mox.apply.applied.Mode = if (in.file.ownership == .disown) .disown else .own;
    var pdiag: partial_mod.Diag = .{};

    const owned = partial_mod.OwnedDoc.parse(ctx.alloc, format, in.bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OwnedUnparseable => {
            try ctx.err.print("  ERROR   {s} (composed source does not parse as {s})\n", .{ shown, @tagName(format) });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
    };

    // The own-declaration leaf rule, in the file's mode: every composed leaf
    // must lie under a declared path (own), or no declared path may be
    // populated (disown), checked before live is read or touched.
    switch (mode) {
        .own => if (try partial_mod.undeclaredLeaf(ctx.alloc, &owned, own_paths)) |leaf| {
            try ctx.err.print("  ERROR   {s} (composed leaf {s} is outside the declared own paths)\n", .{ shown, leaf });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
        .disown => if (try partial_mod.populatedDisownPath(ctx.alloc, &owned, own_paths)) |spelled| {
            try ctx.err.print("  ERROR   {s} (composed source defines content under disowned path {s})\n", .{ shown, spelled });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
    }

    // Per-path secret granularity: the declared paths in own mode, the
    // extraction's top-level sections in disown mode.
    const secret_scope: []const mox.source.tree.OwnPath = switch (mode) {
        .own => own_paths,
        .disown => try canon_mod.topLevelPaths(ctx.alloc, &owned),
    };
    const secret_flags = partial_mod.secretPathFlags(ctx.alloc, format, in.bytes, secret_scope, in.prov_items, &pdiag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.err.print("  ERROR   {s} (composed source: {s})\n", .{ shown, pdiag.text() });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
    };
    var any_secret = false;
    var secret_raws: std.ArrayList([]const u8) = .empty;
    for (secret_scope, secret_flags) |p, flagged| {
        if (flagged) {
            any_secret = true;
            try secret_raws.append(ctx.alloc, p.raw);
        }
    }

    // A symlinked live path runs the whole pipeline against its FINAL target:
    // the read follows the link, so the stat, the post-fsync recheck, and the
    // rename must address that same inode -- renaming onto the link path would
    // fork the file (a regular file over the link, stale bytes at the target).
    const live_target = mox.apply.write.resolvePartialLive(ctx.alloc, ctx.io, live_path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DanglingLink => {
            try ctx.err.print("  ERROR   {s} (live path is a dangling symlink; fix or remove the link)\n", .{shown});
            counts.fail += 1;
            return;
        },
    };
    // Kind guard BEFORE any open: a FIFO/socket/device at the (resolved) live
    // path would block the read below, so it is reported and never opened.
    switch (mox.apply.write.guardLiveRead(ctx.io, live_target)) {
        .readable, .absent => {},
        .special => |k| {
            try ctx.err.print("  ERROR   {s} (not a regular file: {s})\n", .{ shown, @tagName(k) });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
    }
    // Stat BEFORE the read: a write landing between the two moves the stat
    // identity past what the candidate was built from, so the post-fsync
    // recheck refuses (the safe direction) instead of missing it.
    const pre_stat = mox.apply.write.liveStat(ctx.io, live_target);
    const live: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(ctx.io, live_target, ctx.alloc, .limited(64 * 1024 * 1024)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => {
            try ctx.err.print("mox apply: {s}: read failed: {s}\n", .{ shown, @errorName(e) });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
    };
    const live_stat: ?mox.apply.write.LiveStat = if (live != null) pre_stat else null;
    const live_text = live orelse "";

    const live_doc = partial_mod.OwnedDoc.parse(ctx.alloc, format, live_text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OwnedUnparseable => {
            try ctx.err.print("  ERROR   {s} ({s}; the live file does not parse, and mox cannot patch what it cannot preserve)\n", .{ shown, try partial_mod.liveParseError(ctx.alloc, format, live_text, try std.fmt.allocPrint(ctx.alloc, "live {s}", .{shown})) });
            counts.fail += 1;
            return;
        },
    };

    var record = try st.readOwned(live_path);
    if (record) |r| if (r.canonical_missing) |m| {
        if (!in.force) {
            try ctx.err.print("  ERROR   {s} ({s})\n", .{ shown, try owned_mod.canonicalMissingWhy(ctx.alloc, m, shown) });
            counts.fail += 1;
            return;
        }
        const missing = switch (m) {
            .blob => |path| try std.fmt.allocPrint(ctx.alloc, ", {s},", .{path}),
            .unrecorded => " (no canonical blob recorded)",
        };
        try ctx.out.print("  {s}: its owned record's canonical text{s} was missing; {s} the owned keys from the source\n", .{ shown, missing, if (in.dry_run) "would write" else "writing" });
        record = null;
    };
    const record_paths: []const mox.source.tree.OwnPath = if (record) |r| try owned_mod.parseRawPaths(ctx.alloc, r.own_paths) else &.{};

    const composed_canon = switch (mode) {
        .own => try canon_mod.canonicalOwned(ctx.alloc, &owned, own_paths),
        .disown => try canon_mod.canonicalComplement(ctx.alloc, &owned, own_paths),
    };

    // A missing live file is a creation, classified as a plain write; an
    // existing one takes the drift rule against the owned record.
    const class: owned_mod.Class = if (live == null)
        .outdated
    else
        try owned_mod.classifyMode(ctx.alloc, mode, &owned, &live_doc, own_paths, record, record_paths);

    if (class == .drift and !in.force) {
        counts.drift += 1;
        if (mox.apply.drift.ownedFile(live_path, class, record)) |u| try in.units.append(ctx.alloc, u);
        return;
    }
    // Live content already at the composed state (or a fresh target): the
    // drift rule is moot, exactly as whole-file `unchanged` precedes it.
    const live_matches = class == .clean;

    const record_current = blk: {
        const r = record orelse break :blk false;
        if (r.mode != mode) break :blk false;
        if (r.secret != any_secret) break :blk false;
        const cur_raws = try ctx.alloc.alloc([]const u8, own_paths.len);
        for (own_paths, cur_raws) |p, *o| o.* = p.raw;
        if (!owned_mod.sameRawSet(ctx.alloc, r.own_paths, cur_raws)) break :blk false;
        if (!owned_mod.sameRawSet(ctx.alloc, r.secret_paths, secret_raws.items)) break :blk false;
        if (r.secret) {
            const h = mox.apply.applied.contentHashHex(composed_canon);
            break :blk r.canonical_hash != null and std.mem.eql(u8, &h, &r.canonical_hash.?);
        }
        break :blk std.mem.eql(u8, r.canonical.?, composed_canon);
    };

    if (live_matches) {
        counts.unchanged += 1;
        if (in.dry_run or record_current) {
            // An unchanged file writes nothing, so a current record that
            // does not yet name this run's part is given it in place.
            if (!in.dry_run and record_current and !std.mem.eql(u8, &st.entry(live_path).?.part, &st.part)) {
                try st.recordOwned(live_path, record.?, in.source_key);
            }
            try ctx.out.print("  unchanged {s}\n", .{shown});
        } else {
            // Clean adoption: the live owned content is already the composed
            // content, so only the record is established; no byte changes.
            try writeOwnedRecord(st, live_path, mode, composed_canon, any_secret, own_paths, secret_raws.items, in.source_key);
            try ctx.out.print("  adopted {s} (live owned content matches the source)\n", .{shown});
        }
        return;
    }

    if (in.dry_run) {
        counts.ok += 1;
        if (live == null) {
            try ctx.out.print("  would create {s}\n", .{shown});
        } else {
            try ctx.out.print("  would write {s}\n", .{shown});
            if (try st.provenanceNamesSecret(live_path)) {
                if (try st.droppedOf(live_path, try st.copyOf(live_path, live_text), .unrecorded)) |x|
                    try state_cli.printDropped(ctx.out, display.of(live_path, context.paths.home), x, context.paths.home, true);
            }
        }
        return;
    }

    // A check-bearing file must never be installed unvalidated: under
    // --skip-scripts the hook does not run, so the write is skipped too.
    if (in.skip_scripts and in.file.check_argv.len > 0) {
        counts.skip += 1;
        try ctx.out.print("  skipped {s} (check skipped)\n", .{shown});
        return;
    }

    const candidate = switch (mode) {
        .own => partial_mod.replaceOwned(ctx.alloc, format, live_text, own_paths, &owned, &pdiag),
        .disown => partial_mod.replaceDisowned(ctx.alloc, format, live_text, own_paths, in.bytes, &pdiag),
    } catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.err.print("  ERROR   {s} ({s})\n", .{ shown, pdiag.text() });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
    };
    invariantVerdict(switch (mode) {
        .own => partial_mod.verifyInvariant(ctx.alloc, format, live_text, candidate, own_paths, &owned, &pdiag),
        .disown => partial_mod.verifyDisownInvariant(ctx.alloc, format, live_text, candidate, own_paths, in.bytes, &owned, &pdiag),
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.err.print("  ERROR   {s} (invariant check failed: {s})\n", .{ shown, pdiag.text() });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
    };
    if (in.file.check_argv.len > 0) {
        if (!try partialCheckAccepts(ctx, in.file.check_argv, live_path, candidate, in.check_timeout_ms, &counts.fail, in.extra_path_dirs, in.mox_bin_dir)) return;
    }

    if (live != null) {
        // Snapshot the whole pre-write live file, with values under
        // secret-bearing owned paths (recorded or current) masked, so the
        // snapshot never stores a secret mox wrote; a file mox last wrote
        // whole with a secret is kept as any such whole file is.
        const recorded_secret: []const mox.source.tree.OwnPath = if (record) |r| try owned_mod.parseRawPaths(ctx.alloc, r.secret_paths) else &.{};
        var current_secret: std.ArrayList(mox.source.tree.OwnPath) = .empty;
        for (secret_scope, secret_flags) |p, flagged| {
            if (flagged) try current_secret.append(ctx.alloc, p);
        }
        const mask_paths = try owned_mod.unionPaths(ctx.alloc, recorded_secret, current_secret.items);
        const snap_content = partial_mod.maskSecretPaths(ctx.alloc, format, live_text, mask_paths) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.MaskFailed => {
                try ctx.err.print("mox apply: {s}: snapshot masking failed, not overwriting\n", .{shown});
                try ctx.err.flush();
                counts.fail += 1;
                return;
            },
        };
        const kept: anyerror!void = if (try st.provenanceNamesSecret(live_path))
            st.keepPrior(context.paths.home, live_path, live_text, .unrecorded)
        else
            st.saveOwned(context.paths.home, live_path, snap_content, !std.mem.eql(u8, snap_content, live_text));
        kept catch |e| {
            try ctx.err.print("mox apply: {s}: snapshot failed, not overwriting: {s}\n", .{ shown, @errorName(e) });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        };
        snapshotted.* = true;
    }

    const eff_mode = mox.apply.write.secretRestrictedMode(in.manager_secret, in.file.mode_explicit, in.file.mode, currentMode(ctx.io, live_target));
    mox.apply.write.writeAtomicPartial(ctx.io, live_target, candidate, eff_mode, live_stat) catch |e| switch (e) {
        error.LiveChangedDuringWrite => {
            try ctx.err.print("  CONFLICT {s} (changed underneath mox mid-apply; re-run 'mox apply')\n", .{shown});
            counts.fail += 1;
            return;
        },
        else => {
            try ctx.err.print("mox apply: {s}: write failed: {s}\n", .{ shown, @errorName(e) });
            try ctx.err.flush();
            counts.fail += 1;
            return;
        },
    };

    try writeOwnedRecord(st, live_path, mode, composed_canon, any_secret, own_paths, secret_raws.items, in.source_key);
    counts.ok += 1;
    try ctx.out.print("  {s} {s}\n", .{ if (live == null) "created" else "wrote", shown });
}

fn writeOwnedRecord(
    st: *State,
    live_path: []const u8,
    mode: mox.apply.applied.Mode,
    composed_canon: []const u8,
    any_secret: bool,
    own_paths: []const mox.source.tree.OwnPath,
    secret_raws: []const []const u8,
    source_key: []const u8,
) !void {
    const raws = try st.arena.alloc([]const u8, own_paths.len);
    for (own_paths, raws) |p, *o| o.* = p.raw;
    // The path is partial now: whole-file records and line provenance left by
    // a prior whole-file era are dead state no partial consumer reads.
    try st.forgetWholeFile(live_path);
    try st.forgetProvenance(live_path);
    try st.recordOwned(live_path, .{
        .mode = mode,
        .canonical = if (any_secret) null else composed_canon,
        .canonical_hash = if (any_secret) mox.apply.applied.contentHashHex(composed_canon) else null,
        .secret = any_secret,
        .own_paths = raws,
        .secret_paths = secret_raws,
    }, source_key);
}

/// Apply a GENERATOR file, or report it is not one. Returns false when `file`
/// is a normal managed file (the caller composes it the usual way). Returns
/// true after fanning out: each produced output is written through
/// `applyRegularFile` and the generator's state is recorded in `gen_states` for
/// the deferred prune and record pass. An output whose rendered path matches an
/// ignore rule is skipped individually (not written, not kept) while its
/// siblings still materialize. A rendered path colliding with a regular
/// managed target or another generator's output, escaping the target dir via a
/// symlinked parent, or a compose failure, fails that generator whole (it
/// produces nothing, prunes nothing, and its prior leaves stay protected).
fn applyGenerator(
    ctx: *app.Ctx,
    st: *State,
    file: mox.source.tree.ManagedFile,
    bindings: *const mox.dsl.resolver.Resolver,
    m_state: *const mox.machine.state.MachineState,
    secrets: mox.compose.catB.SecretCtx,
    force: bool,
    dry_run: bool,
    units: *std.ArrayList(mox.apply.drift.Unit),
    reported_generators: *std.StringHashMap(void),
    counts: *Counts,
    snapshotted: *bool,
    produced: *std.StringHashMap(void),
    regular_live: *std.StringHashMap(void),
    gen_states: *std.ArrayList(GenState),
    ruleset: *const mox.source.ignore.match.RuleSet,
    home: []const u8,
) !bool {
    const shown = try display.alloc(ctx.alloc, file.live_path, home);
    var diag: mox.compose.interp.Diag = .{};
    const gen = mox.compose.catB.composeGenerator(ctx.alloc, ctx.io, file, bindings, m_state, secrets, &diag) catch |e| {
        // A source that cannot be read is no generator failure yet: report
        // it as status and diff do.
        const what = switch (e) {
            error.AccessDenied, error.PermissionDenied, error.IsDir, error.NotDir, error.FileNotFound => "compose failed",
            else => "generator failed",
        };
        try ctx.err.print("mox apply: {s}: {s}: {s}\n", .{ shown, what, @errorName(e) });
        try ctx.err.flush();
        if (diag.capture()) |cap|
            try ctx.err.print("mox apply:   failing item: {s}\n", .{cap});
        try ctx.err.flush();
        counts.fail += 1;
        // It IS a generator (compose recognized and then failed): consume it so
        // the caller does not also try to compose it as a normal file. Record it
        // as failed so its prior leaves are protected and its produced set is
        // kept.
        try recordFailedGenerator(st, file, gen_states);
        return true;
    };
    const outputs = gen orelse return false;

    const base_dir = std.fs.path.dirname(file.live_path) orelse file.live_path;

    // Guards, run BEFORE any write: a generated path equal to a regular managed
    // target or another generator's output this apply, or one that escapes the
    // target dir through a pre-existing symlinked parent component, aborts the
    // whole generator so no half-owned or misplaced set is written.
    for (outputs) |o| {
        const collides_regular = regular_live.contains(o.live_path) and !std.mem.eql(u8, o.live_path, file.live_path);
        if (collides_regular or produced.contains(o.live_path)) {
            try ctx.err.print("mox apply: {s}: generated path collides with another managed file: {f}\n", .{ shown, display.of(o.live_path, home) });
            try ctx.err.flush();
            counts.fail += 1;
            try recordFailedGenerator(st, file, gen_states);
            return true;
        }
        if (std.mem.indexOfScalar(u8, o.live_path, '\n') != null) {
            try ctx.err.print("mox apply: {s}: a generated path holding a newline cannot be recorded\n", .{shown});
            try ctx.err.flush();
            counts.fail += 1;
            try recordFailedGenerator(st, file, gen_states);
            return true;
        }
        if (generatedParentEscapes(ctx.io, base_dir, o.live_path)) {
            try ctx.err.print("mox apply: {s}: generated path escapes the target dir through a symlink: {f}\n", .{ shown, display.of(o.live_path, home) });
            try ctx.err.flush();
            counts.fail += 1;
            try recordFailedGenerator(st, file, gen_states);
            return true;
        }
    }

    // Current produced set, to record and for the global keep-set.
    var current: std.ArrayList([]const u8) = .empty;
    for (outputs) |o| {
        // A generated output whose rendered path matches an ignore rule (itself
        // or a containing directory) is outside mox's management, same as any
        // other source: never written, never added to the keep set.
        const rel = try mox.source.path.liveKeyRelToHome(ctx.alloc, home, o.live_path);
        if (ruleset.isPathIgnored(rel, false)) {
            try ctx.out.print("  skipping {f} (ignored)\n", .{display.of(o.live_path, home)});
            continue;
        }
        try current.append(ctx.alloc, o.live_path);
        try produced.put(o.live_path, {});
        // Not written, but still this generator's: kept, never pruned.
        if (o.invalid) |why| {
            counts.fail += 1;
            try ctx.err.print("  ERROR   {f} ({s})\n", .{ display.of(o.live_path, home), why });
            continue;
        }
        // A link mox planted here is replaced as any target turning into a
        // file replaces it, never written through.
        if (!try dropPlantedLink(ctx, st, o.live_path, dry_run, force, units, counts, snapshotted)) continue;
        try applyRegularFile(ctx, st, .{
            .source_key = file.source_base_path,
            .live_path = o.live_path,
            .bytes = o.content,
            .prov_items = o.prov,
            .manager_secret = o.manager_secret,
            .mode = 0o644,
            .mode_explicit = false,
            .create_once = false,
            .units = units,
            .gen_scope = file.live_path,
            .gen_reported = reported_generators,
            .force = force,
            .dry_run = dry_run,
        }, counts, snapshotted);
    }

    try gen_states.append(ctx.alloc, .{
        .live_path = file.live_path,
        .source_key = file.source_base_path,
        .prior = st.produced(file.live_path),
        .current = try current.toOwnedSlice(ctx.alloc),
        .succeeded = true,
    });
    return true;
}

/// Record a generator that could not produce a valid set this run (compose
/// error, path collision, or symlink escape). It prunes nothing; its prior
/// leaves feed the global keep set so the sweep and other prunes leave them be.
fn recordFailedGenerator(st: *const State, file: mox.source.tree.ManagedFile, gen_states: *std.ArrayList(GenState)) !void {
    try gen_states.append(st.arena, .{ .live_path = file.live_path, .source_key = file.source_base_path, .prior = st.produced(file.live_path), .current = &.{}, .succeeded = false });
}

/// Reject a generated output whose path would reach outside the generator's
/// target dir through a pre-existing symlinked directory component. `keyEscapes`
/// is textual; the rendered tail is DATA-DERIVED, so a component like `sub` that
/// is a symlink to `/etc` would land the write on `/etc/...`. Walk each ancestor
/// directory below `base_dir` with a no-follow stat and reject any symlink.
fn generatedParentEscapes(io: std.Io, base_dir: []const u8, live_path: []const u8) bool {
    if (!std.mem.startsWith(u8, live_path, base_dir)) return true;
    var i = base_dir.len;
    while (i < live_path.len and std.fs.path.isSep(live_path[i])) i += 1;
    while (i < live_path.len) : (i += 1) {
        if (!std.fs.path.isSep(live_path[i])) continue;
        const st = std.Io.Dir.cwd().statFile(io, live_path[0..i], .{ .follow_symlinks = false }) catch continue;
        if (st.kind == .sym_link) return true;
    }
    return false;
}

/// True when the live path's CURRENT content still equals `initial` (the copy
/// apply read, classified, and snapshotted). Used just before a write to detect
/// an interleaved external edit. An unreadable path or a re-read error counts as
/// "changed" (conservative: refuse the write). Absent-and-was-absent matches.
fn liveMatchesInitial(io: std.Io, arena: std.mem.Allocator, live_path: []const u8, initial: ?[]const u8) bool {
    // An entry that became a special inode since the initial read counts as
    // "changed" (refuse) without opening it -- a FIFO read would block here.
    switch (mox.apply.write.guardLiveRead(io, live_path)) {
        .special => return false,
        .readable, .absent => {},
    }
    const now: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(io, live_path, arena, .limited(64 * 1024 * 1024)) catch |e| switch (e) {
        error.FileNotFound => null,
        else => return false,
    };
    if (initial == null and now == null) return true;
    if (initial == null or now == null) return false;
    return std.mem.eql(u8, initial.?, now.?);
}

test "liveMatchesInitial: true only when the path still holds what was read, absence included" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try std.process.currentPathAlloc(io, a);
    const base = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const p = try std.fs.path.join(a, &.{ base, "f" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "orig\n" });

    // Unchanged since the initial read -> safe to write.
    try std.testing.expect(liveMatchesInitial(io, a, p, "orig\n"));
    // An external writer changed it -> refuse the write.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "external edit\n" });
    try std.testing.expect(!liveMatchesInitial(io, a, p, "orig\n"));
    // Absent and was absent (a fresh-write target that stayed absent).
    const gone = try std.fs.path.join(a, &.{ base, "gone" });
    try std.testing.expect(liveMatchesInitial(io, a, gone, null));
    // Was absent, now a file appeared -> refuse (do not clobber it).
    try std.testing.expect(!liveMatchesInitial(io, a, p, null));
}

/// The current unix mode (permission bits) of `live_path`, or null when it is
/// absent or the platform has no mode bits. Lets an auto-restricted secret file
/// respect a mode the user already made at least as private.
fn currentMode(io: std.Io, live_path: []const u8) ?u32 {
    if (!std.Io.File.Permissions.has_executable_bit) return null;
    const st = std.Io.Dir.cwd().statFile(io, live_path, .{ .follow_symlinks = false }) catch return null;
    return @intCast(st.permissions.toMode() & 0o777);
}

/// True when `live_path` is itself a symlink (no-follow). chmod follows links,
/// so the caller skips mode enforcement here rather than touch the link target.
fn liveIsSymlink(io: std.Io, live_path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, live_path, .{ .follow_symlinks = false }) catch return false;
    return st.kind == .sym_link;
}

/// Recoverable bytes to snapshot before replacing a live entry with a symlink:
/// a regular file's content, or a link's target string. Best-effort; an
/// unreadable regular file yields its own snapshot-empty marker only after the
/// caller has already decided to proceed under --overwrite.
fn snapshotContentForSite(io: std.Io, arena: std.mem.Allocator, live_path: []const u8, site: mox.apply.applied.SymSite) []const u8 {
    return switch (site) {
        .symlink => |target| target,
        // `.other` also covers a FIFO/socket/device, whose "content" is not
        // readable bytes: like the exact sweep, a special inode carries
        // nothing recoverable, and opening a FIFO would block -- check the
        // kind first and read only a regular file.
        else => switch (mox.apply.write.guardLiveRead(io, live_path)) {
            .readable => std.Io.Dir.cwd().readFileAlloc(io, live_path, arena, .limited(64 * 1024 * 1024)) catch "",
            .absent, .special => "",
        },
    };
}

pub const command = app.command(Spec, .{
    .name = "apply",
    .usage = "mox apply [--flags] [<paths...>]",
    .summary = "Compose all managed files and write to live paths",
    .details = "Never prompts about drift. --dry-run: report only; --overwrite: write through drifted files, scoped to any paths given; --skip-scripts: compose and write files, run no scripts, install no packages. A repo with a data/packages/ manifest has every package it declares and this machine lacks installed, after bootstrapping any declared manager that is absent; one this machine held and lost is left uninstalled for mox commit to settle. Exit 0 clean, 1 drift, or an astray or removed package left for a decision, 2 a genuine failure.",
    .group = .general,
    .needs_context = true,
}, run);
