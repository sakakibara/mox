//! What each machine was seen holding, of the packages declared for it.
//!
//! A package the user uninstalled on purpose and one this machine never had
//! both read as not installed. The record tells them apart: per backend and
//! per machine, the ids mox has seen installed while they were desired. A
//! desired id that is in the record, not installed, and not on the machine
//! in any form was had here and lost, and apply does not install it again.
//!
//! The record is machine-local state, in `<state>/seen/<backend>-<owner>.txt`:
//!
//!     mox-seen 1
//!     <id>
//!     <id>
//!
//! The owner names the machine, so machines sharing a state directory (an
//! NFS home, a toolbox sharing `$HOME`) each keep their own record and never
//! write over one another's. Two environments sharing one machine identity
//! share a record too.

const std = @import("std");
const builtin = @import("builtin");

const apply_write = @import("../apply/write.zig");
const backend = @import("backend.zig");
const exec = @import("exec.zig");
const report = @import("report.zig");

const Io = std.Io;
const EnvironMap = std.process.Environ.Map;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// The directory under the state directory the records live in.
pub const dir_name = "seen";

/// The first line of every record this mox writes and reads.
pub const header = "mox-seen 1";

/// How many hex digits of the identity's hash name the machine.
pub const owner_len = 16;

/// The most a record may be; past it the file is not one mox wrote.
const max_record_bytes: usize = 4 << 20;

/// This machine's identity, as the OS keeps it.
pub const Identity = union(enum) {
    /// The identity; empty where the OS has none, which is as stable as
    /// one, so a container without a machine-id keeps its record.
    known: []const u8,
    /// The identity source could not be used. No record is in effect and
    /// none is written, since an owner guessed here could name another
    /// machine's record.
    failed: Failed,

    pub const Failed = struct {
        /// The cause alone, as `identityWhy` puts it in parentheses.
        why: []const u8,
        /// What to do for it to succeed, as a clause.
        fix: []const u8,
    };
};

/// The owner a record of `identity` is filed under: the first `owner_len`
/// lowercase hex digits of its sha256.
pub fn ownerOf(identity: []const u8) [owner_len]u8 {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(identity, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return hex[0..owner_len].*;
}

/// This machine's identity, read from the source of the OS mox runs on.
/// `runner` runs the macOS and Windows queries; `env` supplies `SystemRoot`
/// on Windows. An OS with no identity source has the empty identity.
pub fn readIdentity(arena: std.mem.Allocator, io: Io, runner: exec.Runner, env: ?*const EnvironMap) !Identity {
    return switch (builtin.os.tag) {
        .linux => linuxIdentity(arena, io, &linux_identity_paths),
        .macos => macIdentity(arena, runner),
        .windows => windowsIdentity(arena, runner, env),
        else => .{ .known = "" },
    };
}

/// Where Linux keeps the machine id, in the order they are tried: systemd's,
/// then the D-Bus copy a system without systemd may keep.
pub const linux_identity_paths = [_][]const u8{ "/etc/machine-id", "/var/lib/dbus/machine-id" };

/// The first of `paths` that holds an id. A file that is absent, empty, or
/// holds `uninitialized` (systemd's first-boot placeholder, under which it
/// uses a transient id) holds none; when no file does, the identity is
/// empty. A file that exists but cannot be read is a failed read.
pub fn linuxIdentity(arena: std.mem.Allocator, io: Io, paths: []const []const u8) !Identity {
    for (paths) |p| {
        const bytes = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(4096)) catch |e| switch (e) {
            error.FileNotFound => continue,
            error.OutOfMemory => return e,
            else => return .{
                .failed = .{
                    .why = try std.fmt.allocPrint(arena, "{s}: {s}", .{ p, @errorName(e) }),
                    .fix = switch (readFailure(io, p, e)) {
                        .not_a_file => try std.fmt.allocPrint(arena, "make {s} a readable file", .{p}),
                        .denied => try std.fmt.allocPrint(arena, "make {s} readable", .{p}),
                        .denied_dir => try std.fmt.allocPrint(arena, "make {s} and its directory readable", .{p}),
                        .other => "fix the cause and run again",
                    },
                },
            },
        };
        const id = std.mem.trim(u8, bytes, " \t\r\n");
        if (id.len == 0 or std.mem.eql(u8, id, "uninitialized")) continue;
        return .{ .known = id };
    }
    return .{ .known = "" };
}

/// By absolute path, so launchd's minimal PATH does not matter.
pub const ioreg_argv = [_][]const u8{ "/usr/sbin/ioreg", "-rd1", "-c", "IOPlatformExpertDevice" };
const ioreg_fix = "make /usr/sbin/ioreg runnable";

/// `IOPlatformUUID` as ioreg reports it. Every Mac has one, so an answer
/// without it is a failed read, not a machine without an identity.
pub fn macIdentity(arena: std.mem.Allocator, runner: exec.Runner) !Identity {
    const res = switch (try query(arena, runner, &ioreg_argv)) {
        .out => |out| out,
        .failed => |why| return .{ .failed = .{ .why = why, .fix = ioreg_fix } },
    };
    var it = std.mem.splitScalar(u8, res, '\n');
    while (it.next()) |line| {
        const key = std.mem.indexOf(u8, line, "\"IOPlatformUUID\"") orelse continue;
        const rest = line[key + "\"IOPlatformUUID\"".len ..];
        const eq = std.mem.indexOfScalar(u8, rest, '=') orelse continue;
        const value = std.mem.trim(u8, rest[eq + 1 ..], " \t\r");
        if (value.len < 3 or value[0] != '"' or value[value.len - 1] != '"') continue;
        return .{ .known = value[1 .. value.len - 1] };
    }
    return .{ .failed = .{ .why = try std.fmt.allocPrint(arena, "{s} reported no IOPlatformUUID", .{ioreg_argv[0]}), .fix = ioreg_fix } };
}

/// `MachineGuid` as reg.exe reports it, reg.exe named under `SystemRoot`
/// rather than found on PATH. Every Windows install has one, so an answer
/// without it, or no `SystemRoot` to find reg.exe under, is a failed read.
pub fn windowsIdentity(arena: std.mem.Allocator, runner: exec.Runner, env: ?*const EnvironMap) !Identity {
    const root = blk: {
        const m = env orelse break :blk "";
        break :blk std.mem.trim(u8, m.get("SystemRoot") orelse "", " \t\r\n");
    };
    if (root.len == 0) return .{ .failed = .{ .why = "SystemRoot is not set", .fix = "set SystemRoot" } };
    const reg = try std.fmt.allocPrint(arena, "{s}\\System32\\reg.exe", .{std.mem.trimEnd(u8, root, "\\")});
    const argv = [_][]const u8{ reg, "query", "HKLM\\SOFTWARE\\Microsoft\\Cryptography", "/v", "MachineGuid" };
    const fix = try std.fmt.allocPrint(arena, "make {s} able to read MachineGuid", .{reg});
    const res = switch (try query(arena, runner, &argv)) {
        .out => |out| out,
        .failed => |why| return .{ .failed = .{ .why = why, .fix = fix } },
    };
    var it = std.mem.splitScalar(u8, res, '\n');
    while (it.next()) |line| {
        var words = std.mem.tokenizeAny(u8, line, " \t\r");
        const name = words.next() orelse continue;
        if (!std.ascii.eqlIgnoreCase(name, "MachineGuid")) continue;
        const kind = words.next() orelse continue;
        if (!std.mem.eql(u8, kind, "REG_SZ")) continue;
        const value = words.next() orelse continue;
        return .{ .known = value };
    }
    return .{ .failed = .{ .why = try std.fmt.allocPrint(arena, "{s} reported no MachineGuid", .{reg}), .fix = fix } };
}

const Query = union(enum) {
    out: []const u8,
    failed: []const u8,
};

/// The stdout of `argv`, or why there is none: it could not be spawned, it
/// ran past its bound, or it exited nonzero.
fn query(arena: std.mem.Allocator, runner: exec.Runner, argv: []const []const u8) !Query {
    const res = runner.run(arena, argv) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return .{ .failed = try std.fmt.allocPrint(arena, "{s} could not be run: {s}", .{ argv[0], exec.errorText(e) }) };
    };
    if (res.timed_out) return .{ .failed = try std.fmt.allocPrint(arena, "{s} {s}", .{ argv[0], exec.errorText(error.TimedOut) }) };
    if (!res.ok) return .{ .failed = try std.fmt.allocPrint(arena, "{s} exited {d}", .{ argv[0], res.code }) };
    return .{ .out = res.stdout };
}

/// What a record says.
pub const Read = union(enum) {
    /// No record: this machine has not been seen holding anything through
    /// the backend, or held nothing when it was last written.
    absent,
    /// The ids recorded, in the order the file holds them.
    ids: []const []const u8,
    /// A record mox cannot read: why. A write replaces it.
    unusable: []const u8,
    /// A record under a later format's header (`mox-seen <N>`, N above 1):
    /// the header line. It is neither read nor written, so a newer mox's
    /// data is never lost.
    newer: []const u8,
};

/// The path of the record of `backend_name` for `owner` under `state_dir`.
pub fn path(arena: std.mem.Allocator, state_dir: []const u8, backend_name: []const u8, owner: []const u8) ![]const u8 {
    const file = try std.fmt.allocPrint(arena, "{s}-{s}.txt", .{ backend_name, owner });
    return std.fs.path.join(arena, &.{ state_dir, dir_name, file });
}

/// The record of `backend_name` for `owner`. An error is a record that is
/// there but could not be read at all; `load` blocks that backend rather
/// than treating it as absent, which would forget every uninstall it holds.
pub fn read(arena: std.mem.Allocator, io: Io, state_dir: []const u8, backend_name: []const u8, owner: []const u8) !Read {
    const p = try path(arena, state_dir, backend_name, owner);
    const bytes = Io.Dir.cwd().readFileAlloc(io, p, arena, .limited(max_record_bytes)) catch |e| switch (e) {
        error.FileNotFound => return .absent,
        error.StreamTooLong => return .{ .unusable = "it is larger than any record mox writes" },
        else => return e,
    };
    return parse(arena, bytes);
}

/// The record held in `bytes`: the header line, then one id per line,
/// each newline-terminated, distinct, and of an id's shape.
fn parse(arena: std.mem.Allocator, bytes: []const u8) !Read {
    if (bytes.len == 0) return .{ .unusable = "it is empty" };
    const first = bytes[0 .. std.mem.indexOfScalar(u8, bytes, '\n') orelse bytes.len];
    if (!std.mem.eql(u8, first, header)) {
        if (laterHeader(first)) return .{ .newer = first };
        return .{ .unusable = "its first line is not a record header" };
    }
    if (bytes[bytes.len - 1] != '\n') return .{ .unusable = "its last line is not newline-terminated" };

    if (first.len + 1 == bytes.len) return .{ .ids = &.{} };

    var out: std.ArrayList([]const u8) = .empty;
    var distinct: std.StringHashMapUnmanaged(void) = .empty;
    var it = std.mem.splitScalar(u8, bytes[first.len + 1 .. bytes.len - 1], '\n');
    var line_no: usize = 1;
    while (it.next()) |id| {
        line_no += 1;
        if (!backend.idShapeOk(id)) return .{ .unusable = try std.fmt.allocPrint(arena, "line {d} is not a package id", .{line_no}) };
        if ((try distinct.fetchPut(arena, id, {})) != null) return .{ .unusable = try std.fmt.allocPrint(arena, "line {d} repeats {s}", .{ line_no, id }) };
        try out.append(arena, id);
    }
    return .{ .ids = try out.toOwnedSlice(arena) };
}

/// Whether `line` is `mox-seen <N>` with N an integer above 1: a later
/// format's header, as opposed to a line no mox writes.
fn laterHeader(line: []const u8) bool {
    const prefix = "mox-seen ";
    if (!std.mem.startsWith(u8, line, prefix)) return false;
    const n = line[prefix.len..];
    if (n.len == 0) return false;
    for (n) |c| if (!std.ascii.isDigit(c)) return false;
    const v = std.fmt.parseInt(u64, n, 10) catch return true;
    return v > 1;
}

pub const Error = error{
    /// The record there was written by a newer mox, and is left as it is.
    NewerRecord,
    /// An id that a record could not hold and read back.
    InvalidId,
};

/// Make the record of `backend_name` for `owner` hold exactly `ids`, sorted
/// and without repeats. An empty set removes the record. Atomic: a record
/// that vanished mid-write would forget every uninstall it held. A record a
/// newer mox wrote is never written over.
pub fn replace(arena: std.mem.Allocator, io: Io, state_dir: []const u8, backend_name: []const u8, owner: []const u8, ids: []const []const u8) !void {
    switch (try read(arena, io, state_dir, backend_name, owner)) {
        .newer => return Error.NewerRecord,
        .absent, .ids, .unusable => {},
    }
    const p = try path(arena, state_dir, backend_name, owner);

    const sorted = try arena.dupe([]const u8, ids);
    std.mem.sort([]const u8, sorted, {}, lessThan);
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, header ++ "\n");
    var prev: ?[]const u8 = null;
    for (sorted) |id| {
        if (!backend.idShapeOk(id)) return Error.InvalidId;
        if (prev) |q| if (std.mem.eql(u8, q, id)) continue;
        prev = id;
        try buf.appendSlice(arena, id);
        try buf.append(arena, '\n');
    }

    if (prev == null) {
        Io.Dir.cwd().deleteFile(io, p) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return e,
        };
        return;
    }
    try apply_write.writeAtomic(io, p, buf.items, 0o644);
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// This machine's owner, read at most once a run and only when first asked:
/// a run with no record on disk and nothing to write never asks the OS.
pub const Machine = struct {
    arena: std.mem.Allocator,
    io: Io,
    runner: exec.Runner,
    env: ?*const EnvironMap,
    /// The identity to use instead of reading the OS's: a test's.
    fixed: ?Identity = null,
    got: ?Identity = null,
    noted: bool = false,

    /// The owner records are filed under, or null when the identity could
    /// not be read.
    pub fn owner(self: *Machine) !?[owner_len]u8 {
        if (self.got == null) self.got = self.fixed orelse try readIdentity(self.arena, self.io, self.runner, self.env);
        return switch (self.got.?) {
            .known => |id| ownerOf(id),
            .failed => null,
        };
    }

    /// What to say about a failed identity read, the first time only.
    pub fn failureNote(self: *Machine) !?[]const u8 {
        const got = self.got orelse return null;
        if (got != .failed or self.noted) return null;
        self.noted = true;
        return try identityWhy(self.arena, got.failed, null);
    }
};

/// What to say of an identity read that failed: why, what it stops, and the
/// fix. With `state_dir`, it stops telling which record under it is this
/// machine's; without, it stops every record for the run.
pub fn identityWhy(arena: std.mem.Allocator, failed: Identity.Failed, state_dir: ?[]const u8) ![]const u8 {
    const stops = if (state_dir) |d|
        try std.fmt.allocPrint(arena, "which record under {s} is its own cannot be told", .{try std.fs.path.join(arena, &.{ d, dir_name })})
    else
        "no record of the packages it held is used or written";
    return std.fmt.allocPrint(arena, "this machine's identity could not be read ({s}), so {s}; {s}", .{ failed.why, stops, failed.fix });
}

/// The records a run puts in effect, and which it may write back.
pub const Loaded = struct {
    /// For `report.fromManifest`: the records in effect, and the backends
    /// whose record is there but cannot be used.
    seen: report.Seen = .none,
    /// One per backend that answers `present`.
    backends: []const State = &.{},

    pub const State = struct {
        backend: []const u8,
        /// The identity was read, or did not need to be, and the record is
        /// neither blocked, a newer mox's, nor unreadable.
        writable: bool,
        /// A record file is there for this machine.
        exists: bool = false,
    };

    pub fn stateOf(self: Loaded, name: []const u8) ?State {
        for (self.backends) |s| if (std.mem.eql(u8, s.backend, name)) return s;
        return null;
    }
};

/// Read the record of every backend in `backends` that answers `present`,
/// and put in effect each that holds ids and is not in `exclude` (the
/// backends whose installer this run ran, whose record starts afresh). The
/// identity is read only when the records directory holds a file for one of
/// them: with none there, every record is absent whoever the machine is.
///
/// A record that is there but cannot be used blocks its backend: a record
/// written by a newer mox, one that could not be read, one that is
/// unusable, or, when the identity could not be read, any file for that
/// backend at all. Falling back to no record would install again every
/// package it says this machine lost, so the report calls that backend
/// broken for the run instead, saying why and what fixes it, unless no row
/// declares it. A backend in `exclude` is never blocked.
pub fn load(
    arena: std.mem.Allocator,
    io: Io,
    state_dir: []const u8,
    machine: *Machine,
    backends: []const backend.Backend,
    exclude: []const []const u8,
) !Loaded {
    var states: std.ArrayList(Loaded.State) = .empty;
    var records: std.ArrayList(report.Seen.Record) = .empty;
    var blocked: std.ArrayList(report.Seen.Blocked) = .empty;

    const filed = try recordsFiled(arena, io, state_dir, backends);
    var any = false;
    for (filed) |f| any = any or f;
    const owner: ?[owner_len]u8 = if (any) try machine.owner() else null;

    for (backends, filed) |b, has_file| {
        if (!b.canTellPresent()) continue;
        const excluded = contains(exclude, b.name);
        if (!has_file) {
            try states.append(arena, .{ .backend = b.name, .writable = !any or owner != null });
            continue;
        }
        const o = owner orelse {
            try states.append(arena, .{ .backend = b.name, .writable = false });
            if (!excluded) try blocked.append(arena, .{ .backend = b.name, .why = try identityWhy(arena, machine.got.?.failed, state_dir) });
            continue;
        };
        const p = try path(arena, state_dir, b.name, &o);
        const got = read(arena, io, state_dir, b.name, &o) catch |e| {
            if (e == error.OutOfMemory) return e;
            try states.append(arena, .{ .backend = b.name, .writable = false, .exists = true });
            if (!excluded) try blocked.append(arena, .{ .backend = b.name, .why = try unreadableWhy(arena, io, p, e) });
            continue;
        };
        switch (got) {
            .absent => try states.append(arena, .{ .backend = b.name, .writable = true }),
            .ids => |ids| {
                try states.append(arena, .{ .backend = b.name, .writable = true, .exists = true });
                if (!excluded) try records.append(arena, .{ .backend = b.name, .ids = ids });
            },
            .unusable => |why| {
                try states.append(arena, .{ .backend = b.name, .writable = excluded, .exists = true });
                if (!excluded) try blocked.append(arena, .{ .backend = b.name, .why = try unusableWhy(arena, p, why) });
            },
            .newer => {
                try states.append(arena, .{ .backend = b.name, .writable = false, .exists = true });
                if (!excluded) try blocked.append(arena, .{ .backend = b.name, .why = try newerWhy(arena, p) });
            },
        }
    }
    return .{
        .seen = .{ .records = try records.toOwnedSlice(arena), .blocked = try blocked.toOwnedSlice(arena) },
        .backends = try states.toOwnedSlice(arena),
    };
}

/// Why the record at `p`, written by a newer mox, cannot be used, and the
/// fix.
pub fn newerWhy(arena: std.mem.Allocator, p: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} was written by a newer mox; upgrade mox", .{p});
}

/// Why the record at `p`, whose read failed with `e`, cannot be used, and
/// the fix, chosen as `readFailure` classes it: something other than a
/// regular file is fixed by removing it, a denied read by permissions, and
/// anything else by fixing its cause.
pub fn unreadableWhy(arena: std.mem.Allocator, io: Io, p: []const u8, e: anyerror) ![]const u8 {
    return switch (readFailure(io, p, e)) {
        .not_a_file => std.fmt.allocPrint(arena, "{s} is not a file; remove it, " ++ removal_consequence, .{p}),
        .denied => std.fmt.allocPrint(arena, "{s} could not be read ({s}); make it readable", .{ p, @errorName(e) }),
        .denied_dir => std.fmt.allocPrint(arena, "{s} could not be read ({s}); make it and the directory holding it readable", .{ p, @errorName(e) }),
        .other => std.fmt.allocPrint(arena, "{s} could not be read ({s}); fix the cause and run again", .{ p, @errorName(e) }),
    };
}

/// What follows removing a record, for every message that advises it.
const removal_consequence = "after which the next apply installs every declared package this machine lacks, including ones it had lost";

const ReadFailure = enum {
    /// Something other than a regular file is at the path.
    not_a_file,
    /// A regular file whose read was denied.
    denied,
    /// A denied read that a stat could not get past either, as when the
    /// directory holding the file denies search.
    denied_dir,
    other,
};

/// What a read of `p` that failed with `e`, neither `FileNotFound` nor
/// `OutOfMemory`, says of it, judged with what a stat finds there.
fn readFailure(io: Io, p: []const u8, e: anyerror) ReadFailure {
    const denied = e == error.AccessDenied or e == error.PermissionDenied;
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch {
        if (e == error.IsDir) return .not_a_file;
        return if (denied) .denied_dir else .other;
    };
    if (st.kind != .file) return .not_a_file;
    return if (denied) .denied else .other;
}

/// Why the record at `p` could not be updated: its write failed with `e`.
pub fn unwritableWhy(arena: std.mem.Allocator, p: []const u8, e: anyerror) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} could not be written ({s})", .{ p, @errorName(e) });
}

/// Why the record at `p`, which `read` called unusable for `why`, cannot be
/// used, and the fix.
pub fn unusableWhy(arena: std.mem.Allocator, p: []const u8, why: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} is not a record mox can read ({s}); repair it, or remove it, " ++ removal_consequence, .{ p, why });
}

/// Per backend in `backends`, whether the records directory holds a file
/// named for it, for any owner; always false for one that cannot answer
/// `present`. A directory that cannot be listed is taken to hold one for
/// each, so each record's own read says what is wrong.
fn recordsFiled(arena: std.mem.Allocator, io: Io, state_dir: []const u8, backends: []const backend.Backend) ![]const bool {
    const out = try arena.alloc(bool, backends.len);
    @memset(out, false);
    const dir_path = try std.fs.path.join(arena, &.{ state_dir, dir_name });
    var dir = Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return out,
        else => return everyTeller(out, backends),
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch return everyTeller(out, backends)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".txt")) continue;
        for (backends, out) |b, *f| {
            if (!b.canTellPresent()) continue;
            if (entry.name.len == b.name.len + 1 + owner_len + ".txt".len and
                std.mem.startsWith(u8, entry.name, b.name) and entry.name[b.name.len] == '-') f.* = true;
        }
    }
    return out;
}

fn everyTeller(out: []bool, backends: []const backend.Backend) []const bool {
    for (backends, out) |b, *f| f.* = b.canTellPresent();
    return out;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// What a backend's record holds after a run: what it held and some row
/// still declares, under any gate, plus what is desired here and verified
/// installed. `held` is the record that was in effect, empty when none was.
pub fn next(
    arena: std.mem.Allocator,
    held: []const []const u8,
    declared: []const []const u8,
    desired: []const []const u8,
    installed: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (held) |id| if (contains(declared, id)) try out.append(arena, id);
    for (desired) |id| if (contains(installed, id) and !contains(out.items, id)) try out.append(arena, id);
    return out.toOwnedSlice(arena);
}

const testing = std.testing;

fn tmpState(a: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    return std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", a), "state" });
}

test "ownerOf: the first 16 lowercase hex digits of the identity's sha256, the empty identity included" {
    try testing.expectEqualStrings("e3b0c44298fc1c14", &ownerOf(""));
    try testing.expectEqualStrings("2c26b46b68ffc68f", &ownerOf("foo"));
}

test "replace then read: ids round-trip, sorted and without repeats, under the header" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");

    try testing.expect(try read(a, io, state, "brew", &owner) == .absent);
    try replace(a, io, state, "brew", &owner, &.{ "ripgrep", "fd", "ripgrep", "homebrew/cask/firefox" });
    const got = try read(a, io, state, "brew", &owner);
    try testing.expectEqual(@as(usize, 3), got.ids.len);
    try testing.expectEqualStrings("fd", got.ids[0]);
    try testing.expectEqualStrings("homebrew/cask/firefox", got.ids[1]);
    try testing.expectEqualStrings("ripgrep", got.ids[2]);

    const p = try path(a, state, "brew", &owner);
    try testing.expect(std.mem.endsWith(u8, p, try std.fmt.allocPrint(a, "seen{c}brew-{s}.txt", .{ std.fs.path.sep, &owner })));
    const text = try Io.Dir.cwd().readFileAlloc(io, p, a, .limited(4096));
    try testing.expectEqualStrings("mox-seen 1\nfd\nhomebrew/cask/firefox\nripgrep\n", text);
}

test "read: another owner's record is another file, absent to this one; another backend's likewise" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const mine = ownerOf("machine-a");
    const theirs = ownerOf("machine-b");

    try replace(a, io, state, "brew", &theirs, &.{"ripgrep"});
    try testing.expect(!std.mem.eql(u8, try path(a, state, "brew", &mine), try path(a, state, "brew", &theirs)));
    try testing.expect(try read(a, io, state, "brew", &mine) == .absent);
    try testing.expect(try read(a, io, state, "apt", &theirs) == .absent);

    try replace(a, io, state, "brew", &mine, &.{"fd"});
    try testing.expectEqualStrings("ripgrep", (try read(a, io, state, "brew", &theirs)).ids[0]);
    try testing.expectEqualStrings("fd", (try read(a, io, state, "brew", &mine)).ids[0]);
}

test "replace: an empty set removes the record, and is no error when there is none" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");

    try replace(a, io, state, "apt", &owner, &.{});
    try replace(a, io, state, "apt", &owner, &.{"ripgrep"});
    try replace(a, io, state, "apt", &owner, &.{});
    try testing.expect(try read(a, io, state, "apt", &owner) == .absent);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, try path(a, state, "apt", &owner), .{}));
}

test "read and replace: a record under a later format's header is a newer mox's, never read and never written over" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");
    const p = try path(a, state, "brew", &owner);
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(p).?);

    for ([_][]const u8{ "mox-seen 2\nripgrep\n", "mox-seen 2", "mox-seen 10\nfd\n", "mox-seen 99999999999999999999999\n" }) |text| {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = text });
        const got = try read(a, io, state, "brew", &owner);
        try testing.expectEqualStrings(text[0 .. std.mem.indexOfScalar(u8, text, '\n') orelse text.len], got.newer);
        try testing.expectError(Error.NewerRecord, replace(a, io, state, "brew", &owner, &.{"fd"}));
        try testing.expectError(Error.NewerRecord, replace(a, io, state, "brew", &owner, &.{}));
        try testing.expectEqualStrings(text, try Io.Dir.cwd().readFileAlloc(io, p, a, .limited(4096)));
    }
}

test "read: a broken record, its first line included, is unusable, saying why, and the next replace writes over it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");
    const p = try path(a, state, "pacman", &owner);
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(p).?);

    const cases = [_]struct { text: []const u8, why: []const u8 }{
        .{ .text = "", .why = "it is empty" },
        .{ .text = "mox-seen 1\r\nfd\r\n", .why = "its first line is not a record header" },
        .{ .text = "mox-seen 1 \nfd\n", .why = "its first line is not a record header" },
        .{ .text = "mox-seen 0\nfd\n", .why = "its first line is not a record header" },
        .{ .text = "mox-seen +2\nfd\n", .why = "its first line is not a record header" },
        .{ .text = "mox-seen \nfd\n", .why = "its first line is not a record header" },
        .{ .text = "my notes\nfd\n", .why = "its first line is not a record header" },
        .{ .text = "\n", .why = "its first line is not a record header" },
        .{ .text = "mox-seen 1\nfd", .why = "its last line is not newline-terminated" },
        .{ .text = "mox-seen 1\nfd\n\nripgrep\n", .why = "line 3 is not a package id" },
        .{ .text = "mox-seen 1\nmy notes\n", .why = "line 2 is not a package id" },
        .{ .text = "mox-seen 1\nfd\r\n", .why = "line 2 is not a package id" },
        .{ .text = "mox-seen 1\nfd\nbat\nfd\n", .why = "line 4 repeats fd" },
    };
    for (cases) |c| {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = c.text });
        try testing.expectEqualStrings(c.why, (try read(a, io, state, "pacman", &owner)).unusable);
    }
    try replace(a, io, state, "pacman", &owner, &.{"bat"});
    try testing.expectEqualStrings("bat", (try read(a, io, state, "pacman", &owner)).ids[0]);
}

test "read: a header with no ids after it reads as an empty set" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");
    const p = try path(a, state, "dnf", &owner);
    try Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(p).?);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = p, .data = "mox-seen 1\n" });
    try testing.expectEqual(@as(usize, 0), (try read(a, io, state, "dnf", &owner)).ids.len);
}

test "replace: an id a record could not read back is refused, and nothing is written" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");
    try testing.expectError(Error.InvalidId, replace(a, io, state, "apt", &owner, &.{ "fd", "two words" }));
    try testing.expect(try read(a, io, state, "apt", &owner) == .absent);
}

test "linuxIdentity: the first file holding an id; absent, empty and uninitialized files hold none, and none at all is the empty identity" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const etc = try std.fs.path.join(a, &.{ root, "machine-id" });
    const dbus = try std.fs.path.join(a, &.{ root, "dbus-machine-id" });
    const paths = [_][]const u8{ etc, dbus };

    try testing.expectEqualStrings("", (try linuxIdentity(a, io, &paths)).known);
    try tmp.dir.writeFile(io, .{ .sub_path = "dbus-machine-id", .data = "d0d0d0\n" });
    try testing.expectEqualStrings("d0d0d0", (try linuxIdentity(a, io, &paths)).known);
    for ([_][]const u8{ "", "\n", "uninitialized\n" }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "machine-id", .data = text });
        try testing.expectEqualStrings("d0d0d0", (try linuxIdentity(a, io, &paths)).known);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "machine-id", .data = "e7e7e7\n" });
    try testing.expectEqualStrings("e7e7e7", (try linuxIdentity(a, io, &paths)).known);
    try tmp.dir.deleteFile(io, "dbus-machine-id");
    try tmp.dir.writeFile(io, .{ .sub_path = "machine-id", .data = "uninitialized\n" });
    try testing.expectEqualStrings("", (try linuxIdentity(a, io, &paths)).known);
}

test "linuxIdentity: a machine-id that is there but cannot be read is a failed read, not the empty identity" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "machine-id");
    const etc = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "machine-id" });
    const got = try linuxIdentity(a, io, &.{etc});
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}: IsDir", .{etc}), got.failed.why);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "make {s} a readable file", .{etc}), got.failed.fix);
}

test "linuxIdentity: a machine-id read denied by its permissions says to make it readable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "machine-id", .data = "e7e7e7\n" });
    const etc = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "machine-id" });
    const etc_z = try a.dupeSentinel(u8, etc, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(etc_z, 0o000));
    defer _ = std.c.chmod(etc_z, 0o600);
    const got = try linuxIdentity(a, io, &.{etc});
    // Root reads it regardless.
    if (got == .known) return error.SkipZigTest;
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}: AccessDenied", .{etc}), got.failed.why);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "make {s} readable", .{etc}), got.failed.fix);
}

test "linuxIdentity: a machine-id behind a directory that denies search says to make it and its directory readable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "etc");
    try tmp.dir.writeFile(io, .{ .sub_path = "etc/machine-id", .data = "e7e7e7\n" });
    const dir = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "etc" });
    const etc = try std.fs.path.join(a, &.{ dir, "machine-id" });
    const dir_z = try a.dupeSentinel(u8, dir, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(dir_z, 0o000));
    defer _ = std.c.chmod(dir_z, 0o700);
    const got = try linuxIdentity(a, io, &.{etc});
    // Root reads it regardless.
    if (got == .known) return error.SkipZigTest;
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}: AccessDenied", .{etc}), got.failed.why);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "make {s} and its directory readable", .{etc}), got.failed.fix);
}

const ioreg_line = "/usr/sbin/ioreg -rd1 -c IOPlatformExpertDevice";

test "macIdentity: IOPlatformUUID from ioreg, run by absolute path" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: exec.Fake = .{ .arena = a, .entries = &.{.{ .argv = ioreg_line, .stdout =
        \\+-o J316sAP  <class IOPlatformExpertDevice, id 0x100000213, registered, matched, active, busy 0 (0 ms), retain 39>
        \\  {
        \\    "IOPlatformSerialNumber" = "XYZ123"
        \\    "IOPlatformUUID" = "0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9"
        \\  }
        \\
    }} };
    try testing.expectEqualStrings("0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9", (try macIdentity(a, fake.runner())).known);
}

test "macIdentity: a spawn failure, a timeout, a nonzero exit or an answer without the UUID is a failed read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]exec.Fake.Entry{
        .{ .argv = ioreg_line, .fail = error.FileNotFound },
        .{ .argv = ioreg_line, .timed_out = true },
        .{ .argv = ioreg_line, .code = 1, .stdout = "    \"IOPlatformUUID\" = \"0A1B\"\n" },
        .{ .argv = ioreg_line, .stdout = "    \"IOPlatformSerialNumber\" = \"XYZ123\"\n" },
        .{ .argv = ioreg_line, .stdout = "" },
    };
    for (cases) |c| {
        var fake: exec.Fake = .{ .arena = a, .entries = &.{c} };
        const got = try macIdentity(a, fake.runner());
        try testing.expect(got == .failed);
        try testing.expect(std.mem.startsWith(u8, got.failed.why, "/usr/sbin/ioreg"));
        try testing.expectEqualStrings("make /usr/sbin/ioreg runnable", got.failed.fix);
    }
}

const reg_line = "C:\\Windows\\System32\\reg.exe query HKLM\\SOFTWARE\\Microsoft\\Cryptography /v MachineGuid";

fn windowsEnv(a: std.mem.Allocator, root: ?[]const u8) !EnvironMap {
    var m = EnvironMap.init(a);
    if (root) |r| try m.put("SystemRoot", r);
    return m;
}

test "windowsIdentity: MachineGuid from reg.exe under SystemRoot" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var fake: exec.Fake = .{ .arena = a, .entries = &.{.{ .argv = reg_line, .stdout = "\r\nHKEY_LOCAL_MACHINE\\SOFTWARE\\Microsoft\\Cryptography\r\n    MachineGuid    REG_SZ    6f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0\r\n\r\n" }} };
    for ([_][]const u8{ "C:\\Windows", "C:\\Windows\\" }) |root| {
        var env = try windowsEnv(a, root);
        try testing.expectEqualStrings("6f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0", (try windowsIdentity(a, fake.runner(), &env)).known);
    }
}

test "windowsIdentity: no SystemRoot, a spawn failure, a timeout, a nonzero exit or an answer without the value is a failed read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    {
        var fake: exec.Fake = .{ .arena = a, .entries = &.{} };
        var env = try windowsEnv(a, null);
        try testing.expectEqualStrings("set SystemRoot", (try windowsIdentity(a, fake.runner(), &env)).failed.fix);
        try testing.expect(try windowsIdentity(a, fake.runner(), null) == .failed);
        try testing.expectEqual(@as(usize, 0), fake.calls.items.len);
    }
    const cases = [_]exec.Fake.Entry{
        .{ .argv = reg_line, .fail = error.FileNotFound },
        .{ .argv = reg_line, .timed_out = true },
        .{ .argv = reg_line, .code = 1, .stdout = "    MachineGuid    REG_SZ    6f1e\r\n" },
        .{ .argv = reg_line, .stdout = "HKEY_LOCAL_MACHINE\\SOFTWARE\\Microsoft\\Cryptography\r\n" },
        .{ .argv = reg_line, .stdout = "    MachineGuid    REG_SZ\r\n" },
    };
    for (cases) |c| {
        var fake: exec.Fake = .{ .arena = a, .entries = &.{c} };
        var env = try windowsEnv(a, "C:\\Windows");
        const got = try windowsIdentity(a, fake.runner(), &env);
        try testing.expect(got == .failed);
        try testing.expect(std.mem.startsWith(u8, got.failed.why, "C:\\Windows\\System32\\reg.exe"));
        try testing.expectEqualStrings("make C:\\Windows\\System32\\reg.exe able to read MachineGuid", got.failed.fix);
    }
}

const test_backend = @import("test_backend.zig");

fn testMachine(a: std.mem.Allocator, identity: Identity) Machine {
    return .{ .arena = a, .io = testing.io, .runner = undefined, .env = null, .fixed = identity };
}

test "load: with no record on disk the identity is never read, and every backend that answers present is writable" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    var brew: test_backend.Fake = .{ .name = "brew" };
    var plug: test_backend.Fake = .{ .name = "plug", .tells_present = false };
    var machine = testMachine(a, .{ .failed = .{ .why = "unreadable", .fix = "make /etc/machine-id readable" } });

    const got = try load(a, testing.io, state, &machine, &.{ brew.backend(), plug.backend() }, &.{});
    try testing.expect(machine.got == null);
    try testing.expectEqual(@as(usize, 0), got.seen.blocked.len);
    try testing.expectEqual(@as(usize, 0), got.seen.records.len);
    try testing.expectEqual(@as(usize, 1), got.backends.len);
    try testing.expect(got.stateOf("brew").?.writable);
    try testing.expect(!got.stateOf("brew").?.exists);
    try testing.expect(got.stateOf("plug") == null);
}

test "load: this machine's record is in effect unless excluded, and another machine's file is not this one's" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    var brew: test_backend.Fake = .{ .name = "brew" };
    var apt: test_backend.Fake = .{ .name = "apt" };
    try replace(a, io, state, "brew", &ownerOf("machine-a"), &.{"ripgrep"});
    try replace(a, io, state, "apt", &ownerOf("machine-b"), &.{"fd"});

    var machine = testMachine(a, .{ .known = "machine-a" });
    const got = try load(a, io, state, &machine, &.{ brew.backend(), apt.backend() }, &.{});
    try testing.expectEqualStrings("ripgrep", got.seen.of("brew").?[0]);
    try testing.expect(got.seen.of("apt") == null);
    try testing.expect(got.stateOf("brew").?.exists);
    try testing.expect(!got.stateOf("apt").?.exists);
    try testing.expect(got.stateOf("apt").?.writable);

    var again = testMachine(a, .{ .known = "machine-a" });
    const excluded = try load(a, io, state, &again, &.{ brew.backend(), apt.backend() }, &.{"brew"});
    try testing.expect(excluded.seen.of("brew") == null);
    try testing.expect(excluded.stateOf("brew").?.writable);
}

test "load: a failed identity read blocks each backend with a record file, of any owner, and leaves one with none unwritable and unblocked" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    var brew: test_backend.Fake = .{ .name = "brew" };
    var apt: test_backend.Fake = .{ .name = "apt" };
    try replace(a, io, state, "brew", &ownerOf("machine-a"), &.{"ripgrep"});

    var machine = testMachine(a, .{ .failed = .{ .why = "ioreg exited 1", .fix = "make /usr/sbin/ioreg runnable" } });
    const got = try load(a, io, state, &machine, &.{ brew.backend(), apt.backend() }, &.{});
    try testing.expectEqual(@as(usize, 0), got.seen.records.len);
    try testing.expectEqual(@as(usize, 1), got.seen.blocked.len);
    const why = got.seen.blockedOf("brew").?;
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "this machine's identity could not be read (ioreg exited 1), so which record under {s} is its own cannot be told; make /usr/sbin/ioreg runnable", .{try std.fs.path.join(a, &.{ state, dir_name })}),
        why,
    );
    try testing.expect(got.seen.blockedOf("apt") == null);
    try testing.expect(!got.stateOf("brew").?.writable);
    try testing.expect(!got.stateOf("apt").?.writable);

    // A backend whose installer this run ran is never blocked.
    var again = testMachine(a, .{ .failed = .{ .why = "ioreg exited 1", .fix = "make /usr/sbin/ioreg runnable" } });
    const excluded = try load(a, io, state, &again, &.{ brew.backend(), apt.backend() }, &.{"brew"});
    try testing.expectEqual(@as(usize, 0), excluded.seen.blocked.len);
    try testing.expect(!excluded.stateOf("brew").?.writable);
}

test "load: an unusable, a newer and an unreadable record each block their backend, naming the path, the cause and the fix" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");
    var brew: test_backend.Fake = .{ .name = "brew" };
    var apt: test_backend.Fake = .{ .name = "apt" };
    var dnf: test_backend.Fake = .{ .name = "dnf" };
    const brew_path = try path(a, state, "brew", &owner);
    const apt_path = try path(a, state, "apt", &owner);
    const dnf_path = try path(a, state, "dnf", &owner);
    try Io.Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ state, dir_name }));
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = brew_path, .data = "mox-seen 1\nnot an id\n" });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = apt_path, .data = "mox-seen 2\nfd\n" });
    try Io.Dir.cwd().createDirPath(io, dnf_path);

    var machine = testMachine(a, .{ .known = "machine-a" });
    const got = try load(a, io, state, &machine, &.{ brew.backend(), apt.backend(), dnf.backend() }, &.{});
    try testing.expectEqual(@as(usize, 0), got.seen.records.len);
    try testing.expectEqual(@as(usize, 3), got.seen.blocked.len);
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s} is not a record mox can read (line 2 is not a package id); repair it, or remove it, after which the next apply installs every declared package this machine lacks, including ones it had lost", .{brew_path}),
        got.seen.blockedOf("brew").?,
    );
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s} was written by a newer mox; upgrade mox", .{apt_path}),
        got.seen.blockedOf("apt").?,
    );
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s} is not a file; remove it, after which the next apply installs every declared package this machine lacks, including ones it had lost", .{dnf_path}),
        got.seen.blockedOf("dnf").?,
    );
    for ([_][]const u8{ "brew", "apt", "dnf" }) |n| try testing.expect(!got.stateOf(n).?.writable);

    // With its installer run this run, an unusable record is written over
    // afresh; a newer or unreadable one is still never written.
    var again = testMachine(a, .{ .known = "machine-a" });
    const excluded = try load(a, io, state, &again, &.{ brew.backend(), apt.backend(), dnf.backend() }, &.{ "brew", "apt", "dnf" });
    try testing.expectEqual(@as(usize, 0), excluded.seen.blocked.len);
    try testing.expect(excluded.stateOf("brew").?.writable);
    try testing.expect(!excluded.stateOf("apt").?.writable);
    try testing.expect(!excluded.stateOf("dnf").?.writable);
}

test "load: a record read denied by its permissions says to make it readable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");
    var brew: test_backend.Fake = .{ .name = "brew" };
    try replace(a, io, state, "brew", &owner, &.{"ripgrep"});
    const brew_z = try a.dupeSentinel(u8, try path(a, state, "brew", &owner), 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(brew_z, 0o000));
    defer _ = std.c.chmod(brew_z, 0o600);

    var machine = testMachine(a, .{ .known = "machine-a" });
    const got = try load(a, io, state, &machine, &.{brew.backend()}, &.{});
    // Root reads it regardless.
    if (got.seen.records.len != 0) return error.SkipZigTest;
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s} could not be read (AccessDenied); make it readable", .{brew_z}),
        got.seen.blockedOf("brew").?,
    );
}

test "load: a record path holding a directory its permissions deny is not a file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");
    var brew: test_backend.Fake = .{ .name = "brew" };
    const brew_path = try path(a, state, "brew", &owner);
    try Io.Dir.cwd().createDirPath(io, brew_path);
    const brew_z = try a.dupeSentinel(u8, brew_path, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(brew_z, 0o000));
    defer _ = std.c.chmod(brew_z, 0o700);

    var machine = testMachine(a, .{ .known = "machine-a" });
    const got = try load(a, io, state, &machine, &.{brew.backend()}, &.{});
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s} is not a file; remove it, after which the next apply installs every declared package this machine lacks, including ones it had lost", .{brew_path}),
        got.seen.blockedOf("brew").?,
    );
}

test "load: a record behind a directory that denies search says to make it and the directory holding it readable" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const state = try tmpState(a, &tmp);
    const owner = ownerOf("machine-a");
    var brew: test_backend.Fake = .{ .name = "brew" };
    try replace(a, io, state, "brew", &owner, &.{"ripgrep"});
    const brew_path = try path(a, state, "brew", &owner);
    const dir_z = try a.dupeSentinel(u8, std.fs.path.dirname(brew_path).?, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(dir_z, 0o000));
    defer _ = std.c.chmod(dir_z, 0o700);

    var machine = testMachine(a, .{ .known = "machine-a" });
    const got = try load(a, io, state, &machine, &.{brew.backend()}, &.{});
    // Root reads it regardless.
    if (got.seen.records.len != 0) return error.SkipZigTest;
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s} could not be read (AccessDenied); make it and the directory holding it readable", .{brew_path}),
        got.seen.blockedOf("brew").?,
    );
}

test "unreadableWhy: a socket where a record goes is not a file" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "s" });
    var addr: std.c.sockaddr.un = .{ .path = @splat(0) };
    if (p.len >= addr.path.len) return error.SkipZigTest;
    @memcpy(addr.path[0..p.len], p);
    const fd = std.c.socket(std.c.AF.UNIX, std.c.SOCK.STREAM, 0);
    try testing.expect(fd >= 0);
    defer _ = std.c.close(fd);
    try testing.expectEqual(@as(c_int, 0), std.c.bind(fd, @ptrCast(&addr), @sizeOf(std.c.sockaddr.un)));

    // Opening a socket fails as Unexpected (macOS) or NoDevice (Linux);
    // reading it here would print the unexpected errno's trace.
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s} is not a file; remove it, after which the next apply installs every declared package this machine lacks, including ones it had lost", .{p}),
        try unreadableWhy(a, io, p, error.Unexpected),
    );
}

test "unreadableWhy: a denied read of a regular file says to make it readable, and any other failure gives no removal advice" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "brew.txt", .data = header ++ "\n" });
    const p = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(testing.io, ".", a), "brew.txt" });
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s} could not be read (AccessDenied); make it readable", .{p}),
        try unreadableWhy(a, testing.io, p, error.AccessDenied),
    );
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(a, "{s} could not be read (SystemResources); fix the cause and run again", .{p}),
        try unreadableWhy(a, testing.io, p, error.SystemResources),
    );
}

test "next: what was held and is still declared, plus what is desired and installed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try next(a, &.{ "gated", "dropped", "kept" }, &.{ "gated", "kept", "new", "absent" }, &.{ "kept", "new", "absent" }, &.{ "kept", "new", "undeclared" });
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expectEqualStrings("gated", got[0]);
    try testing.expectEqualStrings("kept", got[1]);
    try testing.expectEqualStrings("new", got[2]);
}
