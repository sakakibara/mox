//! Provenance map: where each line of a composed file came from.
//!
//! Compose records, for every run of output lines, the source that produced
//! it (a base-file line, a fragment, a loop data row, a secret, ...). `mox
//! commit` diffs a user-edited live file against the last-composed content and
//! uses this map to route each changed hunk back to the right source: a base
//! edit to `src/`, a fragment edit to its fragment file, a loop-row edit to
//! the data source. Private-origin and secret hunks never route into `src/`.
//!
//! Origin paths are absolute on-disk paths (this map is machine-local state,
//! kept with the last-applied content). The privacy invariant is
//! enforced by the origin TAG (`.private` never routes to repo src), not by
//! the path string.

const std = @import("std");
const json = @import("json");
const shapes_mod = @import("shapes.zig");

const Io = std.Io;

pub const Origin = union(enum) {
    /// Verbatim base-file passthrough. `line` is the 1-based base line of the
    /// segment's first output line.
    base: struct { line: u32 },
    /// Fragment emission (include / append / prepend / replace-from / from).
    /// `path` is the absolute fragment file; `line` the 1-based line within it.
    fragment: struct { path: []const u8, line: u32 },
    /// Whole-layer origin for structural (Cat A) / binary (Cat C) files, or a
    /// directive literal body: no line-level attribution, so commit reports it
    /// as manual.
    overlay: struct { path: []const u8 },
    /// A loop body row. `data_source` is the absolute data file; `row` the
    /// 0-based row index; `template` the loop body template a live line is
    /// split against.
    /// `variable` and `site` are known only on a fresh compose and never
    /// persisted: the loop variable, and the loop's index in the compose's
    /// loop list when one was requested.
    loop: struct {
        data_source: []const u8,
        row: u32,
        template: []const u8,
        variable: []const u8 = "",
        site: ?u32 = null,
    },
    /// A resolved secret value: never routed.
    secret,
    /// A base line whose text was changed by `<machine.X>` interpolation:
    /// never routed (would bake the expanded value back into source).
    /// `multi_line`: the segment is one source line whose value filled
    /// several output lines; it is never coalesced, and a line inside it
    /// stands for no source line of its own.
    interpolated: struct { origin_line: u32, multi_line: bool = false },
    /// Private-layer fragment. Routes ONLY to the private layer file at `path`.
    private: struct { path: []const u8, line: u32 },
};

pub const Segment = struct {
    out_start: u32,
    out_len: u32,
    origin: Origin,
};

pub const Map = struct {
    live_path: []const u8,
    segments: []const Segment,
    /// The outline of the file when a secret was written into it: every
    /// line, a secret line by its shape and any other as written. Null when
    /// the map has no secret segment, or names secret lines and records no
    /// outline, as only a damaged store holds it.
    outline: ?[]const Entry = null,

    /// The secret outline, or null when the map names secret lines it
    /// recorded none for. Empty for a map with no secret segment.
    pub fn secretOutline(m: Map) ?[]const Entry {
        if (m.outline) |o| return o;
        if (!hasSecret(m.segments)) return &.{};
        return null;
    }
};

pub const Shape = shapes_mod.Shape;
pub const Entry = shapes_mod.Entry;

/// Return the single segment fully containing the output-line range
/// `[a_start, a_start + a_len)`. A zero-length range (pure insertion) is
/// covered by the segment whose span includes its position; a range straddling
/// two segments has no single covering segment (caller treats as manual).
pub fn covering(segments: []const Segment, a_start: u32, a_len: u32) ?Segment {
    const a_end = a_start + a_len;
    for (segments) |s| {
        const s_end = s.out_start + s.out_len;
        if (a_len == 0) {
            if (s.out_start <= a_start and a_start <= s_end) return s;
        } else {
            if (s.out_start <= a_start and a_end <= s_end) return s;
        }
    }
    return null;
}

/// Append `origin` covering `n` output lines starting at `line`, coalescing
/// with the previous segment when they form one line-contiguous base or
/// interpolated run (so a multi-line base edit maps to a single segment).
pub fn append(arena: std.mem.Allocator, list: *std.ArrayList(Segment), line: u32, n: u32, origin: Origin) !void {
    if (list.items.len > 0) {
        const last = &list.items[list.items.len - 1];
        if (last.out_start + last.out_len == line) {
            switch (origin) {
                .base => |o| if (last.origin == .base and last.origin.base.line + last.out_len == o.line) {
                    last.out_len += n;
                    return;
                },
                .interpolated => |o| if (last.origin == .interpolated and !o.multi_line and
                    !last.origin.interpolated.multi_line and
                    last.origin.interpolated.origin_line + last.out_len == o.origin_line)
                {
                    last.out_len += n;
                    return;
                },
                else => {},
            }
        }
    }
    try list.append(arena, .{ .out_start = line, .out_len = n, .origin = origin });
}

/// Trim trailing provenance so the total covered output lines equal
/// `target`. Compose emits every split segment (including the phantom empty
/// final segment) plus a per-directive newline, then pops the one extra
/// trailing newline to match the input's final-newline shape; that pop drops
/// exactly one output line the provenance already counted. Shrinking the tail
/// to `target` keeps segments aligned 1:1 with the diff line splitter. Never
/// grows (a shortfall would be a compose bug, left as-is).
pub fn truncateTo(list: *std.ArrayList(Segment), target: u32) void {
    var total: u32 = 0;
    for (list.items) |s| total += s.out_len;
    while (total > target and list.items.len > 0) {
        const last = &list.items[list.items.len - 1];
        const over = total - target;
        if (over >= last.out_len) {
            total -= last.out_len;
            _ = list.pop();
        } else {
            last.out_len -= over;
            total -= over;
        }
    }
}

/// Number of logical lines in `bytes`, using the same rule as the diff line
/// splitter: a single trailing newline does not add an empty final line.
pub fn lineCount(bytes: []const u8) u32 {
    if (bytes.len == 0) return 0;
    var n: u32 = 0;
    for (bytes) |c| {
        if (c == '\n') n += 1;
    }
    if (bytes[bytes.len - 1] != '\n') n += 1;
    return n;
}

/// True when any segment attributes output to a resolved secret. Used by apply
/// to keep the resolved plaintext out of the content cache and snapshots.
pub fn hasSecret(segments: []const Segment) bool {
    for (segments) |s| {
        if (s.origin == .secret) return true;
    }
    return false;
}

/// What a link target drops from each edge of its source's composed bytes.
pub const link_trim = " \t\r\n";

/// A symlink's target and the provenance of its lines.
pub const Link = struct {
    target: []const u8,
    segments: []const Segment,
};

/// The link a symlink source's composed `bytes`, of provenance `segments`,
/// names: the bytes trimmed of `link_trim`, and the segments of the lines
/// it keeps, numbered from its first line. A segment wholly in the trimmed
/// bytes is not the target's.
pub fn linkTarget(arena: std.mem.Allocator, bytes: []const u8, segments: []const Segment) !Link {
    const target = std.mem.trim(u8, bytes, link_trim);
    const lead = bytes.len - std.mem.trimStart(u8, bytes, link_trim).len;
    const first = std.mem.count(u8, bytes[0..lead], "\n");
    const end = first + lineCount(target);
    var kept: std.ArrayList(Segment) = .empty;
    for (segments) |s| {
        const lo = @max(@as(usize, s.out_start), first);
        const hi = @min(@as(usize, s.out_start) + s.out_len, end);
        if (lo >= hi) continue;
        try kept.append(arena, .{ .out_start = @intCast(lo - first), .out_len = @intCast(hi - lo), .origin = s.origin });
    }
    return .{ .target = target, .segments = kept.items };
}

/// What a secret's bytes are replaced with wherever mox shows or keeps a
/// line that held one.
pub const secret_redaction = "<mox:redacted-secret>";

/// What diff prints for a live line it cannot tell holds no secret.
pub const line_redaction = "<mox:redacted-line>";

const version: i128 = 1;

/// Serialize a provenance map to versioned JSON bytes (arena-owned).
/// `secret_outline` is written only when a segment is a secret: a line as a
/// string, a secret line's shape as an array of its pieces.
pub fn serialize(arena: std.mem.Allocator, live_path: []const u8, segments: []const Segment, secret_outline: ?[]const Entry) ![]u8 {
    const seg_values = try arena.alloc(json.Value, segments.len);
    for (segments, 0..) |seg, i| seg_values[i] = try segmentToJson(arena, seg);

    var root: json.ObjectMap = .empty;
    try root.put(arena, "v", .{ .integer = version });
    try root.put(arena, "live_path", .{ .string = live_path });
    try root.put(arena, "segments", .{ .array = seg_values });
    if (secret_outline) |all| if (hasSecret(segments)) {
        const arr = try arena.alloc(json.Value, all.len);
        for (all, arr) |entry, *out| switch (entry) {
            .line => |l| out.* = .{ .string = l },
            .shape => |shape| {
                const pieces = try arena.alloc(json.Value, shape.pieces.len);
                for (shape.pieces, pieces) |p, *o| o.* = .{ .string = p };
                out.* = .{ .array = pieces };
            },
        };
        try root.put(arena, "secret_outline", .{ .array = arr });
    };

    var aw: Io.Writer.Allocating = .init(arena);
    try json.encode(&aw.writer, .{ .object = root }, .{ .indent = 2 });
    try aw.writer.writeByte('\n');
    return aw.toOwnedSlice();
}

fn segmentToJson(arena: std.mem.Allocator, seg: Segment) !json.Value {
    var origin: json.ObjectMap = .empty;
    switch (seg.origin) {
        .base => |o| {
            try origin.put(arena, "kind", .{ .string = "base" });
            try origin.put(arena, "line", .{ .integer = o.line });
        },
        .fragment => |o| {
            try origin.put(arena, "kind", .{ .string = "fragment" });
            try origin.put(arena, "path", .{ .string = o.path });
            try origin.put(arena, "line", .{ .integer = o.line });
        },
        .overlay => |o| {
            try origin.put(arena, "kind", .{ .string = "overlay" });
            try origin.put(arena, "path", .{ .string = o.path });
        },
        .loop => |o| {
            try origin.put(arena, "kind", .{ .string = "loop" });
            try origin.put(arena, "data_source", .{ .string = o.data_source });
            try origin.put(arena, "row", .{ .integer = o.row });
            try origin.put(arena, "template", .{ .string = o.template });
        },
        .secret => try origin.put(arena, "kind", .{ .string = "secret" }),
        .interpolated => |o| {
            try origin.put(arena, "kind", .{ .string = "interpolated" });
            try origin.put(arena, "origin_line", .{ .integer = o.origin_line });
            if (o.multi_line) try origin.put(arena, "multi_line", .{ .bool = true });
        },
        .private => |o| {
            try origin.put(arena, "kind", .{ .string = "private" });
            try origin.put(arena, "path", .{ .string = o.path });
            try origin.put(arena, "line", .{ .integer = o.line });
        },
    }

    var obj: json.ObjectMap = .empty;
    try obj.put(arena, "out_start", .{ .integer = seg.out_start });
    try obj.put(arena, "out_len", .{ .integer = seg.out_len });
    try obj.put(arena, "origin", .{ .object = origin });
    return .{ .object = obj };
}

pub const ParseError = error{ InvalidProvenance, OutOfMemory } || json.Error;

/// Parse serialized provenance bytes back into a Map. Arena-owned.
pub fn deserialize(arena: std.mem.Allocator, bytes: []const u8) ParseError!Map {
    const v = try json.parse(arena, bytes, .{});
    if (v != .object) return error.InvalidProvenance;
    const live = stringOf(v.get("live_path")) orelse return error.InvalidProvenance;
    const segs_v = v.get("segments") orelse return error.InvalidProvenance;
    if (segs_v != .array) return error.InvalidProvenance;

    var out = try arena.alloc(Segment, segs_v.array.len);
    for (segs_v.array, 0..) |sv, i| out[i] = try segmentFromJson(arena, sv);
    return .{ .live_path = try arena.dupe(u8, live), .segments = out, .outline = try outlineFromJson(arena, v.get("secret_outline")) };
}

fn outlineFromJson(arena: std.mem.Allocator, v: ?json.Value) ParseError!?[]const Entry {
    const val = v orelse return null;
    if (val != .array) return error.InvalidProvenance;
    const out = try arena.alloc(Entry, val.array.len);
    for (val.array, out) |ev, *o| switch (ev) {
        .string => |l| o.* = .{ .line = try arena.dupe(u8, l) },
        .array => |arr| {
            if (arr.len < 2) return error.InvalidProvenance;
            const pieces = try arena.alloc([]const u8, arr.len);
            for (arr, pieces) |pv, *p| p.* = try arena.dupe(u8, stringOf(pv) orelse return error.InvalidProvenance);
            o.* = .{ .shape = .{ .pieces = pieces } };
        },
        else => return error.InvalidProvenance,
    };
    return out;
}

fn segmentFromJson(arena: std.mem.Allocator, sv: json.Value) ParseError!Segment {
    const out_start = intOf(sv.get("out_start")) orelse return error.InvalidProvenance;
    const out_len = intOf(sv.get("out_len")) orelse return error.InvalidProvenance;
    const ov = sv.get("origin") orelse return error.InvalidProvenance;
    const kind = stringOf(ov.get("kind")) orelse return error.InvalidProvenance;

    const origin: Origin = if (std.mem.eql(u8, kind, "base"))
        .{ .base = .{ .line = @intCast(intOf(ov.get("line")) orelse return error.InvalidProvenance) } }
    else if (std.mem.eql(u8, kind, "fragment"))
        .{ .fragment = .{
            .path = try arena.dupe(u8, stringOf(ov.get("path")) orelse return error.InvalidProvenance),
            .line = @intCast(intOf(ov.get("line")) orelse return error.InvalidProvenance),
        } }
    else if (std.mem.eql(u8, kind, "overlay"))
        .{ .overlay = .{ .path = try arena.dupe(u8, stringOf(ov.get("path")) orelse return error.InvalidProvenance) } }
    else if (std.mem.eql(u8, kind, "loop"))
        .{ .loop = .{
            .data_source = try arena.dupe(u8, stringOf(ov.get("data_source")) orelse return error.InvalidProvenance),
            .row = @intCast(intOf(ov.get("row")) orelse return error.InvalidProvenance),
            .template = try arena.dupe(u8, stringOf(ov.get("template")) orelse return error.InvalidProvenance),
        } }
    else if (std.mem.eql(u8, kind, "secret"))
        .secret
    else if (std.mem.eql(u8, kind, "interpolated"))
        .{ .interpolated = .{
            .origin_line = @intCast(intOf(ov.get("origin_line")) orelse return error.InvalidProvenance),
            .multi_line = if (ov.get("multi_line")) |m| m == .bool and m.bool else false,
        } }
    else if (std.mem.eql(u8, kind, "private"))
        .{ .private = .{
            .path = try arena.dupe(u8, stringOf(ov.get("path")) orelse return error.InvalidProvenance),
            .line = @intCast(intOf(ov.get("line")) orelse return error.InvalidProvenance),
        } }
    else
        return error.InvalidProvenance;

    return .{ .out_start = @intCast(out_start), .out_len = @intCast(out_len), .origin = origin };
}

fn stringOf(v: ?json.Value) ?[]const u8 {
    const val = v orelse return null;
    return switch (val) {
        .string => |s| s,
        else => null,
    };
}

fn intOf(v: ?json.Value) ?i128 {
    const val = v orelse return null;
    return switch (val) {
        .integer => |i| i,
        else => null,
    };
}

const testing = std.testing;

test "hasSecret: detects a secret segment" {
    const with = [_]Segment{
        .{ .out_start = 0, .out_len = 1, .origin = .{ .base = .{ .line = 1 } } },
        .{ .out_start = 1, .out_len = 1, .origin = .secret },
    };
    const without = [_]Segment{
        .{ .out_start = 0, .out_len = 2, .origin = .{ .base = .{ .line = 1 } } },
    };
    try testing.expect(hasSecret(&with));
    try testing.expect(!hasSecret(&without));
}

test "covering: finds fully-contained range, rejects straddling" {
    const segs = [_]Segment{
        .{ .out_start = 0, .out_len = 3, .origin = .{ .base = .{ .line = 1 } } },
        .{ .out_start = 3, .out_len = 2, .origin = .secret },
    };
    try testing.expect(covering(&segs, 1, 1) != null);
    try testing.expect(covering(&segs, 0, 3) != null);
    // Straddles both segments.
    try testing.expect(covering(&segs, 2, 2) == null);
    // Zero-length insertion at the boundary attributes to the first segment.
    const ins = covering(&segs, 3, 0).?;
    try testing.expect(ins.origin == .base);
}

test "append: coalesces contiguous base lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(Segment) = .empty;
    try append(arena.allocator(), &list, 0, 1, .{ .base = .{ .line = 1 } });
    try append(arena.allocator(), &list, 1, 1, .{ .base = .{ .line = 2 } });
    try append(arena.allocator(), &list, 2, 1, .{ .base = .{ .line = 3 } });
    try testing.expectEqual(@as(usize, 1), list.items.len);
    try testing.expectEqual(@as(u32, 3), list.items[0].out_len);
}

test "append: does not coalesce across origin kinds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(Segment) = .empty;
    try append(arena.allocator(), &list, 0, 1, .{ .base = .{ .line = 1 } });
    try append(arena.allocator(), &list, 1, 1, .secret);
    try append(arena.allocator(), &list, 2, 1, .{ .base = .{ .line = 2 } });
    try testing.expectEqual(@as(usize, 3), list.items.len);
}

test "truncateTo: trims trailing overflow, splitting a segment when needed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var list: std.ArrayList(Segment) = .empty;
    try list.append(arena.allocator(), .{ .out_start = 0, .out_len = 2, .origin = .{ .base = .{ .line = 1 } } });
    try list.append(arena.allocator(), .{ .out_start = 2, .out_len = 2, .origin = .secret });

    // Drop the one extra line the final-newline pop removed.
    truncateTo(&list, 3);
    try testing.expectEqual(@as(usize, 2), list.items.len);
    try testing.expectEqual(@as(u32, 1), list.items[1].out_len);

    // Trimming to a segment boundary drops the whole trailing segment.
    truncateTo(&list, 2);
    try testing.expectEqual(@as(usize, 1), list.items.len);
    try testing.expectEqual(@as(u32, 2), list.items[0].out_len);

    // Target at or above the total is a no-op (never grows).
    truncateTo(&list, 9);
    try testing.expectEqual(@as(u32, 2), list.items[0].out_len);
}

test "linkTarget: the target's segments are numbered from its first line, and one wholly in trimmed bytes is dropped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const segs = [_]Segment{
        .{ .out_start = 0, .out_len = 1, .origin = .secret },
        .{ .out_start = 1, .out_len = 1, .origin = .{ .base = .{ .line = 2 } } },
        .{ .out_start = 2, .out_len = 2, .origin = .secret },
        .{ .out_start = 4, .out_len = 1, .origin = .{ .base = .{ .line = 5 } } },
    };
    const link = try linkTarget(a, "   \n\n  /a/q1\nq2/x \n\n", &segs);
    try testing.expectEqualStrings("/a/q1\nq2/x", link.target);
    try testing.expectEqual(@as(usize, 1), link.segments.len);
    try testing.expectEqual(@as(u32, 0), link.segments[0].out_start);
    try testing.expectEqual(@as(u32, 2), link.segments[0].out_len);
    try testing.expect(link.segments[0].origin == .secret);

    const trimmed_secret = [_]Segment{
        .{ .out_start = 0, .out_len = 1, .origin = .secret },
        .{ .out_start = 1, .out_len = 1, .origin = .{ .base = .{ .line = 2 } } },
    };
    const plain = try linkTarget(a, "   \n/x\n", &trimmed_secret);
    try testing.expectEqualStrings("/x", plain.target);
    try testing.expect(!hasSecret(plain.segments));
    try testing.expectEqual(@as(usize, 0), (try linkTarget(a, " \n\t\n", &trimmed_secret)).segments.len);
}

test "serialize/deserialize round-trip preserves every origin kind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const segs = [_]Segment{
        .{ .out_start = 0, .out_len = 2, .origin = .{ .base = .{ .line = 1 } } },
        .{ .out_start = 2, .out_len = 1, .origin = .{ .fragment = .{ .path = "/abs/frag", .line = 4 } } },
        .{ .out_start = 3, .out_len = 1, .origin = .{ .overlay = .{ .path = "/abs/layer" } } },
        .{ .out_start = 4, .out_len = 1, .origin = .{ .loop = .{ .data_source = "/abs/d.toml", .row = 2, .template = "abbr <entry.key>" } } },
        .{ .out_start = 5, .out_len = 1, .origin = .secret },
        .{ .out_start = 6, .out_len = 1, .origin = .{ .interpolated = .{ .origin_line = 9 } } },
        .{ .out_start = 7, .out_len = 1, .origin = .{ .private = .{ .path = "/priv/frag", .line = 3 } } },
    };
    const bytes = try serialize(a, "/home/me/.zshrc", &segs, null);
    const parsed = try deserialize(a, bytes);
    try testing.expectEqualStrings("/home/me/.zshrc", parsed.live_path);
    try testing.expectEqual(segs.len, parsed.segments.len);
    try testing.expectEqual(@as(u32, 4), parsed.segments[1].origin.fragment.line);
    try testing.expectEqualStrings("/abs/d.toml", parsed.segments[3].origin.loop.data_source);
    try testing.expectEqualStrings("abbr <entry.key>", parsed.segments[3].origin.loop.template);
    try testing.expect(parsed.segments[4].origin == .secret);
    try testing.expect(parsed.segments[6].origin == .private);
}

test "serialize/deserialize: a secret outline round-trips, and a map with secret lines written without one names none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const segs = [_]Segment{
        .{ .out_start = 0, .out_len = 1, .origin = .{ .base = .{ .line = 1 } } },
        .{ .out_start = 1, .out_len = 1, .origin = .secret },
    };
    const outline = [_]Entry{ .{ .line = "a = 1" }, .{ .shape = .{ .pieces = &.{ "token=", " # c" } } } };
    const back = (try deserialize(a, try serialize(a, "/h/f", &segs, &outline))).secretOutline().?;
    try testing.expectEqual(@as(usize, 2), back.len);
    try testing.expectEqualStrings("a = 1", back[0].line);
    try testing.expectEqualStrings(" # c", back[1].shape.pieces[1]);
    try testing.expect((try deserialize(a, try serialize(a, "/h/f", &segs, null))).secretOutline() == null);
    try testing.expectEqual(@as(usize, 0), (try deserialize(a, try serialize(a, "/h/f", segs[0..1], null))).secretOutline().?.len);
}

test "provenance: a multi-line interpolated segment keeps its flag through serialization, and older data reads as single-line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const segs = [_]Segment{
        .{ .out_start = 0, .out_len = 2, .origin = .{ .interpolated = .{ .origin_line = 3, .multi_line = true } } },
        .{ .out_start = 2, .out_len = 1, .origin = .{ .interpolated = .{ .origin_line = 4 } } },
    };
    const bytes = try serialize(a, "/h/f", &segs, null);
    const back = (try deserialize(a, bytes)).segments;
    try std.testing.expect(back[0].origin.interpolated.multi_line);
    try std.testing.expect(!back[1].origin.interpolated.multi_line);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "multi_line") != null);

    var list: std.ArrayList(Segment) = .empty;
    try append(a, &list, 0, 1, .{ .interpolated = .{ .origin_line = 1 } });
    try append(a, &list, 1, 2, .{ .interpolated = .{ .origin_line = 2, .multi_line = true } });
    try append(a, &list, 3, 1, .{ .interpolated = .{ .origin_line = 3 } });
    try std.testing.expectEqual(@as(usize, 3), list.items.len);
}
