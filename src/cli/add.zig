const std = @import("std");
const cli = @import("cli");
const apply_cmd = @import("apply.zig");
const app = @import("app.zig");
const edit = @import("edit.zig");
const lock_mod = @import("lock.zig");
const mox = @import("../root.zig");
const display = @import("display.zig");
const addtree = @import("addtree.zig");
const state_cli = @import("state.zig");
const json = @import("json");

const Io = std.Io;

pub const Outcome = enum {
    added,
    not_found,
    outside_home,
    is_home,
    is_directory,
    not_regular,
    already_managed,
    into_overlay_dir,
    /// The target's source head declares ownership: it is managed per
    /// key-path, so a whole-file add would contradict the contract.
    partial_target,
};

/// True when the target key names a file directly inside a `<base>.d/` overlay
/// directory (its parent segment ends in `.d`). mox reserves those directories
/// for axis overlays and fragments, so writing a captured file there would make
/// the tree walk misread it as an overlay of `<base>` -- refuse instead.
fn intoOverlayDir(key: []const u8) bool {
    const parent = std.fs.path.dirnamePosix(key) orelse return false;
    const last = std.fs.path.basenamePosix(parent);
    return std.mem.endsWith(u8, last, ".d");
}

pub const Result = struct {
    outcome: Outcome,
    /// Absolute source path (valid for `.added` and `.already_managed`).
    src_path: []const u8 = "",
    /// The capture recorded `format = "jsonc"` because the file has comments.
    recorded_jsonc: bool = false,
    /// Why the captured strict-JSON file does not parse, or null.
    /// Why the captured file does not parse in its own format, located.
    not_parsed: ?[]const u8 = null,
    format: ?mox.source.format.Format = null,
};

/// True when `live_path` names HOME itself (ignoring a trailing separator),
/// which `relUnder` reports as null just like a path outside HOME.
pub fn isHomeItself(live_path: []const u8, home: []const u8) bool {
    const l = std.mem.trimEnd(u8, live_path, "/\\");
    const h = std.mem.trimEnd(u8, home, "/\\");
    return std.mem.eql(u8, l, h);
}

/// `home` and `live_path`, realpath'd, for the home-membership check: a byte
/// prefix comparison of the ORIGINAL strings wrongly refuses a live path that
/// is textually different but resolves to the same location -- a
/// case-insensitive filesystem (macOS) spelling one differently, or a
/// symlinked HOME reached through the link on one side and the real
/// directory on the other. Only `live_path`'s PARENT is resolved, never its
/// own final component: a live symlink is captured through the link (its own
/// position is the key), so resolving it away would key the capture by
/// wherever it points instead of where it lives. Both `home` and the parent
/// resolve together or neither does: comparing one canonicalized path
/// against one still-symlinked path would be its own false mismatch, so a
/// not-yet-created ancestor or an unsupported realpath falls back to the
/// ORIGINAL pair, matching today's behavior instead of a mixed comparison.
fn realHomePair(arena: std.mem.Allocator, io: Io, home: []const u8, live_path: []const u8) !struct {
    home: []const u8,
    live_path: []const u8,
} {
    const real_home = Io.Dir.realPathFileAbsoluteAlloc(io, home, arena) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return .{ .home = home, .live_path = live_path },
    };
    const parent = std.fs.path.dirname(live_path) orelse return .{ .home = home, .live_path = live_path };
    const real_parent = Io.Dir.realPathFileAbsoluteAlloc(io, parent, arena) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => return .{ .home = home, .live_path = live_path },
    };
    const real_live = try std.fs.path.join(arena, &.{ real_parent, std.fs.path.basename(live_path) });
    return .{ .home = real_home, .live_path = real_live };
}

/// Copy one live file into `src/` as a base file. Returns an Outcome the
/// caller renders. Junk filtering and recursion are the caller's concern (see
/// `addtree`, the walk behind `--recursive`). A mode git cannot carry (not 0644/0755) is recorded in
/// `.mox/attributes.toml` so it survives a clone. A live symlink is captured as
/// a regular source file whose content is the link target, flagged there too.
/// `seed_once` records the explicit seed-once intent for this target.
pub fn addFile(
    arena: std.mem.Allocator,
    io: Io,
    repo_dir: []const u8,
    home: []const u8,
    live_path: []const u8,
    seed_once: bool,
    attrs_diag: ?*mox.source.attributes.Diag,
) !Result {
    // lstat, not stat: a live symlink is captured as such, never followed.
    const st = Io.Dir.cwd().statFile(io, live_path, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return .{ .outcome = .not_found },
        else => return e,
    };
    // A directory is refused here (`--recursive` is what walks one); reading
    // it would otherwise surface a raw IsDir error.
    if (st.kind == .directory) return .{ .outcome = .is_directory };
    // A FIFO/socket/device is refused BEFORE any open: reading a FIFO blocks
    // until a peer connects, and none of these is capturable content.
    if (st.kind != .file and st.kind != .sym_link) return .{ .outcome = .not_regular };

    // Boundary-aware home membership, matching the attribute key derivation
    // (relUnder): a raw startsWith would let `/home/me` swallow `/home/meadow`,
    // and the recorded key and the add path would then disagree. `relUnder`
    // returns null for HOME itself, so detect that separately. Realpath'd
    // first so a case-insensitive filesystem or a symlinked HOME does not
    // refuse a live path that is textually different but really is inside.
    const real = try realHomePair(arena, io, home, live_path);
    const trimmed = if (try mox.source.path.liveKeyUnderHome(arena, real.home, real.live_path)) |rel|
        rel
    else if (isHomeItself(real.live_path, real.home))
        return .{ .outcome = .is_home }
    else
        return .{ .outcome = .outside_home };

    // A key with a `..` segment (relUnder matches HOME textually and does not
    // normalize) would resolve outside src/ once joined -- refuse the escape.
    if (mox.source.path.keyEscapes(trimmed)) return .{ .outcome = .outside_home };
    // A file inside a `<base>.d/` directory would be misread as an overlay.
    if (intoOverlayDir(trimmed)) return .{ .outcome = .into_overlay_dir };

    const src_path = try std.fs.path.join(arena, &.{ repo_dir, "src", trimmed });

    if (Io.Dir.cwd().access(io, src_path, .{})) |_| {
        // A source head declaring ownership means the target is partially
        // owned; a whole-file capture of it would sweep the program's
        // region into the source.
        if (try sourceDeclaresOwnership(arena, io, repo_dir, src_path, trimmed)) {
            return .{ .outcome = .partial_target, .src_path = src_path };
        }
        return .{ .outcome = .already_managed, .src_path = src_path };
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    }

    // A live symlink: write its target string as the source content (a regular
    // file, so no symlink enters the repo) and record `symlink = true`.
    if (st.kind == .sym_link) {
        const fields: mox.source.attributes.Entry = .{ .symlink = true, .seed_once = seed_once };
        try refuseCommentedAttrs(arena, io, repo_dir, trimmed, fields, attrs_diag);
        if (std.fs.path.dirname(src_path)) |parent| Io.Dir.cwd().createDirPath(io, parent) catch {};
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = try Io.Dir.cwd().readLink(io, live_path, &buf);
        try mox.apply.write.writeAtomic(io, src_path, buf[0..n], 0o644);
        try recordAttrs(arena, io, repo_dir, home, live_path, fields, attrs_diag);
        return .{ .outcome = .added, .src_path = src_path };
    }

    const content = try Io.Dir.cwd().readFileAlloc(io, live_path, arena, .limited(64 * 1024 * 1024));
    const resolved = try resolveAddFormat(arena, io, repo_dir, trimmed, content, attrs_diag);
    // Write the source with the live file's mode so git carries the exec bit
    // (100755) natively -- otherwise an added executable would land at the
    // umask default and lose +x on the next clone.
    const mode = mox.apply.write.modeOf(st.permissions);

    // Record whatever git cannot carry: a mode that is not 0644/0755 (those
    // travel via git+stat), the explicit seed-once intent, and the jsonc
    // dialect of a `.json` file that holds comments. Keyed by the portable
    // home-relative key, never the native path.
    const recorded_mode: ?u32 = if (mode != 0o644 and mode != 0o755) mode else null;
    const fields: mox.source.attributes.Entry = .{ .mode = recorded_mode, .seed_once = seed_once, .jsonc = resolved.record_jsonc };
    try refuseCommentedAttrs(arena, io, repo_dir, trimmed, fields, attrs_diag);
    if (std.fs.path.dirname(src_path)) |parent| Io.Dir.cwd().createDirPath(io, parent) catch {};
    try mox.apply.write.writeAtomic(io, src_path, content, mode);
    try recordAttrs(arena, io, repo_dir, home, live_path, fields, attrs_diag);
    // The captured file is checked in its own format, as apply will check
    // it; the report is fixed text, since the file is the user's data.
    const not_parsed = if (resolved.format) |f|
        try mox.compose.validate.liveFailure(arena, f, content, try std.fmt.allocPrint(arena, "src/{s}", .{trimmed}))
    else
        null;
    return .{ .outcome = .added, .src_path = src_path, .recorded_jsonc = resolved.record_jsonc, .not_parsed = not_parsed, .format = resolved.format };
}

/// The format a captured target takes: its attributes' `format` when it has
/// one, and for a `.json` file holding comments -- valid JSONC, invalid
/// strict JSON -- the jsonc dialect, which the capture then records. A
/// trailing comma alone is not a reason: the program reads strict JSON.
const AddFormat = struct { format: ?mox.source.format.Format, record_jsonc: bool = false };

fn resolveAddFormat(
    arena: std.mem.Allocator,
    io: Io,
    repo_dir: []const u8,
    key: []const u8,
    live: []const u8,
    attrs_diag: ?*mox.source.attributes.Diag,
) !AddFormat {
    const attrs = try mox.source.attributes.loadStrict(arena, io, repo_dir, attrs_diag);
    const format = mox.source.format.resolve(key, attrs.jsonc(key));
    if (format != .json) return .{ .format = format };
    if (!holdsJsonComment(live)) return .{ .format = format };
    _ = json.parse(arena, live, .{ .dialect = .jsonc }) catch return .{ .format = format };
    return .{ .format = .jsonc, .record_jsonc = true };
}

fn holdsJsonComment(text: []const u8) bool {
    var t = json.Tokenizer.init(text, .jsonc);
    while (t.next()) |tok| {
        if (tok.kind == .comment) return true;
    }
    return false;
}

/// Refuse before any side effect when `fields` would rewrite an attributes
/// file that holds a comment. `key` is the target's portable key.
fn refuseCommentedAttrs(
    arena: std.mem.Allocator,
    io: Io,
    repo_dir: []const u8,
    key: []const u8,
    fields: mox.source.attributes.Entry,
    attrs_diag: ?*mox.source.attributes.Diag,
) !void {
    const attrs = try mox.source.attributes.loadStrict(arena, io, repo_dir, attrs_diag);
    if (mox.source.attributes.entryEmpty(fields) and !attrs.released(key)) return;
    attrs.refuseComments() catch |e| {
        if (attrs_diag) |d| d.set(attrs.path);
        return e;
    };
}

/// True when the managed source at `src_path` declares partial ownership,
/// wherever the walk reads it: a strict-JSON target's attributes, every
/// other target's head. A malformed head reads as declared: the walk refuses
/// it anyway, and a whole-file add over it must not proceed.
fn sourceDeclaresOwnership(arena: std.mem.Allocator, io: Io, repo_dir: []const u8, src_path: []const u8, key: []const u8) !bool {
    const attrs = try mox.source.attributes.load(arena, io, repo_dir);
    const entry = attrs.lookup(key) orelse mox.source.attributes.Entry{};
    const format = mox.source.format.resolve(key, entry.jsonc) orelse return false;
    const marker = format.marker() orelse return entry.ownership != .none;
    // Bounded like the walk's head read: a declaration lives in the leading
    // block, never past `max_head_bytes`.
    const content = mox.source.tree.readHead(arena, io, Io.Dir.cwd(), src_path) orelse return false;
    const parsed = mox.source.head.parse(arena, content, marker) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    return parsed.ownership != .none;
}

/// Merge `fields` into the target's `.mox/attributes.toml` entry (loading the
/// existing record so a mode/symlink/seed-once capture never clobbers another),
/// then persist. A no-op when `fields` records nothing.
fn recordAttrs(
    arena: std.mem.Allocator,
    io: Io,
    repo_dir: []const u8,
    home: []const u8,
    live_path: []const u8,
    fields: mox.source.attributes.Entry,
    attrs_diag: ?*mox.source.attributes.Diag,
) !void {
    const key = try mox.source.path.liveKeyRelToHome(arena, home, live_path);
    var attrs = try mox.source.attributes.loadStrict(arena, io, repo_dir, attrs_diag);
    if (mox.source.attributes.entryEmpty(fields) and !attrs.released(key)) return;
    var entry = attrs.lookup(key) orelse mox.source.attributes.Entry{};
    // A source added again at a released path manages it again.
    entry.released = false;
    if (fields.mode) |m| entry.mode = m;
    if (fields.symlink) entry.symlink = true;
    if (fields.seed_once) entry.seed_once = true;
    if (fields.jsonc) entry.jsonc = true;
    if (fields.ownership != .none) {
        entry.ownership = fields.ownership;
        entry.paths = fields.paths;
    }
    if (fields.when) |w| entry.when = w;
    try attrs.set(key, entry);
    try attrs.write(io, repo_dir);
}

pub const OwnOutcome = enum {
    added,
    not_found,
    outside_home,
    is_home,
    is_directory,
    not_regular,
    dangling_link,
    already_managed,
    into_overlay_dir,
    not_structured,
    invalid_path,
    extract_failed,
};

pub const OwnResult = struct {
    outcome: OwnOutcome,
    /// Absolute source path (valid for `.added` and `.already_managed`).
    src_path: []const u8 = "",
    /// Names the offending path or extraction failure for the error outcomes.
    detail: []const u8 = "",
    /// Top-level live entries outside the declaration (valid for `.added`).
    unowned_top: usize = 0,
    /// The capture recorded `format = "jsonc"` because the file has comments.
    recorded_jsonc: bool = false,
};

/// Take partial ownership of a live file: extract the declared paths' raw
/// byte spans into a new source file (comments inside owned content survive
/// verbatim), prefixed with `mox: own` head directives so the declaration
/// and the content are created together in one file, and report what
/// remains the program's. Content paths must be present live; `absent_raws`
/// declare enforced absence and contribute no content. `gate` (a validated
/// axis expression) adds a whole-file `mox: when` gate line after the
/// directives.
pub fn addOwnFile(
    arena: std.mem.Allocator,
    io: Io,
    repo_dir: []const u8,
    home: []const u8,
    live_path: []const u8,
    own_raws: []const []const u8,
    absent_raws: []const []const u8,
    gate: ?[]const u8,
    attrs_diag: ?*mox.source.attributes.Diag,
) !OwnResult {
    const lst = Io.Dir.cwd().statFile(io, live_path, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return .{ .outcome = .not_found },
        else => return e,
    };
    if (lst.kind == .directory) return .{ .outcome = .is_directory };
    // A FIFO/socket/device is refused BEFORE any open: reading a FIFO blocks
    // until a peer connects.
    if (lst.kind != .file and lst.kind != .sym_link) return .{ .outcome = .not_regular };
    // A symlinked live path is captured through the link, matching apply:
    // the document lives at the FINAL target, the live path stays the link.
    // A dangling link has no document to capture.
    const live_target = mox.apply.write.resolvePartialLive(arena, io, live_path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DanglingLink => return .{ .outcome = .dangling_link },
    };
    const st = if (lst.kind == .sym_link)
        Io.Dir.cwd().statFile(io, live_target, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => return .{ .outcome = .dangling_link },
            else => return e,
        }
    else
        lst;
    if (st.kind == .directory) return .{ .outcome = .is_directory };
    if (st.kind != .file) return .{ .outcome = .not_regular };

    const real = try realHomePair(arena, io, home, live_path);
    const trimmed = if (try mox.source.path.liveKeyUnderHome(arena, real.home, real.live_path)) |rel|
        rel
    else if (isHomeItself(real.live_path, real.home))
        return .{ .outcome = .is_home }
    else
        return .{ .outcome = .outside_home };
    if (mox.source.path.keyEscapes(trimmed)) return .{ .outcome = .outside_home };
    if (intoOverlayDir(trimmed)) return .{ .outcome = .into_overlay_dir };

    const src_path = try std.fs.path.join(arena, &.{ repo_dir, "src", trimmed });
    if (Io.Dir.cwd().access(io, src_path, .{})) |_| {
        return .{ .outcome = .already_managed, .src_path = src_path };
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    }

    const live = try Io.Dir.cwd().readFileAlloc(io, live_target, arena, .limited(64 * 1024 * 1024));
    const resolved = try resolveAddFormat(arena, io, repo_dir, trimmed, live, attrs_diag);
    const format = resolved.format orelse return .{ .outcome = .not_structured };

    const partial = mox.apply.partial;
    var bad_raw: []const u8 = "";
    const content_paths = parseOwnRaws(arena, own_raws, &bad_raw) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidOwnPath => return .{ .outcome = .invalid_path, .detail = bad_raw },
    };
    const absent_paths = parseOwnRaws(arena, absent_raws, &bad_raw) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidOwnPath => return .{ .outcome = .invalid_path, .detail = bad_raw },
    };
    const all_paths = try std.mem.concat(arena, mox.source.tree.OwnPath, &.{ content_paths, absent_paths });

    if (try liveParseFailure(arena, format, live, live_path, home)) |why| return .{ .outcome = .extract_failed, .detail = why };
    var diag: partial.Diag = .{};
    const extracted = partial.extractOwnedSource(arena, format, live, content_paths, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .outcome = .extract_failed, .detail = try arena.dupe(u8, diag.text()) },
    };

    // The extracted text must parse, lie entirely within the declaration,
    // and reproduce the live owned content exactly (canonical-byte), or the
    // capture is refused with nothing written.
    const doc = partial.OwnedDoc.parse(arena, format, extracted) catch {
        return .{ .outcome = .extract_failed, .detail = "extracted source does not parse" };
    };
    if (try partial.undeclaredLeaf(arena, &doc, all_paths)) |leaf| {
        return .{
            .outcome = .extract_failed,
            .detail = try std.fmt.allocPrint(arena, "extracted leaf {s} falls outside the declaration", .{leaf}),
        };
    }
    const live_doc = partial.OwnedDoc.parse(arena, format, live) catch {
        return .{ .outcome = .extract_failed, .detail = "live file does not parse" };
    };
    const want = try mox.apply.canonical.canonicalOwned(arena, &live_doc, content_paths);
    const got = try mox.apply.canonical.canonicalOwned(arena, &doc, content_paths);
    if (!std.mem.eql(u8, want, got)) {
        return .{ .outcome = .extract_failed, .detail = "extracted source does not reproduce the live owned content" };
    }

    const mode = mox.apply.write.modeOf(st.permissions);
    const own_list = try std.mem.concat(arena, []const u8, &.{ own_raws, absent_raws });
    const recorded_mode: ?u32 = if (mode != 0o644 and mode != 0o755) mode else null;
    // Strict JSON has no comments: its declaration and gate are attributes,
    // its source the owned spans alone.
    const fields: mox.source.attributes.Entry = if (format == .json)
        .{ .mode = recorded_mode, .ownership = .own, .paths = own_list, .when = gate }
    else
        .{ .mode = recorded_mode, .jsonc = resolved.record_jsonc };
    try refuseCommentedAttrs(arena, io, repo_dir, trimmed, fields, attrs_diag);
    const source_text = if (format == .json) extracted else try std.mem.concat(arena, u8, &.{
        try headDirectiveLines(arena, format, "own", own_list),
        try gateLine(arena, format, gate),
        extracted,
    });
    if (std.fs.path.dirname(src_path)) |parent| {
        Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    try mox.apply.write.writeAtomic(io, src_path, source_text, mode);
    try recordAttrs(arena, io, repo_dir, home, live_path, fields, attrs_diag);

    return .{
        .outcome = .added,
        .src_path = src_path,
        .unowned_top = partial.unownedTopLevelCount(&live_doc, all_paths),
        .recorded_jsonc = resolved.record_jsonc,
    };
}

/// The head-directive lines declaring `list` under `keyword` (`own` or
/// `disown`), in the format's comment marker.
fn headDirectiveLines(
    arena: std.mem.Allocator,
    format: mox.source.format.Format,
    keyword: []const u8,
    list: []const []const u8,
) ![]const u8 {
    const marker = format.marker().?;
    var out: std.ArrayList(u8) = .empty;
    for (list) |raw| {
        try out.appendSlice(arena, marker);
        try out.appendSlice(arena, " mox: ");
        try out.appendSlice(arena, keyword);
        try out.append(arena, ' ');
        try out.appendSlice(arena, raw);
        try out.append(arena, '\n');
    }
    return out.toOwnedSlice(arena);
}

/// The whole-file gate line `<marker> mox: when <expr>` for a source head,
/// or nothing when no gate was requested. Placed directly after the
/// ownership directives, where the head pass recognizes it as the gate
/// candidate.
fn gateLine(
    arena: std.mem.Allocator,
    format: mox.source.format.Format,
    gate: ?[]const u8,
) ![]const u8 {
    const expr = gate orelse return "";
    const marker = format.marker().?;
    return std.fmt.allocPrint(arena, "{s} mox: when {s}\n", .{ marker, expr });
}

/// Take DISOWNED ownership of a live file: the whole live file minus the
/// declared paths' raw byte spans becomes the source (comments outside the
/// spans survive verbatim), prefixed with `mox: disown` head directives.
/// Every declared path must be present live: disowning nothing is a typo,
/// not a contract. `gate` behaves as in `addOwnFile`.
pub fn addDisownFile(
    arena: std.mem.Allocator,
    io: Io,
    repo_dir: []const u8,
    home: []const u8,
    live_path: []const u8,
    disown_raws: []const []const u8,
    gate: ?[]const u8,
    attrs_diag: ?*mox.source.attributes.Diag,
) !OwnResult {
    const lst = Io.Dir.cwd().statFile(io, live_path, .{ .follow_symlinks = false }) catch |e| switch (e) {
        error.FileNotFound => return .{ .outcome = .not_found },
        else => return e,
    };
    if (lst.kind == .directory) return .{ .outcome = .is_directory };
    // Refused BEFORE any open, exactly as addOwnFile.
    if (lst.kind != .file and lst.kind != .sym_link) return .{ .outcome = .not_regular };
    // Captured through the link, exactly as addOwnFile.
    const live_target = mox.apply.write.resolvePartialLive(arena, io, live_path) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DanglingLink => return .{ .outcome = .dangling_link },
    };
    const st = if (lst.kind == .sym_link)
        Io.Dir.cwd().statFile(io, live_target, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.FileNotFound => return .{ .outcome = .dangling_link },
            else => return e,
        }
    else
        lst;
    if (st.kind == .directory) return .{ .outcome = .is_directory };
    if (st.kind != .file) return .{ .outcome = .not_regular };

    const real = try realHomePair(arena, io, home, live_path);
    const trimmed = if (try mox.source.path.liveKeyUnderHome(arena, real.home, real.live_path)) |rel|
        rel
    else if (isHomeItself(real.live_path, real.home))
        return .{ .outcome = .is_home }
    else
        return .{ .outcome = .outside_home };
    if (mox.source.path.keyEscapes(trimmed)) return .{ .outcome = .outside_home };
    if (intoOverlayDir(trimmed)) return .{ .outcome = .into_overlay_dir };

    const src_path = try std.fs.path.join(arena, &.{ repo_dir, "src", trimmed });
    if (Io.Dir.cwd().access(io, src_path, .{})) |_| {
        return .{ .outcome = .already_managed, .src_path = src_path };
    } else |e| switch (e) {
        error.FileNotFound => {},
        else => return e,
    }

    const live = try Io.Dir.cwd().readFileAlloc(io, live_target, arena, .limited(64 * 1024 * 1024));
    const resolved = try resolveAddFormat(arena, io, repo_dir, trimmed, live, attrs_diag);
    const format = resolved.format orelse return .{ .outcome = .not_structured };

    const partial = mox.apply.partial;
    var bad_raw: []const u8 = "";
    const paths = parseOwnRaws(arena, disown_raws, &bad_raw) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidOwnPath => return .{ .outcome = .invalid_path, .detail = bad_raw },
    };

    if (try liveParseFailure(arena, format, live, live_path, home)) |why| return .{ .outcome = .extract_failed, .detail = why };
    var diag: partial.Diag = .{};
    const loc = partial.locateSpans(arena, format, live, paths, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .outcome = .extract_failed, .detail = try arena.dupe(u8, diag.text()) },
    };
    for (paths, loc.spans) |p, span| {
        if (span == null) {
            return .{
                .outcome = .extract_failed,
                .detail = try std.fmt.allocPrint(arena, "{s}: not present in the live file", .{p.raw}),
            };
        }
    }
    const body = try partial.textWithoutSpans(arena, format, live, loc);

    // The remainder must parse, define nothing under the declaration, and
    // reproduce the live owned complement exactly (canonical-byte), or the
    // capture is refused with nothing written.
    const doc = partial.OwnedDoc.parse(arena, format, body) catch {
        return .{ .outcome = .extract_failed, .detail = "extracted source does not parse" };
    };
    if (try partial.populatedDisownPath(arena, &doc, paths)) |spelled| {
        return .{
            .outcome = .extract_failed,
            .detail = try std.fmt.allocPrint(arena, "extracted source still defines {s}", .{spelled}),
        };
    }
    const live_doc = partial.OwnedDoc.parse(arena, format, live) catch {
        return .{ .outcome = .extract_failed, .detail = "live file does not parse" };
    };
    const want = try mox.apply.canonical.canonicalComplement(arena, &live_doc, paths);
    const got = try mox.apply.canonical.canonicalComplement(arena, &doc, paths);
    if (!std.mem.eql(u8, want, got)) {
        return .{ .outcome = .extract_failed, .detail = "extracted source does not reproduce the live owned content" };
    }

    // Round-trip gate: the extracted source must survive one dry patch
    // cycle against the very live file it was cut from -- splice the
    // disowned spans back in and run the full invariant. A source that
    // cannot re-apply is refused here, with nothing written, instead of
    // failing on every later apply.
    {
        var cyc_diag: partial.Diag = .{};
        const cycle: anyerror![]u8 = blk: {
            const cand = partial.replaceDisowned(arena, format, live, paths, body, &cyc_diag) catch |e| break :blk e;
            partial.verifyDisownInvariant(arena, format, live, cand, paths, body, &doc, &cyc_diag) catch |e| break :blk e;
            break :blk cand;
        };
        _ = cycle catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{
                .outcome = .extract_failed,
                .detail = try std.fmt.allocPrint(arena, "extracted source does not re-apply cleanly: {s}", .{cyc_diag.text()}),
            },
        };
    }

    const mode = mox.apply.write.modeOf(st.permissions);
    const recorded_mode: ?u32 = if (mode != 0o644 and mode != 0o755) mode else null;
    const fields: mox.source.attributes.Entry = if (format == .json)
        .{ .mode = recorded_mode, .ownership = .disown, .paths = disown_raws, .when = gate }
    else
        .{ .mode = recorded_mode, .jsonc = resolved.record_jsonc };
    try refuseCommentedAttrs(arena, io, repo_dir, trimmed, fields, attrs_diag);
    const source_text = if (format == .json) body else try std.mem.concat(arena, u8, &.{
        try headDirectiveLines(arena, format, "disown", disown_raws),
        try gateLine(arena, format, gate),
        body,
    });
    if (std.fs.path.dirname(src_path)) |parent| {
        Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    try mox.apply.write.writeAtomic(io, src_path, source_text, mode);
    try recordAttrs(arena, io, repo_dir, home, live_path, fields, attrs_diag);

    return .{ .outcome = .added, .src_path = src_path, .recorded_jsonc = resolved.record_jsonc };
}

/// Where and why the live file at `live_path` does not parse in `format`,
/// as fixed text: no byte of a live file is printed.
fn liveParseFailure(arena: std.mem.Allocator, format: mox.source.format.Format, live: []const u8, live_path: []const u8, home: []const u8) !?[]const u8 {
    return mox.compose.validate.liveFailure(arena, format, live, try std.fmt.allocPrint(arena, "live {f}", .{display.of(live_path, home)}));
}

fn parseOwnRaws(
    arena: std.mem.Allocator,
    raws: []const []const u8,
    bad: *[]const u8,
) error{ OutOfMemory, InvalidOwnPath }![]mox.source.tree.OwnPath {
    const out = try arena.alloc(mox.source.tree.OwnPath, raws.len);
    for (raws, out) |raw, *o| {
        const segments = mox.source.keypath.parse(arena, raw) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                bad.* = raw;
                return error.InvalidOwnPath;
            },
        };
        o.* = .{ .raw = raw, .segments = segments };
    }
    return out;
}

const Spec = struct {
    path: cli.Pos([]const u8, .{ .help = "live file, or directory with --recursive" }),
    recursive: cli.Flag(.{ .short = 'r', .help = "add every non-junk file under a directory" }),
    seed_once: cli.Flag(.{ .help = "seed the target once; never overwrite an existing one" }),
    force: cli.Flag(.{ .help = "add even if the path matches an ignore rule" }),
    own: cli.Opt([]const u8, .{ .value_name = "key-path", .help = "manage only this key-path of the live file (repeatable; single file only)" }),
    own_absent: cli.Opt([]const u8, .{ .value_name = "key-path", .help = "declare a key-path mox enforces as absent (repeatable; single file only)" }),
    disown: cli.Opt([]const u8, .{ .value_name = "key-path", .help = "manage the whole file except this key-path (repeatable; single file only)" }),
    gate: cli.Opt([]const u8, .{ .value_name = "axis-expr", .help = "gate the created partial source on this axis expression (single file only)" }),
    cleartext_secrets: cli.Flag(.{ .help = "add a file mox wrote a secret into as it is, value and all" }),
};

/// Every value the repeated `--<long>` option was given, in command-line
/// order. cli-zig options are last-wins; the `own` declaration is a list, so
/// the values are collected from the command's own argv (the Spec still
/// declares the option for parsing, help, and completion).
fn collectRepeated(alloc: std.mem.Allocator, argv: []const []const u8, long: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < argv.len) : (i += 1) {
        const t = argv[i];
        if (!std.mem.startsWith(u8, t, "--")) continue;
        const body = t[2..];
        if (std.mem.eql(u8, body, long)) {
            if (i + 1 < argv.len) {
                try out.append(alloc, argv[i + 1]);
                i += 1;
            }
        } else if (body.len > long.len and body[long.len] == '=' and std.mem.startsWith(u8, body, long)) {
            try out.append(alloc, body[long.len + 1 ..]);
        }
    }
    return out.toOwnedSlice(alloc);
}

fn run(ctx: *app.Ctx, a: cli.Args(Spec)) anyerror!u8 {
    if (try apply_cmd.attributesFailure(ctx, "mox add")) return 2;
    const context = ctx.context.?;
    if (!context.paths.home_named) {
        try ctx.err.writeAll("mox add: neither HOME nor USERPROFILE is set\n");
        return 1;
    }
    const home = context.paths.home;
    const live_path = edit.liveTarget(ctx.alloc, home, context.cwd, a.path) catch |e| switch (e) {
        error.OutOfMemory => return e,
        else => |f| return edit.reportTarget(ctx.err, "mox add", a.path, f),
    };
    // Every line naming this file names it the way a human reads it; the real
    // path is what gets captured.
    const shown = try display.alloc(ctx.alloc, live_path, home);

    // add mutates the repo (source file, attributes, coupling graph), so it
    // takes the single-writer lock like every other mutator.
    const lk = switch (try lock_mod.acquireForCommand(ctx, "add", 1)) {
        .lock => |l| l,
        .exit => |rc| return rc,
    };
    defer lk.release();
    const draft = (try state_cli.open(ctx, .{ .writes = false, .locked = true })) orelse return 2;

    if (!a.force) {
        const m_state = try mox.machine.state.capture(ctx.alloc, ctx.io, context.env, context.paths.repo_dir, context.paths.private_dir);
        var bindings_map = try mox.machine.bindings.fromMachineState(ctx.alloc, m_state);
        var live_ctx: mox.dsl.resolver.Resolver.Live = m_state.liveResolver(&bindings_map);
        var bindings: mox.dsl.resolver.Resolver = .{ .live = &live_ctx };
        const ruleset = try mox.source.ignore.load.load(ctx.alloc, ctx.io, context.paths.repo_dir, &bindings, &m_state);
        const rel = try mox.source.path.liveKeyRelToHome(ctx.alloc, home, live_path);
        const is_dir = if (Io.Dir.cwd().statFile(ctx.io, live_path, .{ .follow_symlinks = false })) |st|
            st.kind == .directory
        else |_|
            false;
        if (ruleset.isPathIgnored(rel, is_dir)) {
            try ctx.err.print("mox add: {s} matches an ignore rule; use --force to add it anyway\n", .{rel});
            return 1;
        }
    }

    // Recursion is a mode of this command, not a command of its own:
    // `--seed-once` means the same thing per file either way, and the options
    // naming a key path inside one file are refused by the declared conflict
    // before this body runs. `--force` was already applied to the named path
    // by the ignore check above, and stops there -- see `runRecursive`.
    if (a.recursive) return addtree.runRecursive(ctx, live_path, a.seed_once, if (a.cleartext_secrets) null else draft);
    // Only an add that owns part of the file captures it through a link.
    const through = (try collectRepeated(ctx.alloc, ctx.argv, "own")).len + (try collectRepeated(ctx.alloc, ctx.argv, "own-absent")).len + (try collectRepeated(ctx.alloc, ctx.argv, "disown")).len > 0;
    if (!a.cleartext_secrets and try refusedForSecret(ctx, draft, live_path, through)) {
        try ctx.err.writeAll("mox add: nothing was added\n");
        return 1;
    }

    // `--disown` vs `--own`/`--own-absent`, and `--gate`'s dependency on one
    // of them, are declared on the command (see `command` below) and refused
    // by the parser before this body runs.
    const own_raws = try collectRepeated(ctx.alloc, ctx.argv, "own");
    const absent_raws = try collectRepeated(ctx.alloc, ctx.argv, "own-absent");
    const disown_raws = try collectRepeated(ctx.alloc, ctx.argv, "disown");
    // The gate is written into the created source head, so a malformed
    // expression must be refused here, not discovered on the next walk.
    if (a.gate) |expr| {
        const parsed = mox.dsl.axis.parseString(ctx.alloc, expr) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try ctx.err.print("mox add: --gate: cannot parse `{s}`: {s}\n", .{ expr, @errorName(e) });
                return 1;
            },
        };
        // A gate that does not hold here means the file the user is looking
        // at right now will be skipped by the next apply -- usually a typo
        // or an unbound axis. Warn; the add itself still proceeds.
        const m_state = try mox.machine.state.capture(ctx.alloc, ctx.io, context.env, context.paths.repo_dir, context.paths.private_dir);
        var bindings_map = try mox.machine.bindings.fromMachineState(ctx.alloc, m_state);
        var live_ctx: mox.dsl.resolver.Resolver.Live = m_state.liveResolver(&bindings_map);
        var bindings: mox.dsl.resolver.Resolver = .{ .live = &live_ctx };
        if (!mox.dsl.axis.evaluate(parsed, &bindings)) {
            try ctx.err.print("mox add: warning: gate `{s}` does not hold on this machine; the file will not apply here until the axis is bound\n", .{expr});
        }
    }
    if (own_raws.len > 0 or absent_raws.len > 0 or disown_raws.len > 0) {
        if (disown_raws.len > 0) return runDisown(ctx, home, live_path, disown_raws, a.gate);
        return runOwn(ctx, home, live_path, own_raws, absent_raws, a.gate);
    }

    var attrs_diag: mox.source.attributes.Diag = .{};
    const result = addFile(ctx.alloc, ctx.io, context.paths.repo_dir, home, live_path, a.seed_once, &attrs_diag) catch |e| switch (e) {
        error.UnknownAttributeKey,
        error.InvalidAttributeValue,
        error.AttributesHaveComments,
        => {
            try ctx.err.print("mox add: attributes.toml: {s}: {s}\n", .{
                attrs_diag.capture() orelse "?", mox.source.attributes.diagText(e),
            });
            return 1;
        },
        else => return e,
    };
    switch (result.outcome) {
        .added => {
            try ctx.out.print("Added {s} -> {f}\n", .{ shown, display.of(result.src_path, home) });
            try noteCaptured(ctx, shown, result);
            if (mox.source.ignore.load.looksLikeSecret(std.fs.path.basename(live_path))) {
                try ctx.out.print("  note: {s} looks like a secret and will be committed\n", .{shown});
            }
            // Rebuild the coupling graph so the new file's tokens can couple
            // with existing sources on the next commit.
            buildInitialCoupling(ctx, "add");
            return 0;
        },
        .not_found => {
            try ctx.err.print("mox add: {s}: not found\n", .{shown});
            return 1;
        },
        .outside_home => {
            try ctx.err.print("mox add: {s}: outside HOME ({s})\n", .{ shown, home });
            return 1;
        },
        .is_home => {
            try ctx.err.writeAll("mox add: cannot add HOME itself\n");
            return 1;
        },
        .is_directory => {
            try ctx.err.print("mox add: {s}: is a directory (use --recursive to add its contents)\n", .{shown});
            return 1;
        },
        .not_regular => {
            try ctx.err.print("mox add: {s}: not a regular file\n", .{shown});
            return 1;
        },
        .already_managed => {
            try ctx.err.print("mox add: {s}: already managed (source at {f})\n", .{ shown, display.of(result.src_path, home) });
            return 1;
        },
        .into_overlay_dir => {
            try ctx.err.print("mox add: {s}: sits in a '.d/' overlay directory, which mox reserves for axis overlays\n", .{shown});
            return 1;
        },
        .partial_target => {
            try ctx.err.print("mox add: {s}: partially owned (its source head declares ownership); edit the source, or remove the declaration first\n", .{shown});
            return 1;
        },
    }
}

/// Say why a `.json` capture was recorded as jsonc.
/// What a capture tells about the format it recorded: a `.json` file with
/// comments recorded as JSONC, or one that is not strict JSON.
pub fn noteCaptured(ctx: *app.Ctx, shown: []const u8, result: Result) !void {
    if (result.recorded_jsonc) try noteJsonc(ctx, shown);
    if (result.not_parsed) |why| {
        if (result.format == .json) {
            try ctx.err.print("mox add: {s}: warning: not strict JSON ({s}); apply refuses it until it parses\n", .{ shown, why });
        } else try ctx.err.print("mox add: {s}: warning: does not parse as {s} ({s}); apply refuses it until it parses\n", .{ shown, @tagName(result.format.?), why });
    }
}

fn noteJsonc(ctx: *app.Ctx, shown: []const u8) !void {
    try ctx.err.print("mox add: {s}: it has comments, so format = \"jsonc\" is recorded for it in .mox/attributes.toml\n", .{shown});
}

/// The `mox add --own` flow: extract, validate, record, report.
fn runOwn(
    ctx: *app.Ctx,
    home: []const u8,
    live_path: []const u8,
    own_raws: []const []const u8,
    absent_raws: []const []const u8,
    gate: ?[]const u8,
) anyerror!u8 {
    const context = ctx.context.?;
    var attrs_diag: mox.source.attributes.Diag = .{};
    const shown = try display.alloc(ctx.alloc, live_path, home);
    const r = addOwnFile(ctx.alloc, ctx.io, context.paths.repo_dir, home, live_path, own_raws, absent_raws, gate, &attrs_diag) catch |e| switch (e) {
        error.UnknownAttributeKey,
        error.InvalidAttributeValue,
        error.AttributesHaveComments,
        => {
            try ctx.err.print("mox add: attributes.toml: {s}: {s}\n", .{
                attrs_diag.capture() orelse "?", mox.source.attributes.diagText(e),
            });
            return 1;
        },
        else => return e,
    };
    switch (r.outcome) {
        .added => {
            try ctx.out.print("Added {s} -> {f} (own: {d} key-path(s))\n", .{ shown, display.of(r.src_path, home), own_raws.len + absent_raws.len });
            if (r.recorded_jsonc) try noteJsonc(ctx, shown);
            if (r.unowned_top > 0) {
                try ctx.out.print("  {d} top-level live entr{s} remain{s} unowned (the program's region)\n", .{
                    r.unowned_top,
                    @as([]const u8, if (r.unowned_top == 1) "y" else "ies"),
                    @as([]const u8, if (r.unowned_top == 1) "s" else ""),
                });
            }
            buildInitialCoupling(ctx, "add");
            return 0;
        },
        .not_found => {
            try ctx.err.print("mox add: {s}: not found\n", .{shown});
            return 1;
        },
        .outside_home => {
            try ctx.err.print("mox add: {s}: outside HOME ({s})\n", .{ shown, home });
            return 1;
        },
        .is_home => {
            try ctx.err.writeAll("mox add: cannot add HOME itself\n");
            return 1;
        },
        .is_directory => {
            try ctx.err.print("mox add: {s}: is a directory\n", .{shown});
            return 1;
        },
        .not_regular => {
            try ctx.err.print("mox add: {s}: not a regular file\n", .{shown});
            return 1;
        },
        .dangling_link => {
            try ctx.err.print("mox add: {s}: live path is a dangling symlink; fix or remove the link\n", .{shown});
            return 1;
        },
        .already_managed => {
            try ctx.err.print("mox add: {s}: already managed (source at {f})\n", .{ shown, display.of(r.src_path, home) });
            return 1;
        },
        .into_overlay_dir => {
            try ctx.err.print("mox add: {s}: sits in a '.d/' overlay directory, which mox reserves for axis overlays\n", .{shown});
            return 1;
        },
        .not_structured => {
            try ctx.err.print("mox add: {s}: --own requires a structured target (toml/json/yaml/ini/gitconfig)\n", .{shown});
            return 1;
        },
        .invalid_path => {
            try ctx.err.print("mox add: {s}: own path does not parse as a dotted key path\n", .{r.detail});
            return 1;
        },
        .extract_failed => {
            try ctx.err.print("mox add: {s}: cannot extract the declared paths: {s}\n", .{ shown, r.detail });
            return 1;
        },
    }
}

/// The `mox add --disown` flow: extract the complement, validate, report.
fn runDisown(
    ctx: *app.Ctx,
    home: []const u8,
    live_path: []const u8,
    disown_raws: []const []const u8,
    gate: ?[]const u8,
) anyerror!u8 {
    const context = ctx.context.?;
    var attrs_diag: mox.source.attributes.Diag = .{};
    const shown = try display.alloc(ctx.alloc, live_path, home);
    const r = addDisownFile(ctx.alloc, ctx.io, context.paths.repo_dir, home, live_path, disown_raws, gate, &attrs_diag) catch |e| switch (e) {
        error.UnknownAttributeKey,
        error.InvalidAttributeValue,
        error.AttributesHaveComments,
        => {
            try ctx.err.print("mox add: attributes.toml: {s}: {s}\n", .{
                attrs_diag.capture() orelse "?", mox.source.attributes.diagText(e),
            });
            return 1;
        },
        else => return e,
    };
    switch (r.outcome) {
        .added => {
            try ctx.out.print("Added {s} -> {f} (disown: {d} key-path(s) left to the program)\n", .{ shown, display.of(r.src_path, home), disown_raws.len });
            if (r.recorded_jsonc) try noteJsonc(ctx, shown);
            buildInitialCoupling(ctx, "add");
            return 0;
        },
        .not_found => {
            try ctx.err.print("mox add: {s}: not found\n", .{shown});
            return 1;
        },
        .outside_home => {
            try ctx.err.print("mox add: {s}: outside HOME ({s})\n", .{ shown, home });
            return 1;
        },
        .is_home => {
            try ctx.err.writeAll("mox add: cannot add HOME itself\n");
            return 1;
        },
        .is_directory => {
            try ctx.err.print("mox add: {s}: is a directory\n", .{shown});
            return 1;
        },
        .not_regular => {
            try ctx.err.print("mox add: {s}: not a regular file\n", .{shown});
            return 1;
        },
        .dangling_link => {
            try ctx.err.print("mox add: {s}: live path is a dangling symlink; fix or remove the link\n", .{shown});
            return 1;
        },
        .already_managed => {
            try ctx.err.print("mox add: {s}: already managed (source at {f})\n", .{ shown, display.of(r.src_path, home) });
            return 1;
        },
        .into_overlay_dir => {
            try ctx.err.print("mox add: {s}: sits in a '.d/' overlay directory, which mox reserves for axis overlays\n", .{shown});
            return 1;
        },
        .not_structured => {
            try ctx.err.print("mox add: {s}: --disown requires a structured target (toml/json/yaml/ini/gitconfig)\n", .{shown});
            return 1;
        },
        .invalid_path => {
            try ctx.err.print("mox add: {s}: disown path does not parse as a dotted key path\n", .{r.detail});
            return 1;
        },
        .extract_failed => {
            try ctx.err.print("mox add: {s}: cannot extract the owned complement: {s}\n", .{ shown, r.detail });
            return 1;
        },
    }
}

/// Which lines of a file mox wrote a secret into would carry a secret into
/// the repo: each paired with a secret line's shape whose slot holds
/// something, and each paired with nothing, edited or added since. Null
/// when mox wrote no secret into it, or none is left.
pub const SecretLines = struct {
    secret: []const usize,
    edited: []const usize,
    /// mox kept no outline to tell its lines apart.
    no_outline: bool = false,
};

pub fn secretLinesOf(arena: std.mem.Allocator, st: *mox.state.Draft, live: []const u8, content: []const u8) !?SecretLines {
    if (!try st.wroteSecret(live)) return null;
    const m = try st.provenance(live);
    const outline = (if (m) |mm| mm.outline else null) orelse return .{ .secret = &.{}, .edited = &.{}, .no_outline = true };
    const shapes = mox.provenance.shapes;
    const lines = try mox.diff.lines.splitLines(arena, content);
    const p = try shapes.pair(arena, outline, lines);
    var secret: std.ArrayList(usize) = .empty;
    var edited: std.ArrayList(usize) = .empty;
    for (lines, p.entry_of, 1..) |l, e, n| {
        const i = e orelse {
            try edited.append(arena, n);
            continue;
        };
        switch (outline[i]) {
            .line => {},
            .shape => |sh| {
                var spans: std.ArrayList(shapes.Span) = .empty;
                _ = try shapes.match(arena, sh, l, &spans);
                for (spans.items) |sp| if (sp.end > sp.start) {
                    try secret.append(arena, n);
                    break;
                };
            },
        }
    }
    if (secret.items.len == 0 and edited.items.len == 0) return null;
    return .{ .secret = secret.items, .edited = edited.items };
}

/// Refuse to add `live` when it would carry a secret mox wrote into the
/// repo, naming its lines by number only, or when it is a link not vouched
/// for as one no secret built (`Draft.linkNotKept`), whatever it points to
/// now: mox keeps nothing to tell a re-point from the link it planted. The
/// records of every path that names the same link or file judge it (the
/// identity rule), however `live` is spelled. A live symlink is judged as a
/// link, never by the file it points to, unless `through`: an add that
/// captures that file through the link, which the records of every path
/// naming that file judge. A path whose source exists is left for `addFile`
/// to report as managed.
pub fn refusedForSecret(ctx: *app.Ctx, st: *mox.state.Draft, live: []const u8, through: bool) !bool {
    const home = ctx.context.?.paths.home;
    const rel = try mox.source.path.liveKeyRelToHome(ctx.alloc, home, live);
    if (Io.Dir.cwd().access(ctx.io, try std.fs.path.join(ctx.alloc, &.{ ctx.context.?.paths.repo_dir, "src", rel }), .{})) |_| return false else |_| {}
    switch (mox.apply.applied.inspectSymSite(ctx.io, ctx.alloc, live)) {
        .absent, .directory => return false,
        .symlink => if (try st.linkNotKept(live)) |why| {
            try ctx.err.print("mox add: {f}: ", .{display.of(live, home)});
            if (why.at) |at| try mox.apply.snapshot.writeAliasReason(ctx.err, why.why, display.of(at, home)) else try ctx.err.writeAll(switch (why.why) {
                .secret => "mox planted a link here from a secret",
                .secret_target => "its target is one mox planted from a secret",
                .unmarked => "an earlier mox recorded a link here without saying whether a secret built it",
                .unmarked_residue => "an earlier mox kept a link here without saying whether a secret built it",
            });
            try ctx.err.writeAll(", so adding it could put the value in the repo. Write its source with the secret's reference, or pass --cleartext-secrets to add it as it is\n");
            return true;
        } else if (!through) return false,
        .other => {},
    }
    if (mox.apply.write.guardLiveRead(ctx.io, live) != .readable) return false;
    const key = for (try st.fileRecordPaths(live, through)) |k| {
        if (try st.wroteSecret(k)) break k;
    } else return false;
    const content = Io.Dir.cwd().readFileAlloc(ctx.io, live, ctx.alloc, .limited(64 * 1024 * 1024)) catch |e| {
        try ctx.err.print("mox add: {f}: mox wrote a secret into this file, and it cannot be read to tell whether one is left: {s}\n", .{ display.of(live, home), @errorName(e) });
        return true;
    };
    const found = (try secretLinesOf(ctx.alloc, st, key, content)) orelse return false;
    const w = ctx.err;
    try w.print("mox add: {f}: mox wrote a secret into this file, so adding it would put the value in the repo", .{display.of(live, home)});
    if (found.no_outline) {
        try w.writeAll("; mox kept no outline to tell which lines hold it");
    } else {
        if (found.secret.len > 0) {
            try w.writeAll("; line");
            try writeRanges(w, found.secret);
            try w.writeAll(if (found.secret.len > 1) " hold a secret mox wrote" else " holds a secret mox wrote");
        }
        if (found.edited.len > 0) {
            try w.writeAll("; line");
            try writeRanges(w, found.edited);
            try w.writeAll(" changed since mox wrote it and may hold one");
        }
    }
    try w.writeAll(". Write its source with the secret's reference, or pass --cleartext-secrets to add it as it is\n");
    return true;
}

/// ` 2, 5-7` for 2, 5, 6, 7, with `s` after "line" for more than one line.
fn writeRanges(w: *Io.Writer, ns: []const usize) !void {
    if (ns.len > 1) try w.writeAll("s");
    var i: usize = 0;
    while (i < ns.len) {
        var j = i;
        while (j + 1 < ns.len and ns[j + 1] == ns[j] + 1) j += 1;
        try w.writeAll(if (i == 0) " " else ", ");
        if (j == i) try w.print("{d}", .{ns[i]}) else try w.print("{d}-{d}", .{ ns[i], ns[j] });
        i = j + 1;
    }
}

pub const command = app.command(Spec, .{
    .name = "add",
    .summary = "Start managing a live file, or a whole directory with -r",
    .usage = "mox add [-r] [--seed-once] [--force] [--cleartext-secrets] [--own <key-path>]... [--own-absent <key-path>]... [--disown <key-path>]... [--gate <axis-expr>] <path>",
    .group = .general,
    .needs_context = true,
    .conflicts = &.{
        .{
            .any_of = &.{"recursive"},
            .with = &.{ "own", "own_absent", "disown", "gate" },
            .why = "a key path names one file",
        },
        .{
            .any_of = &.{"disown"},
            .with = &.{ "own", "own_absent" },
            .why = "own and disown are exclusive per file",
        },
        .{
            .any_of = &.{"seed_once"},
            .with = &.{ "own", "own_absent", "disown" },
            .why = "a seed-once target is never re-composed",
        },
    },
    .requires = &.{.{
        .field = "gate",
        .any_of = &.{ "own", "own_absent", "disown" },
        .why = "it gates the created partial source",
    }},
}, run);

const testing = std.testing;

test "addFile: a directory is rejected with is_directory, not a raw error" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const home = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    const repo = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    try tmp.dir.createDirPath(io, "home/adir");
    const adir = try std.fs.path.join(a, &.{ home, "adir" });

    const r = try addFile(a, io, repo, home, adir, false, null);
    try testing.expectEqual(Outcome.is_directory, r.outcome);

    // A regular file under home still adds.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zshrc", .data = "x\n" });
    const afile = try std.fs.path.join(a, &.{ home, ".zshrc" });
    const ok = try addFile(a, io, repo, home, afile, false, null);
    try testing.expectEqual(Outcome.added, ok.outcome);
}

test "addFile: a sibling dir sharing a home prefix is outside_home, not mis-keyed" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    // home is `.../me`; `.../meadow` merely shares the `me` prefix and must not
    // be treated as under home (a raw startsWith would wrongly accept it).
    const home = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "me" });
    const repo = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "repo" });
    try tmp.dir.createDirPath(io, "meadow");
    try tmp.dir.writeFile(io, .{ .sub_path = "meadow/x", .data = "hi\n" });
    const sibling = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "meadow", "x" });

    const r = try addFile(a, io, repo, home, sibling, false, null);
    try testing.expectEqual(Outcome.outside_home, r.outcome);
}

test "addFile: a symlinked HOME does not refuse a live path given via the real directory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const repo = try std.fs.path.join(a, &.{ root, "repo" });
    try tmp.dir.createDirPath(io, "realhome");
    try tmp.dir.writeFile(io, .{ .sub_path = "realhome/.zshrc", .data = "x\n" });
    try tmp.dir.symLink(io, "realhome", "linkhome", .{ .is_directory = true });

    // HOME is configured as the symlink; the live path is given through the
    // REAL directory (as a shell with symlinks resolved might report it). A
    // byte-prefix check sees two different strings and wrongly refuses.
    const home = try std.fs.path.join(a, &.{ root, "linkhome" });
    const live = try std.fs.path.join(a, &.{ root, "realhome", ".zshrc" });

    const r = try addFile(a, io, repo, home, live, false, null);
    try testing.expectEqual(Outcome.added, r.outcome);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ repo, "src", ".zshrc" }), r.src_path);
}

test "addFile: a '..' path that escapes the source tree is refused" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const root = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path });
    const home = try std.fs.path.join(a, &.{ root, "home" });
    const repo = try std.fs.path.join(a, &.{ root, "repo" });
    // A real file OUTSIDE home, reachable from home only via `..`. home must
    // exist for the kernel to resolve the `..` back down to root/secret.
    try tmp.dir.createDirPath(io, "home");
    try tmp.dir.writeFile(io, .{ .sub_path = "secret", .data = "outside\n" });
    const escape = try std.fs.path.join(a, &.{ home, "..", "secret" });

    // The path stats fine (it resolves to root/secret), but its derived key
    // carries `..` and must be refused rather than captured outside src/.
    const r = try addFile(a, io, repo, home, escape, false, null);
    try testing.expectEqual(Outcome.outside_home, r.outcome);
}

const builtin = @import("builtin");

fn chmod(path: []const u8, mode: u32) void {
    var zbuf: [4096]u8 = undefined;
    @memcpy(zbuf[0..path.len], path);
    zbuf[path.len] = 0;
    _ = std.c.chmod(@ptrCast(&zbuf), @intCast(mode));
}

test "addFile: a restrictive mode is recorded in attributes; 0644/0755 are not" {
    // The captured mode comes from the live file's native bits; a filesystem
    // without them cannot express 0600/0755 and there is nothing to record.
    if (builtin.os.tag == .windows) return error.SkipZigTest;

    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const home = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    const repo = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "repo" });

    // A 0600 live file: its mode is recorded.
    try tmp.dir.createDirPath(io, "home/.ssh");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.ssh/config", .data = "Host x\n" });
    const priv = try std.fs.path.join(a, &.{ home, ".ssh", "config" });
    chmod(priv, 0o600);
    try testing.expectEqual(Outcome.added, (try addFile(a, io, repo, home, priv, false, null)).outcome);

    // A 0755 live file: git+stat carry it, so nothing is recorded.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/tool", .data = "#!/bin/sh\n" });
    const tool = try std.fs.path.join(a, &.{ home, "tool" });
    chmod(tool, 0o755);
    try testing.expectEqual(Outcome.added, (try addFile(a, io, repo, home, tool, false, null)).outcome);

    // A 0644 live file: nothing to record.
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zshrc", .data = "x\n" });
    const rc = try std.fs.path.join(a, &.{ home, ".zshrc" });
    chmod(rc, 0o644);
    try testing.expectEqual(Outcome.added, (try addFile(a, io, repo, home, rc, false, null)).outcome);

    var attrs = try mox.source.attributes.load(a, io, repo);
    try testing.expectEqual(@as(u32, 0o600), attrs.mode(".ssh/config").?);
    try testing.expect(attrs.mode("tool") == null);
    try testing.expect(attrs.mode(".zshrc") == null);
}

test "addFile: --seed-once records seed_once; a plain add does not" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cwd = try std.process.currentPathAlloc(io, a);
    const home = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "home" });
    const repo = try std.fs.path.join(a, &.{ cwd, ".zig-cache", "tmp", &tmp.sub_path, "repo" });

    try tmp.dir.createDirPath(io, "home/.config");
    try tmp.dir.writeFile(io, .{ .sub_path = "home/.config/app.local", .data = "x\n" });
    const seeded = try std.fs.path.join(a, &.{ home, ".config", "app.local" });
    try testing.expectEqual(Outcome.added, (try addFile(a, io, repo, home, seeded, true, null)).outcome);

    try tmp.dir.writeFile(io, .{ .sub_path = "home/.zshrc", .data = "x\n" });
    const plain = try std.fs.path.join(a, &.{ home, ".zshrc" });
    try testing.expectEqual(Outcome.added, (try addFile(a, io, repo, home, plain, false, null)).outcome);

    var attrs = try mox.source.attributes.load(a, io, repo);
    try testing.expect(attrs.seedOnce(".config/app.local"));
    try testing.expect(!attrs.seedOnce(".zshrc"));
}

/// Rebuild and persist the coupling graph over every base source file, keyed by
/// absolute path (matching how `mox commit` and `mox doctor` build it).
/// `cmd_name` names the calling command for the warning
/// line, since both share this rebuild. A failure never aborts the calling
/// command -- the file is already added -- but it must not be silent: a
/// stale coupling graph means a later rename prompts forever for a file
/// that no longer needs it.
pub fn buildInitialCoupling(ctx: *app.Ctx, cmd_name: []const u8) void {
    buildInitialCouplingImpl(ctx) catch |e| {
        ctx.err.print("mox {s}: coupling graph not updated: {s}\n", .{ cmd_name, @errorName(e) }) catch {};
    };
}

fn buildInitialCouplingImpl(ctx: *app.Ctx) !void {
    const context = ctx.context.?;
    const src_dir = try std.fs.path.join(ctx.alloc, &.{ context.paths.repo_dir, "src" });
    const tree = mox.source.tree.walk(ctx.alloc, ctx.io, src_dir, "") catch return;
    var inputs: std.ArrayList(mox.coupling.index.FileInput) = .empty;
    for (tree.files) |file| {
        if (!file.has_base or file.source_base_abs.len == 0) continue;
        // A symlink target / seed-once body is never token-synced, so keep it
        // out of the coupling graph entirely (matches doctor's rescanCoupling).
        if (file.is_symlink or file.create_once) continue;
        const content = Io.Dir.cwd().readFileAlloc(ctx.io, file.source_base_abs, ctx.alloc, .limited(64 * 1024 * 1024)) catch continue;
        try inputs.append(ctx.alloc, .{ .id = file.source_base_abs, .content = content });
    }
    var g = try mox.coupling.index.build(ctx.alloc, inputs.items);
    const coupling_dir = try std.fs.path.join(ctx.alloc, &.{ context.paths.state_dir, "coupling" });
    try mox.coupling.store.saveGraph(ctx.alloc, ctx.io, coupling_dir, &g);
}
