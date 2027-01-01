const std = @import("std");
const mox = @import("mox");

const Io = std.Io;

fn writeFile(io: Io, dir: Io.Dir, sub: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(sub)) |parent| {
        try dir.createDirPath(io, parent);
    }
    try dir.writeFile(io, .{ .sub_path = sub, .data = content });
}

/// Build the absolute path to `<tmp>/src` using `tmp.parent_dir` to compute the
/// canonical `<cwd>/.zig-cache/tmp/<sub_path>` location.
fn srcPathAlloc(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    const io = std.testing.io;
    const cwd_path = try std.process.currentPathAlloc(io, allocator);
    defer allocator.free(cwd_path);
    return std.fs.path.join(allocator, &.{ cwd_path, ".zig-cache", "tmp", &tmp.sub_path, "src" });
}

test "walk: returns files in a total order, not the filesystem's" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Created in an order that is neither sorted nor reverse-sorted, so a walk
    // that simply echoed creation or directory-iteration order would not match.
    // Iteration order is the FILESYSTEM's -- APFS and ext4 hand back the same
    // directory differently -- and every command walks this slice, so status
    // and diff would list files, and commit would prompt for them, in a
    // machine-dependent order.
    try writeFile(io, tmp.dir, "src/.zshrc", "z\n");
    try writeFile(io, tmp.dir, "src/.bashrc", "b\n");
    try writeFile(io, tmp.dir, "src/.config/nvim/init.lua", "n\n");
    try writeFile(io, tmp.dir, "src/.aliases", "a\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 4), result.files.len);
    var prev: []const u8 = "";
    for (result.files) |f| {
        try std.testing.expect(std.mem.lessThan(u8, prev, f.live_path));
        prev = f.live_path;
    }
}

test "walk: finds a single managed file with no .d directory" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.zshrc", "export EDITOR=nvim\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expect(result.files[0].has_base);
    try std.testing.expectEqual(@as(usize, 0), result.files[0].overlays.len);
    try std.testing.expectEqual(@as(usize, 0), result.files[0].regions.len);
}

test "walk: orphan .d/ without axis-named files is regular subdir (Gap 6)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // ~/.config/fish/conf.d/abbreviations.fish is a real fish autoload file,
    // not a mox overlay. Without this fix, mox saw `conf.d/` and invented a
    // phantom `conf` managed file, hiding `abbreviations.fish` from the walk.
    try writeFile(io, tmp.dir, "src/.config/fish/conf.d/abbreviations.fish", "abbr -a foo bar\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const tree = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), tree.files.len);
    // The managed file should be the real abbreviations.fish, not a phantom
    // `conf` (which would lose the actual file).
    try std.testing.expect(std.mem.endsWith(u8, tree.files[0].source_base_path, "/abbreviations.fish"));
    try std.testing.expect(tree.files[0].has_base);
}

test "walk: finds managed file with category-A overlays" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.gitconfig", "[user]\n");
    try writeFile(io, tmp.dir, "src/.gitconfig.d/os=darwin", "[gpg]\n");
    try writeFile(io, tmp.dir, "src/.gitconfig.d/profile=work", "[user]\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqual(@as(usize, 2), result.files[0].overlays.len);
    try std.testing.expectEqual(@as(usize, 0), result.files[0].regions.len);
}

test "walk: an overlay filename naming path= is refused as a reserved axis name, diag names the file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.gitconfig", "[user]\n");
    try writeFile(io, tmp.dir, "src/.gitconfig.d/path=brew", "[gpg]\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: mox.source.tree.Diag = .{};
    const result = mox.source.tree.walkDiag(arena.allocator(), io, src_dir, "/home/me", &diag);
    try std.testing.expectError(error.ReservedAxisName, result);
    try std.testing.expect(std.mem.indexOf(u8, diag.capture().?, "path=brew") != null);
}

test "walk: a malformed overlay tuple is InvalidEntry, diag names the file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.gitconfig", "[user]\n");
    // Empty axis value: `parseFilename` rejects it with `InvalidAxisValue`,
    // which the walk folds into the generic `InvalidEntry`.
    try writeFile(io, tmp.dir, "src/.gitconfig.d/os=.toml", "[gpg]\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: mox.source.tree.Diag = .{};
    const result = mox.source.tree.walkDiag(arena.allocator(), io, src_dir, "/home/me", &diag);
    try std.testing.expectError(error.InvalidEntry, result);
    try std.testing.expect(std.mem.indexOf(u8, diag.capture().?, "os=.toml") != null);
}

test "walk: finds managed file with category-B regions" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/role.lua", "local M = {}\nreturn M\n");
    try writeFile(io, tmp.dir, "src/role.lua.d/profile/work.lua", "M.kind = \"work\"\n");
    try writeFile(io, tmp.dir, "src/role.lua.d/profile/personal.lua", "M.kind = \"personal\"\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqual(@as(usize, 0), result.files[0].overlays.len);
    try std.testing.expectEqual(@as(usize, 1), result.files[0].regions.len);
    try std.testing.expectEqualStrings("profile", result.files[0].regions[0].name);
    try std.testing.expectEqual(@as(usize, 2), result.files[0].regions[0].fragments.len);
}

test "walk: a fragment filename is a candidate axis value in its own right" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // `darwin.sh` stands for `os=darwin` with an extension; `host.local` stands
    // for the whole name, because a hostname contains dots. The filename alone
    // cannot say which, so the walk carries both readings and the matcher
    // settles it against the bindings.
    try writeFile(io, tmp.dir, "src/.zshrc", "x\n");
    try writeFile(io, tmp.dir, "src/.zshrc.d/os/darwin.sh", "a\n");
    try writeFile(io, tmp.dir, "src/.zshrc.d/machine/host.local", "b\n");
    try writeFile(io, tmp.dir, "src/.zshrc.d/machine/plain", "c\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    for (result.files[0].regions) |region| {
        for (region.fragments) |frag| {
            if (std.mem.endsWith(u8, frag.path, "darwin.sh")) {
                try std.testing.expectEqualStrings("darwin", frag.tuple.pairs[0].value);
                try std.testing.expectEqualStrings("darwin.sh", frag.exact_tuple.?.pairs[0].value);
            } else if (std.mem.endsWith(u8, frag.path, "host.local")) {
                try std.testing.expectEqualStrings("host", frag.tuple.pairs[0].value);
                try std.testing.expectEqualStrings("host.local", frag.exact_tuple.?.pairs[0].value);
            } else if (std.mem.endsWith(u8, frag.path, "plain")) {
                // Nothing to strip: there is only one reading.
                try std.testing.expectEqualStrings("plain", frag.tuple.pairs[0].value);
                try std.testing.expect(frag.exact_tuple == null);
            } else {
                return error.UnexpectedFragment;
            }
        }
    }
}

test "walk: an overlay filename is a candidate axis value in its own right" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // `os=darwin.toml` stands for `os=darwin` with an extension; `machine=host.local`
    // stands for the whole value, because a hostname contains dots. The filename
    // alone cannot say which, so the walk carries both readings and the matcher
    // settles it against the bindings.
    try writeFile(io, tmp.dir, "src/config.toml", "x = 1\n");
    try writeFile(io, tmp.dir, "src/config.toml.d/os=darwin.toml", "a = 1\n");
    try writeFile(io, tmp.dir, "src/config.toml.d/machine=host.local", "b = 1\n");
    try writeFile(io, tmp.dir, "src/config.toml.d/profile=personal", "c = 1\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    for (result.files[0].overlays) |ov| {
        if (std.mem.endsWith(u8, ov.path, "os=darwin.toml")) {
            try std.testing.expectEqualStrings("darwin", ov.tuple.pairs[0].value);
            try std.testing.expectEqualStrings("darwin.toml", ov.exact_tuple.?.pairs[0].value);
        } else if (std.mem.endsWith(u8, ov.path, "machine=host.local")) {
            try std.testing.expectEqualStrings("host", ov.tuple.pairs[0].value);
            try std.testing.expectEqualStrings("host.local", ov.exact_tuple.?.pairs[0].value);
        } else if (std.mem.endsWith(u8, ov.path, "profile=personal")) {
            // Nothing to strip: there is only one reading.
            try std.testing.expectEqualStrings("personal", ov.tuple.pairs[0].value);
            try std.testing.expect(ov.exact_tuple == null);
        } else {
            return error.UnexpectedOverlay;
        }
    }
}

test "walk: ignores junk files" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.zshrc", "");
    try writeFile(io, tmp.dir, "src/.DS_Store", "");
    try writeFile(io, tmp.dir, "src/.zshrc.swp", "");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
}

test "walk: orphan .d directory (whole-file axis gating)" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.config/aerospace/aerospace.toml.d/os=darwin.toml", "[gaps]\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expect(!result.files[0].has_base);
    try std.testing.expectEqual(@as(usize, 1), result.files[0].overlays.len);
}

test "walk: refuses symlinks in source tree" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.zshrc", "");
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.symLink(io, "/etc/passwd", "src/.bad", .{});

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectError(error.SymlinkInSource, result);
}

test "walk: own and check head directives are parsed onto the managed file" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.codex/config.toml",
        \\# mox: own tui.keymap.global
        \\# mox: own projects."/tmp/example"
        \\# mox: own remote."my origin".url
        \\# mox: check "scripts/check/codex-config" "--strict"
        \\[tui.keymap.global]
        \\
    );

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    const f = result.files[0];
    try std.testing.expectEqual(@as(usize, 3), f.own_paths.len);
    try std.testing.expectEqualStrings("tui.keymap.global", f.own_paths[0].raw);
    try std.testing.expectEqual(@as(usize, 3), f.own_paths[0].segments.len);
    try std.testing.expectEqualStrings("keymap", f.own_paths[0].segments[1]);
    try std.testing.expectEqualStrings("projects.\"/tmp/example\"", f.own_paths[1].raw);
    try std.testing.expectEqual(@as(usize, 2), f.own_paths[1].segments.len);
    try std.testing.expectEqualStrings("/tmp/example", f.own_paths[1].segments[1]);
    try std.testing.expectEqualStrings("my origin", f.own_paths[2].segments[1]);
    try std.testing.expectEqual(@as(usize, 2), f.check_argv.len);
    try std.testing.expectEqualStrings("scripts/check/codex-config", f.check_argv[0]);
    try std.testing.expectEqualStrings("--strict", f.check_argv[1]);
}

test "walk: a gated partial file declares in its base head, above the gate" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.codex/config.toml",
        \\# mox: own tui.keymap.global
        \\# mox: when tool=codex
        \\[tui.keymap.global]
        \\
    );

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expect(result.files[0].has_base);
    try std.testing.expectEqual(@as(usize, 1), result.files[0].own_paths.len);
    try std.testing.expectEqualStrings("tui.keymap.global", result.files[0].own_paths[0].raw);
}

test "walk: a directive-looking head on an unstructured target is a per-file error, not a walk failure" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // Prose can spell a directive; the walk must carry on and let each
    // command report the file itself.
    try writeFile(io, tmp.dir, "src/.zshrc", "# mox: own alias.ls\nexport EDITOR=nvim\n");
    try writeFile(io, tmp.dir, "src/ok.toml", "[t]\nk = 1\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: mox.source.tree.Diag = .{};
    const result = try mox.source.tree.walkDiag(arena.allocator(), io, src_dir, "/home/me", &diag);
    try std.testing.expectEqual(@as(usize, 2), result.files.len);
    for (result.files) |f| {
        if (std.mem.endsWith(u8, f.live_path, ".zshrc")) {
            try std.testing.expect(f.head_error.len > 0);
            try std.testing.expectEqual(mox.source.head.Ownership.none, f.ownership);
        } else {
            try std.testing.expectEqualStrings("", f.head_error);
        }
    }
}

test "walk: an own declaration spelled in the wrong marker on a structured target is a per-file error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // toml's real marker is "#"; "--" is Lua's, not toml's, so compose would
    // never recognize this line as a directive at all -- it would pass into
    // the live file as a literal comment instead of declaring ownership.
    try writeFile(io, tmp.dir, "src/.config/app/config.toml", "-- mox: own a\n[a]\nk = 1\n");
    try writeFile(io, tmp.dir, "src/ok.toml", "[t]\nk = 1\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: mox.source.tree.Diag = .{};
    const result = try mox.source.tree.walkDiag(arena.allocator(), io, src_dir, "/home/me", &diag);
    try std.testing.expectEqual(@as(usize, 2), result.files.len);
    for (result.files) |f| {
        if (std.mem.endsWith(u8, f.live_path, "config.toml")) {
            try std.testing.expect(f.head_error.len > 0);
            try std.testing.expectEqual(mox.source.head.Ownership.none, f.ownership);
        } else {
            try std.testing.expectEqualStrings("", f.head_error);
        }
    }
}

test "walk: a whole-file gate spelled in the wrong marker on a structured target is a per-file error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // A bare gate (no own/disown) that would otherwise pass headChecked
    // clean, silently swallowed by compose's own re-parse under the real
    // marker: the file emits unconditionally instead of only on a match --
    // "both gate branches active."
    try writeFile(io, tmp.dir, "src/.config/app/config.toml", "-- mox: when os=darwin\n[a]\nk = 1\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: mox.source.tree.Diag = .{};
    const result = try mox.source.tree.walkDiag(arena.allocator(), io, src_dir, "/home/me", &diag);
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expect(result.files[0].head_error.len > 0);
}

test "walk: an own declaration in the CORRECT marker on a structured target is unaffected by the wrong-marker probe" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.config/app/config.toml", "# mox: own a\n# mox: when os=darwin\n[a]\nk = 1\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const result = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqualStrings("", result.files[0].head_error);
    try std.testing.expectEqual(mox.source.head.Ownership.own, result.files[0].ownership);
}

test "walk: the head read is bounded and a large base still declares ownership" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // A base well past `max_head_bytes`: the walk reads only the leading
    // region, so the declaration is recognized without loading the file.
    var big: std.ArrayList(u8) = .empty;
    try big.appendSlice(a, "# mox: own tui\n[tui]\nk = 1\n\n[filler]\n");
    var i: usize = 0;
    while (big.items.len < mox.source.tree.max_head_bytes + 4096) : (i += 1) {
        try big.print(a, "x{d} = {d}\n", .{ i, i });
    }
    try writeFile(io, tmp.dir, "src/big.toml", big.items);

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    const result = try mox.source.tree.walk(a, io, src_dir, "/home/me");
    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqual(mox.source.head.Ownership.own, result.files[0].ownership);
    try std.testing.expectEqual(@as(usize, 1), result.files[0].own_paths.len);
}

test "walk: own combined with seed_once stops the walk; on a symlink it is that file's error" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.config/app/config.toml", "# mox: own a\n[a]\n");
    try writeFile(io, tmp.dir, ".mox/attributes.toml",
        \\[".config/app/config.toml"]
        \\seed_once = true
        \\
    );

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: mox.source.tree.Diag = .{};
    try std.testing.expectError(
        error.OwnOnSeedOnce,
        mox.source.tree.walkDiag(arena.allocator(), io, src_dir, "/home/me", &diag),
    );
    try std.testing.expectEqualStrings(".config/app/config.toml", diag.capture().?);

    try writeFile(io, tmp.dir, ".mox/attributes.toml",
        \\[".config/app/config.toml"]
        \\symlink = true
        \\
    );
    const tree = try mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me");
    try std.testing.expectEqualStrings(mox.source.tree.link_head_error, tree.files[0].head_error);
}

test "walk: own on a generator source is rejected" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.config/git/ids.toml",
        \\# mox: own entry
        \\# mox: for id in "data/ids.toml" into "<id.slug>.conf"
        \\[entry]
        \\slug = "<id.slug>"
        \\# mox: end
        \\
    );

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: mox.source.tree.Diag = .{};
    const result = mox.source.tree.walkDiag(arena.allocator(), io, src_dir, "/home/me", &diag);
    try std.testing.expectError(error.OwnOnGenerator, result);
    try std.testing.expectEqualStrings(".config/git/ids.toml", diag.capture().?);
}

test "walk: overlapping or duplicate own paths are rejected, naming target and paths" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    // One path nested under another: both would locate the same bytes.
    try writeFile(io, tmp.dir, "src/.codex/config.toml", "# mox: own tui\n# mox: own tui.keymap\n[tui]\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: mox.source.tree.Diag = .{};
    const result = mox.source.tree.walkDiag(arena.allocator(), io, src_dir, "/home/me", &diag);
    try std.testing.expectError(error.OwnPathOverlap, result);
    try std.testing.expect(std.mem.indexOf(u8, diag.capture().?, ".codex/config.toml") != null);
    try std.testing.expect(std.mem.indexOf(u8, diag.capture().?, "overlaps declared path") != null);

    // An exact duplicate is the degenerate overlap.
    try writeFile(io, tmp.dir, "src/.codex/config.toml", "# mox: own tui\n# mox: own tui\n[tui]\n");
    try std.testing.expectError(
        error.OwnPathOverlap,
        mox.source.tree.walk(arena.allocator(), io, src_dir, "/home/me"),
    );
}

test "walk: an own path the key grammar rejects names target and path" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    try writeFile(io, tmp.dir, "src/.codex/config.toml", "# mox: own tui..global\n[tui]\n");

    const src_dir = try srcPathAlloc(std.testing.allocator, &tmp);
    defer std.testing.allocator.free(src_dir);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var diag: mox.source.tree.Diag = .{};
    const result = mox.source.tree.walkDiag(arena.allocator(), io, src_dir, "/home/me", &diag);
    try std.testing.expectError(error.InvalidOwnPath, result);
    try std.testing.expectEqualStrings(".codex/config.toml: tui..global", diag.capture().?);
}
