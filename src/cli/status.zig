const std = @import("std");
const builtin = @import("builtin");
const cli = @import("cli");
const state_cli = @import("state.zig");
const State = mox.state.Draft;
const apply_cmd = @import("apply.zig");
const app = @import("app.zig");
const mox = @import("../root.zig");
const scope = @import("scope.zig");
const edit = @import("edit.zig");
const tty = @import("tty.zig");
const style = @import("style.zig");
const drift_report = @import("drift_report.zig");
const display = @import("display.zig");

/// Every label a file row can carry, in the order the summary names them.
/// One enum serves the row, the tally beside it and the exit code, so a
/// summary that disagreed with the rows it counted would have to name a label
/// that cannot be spelled.
const Label = enum {
    clean,
    outdated,
    drift,
    missing,
    stale,
    err,
    gated,

    fn text(self: Label) []const u8 {
        return switch (self) {
            .clean => "clean",
            .outdated => "OUTDATED",
            .drift => "DRIFT",
            .missing => "MISSING",
            .stale => "STALE",
            .err => "ERROR",
            .gated => "GATED",
        };
    }

    /// Whether this label counts against the exit code (the scripting
    /// contract: rc 1 when any file or package needs attention).
    fn problem(self: Label) bool {
        return switch (self) {
            .clean, .gated => false,
            .outdated, .drift, .missing, .stale, .err => true,
        };
    }
};

/// The file table's labels, counted. The summary line's only input AND the
/// file half of the exit code, which the package pass adds its problems to.
const Tally = struct {
    n: std.EnumArray(Label, usize) = .initFill(0),

    fn add(self: *Tally, label: Label) void {
        self.n.getPtr(label).* += 1;
    }

    fn get(self: Tally, label: Label) usize {
        return self.n.get(label);
    }

    /// Rows that need attention. The summary's leading count and the file
    /// half of the exit code are both this call, so they are one value.
    fn attention(self: Tally) usize {
        var total: usize = 0;
        for (std.enums.values(Label)) |l| {
            if (l.problem()) total += self.n.get(l);
        }
        return total;
    }
};

/// The one-line summary under the file table: what needs attention, named by
/// label, then what does not. `actionable_only` is `--drift`, where the clean
/// and gated rows were never printed and so are not summarized -- and where a
/// run with nothing to report says nothing at all, as the table does.
fn printFileSummary(w: *std.Io.Writer, t: Tally, actionable_only: bool) !void {
    const n = t.attention();
    if (n == 0) {
        if (actionable_only) return;
        try w.print("  Nothing to do. {d} clean, {d} gated.\n", .{ t.get(.clean), t.get(.gated) });
        return;
    }
    try w.print("  {d} need attention: ", .{n});
    var first = true;
    for (std.enums.values(Label)) |l| {
        if (!l.problem()) continue;
        const c = t.get(l);
        if (c == 0) continue;
        if (!first) try w.writeAll(", ");
        try w.print("{d} {s}", .{ c, l.text() });
        first = false;
    }
    if (actionable_only) {
        try w.writeAll(".\n");
    } else {
        try w.print(". {d} clean, {d} gated.\n", .{ t.get(.clean), t.get(.gated) });
    }
}

/// The one-line summary closing the packages section, in the shape the file
/// summary uses. A refused pass has no counts to give -- nothing was reached
/// -- so it names the line that says why instead of reading as a clean
/// machine.
fn printPackageSummary(w: *std.Io.Writer, pkgs: Packages, actionable_only: bool) !void {
    if (pkgs.broken) {
        try w.writeAll("  Packages: the pass was refused; see the mox status: packages: line above.\n");
        return;
    }
    const counts = [_]struct { n: usize, word: []const u8 }{
        .{ .n = pkgs.report.missingCount(), .word = "missing" },
        .{ .n = pkgs.report.removedCount(), .word = "removed" },
        .{ .n = pkgs.report.untrackedCount(), .word = "untracked" },
        .{ .n = pkgs.report.astrayCount(), .word = "astray" },
        .{ .n = pkgs.report.uncheckedCount(), .word = "unchecked" },
        .{ .n = pkgs.report.broken.len, .word = "broken" },
        .{ .n = if (actionable_only) 0 else pkgs.report.gatedCount(), .word = "gated" },
    };
    var total: usize = 0;
    for (counts) |c| total += c.n;
    if (total == 0) {
        try w.writeAll("  Packages: nothing to do.\n");
        return;
    }
    try w.writeAll("  Packages:");
    var first = true;
    for (counts) |c| {
        if (c.n == 0) continue;
        try w.print("{s} {d} {s}", .{ if (first) "" else ",", c.n, c.word });
        first = false;
    }
    try w.writeAll(".\n");
}

/// What the orphan sweep would do, judged exactly as apply judges it:
/// `scan` is what this run learned of the tree's generators.
pub fn orphanPlan(ctx: *app.Ctx, st: *State, tree: mox.source.tree.ManagedTree, ruleset: *const mox.source.ignore.match.RuleSet, scan: *mox.apply.generated.OrphanScan) ![]const mox.apply.generated.OrphanGenerator {
    for (tree.files) |f| try scan.kept(f.live_path);
    const opts = try apply_cmd.orphanOptions(ctx, st, tree, ruleset, false, true);
    return mox.apply.generated.planOrphans(ctx.alloc, ctx.io, opts, scan);
}

/// A file a live generator produced last time and no longer does.
pub const Dropped = struct { generator: []const u8, leaf: []const u8 };

/// Record in `out` every file `gen_live`'s produced set lists that
/// `outputs` no longer produces.
pub fn noteDropped(ctx: *app.Ctx, st: *const State, out: *std.ArrayList(Dropped), gen_live: []const u8, outputs: []const mox.compose.catB.GeneratedFile) !void {
    const prior = st.produced(gen_live);
    for (prior) |leaf| {
        const still = for (outputs) |o| {
            if (std.mem.eql(u8, o.live_path, leaf)) break true;
        } else false;
        if (!still) try out.append(ctx.alloc, .{ .generator = gen_live, .leaf = leaf });
    }
}

pub const JudgedDrop = struct { drop: Dropped, verdict: mox.apply.removable.Verdict };

/// How the generator prune would judge each of `dropped`, once `scan`
/// knows every path still produced or managed.
pub fn judgeDropped(ctx: *app.Ctx, st: *State, tree: mox.source.tree.ManagedTree, ruleset: *const mox.source.ignore.match.RuleSet, scan: *mox.apply.generated.OrphanScan, dropped: []const Dropped) ![]const JudgedDrop {
    for (tree.files) |f| try scan.kept(f.live_path);
    var opts = try apply_cmd.orphanOptions(ctx, st, tree, ruleset, false, true);
    var kept: std.ArrayList([]const u8) = .empty;
    var kit = scan.keep.keyIterator();
    while (kit.next()) |k| try kept.append(ctx.alloc, k.*);
    const inodes = try ctx.alloc.create(mox.apply.stale.Kept);
    inodes.* = try mox.apply.stale.inodesOf(ctx.alloc, ctx.io, kept.items);
    opts.keep = &scan.keep;
    opts.kept_inodes = inodes;
    var out: std.ArrayList(JudgedDrop) = .empty;
    for (dropped) |d| try out.append(ctx.alloc, .{ .drop = d, .verdict = try mox.apply.generated.judgeLeaf(ctx.alloc, ctx.io, opts, d.leaf) });
    return out.toOwnedSlice(ctx.alloc);
}

fn droppedRows(ctx: *app.Ctx, judged: []const JudgedDrop, rows: *std.Io.Writer, tally: *Tally, units: *std.ArrayList(mox.apply.drift.Unit)) !void {
    const home = ctx.context.?.paths.home;
    var drifted = std.StringHashMap(void).init(ctx.alloc);
    for (judged) |j| {
        const shown = try display.alloc(ctx.alloc, j.drop.leaf, home);
        switch (j.verdict) {
            .kept, .gone, .now_dir, .ignored, .same_file, .leave => {},
            .remove => {
                tally.add(.stale);
                try rows.print("  {s:<8} {s} (its generator no longer produces it)\n", .{ Label.stale.text(), shown });
            },
            .linked_parent => {
                tally.add(.stale);
                try rows.print("  {s:<8} {s} (its generator no longer produces it; {s})\n", .{ Label.stale.text(), shown, mox.apply.parent_link.reason });
            },
            .drift => {
                tally.add(.drift);
                if (!(try drifted.getOrPut(j.drop.generator)).found_existing) try units.append(ctx.alloc, mox.apply.drift.generatedSet(j.drop.generator));
                try rows.print("  {s:<8} {s} (its generator no longer produces it)\n", .{ Label.drift.text(), shown });
            },
            .refused => |why| {
                tally.add(.err);
                try rows.print("  {s:<8} {s} (its generator no longer produces it; {s})\n", .{ Label.err.text(), shown, why });
            },
        }
    }
}

fn orphanRows(
    ctx: *app.Ctx,
    st: *State,
    tree: mox.source.tree.ManagedTree,
    ruleset: *const mox.source.ignore.match.RuleSet,
    scan: *mox.apply.generated.OrphanScan,
    rows: *std.Io.Writer,
    tally: *Tally,
    units: *std.ArrayList(mox.apply.drift.Unit),
) !void {
    const home = ctx.context.?.paths.home;
    for (try orphanPlan(ctx, st, tree, ruleset, scan)) |m| {
        if (m.released) continue;
        for (m.leaves) |leaf| {
            const shown = try display.alloc(ctx.alloc, leaf.path, home);
            switch (leaf.verdict) {
                .kept, .gone, .now_dir, .ignored, .same_file, .leave => {},
                .remove => {
                    tally.add(.stale);
                    try rows.print("  {s:<8} {s} (its generator left the tree)\n", .{ Label.stale.text(), shown });
                },
                .linked_parent => {
                    tally.add(.stale);
                    try rows.print("  {s:<8} {s} (its generator left the tree; {s})\n", .{ Label.stale.text(), shown, mox.apply.parent_link.reason });
                },
                .drift => {
                    tally.add(.drift);
                    try units.append(ctx.alloc, mox.apply.drift.vanished(leaf.path));
                    try rows.print("  {s:<8} {s} (its generator left the tree)\n", .{ Label.drift.text(), shown });
                },
                .refused => |why| {
                    tally.add(.err);
                    try rows.print("  {s:<8} {s} (its generator left the tree; {s})\n", .{ Label.err.text(), shown, why });
                },
            }
        }
    }
}

/// One row per file whose source left the tree: STALE where apply would
/// remove it or leave it no longer managed, DRIFT where it was edited.
/// The row of a file where mox planted a link, or rollback put one back,
/// when a file now belongs there: true once printed.
fn plantedRow(ctx: *app.Ctx, st: *const State, rows: *std.Io.Writer, tally: *Tally, units: *std.ArrayList(mox.apply.drift.Unit), live_path: []const u8, shown: []const u8, annot: []const u8) !bool {
    const context = ctx.context.?;
    // A planted link rollback put back is drift: only --overwrite replaces
    // it with the file.
    if (try st.rolledBackLink(live_path) != null) {
        tally.add(.drift);
        try units.append(ctx.alloc, .{ .path = live_path, .kind = .whole_file, .first_contact = true });
        try rows.print("  {s:<8} {s}{s}\n", .{ Label.drift.text(), shown, annot });
        return true;
    }
    // A symlink mox planted where a file now belongs: apply replaces it
    // without --overwrite, so it is an ordinary write.
    if (try mox.apply.removable.plantedLink(ctx.alloc, ctx.io, st, context.paths.home, live_path)) |v| switch (v) {
        .remove => {
            tally.add(.outdated);
            try rows.print("  {s:<8} {s}{s} (replace the symlink mox planted with a file)\n", .{ Label.outdated.text(), shown, annot });
            return true;
        },
        .linked_parent => {
            tally.add(.err);
            try rows.print("  {s:<8} {s}{s} ({s})\n", .{ Label.err.text(), shown, annot, mox.apply.parent_link.reason });
            return true;
        },
        else => {},
    };
    return false;
}

/// The row of a file whose source composes to nothing here. A link mox
/// applied there is judged by `removable.appliedLink`, the call apply's
/// `omitFile` makes: unchanged, it is pending removal (`STALE`); re-pointed
/// or replaced by a file, it is drift that apply keeps and reports. Failing
/// that, a whole file mox wrote is compared with its record as `omitFile`
/// compares it: `STALE` while it hashes as recorded, drift once edited.
/// Anything else (an owned file, a path mox never wrote, a link rollback put
/// back, nothing or a directory there) is simply not here -- `GATED`.
fn omittedRow(ctx: *app.Ctx, st: *const State, rows: *std.Io.Writer, tally: *Tally, units: *std.ArrayList(mox.apply.drift.Unit), live_path: []const u8, shown: []const u8, annot: []const u8) !void {
    if (try mox.apply.removable.appliedLink(ctx.alloc, ctx.io, st, ctx.context.?.paths.home, live_path)) |verdict| switch (verdict) {
        .remove => {
            tally.add(.stale);
            try rows.print("  {s:<8} {s}{s}\n", .{ Label.stale.text(), shown, annot });
            return;
        },
        .linked_parent => {
            tally.add(.stale);
            try rows.print("  {s:<8} {s}{s} ({s})\n", .{ Label.stale.text(), shown, annot, mox.apply.parent_link.reason });
            return;
        },
        .drift => |d| {
            tally.add(.drift);
            try units.append(ctx.alloc, mox.apply.drift.vanishedLink(live_path, if (d.found == .link) .repointed else .now_file));
            try rows.print("  {s:<8} {s}{s}\n", .{ Label.drift.text(), shown, annot });
            return;
        },
        .gone, .now_dir, .refused, .kept, .same_file, .ignored, .leave => {},
    };
    const recorded = st.read(live_path);
    const live: ?[]const u8 = if (recorded == null or mox.apply.write.guardLiveRead(ctx.io, live_path) == .special)
        null
    else
        std.Io.Dir.cwd().readFileAlloc(ctx.io, live_path, ctx.alloc, .limited(64 * 1024 * 1024)) catch null;
    if (recorded != null and live != null) {
        const live_hash = mox.apply.applied.contentHashHex(live.?);
        if (std.mem.eql(u8, &recorded.?, &live_hash)) {
            tally.add(.stale);
            try rows.print("  {s:<8} {s}{s}\n", .{ Label.stale.text(), shown, annot });
        } else {
            tally.add(.drift);
            try units.append(ctx.alloc, mox.apply.drift.vanished(live_path));
            try rows.print("  {s:<8} {s}{s}\n", .{ Label.drift.text(), shown, annot });
        }
        return;
    }
    tally.add(.gated);
    try rows.print("  {s:<8} {s}{s}\n", .{ Label.gated.text(), shown, annot });
}

fn staleRows(
    ctx: *app.Ctx,
    st: *const State,
    tree: mox.source.tree.ManagedTree,
    ruleset: *const mox.source.ignore.match.RuleSet,
    scan: *const mox.apply.generated.OrphanScan,
    rows: *std.Io.Writer,
    tally: *Tally,
    units: *std.ArrayList(mox.apply.drift.Unit),
) !void {
    const context = ctx.context.?;
    const stale = mox.apply.stale;
    const home = context.paths.home;
    const cands = try stale.candidatesOf(ctx.alloc, st, home, tree);
    if (cands.len == 0) return;
    var live_paths: std.ArrayList([]const u8) = .empty;
    for (tree.files) |f| try live_paths.append(ctx.alloc, f.live_path);
    var inodes = try stale.inodesOf(ctx.alloc, ctx.io, live_paths.items);
    const links = try stale.managedLinks(ctx.alloc, tree.files);
    const jc: mox.apply.removable.Ctx = .{ .home = home, .keep = &scan.keep, .kept = &inodes, .ruleset = ruleset, .links = &links };
    for (cands) |c| {
        const shown = try display.alloc(ctx.alloc, c.live_path, home);
        switch (try mox.apply.removable.judge(ctx.alloc, ctx.io, jc, c.live_path, mox.apply.removable.wroteOf(c))) {
            .kept, .gone, .now_dir, .same_file, .ignored => {},
            .linked_parent => {
                tally.add(.stale);
                try rows.print("  {s:<8} {s} (no longer managed; {s})\n", .{ Label.stale.text(), shown, mox.apply.parent_link.reason });
            },
            .remove, .leave => {
                tally.add(.stale);
                try rows.print("  {s:<8} {s} (no longer managed)\n", .{ Label.stale.text(), shown });
            },
            .drift => {
                tally.add(.drift);
                try units.append(ctx.alloc, mox.apply.drift.vanished(c.live_path));
                try rows.print("  {s:<8} {s} (no longer managed)\n", .{ Label.drift.text(), shown });
            },
            .refused => |why| {
                tally.add(.err);
                try rows.print("  {s:<8} {s} (no longer managed; {s})\n", .{ Label.err.text(), shown, why });
            },
        }
    }
}

/// The `ERROR` row of a file that failed to compose: a format violation's
/// report, else the error and the failing item `diag` names. A symlink and a
/// regular file both print through this, so the two rows say the same thing.
fn composeFailedRow(rows: *std.Io.Writer, shown: []const u8, annot: []const u8, e: anyerror, diag: *const mox.compose.interp.Diag) !void {
    if (e == error.FormatViolation) {
        const rep_ = mox.compose.validate.splitReport(diag.capture() orelse "?");
        try rows.print("  {s:<8} {s}{s} ({s})\n", .{ Label.err.text(), shown, annot, rep_.head });
        try mox.compose.validate.writeMore(rows, rep_.more);
    } else if (diag.capture()) |cap| {
        try rows.print("  {s:<8} {s}{s} (compose failed: {s}: {s})\n", .{ Label.err.text(), shown, annot, @errorName(e), cap });
    } else {
        try rows.print("  {s:<8} {s}{s} (compose failed: {s})\n", .{ Label.err.text(), shown, annot, @errorName(e) });
    }
}

/// Map an apply disposition to its status label. `MISSING`/`OUTDATED`/`DRIFT`
/// each mean `mox apply` would change the file, so all three set the exit
/// code; `clean` does not. `GATED` and `ERROR` are handled by the caller.
fn cellFor(disp: mox.apply.applied.Disposition) Label {
    return switch (disp) {
        .unchanged => .clean,
        .fresh_write => .missing,
        .safe_overwrite => .outdated,
        .drift => .drift,
    };
}

const Spec = struct {
    color: cli.Opt(style.ColorFlag, .{ .default = "auto", .value_name = "color", .help = "auto|always|never" }),
    drift: cli.Flag(.{ .help = "show only the drift set (suppress the clean/gated table)" }),
    json: cli.Flag(.{ .help = "emit the drift set as JSON (implies --drift)" }),
    porcelain: cli.Flag(.{ .help = "emit the drift set as stable tab-separated lines: kind, key, first_contact (0/1), path for a file; package_missing, package_removed or package_untracked, backend, id for a package; package_astray, backend, id, why, fix for an installed package its manager holds under a binding that moved off it; package_unchecked, backend, id (- for every installed package of the backend), why for an installed package that could not be judged for that; package_broken, backend, exit code (- where the call never reached one), probe, why for a manager that cannot answer; package_refused alone for a manifest that would not load (implies --drift)" }),
    paths: cli.Rest(.{ .help = "limit to these files (default: all)", .complete = .{ .dynamic = "managed-file" } }),
};

fn run(ctx: *app.Ctx, a: cli.Args(Spec)) anyerror!u8 {
    if (try apply_cmd.attributesFailure(ctx, "mox status")) return 2;
    if (try apply_cmd.privateRefusal(ctx, "mox status")) return 2;
    const context = ctx.context.?;
    const st = (try state_cli.open(ctx, .{ .writes = false, .locked = false })) orelse return 2;
    const m_state = try mox.machine.state.capture(ctx.alloc, ctx.io, context.env, context.paths.repo_dir, context.paths.private_dir);
    var bindings_map = try mox.machine.bindings.fromMachineState(ctx.alloc, m_state);
    var live_ctx: mox.dsl.resolver.Resolver.Live = m_state.liveResolver(&bindings_map);
    var bindings: mox.dsl.resolver.Resolver = .{ .live = &live_ctx };
    var secret_cache = mox.secret.cache.Cache.init(ctx.alloc);
    const secrets: mox.compose.catB.SecretCtx = .{ .env = context.env, .cache = &secret_cache };

    const src_dir = try std.fs.path.join(ctx.alloc, &.{ context.paths.repo_dir, "src" });
    var walk_diag: mox.source.tree.Diag = .{};
    const base_tree = mox.source.tree.walkDiag(ctx.alloc, ctx.io, src_dir, m_state.home, &walk_diag) catch |e| switch (e) {
        error.FileNotFound => {
            try ctx.err.print("mox status: source tree not found at {s}\n", .{src_dir});
            return 1;
        },
        error.OwnOnSeedOnce,
        error.OwnOnGenerator,
        error.OwnAndDisown,
        error.OwnPathOverlap,
        error.InvalidOwnPath,
        error.InvalidCheckDirective,
        error.CheckWithoutOwnership,
        => {
            try ctx.err.print("mox status: ownership declaration: {s}: {s}\n", .{
                walk_diag.capture() orelse "?", mox.apply.owned.ownDiagText(e),
            });
            return 1;
        },
        error.TomlParseError,
        => {
            try ctx.err.print("mox status: {s}\n", .{try mox.source.attributes.parseFailure(ctx.alloc, ctx.io, context.paths.repo_dir)});
            return 2;
        },
        else => return e,
    };
    const tree = (try apply_cmd.mergePrivate(ctx, "mox status", base_tree)) orelse return 2;

    const ruleset = try mox.source.ignore.load.load(ctx.alloc, ctx.io, context.paths.repo_dir, &bindings, &m_state);
    const home = m_state.home;

    var files: []const mox.source.tree.ManagedFile = tree.files;
    if (a.paths.len > 0) {
        var diag: scope.Diag = .{};
        files = scope.filterTree(ctx.alloc, ctx.io, tree.files, home, context.cwd, a.paths, &diag) catch |e| switch (e) {
            error.NotManaged => {
                try ctx.err.print("mox status: {s}: not managed\n", .{diag.capture().?});
                if (diag.captureResolved()) |r|
                    try ctx.err.print("mox status:   looked for {f}\n", .{display.of(r, home)});
                return 1;
            },
            error.OutOfMemory => return e,
            else => |f| return edit.reportTarget(ctx.err, "mox status", diag.capture().?, f),
        };
    }

    // `--drift` and the machine formats suppress the per-file table; the rows
    // still compose (that is how the drift set is found) but write to a discard
    // sink instead of stdout. The drift set below is then rendered (human) or
    // serialized (machine) as the only output.
    const machine = a.json or a.porcelain;
    const show_table = !(a.drift or machine);
    var discard_buf: [64]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
    const rows: *std.Io.Writer = if (show_table) ctx.out else &discarding.writer;

    var tally: Tally = .{};
    // Every drifted unit this run finds, classified the same way `mox apply`
    // does (same classifier, `apply/drift.zig`) -- fed to the shared renderer
    // below so the two commands' drift summaries can never disagree.
    var units: std.ArrayList(mox.apply.drift.Unit) = .empty;
    var scan: mox.apply.generated.OrphanScan = .init(ctx.alloc);
    var dropped: std.ArrayList(Dropped) = .empty;
    if (a.paths.len == 0) for (try mox.apply.stale.unmatchedTombstones(ctx.alloc, st, tree)) |u|
        try @import("apply.zig").printUnmatched(rows, u, home);
    if (a.paths.len == 0) for (tree.entry_errors) |e| {
        tally.add(.err);
        try rows.print("  {s:<8} {f} ({s})\n", .{ Label.err.text(), display.of(e.live_path, home), e.err });
    };
    for (files) |file| {
        // Every row names the file the way a human reads it; the real path is
        // still what the checks below are run against.
        const shown = try display.alloc(ctx.alloc, file.live_path, home);
        // A head declaration the walk could not honor is this file's error
        // alone; every other file still reports.
        if (file.head_error.len > 0) {
            try scan.walked(file.live_path);
            tally.add(.err);
            try rows.print("  {s:<8} {s} ({s})\n", .{ Label.err.text(), shown, file.head_error });
            continue;
        }
        // A tracked source matching an ignore rule (itself or a containing
        // directory) is never applied, so status has nothing to report for it.
        var gdiag: mox.compose.interp.Diag = .{};
        const gen_out = mox.compose.catB.composeGenerator(ctx.alloc, ctx.io, file, &bindings, &m_state, secrets, &gdiag);
        try apply_cmd.scanGenerator(ctx, st, &scan, &ruleset, file.live_path, gen_out);
        const rel = try mox.source.path.liveKeyRelToHome(ctx.alloc, home, file.live_path);
        if (ruleset.isPathIgnored(rel, false)) continue;
        // A GENERATOR: report each file in its current produced set with its
        // own clean/OUTDATED/DRIFT/MISSING state, one line per produced path.
        {
            if (gen_out catch |e| {
                if (gdiag.capture()) |cap| {
                    try rows.print("  {s:<8} {s} (compose failed: {s}: {s})\n", .{ Label.err.text(), shown, @errorName(e), cap });
                } else {
                    try rows.print("  {s:<8} {s} (compose failed: {s})\n", .{ Label.err.text(), shown, @errorName(e) });
                }
                tally.add(.err);
                continue;
            }) |outputs| {
                // The drift summary scopes a generator to its own row: any
                // one drifted leaf is enough to add it once, regardless of
                // how many leaves under it drifted.
                var gen_drifted = false;
                for (outputs) |o| {
                    const leaf_shown = try display.alloc(ctx.alloc, o.live_path, home);
                    if (o.invalid) |why| {
                        tally.add(.err);
                        try rows.print("  {s:<8} {s} ({s})\n", .{ Label.err.text(), leaf_shown, why });
                        continue;
                    }
                    if (try plantedRow(ctx, st, rows, &tally, &units, o.live_path, leaf_shown, "")) continue;
                    // Kind guard BEFORE the open: a FIFO here would block the
                    // read and brick the whole report.
                    if (mox.apply.write.guardLiveRead(ctx.io, o.live_path) == .special) {
                        tally.add(.err);
                        try rows.print("  {s:<8} {s}\n", .{ Label.err.text(), leaf_shown });
                        continue;
                    }
                    const live: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(ctx.io, o.live_path, ctx.alloc, .limited(64 * 1024 * 1024)) catch |e| switch (e) {
                        error.FileNotFound => null,
                        error.OutOfMemory => return e,
                        else => {
                            tally.add(.err);
                            try rows.print("  {s:<8} {s}\n", .{ Label.err.text(), leaf_shown });
                            continue;
                        },
                    };
                    const recorded = st.read(o.live_path);
                    const disp = mox.apply.applied.classify(recorded, live, o.content);
                    if (disp == .drift) gen_drifted = true;
                    const cell = cellFor(disp);
                    tally.add(cell);
                    try rows.print("  {s:<8} {s}\n", .{ cell.text(), leaf_shown });
                }
                if (gen_drifted) try units.append(ctx.alloc, mox.apply.drift.generatedSet(file.live_path));
                try noteDropped(ctx, st, &dropped, file.live_path, outputs);
                continue;
            }
        }
        // Seed-once files are user-owned after their first write, so their
        // content is never drift. Report only whether the seed is present.
        if (file.create_once) {
            const present = blk: {
                std.Io.Dir.cwd().access(ctx.io, file.live_path, .{}) catch break :blk false;
                break :blk true;
            };
            const cell: Label = if (present) .clean else .missing;
            tally.add(cell);
            try rows.print("  {s:<8} {s}\n", .{ cell.text(), shown });
            continue;
        }
        // A symlink target must be inspected WITHOUT following the link:
        // readFileAlloc would dereference it, reading the pointed-to content
        // (perpetual DRIFT) or aborting on a link to a directory. Mirror
        // apply's symlink classification, read-only.
        if (file.is_symlink) {
            var diag: mox.compose.interp.Diag = .{};
            const composed = mox.compose.composeFileTracked(ctx.alloc, ctx.io, file, &bindings, &m_state, secrets, null, &diag) catch |e| {
                try composeFailedRow(rows, shown, "", e, &diag);
                tally.add(.err);
                continue;
            };
            if (composed == null) {
                try omittedRow(ctx, st, rows, &tally, &units, file.live_path, shown, "");
                continue;
            }
            const target = (try mox.provenance.map.linkTarget(ctx.alloc, composed.?, &.{})).target;
            const site = mox.apply.applied.inspectSymSite(ctx.io, ctx.alloc, file.live_path);
            const recorded_target = st.readSymlink(file.live_path);
            const written = try mox.apply.removable.writtenFile(ctx.alloc, ctx.io, st, context.paths.home, file.live_path);
            const disp = mox.apply.drift.symlinkDisposition(site, recorded_target, target, written != null);
            const cell = cellFor(disp);
            tally.add(cell);
            if (mox.apply.drift.symlink(file.live_path, site, recorded_target, target, written != null)) |u| try units.append(ctx.alloc, u);
            if (written != null) {
                try rows.print("  {s:<8} {s} (replace the file mox wrote with a symlink)\n", .{ cell.text(), shown });
            } else try rows.print("  {s:<8} {s}\n", .{ cell.text(), shown });
            continue;
        }
        // Partial files carry their ownership inventory on every line, so the
        // whole set of partial contracts is visible in one status run.
        const annot = try ownAnnotation(ctx.alloc, file);
        var diag: mox.compose.interp.Diag = .{};
        const composed = mox.compose.composeFileTracked(ctx.alloc, ctx.io, file, &bindings, &m_state, secrets, null, &diag) catch |e| {
            try composeFailedRow(rows, shown, annot, e, &diag);
            tally.add(.err);
            continue;
        };
        if (composed == null) {
            try omittedRow(ctx, st, rows, &tally, &units, file.live_path, shown, annot);
            continue;
        }

        if (try plantedRow(ctx, st, rows, &tally, &units, file.live_path, shown, annot)) continue;

        // A partial file is classified on its owned subtree only;
        // program activity outside the declared paths can never surface.
        if (file.own_paths.len > 0) {
            var why: ?[]const u8 = null;
            const cell = try partialCell(ctx, st, file, composed.?, &units, &why);
            tally.add(cell);
            if (why) |w| {
                try rows.print("  {s:<8} {s}{s} ({s})\n", .{ cell.text(), shown, annot, w });
            } else try rows.print("  {s:<8} {s}{s}\n", .{ cell.text(), shown, annot });
            continue;
        }

        // Kind guard BEFORE the open: a FIFO here would block the read and
        // brick the whole report.
        if (mox.apply.write.guardLiveRead(ctx.io, file.live_path) == .special) {
            tally.add(.err);
            try rows.print("  {s:<8} {s}\n", .{ Label.err.text(), shown });
            continue;
        }
        const live: ?[]const u8 = std.Io.Dir.cwd().readFileAlloc(ctx.io, file.live_path, ctx.alloc, .limited(64 * 1024 * 1024)) catch |e| switch (e) {
            error.FileNotFound => null,
            // An unreadable or oversize live file is one file's problem, not a
            // reason to abort the whole status report.
            error.OutOfMemory => return e,
            else => {
                tally.add(.err);
                try rows.print("  {s:<8} {s}\n", .{ Label.err.text(), shown });
                continue;
            },
        };
        const recorded = st.read(file.live_path);
        const disp = mox.apply.applied.classify(recorded, live, composed.?);
        const cell = cellFor(disp);
        tally.add(cell);
        if (mox.apply.drift.wholeFile(file.live_path, recorded, live, composed.?)) |u| try units.append(ctx.alloc, u);
        try rows.print("  {s:<8} {s}\n", .{ cell.text(), shown });
    }

    // Files whose source left the tree, as apply's sweeps would judge them.
    if (a.paths.len == 0) {
        try staleRows(ctx, st, tree, &ruleset, &scan, rows, &tally, &units);
        try droppedRows(ctx, try judgeDropped(ctx, st, tree, &ruleset, &scan, dropped.items), rows, &tally, &units);
        try orphanRows(ctx, st, tree, &ruleset, &scan, rows, &tally, &units);
        try apply_cmd.warnUnmatchedEntries(ctx, rows, tree, &scan.keep);
    }

    // One order for every consumer -- the report and both serializers -- so
    // machine output is stable across runs, OSes, and pipes.
    mox.apply.drift.sortByPath(units.items);

    // The exit code's file half IS the summary's leading count, read off the
    // same tally: there is no second traversal that could count differently.
    var problems: usize = tally.attention();

    if (machine) {
        // stdout is the serialized drift set and nothing else; what the
        // package pass has to say about plugins goes beside every other
        // diagnostic, before any plugin runs.
        // A path-scoped status names files, as a path-scoped apply or
        // commit does, and reaches no package.
        const pkgs: Packages = if (a.paths.len == 0) blk: {
            const prep = try preparePackages(ctx, context, m_state);
            for (prep.notes) |note| try ctx.err.print("mox status: note: {s}\n", .{note});
            const reported = try reportPackages(ctx, prep, &bindings);
            for (reported.report.notes) |note| try ctx.err.print("mox status: note: {s}\n", .{note});
            for (reported.report.backends) |b| {
                if (b.limitation) |note| try ctx.err.print("mox status: note: {s}: {s}\n", .{ b.backend, note });
            }
            break :blk reported;
        } else .{};
        problems += pkgs.problems();
        if (a.json)
            try emitJson(ctx.out, units.items, pkgs)
        else
            try emitPorcelain(ctx.out, units.items, pkgs);
        return if (problems > 0) 1 else 0;
    }

    const sty = style.Style{ .on = style.enabled(
        tty.isInteractive(1),
        context.env.get(ctx.alloc, "NO_COLOR") != null,
        a.color orelse .auto,
    ) };
    try printFileSummary(ctx.out, tally, a.drift);
    try drift_report.render(ctx.alloc, ctx.out, units.items, .{
        .home = home,
        .sty = sty,
        .width = tty.terminalWidth(80),
    });

    // Package drift is drift, so it shows under `--drift` too; the probe log
    // and unbound-facts sections are full-report context and are not.
    const pkgs: Packages = if (a.paths.len == 0) try printPackages(ctx, context, &bindings, m_state, a.drift) else .{};
    problems += pkgs.problems();
    if (show_table) {
        try printProbeLog(ctx, m_state);
        try printUnboundFacts(ctx, context.paths.repo_dir, &bindings);
    }
    return if (problems > 0) 1 else 0;
}

/// This run's package drift, or an empty report when the repo carries no
/// `data/packages/` manifest -- a repo that has not opted in never queries a
/// package manager and never reports every installed package as untracked.
///
/// `broken` is a package pass that produced nothing to report: a manifest
/// that would not load or validate, or a plugin set that could not be
/// discovered. Either is an error rather than drift, and is reported as such
/// in every format, since an empty report reads as a clean machine in exactly
/// the formats that have no word for the refusal. A manager that answered its
/// probe and then failed a verb is NOT this: that is one backend's own BROKEN
/// row, beside every other backend's results.
const Packages = struct {
    report: mox.packages.report.Report = .{},
    broken: bool = false,

    /// Every package the report counts against the exit code, and every
    /// manager that is there but broken.
    fn problems(self: Packages) usize {
        return self.report.missingCount() + self.report.removedCount() + self.report.untrackedCount() + self.report.astrayCount() + self.report.uncheckedCount() + self.report.broken.len + @intFromBool(self.broken);
    }
};

/// The package pass up to, and not including, the first plugin run: the
/// manifest loaded and every backend registered. Split from the report so
/// the caller can put the notes wherever its output format wants them
/// before anything executes.
const Prepared = struct {
    manifest: mox.packages.manifest.Manifest = .{},
    registry: mox.packages.backend.Registry = .{ .backends = &.{} },
    /// Every discovered plugin, an override of a shipped backend, a plugin
    /// this machine cannot run: what will execute, on the record even if
    /// the first thing it does is fail.
    notes: []const []const u8 = &.{},
    broken: bool = false,
    /// A diagnostic set by a failure the report step may still hit.
    diag: mox.packages.manifest.Diag = .{},
    /// What the report step reads this machine's identity through, when it
    /// has a record to read.
    pkg_backends: ?*app.PackageBackends = null,
    env: ?*const std.process.Environ.Map = null,
};

fn preparePackages(
    ctx: *app.Ctx,
    context: app.Context,
    m_state: mox.machine.state.MachineState,
) !Prepared {
    const env = try app.packageEnv(ctx, context, m_state);
    var prep: Prepared = .{};
    prep.manifest = mox.packages.manifest.load(
        ctx.alloc,
        ctx.io,
        context.paths.repo_dir,
        context.paths.private_dir,
        &prep.diag,
    ) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try reportPackageError(ctx, &prep.diag, e);
            return .{ .broken = true };
        },
    };
    if (!prep.manifest.inUse()) return prep;

    const pkg_backends = try ctx.alloc.create(app.PackageBackends);
    pkg_backends.* = .{};
    prep.registry = pkg_backends.registry(
        ctx.alloc,
        ctx.io,
        context.paths.state_dir,
        context.paths.state_origin,
        context.paths.home,
        env,
        context.paths.repo_dir,
        true,
        ctx.out,
        ctx.err,
        &prep.diag,
    ) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try reportPackageError(ctx, &prep.diag, e);
            return .{ .broken = true };
        },
    };
    prep.notes = pkg_backends.notes;
    prep.pkg_backends = pkg_backends;
    prep.env = env;
    return prep;
}

/// The step that runs plugins and managers: only after the caller has put
/// the notes on the record. The records of what this machine held are read
/// and never written: status bootstraps nothing, so every record that is
/// usable is in effect, and a backend whose record is there but cannot be
/// used is one of the report's broken backends.
fn reportPackages(
    ctx: *app.Ctx,
    prep: Prepared,
    bindings: *const mox.dsl.resolver.Resolver,
) !Packages {
    if (prep.broken) return .{ .broken = true };
    if (!prep.manifest.inUse()) return .{};
    var diag = prep.diag;
    var machine: mox.packages.seen.Machine = .{
        .arena = ctx.alloc,
        .io = ctx.io,
        .runner = prep.pkg_backends.?.runner(),
        .env = prep.env,
        .fixed = if (builtin.is_test) app.identity_override else null,
    };
    const loaded = mox.packages.seen.load(ctx.alloc, ctx.io, ctx.context.?.paths.state_dir, &machine, prep.registry.backends, &.{}) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try ctx.err.print("mox status: packages: the records of what this machine held could not be read: {s}\n", .{mox.packages.exec.errorText(e)});
            return .{ .broken = true };
        },
    };
    const rep = mox.packages.report.fromManifest(
        ctx.alloc,
        prep.manifest,
        prep.registry,
        bindings,
        &.{},
        .judge,
        loaded.seen,
        &diag,
    ) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => {
            try reportPackageError(ctx, &diag, e);
            return .{ .broken = true };
        },
    };
    return .{ .report = rep };
}

fn reportPackageError(ctx: *app.Ctx, diag: *mox.packages.manifest.Diag, e: anyerror) !void {
    if (diag.capture()) |cap| {
        try ctx.err.print("mox status: packages: {s}\n", .{cap});
    } else {
        try ctx.err.print("mox status: packages: {s}\n", .{@errorName(e)});
    }
}

/// The human `packages:` section, printed as one block: header, the plugin
/// notes, then -- only now running anything -- each backend's rows. Silent
/// when the repo does not use the manifest, so an unadopted repo's report is
/// unchanged.
fn printPackages(
    ctx: *app.Ctx,
    context: app.Context,
    bindings: *const mox.dsl.resolver.Resolver,
    m_state: mox.machine.state.MachineState,
    /// `--drift`: the drift set alone, so a backend with nothing to report
    /// says nothing, exactly as a clean file is not listed there.
    drift_only: bool,
) !Packages {
    const prep = try preparePackages(ctx, context, m_state);
    // A repo that never opted in says nothing at all; a manifest that would
    // not load is an error with a section of its own, exactly as one that
    // would not validate -- otherwise a bad TOML file reads on stdout like a
    // repo that has no manifest.
    if (!prep.broken and !prep.manifest.inUse()) return reportPackages(ctx, prep, bindings);

    // Under `--drift` stdout is the drift set alone, so what is said about
    // the plugins goes where the machine formats put it -- and, as there,
    // before any of them runs.
    if (drift_only) {
        for (prep.notes) |note| try ctx.err.print("mox status: note: {s}\n", .{note});
    } else {
        try ctx.out.writeAll("\npackages:\n");
        for (prep.notes) |note| try ctx.out.print("  note      {s}\n", .{note});
    }

    const pkgs = try reportPackages(ctx, prep, bindings);
    const rep = pkgs.report;
    // What no one backend's rows can say: no usable manager at all, a manager
    // that is there but broken, or one that cannot see hand-installed
    // packages -- none of it conditional on there being drift to print, since
    // under `--drift` the section may never open.
    if (drift_only) {
        for (rep.notes) |note| try ctx.err.print("mox status: note: {s}\n", .{note});
        for (rep.backends) |b| {
            if (b.limitation) |note| try ctx.err.print("mox status: note: {s}: {s}\n", .{ b.backend, note });
        }
        // Nothing drifted and nothing broken: no section at all, the way a
        // clean file table is absent from `--drift`.
        if (pkgs.problems() == 0) return pkgs;
        try ctx.out.writeAll("\npackages:\n");
    } else {
        for (rep.notes) |note| try ctx.out.print("  note      {s}\n", .{note});
    }
    // A manifest that failed to load or validate has said why on stderr;
    // without a word here the empty section reads as a clean machine.
    if (pkgs.broken) try ctx.out.writeAll("  ERROR     the package pass was refused; the reason is the mox status: packages: line\n");
    for (rep.broken) |b| {
        if (b.code) |code| {
            try ctx.out.print("  {s:<9} {s} ({s} exited {d})\n", .{ "BROKEN", b.backend, b.probe, code });
        } else {
            try ctx.out.print("  {s:<9} {s} ({s}: {s})\n", .{ "BROKEN", b.backend, b.probe, b.why });
        }
    }
    for (rep.backends) |b| {
        // A manager that cannot see hand-installed packages reports none, and
        // "none" is indistinguishable from "none exist" unless it says so.
        if (!drift_only) {
            if (b.limitation) |note| try ctx.out.print("  note      {s}: {s}\n", .{ b.backend, note });
        }
        if (b.unchecked) |why| {
            try ctx.out.print("  {s:<9} {s} (whether its installed packages are held astray is unknown: {s})\n", .{ "UNCHECKED", b.backend, why });
        }
        if (b.drift.clean()) {
            if (!drift_only and b.unchecked == null) try ctx.out.print("  {s:<9} {s}\n", .{ "clean", b.backend });
        } else {
            for (b.drift.missing) |m| {
                try ctx.out.print("  {s:<9} {s} {s}\n", .{ "MISSING", b.backend, m.row.name });
            }
            for (b.drift.removed) |m| {
                try ctx.out.print("  {s:<9} {s} {s}\n", .{ "REMOVED", b.backend, m.row.name });
            }
            for (b.drift.untracked) |id| {
                try ctx.out.print("  {s:<9} {s} {s}\n", .{ "UNTRACKED", b.backend, id });
            }
            for (b.drift.astray) |s| {
                try ctx.out.print("  {s:<9} {s} {s} ({s}; to fix: {s})\n", .{ "ASTRAY", b.backend, s.row.name, s.why, s.fix });
            }
            for (b.drift.unchecked) |u| {
                try ctx.out.print("  {s:<9} {s} {s} (whether it is held astray is unknown: {s})\n", .{ "UNCHECKED", b.backend, u.row.name, u.why });
            }
        }
        // A row this machine's gate excludes, named with the gate that
        // excluded it. Not drift, so it keeps the company of the clean rows
        // and stays out of `--drift` and both machine formats -- but a `when`
        // that landed on the wrong row is undiagnosable while the row it
        // swallowed appears nowhere at all.
        if (drift_only) continue;
        for (b.gated) |row| {
            const gate = if (row.when) |w|
                try std.fmt.allocPrint(ctx.alloc, " (when {s})", .{w})
            else
                "";
            try ctx.out.print("  {s:<9} {s} {s}{s}\n", .{ "GATED", b.backend, row.name, gate });
        }
    }
    try printPackageSummary(ctx.out, pkgs, drift_only);
    return pkgs;
}

/// Emit the drift set as JSON: `{"files":[...],"packages":[...]}`. A file is
/// `{path, kind, [key], first_contact}`; a package is `{backend, state, id,
/// [name], [why], [fix]}`, `state` being `missing`, `removed`, `untracked`,
/// `astray` or `unchecked` and `id` the identity its backend compares by (a
/// brew cask carries its `cask:` prefix, so it can never be confused with the
/// formula of the same name). `name` is what the manifest row spells, present
/// for all but an untracked package. A removed package is declared and was
/// seen installed on this machine, and is not installed here any more. An
/// astray package is installed, but held by its manager under a binding that
/// moved off it; `why` says how, and `fix` what repairs it, which mox leaves
/// to the user because it can need an uninstall. An unchecked package is
/// installed, but could not be judged for that; `why` says why. A backend
/// that could judge none of its installed packages is `{backend, state:
/// "unchecked", why}`. A manager that is there but broken, or whose record of
/// what this machine held cannot be used (`probe` "record"), is `{backend,
/// state: "broken", exit, probe, [why]}`, `exit` being the exit code or null
/// for a call that never reached one (killed at its bound, ended for want of
/// a terminal, answered in a shape that is not an answer); `why` carries the
/// reason in words for exactly those, so a genuine exit of 255 can never read
/// as one of them. A manifest that would not load or validate is
/// `{"state":"refused"}`, carrying no `backend` because nothing was reached:
/// without it the empty array is byte-identical to a machine whose every
/// package is accounted for, and the reason is on stderr.
/// `kind` is a stable tag (`whole_file`, `owned_key`, `symlink_target`,
/// `generated_set`, `vanished`); `key` appears only for `owned_key` (its owned
/// key path, or null for a secret whole-scope record). The schema is locked by
/// test so tooling consumes this instead of parsing the human report.
fn emitJson(
    out: *std.Io.Writer,
    units: []const mox.apply.drift.Unit,
    pkgs: Packages,
) !void {
    try out.writeAll("{\"files\":");
    try emitJsonFiles(out, units);
    try out.writeAll(",\"packages\":");
    try emitJsonPackages(out, pkgs);
    try out.writeAll("}\n");
}

fn emitJsonFiles(out: *std.Io.Writer, units: []const mox.apply.drift.Unit) !void {
    try out.writeByte('[');
    for (units, 0..) |u, i| {
        if (i > 0) try out.writeByte(',');
        try out.writeAll("{\"path\":");
        try writeJsonString(out, u.path);
        try out.print(",\"kind\":\"{s}\"", .{@tagName(u.kind)});
        switch (u.kind) {
            .owned_key => |k| {
                try out.writeAll(",\"key\":");
                if (k) |key| try writeJsonString(out, key) else try out.writeAll("null");
            },
            else => {},
        }
        try out.writeAll(",\"first_contact\":");
        try out.writeAll(if (u.first_contact) "true" else "false");
        try out.writeByte('}');
    }
    try out.writeAll("]");
}

fn emitJsonPackages(out: *std.Io.Writer, pkgs: Packages) !void {
    const rep = pkgs.report;
    try out.writeByte('[');
    var first = true;
    if (pkgs.broken) {
        first = false;
        try out.writeAll("{\"state\":\"refused\"}");
    }
    for (rep.broken) |b| {
        if (!first) try out.writeByte(',');
        first = false;
        try out.writeAll("{\"backend\":");
        try writeJsonString(out, b.backend);
        try out.writeAll(",\"state\":\"broken\",\"exit\":");
        if (b.code) |code| try out.print("{d}", .{code}) else try out.writeAll("null");
        try out.writeAll(",\"probe\":");
        try writeJsonString(out, b.probe);
        if (b.why.len > 0) {
            try out.writeAll(",\"why\":");
            try writeJsonString(out, b.why);
        }
        try out.writeByte('}');
    }
    for (rep.backends) |b| {
        if (b.unchecked) |why| {
            if (!first) try out.writeByte(',');
            first = false;
            try out.writeAll("{\"backend\":");
            try writeJsonString(out, b.backend);
            try out.writeAll(",\"state\":\"unchecked\",\"why\":");
            try writeJsonString(out, why);
            try out.writeByte('}');
        }
        for (b.drift.missing) |m| {
            if (!first) try out.writeByte(',');
            first = false;
            try out.writeAll("{\"backend\":");
            try writeJsonString(out, b.backend);
            try out.writeAll(",\"state\":\"missing\",\"id\":");
            try writeJsonString(out, m.id);
            try out.writeAll(",\"name\":");
            try writeJsonString(out, m.row.name);
            try out.writeByte('}');
        }
        for (b.drift.removed) |m| {
            if (!first) try out.writeByte(',');
            first = false;
            try out.writeAll("{\"backend\":");
            try writeJsonString(out, b.backend);
            try out.writeAll(",\"state\":\"removed\",\"id\":");
            try writeJsonString(out, m.id);
            try out.writeAll(",\"name\":");
            try writeJsonString(out, m.row.name);
            try out.writeByte('}');
        }
        for (b.drift.untracked) |id| {
            if (!first) try out.writeByte(',');
            first = false;
            try out.writeAll("{\"backend\":");
            try writeJsonString(out, b.backend);
            try out.writeAll(",\"state\":\"untracked\",\"id\":");
            try writeJsonString(out, id);
            try out.writeByte('}');
        }
        for (b.drift.astray) |s| {
            if (!first) try out.writeByte(',');
            first = false;
            try out.writeAll("{\"backend\":");
            try writeJsonString(out, b.backend);
            try out.writeAll(",\"state\":\"astray\",\"id\":");
            try writeJsonString(out, s.id);
            try out.writeAll(",\"name\":");
            try writeJsonString(out, s.row.name);
            try out.writeAll(",\"why\":");
            try writeJsonString(out, s.why);
            try out.writeAll(",\"fix\":");
            try writeJsonString(out, s.fix);
            try out.writeByte('}');
        }
        for (b.drift.unchecked) |u| {
            if (!first) try out.writeByte(',');
            first = false;
            try out.writeAll("{\"backend\":");
            try writeJsonString(out, b.backend);
            try out.writeAll(",\"state\":\"unchecked\",\"id\":");
            try writeJsonString(out, u.id);
            try out.writeAll(",\"name\":");
            try writeJsonString(out, u.row.name);
            try out.writeAll(",\"why\":");
            try writeJsonString(out, u.why);
            try out.writeByte('}');
        }
    }
    try out.writeByte(']');
}

fn writeJsonString(out: *std.Io.Writer, s: []const u8) !void {
    try out.writeByte('"');
    for (s) |c| switch (c) {
        '"' => try out.writeAll("\\\""),
        '\\' => try out.writeAll("\\\\"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        '\t' => try out.writeAll("\\t"),
        else => if (c < 0x20) try out.print("\\u{x:0>4}", .{c}) else try out.writeByte(c),
    };
    try out.writeByte('"');
}

/// Emit the drift set as stable tab-separated lines, one unit per line:
/// `kind \t key \t first_contact(0|1) \t path`. `key` is empty except for an
/// `owned_key`. The two free-form fields (`key` and `path`) are C-escaped so a
/// literal tab or newline in them can never break the field or line framing:
/// `\` -> `\\`, tab -> `\t`, newline -> `\n`, CR -> `\r`. `kind` and the flag
/// are fixed tokens with no such bytes. Newline-terminated; a dependency-free
/// shell splits on tab and, if it needs exact bytes, unescapes those four.
/// A package record is `package_missing` / `package_removed` /
/// `package_untracked` \t backend \t id, `package_astray` \t backend \t id
/// \t why \t fix, `package_unchecked` \t backend \t id \t why -- the id
/// being `-` for a backend that could judge none of its installed packages
/// -- or `package_broken` \t backend \t exit code \t probe \t why -- the
/// exit code being `-` for a call that never reached one (killed at its
/// bound, ended for want of a terminal, answered in a shape that is not an
/// answer), which is the only thing that tells those apart from a genuine
/// exit of 255; `probe` is what was asked (`record` for a record of what
/// this machine held that cannot be used) and `why` the reason in words,
/// empty where the code says it. A manifest that would not load or validate
/// is the single field `package_refused`, with no backend because nothing
/// was reached: without it the absence of package records is byte-identical
/// to a machine whose every package is accounted for, and the reason is on
/// stderr.
fn emitPorcelain(
    out: *std.Io.Writer,
    units: []const mox.apply.drift.Unit,
    pkgs: Packages,
) !void {
    const rep = pkgs.report;
    for (units) |u| {
        const key: []const u8 = switch (u.kind) {
            .owned_key => |k| k orelse "",
            else => "",
        };
        try out.print("{s}\t", .{@tagName(u.kind)});
        try writePorcelainField(out, key);
        try out.print("\t{s}\t", .{if (u.first_contact) "1" else "0"});
        try writePorcelainField(out, u.path);
        try out.writeByte('\n');
    }
    if (pkgs.broken) try out.writeAll("package_refused\n");
    for (rep.broken) |b| {
        try out.writeAll("package_broken\t");
        try writePorcelainField(out, b.backend);
        try out.writeByte('\t');
        if (b.code) |code| try out.print("{d}", .{code}) else try out.writeByte('-');
        try out.writeByte('\t');
        try writePorcelainField(out, b.probe);
        try out.writeByte('\t');
        try writePorcelainField(out, b.why);
        try out.writeByte('\n');
    }
    for (rep.backends) |b| {
        if (b.unchecked) |why| {
            try out.writeAll("package_unchecked\t");
            try writePorcelainField(out, b.backend);
            try out.writeAll("\t-\t");
            try writePorcelainField(out, why);
            try out.writeByte('\n');
        }
        for (b.drift.missing) |m| {
            try out.writeAll("package_missing\t");
            try writePorcelainField(out, b.backend);
            try out.writeByte('\t');
            try writePorcelainField(out, m.id);
            try out.writeByte('\n');
        }
        for (b.drift.removed) |m| {
            try out.writeAll("package_removed\t");
            try writePorcelainField(out, b.backend);
            try out.writeByte('\t');
            try writePorcelainField(out, m.id);
            try out.writeByte('\n');
        }
        for (b.drift.untracked) |id| {
            try out.writeAll("package_untracked\t");
            try writePorcelainField(out, b.backend);
            try out.writeByte('\t');
            try writePorcelainField(out, id);
            try out.writeByte('\n');
        }
        for (b.drift.astray) |s| {
            try out.writeAll("package_astray\t");
            try writePorcelainField(out, b.backend);
            try out.writeByte('\t');
            try writePorcelainField(out, s.id);
            try out.writeByte('\t');
            try writePorcelainField(out, s.why);
            try out.writeByte('\t');
            try writePorcelainField(out, s.fix);
            try out.writeByte('\n');
        }
        for (b.drift.unchecked) |u| {
            try out.writeAll("package_unchecked\t");
            try writePorcelainField(out, b.backend);
            try out.writeByte('\t');
            try writePorcelainField(out, u.id);
            try out.writeByte('\t');
            try writePorcelainField(out, u.why);
            try out.writeByte('\n');
        }
    }
}

fn writePorcelainField(out: *std.Io.Writer, s: []const u8) !void {
    for (s) |c| switch (c) {
        '\\' => try out.writeAll("\\\\"),
        '\t' => try out.writeAll("\\t"),
        '\n' => try out.writeAll("\\n"),
        '\r' => try out.writeAll("\\r"),
        else => try out.writeByte(c),
    };
}

/// This run's `unbound facts:` section: every discovered dimension that is
/// still unbound and currently askable, with a compact provenance, sorted --
/// its own section (not folded into the probe log above), printed only when
/// non-empty. A structural discovery error is not this command's to report:
/// `walkDiag` above already caught and refused on one before this point, so
/// by the time this runs the tree is known to parse.
fn printUnboundFacts(ctx: *app.Ctx, repo_dir: []const u8, bindings: *const mox.dsl.resolver.Resolver) !void {
    const discovery = try mox.machine.dimensions.discover(ctx.alloc, ctx.io, repo_dir, ctx.context.?.paths.private_dir);
    const outcome = try mox.machine.interview.walkDimensions(ctx.alloc, discovery.dimensions, bindings, .report_only);
    if (outcome.unbound.len == 0) return;

    try ctx.out.writeAll("\nunbound facts:\n");
    for (outcome.unbound) |name| {
        const dim = findDimByName(discovery.dimensions, name) orelse continue;
        try ctx.out.print("  {s} (", .{name});
        try mox.machine.dimensions.writeProvenance(ctx.out, dim.provenance);
        try ctx.out.writeAll(")\n");
    }
}

fn findDimByName(dims: []const mox.machine.dimensions.Dimension, name: []const u8) ?mox.machine.dimensions.Dimension {
    for (dims) |d| if (std.mem.eql(u8, d.name, name)) return d;
    return null;
}

/// This run's open-axis probe log: after every file has composed, name
/// the `tool=`/`env=` names this run actually asked and their outcome, so a
/// typo'd gate (`when tool=hedrr`) is one status call from visible instead
/// of a silent false forever. Printed only when at least one probe
/// happened; an axis with zero probes gets no line at all.
fn printProbeLog(ctx: *app.Ctx, m_state: mox.machine.state.MachineState) !void {
    var printed_any = false;
    if (m_state.tool_probe) |tp| {
        printed_any = try printProbedAxis(ctx, "tool", try tp.probedNames(ctx.alloc), printed_any);
    }
    if (m_state.env_probe) |ep| {
        _ = try printProbedAxis(ctx, "env", try ep.probedNames(ctx.alloc), printed_any);
    }
}

/// One probe-log line (`"tool probed: fd present, hedrr ABSENT"`), or
/// nothing when `names` is empty. Returns true once any line -- this call's
/// or an earlier one's -- has printed, so the section's blank-line lead-in
/// prints exactly once regardless of which axis triggers it first.
fn printProbedAxis(ctx: *app.Ctx, axis: []const u8, names: []const mox.machine.path_lookup.ProbedName, already_printed: bool) !bool {
    if (names.len == 0) return already_printed;
    if (!already_printed) try ctx.out.writeAll("\n");
    try ctx.out.print("{s} probed:", .{axis});
    for (names, 0..) |n, i| {
        try ctx.out.writeAll(if (i == 0) " " else ", ");
        try ctx.out.print("{s} {s}", .{ n.name, if (n.present) "present" else "ABSENT" });
    }
    try ctx.out.writeAll("\n");
    return true;
}

/// The ownership annotation appended to a partial file's status line:
/// `  (own N)` / `  (disown N)` with N the declared path count. Empty for a
/// whole-file target, so every other line is unchanged.
fn ownAnnotation(arena: std.mem.Allocator, file: mox.source.tree.ManagedFile) ![]const u8 {
    if (file.own_paths.len == 0) return "";
    const word: []const u8 = if (file.ownership == .disown) "disown" else "own";
    return std.fmt.allocPrint(arena, "  ({s} {d})", .{ word, file.own_paths.len });
}

/// The status cell for one partial file: MISSING only when the live
/// file is absent; otherwise the extracted live owned subtree is compared
/// canonically against the owned record (DRIFT) and the composed owned
/// document (OUTDATED), clean when all equal. A composed document violating
/// its declaration, or an unparseable composed/live file, is ERROR --
/// the same shapes apply refuses.
fn partialCell(ctx: *app.Ctx, st: *State, file: mox.source.tree.ManagedFile, composed: []const u8, units: *std.ArrayList(mox.apply.drift.Unit), why: *?[]const u8) !Label {
    const partial_mod = mox.apply.partial;
    const owned_mod = mox.apply.owned;
    const err_cell: Label = .err;
    // The walk only attaches own_paths to structured targets.
    const format = file.format.?;

    const mode: mox.apply.applied.Mode = if (file.ownership == .disown) .disown else .own;
    const owned = partial_mod.OwnedDoc.parse(ctx.alloc, format, composed) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OwnedUnparseable => return err_cell,
    };
    switch (mode) {
        .own => if (try partial_mod.undeclaredLeaf(ctx.alloc, &owned, file.own_paths) != null) return err_cell,
        .disown => if (try partial_mod.populatedDisownPath(ctx.alloc, &owned, file.own_paths) != null) return err_cell,
    }

    // Read through a symlinked live path exactly as apply patches it: via the
    // resolved target. A dangling link is the shape apply refuses, so ERROR,
    // never MISSING (apply would not create it).
    const live_target = mox.apply.write.resolvePartialLive(ctx.alloc, ctx.io, file.live_path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DanglingLink => return err_cell,
    };
    // Kind guard BEFORE the open: a FIFO here would block the read and brick
    // the whole report.
    if (mox.apply.write.guardLiveRead(ctx.io, live_target) == .special) return err_cell;
    const live: []const u8 = std.Io.Dir.cwd().readFileAlloc(ctx.io, live_target, ctx.alloc, .limited(64 * 1024 * 1024)) catch |e| switch (e) {
        error.FileNotFound => return cellFor(.fresh_write),
        error.OutOfMemory => return e,
        else => return err_cell,
    };
    const live_doc = partial_mod.OwnedDoc.parse(ctx.alloc, format, live) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OwnedUnparseable => {
            why.* = try partial_mod.liveParseError(ctx.alloc, format, live, try std.fmt.allocPrint(ctx.alloc, "live {f}", .{display.of(file.live_path, ctx.context.?.paths.home)}));
            return err_cell;
        },
    };

    const record = try st.readOwned(file.live_path);
    if (record) |r| if (r.canonical_missing) |b| {
        why.* = try owned_mod.canonicalMissingWhy(ctx.alloc, b, try std.fmt.allocPrint(ctx.alloc, "{f}", .{display.of(file.live_path, ctx.context.?.paths.home)}));
        return err_cell;
    };
    const record_paths: []const mox.source.tree.OwnPath = if (record) |r| try owned_mod.parseRawPaths(ctx.alloc, r.own_paths) else &.{};
    const class = try owned_mod.classifyMode(ctx.alloc, mode, &owned, &live_doc, file.own_paths, record, record_paths);
    if (mox.apply.drift.ownedFile(file.live_path, class, record)) |u| try units.append(ctx.alloc, u);
    return switch (class) {
        .clean => cellFor(.unchanged),
        .outdated => cellFor(.safe_overwrite),
        .drift => cellFor(.drift),
    };
}

pub const command = app.command(Spec, .{
    .name = "status",
    .usage = "mox status [--flags] [<paths...>]",
    .summary = "Show managed files with their state",
    .details = "Labels clean, OUTDATED, DRIFT, MISSING, STALE, GATED, ERROR. Exit 1 if any file is OUTDATED, DRIFT, MISSING, STALE, or ERROR. --drift shows only the drift set; --json / --porcelain serialize it for tooling (both imply --drift): the drift set alone, so an ERROR or STALE row, which the exit code still signals, is not in them. A repo with a data/packages/ manifest also gets a packages section listing what each backend is MISSING, each declared package this machine held through it and no longer does (REMOVED), what it has UNTRACKED, each installed package it holds ASTRAY under a binding that moved off it (with the command that repairs it, which mox never runs because it can uninstall) or UNCHECKED when that could not be judged, each manager that is BROKEN, and one ERROR row for a pass that produced nothing at all, counted in the exit code; a row of a backend this machine can use whose when excludes this machine is a GATED row there, named with its gate and counted in nothing, while a backend this machine cannot use contributes no rows at all, gated ones included; --json emits {files, packages} and --porcelain adds package_missing / package_removed / package_untracked / package_astray / package_unchecked / package_broken records. A pass that produced nothing is a record of its own in both -- {\"state\":\"refused\"} and package_refused -- so a refusal is never read as a clean machine. The file table and the packages section each close with a one-line summary: what needs attention by label, then what does not; --drift prints only the actionable half and the machine formats print neither.",
    .group = .general,
    .needs_context = true,
}, run);

const testing = std.testing;

test "cellFor: dispositions map to labels and problem flags" {
    try testing.expectEqualStrings("clean", cellFor(.unchanged).text());
    try testing.expect(!cellFor(.unchanged).problem());

    try testing.expectEqualStrings("MISSING", cellFor(.fresh_write).text());
    try testing.expect(cellFor(.fresh_write).problem());

    try testing.expectEqualStrings("OUTDATED", cellFor(.safe_overwrite).text());
    try testing.expect(cellFor(.safe_overwrite).problem());

    try testing.expectEqualStrings("DRIFT", cellFor(.drift).text());
    try testing.expect(cellFor(.drift).problem());
}

test "Tally: the attention count is every actionable label and nothing else" {
    var t: Tally = .{};
    t.add(.clean);
    t.add(.gated);
    try testing.expectEqual(@as(usize, 0), t.attention());

    var actionable: usize = 0;
    for (std.enums.values(Label)) |l| {
        if (!l.problem()) continue;
        t.add(l);
        actionable += 1;
    }
    try testing.expectEqual(actionable, t.attention());
    // The labels the exit code is decided by, named, so a label that changed
    // sides silently cannot pass here.
    try testing.expect(!Label.clean.problem());
    try testing.expect(!Label.gated.problem());
    for ([_]Label{ .outdated, .drift, .missing, .stale, .err }) |l| try testing.expect(l.problem());
}

test "ownAnnotation: own and disown counts, empty for whole-file targets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const paths = [_]mox.source.tree.OwnPath{
        .{ .raw = "tui", .segments = &.{"tui"} },
        .{ .raw = "model", .segments = &.{"model"} },
    };

    var file: mox.source.tree.ManagedFile = .{
        .source_base_path = "src/app.toml",
        .source_base_abs = "",
        .live_path = "",
        .has_base = true,
        .overlays = &.{},
        .regions = &.{},
    };
    try testing.expectEqualStrings("", try ownAnnotation(a, file));

    file.ownership = .own;
    file.own_paths = paths[0..2];
    try testing.expectEqualStrings("  (own 2)", try ownAnnotation(a, file));

    file.ownership = .disown;
    file.own_paths = paths[0..1];
    try testing.expectEqualStrings("  (disown 1)", try ownAnnotation(a, file));
}

test "emitPorcelain / emitJson: tab, newline, and backslash in a field cannot break the format" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    // A path with a literal tab, newline, and backslash, and an owned key with
    // a tab (a TOML key legally can): both are free-form fields.
    const units = [_]mox.apply.drift.Unit{
        .{ .path = "/h/a\tb\nc\\d", .kind = .{ .owned_key = "k\tey" }, .first_contact = false },
        .{ .path = "/h/plain", .kind = .whole_file, .first_contact = true },
    };

    // Porcelain: each unit stays one line; the tab/newline/backslash in key and
    // path are C-escaped, so a tab-split parser still sees exactly four fields.
    var pw: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&pw.writer, &units, .{});
    try testing.expectEqualStrings(
        "owned_key\tk\\tey\t0\t/h/a\\tb\\nc\\\\d\n" ++
            "whole_file\t\t1\t/h/plain\n",
        pw.written(),
    );

    // JSON: the same bytes escaped per the JSON string grammar.
    var jw: std.Io.Writer.Allocating = .init(al);
    try emitJson(&jw.writer, &units, .{});
    try testing.expectEqualStrings(
        "{\"files\":[{\"path\":\"/h/a\\tb\\nc\\\\d\",\"kind\":\"owned_key\",\"key\":\"k\\tey\",\"first_contact\":false}," ++
            "{\"path\":\"/h/plain\",\"kind\":\"whole_file\",\"first_contact\":true}],\"packages\":[]}\n",
        jw.written(),
    );
}

test "emitPorcelain / emitJson: packages ride the same records, keyed by state" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const missing = [_]mox.packages.drift.Missing{.{
        .row = .{
            .name = "ghostty",
            .backend = "brew",
            .when = null,
            .fields = &.{},
            .origin = "/tmp/x.toml",
            .label = "data/packages/a.toml",
            .index = 0,
        },
        .id = "cask:ghostty",
    }};
    const untracked = [_][]const u8{"htop"};
    const backends = [_]mox.packages.report.BackendDrift{.{
        .backend = "brew",
        .drift = .{ .missing = &missing, .untracked = &untracked },
    }};
    const rep: mox.packages.report.Report = .{ .in_use = true, .backends = &backends };

    // A missing cask carries the prefixed id it is compared by AND the name
    // the manifest spells, so neither has to be re-derived downstream.
    var pw: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&pw.writer, &.{}, .{ .report = rep });
    try testing.expectEqualStrings(
        "package_missing\tbrew\tcask:ghostty\n" ++
            "package_untracked\tbrew\thtop\n",
        pw.written(),
    );

    var jw: std.Io.Writer.Allocating = .init(al);
    try emitJson(&jw.writer, &.{}, .{ .report = rep });
    try testing.expectEqualStrings(
        "{\"files\":[],\"packages\":[" ++
            "{\"backend\":\"brew\",\"state\":\"missing\",\"id\":\"cask:ghostty\",\"name\":\"ghostty\"}," ++
            "{\"backend\":\"brew\",\"state\":\"untracked\",\"id\":\"htop\"}]}\n",
        jw.written(),
    );
}

test "emitPorcelain / emitJson / printPackageSummary: a removed package follows the missing ones and is a problem" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const row: mox.packages.manifest.Row = .{
        .name = "ripgrep",
        .backend = "brew",
        .when = null,
        .fields = &.{},
        .origin = "/tmp/x.toml",
        .label = "data/packages/a.toml",
        .index = 0,
    };
    var lost = row;
    lost.name = "ghostty";
    const missing = [_]mox.packages.drift.Missing{.{ .row = row, .id = "ripgrep" }};
    const removed = [_]mox.packages.drift.Missing{.{ .row = lost, .id = "cask:ghostty" }};
    const untracked = [_][]const u8{"htop"};
    const backends = [_]mox.packages.report.BackendDrift{.{
        .backend = "brew",
        .drift = .{ .missing = &missing, .removed = &removed, .untracked = &untracked },
    }};
    const pkgs: Packages = .{ .report = .{ .in_use = true, .backends = &backends } };
    try testing.expectEqual(@as(usize, 3), pkgs.problems());

    var pw: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&pw.writer, &.{}, pkgs);
    try testing.expectEqualStrings(
        "package_missing\tbrew\tripgrep\n" ++
            "package_removed\tbrew\tcask:ghostty\n" ++
            "package_untracked\tbrew\thtop\n",
        pw.written(),
    );

    var jw: std.Io.Writer.Allocating = .init(al);
    try emitJson(&jw.writer, &.{}, pkgs);
    try testing.expectEqualStrings(
        "{\"files\":[],\"packages\":[" ++
            "{\"backend\":\"brew\",\"state\":\"missing\",\"id\":\"ripgrep\",\"name\":\"ripgrep\"}," ++
            "{\"backend\":\"brew\",\"state\":\"removed\",\"id\":\"cask:ghostty\",\"name\":\"ghostty\"}," ++
            "{\"backend\":\"brew\",\"state\":\"untracked\",\"id\":\"htop\"}]}\n",
        jw.written(),
    );

    var sw: std.Io.Writer.Allocating = .init(al);
    try printPackageSummary(&sw.writer, pkgs, false);
    try testing.expectEqualStrings("  Packages: 1 missing, 1 removed, 1 untracked.\n", sw.written());
}

test "emitPorcelain / emitJson: an astray package carries its reason and its repair" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const astray = [_]mox.packages.drift.Astray{.{
        .row = .{
            .name = "owner/tap/emacs-plus@30",
            .backend = "brew",
            .when = null,
            .fields = &.{},
            .origin = "/tmp/x.toml",
            .label = "data/packages/a.toml",
            .index = 0,
        },
        .id = "owner/tap/emacs-plus@30",
        .why = "installed through the alias \"x\"",
        .fix = "brew uninstall a\tb && brew install c",
    }};
    const backends = [_]mox.packages.report.BackendDrift{.{
        .backend = "brew",
        .drift = .{ .astray = &astray },
    }};
    const pkgs: Packages = .{ .report = .{ .in_use = true, .backends = &backends } };
    // Counted against the exit code: the machine does not match its
    // declaration until the package is held under its own name.
    try testing.expectEqual(@as(usize, 1), pkgs.problems());

    var pw: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&pw.writer, &.{}, pkgs);
    try testing.expectEqualStrings(
        "package_astray\tbrew\towner/tap/emacs-plus@30\tinstalled through the alias \"x\"\tbrew uninstall a\\tb && brew install c\n",
        pw.written(),
    );

    var jw: std.Io.Writer.Allocating = .init(al);
    try emitJson(&jw.writer, &.{}, pkgs);
    try testing.expectEqualStrings(
        "{\"files\":[],\"packages\":[" ++
            "{\"backend\":\"brew\",\"state\":\"astray\",\"id\":\"owner/tap/emacs-plus@30\",\"name\":\"owner/tap/emacs-plus@30\"," ++
            "\"why\":\"installed through the alias \\\"x\\\"\",\"fix\":\"brew uninstall a\\tb && brew install c\"}]}\n",
        jw.written(),
    );
}

test "emitPorcelain / emitJson: a backend whose astray check failed is a record, never a clean set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const backends = [_]mox.packages.report.BackendDrift{.{
        .backend = "brew",
        .drift = .{},
        .unchecked = "brew exited nonzero answering what mox asked, saying why above",
    }};
    const pkgs: Packages = .{ .report = .{ .in_use = true, .backends = &backends } };
    try testing.expectEqual(@as(usize, 1), pkgs.problems());

    var pw: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&pw.writer, &.{}, pkgs);
    try testing.expectEqualStrings(
        "package_unchecked\tbrew\t-\tbrew exited nonzero answering what mox asked, saying why above\n",
        pw.written(),
    );

    var jw: std.Io.Writer.Allocating = .init(al);
    try emitJson(&jw.writer, &.{}, pkgs);
    try testing.expectEqualStrings(
        "{\"files\":[],\"packages\":[{\"backend\":\"brew\",\"state\":\"unchecked\",\"why\":\"brew exited nonzero answering what mox asked, saying why above\"}]}\n",
        jw.written(),
    );
}

test "emitPorcelain / emitJson: an installed package that could not be judged is a record of its own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const unchecked = [_]mox.packages.drift.Unchecked{.{
        .row = .{
            .name = "readline",
            .backend = "brew",
            .when = null,
            .fields = &.{},
            .origin = "/tmp/x.toml",
            .label = "data/packages/a.toml",
            .index = 0,
        },
        .id = "readline",
        .why = "its install receipt\tx could not be read",
    }};
    const backends = [_]mox.packages.report.BackendDrift{.{
        .backend = "brew",
        .drift = .{ .unchecked = &unchecked },
    }};
    const pkgs: Packages = .{ .report = .{ .in_use = true, .backends = &backends } };
    try testing.expectEqual(@as(usize, 1), pkgs.problems());

    var pw: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&pw.writer, &.{}, pkgs);
    try testing.expectEqualStrings("package_unchecked\tbrew\treadline\tits install receipt\\tx could not be read\n", pw.written());

    var jw: std.Io.Writer.Allocating = .init(al);
    try emitJson(&jw.writer, &.{}, pkgs);
    try testing.expectEqualStrings(
        "{\"files\":[],\"packages\":[{\"backend\":\"brew\",\"state\":\"unchecked\",\"id\":\"readline\",\"name\":\"readline\",\"why\":\"its install receipt\\tx could not be read\"}]}\n",
        jw.written(),
    );
}

test "emitPorcelain / emitJson: a broken manager is a record of its own" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    const broken = [_]mox.packages.report.Broken{.{ .backend = "brew", .probe = "brew --version", .code = 1 }};
    const rep: mox.packages.report.Report = .{ .in_use = true, .broken = &broken };

    var pw: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&pw.writer, &.{}, .{ .report = rep });
    try testing.expectEqualStrings("package_broken\tbrew\t1\tbrew --version\t\n", pw.written());

    var jw: std.Io.Writer.Allocating = .init(al);
    try emitJson(&jw.writer, &.{}, .{ .report = rep });
    try testing.expectEqualStrings(
        "{\"files\":[],\"packages\":[{\"backend\":\"brew\",\"state\":\"broken\",\"exit\":1,\"probe\":\"brew --version\"}]}\n",
        jw.written(),
    );
}

test "emitPorcelain / emitJson: a call that never exited is told apart from a genuine exit 255" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    // Two managers a reader must be able to tell apart: one whose probe
    // really exited 255, one whose verb was killed before it could exit. The
    // exit field is the only thing that says which, and the reason rides its
    // own field rather than standing in for the probe.
    const broken = [_]mox.packages.report.Broken{
        .{ .backend = "brew", .probe = "brew --version", .code = 255 },
        .{ .backend = "macports", .probe = "list", .code = null, .why = "timed out, killed" },
    };
    const rep: mox.packages.report.Report = .{ .in_use = true, .broken = &broken };

    var pw: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&pw.writer, &.{}, .{ .report = rep });
    try testing.expectEqualStrings(
        "package_broken\tbrew\t255\tbrew --version\t\n" ++
            "package_broken\tmacports\t-\tlist\ttimed out, killed\n",
        pw.written(),
    );

    var jw: std.Io.Writer.Allocating = .init(al);
    try emitJson(&jw.writer, &.{}, .{ .report = rep });
    try testing.expectEqualStrings(
        "{\"files\":[],\"packages\":[" ++
            "{\"backend\":\"brew\",\"state\":\"broken\",\"exit\":255,\"probe\":\"brew --version\"}," ++
            "{\"backend\":\"macports\",\"state\":\"broken\",\"exit\":null,\"probe\":\"list\",\"why\":\"timed out, killed\"}]}\n",
        jw.written(),
    );
}

test "emitPorcelain / emitJson: a refused manifest is a record, never an empty package set" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const al = arena.allocator();

    // What the machine formats saw of a refusal before: nothing at all, which
    // is what a machine with every package accounted for looks like.
    var clean_p: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&clean_p.writer, &.{}, .{});
    try testing.expectEqualStrings("", clean_p.written());

    var pw: std.Io.Writer.Allocating = .init(al);
    try emitPorcelain(&pw.writer, &.{}, .{ .broken = true });
    try testing.expectEqualStrings("package_refused\n", pw.written());

    var jw: std.Io.Writer.Allocating = .init(al);
    try emitJson(&jw.writer, &.{}, .{ .broken = true });
    try testing.expectEqualStrings(
        "{\"files\":[],\"packages\":[{\"state\":\"refused\"}]}\n",
        jw.written(),
    );

    // The refusal is the whole pass, so it leads. No path produces both today
    // -- a refusal reaches no backend -- and the order is pinned so that a
    // reader who meets both knows which one describes the run.
    const broken = [_]mox.packages.report.Broken{.{ .backend = "brew", .probe = "brew --version", .code = 1 }};
    var both: std.Io.Writer.Allocating = .init(al);
    try emitJson(&both.writer, &.{}, .{ .broken = true, .report = .{ .in_use = true, .broken = &broken } });
    try testing.expectEqualStrings(
        "{\"files\":[],\"packages\":[{\"state\":\"refused\"}," ++
            "{\"backend\":\"brew\",\"state\":\"broken\",\"exit\":1,\"probe\":\"brew --version\"}]}\n",
        both.written(),
    );
}
