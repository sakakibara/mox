//! `mox diff`: show, per managed file, a unified diff of the composed output
//! against the current live file. It takes no writer lock and writes no
//! live file or record: it holds the readers lock, creating its file when
//! missing. `--stat` prints a one-line added/removed summary
//! per file instead of the full hunks. A difference is not an error (exit
//! 0); a refusal exits 1.

const std = @import("std");
const cli = @import("cli");
const state_cli = @import("state.zig");
const State = mox.state.Draft;
const apply_cmd = @import("apply.zig");
const app = @import("app.zig");
const mox = @import("../root.zig");
const display = @import("display.zig");
const style = @import("style.zig");
const tty = @import("tty.zig");
const status_mod = @import("status.zig");
const scope = @import("scope.zig");
const edit = @import("edit.zig");

const Io = std.Io;
const Hunk = mox.diff.lines.Hunk;

const max_file_bytes: usize = 64 * 1024 * 1024;

/// Added/removed line counts for one file's diff.
pub const Stat = struct {
    added: usize = 0,
    removed: usize = 0,
};

/// Sum the added (`+`, from composed) and removed (`-`, from live) line counts
/// across every hunk. `a` is the live side, `b` the composed side.
pub fn statOf(hunks: []const Hunk) Stat {
    var s: Stat = .{};
    for (hunks) |h| {
        s.removed += h.a_len;
        s.added += h.b_len;
    }
    return s;
}

/// Render a unified diff for one file. `a_lines` is the live content, `b_lines`
/// the composed content, `hunks` the edit script turning live into composed.
/// The lines are printed as given: the caller masks what must not reach
/// stdout. Returns arena-owned bytes; an empty string when there are no hunks.
pub fn renderFile(
    arena: std.mem.Allocator,
    label: []const u8,
    a_lines: []const []const u8,
    b_lines: []const []const u8,
    hunks: []const Hunk,
    sty: style.Style,
) ![]u8 {
    return renderImpl(arena, label, a_lines, b_lines, hunks, sty, false);
}

/// `renderFile` for canonical owned blobs: a hunk that does not itself start
/// at a `= <path>` section header is preceded by the header of the section
/// it falls in, printed as a context line, so a scalar-value hunk names its
/// key path.
pub fn renderOwnedFile(
    arena: std.mem.Allocator,
    label: []const u8,
    a_lines: []const []const u8,
    b_lines: []const []const u8,
    hunks: []const Hunk,
    sty: style.Style,
) ![]u8 {
    return renderImpl(arena, label, a_lines, b_lines, hunks, sty, true);
}

fn renderImpl(
    arena: std.mem.Allocator,
    label: []const u8,
    a_lines: []const []const u8,
    b_lines: []const []const u8,
    hunks: []const Hunk,
    sty: style.Style,
    section_context: bool,
) ![]u8 {
    if (hunks.len == 0) return "";
    var aw: Io.Writer.Allocating = .init(arena);
    const out = &aw.writer;
    try sty.dim(out);
    try out.print("--- {s} (live)\n", .{label});
    try out.print("+++ {s} (composed)\n", .{label});
    try sty.close(out);
    for (hunks) |h| {
        try sty.dim(out);
        try out.print("@@ -{d},{d} +{d},{d} @@\n", .{ h.a_start + 1, h.a_len, h.b_start + 1, h.b_len });
        try sty.close(out);
        if (section_context) {
            if (sectionContextOf(a_lines, b_lines, h)) |header| {
                try sty.dim(out);
                try out.print(" {s}\n", .{header});
                try sty.close(out);
            }
        }
        var i: u32 = 0;
        while (i < h.a_len) : (i += 1) {
            try sty.red(out);
            try out.print("-{s}\n", .{a_lines[h.a_start + i]});
            try sty.close(out);
        }
        i = 0;
        while (i < h.b_len) : (i += 1) {
            try sty.green(out);
            try out.print("+{s}\n", .{b_lines[h.b_start + i]});
            try sty.close(out);
        }
    }
    return aw.toOwnedSlice();
}

/// The `= <path>` header of the section the hunk's first displayed line
/// falls in, or null when the hunk itself starts at a header line (the
/// context would only repeat it).
fn sectionContextOf(a_lines: []const []const u8, b_lines: []const []const u8, h: Hunk) ?[]const u8 {
    const first: []const u8 = if (h.b_len > 0)
        b_lines[h.b_start]
    else if (h.a_len > 0)
        a_lines[h.a_start]
    else
        return null;
    if (std.mem.startsWith(u8, first, "= ")) return null;
    if (h.b_len > 0) {
        if (headerBefore(b_lines, h.b_start)) |hd| return hd;
    }
    if (h.a_len > 0) {
        if (headerBefore(a_lines, h.a_start)) |hd| return hd;
    }
    return null;
}

fn headerBefore(lines: []const []const u8, start: usize) ?[]const u8 {
    var i = start;
    while (i > 0) {
        i -= 1;
        if (std.mem.startsWith(u8, lines[i], "= ")) return lines[i];
    }
    return null;
}

const shapes = mox.provenance.shapes;
const Span = shapes.Span;

/// Which side of a hunk a line is on.
const Side = enum { live, composed };

/// `lines` with each line a hunk prints on `side` replaced by `show(line)`;
/// the rest are left as they are, since nothing prints them.
fn shownLines(
    arena: std.mem.Allocator,
    lines: []const []const u8,
    hunks: []const Hunk,
    side: Side,
    ctx: anytype,
    comptime show: fn (@TypeOf(ctx), std.mem.Allocator, usize, []const u8) anyerror![]const u8,
) ![]const []const u8 {
    const out = try arena.dupe([]const u8, lines);
    for (hunks) |h| {
        const start = if (side == .live) h.a_start else h.b_start;
        const len = if (side == .live) h.a_len else h.b_len;
        var i: usize = start;
        while (i < start + len) : (i += 1) out[i] = try show(ctx, arena, i, lines[i]);
    }
    return out;
}

/// The composed side as diff prints it: the secret slots this render's
/// provenance names, and every form of every value this render wrote,
/// masked.
const ComposedMask = struct {
    forms: shapes.Forms,
    spans: []const ?[]Span,

    fn show(m: ComposedMask, arena: std.mem.Allocator, i: usize, line: []const u8) anyerror![]const u8 {
        var spans: std.ArrayList(Span) = .empty;
        if (i < m.spans.len) if (m.spans[i]) |sp| try spans.appendSlice(arena, sp);
        try shapes.formSpans(arena, line, m.forms, &spans);
        return shapes.mask(arena, line, spans.items, mox.provenance.map.secret_redaction);
    }
};

/// The live side as diff prints it: each line as `shapes.shown` gives it,
/// paired with the outline the last apply wrote the file with, every form
/// of every value this run resolved masked. In a file that may hold a
/// secret (`strict`), a line paired with nothing is replaced whole: an
/// edited line can hold a value no shape or form finds.
const LiveMask = struct {
    forms: shapes.Forms,
    outline: []const shapes.Entry,
    pairing: shapes.Pairing,
    strict: bool,

    fn show(m: LiveMask, arena: std.mem.Allocator, i: usize, line: []const u8) anyerror![]const u8 {
        if (m.strict and m.pairing.entry_of[i] == null) return mox.provenance.map.line_redaction;
        return shapes.shown(arena, m.outline, m.pairing, i, line, m.forms);
    }
};

/// Every form of every secret value this run resolved: diff composes
/// every file before it prints one, so these are the values of the whole
/// source, whichever file prints. A value with the whitespace at its edges
/// trimmed, as a link target trims it, is a form too, from
/// `shapes.min_fragment` bytes like a line of a value of several lines.
fn runForms(st: *State, arena: std.mem.Allocator) !shapes.Forms {
    const all = if (st.secrets) |c| try c.values(arena) else &.{};
    var values: std.ArrayList([]const u8) = .empty;
    try values.appendSlice(arena, all);
    for (all) |v| {
        const t = std.mem.trim(u8, v, link_trim);
        if (t.len >= shapes.min_fragment and t.len < v.len) try values.append(arena, t);
    }
    return shapes.writtenForms(arena, values.items);
}

/// The composed side of a diff, masked.
fn composedShown(arena: std.mem.Allocator, forms: shapes.Forms, lines: []const []const u8, hunks: []const Hunk, segments: []const mox.provenance.map.Segment) ![]const []const u8 {
    const m: ComposedMask = .{ .forms = forms, .spans = try shapes.secretSpans(arena, lines, segments, forms) };
    return shownLines(arena, lines, hunks, .composed, m, ComposedMask.show);
}

/// `lines`, every one of them, with every one of `forms` masked.
fn formsShown(arena: std.mem.Allocator, forms: shapes.Forms, lines: []const []const u8) ![]const []const u8 {
    const m: ComposedMask = .{ .forms = forms, .spans = &.{} };
    const out = try arena.alloc([]const u8, lines.len);
    for (lines, out, 0..) |l, *o, i| o.* = try m.show(arena, i, l);
    return out;
}

const Spec = struct {
    stat: cli.Flag(.{ .help = "per-file added/removed summary instead of full hunks" }),
    color: cli.Opt(style.ColorFlag, .{ .default = "auto", .value_name = "color", .help = "auto|always|never" }),
    paths: cli.Rest(.{ .help = "limit to these files (default: all)", .complete = .{ .dynamic = "managed-file" } }),
};

fn run(ctx: *app.Ctx, a: cli.Args(Spec)) anyerror!u8 {
    if (try apply_cmd.attributesFailure(ctx, "mox diff")) return 2;
    if (try apply_cmd.privateRefusal(ctx, "mox diff")) return 2;
    const context = ctx.context.?;
    const st = (try state_cli.open(ctx, .{ .writes = false, .locked = false })) orelse return 2;
    const stat_mode = a.stat;
    const sty = style.Style{ .on = style.enabled(
        tty.isInteractive(1),
        context.env.get(ctx.alloc, "NO_COLOR") != null,
        a.color orelse .auto,
    ) };

    const m_state = try mox.machine.state.capture(ctx.alloc, ctx.io, context.env, context.paths.repo_dir, context.paths.private_dir);
    var bindings_map = try mox.machine.bindings.fromMachineState(ctx.alloc, m_state);
    var live_ctx: mox.dsl.resolver.Resolver.Live = m_state.liveResolver(&bindings_map);
    var bindings: mox.dsl.resolver.Resolver = .{ .live = &live_ctx };
    var secret_cache = mox.secret.cache.Cache.init(ctx.alloc);
    const secrets: mox.compose.catB.SecretCtx = .{ .env = context.env, .cache = &secret_cache };
    st.secrets = &secret_cache;

    const src_dir = try std.fs.path.join(ctx.alloc, &.{ context.paths.repo_dir, "src" });
    var walk_diag: mox.source.tree.Diag = .{};
    const base_tree = mox.source.tree.walkDiag(ctx.alloc, ctx.io, src_dir, m_state.home, &walk_diag) catch |e| switch (e) {
        error.FileNotFound => {
            try ctx.err.print("mox diff: source tree not found at {s}\n", .{src_dir});
            return 0;
        },
        error.OwnOnSeedOnce,
        error.OwnOnGenerator,
        error.OwnAndDisown,
        error.OwnPathOverlap,
        error.InvalidOwnPath,
        error.InvalidCheckDirective,
        error.CheckWithoutOwnership,
        => {
            try ctx.err.print("mox diff: ownership declaration: {s}: {s}\n", .{
                walk_diag.capture() orelse "?", mox.apply.owned.ownDiagText(e),
            });
            return 1;
        },
        error.TomlParseError,
        => {
            try ctx.err.print("mox diff: {s}\n", .{try mox.source.attributes.parseFailure(ctx.alloc, ctx.io, context.paths.repo_dir)});
            return 2;
        },
        else => return e,
    };
    const tree = (try apply_cmd.mergePrivate(ctx, "mox diff", base_tree)) orelse return 2;

    const ruleset = try mox.source.ignore.load.load(ctx.alloc, ctx.io, context.paths.repo_dir, &bindings, &m_state);
    const home = m_state.home;

    var files: []const mox.source.tree.ManagedFile = tree.files;
    if (a.paths.len > 0) {
        var diag: scope.Diag = .{};
        files = scope.filterTree(ctx.alloc, ctx.io, tree.files, home, context.cwd, a.paths, &diag) catch |e| switch (e) {
            error.NotManaged => {
                try ctx.err.print("mox diff: {s}: not managed\n", .{diag.capture().?});
                if (diag.captureResolved()) |r|
                    try ctx.err.print("mox diff:   looked for {f}\n", .{display.of(r, home)});
                return 1;
            },
            error.OutOfMemory => return e,
            else => |f| return edit.reportTarget(ctx.err, "mox diff", diag.capture().?, f),
        };
    }

    // Resolve every secret the source names before printing any file, so a
    // value is masked in every file whatever order they print in.
    mox.compose.resolveAll(ctx.alloc, ctx.io, tree.files, &bindings, &m_state, secrets);

    var total: Stat = .{};
    var changed: usize = 0;
    // A malformed attributes entry is a refusal: exit 1 once the rest has
    // diffed.
    var refused = false;

    if (a.paths.len == 0) for (tree.entry_errors) |e| {
        try ctx.err.print("  ERROR   {f} ({s})\n", .{ display.of(e.live_path, home), e.err });
        refused = true;
    };
    var scan: mox.apply.generated.OrphanScan = .init(ctx.alloc);
    var dropped: std.ArrayList(status_mod.Dropped) = .empty;
    for (files) |file| {
        // A head declaration the walk could not honor is this file's error
        // alone; every other file still diffs.
        if (file.head_error.len > 0) {
            try scan.walked(file.live_path);
            try ctx.err.print("  ERROR   {f} ({s})\n", .{ display.of(file.live_path, ctx.context.?.paths.home), file.head_error });
            if (file.head_error_attrs) refused = true;
            continue;
        }
        var gdiag: mox.compose.interp.Diag = .{};
        const gen_out = mox.compose.catB.composeGenerator(ctx.alloc, ctx.io, file, &bindings, &m_state, secrets, &gdiag);
        try apply_cmd.scanGenerator(ctx, st, &scan, &ruleset, file.live_path, gen_out);
        // A tracked source matching an ignore rule (itself or a containing
        // directory) is never applied, so diff has nothing to compare it against.
        const rel = try mox.source.path.liveKeyRelToHome(ctx.alloc, home, file.live_path);
        if (ruleset.isPathIgnored(rel, false)) continue;
        // A seed-once file carries no composed content to diff: it is the
        // user's after its first write.
        if (file.create_once) continue;

        // A GENERATOR produces N files at rendered paths and never materializes
        // its own; composing it as an ordinary file rejects its own `into`
        // clause. Diff what it produces -- the same set status reports and
        // apply writes -- rather than erroring on the generator itself.
        {
            if (gen_out catch |e| {
                try ctx.err.print("mox diff: {f}: compose failed: {s}\n", .{ display.of(file.live_path, ctx.context.?.paths.home), @errorName(e) });
                if (gdiag.capture()) |cap|
                    try ctx.err.print("mox diff:   failing item: {s}\n", .{cap});
                continue;
            }) |outputs| {
                for (outputs) |o| {
                    if (o.invalid) |why| {
                        try ctx.err.print("  ERROR   {f} ({s})\n", .{ display.of(o.live_path, home), why });
                        continue;
                    }
                    if (try mox.apply.removable.plantedLink(ctx.alloc, ctx.io, st, home, o.live_path)) |v| if (v == .remove) {
                        try diffLinkReplace(ctx, st, sty, stat_mode, o.live_path, v.remove.link, o.content, o.prov, &total, &changed);
                        continue;
                    };
                    try diffOne(ctx, st, sty, stat_mode, o.live_path, o.content, o.prov, &total, &changed);
                }
                try status_mod.noteDropped(ctx, st, &dropped, file.live_path, outputs);
                continue;
            }
        }

        // Track provenance so secret-covered lines can be redacted from the
        // printed diff: the resolved secret is inlined into the composed bytes,
        // and must never reach stdout.
        var prov: std.ArrayList(mox.provenance.map.Segment) = .empty;
        var diag: mox.compose.interp.Diag = .{};
        const composed = mox.compose.composeFileTracked(ctx.alloc, ctx.io, file, &bindings, &m_state, secrets, &prov, &diag) catch |e| {
            if (e == error.FormatViolation) {
                const rep_ = mox.compose.validate.splitReport(diag.capture() orelse "?");
                try ctx.err.print("  ERROR   {f} ({s})\n", .{ display.of(file.live_path, ctx.context.?.paths.home), rep_.head });
                try mox.compose.validate.writeMore(ctx.err, rep_.more);
                continue;
            }
            try ctx.err.print("mox diff: {f}: compose failed: {s}\n", .{ display.of(file.live_path, ctx.context.?.paths.home), @errorName(e) });
            if (diag.capture()) |cap|
                try ctx.err.print("mox diff:   failing item: {s}\n", .{cap});
            continue;
        };
        // Composes to nothing on this machine. A link mox planted here is
        // judged as apply's `omitFile` judges it and shows as removed: the
        // link apply removes, or a re-pointed link or a file in its place,
        // drift that only `--overwrite` removes. Otherwise, if mox wrote a
        // whole file here, its live content shows on the removed side; an
        // edited one is removed only by `--overwrite`. A path mox never
        // wrote (no record) or an already-absent file is not mox's to
        // remove -- nothing to diff.
        const composed_bytes = composed orelse {
            if (try mox.apply.removable.appliedLink(ctx.alloc, ctx.io, st, ctx.context.?.paths.home, file.live_path)) |v| switch (v) {
                .remove => |found| {
                    try diffFoundRemoval(ctx, st, sty, stat_mode, file.live_path, found, &total, &changed);
                    continue;
                },
                .drift => |d| {
                    try diffFoundRemoval(ctx, st, sty, stat_mode, file.live_path, d.found, &total, &changed);
                    continue;
                },
                .linked_parent => {
                    try ctx.err.print("mox diff: {f}: {s}\n", .{ display.of(file.live_path, home), mox.apply.parent_link.reason });
                    continue;
                },
                .gone, .now_dir, .refused, .kept, .same_file, .ignored, .leave => {},
            };
            if (file.own_paths.len == 0) {
                const rec = st.read(file.live_path);
                if (rec != null) try diffOne(ctx, st, sty, stat_mode, file.live_path, "", &.{}, &total, &changed);
            }
            continue;
        };

        if (file.is_symlink) {
            try diffSymlink(ctx, st, sty, stat_mode, home, file.live_path, composed_bytes, prov.items, &total, &changed);
            continue;
        }

        // A planted link rollback put back: --overwrite replaces it.
        if (try st.rolledBackLink(file.live_path)) |target| {
            try diffLinkReplace(ctx, st, sty, stat_mode, file.live_path, target, composed_bytes, prov.items, &total, &changed);
            continue;
        }

        // A symlink mox planted where a file now belongs: apply replaces the
        // link with the composed file.
        if (try mox.apply.removable.plantedLink(ctx.alloc, ctx.io, st, home, file.live_path)) |v| switch (v) {
            .remove => |found| {
                try diffLinkReplace(ctx, st, sty, stat_mode, file.live_path, found.link, composed_bytes, prov.items, &total, &changed);
                continue;
            },
            .linked_parent => {
                try ctx.err.print("mox diff: {f}: {s}\n", .{ display.of(file.live_path, home), mox.apply.parent_link.reason });
                continue;
            },
            else => {},
        };

        // A partial file diffs its owned subtree only: canonical composed-owned
        // vs canonical live-owned, as text, labeled with the live path.
        if (file.own_paths.len > 0) {
            try diffPartial(ctx, st, sty, stat_mode, file, composed_bytes, prov.items, &total, &changed);
            continue;
        }

        try diffOne(ctx, st, sty, stat_mode, file.live_path, composed_bytes, prov.items, &total, &changed);
    }

    // A file whose source left the tree: apply removes it when unedited, so
    // its live content shows on the removed side.
    if (a.paths.len == 0) {
        const stale = mox.apply.stale;
        const cands = try stale.candidatesOf(ctx.alloc, st, home, tree);
        var live_paths: std.ArrayList([]const u8) = .empty;
        for (tree.files) |f| try live_paths.append(ctx.alloc, f.live_path);
        var inodes = try stale.inodesOf(ctx.alloc, ctx.io, live_paths.items);
        const links = try stale.managedLinks(ctx.alloc, tree.files);
        const jc: mox.apply.removable.Ctx = .{ .home = home, .keep = &scan.keep, .kept = &inodes, .ruleset = &ruleset, .links = &links };
        for (cands) |c| {
            if (try mox.apply.removable.judge(ctx.alloc, ctx.io, jc, c.live_path, mox.apply.removable.wroteOf(c)) != .remove) continue;
            if (c.kind == .symlink) {
                try diffLinkRemoval(ctx, st, sty, stat_mode, c.live_path, c.target, &total, &changed);
            } else try diffOne(ctx, st, sty, stat_mode, c.live_path, "", &.{}, &total, &changed);
        }
        // A file a live generator no longer produces, which apply would prune.
        for (try status_mod.judgeDropped(ctx, st, tree, &ruleset, &scan, dropped.items)) |j| {
            if (j.verdict != .remove) continue;
            try diffOne(ctx, st, sty, stat_mode, j.drop.leaf, "", &.{}, &total, &changed);
        }
        // A file of a generator that left the tree, which apply would remove.
        for (try status_mod.orphanPlan(ctx, st, tree, &ruleset, &scan)) |m| {
            if (m.released) continue;
            for (m.leaves) |leaf| {
                if (leaf.verdict != .remove) continue;
                try diffOne(ctx, st, sty, stat_mode, leaf.path, "", &.{}, &total, &changed);
            }
        }
    }

    if (stat_mode) {
        try ctx.out.print(" {d} file(s) changed, +{d} -{d}\n", .{ changed, total.added, total.removed });
    }
    return if (refused) 1 else 0;
}

/// The bytes a link target drops from each edge of the render.
const link_trim = " \t\r\n";

/// The line a symlink to `target` shows as.
fn linkLine(arena: std.mem.Allocator, target: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "symlink -> {s}\n", .{target});
}

/// Diff a symlink source as apply decides it (`symlinkDisposition`):
/// nothing when the link is in place, else the line of the link apply makes
/// replacing what is there -- an old link, shown as
/// `<mox:redacted-line>`; a file's content, or `file (unreadable)`; or one
/// line naming the kind of any other entry. A drifted site shows what
/// `apply --overwrite` puts there, as a drifted file does; one apply leaves
/// in place under a symlinked directory is reported instead. `home`
/// shortens the path in that report.
fn diffSymlink(
    ctx: *app.Ctx,
    st: *State,
    sty: style.Style,
    stat_mode: bool,
    home: []const u8,
    live_path: []const u8,
    composed_bytes: []const u8,
    prov_segments: []const mox.provenance.map.Segment,
    total: *Stat,
    changed: *usize,
) !void {
    const target = std.mem.trim(u8, composed_bytes, link_trim);
    const site = mox.apply.applied.inspectSymSite(ctx.io, ctx.alloc, live_path);
    const written = try mox.apply.removable.writtenFile(ctx.alloc, ctx.io, st, ctx.context.?.paths.home, live_path);
    if (mox.apply.drift.symlinkDisposition(site, st.readSymlink(live_path), target, written != null) == .unchanged) return;
    // Apply removes what is there before it links, and refuses to remove
    // through a symlinked directory.
    if (site != .absent and mox.apply.parent_link.through(ctx.io, ctx.context.?.paths.home, live_path, null)) {
        try ctx.err.print("mox diff: {f}: {s}\n", .{ display.of(live_path, home), mox.apply.parent_link.reason });
        return;
    }
    const link = try linkLine(ctx.alloc, target);
    // The trim drops the composed lines before the target; the target's
    // secret lines must still line up with its provenance.
    const lead = composed_bytes.len - std.mem.trimStart(u8, composed_bytes, link_trim).len;
    const prov = try linesFrom(ctx.alloc, prov_segments, std.mem.count(u8, composed_bytes[0..lead], "\n"));
    const live: []const u8 = switch (site) {
        .absent => "",
        .symlink => |cur| return diffLinkLines(ctx, st, sty, stat_mode, live_path, try linkLine(ctx.alloc, cur), true, link, prov, total, changed),
        .directory => "directory\n",
        .other => switch (mox.apply.write.guardLiveRead(ctx.io, live_path)) {
            .special => |k| try std.fmt.allocPrint(ctx.alloc, "{s}\n", .{@tagName(k)}),
            .readable, .absent => if (try readLive(ctx, live_path)) |content|
                return diffContent(ctx, st, sty, stat_mode, live_path, content, true, link, prov, total, changed)
            else
                "file (unreadable)\n",
        },
    };
    try diffLinkLines(ctx, st, sty, stat_mode, live_path, live, false, link, prov, total, changed);
}

/// `segments` for the output with its first `n` lines dropped.
fn linesFrom(arena: std.mem.Allocator, segments: []const mox.provenance.map.Segment, n: usize) ![]const mox.provenance.map.Segment {
    if (n == 0) return segments;
    var out: std.ArrayList(mox.provenance.map.Segment) = .empty;
    for (segments) |s| {
        const end = @as(usize, s.out_start) + s.out_len;
        if (end <= n) continue;
        const start = @max(s.out_start, n);
        try out.append(arena, .{ .out_start = @intCast(start - n), .out_len = @intCast(end - start), .origin = s.origin });
    }
    return out.items;
}

/// A symlink mox planted that apply would remove, shown as its line going
/// away.
fn diffLinkRemoval(
    ctx: *app.Ctx,
    st: *State,
    sty: style.Style,
    stat_mode: bool,
    live_path: []const u8,
    target: []const u8,
    total: *Stat,
    changed: *usize,
) !void {
    try diffLinkLines(ctx, st, sty, stat_mode, live_path, try linkLine(ctx.alloc, target), true, "", &.{}, total, changed);
}

/// `found`, what stands where mox planted a link, shown going away as apply
/// removes it: a link as its line, a file as its content, as `diffOne`
/// shows a file apply removes.
fn diffFoundRemoval(
    ctx: *app.Ctx,
    st: *State,
    sty: style.Style,
    stat_mode: bool,
    live_path: []const u8,
    found: mox.apply.removable.Found,
    total: *Stat,
    changed: *usize,
) !void {
    switch (found) {
        .link => |target| try diffLinkRemoval(ctx, st, sty, stat_mode, live_path, target, total, changed),
        .file => |content| try diffContent(ctx, st, sty, stat_mode, live_path, content, false, "", &.{}, total, changed),
    }
}

/// Diff a symlink mox planted that apply replaces with the composed file
/// `composed_bytes`.
fn diffLinkReplace(
    ctx: *app.Ctx,
    st: *State,
    sty: style.Style,
    stat_mode: bool,
    live_path: []const u8,
    target: []const u8,
    composed_bytes: []const u8,
    prov_segments: []const mox.provenance.map.Segment,
    total: *Stat,
    changed: *usize,
) !void {
    try diffLinkLines(ctx, st, sty, stat_mode, live_path, try linkLine(ctx.alloc, target), true, composed_bytes, prov_segments, total, changed);
}

/// Diff `live`, a link's line or the line naming another entry, against
/// `composed`, whose provenance is `prov_segments`: apply replaces the whole
/// entry, so one hunk replaces every line, even of equal text. The composed
/// side is masked as `diffOne` masks it; the live side by every form of
/// every value this run resolved, or, when it is a link (`redact`), each
/// line whole. mox keeps no outline of a link and cannot tell who made one,
/// so its target may hold a secret no form finds: one rotated or dropped
/// since, one kept when `mox remove` released the link, a short line of
/// one, one trimmed.
fn diffLinkLines(
    ctx: *app.Ctx,
    st: *State,
    sty: style.Style,
    stat_mode: bool,
    live_path: []const u8,
    live: []const u8,
    redact: bool,
    composed: []const u8,
    prov_segments: []const mox.provenance.map.Segment,
    total: *Stat,
    changed: *usize,
) !void {
    const a_lines = try mox.diff.lines.splitLines(ctx.alloc, live);
    const b_lines = try mox.diff.lines.splitLines(ctx.alloc, composed);
    const hunks = [_]Hunk{wholeHunk(a_lines.len, b_lines.len)};
    changed.* += 1;
    const s = statOf(&hunks);
    total.added += s.added;
    total.removed += s.removed;
    if (stat_mode) {
        try ctx.out.print(" {f} | +{d} -{d}\n", .{ display.of(live_path, ctx.context.?.paths.home), s.added, s.removed });
        return;
    }
    const forms = try runForms(st, ctx.alloc);
    const a_shown = if (redact) blk: {
        const all = try ctx.alloc.alloc([]const u8, a_lines.len);
        @memset(all, mox.provenance.map.line_redaction);
        break :blk all;
    } else try formsShown(ctx.alloc, forms, a_lines);
    try ctx.out.writeAll(try renderFile(ctx.alloc, live_path, a_shown, try composedShown(ctx.alloc, forms, b_lines, &hunks, prov_segments), &hunks, sty));
}

/// The one hunk that replaces all `a_len` lines with all `b_len`.
fn wholeHunk(a_len: usize, b_len: usize) Hunk {
    return .{ .a_start = 0, .a_len = @intCast(a_len), .b_start = 0, .b_len = @intCast(b_len) };
}

/// Diff one composed result against its live file, printing the rendered hunks
/// (or the `--stat` line) and accumulating totals. Shared by an ordinary
/// managed file and by every file a generator produces, so both report the same
/// way. `prov_segments` is the composed side's provenance, used to redact
/// secret-covered lines: a resolved secret is inlined into the composed bytes
/// and must never reach stdout.
fn diffOne(
    ctx: *app.Ctx,
    st: *State,
    sty: style.Style,
    stat_mode: bool,
    live_path: []const u8,
    composed_bytes: []const u8,
    prov_segments: []const mox.provenance.map.Segment,
    total: *Stat,
    changed: *usize,
) !void {
    // Kind guard BEFORE the open: a FIFO here would block the read and brick
    // the whole diff.
    if (mox.apply.write.guardLiveRead(ctx.io, live_path) == .special) {
        try ctx.err.print("mox diff: {f}: not a regular file; skipped\n", .{display.of(live_path, ctx.context.?.paths.home)});
        return;
    }
    const live = (try readLive(ctx, live_path)) orelse return;
    try diffContent(ctx, st, sty, stat_mode, live_path, live, false, composed_bytes, prov_segments, total, changed);
}

/// The content of the live file at `live_path`, empty when it is absent, or
/// null when it cannot be read, which is reported.
fn readLive(ctx: *app.Ctx, live_path: []const u8) !?[]const u8 {
    return Io.Dir.cwd().readFileAlloc(ctx.io, live_path, ctx.alloc, .limited(max_file_bytes)) catch |e| switch (e) {
        error.FileNotFound => "",
        error.OutOfMemory => return e,
        else => {
            try ctx.err.print("mox diff: {f}: read failed: {s}\n", .{ display.of(live_path, ctx.context.?.paths.home), @errorName(e) });
            return null;
        },
    };
}

/// `diffOne` against `live`, the live file's content. With `whole`, the
/// live file is not of the kind composed, so one hunk replaces every line,
/// even of equal text.
fn diffContent(
    ctx: *app.Ctx,
    st: *State,
    sty: style.Style,
    stat_mode: bool,
    live_path: []const u8,
    live: []const u8,
    whole: bool,
    composed_bytes: []const u8,
    prov_segments: []const mox.provenance.map.Segment,
    total: *Stat,
    changed: *usize,
) !void {
    if (!whole and std.mem.eql(u8, live, composed_bytes)) return;

    const a_lines = try mox.diff.lines.splitLines(ctx.alloc, live);
    const b_lines = try mox.diff.lines.splitLines(ctx.alloc, composed_bytes);
    const replaced = [_]Hunk{wholeHunk(a_lines.len, b_lines.len)};
    const hunks: []const Hunk = if (whole) &replaced else mox.diff.lines.diff(ctx.alloc, a_lines, b_lines) catch |e| switch (e) {
        error.TooManyLines => {
            try ctx.err.print("mox diff: {f}: too large to diff\n", .{display.of(live_path, ctx.context.?.paths.home)});
            return;
        },
        else => return e,
    };
    if (hunks.len == 0) return;

    changed.* += 1;
    const s = statOf(hunks);
    total.added += s.added;
    total.removed += s.removed;

    if (stat_mode) {
        try ctx.out.print(" {f} | +{d} -{d}\n", .{ display.of(live_path, ctx.context.?.paths.home), s.added, s.removed });
    } else {
        const shown = display.of(live_path, ctx.context.?.paths.home);
        const recorded = (try recordedOutline(ctx, st, live_path, live, composed_bytes, prov_segments)) orelse {
            try ctx.err.print("mox diff: {f}: not shown: the live file may hold a resolved secret, and neither its provenance nor this render of its source says where; run `mox apply` to record it (for a file with edits, `mox apply --overwrite {f}` writes it again and keeps the edits in a snapshot)\n", .{ shown, shown });
            return;
        };
        const forms = try runForms(st, ctx.alloc);
        const b_shown = try composedShown(ctx.alloc, forms, b_lines, hunks, prov_segments);
        const m: LiveMask = .{
            .forms = forms,
            .outline = recorded,
            .pairing = try shapes.pair(ctx.alloc, recorded, a_lines),
            .strict = try st.wroteSecret(live_path),
        };
        const a_shown = try shownLines(ctx.alloc, a_lines, hunks, .live, m, LiveMask.show);
        try ctx.out.writeAll(try renderFile(ctx.alloc, live_path, a_shown, b_shown, hunks, sty));
    }
}

/// The outline the live file of `live_path` was last written with: the one
/// its provenance records; none when mox last wrote it with no secret; or,
/// when it was written with one but its provenance is missing, this
/// render's when it reproduces what was written. Null when none of these
/// says where the file's secrets are.
fn recordedOutline(
    ctx: *app.Ctx,
    st: *State,
    live_path: []const u8,
    live: []const u8,
    composed_bytes: []const u8,
    prov_segments: []const mox.provenance.map.Segment,
) !?[]const shapes.Entry {
    const prior = try st.provenance(live_path);
    if (prior) |m| if (m.secretOutline()) |o| return o;
    if (live.len == 0 or !try st.wroteSecret(live_path)) return &.{};
    const f = st.fileRecord(live_path) orelse return null;
    if (!mox.provenance.map.hasSecret(prov_segments) or !std.mem.eql(u8, &f.sha256, &mox.apply.applied.contentHashHex(composed_bytes))) return null;
    const values = if (st.secrets) |c| try c.values(ctx.alloc) else &.{};
    return try shapes.outlineOf(ctx.alloc, composed_bytes, prov_segments, values);
}

/// Diff one partial file's owned subtree: canonical composed-owned vs
/// canonical live-owned, as text, labeled with the live path. Keys in
/// the secret set -- the record's, plus any path the current compose resolved
/// a secret into -- are masked on BOTH sides before diffing, so a resolved
/// value never reaches stdout. A composed document violating its declaration
/// reports apply's ERROR line on stderr; diff stays read-only and keeps
/// its exit contract.
fn diffPartial(
    ctx: *app.Ctx,
    st: *State,
    sty: style.Style,
    stat_mode: bool,
    file: mox.source.tree.ManagedFile,
    composed_bytes: []const u8,
    prov_segments: []const mox.provenance.map.Segment,
    total: *Stat,
    changed: *usize,
) !void {
    const partial_mod = mox.apply.partial;
    const canon_mod = mox.apply.canonical;
    const owned_mod = mox.apply.owned;
    const live_path = file.live_path;
    const own_paths = file.own_paths;
    // The walk only attaches own_paths to structured targets.
    const format = file.format.?;

    const mode: mox.apply.applied.Mode = if (file.ownership == .disown) .disown else .own;
    const owned = partial_mod.OwnedDoc.parse(ctx.alloc, format, composed_bytes) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OwnedUnparseable => {
            try ctx.err.print("  ERROR   {f} (composed source does not parse as {s})\n", .{ display.of(live_path, ctx.context.?.paths.home), @tagName(format) });
            return;
        },
    };
    switch (mode) {
        .own => if (try partial_mod.undeclaredLeaf(ctx.alloc, &owned, own_paths)) |leaf| {
            try ctx.err.print("  ERROR   {f} (composed leaf {s} is outside the declared own paths)\n", .{ display.of(live_path, ctx.context.?.paths.home), leaf });
            return;
        },
        .disown => if (try partial_mod.populatedDisownPath(ctx.alloc, &owned, own_paths)) |spelled| {
            try ctx.err.print("  ERROR   {f} (composed source defines content under disowned path {s})\n", .{ display.of(live_path, ctx.context.?.paths.home), spelled });
            return;
        },
    }

    // Read through a symlinked live path exactly as apply patches it: via the
    // resolved target. A dangling link is the shape apply refuses.
    const live_target = mox.apply.write.resolvePartialLive(ctx.alloc, ctx.io, live_path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DanglingLink => {
            try ctx.err.print("  ERROR   {f} (live path is a dangling symlink; fix or remove the link)\n", .{display.of(live_path, ctx.context.?.paths.home)});
            return;
        },
    };
    // Kind guard BEFORE the open: a FIFO here would block the read and brick
    // the whole diff.
    if (mox.apply.write.guardLiveRead(ctx.io, live_target) == .special) {
        try ctx.err.print("  ERROR   {f} (not a regular file)\n", .{display.of(live_path, ctx.context.?.paths.home)});
        return;
    }
    const live: []const u8 = Io.Dir.cwd().readFileAlloc(ctx.io, live_target, ctx.alloc, .limited(max_file_bytes)) catch |e| switch (e) {
        error.FileNotFound => "",
        else => return e,
    };
    const live_doc = partial_mod.OwnedDoc.parse(ctx.alloc, format, live) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.OwnedUnparseable => {
            const shown = try std.fmt.allocPrint(ctx.alloc, "{f}", .{display.of(live_path, ctx.context.?.paths.home)});
            try ctx.err.print("  ERROR   {s} ({s}; the live file does not parse)\n", .{ shown, try partial_mod.liveParseError(ctx.alloc, format, live, try std.fmt.allocPrint(ctx.alloc, "live {s}", .{shown})) });
            return;
        },
    };

    var pdiag: partial_mod.Diag = .{};
    const secret_scope: []const mox.source.tree.OwnPath = switch (mode) {
        .own => own_paths,
        .disown => try canon_mod.topLevelPaths(ctx.alloc, &owned),
    };
    const flags = partial_mod.secretPathFlags(ctx.alloc, format, composed_bytes, secret_scope, prov_segments, &pdiag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try ctx.err.print("  ERROR   {f} (composed source: {s})\n", .{ display.of(live_path, ctx.context.?.paths.home), pdiag.text() });
            return;
        },
    };
    const record = try st.readOwned(live_path);
    if (record) |r| if (r.canonical_missing) |b| {
        const shown = try std.fmt.allocPrint(ctx.alloc, "{f}", .{display.of(live_path, ctx.context.?.paths.home)});
        try ctx.err.print("  ERROR   {s} ({s})\n", .{ shown, try owned_mod.canonicalMissingWhy(ctx.alloc, b, shown) });
        return;
    };
    var secret_paths: std.ArrayList(mox.source.tree.OwnPath) = .empty;
    if (record) |r| try secret_paths.appendSlice(ctx.alloc, try owned_mod.parseRawPaths(ctx.alloc, r.secret_paths));
    for (secret_scope, flags) |p, flagged| {
        if (flagged and !owned_mod.pathInList(p.segments, secret_paths.items)) {
            try secret_paths.append(ctx.alloc, p);
        }
    }
    const spelled = try ctx.alloc.alloc([]const u8, secret_paths.items.len);
    for (secret_paths.items, spelled) |p, *s| s.* = try canon_mod.pathSpell(ctx.alloc, p.segments);

    const composed_x = switch (mode) {
        .own => try canon_mod.canonicalOwned(ctx.alloc, &owned, own_paths),
        .disown => try canon_mod.canonicalComplement(ctx.alloc, &owned, own_paths),
    };
    const live_x = switch (mode) {
        .own => try canon_mod.canonicalOwned(ctx.alloc, &live_doc, own_paths),
        .disown => try canon_mod.canonicalComplement(ctx.alloc, &live_doc, own_paths),
    };
    const b_text = try maskOwnedSections(ctx.alloc, composed_x, spelled);
    const a_text = try maskOwnedSections(ctx.alloc, live_x, spelled);
    if (std.mem.eql(u8, a_text, b_text)) {
        // Drift confined to secret paths: both sides mask to the same bytes,
        // and silence here would read as "no drift".
        if (!std.mem.eql(u8, live_x, composed_x)) {
            try ctx.out.print("{f}: (no visible difference; the owned changes are under secret paths)\n", .{display.of(live_path, ctx.context.?.paths.home)});
        }
        return;
    }

    const a_lines = try mox.diff.lines.splitLines(ctx.alloc, a_text);
    const b_lines = try mox.diff.lines.splitLines(ctx.alloc, b_text);
    const hunks = mox.diff.lines.diff(ctx.alloc, a_lines, b_lines) catch |e| switch (e) {
        error.TooManyLines => {
            try ctx.err.print("mox diff: {f}: too large to diff\n", .{display.of(live_path, ctx.context.?.paths.home)});
            return;
        },
        else => return e,
    };
    if (hunks.len == 0) return;

    changed.* += 1;
    const s = statOf(hunks);
    total.added += s.added;
    total.removed += s.removed;
    if (stat_mode) {
        try ctx.out.print(" {f} | +{d} -{d}\n", .{ display.of(live_path, ctx.context.?.paths.home), s.added, s.removed });
    } else {
        const forms = try runForms(st, ctx.alloc);
        const rendered = try renderOwnedFile(ctx.alloc, live_path, try formsShown(ctx.alloc, forms, a_lines), try formsShown(ctx.alloc, forms, b_lines), hunks, sty);
        try ctx.out.writeAll(rendered);
    }
}

/// A canonical blob with each named section's body replaced by the secret
/// mask. The header line stays, so a section appearing or disappearing still
/// shows; every key and value under it is hidden. Sections absent from the
/// blob are left alone.
pub fn maskOwnedSections(arena: std.mem.Allocator, blob: []const u8, spelled_paths: []const []const u8) ![]const u8 {
    var text: []const u8 = blob;
    for (spelled_paths) |sp| {
        const sec = mox.apply.canonical.sectionOf(text, sp) orelse continue;
        const start = @intFromPtr(sec.ptr) - @intFromPtr(text.ptr);
        const header_len = (std.mem.indexOfScalar(u8, sec, '\n') orelse (sec.len - 1)) + 1;
        text = try std.mem.concat(arena, u8, &.{
            text[0 .. start + header_len],
            "  " ++ mox.apply.partial.secret_mask ++ "\n",
            text[start + sec.len ..],
        });
    }
    return text;
}

pub const command = app.command(Spec, .{
    .name = "diff",
    .usage = "mox diff [--flags] [<paths...>]",
    .summary = "Show a unified diff of composed output vs each live file",
    .details = "Read-only: takes no writer lock, only the readers lock. A difference is not an error: exit 0 whether or not anything differs. Exit 2 when an attributes.toml, the repo's or the private layer's, is not valid TOML or cannot be read. Exit 1 on a refusal: a path that is not managed, a head ownership declaration that does not parse, or an attributes entry that breaks the schema. A file's own ERROR -- a head directive on an unstructured target or spelled with another file's comment marker, a mox directive in strict JSON, a layer or output that does not parse -- is reported and exits 0.",
    .group = .general,
    .needs_context = true,
}, run);

const testing = std.testing;

test "statOf: sums added and removed across hunks" {
    const hunks = [_]Hunk{
        .{ .a_start = 1, .a_len = 1, .b_start = 1, .b_len = 2 },
        .{ .a_start = 5, .a_len = 3, .b_start = 6, .b_len = 0 },
    };
    const s = statOf(&hunks);
    try testing.expectEqual(@as(usize, 2), s.added);
    try testing.expectEqual(@as(usize, 4), s.removed);
}

test "renderFile: a changed line renders both sides under a hunk header" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = [_][]const u8{ "one", "two", "three" };
    const b = [_][]const u8{ "one", "TWO", "three" };
    const hunks = [_]Hunk{.{ .a_start = 1, .a_len = 1, .b_start = 1, .b_len = 1 }};
    const off = style.Style{ .on = false };
    const out = try renderFile(arena.allocator(), "/home/me/.zshrc", &a, &b, &hunks, off);
    const expected =
        "--- /home/me/.zshrc (live)\n" ++
        "+++ /home/me/.zshrc (composed)\n" ++
        "@@ -2,1 +2,1 @@\n" ++
        "-two\n" ++
        "+TWO\n";
    try testing.expectEqualStrings(expected, out);
}

test "renderFile: no hunks renders empty" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const empty: []const []const u8 = &.{};
    const off = style.Style{ .on = false };
    const out = try renderFile(arena.allocator(), "x", empty, empty, &.{}, off);
    try testing.expectEqualStrings("", out);
}

test "LiveMask: a line is masked at the slots of the shape it pairs with, a value wherever it is, and, strict or failing closed, a line paired with nothing whole" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const red = mox.provenance.map.secret_redaction;
    const outline = [_]shapes.Entry{ .{ .line = "user = me" }, .{ .shape = .{ .pieces = &.{ "token = ", "" } } } };
    const forms = try shapes.writtenForms(a, &.{"s3cr3t"});
    const kept = [_][]const u8{ "user = me", "token = old-value", "copy s3cr3t here" };
    const m: LiveMask = .{ .forms = forms, .outline = &outline, .pairing = try shapes.pair(a, &outline, &kept), .strict = false };
    try testing.expect(!m.pairing.fail_closed);
    try testing.expectEqualStrings("user = me", try m.show(a, 0, kept[0]));
    try testing.expectEqualStrings("token = " ++ red, try m.show(a, 1, kept[1]));
    try testing.expectEqualStrings("copy " ++ red ++ " here", try m.show(a, 2, kept[2]));
    var strict = m;
    strict.strict = true;
    try testing.expectEqualStrings("user = me", try strict.show(a, 0, kept[0]));
    try testing.expectEqualStrings("token = " ++ red, try strict.show(a, 1, kept[1]));
    try testing.expectEqualStrings(mox.provenance.map.line_redaction, try strict.show(a, 2, kept[2]));
    const lost = [_][]const u8{ "user = me", "tok3n: old-value", "other" };
    const f: LiveMask = .{ .forms = forms, .outline = &outline, .pairing = try shapes.pair(a, &outline, &lost), .strict = false };
    try testing.expect(f.pairing.fail_closed);
    try testing.expectEqualStrings("user = me", try f.show(a, 0, lost[0]));
    try testing.expectEqualStrings(mox.provenance.map.line_redaction, try f.show(a, 1, lost[1]));
    try testing.expectEqualStrings(mox.provenance.map.line_redaction, try f.show(a, 2, lost[2]));
}

test "maskOwnedSections: named section bodies are masked, others left verbatim" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const blob = "= api\n  token = \"s3cr3t\"\n  user = \"me\"\n= ui\n  color = \"red\"\n";
    const got = try maskOwnedSections(arena.allocator(), blob, &.{ "api", "absent" });
    const want = "= api\n  " ++ mox.apply.partial.secret_mask ++ "\n= ui\n  color = \"red\"\n";
    try testing.expectEqualStrings(want, got);
    try testing.expect(std.mem.indexOf(u8, got, "s3cr3t") == null);
}

test "renderFile: colored output wraps removed lines red, added lines green, headers dim" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = [_][]const u8{"two"};
    const b = [_][]const u8{"TWO"};
    const hunks = [_]Hunk{.{ .a_start = 0, .a_len = 1, .b_start = 0, .b_len = 1 }};
    const on = style.Style{ .on = true };
    const out = try renderFile(arena.allocator(), "x", &a, &b, &hunks, on);
    const expected =
        "\x1b[2m--- x (live)\n" ++
        "+++ x (composed)\n\x1b[0m" ++
        "\x1b[2m@@ -1,1 +1,1 @@\n\x1b[0m" ++
        "\x1b[31m-two\n\x1b[0m" ++
        "\x1b[32m+TWO\n\x1b[0m";
    try testing.expectEqualStrings(expected, out);
}
