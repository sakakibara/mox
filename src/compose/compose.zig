const std = @import("std");
const source = @import("../source/root.zig");
const category = @import("category.zig");
const catA = @import("catA.zig");
const catB = @import("catB.zig");
const catC = @import("catC.zig");
const match = @import("match.zig");
const interp = @import("interp.zig");
const machine = @import("../machine/root.zig");
const prov_mod = @import("../provenance/root.zig");
const dsl = @import("../dsl/root.zig");

const Io = std.Io;
const ManagedFile = source.tree.ManagedFile;
const Segment = prov_mod.map.Segment;

const peek_limit: usize = 4096;
const max_link_bytes: usize = 64 * 1024 * 1024;

/// Top-level compose: dispatch by category. Returns null if the file
/// should not be materialized (e.g. whole-file when_gate evaluated false
/// in Cat B).
pub fn composeFile(
    arena: std.mem.Allocator,
    io: Io,
    file: ManagedFile,
    bindings: *const dsl.resolver.Resolver,
    machine_state_opt: ?*const machine.state.MachineState,
    secrets: ?catB.SecretCtx,
) !?[]u8 {
    return composeFileTracked(arena, io, file, bindings, machine_state_opt, secrets, null, null);
}

/// Like `composeFile`, but records line provenance into `prov` when non-null.
/// Cat B attributes each output run to its source; a directive-bearing Cat A
/// single layer routes through Cat B and inherits the same per-line
/// attribution; every other Cat A route and all of Cat C get one whole-file
/// segment (structural / binary line attribution is out of scope), origin
/// `.base` when the output came from the base alone and `.overlay` when an
/// overlay contributed, or `.secret` when a resolved secret was inlined. Both
/// categories judge that by what actually composed, never by whether the file
/// DECLARES overlays: one that does not match this machine contributes nothing,
/// and its file still routes by line. A symlink composes its picked
/// alternative as Cat B text (`pickLink`): its base by line, an overlay as one
/// segment, `.overlay` naming it or `.secret`.
///
/// `diag`, when non-null, receives the failing capture's text on a Cat A/B
/// resolution error, so the caller can name which capture failed.
pub fn composeFileTracked(
    arena: std.mem.Allocator,
    io: Io,
    file: ManagedFile,
    bindings: *const dsl.resolver.Resolver,
    machine_state_opt: ?*const machine.state.MachineState,
    secrets: ?catB.SecretCtx,
    prov: ?*std.ArrayList(Segment),
    diag: ?*interp.Diag,
) !?[]u8 {
    if (file.is_symlink) return composeLink(arena, io, file, bindings, machine_state_opt, secrets, prov, diag);
    const cat = (try categoryOf(arena, io, file)) orelse return null;

    switch (cat) {
        // Cat A owns its own provenance: per-line (via Cat B) for a
        // directive-bearing single layer, whole-file otherwise, `.secret` when
        // a resolved secret was inlined.
        .a => return try catA.compose(arena, io, file, bindings, machine_state_opt, secrets, prov, diag),
        .b => return try catB.composeTracked(arena, io, file, bindings, machine_state_opt, secrets, prov, diag),
        .c => {
            var from_base = false;
            const bytes = (try catC.compose(arena, io, file, bindings, machine_state_opt, &from_base)) orelse return null;
            try wholeFileSegment(arena, prov, bytes, file, from_base);
            return bytes;
        },
    }
}

/// The alternative of a symlink source that composes under some bindings,
/// or why none does.
pub const LinkPick = struct {
    /// The picked alternative, or null when none applies: nothing composes.
    picked: ?Picked,
    /// With no pick: the head `when` of each alternative whose tuple
    /// matched, joined by `or`, every one of them false. Null when no
    /// tuple matched.
    closed: ?*const dsl.ast.AxisExpr = null,

    pub const Picked = struct {
        /// The source as the text the alternative composes as
        /// (`ManagedFile.linkText`).
        file: ManagedFile,
        /// The alternative's text.
        content: []const u8,
        /// The overlay picked, or null for the base.
        overlay: ?source.tree.Overlay,
    };
};

/// Pick the alternative of symlink `file` that composes under `bindings`.
/// Its base, when it has one, is the empty tuple and each axis overlay its
/// `match.effectiveOverlayTuple`; an alternative applies when its tuple
/// matches and its own head `when` holds, and the most specific one that
/// applies is picked (`match.bestMatch`). Every reader of a symlink's pick
/// takes it from here.
///
/// Every overlay whose tuple matches is read, picked or not, and one whose
/// head the symlink cannot take (`source.tree.linkHeadError`) fails the pick
/// with `error.OverlayHeadRefused`, `diag` naming it. The walk reads the
/// base's head on every machine; an overlay's is judged only where its tuple
/// matches, so a machine that never picks it links as it always has.
pub fn pickLink(
    arena: std.mem.Allocator,
    io: Io,
    file: ManagedFile,
    bindings: *const dsl.resolver.Resolver,
    diag: ?*interp.Diag,
) !LinkPick {
    const alts = try file.linkAlternatives(arena);
    const text = file.linkText();
    const all_tuples = try arena.alloc(source.tree.AxisTuple, alts.len);
    const contents = try arena.alloc(?[]const u8, alts.len);
    for (alts, all_tuples, contents) |alt, *t, *c| {
        c.* = null;
        t.* = .{ .pairs = &.{} };
        const o = alt.overlay orelse continue;
        t.* = match.effectiveOverlayTuple(o, bindings);
        if (!match.matches(t.*, bindings)) continue;
        const content = try Io.Dir.cwd().readFileAlloc(io, o.path, arena, .limited(max_link_bytes));
        if (try source.tree.linkHeadError(arena, content, file.source_base_path)) |why| {
            if (diag) |d| d.set(try std.fmt.allocPrint(arena, "{s}: {s}", .{ try source.path.toKey(arena, o.path), why }));
            return error.OverlayHeadRefused;
        }
        c.* = content;
    }
    var left: std.ArrayList(usize) = .empty;
    for (0..alts.len) |i| try left.append(arena, i);
    var tuples: std.ArrayList(source.tree.AxisTuple) = .empty;
    var closed: ?*const dsl.ast.AxisExpr = null;
    while (true) {
        tuples.clearRetainingCapacity();
        for (left.items) |i| try tuples.append(arena, all_tuples[i]);
        const best = match.bestMatch(tuples.items, bindings) orelse return .{ .picked = null, .closed = closed };
        const i = left.items[best];
        const content = contents[i] orelse try Io.Dir.cwd().readFileAlloc(io, alts[i].path, arena, .limited(max_link_bytes));
        if (try catB.headGate(arena, text, content)) |gate| {
            if (!dsl.axis.evaluate(gate, bindings)) {
                closed = if (closed) |c| try orExpr(arena, c, gate) else gate;
                _ = left.orderedRemove(best);
                continue;
            }
        }
        return .{ .picked = .{ .file = text, .content = content, .overlay = alts[i].overlay } };
    }
}

fn orExpr(arena: std.mem.Allocator, left: *const dsl.ast.AxisExpr, right: *const dsl.ast.AxisExpr) !*const dsl.ast.AxisExpr {
    const node = try arena.create(dsl.ast.AxisExpr);
    node.* = .{ .or_ = .{ .left = left, .right = right } };
    return node;
}

/// Compose symlink `file`'s picked alternative as Cat B text. An overlay's
/// target is one segment, so commit never writes it into the base.
fn composeLink(
    arena: std.mem.Allocator,
    io: Io,
    file: ManagedFile,
    bindings: *const dsl.resolver.Resolver,
    machine_state_opt: ?*const machine.state.MachineState,
    secrets: ?catB.SecretCtx,
    prov: ?*std.ArrayList(Segment),
    diag: ?*interp.Diag,
) !?[]u8 {
    const pick = (try pickLink(arena, io, file, bindings, diag)).picked orelse return null;
    const overlay = pick.overlay orelse
        return catB.composeTrackedContent(arena, io, pick.file, bindings, machine_state_opt, secrets, prov, diag, pick.content, &.{}, true);
    var lines: std.ArrayList(Segment) = .empty;
    const bytes = (try catB.composeTrackedContent(arena, io, pick.file, bindings, machine_state_opt, secrets, if (prov != null) &lines else null, diag, pick.content, &.{}, true)) orelse return null;
    if (prov) |p| {
        const n = prov_mod.map.lineCount(bytes);
        const origin: prov_mod.map.Origin = if (prov_mod.map.hasSecret(lines.items)) .secret else .{ .overlay = .{ .path = overlay.path } };
        if (n > 0) try p.append(arena, .{ .out_start = 0, .out_len = n, .origin = origin });
    }
    return bytes;
}

/// Compose every one of `files` that renders, generators included, for the
/// secrets they resolve into `secrets.cache`: what a caller that masks or
/// refuses by every value the source names does first. A file that does not
/// compose is skipped.
pub fn resolveAll(
    arena: std.mem.Allocator,
    io: Io,
    files: []const ManagedFile,
    bindings: *const dsl.resolver.Resolver,
    machine_state_opt: ?*const machine.state.MachineState,
    secrets: catB.SecretCtx,
) void {
    for (files) |file| {
        if (file.head_error.len > 0 or file.create_once or file.is_symlink) continue;
        if (catB.composeGenerator(arena, io, file, bindings, machine_state_opt, secrets, null)) |outputs| {
            if (outputs != null) continue;
        } else |_| continue;
        var sink: std.ArrayList(Segment) = .empty;
        _ = composeFileTracked(arena, io, file, bindings, machine_state_opt, secrets, &sink, null) catch {};
    }
}

/// The category `composeFileTracked` will route `file` through: sniffed from
/// a sample of its base, or of its first overlay when it has no base. Null
/// when there is neither, which is the one case that composes to nothing
/// without consulting a category at all. One definition, so a scanner that
/// has to know whether a position is interpolated reads the same verdict
/// compose acts on. A symlink routes by no category (`pickLink`).
pub fn categoryOf(arena: std.mem.Allocator, io: Io, file: ManagedFile) !?category.Category {
    const sample_path: []const u8 = if (file.has_base)
        file.source_base_abs
    else if (file.overlays.len > 0)
        file.overlays[0].path
    else
        return null;
    const sample = try peekFile(io, arena, sample_path);
    return category.detect(file.format, file.source_base_path, sample);
}

/// The whole-file gate's axis expression that just decided `file` is absent
/// on this machine, or null when `file` has no whole-file gate (unconditional,
/// gated only by region/overlay, or Cat C -- which has no gate concept at
/// all). A caller advising on a skip already knows the file composed to null,
/// and only wants the expression to inspect. Scoped to the whole-file gate
/// alone; a region gate or an overlay tuple is `mox doctor`'s repo-wide sweep
/// to catch, not a per-file apply-time advisory. A symlink's is the head
/// gates `pickLink` finds closed under `bindings`, null when an alternative
/// applies or none matched by tuple; any other file's is found by the same
/// category detection `composeFileTracked` uses, without evaluating.
pub fn wholeFileGateAxisExpr(
    arena: std.mem.Allocator,
    io: Io,
    file: ManagedFile,
    bindings: *const dsl.resolver.Resolver,
) !?*const dsl.ast.AxisExpr {
    if (file.is_symlink) return (try pickLink(arena, io, file, bindings, null)).closed;
    if (file.gate != null) return catA.wholeFileGateAxisExpr(arena, io, file);
    if (!file.has_base) return null;
    const sample = try peekFile(io, arena, file.source_base_abs);
    const cat = category.detect(file.format, file.source_base_path, sample);
    return switch (cat) {
        .a => try catA.wholeFileGateAxisExpr(arena, io, file),
        .b => try catB.wholeFileGateAxisExpr(arena, io, file),
        .c => null,
    };
}

/// Attribute the whole of `bytes` to a single segment for a Cat C file.
fn wholeFileSegment(arena: std.mem.Allocator, prov: ?*std.ArrayList(Segment), bytes: []const u8, file: ManagedFile, from_base: bool) !void {
    const p = prov orelse return;
    const n = prov_mod.map.lineCount(bytes);
    if (n == 0) return;
    const origin: prov_mod.map.Origin = if (from_base)
        .{ .base = .{ .line = 1 } }
    else
        .{ .overlay = .{ .path = if (file.source_base_abs.len > 0) file.source_base_abs else file.source_base_path } };
    try p.append(arena, .{ .out_start = 0, .out_len = n, .origin = origin });
}

/// Read enough of `path` to sniff the file category. Opens the file and
/// reads only `peek_limit` bytes -- large binary files (icons, fonts, etc.)
/// can be tens of MB and we don't want to load them just to detect Cat C.
/// Memory is owned by `arena`.
fn peekFile(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    var file = try Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const buf = try arena.alloc(u8, peek_limit);
    var reader_buf: [4096]u8 = undefined;
    var reader = file.reader(io, &reader_buf);
    const n = try reader.interface.readSliceShort(buf);
    return buf[0..n];
}
