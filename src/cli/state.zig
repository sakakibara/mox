//! How a command opens the state: the directory's acceptance, recovery, and
//! every line those say, printed the same way for every command.

const std = @import("std");
const app = @import("app.zig");
const lock_mod = @import("lock.zig");
const display = @import("display.zig");
const mox = @import("../root.zig");
const state = mox.state;

pub const Open = struct {
    run_kind: state.generation.Kind = .apply,
    undoes: ?[]const u8 = null,
    /// The run writes state; false for a reader and for a dry run.
    writes: bool,
    /// The caller holds the lock.
    locked: bool,
    repair: bool = false,
};

/// The state for this command, or null after saying why it cannot run.
pub fn open(ctx: *app.Ctx, o: Open) !?*state.Draft {
    const r = (try openWithReport(ctx, o)) orelse return null;
    return r.draft;
}

pub const Opened = struct { draft: *state.Draft, report: state.recovery.Report };

/// `open`, with what loading the state found.
pub fn openWithReport(ctx: *app.Ctx, o: Open) !?Opened {
    const context = ctx.context.?;
    const opened = state.open(ctx.alloc, ctx.io, .{
        .state_dir = context.paths.state_dir,
        .origin = context.paths.state_origin,
        .repo_dir = context.paths.repo_dir,
        .home = context.paths.home,
        .run_kind = o.run_kind,
        .undoes = o.undoes,
        .writes = o.writes,
        .locked = o.locked,
        .repair = o.repair,
        .wait = waitFor(ctx),
    }) catch |e| switch (e) {
        error.ReadersLockFailed => {
            try printReadersFailure(ctx);
            return null;
        },
        else => return e,
    };
    switch (opened) {
        .refused => |why| {
            try ctx.err.writeAll(why);
            return null;
        },
        .unsupported => |errno| {
            try lock_mod.printUnsupported(ctx, errno);
            return null;
        },
        .ready => |r| {
            for (r.report.warnings.items) |w| try ctx.err.print("mox: warning: {s}\n", .{w});
            for (r.report.quarantined.items) |q| try ctx.err.print("mox: warning: a journal that could not be recovered was moved to {s}\n", .{q});
            if (o.writes and r.draft.exhausted) {
                try ctx.err.print("mox: the state at {s} has no readable generation; run `mox doctor --fix`\n", .{context.paths.state_dir});
                return null;
            }
            try seedTombstones(ctx, r.draft);
            return .{ .draft = r.draft, .report = r.report };
        },
    }
}

/// Note in `st` what an earlier version's `mox remove` left of the links it
/// released, from the tombstones of the repo's attributes and the private
/// layer's (`Draft.seedTombstones`); left for a later run when either
/// cannot be read.
fn seedTombstones(ctx: *app.Ctx, st: *state.Draft) !void {
    if (st.gen.tombstones_seeded) return;
    const context = ctx.context.?;
    var released: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ context.paths.repo_dir, context.paths.private_dir }) |dir| {
        const attrs = mox.source.attributes.load(ctx.alloc, ctx.io, dir) catch |e| switch (e) {
            error.OutOfMemory => return e,
            else => return,
        };
        var it = attrs.map.iterator();
        while (it.next()) |kv| if (kv.value_ptr.released)
            try released.append(ctx.alloc, try mox.source.path.joinKeyOnto(ctx.alloc, context.paths.home, kv.key_ptr.*));
    }
    try st.seedTombstones(released.items);
}

/// Say why a step that waits for the readers could not take their lock, as
/// a reader is told.
pub fn printReadersFailure(ctx: *app.Ctx) !void {
    switch ((try state.exclusiveFailure(ctx.alloc)).?) {
        .refused => |why| try ctx.err.writeAll(why),
        .unsupported => |errno| try lock_mod.printUnsupported(ctx, errno),
        else => unreachable,
    }
}

/// What a command says, once, before it waits for the readers of the state.
pub fn waitFor(ctx: *app.Ctx) state.lock.Wait {
    return .{ .ctx = ctx, .notice = waitNotice };
}

fn waitNotice(p: *anyopaque, path: []const u8) void {
    const ctx: *app.Ctx = @ptrCast(@alignCast(p));
    ctx.err.print("mox: waiting for a running mox command that reads the state to finish (it holds {s})\n", .{path}) catch {};
    ctx.err.flush() catch {};
}

/// Commit what `st` holds: false, after saying so, when `current` moved
/// underneath it and nothing was committed.
pub fn commit(ctx: *app.Ctx, st: *state.Draft, opts: state.recovery.CommitOptions) !bool {
    const committed = state.recovery.commit(st, opts) catch |e| switch (e) {
        error.StateChanged => {
            try ctx.err.print("mox: the state changed while this run held its lock; what it recorded was moved to {s} and is not current\n", .{st.quarantineDir()});
            return false;
        },
        else => return e,
    };
    if (committed != null) {
        if (st.cleanup_warning) |w| try ctx.err.print("mox: warning: {s}\n", .{w});
        const home = if (ctx.context) |c| c.paths.home else "";
        for (st.dropped.items) |x| try printDropped(ctx.out, display.of(x.live, home), x, home, false);
        st.dropped.clearRetainingCapacity();
    }
    return true;
}

/// The line naming what a snapshot left out of a file mox wrote a secret
/// into, or of a link it keeps no target of, a path its reason names
/// written `~` under `home`.
pub fn printDropped(out: *std.Io.Writer, shown: anytype, x: state.draft.Dropped, home: []const u8, would: bool) !void {
    if (x.link) |why| return mox.apply.snapshot.writeLinkNote(out, shown, why, home, would);
    try out.print("  {f}: {s} in the snapshot, since each may hold a secret mox wrote:", .{ shown, if (would) "would not keep" else "not kept" });
    if (x.lines > 0) try out.print(" {d} line(s)", .{x.lines});
    if (x.lines > 0 and x.slots > 0) try out.writeAll(" and");
    if (x.slots > 0) try out.print(" the value in {d} secret slot(s)", .{x.slots});
    try out.writeAll(if (x.lines > 0) "; rollback cannot restore this file\n" else switch (x.fill) {
        .yes => "; rollback fills them from the file it replaces\n",
        .no => "; rollback cannot fill them, since the file left here does not hold the same secret lines\n",
        .gone => "; rollback cannot fill them, since no file is left here to fill them from\n",
        .link => "; rollback cannot fill them, since a symlink, not a file, is left here\n",
        .unrecorded => "; rollback cannot fill them, since mox keeps no outline of the file left here\n",
        .unknown => "; rollback fills them only from a file mox last wrote that holds the same secret lines\n",
    });
}

/// Commit what `st` holds once the command's body has given `rc`, its exit
/// code, or failed: a commit refused because `current` moved exits 2.
pub fn finish(ctx: *app.Ctx, st: *state.Draft, opts: state.recovery.CommitOptions, rc: anyerror!u8) anyerror!u8 {
    const code = rc catch |e| {
        _ = commit(ctx, st, opts) catch false;
        if (e == error.ReadersLockFailed) {
            try printReadersFailure(ctx);
            return 2;
        }
        return e;
    };
    if (!try commit(ctx, st, opts)) return 2;
    return code;
}
