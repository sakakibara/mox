const std = @import("std");

const tuple_mod = @import("tuple.zig");
const path_mod = @import("path.zig");
const junk = @import("junk.zig");
const dirent = @import("dirent.zig");
const attributes = @import("attributes.zig");
const keypath = @import("keypath.zig");
const format_mod = @import("format.zig");
const head = @import("head.zig");
const dsl = @import("../dsl/root.zig");
const partial = @import("../apply/partial.zig");

const Io = std.Io;

/// Head reads are bounded to the leading region: only a base file's leading
/// comment block carries head directives, so the walk reads at most this
/// many bytes per base instead of whole files. A leading block exceeding the
/// bound is unsupported -- a directive past it is not recognized -- which at
/// 64KiB of leading comments is absurd in practice. The generator probe on
/// an ownership-declaring base sees the same bounded prefix.
pub const max_head_bytes: usize = 64 * 1024;

/// An axis tuple like `os=darwin+profile=work`. Each entry is a (name, value) pair.
pub const AxisTuple = struct {
    /// Sorted by axis name for stable comparison.
    pairs: []const Pair,

    pub const Pair = struct {
        name: []const u8,
        value: []const u8,
    };

    /// True if this tuple is empty (universal -- no axis constraints).
    pub fn isUniversal(self: AxisTuple) bool {
        return self.pairs.len == 0;
    }

    /// Canonical total order: lexicographic on the (name, value) pair sequence
    /// (pairs are already name-sorted), then by pair count. Distinct tuples
    /// never compare equal, so overlay selection and structured-merge folding
    /// are a function of the source tree, not of filesystem iteration order.
    pub fn canonicalLess(a: AxisTuple, b: AxisTuple) bool {
        const n = @min(a.pairs.len, b.pairs.len);
        for (0..n) |i| {
            switch (std.mem.order(u8, a.pairs[i].name, b.pairs[i].name)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
            switch (std.mem.order(u8, a.pairs[i].value, b.pairs[i].value)) {
                .lt => return true,
                .gt => return false,
                .eq => {},
            }
        }
        return a.pairs.len < b.pairs.len;
    }
};

/// One overlay file in a `.d/` directory, named by axis tuple: a layer of a
/// Category A/C file, or an alternative link target of a symlink.
pub const Overlay = struct {
    /// Filesystem path to the overlay file.
    path: []const u8,
    /// Parsed axis tuple from the filename, with a trailing extension stripped
    /// (`os=darwin.toml` -> `os=darwin`).
    tuple: AxisTuple,
    /// Tuple from the VERBATIM filename, set only when the filename carries
    /// something the extension heuristic treats as an extension. An axis value
    /// may itself contain a dot (a `hostname` value is the full dotted name,
    /// and every macOS hostname ends in `.local`), so the filename is also a
    /// candidate tuple in its own right -- and the one that wins, since it is
    /// what was actually written.
    exact_tuple: ?AxisTuple = null,
};

/// One alternative link target of a symlink source: its base, or one of its
/// axis overlays, each a whole target of its own.
pub const LinkAlternative = struct {
    /// The file holding this alternative's text.
    path: []const u8,
    /// The overlay this alternative is, or null for the base.
    overlay: ?Overlay = null,
};

/// One fragment file inside a region directory (Category B).
pub const Fragment = struct {
    /// Filesystem path to the fragment file.
    path: []const u8,
    /// Parsed axis tuple from the filename, with a trailing extension stripped
    /// (`darwin.sh` -> `os=darwin`).
    tuple: AxisTuple,
    /// Tuple from the VERBATIM filename, set only when the filename carries
    /// something `fragmentStem` treats as an extension. An axis value may
    /// itself contain a dot (a `hostname` value is the full dotted name, and
    /// every macOS hostname ends in `.local`), so the filename is also a
    /// candidate value in its own right -- and the one that wins, since it is
    /// what the value was written as.
    exact_tuple: ?AxisTuple = null,
};

/// One region directory inside a `.d/` (Category B).
pub const Region = struct {
    /// Region name (the directory's basename).
    name: []const u8,
    /// Filesystem path to the region directory.
    path: []const u8,
    /// Fragments inside this region.
    fragments: []const Fragment,
};

/// One declared partial-ownership key-path, parsed at walk time so every
/// consumer works from decoded segments rather than re-splitting the string.
pub const OwnPath = struct {
    /// The declaration exactly as written in the source head directive.
    raw: []const u8,
    /// Decoded segments: quotes stripped, escapes resolved.
    segments: []const []const u8,
};

/// Names the target (and offending `own` path) when the walk rejects a head
/// declaration. Fixed-size like `cli.scope.Diag`: no allocation on the
/// error path.
pub const Diag = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    pub fn set(self: *Diag, text: []const u8) void {
        const n = @min(text.len, self.buf.len);
        @memcpy(self.buf[0..n], text[0..n]);
        self.len = n;
    }

    pub fn capture(self: *const Diag) ?[]const u8 {
        return if (self.len == 0) null else self.buf[0..self.len];
    }
};

/// One managed file in the source tree.
pub const ManagedFile = struct {
    /// Path within `src/`, e.g. `src/.zshrc` or `src/.config/nvim/init.lua`.
    source_base_path: []const u8,
    /// Absolute on-disk path of the base file. Empty when `has_base` is false.
    source_base_abs: []const u8,
    /// Absolute path of the key in its source root, whether or not a base
    /// sits there, so `<key_abs>.d/` is the key's own `.d/`; overlays and
    /// regions the private layer adds sit under the private root instead.
    /// Empty when the file was constructed directly (not via `walk`).
    key_abs: []const u8 = "",
    /// Resolved live path, e.g. `/home/me/.zshrc`.
    live_path: []const u8,
    /// True if a base file exists at `source_base_path`. False indicates
    /// whole-file axis gating (only overlays in `.d/`).
    has_base: bool,
    /// Direct axis-named overlays inside `.d/` (Cat A/C).
    overlays: []const Overlay,
    /// Region subdirectories inside `.d/` (Cat B).
    regions: []const Region,
    /// Mox repo root (parent of the walked `src/` dir). Used to resolve
    /// repo-relative paths in directives like `# mox: for entry in
    /// "data/abbreviations.toml"`. Empty when the file was constructed
    /// directly (not via `walk`).
    repo_dir: []const u8 = "",
    /// Root of the private layer, stamped by `private.layer.merge` on every
    /// merged file. Non-empty means repo-relative loop data sources are
    /// looked up here first (private shadows repo), matching `mox data`.
    /// Empty when there is no private layer.
    private_dir: []const u8 = "",
    /// Unix file mode to apply to the materialized live file. The native
    /// on-disk mode of the source file (git round-trips 0o755/0o644 across a
    /// clone), overridden by `.mox/attributes.toml` for the modes git cannot
    /// carry (0o600/0o444). Default 0o644.
    mode: u32 = 0o644,
    /// True when `mode` came from an explicit `.mox/attributes.toml` entry
    /// rather than the source's on-disk bits. Only an explicit mode is enforced
    /// on an already-current live file; a default (stat-derived) mode is not, so
    /// apply never re-loosens a file the user hardened by hand.
    mode_explicit: bool = false,
    /// True when this is a regular source file whose composed content is a
    /// symlink target. Apply creates a symlink at `live_path` pointing to that
    /// target instead of writing the content. The intent is recorded as
    /// `symlink = true` in `.mox/attributes.toml`, not a filename prefix.
    is_symlink: bool = false,
    /// True when the target is recorded as seed-once in `.mox/attributes.toml`.
    /// Apply writes the composed content only when the live path does not yet
    /// exist; an existing live file is left untouched and never becomes a drift
    /// candidate. Seed-once semantics for files the user edits after first
    /// creation (e.g. a machine-local config skeleton).
    create_once: bool = false,
    /// Ownership mode from the base file's head directives: `.own` manages
    /// only the declared subtrees, `.disown` manages the whole file EXCEPT
    /// them. `.none` is a whole-file managed target.
    ownership: head.Ownership = .none,
    /// The declared key-paths (`own` or `disown` lines in the leading
    /// comment block), parsed and validated by the walk. Empty exactly when
    /// `ownership` is `.none`. Non-empty only on structured base targets
    /// that are neither symlink, seed-once, nor generator sources; the walk
    /// rejects the rest.
    own_paths: []const OwnPath = &.{},
    /// Validation-hook argv from the base head's `check` directive: a
    /// repo-relative executable and its arguments, run against a candidate
    /// partial write before it lands. Empty means no hook.
    check_argv: []const []const u8 = &.{},
    /// Non-empty when the base head carries a directive-looking line the
    /// walk cannot honor (an unstructured target), or the target's
    /// `.mox/attributes.toml` entry breaks the schema: the walk continues,
    /// and each command reports this file as its own error instead of
    /// aborting the whole run.
    head_error: []const u8 = "",
    /// True when `head_error` is a malformed declaration in an attributes
    /// file, which a read-only command reports as a refusal.
    head_error_attrs: bool = false,
    /// The structured format, and for the JSON family the dialect, resolved
    /// by the walk from the target key and its `format` attribute. Null for
    /// an unstructured target.
    format: ?format_mod.Format = null,
    /// A strict-JSON target's whole-file gate, held in `.mox/attributes.toml`
    /// as `when`. Every other target gates in its own head.
    gate: ?[]const u8 = null,
    /// A strict-JSON target's interview defaults, held in
    /// `.mox/attributes.toml` as `defaults`.
    defaults: []const attributes.Default = &.{},

    /// The comment marker directives in this file are written in, or null
    /// when it has none: a symlink's `linkMarker`, its key's format ignored;
    /// a structured format's own marker (none for strict JSON); else the one
    /// inferred from the source's name and content. For a symlink, `content`
    /// is the alternative being read.
    pub fn marker(self: ManagedFile, content: []const u8) ?[]const u8 {
        if (self.is_symlink) return linkMarker(self.source_base_path, content);
        if (self.format) |f| return f.marker();
        return dsl.comment.markerForFile(self.source_base_path, content);
    }

    /// The marker a generator template or loop in this file is spelled
    /// with: a strict-JSON key's template is no JSON document, so its loop
    /// lines are `//` comments. A symlink's are in its own marker.
    pub fn generatorMarker(self: ManagedFile, content: []const u8) ?[]const u8 {
        if (self.format == .json and !self.is_symlink) return "//";
        return self.marker(content);
    }

    /// Every alternative link target of this symlink source: its base when
    /// it has one, then each axis overlay.
    pub fn linkAlternatives(self: ManagedFile, arena: std.mem.Allocator) std.mem.Allocator.Error![]const LinkAlternative {
        const out = try arena.alloc(LinkAlternative, @intFromBool(self.has_base) + self.overlays.len);
        var i: usize = 0;
        if (self.has_base) {
            out[0] = .{ .path = self.source_base_abs };
            i = 1;
        }
        for (self.overlays) |o| {
            out[i] = .{ .path = o.path, .overlay = o };
            i += 1;
        }
        return out;
    }

    /// This symlink source as the text source each of its alternatives
    /// composes as: no format, gate or overlays, and `has_base` set with a
    /// base path naming the key even when it has no base, so fragments and
    /// data resolve against the key's own `<key>.d/`. The alternative's text
    /// is handed to the composer; nothing is read from that base path.
    pub fn linkText(self: ManagedFile) ManagedFile {
        var text = self;
        text.format = null;
        text.gate = null;
        text.overlays = &.{};
        text.has_base = true;
        if (!self.has_base) text.source_base_abs = self.key_abs;
        return text;
    }

    /// Absolute path of the TOML data source a `# mox: for` in this file
    /// names: a `/`-bearing key is repo-relative, with the private layer
    /// shadowing the repo; a bare name is this file's own `<base>.d/<name>`.
    /// Null when a repo-relative key has no `repo_dir` to join onto. One
    /// definition, so compose and every scanner of the same loop read the
    /// same file.
    pub fn dataSourcePath(
        self: ManagedFile,
        arena: std.mem.Allocator,
        io: Io,
        data_source: []const u8,
    ) std.mem.Allocator.Error!?[]const u8 {
        if (std.mem.indexOfScalar(u8, data_source, '/') != null) {
            if (self.private_dir.len > 0) {
                const priv = try path_mod.joinKeyOnto(arena, self.private_dir, data_source);
                if (Io.Dir.cwd().access(io, priv, .{})) |_| {
                    return priv;
                } else |_| {}
            }
            if (self.repo_dir.len == 0) return null;
            return try path_mod.joinKeyOnto(arena, self.repo_dir, data_source);
        }
        const overlay_dir = try std.fmt.allocPrint(arena, "{s}.d", .{self.source_base_abs});
        return try path_mod.joinKeyOnto(arena, overlay_dir, data_source);
    }
};

/// The marker a symlink source's text is read in, whatever its key's
/// format: the one its key's name, then the text's shebang or an apparent
/// directive, names. One definition, so the walk reads a symlink's head as
/// compose reads it.
fn linkMarker(key: []const u8, content: []const u8) ?[]const u8 {
    return dsl.comment.markerForFile(key, content);
}

/// The complete scanned source tree.
pub const ManagedTree = struct {
    files: []const ManagedFile,
    /// Live directories marked exact by a `.mox-exact` marker file in the
    /// corresponding source directory. After apply writes every managed file,
    /// live entries in these directories that mox does not produce are removed
    /// (snapshotted first). The marker itself is never materialized.
    exact_dirs: []const []const u8 = &.{},
    /// Live paths `.mox/attributes.toml` holds a tombstone (`released = true`)
    /// for and no source manages: every machine keeps the live file and
    /// forgets its records.
    released: []const []const u8 = &.{},
    /// Entries of `.mox/attributes.toml` that break the schema and that no
    /// source claims, each reported as its live path's error.
    entry_errors: []const EntryError = &.{},
};

/// A broken attributes entry with no source at its live path.
pub const EntryError = struct { live_path: []const u8, err: []const u8 };

/// Marker filename that makes its containing directory exact.
pub const exact_marker = ".mox-exact";

test "ManagedTree types are constructible" {
    const f = ManagedFile{
        .source_base_path = "src/.zshrc",
        .source_base_abs = "/abs/src/.zshrc",
        .live_path = "/home/me/.zshrc",
        .has_base = true,
        .overlays = &.{},
        .regions = &.{},
    };
    try std.testing.expectEqualStrings("src/.zshrc", f.source_base_path);
}

test "AxisTuple isUniversal" {
    const t = AxisTuple{ .pairs = &.{} };
    try std.testing.expect(t.isUniversal());
}

test "overlayLess is a total order: equal tuples tiebreak on path" {
    // `os=darwin.toml` and `os=darwin.yaml` strip to the SAME tuple. Without a
    // path tiebreak the unstable sort leaves them in filesystem order; with it,
    // both enumeration orders sort identically.
    const t = AxisTuple{ .pairs = &.{.{ .name = "os", .value = "darwin" }} };
    var forward = [_]Overlay{
        .{ .path = "/src/x.d/os=darwin.toml", .tuple = t },
        .{ .path = "/src/x.d/os=darwin.yaml", .tuple = t },
    };
    var reverse = [_]Overlay{
        .{ .path = "/src/x.d/os=darwin.yaml", .tuple = t },
        .{ .path = "/src/x.d/os=darwin.toml", .tuple = t },
    };
    std.mem.sort(Overlay, &forward, {}, overlayLess);
    std.mem.sort(Overlay, &reverse, {}, overlayLess);
    try std.testing.expectEqualStrings("/src/x.d/os=darwin.toml", forward[0].path);
    try std.testing.expectEqualStrings(forward[0].path, reverse[0].path);
    try std.testing.expectEqualStrings(forward[1].path, reverse[1].path);
}

test "fragmentLess is a total order: equal tuples tiebreak on path" {
    const t = AxisTuple{ .pairs = &.{.{ .name = "os", .value = "darwin" }} };
    var forward = [_]Fragment{
        .{ .path = "/r/darwin.sh", .tuple = t },
        .{ .path = "/r/darwin.bash", .tuple = t },
    };
    var reverse = [_]Fragment{
        .{ .path = "/r/darwin.bash", .tuple = t },
        .{ .path = "/r/darwin.sh", .tuple = t },
    };
    std.mem.sort(Fragment, &forward, {}, fragmentLess);
    std.mem.sort(Fragment, &reverse, {}, fragmentLess);
    try std.testing.expectEqualStrings("/r/darwin.bash", forward[0].path);
    try std.testing.expectEqualStrings(forward[0].path, reverse[0].path);
    try std.testing.expectEqualStrings(forward[1].path, reverse[1].path);
}

/// Walk a source tree rooted at `src_dir` (an absolute path), producing a `ManagedTree`.
///
/// `home_dir` is used to compute live paths. All returned strings are arena-owned;
/// the arena must outlive the returned tree.
fn livePathLess(_: void, a: ManagedFile, b: ManagedFile) bool {
    return std.mem.lessThan(u8, a.live_path, b.live_path);
}

pub fn walk(
    arena: std.mem.Allocator,
    io: Io,
    src_dir: []const u8,
    home_dir: []const u8,
) !ManagedTree {
    return walkDiag(arena, io, src_dir, home_dir, null);
}

/// `walk` with a diagnostic: when the tree fails validation -- a base
/// head's ownership declaration (directives on an unstructured, symlink,
/// seed-once, or generator target, a path the key grammar rejects, or a
/// malformed directive line), a reserved axis name, or a malformed overlay
/// tuple -- `diag` names the offending target or path.
pub fn walkDiag(
    arena: std.mem.Allocator,
    io: Io,
    src_dir: []const u8,
    home_dir: []const u8,
    diag: ?*Diag,
) !ManagedTree {
    return walkExcluding(arena, io, src_dir, std.fs.path.dirname(src_dir) orelse "", home_dir, &.{}, null, diag);
}

/// `walkDiag`, skipping the top-level directories named in `exclude`: they
/// are never entered, so nothing under them is a managed file or a walk
/// error. The private root keeps its `data/` and `.mox/` beside its sources,
/// where the repo keeps its own outside `src/`. `attrs_root` is the
/// directory whose `.mox/attributes.toml` holds this tree's attributes.
/// `pair_with` names the source paths (`src/...`) of another layer's files:
/// a `.d/` beside no base here still pairs with one of them, regions alone
/// included, so the private layer can vary a repo file it has no base for.
pub fn walkExcluding(
    arena: std.mem.Allocator,
    io: Io,
    src_dir: []const u8,
    attrs_root: []const u8,
    home_dir: []const u8,
    exclude: []const []const u8,
    pair_with: ?*const std.StringHashMap(void),
    diag: ?*Diag,
) !ManagedTree {
    var files: std.ArrayList(ManagedFile) = .empty;
    errdefer files.deinit(arena);
    var exact: std.ArrayList([]const u8) = .empty;
    errdefer exact.deinit(arena);

    var dir = try Io.Dir.cwd().openDir(io, src_dir, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer dir.close(io);

    // Repo root is the parent of `src/`. A schema violation in
    // `.mox/attributes.toml` is the named target's error, never the walk's.
    const repo_dir = std.fs.path.dirname(src_dir) orelse "";
    const attrs = try attributes.load(arena, io, attrs_root);

    try walkDir(arena, io, &files, &exact, dir, "src", src_dir, home_dir, &attrs, exclude, pair_with, diag);

    // Stamp every walked file with the repo root (parent of `src/`).
    const out = try files.toOwnedSlice(arena);
    // Directory iteration order is the filesystem's, not the tree's: APFS and
    // ext4 hand back the same directory in different orders. Every command
    // walks this slice, so without a total order `status` and `diff` would list
    // files differently per machine and `commit` would prompt for them in a
    // different sequence -- on a tool whose whole point is that machines agree.
    // Live paths are unique, so ordering by them is total and stable.
    std.mem.sort(ManagedFile, out, {}, livePathLess);
    for (out) |*f| f.repo_dir = repo_dir;
    return .{
        .files = out,
        .exact_dirs = try exact.toOwnedSlice(arena),
        .released = try releasedLive(arena, &attrs, out, home_dir),
        .entry_errors = try unclaimedErrors(arena, &attrs, out, home_dir),
    };
}

/// Every broken attributes entry no walked source claims, sorted by live
/// path. A tombstone with a typo is one, so it never reads as a source
/// that left the tree.
fn unclaimedErrors(
    arena: std.mem.Allocator,
    attrs: *const attributes.Attributes,
    files: []const ManagedFile,
    home_dir: []const u8,
) ![]const EntryError {
    var claimed = std.StringHashMap(void).init(arena);
    for (files) |f| try claimed.put(f.live_path, {});
    var out: std.ArrayList(EntryError) = .empty;
    var it = attrs.map.iterator();
    while (it.next()) |kv| {
        if (kv.value_ptr.err.len == 0) continue;
        const live = try path_mod.joinKeyOnto(arena, home_dir, kv.key_ptr.*);
        if (claimed.contains(live)) continue;
        try out.append(arena, .{ .live_path = live, .err = kv.value_ptr.err });
    }
    std.mem.sort(EntryError, out.items, {}, entryErrorLess);
    return out.toOwnedSlice(arena);
}

fn entryErrorLess(_: void, a: EntryError, b: EntryError) bool {
    return std.mem.lessThan(u8, a.live_path, b.live_path);
}

/// The live paths of every tombstone no walked source claims. A tombstone
/// beside a source is that file's error instead
/// (`released_with_source_error`).
fn releasedLive(
    arena: std.mem.Allocator,
    attrs: *const attributes.Attributes,
    files: []const ManagedFile,
    home_dir: []const u8,
) ![]const []const u8 {
    var claimed = std.StringHashMap(void).init(arena);
    for (files) |f| try claimed.put(f.live_path, {});
    var out: std.ArrayList([]const u8) = .empty;
    var it = attrs.map.iterator();
    while (it.next()) |kv| {
        if (!kv.value_ptr.released) continue;
        const live = try path_mod.joinKeyOnto(arena, home_dir, kv.key_ptr.*);
        if (claimed.contains(live)) continue;
        try out.append(arena, live);
    }
    std.mem.sort([]const u8, out.items, {}, lessStr);
    return out.toOwnedSlice(arena);
}

fn lessStr(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The error a released target reports when a source manages it again.
pub const released_with_source_error = "released, but a source exists: run mox add to manage it again, or delete the source";

fn walkDir(
    arena: std.mem.Allocator,
    io: Io,
    files: *std.ArrayList(ManagedFile),
    exact: *std.ArrayList([]const u8),
    dir: Io.Dir,
    rel_prefix: []const u8,
    abs_prefix: []const u8,
    home_dir: []const u8,
    attrs: *const attributes.Attributes,
    exclude: []const []const u8,
    pair_with: ?*const std.StringHashMap(void),
    diag: ?*Diag,
) !void {
    var file_names: std.ArrayList([]const u8) = .empty;
    var dir_names: std.ArrayList([]const u8) = .empty;
    defer file_names.deinit(arena);
    defer dir_names.deinit(arena);

    for (try dirent.sorted(arena, io, dir)) |entry| {
        if (junk.isJunk(entry.name)) continue;
        if (entry.kind == .sym_link) return error.SymlinkInSource;
        // The exact marker gates its own directory and is never materialized.
        if (entry.kind == .file and std.mem.eql(u8, entry.name, exact_marker)) {
            if (liveDirForRel(arena, rel_prefix, home_dir)) |live_dir| {
                try exact.append(arena, live_dir);
            }
            continue;
        }
        if (entry.kind == .file) {
            try file_names.append(arena, try arena.dupe(u8, entry.name));
        } else if (entry.kind == .directory) {
            try dir_names.append(arena, try arena.dupe(u8, entry.name));
        }
    }

    var paired = std.StringHashMap(void).init(arena);
    defer paired.deinit();

    // Regular files become managed bases. If a paired `<name>.d/` exists,
    // enumerate its overlays/regions.
    for (file_names.items) |name| {
        const rel = try path_mod.joinKey(arena, &.{ rel_prefix, name });
        const dot_d_name = try std.mem.concat(arena, u8, &.{ name, ".d" });

        var overlays: []const Overlay = &.{};
        var regions: []const Region = &.{};
        var has_dot_d = false;
        for (dir_names.items) |dname| {
            if (std.mem.eql(u8, dname, dot_d_name)) {
                has_dot_d = true;
                break;
            }
        }
        if (has_dot_d) {
            try paired.put(dot_d_name, {});
            var dot_d_dir = try dir.openDir(io, dot_d_name, .{
                .iterate = true,
                .follow_symlinks = false,
            });
            defer dot_d_dir.close(io);
            const dot_d_abs = try std.fs.path.join(arena, &.{ abs_prefix, dot_d_name });
            try enumerateDotD(arena, io, dot_d_dir, dot_d_abs, &overlays, &regions, diag);
        }

        // The applied file takes the source filename verbatim; no prefix is
        // stripped. Mode/symlink/seed-once intent lives in
        // `.mox/attributes.toml`, keyed by the portable target key.
        const live = try path_mod.toLivePath(arena, rel, home_dir);
        const abs = try std.fs.path.join(arena, &.{ abs_prefix, name });
        // Mode resolution: `.mox/attributes.toml` is authoritative for the
        // modes git cannot carry; otherwise honor the source file's on-disk
        // mode (git round-trips 0o755/0o644 across a clone).
        const target_key = if (std.mem.startsWith(u8, rel, "src/"))
            rel["src/".len..]
        else
            rel;
        const explicit_mode = attrs.mode(target_key);
        const decl = try declChecked(arena, io, .{ .dir = dir, .name = name }, target_key, attrs, diag);
        try files.append(arena, .{
            .source_base_path = rel,
            .source_base_abs = abs,
            .key_abs = abs,
            .live_path = live,
            .has_base = true,
            .overlays = overlays,
            .regions = regions,
            .mode = explicit_mode orelse modeFromStat(io, dir, name),
            .mode_explicit = explicit_mode != null,
            .is_symlink = attrs.symlink(target_key),
            .create_once = attrs.seedOnce(target_key),
            .ownership = decl.ownership,
            .own_paths = decl.own_paths,
            .check_argv = decl.check_argv,
            .head_error = decl.head_error,
            .head_error_attrs = decl.attrs_error,
            .format = decl.format,
            .gate = decl.gate,
            .defaults = decl.defaults,
        });
    }

    // Subdirectories: orphan `.d/` becomes a `has_base=false` managed file;
    // anything else is a plain subdirectory to recurse into.
    for (dir_names.items) |name| {
        if (excluded(exclude, name)) continue;
        if (!std.mem.endsWith(u8, name, ".d")) {
            const sub_rel = try path_mod.joinKey(arena, &.{ rel_prefix, name });
            const sub_abs = try std.fs.path.join(arena, &.{ abs_prefix, name });
            var sub = try dir.openDir(io, name, .{
                .iterate = true,
                .follow_symlinks = false,
            });
            defer sub.close(io);
            try walkDir(arena, io, files, exact, sub, sub_rel, sub_abs, home_dir, attrs, &.{}, pair_with, diag);
            continue;
        }
        if (paired.contains(name)) continue;
        const base_name = name[0 .. name.len - 2];
        const rel = try path_mod.joinKey(arena, &.{ rel_prefix, base_name });

        var overlays: []const Overlay = &.{};
        var regions: []const Region = &.{};
        var dot_d_dir = try dir.openDir(io, name, .{
            .iterate = true,
            .follow_symlinks = false,
        });
        const dot_d_abs = try std.fs.path.join(arena, &.{ abs_prefix, name });
        try enumerateDotD(arena, io, dot_d_dir, dot_d_abs, &overlays, &regions, diag);

        // Gap 6: an orphan `.d/` is treated as the overlay-dir of a phantom
        // managed file ONLY if it actually contains axis-named overlays.
        // Without that signal, treat the dir as a regular subdirectory and
        // recurse -- otherwise legitimate convention-named dirs like
        // `~/.config/fish/conf.d/` get hijacked, hiding their real contents.
        const pairs_other = if (pair_with) |pw| pw.contains(rel) else false;
        if (overlays.len == 0 and !pairs_other) {
            const sub_rel = try path_mod.joinKey(arena, &.{ rel_prefix, name });
            const sub_abs = try std.fs.path.join(arena, &.{ abs_prefix, name });
            // Recurse, then close. We can't use `defer .close()` here because
            // we need to release the handle before the recursive walk also
            // opens the same dir -- Zig's Dir.openDir doesn't reuse handles.
            try walkDir(arena, io, files, exact, dot_d_dir, sub_rel, sub_abs, home_dir, attrs, &.{}, pair_with, diag);
            dot_d_dir.close(io);
            continue;
        }
        defer dot_d_dir.close(io);

        const live = try path_mod.toLivePath(arena, rel, home_dir);
        // No base means no head to declare ownership in: a gated file that
        // is also partial carries its directives in a base whose whole-file
        // gate conditions the machine, never in an overlay -- or, for strict
        // JSON, in its `.mox/attributes.toml` entry.
        const target_key = if (std.mem.startsWith(u8, rel, "src/")) rel["src/".len..] else rel;
        const explicit_mode = attrs.mode(target_key);
        const decl = try declChecked(arena, io, null, target_key, attrs, diag);
        try files.append(arena, .{
            .source_base_path = rel,
            .source_base_abs = "",
            .key_abs = try std.fs.path.join(arena, &.{ abs_prefix, base_name }),
            .live_path = live,
            .has_base = false,
            .overlays = overlays,
            .regions = regions,
            .mode = explicit_mode orelse 0o644,
            .mode_explicit = explicit_mode != null,
            .is_symlink = attrs.symlink(target_key),
            .ownership = decl.ownership,
            .own_paths = decl.own_paths,
            .check_argv = decl.check_argv,
            .head_error = decl.head_error,
            .head_error_attrs = decl.attrs_error,
            .format = decl.format,
            .gate = decl.gate,
            .defaults = decl.defaults,
        });
    }
}

fn excluded(exclude: []const []const u8, name: []const u8) bool {
    for (exclude) |e| {
        if (std.mem.eql(u8, e, name)) return true;
    }
    return false;
}

const BaseRef = struct { dir: Io.Dir, name: []const u8 };

const Decl = struct {
    ownership: head.Ownership = .none,
    own_paths: []const OwnPath = &.{},
    check_argv: []const []const u8 = &.{},
    head_error: []const u8 = "",
    attrs_error: bool = false,
    format: ?format_mod.Format = null,
    gate: ?[]const u8 = null,
    defaults: []const attributes.Default = &.{},
};

/// Per-file diagnosis for a head declaration on an unstructured target. A
/// prose line can look like a directive, so the walk must not die on it;
/// the file itself reports the error and is skipped.
pub const unstructured_head_error = "head directives require a structured target (toml/json/yaml/ini/gitconfig)";

/// A structured target's head names a wrong-marker probe hit: an own/disown/
/// check declaration, or a whole-file `when` gate, spelled in a comment
/// marker other than this format's own. Compose recognizes a directive only
/// under the file's real marker, so one spelled any other way is inert --
/// it passes into the live file as plain text, and a gate spelled this way
/// never gates at all (every configuration composes it, the opposite of what
/// it says).
pub const wrong_marker_head_error = "a head directive or whole-file gate is spelled with a comment marker other than this file's own; it has no effect";

/// Markers probed on an unstructured base, so a head declaration there is a
/// walk error rather than silently inert content. Compose is loud only for
/// a declaration in the file's own effective marker (the DSL rejects the
/// unknown verb); one in any other spelling passes through silently into
/// the live file, which is why this probe exists.
const probe_markers = [_][]const u8{ "#", "//", ";", "--" };

/// Resolve a target's format and read its declaration: a strict-JSON
/// target's from its `.mox/attributes.toml` entry, every other one's -- a
/// symlink's whatever its key -- from its base head. An attributes entry that
/// breaks the schema, or a tombstone beside a source, is this file's error
/// alone.
fn declChecked(
    arena: std.mem.Allocator,
    io: Io,
    base: ?BaseRef,
    target_key: []const u8,
    attrs: *const attributes.Attributes,
    diag: ?*Diag,
) !Decl {
    const entry = attrs.lookup(target_key) orelse attributes.Entry{};
    const format = format_mod.resolve(target_key, entry.jsonc);
    if (entry.err.len > 0) return .{ .head_error = entry.err, .attrs_error = true, .format = format };
    if (entry.released) return .{ .head_error = released_with_source_error, .format = format };
    if (format == .json and !attrs.symlink(target_key)) {
        var decl = try attributeDecl(arena, io, base, target_key, entry, attrs);
        decl.format = format;
        decl.attrs_error = decl.head_error.len > 0;
        return decl;
    }
    const b = base orelse return .{ .format = format };
    var decl = try headChecked(arena, io, b, target_key, format, attrs, diag);
    decl.format = format;
    return decl;
}

/// The error a symlink's head takes when it declares ownership or a check.
pub const link_head_error = "own, disown and check do not apply to a symlink: its source holds a link target";

/// Why the head `content` of an alternative of the symlink at `key` is
/// refused, or null: a head directive or gate spelled in a marker other
/// than its own, which compose would put in the target as text, or any
/// `own`, `disown` or `check` line. The walk reads the base's head; compose
/// reads an overlay's on a machine its tuple matches.
pub fn linkHeadError(arena: std.mem.Allocator, content: []const u8, key: []const u8) error{OutOfMemory}!?[]const u8 {
    const real_marker = linkMarker(key, content) orelse return null;
    if (try otherMarkerError(arena, content, real_marker)) |e| return e;
    const parsed = head.parse(arena, content, real_marker) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return link_head_error,
    };
    if (parsed.ownership != .none) return link_head_error;
    return null;
}

/// `wrong_marker_head_error` when a head under any marker but `real_marker`
/// holds an own/disown/check declaration or a whole-file `when` gate, inert
/// under the real one; null otherwise. A gate is a legitimate head construct
/// on any target, so only the WRONG marker makes it garbage.
fn otherMarkerError(arena: std.mem.Allocator, content: []const u8, real_marker: []const u8) error{OutOfMemory}!?[]const u8 {
    for (probe_markers) |marker| {
        if (std.mem.eql(u8, marker, real_marker)) continue;
        const probed = head.parse(arena, content, marker) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return wrong_marker_head_error,
        };
        if (probed.ownership != .none or probed.gate != null) return wrong_marker_head_error;
    }
    return null;
}

/// A strict-JSON target's declaration from its attributes entry: the same
/// rules a head declaration obeys, each violation this file's error.
fn attributeDecl(
    arena: std.mem.Allocator,
    io: Io,
    base: ?BaseRef,
    target_key: []const u8,
    entry: attributes.Entry,
    attrs: *const attributes.Attributes,
) !Decl {
    var decl: Decl = .{ .gate = entry.when, .defaults = entry.defaults };
    if (entry.when) |w| {
        _ = dsl.axis.parseString(arena, w) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .head_error = try std.fmt.allocPrint(arena, ".mox/attributes.toml: when = \"{s}\" does not parse as an axis expression", .{w}) },
        };
    }
    if (entry.ownership == .none) return decl;
    if (attrs.seedOnce(target_key)) return .{ .head_error = ".mox/attributes.toml: own cannot combine with seed_once" };
    if (base) |b| {
        if (readHead(arena, io, b.dir, b.name)) |content| {
            if (isGeneratorContent(arena, content)) return .{ .head_error = ".mox/attributes.toml: own cannot apply to a generator source" };
        }
    }
    const out = try arena.alloc(OwnPath, entry.paths.len);
    for (entry.paths, out) |raw, *o| {
        const segments = keypath.parse(arena, raw) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .head_error = try std.fmt.allocPrint(arena, ".mox/attributes.toml: {s} does not parse as a dotted key path", .{raw}) },
        };
        o.* = .{ .raw = raw, .segments = segments };
    }
    var overlap_diag: partial.Diag = .{};
    partial.checkPathOverlap(out, &overlap_diag) catch {
        return .{ .head_error = try std.fmt.allocPrint(arena, ".mox/attributes.toml: {s}", .{overlap_diag.text()}) };
    };
    decl.ownership = entry.ownership;
    decl.own_paths = out;
    decl.check_argv = entry.check;
    return decl;
}

/// Read and validate a base file's head declaration. No directives yields an
/// empty declaration; a declaration is rejected on an unstructured target,
/// combined with `seed_once`, on a generator source, on a malformed
/// directive line, or when a path fails the key grammar -- `diag` names the
/// target (and the offending path). A symlink's head, whatever its key, is
/// read in its own marker and any refusal is this file's error
/// (`linkHeadError`). `format` is the target's resolved format, strict JSON
/// only as a symlink's key.
fn headChecked(
    arena: std.mem.Allocator,
    io: Io,
    base: BaseRef,
    target_key: []const u8,
    format_opt: ?format_mod.Format,
    attrs: *const attributes.Attributes,
    diag: ?*Diag,
) !Decl {
    const content = readHead(arena, io, base.dir, base.name) orelse return .{};
    if (attrs.symlink(target_key)) return .{ .head_error = (try linkHeadError(arena, content, target_key)) orelse "" };

    const format = format_opt orelse {
        // Directives on an unstructured target cannot take effect. A prose
        // line may merely LOOK like one, so this is a per-file error (the
        // walk continues), probed under every marker spelling.
        for (probe_markers) |marker| {
            const parsed = head.parse(arena, content, marker) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .head_error = unstructured_head_error },
            };
            if (parsed.ownership != .none) {
                return .{ .head_error = unstructured_head_error };
            }
        }
        return .{};
    };
    const real_marker = format.marker().?;

    // A structured target has exactly one real marker (unlike the
    // unstructured case above, where no marker is "correct"), so every
    // OTHER spelling is probed.
    if (try otherMarkerError(arena, content, real_marker)) |e| return .{ .head_error = e };

    const parsed = head.parse(arena, content, real_marker) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EmptyDirectivePath => {
            setDiag(diag, target_key);
            return error.InvalidOwnPath;
        },
        error.OwnAndDisown => {
            setDiag(diag, target_key);
            return error.OwnAndDisown;
        },
        error.InvalidCheckArgv, error.DuplicateCheckDirective => {
            setDiag(diag, target_key);
            return error.InvalidCheckDirective;
        },
        error.CheckWithoutOwnership => {
            setDiag(diag, target_key);
            return error.CheckWithoutOwnership;
        },
    };
    if (parsed.ownership == .none) return .{};

    if (attrs.seedOnce(target_key)) {
        setDiag(diag, target_key);
        return error.OwnOnSeedOnce;
    }
    // The probe parses the DSL, which rejects head-directive lines as
    // unknown verbs; probe the stripped body, exactly what compose sees.
    if (isGeneratorContent(arena, try head.strip(arena, content, real_marker))) {
        setDiag(diag, target_key);
        return error.OwnOnGenerator;
    }

    const out = try arena.alloc(OwnPath, parsed.paths.len);
    for (parsed.paths, out) |raw, *o| {
        const segments = keypath.parse(arena, raw) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (diag) |d| {
                    var buf: [1024]u8 = undefined;
                    d.set(std.fmt.bufPrint(&buf, "{s}: {s}", .{ target_key, raw }) catch target_key);
                }
                return error.InvalidOwnPath;
            },
        };
        o.* = .{ .raw = raw, .segments = segments };
    }
    // Overlapping or duplicate declarations would locate the same bytes
    // twice; refuse them here so every command reports the target instead
    // of failing mid-splice.
    var overlap_diag: partial.Diag = .{};
    partial.checkPathOverlap(out, &overlap_diag) catch {
        if (diag) |d| {
            var buf: [1024]u8 = undefined;
            d.set(std.fmt.bufPrint(&buf, "{s}: {s}", .{ target_key, overlap_diag.text() }) catch target_key);
        }
        return error.OwnPathOverlap;
    };
    return .{ .ownership = parsed.ownership, .own_paths = out, .check_argv = parsed.check };
}

fn setDiag(diag: ?*Diag, text: []const u8) void {
    if (diag) |d| d.set(text);
}

/// Read at most `max_head_bytes` of `name` under `dir` -- the leading region
/// a head declaration can occupy. Null when the file cannot be read (the
/// caller treats that as no declaration; compose reports the real error).
pub fn readHead(arena: std.mem.Allocator, io: Io, dir: Io.Dir, name: []const u8) ?[]const u8 {
    var f = dir.openFile(io, name, .{}) catch return null;
    defer f.close(io);
    const buf = arena.alloc(u8, max_head_bytes) catch return null;
    var reader_buf: [4096]u8 = undefined;
    var reader = f.reader(io, &reader_buf);
    const n = reader.interface.readSliceShort(buf) catch return null;
    return buf[0..n];
}

/// True when the base content is a generator (a `for ... into` DSL loop or a
/// `completions` directive): it fans out to other live files, so there is no
/// single document to partially own. Mirrors `compose.catB.composeGenerator`'s
/// marker+parse probe,
/// restricted to the comment markers the structured formats can carry (`#`,
/// plus `;` -- ini). A parse failure is not a generator decision; the normal
/// compose path reports it with a source location.
fn isGeneratorContent(arena: std.mem.Allocator, content: []const u8) bool {
    const markers = [_][]const u8{ "#", ";" };
    for (markers) |marker| {
        const parsed = dsl.driver.parseFile(arena, content, marker, null) catch continue;
        for (parsed.directives) |d| {
            if (d.kind == .for_loop and d.kind.for_loop.into != null) return true;
            if (d.kind == .completions) return true;
        }
    }
    return false;
}

/// Inspect the source file's on-disk permissions and return a sensible mode.
/// Currently we only care about the user-executable bit: present -> 0o755,
/// absent -> 0o644. Errors fall back to 0o644.
///
/// A filesystem with no executable bit (Windows) exposes no mode, so every
/// file stats as 0o644 there; a restrictive mode still comes from the
/// `.mox/attributes.toml` record.
fn modeFromStat(io: Io, dir: Io.Dir, name: []const u8) u32 {
    if (Io.File.Permissions.has_executable_bit) {
        const st = dir.statFile(io, name, .{}) catch return 0o644;
        const m = st.permissions.toMode();
        // Check user-execute bit (S_IXUSR = 0o100).
        if ((m & 0o100) != 0) return 0o755;
        return 0o644;
    }
    return 0o644;
}

/// Live directory for a walked source directory's `rel_prefix`, or null for
/// the source root. An exact marker at the repo root would make the whole
/// home directory exact -- far too destructive -- so it is ignored there.
fn liveDirForRel(arena: std.mem.Allocator, rel_prefix: []const u8, home_dir: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, rel_prefix, "src")) return null;
    return path_mod.toLivePath(arena, rel_prefix, home_dir) catch null;
}

/// Strip a single trailing extension from a fragment filename. Mirrors the
/// extension-detection rule in `tuple.parseFilename`: the part after the LAST
/// `.` is treated as an extension only when it contains no `+`/`=` and isn't
/// purely numeric (so version suffixes like `tool-2.0` stay intact).
fn fragmentStem(filename: []const u8) []const u8 {
    const last_dot = std.mem.lastIndexOfScalar(u8, filename, '.') orelse return filename;
    const ext_part = filename[last_dot + 1 ..];
    if (ext_part.len == 0) return filename;
    if (std.mem.indexOfAny(u8, ext_part, "+=") != null) return filename;
    var all_digit = true;
    for (ext_part) |c| {
        if (!std.ascii.isDigit(c)) {
            all_digit = false;
            break;
        }
    }
    if (all_digit) return filename;
    return filename[0..last_dot];
}

fn overlayLess(_: void, a: Overlay, b: Overlay) bool {
    if (a.tuple.canonicalLess(b.tuple)) return true;
    if (b.tuple.canonicalLess(a.tuple)) return false;
    // Equal canonical tuples (e.g. `os=darwin.toml` and `os=darwin.yaml`):
    // tiebreak on the unique path so the order is total and machine-independent.
    return std.mem.lessThan(u8, a.path, b.path);
}

fn fragmentLess(_: void, a: Fragment, b: Fragment) bool {
    if (a.tuple.canonicalLess(b.tuple)) return true;
    if (b.tuple.canonicalLess(a.tuple)) return false;
    return std.mem.lessThan(u8, a.path, b.path);
}

fn enumerateDotD(
    arena: std.mem.Allocator,
    io: Io,
    dot_d_dir: Io.Dir,
    dot_d_abs: []const u8,
    overlays_out: *[]const Overlay,
    regions_out: *[]const Region,
    diag: ?*Diag,
) !void {
    var overlays: std.ArrayList(Overlay) = .empty;
    errdefer overlays.deinit(arena);
    var regions: std.ArrayList(Region) = .empty;
    errdefer regions.deinit(arena);

    for (try dirent.sorted(arena, io, dot_d_dir)) |entry| {
        if (junk.isJunk(entry.name)) continue;
        if (entry.kind == .sym_link) return error.SymlinkInSource;

        const abs = try std.fs.path.join(arena, &.{ dot_d_abs, entry.name });

        if (entry.kind == .file) {
            // Files without `=` in the stem aren't axis-named overlays.
            // They're data sources (TOML for for-loops) or other auxiliary
            // files; skip them here -- catB resolves them by explicit path.
            if (std.mem.indexOfScalar(u8, fragmentStem(entry.name), '=') == null) continue;
            const t = tuple_mod.parseFilename(arena, entry.name) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                // Kept distinct from the generic `InvalidEntry` below: a
                // caller reports the reserved axis name the same way the
                // directive grammar does, instead of a generic "malformed"
                // verdict. Both name the offending file via `diag`.
                error.ReservedAxisName => {
                    if (diag) |d| d.set(abs);
                    return error.ReservedAxisName;
                },
                else => {
                    if (diag) |d| d.set(abs);
                    return error.InvalidEntry;
                },
            };
            // A value may itself contain a dot the extension heuristic strips
            // (a `hostname` value is the full dotted name, and every macOS
            // hostname ends in `.local`); when it does, also parse the
            // filename verbatim so the exact reading -- what was actually
            // written -- is a candidate too.
            var exact: ?AxisTuple = null;
            if (!std.mem.eql(u8, tuple_mod.stripExtension(entry.name), entry.name)) {
                exact = tuple_mod.parseFilenameVerbatim(arena, entry.name) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
            }
            try overlays.append(arena, .{ .path = abs, .tuple = t, .exact_tuple = exact });
        } else if (entry.kind == .directory) {
            var region_dir = try dot_d_dir.openDir(io, entry.name, .{
                .iterate = true,
                .follow_symlinks = false,
            });
            defer region_dir.close(io);
            const region_name = try arena.dupe(u8, entry.name);

            var fragments: std.ArrayList(Fragment) = .empty;
            errdefer fragments.deinit(arena);
            for (try dirent.sorted(arena, io, region_dir)) |f_entry| {
                if (junk.isJunk(f_entry.name)) continue;
                if (f_entry.kind == .sym_link) return error.SymlinkInSource;
                if (f_entry.kind != .file) continue;
                const f_abs = try std.fs.path.join(arena, &.{ abs, f_entry.name });
                // Cat-B fragment: filename is `<value>[.<ext>]`. Construct the
                // single-pair tuple from (region_name, stem-of-filename), and a
                // second from the whole filename when a suffix was stripped --
                // the value may BE the whole filename.
                const stem = fragmentStem(f_entry.name);
                const pairs = try arena.alloc(AxisTuple.Pair, 1);
                pairs[0] = .{ .name = region_name, .value = try arena.dupe(u8, stem) };
                var exact: ?AxisTuple = null;
                if (stem.len != f_entry.name.len) {
                    const exact_pairs = try arena.alloc(AxisTuple.Pair, 1);
                    exact_pairs[0] = .{ .name = region_name, .value = try arena.dupe(u8, f_entry.name) };
                    exact = .{ .pairs = exact_pairs };
                }
                try fragments.append(arena, .{
                    .path = f_abs,
                    .tuple = .{ .pairs = pairs },
                    .exact_tuple = exact,
                });
            }
            std.mem.sort(Fragment, fragments.items, {}, fragmentLess);
            try regions.append(arena, .{
                .name = region_name,
                .path = abs,
                .fragments = try fragments.toOwnedSlice(arena),
            });
        }
    }

    // Canonical order so composition never depends on filesystem iteration
    // order: catA folds and catB/catC selection see overlays and fragments in
    // the same order on every machine.
    std.mem.sort(Overlay, overlays.items, {}, overlayLess);
    overlays_out.* = try overlays.toOwnedSlice(arena);
    regions_out.* = try regions.toOwnedSlice(arena);
}
