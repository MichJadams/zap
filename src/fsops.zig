//! File-system operations for the navigator: create, rename, move, and the
//! `.zap/trash` recycle bin.
//!
//! Everything here works on normalised absolute paths (see paths.zig) and the
//! standard library's `std.Io` interface. Deletion never destroys anything:
//! items move into `<project>/.zap/trash/<id>` with an `<id>.origin` manifest
//! recording the original project-relative path, so a restore is a rename
//! back.

const std = @import("std");
const paths = @import("paths.zig");

pub const trash_dir_rel = ".zap/trash";

fn cwd() std.Io.Dir {
    return std.Io.Dir.cwd();
}

pub fn exists(io: std.Io, abs_path: []const u8) bool {
    cwd().access(io, abs_path, .{}) catch return false;
    return true;
}

/// True when `abs_path` is a directory.
pub fn isDir(io: std.Io, abs_path: []const u8) bool {
    var dir = cwd().openDir(io, abs_path, .{}) catch return false;
    dir.close(io);
    return true;
}

/// Creates an empty file. Fails with `error.PathAlreadyExists` when something
/// is already there, so a validated name can never clobber silently.
pub fn createFile(io: std.Io, abs_path: []const u8) !void {
    const file = try cwd().createFile(io, abs_path, .{ .exclusive = true });
    file.close(io);
}

/// Creates a folder, including any missing parents.
pub fn createDir(io: std.Io, abs_path: []const u8) !void {
    try cwd().createDirPath(io, abs_path);
}

/// Renames `old_abs` to `new_abs`. A case-only rename (`math.zig` ->
/// `Math.zig`) goes through a temporary name in the same folder so it works on
/// case-insensitive file systems too.
pub fn renameSmart(io: std.Io, old_abs: []const u8, new_abs: []const u8) !void {
    const case_only = !std.mem.eql(u8, old_abs, new_abs) and
        std.ascii.eqlIgnoreCase(old_abs, new_abs);
    if (!case_only) return std.Io.Dir.renameAbsolute(old_abs, new_abs, io);

    const dir = paths.dirname(new_abs) orelse new_abs;
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    var seed: u64 = 0;
    io.random(std.mem.asBytes(&seed));
    const tmp = std.fmt.bufPrint(&tmp_buf, "{s}/.zap-tmp-{x:0>16}", .{ dir, seed }) catch
        return error.NameTooLong;
    try std.Io.Dir.renameAbsolute(old_abs, tmp, io);
    std.Io.Dir.renameAbsolute(tmp, new_abs, io) catch |err| {
        // Put the item back rather than leaving it under a temporary name.
        std.Io.Dir.renameAbsolute(tmp, old_abs, io) catch {};
        return err;
    };
}

/// Moves `src_abs` to `dest_abs`, which must not exist yet. Refuses to move a
/// folder into itself or into one of its own subfolders.
pub fn move(io: std.Io, src_abs: []const u8, dest_abs: []const u8) !void {
    if (paths.isInside(src_abs, dest_abs)) return error.CannotMoveIntoSelf;
    if (exists(io, dest_abs)) return error.DestinationExists;
    try std.Io.Dir.renameAbsolute(src_abs, dest_abs, io);
}

/// One item sitting in the trash.
pub const TrashEntry = struct {
    /// Numeric id: the entry lives at `<trash>/<id>` with manifest
    /// `<trash>/<id>.origin`.
    id: u64,
    /// Original path relative to the project root, forward-slashed. Owned.
    origin_rel: []u8,
};

fn trashDir(gpa: std.mem.Allocator, root: []const u8) ![]u8 {
    return paths.joinFwd(gpa, root, trash_dir_rel);
}

/// Moves `abs_path` (inside `root`) into the trash and records where it came
/// from. Returns the trash id.
pub fn trashItem(io: std.Io, gpa: std.mem.Allocator, root: []const u8, abs_path: []const u8) !u64 {
    if (!paths.isInside(root, abs_path) or paths.eql(root, abs_path)) return error.OutsideProject;
    const rel = try paths.relativeTo(gpa, root, abs_path);
    defer gpa.free(rel);

    const trash = try trashDir(gpa, root);
    defer gpa.free(trash);
    try cwd().createDirPath(io, trash);

    const id = try nextTrashId(io, trash);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const item_path = try std.fmt.bufPrint(&buf, "{s}/{d}", .{ trash, id });
    try std.Io.Dir.renameAbsolute(abs_path, item_path, io);

    const item_owned = try gpa.dupe(u8, item_path);
    defer gpa.free(item_owned);

    const manifest = try std.fmt.bufPrint(&buf, "{s}/{d}.origin", .{ trash, id });
    cwd().writeFile(io, .{ .sub_path = manifest, .data = rel }) catch |err| {
        // Roll the item back rather than leaving an unrecorded orphan.
        std.Io.Dir.renameAbsolute(item_owned, abs_path, io) catch {};
        cwd().deleteFile(io, manifest) catch {};
        return err;
    };
    return id;
}

/// The smallest unused positive id in the trash folder.
fn nextTrashId(io: std.Io, trash: []const u8) !u64 {
    var max_id: u64 = 0;
    var dir = cwd().openDir(io, trash, .{ .iterate = true }) catch return 1;
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".origin")) continue;
        const digits = entry.name[0 .. entry.name.len - ".origin".len];
        const id = std.fmt.parseInt(u64, digits, 10) catch continue;
        max_id = @max(max_id, id);
    }
    return max_id + 1;
}

/// Lists the trash, newest first. Caller frees with `freeTrash`.
pub fn listTrash(io: std.Io, gpa: std.mem.Allocator, root: []const u8) ![]TrashEntry {
    const trash = try trashDir(gpa, root);
    defer gpa.free(trash);

    var out = std.ArrayList(TrashEntry).empty;
    errdefer {
        for (out.items) |e| gpa.free(e.origin_rel);
        out.deinit(gpa);
    }

    var dir = cwd().openDir(io, trash, .{ .iterate = true }) catch return out.toOwnedSlice(gpa);
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".origin")) continue;
        const digits = entry.name[0 .. entry.name.len - ".origin".len];
        const id = std.fmt.parseInt(u64, digits, 10) catch continue;

        var manifest_buf: [std.fs.max_path_bytes]u8 = undefined;
        const manifest = std.fmt.bufPrint(&manifest_buf, "{s}/{s}", .{ trash, entry.name }) catch continue;
        var origin_buf: [std.fs.max_path_bytes]u8 = undefined;
        const origin = cwd().readFile(io, manifest, &origin_buf) catch continue;
        try out.append(gpa, .{ .id = id, .origin_rel = try gpa.dupe(u8, origin) });
    }

    std.mem.sort(TrashEntry, out.items, {}, struct {
        fn lt(_: void, a: TrashEntry, b: TrashEntry) bool {
            return a.id > b.id; // newest first
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

pub fn freeTrash(gpa: std.mem.Allocator, entries: []TrashEntry) void {
    for (entries) |entry| gpa.free(entry.origin_rel);
    gpa.free(entries);
}

/// Moves a trash item back to its original path, recreating parent folders.
/// `new_name` overrides the original base name when that path is taken (the
/// caller asked for one). Fails with `error.DestinationExists` when the
/// original path is occupied and no `new_name` was given. Returns the final
/// absolute path (caller owns it).
pub fn restoreItem(
    io: std.Io,
    gpa: std.mem.Allocator,
    root: []const u8,
    entry: TrashEntry,
    new_name: ?[]const u8,
) ![]u8 {
    const trash = try trashDir(gpa, root);
    defer gpa.free(trash);

    const origin_rel = if (new_name) |name| blk: {
        const parent = paths.dirname(entry.origin_rel) orelse "";
        break :blk try paths.joinFwd(gpa, parent, name);
    } else try gpa.dupe(u8, entry.origin_rel);
    defer gpa.free(origin_rel);

    const dest = try paths.joinFwd(gpa, root, origin_rel);
    errdefer gpa.free(dest);
    if (exists(io, dest)) return error.DestinationExists;

    if (paths.dirname(dest)) |parent| try cwd().createDirPath(io, parent);

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const src = try std.fmt.bufPrint(&buf, "{s}/{d}", .{ trash, entry.id });
    try std.Io.Dir.renameAbsolute(src, dest, io);

    const manifest = try std.fmt.bufPrint(&buf, "{s}/{d}.origin", .{ trash, entry.id });
    cwd().deleteFile(io, manifest) catch {};
    return dest;
}

/// Empties the trash. Missing trash folder is not an error.
pub fn emptyTrash(io: std.Io, gpa: std.mem.Allocator, root: []const u8) void {
    const trash = trashDir(gpa, root) catch return;
    defer gpa.free(trash);
    cwd().deleteTree(io, trash) catch {};
}

/// Counts the files at or under `abs_path` (a file counts as 1).
pub fn countFiles(io: std.Io, gpa: std.mem.Allocator, abs_path: []const u8) usize {
    var dir = cwd().openDir(io, abs_path, .{ .iterate = true }) catch return 1;
    defer dir.close(io);
    var total: usize = 0;
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        switch (entry.kind) {
            .file => total += 1,
            .directory => {
                const child = paths.joinFwd(gpa, abs_path, entry.name) catch continue;
                defer gpa.free(child);
                total += countFiles(io, gpa, child);
            },
            else => {},
        }
    }
    return total;
}

/// Makes sure `<root>/.gitignore` exists and ignores `.zap/`.
pub fn ensureGitignore(io: std.Io, gpa: std.mem.Allocator, root: []const u8) !void {
    const gitignore = try paths.joinFwd(gpa, root, ".gitignore");
    defer gpa.free(gitignore);

    var buf: [16 * 1024]u8 = undefined;
    const existing = cwd().readFile(io, gitignore, &buf) catch "";

    var has_entry = false;
    var lines = std.mem.splitScalar(u8, existing, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \r");
        if (std.mem.eql(u8, trimmed, ".zap/") or std.mem.eql(u8, trimmed, ".zap")) {
            has_entry = true;
            break;
        }
    }
    if (has_entry) return;

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    if (existing.len != 0) {
        try out.appendSlice(gpa, existing);
        if (existing[existing.len - 1] != '\n') try out.append(gpa, '\n');
    }
    try out.appendSlice(gpa, ".zap/\n");
    try cwd().writeFile(io, .{ .sub_path = gitignore, .data = out.items });
}

// ---- tests ------------------------------------------------------------------

const TestProject = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    gpa: std.mem.Allocator,

    fn init(gpa: std.mem.Allocator) !TestProject {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(io, &buf);
        const root = try paths.normalizeAlloc(gpa, buf[0..len]);
        return .{ .tmp = tmp, .root = root, .gpa = gpa };
    }

    fn deinit(self: *TestProject) void {
        self.gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn path(self: *TestProject, rel: []const u8) ![]u8 {
        return paths.joinFwd(self.gpa, self.root, rel);
    }

    fn write(self: *TestProject, io: std.Io, rel: []const u8, data: []const u8) !void {
        const abs = try self.path(rel);
        defer self.gpa.free(abs);
        if (paths.dirname(abs)) |parent| try cwd().createDirPath(io, parent);
        try cwd().writeFile(io, .{ .sub_path = abs, .data = data });
    }

    fn read(self: *TestProject, io: std.Io, rel: []const u8, buf: []u8) ![]const u8 {
        const abs = try self.path(rel);
        defer self.gpa.free(abs);
        return cwd().readFile(io, abs, buf);
    }
};

test "createFile makes an empty file and refuses to clobber" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    const abs = try p.path("src/new.zig");
    defer gpa.free(abs);
    const src_dir = try p.path("src");
    defer gpa.free(src_dir);
    try cwd().createDirPath(io, src_dir);
    try createFile(io, abs);
    try std.testing.expect(exists(io, abs));
    try std.testing.expectError(error.PathAlreadyExists, createFile(io, abs));
}

test "renameSmart performs a case-only rename through a temp name" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "src/math.zig", "content");
    const old = try p.path("src/math.zig");
    defer gpa.free(old);
    const new = try p.path("src/Math.zig");
    defer gpa.free(new);

    try renameSmart(io, old, new);

    // The on-disk spelling changed: exactly one entry, named Math.zig.
    const src_dir = try p.path("src");
    defer gpa.free(src_dir);
    var dir = try cwd().openDir(io, src_dir, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        count += 1;
        try std.testing.expectEqualStrings("Math.zig", entry.name);
        // No leftover temp file.
        try std.testing.expect(!std.mem.startsWith(u8, entry.name, ".zap-tmp-"));
    }
    try std.testing.expectEqual(@as(usize, 1), count);

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("content", try p.read(io, "src/Math.zig", &buf));
}

test "move refuses an occupied destination and a move into itself" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "a.zig", "a");
    try p.write(io, "b.zig", "b");
    const a = try p.path("a.zig");
    defer gpa.free(a);
    const b = try p.path("b.zig");
    defer gpa.free(b);

    try std.testing.expectError(error.DestinationExists, move(io, a, b));

    const utils = try p.path("utils");
    defer gpa.free(utils);
    try createDir(io, utils);
    const inner = try paths.joinFwd(gpa, utils, "inner");
    defer gpa.free(inner);
    try createDir(io, inner);
    try std.testing.expectError(error.CannotMoveIntoSelf, move(io, utils, inner));
}

test "delete then restore puts the item back at its original path" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "src/utils/math.zig", "math content");
    const abs = try p.path("src/utils/math.zig");
    defer gpa.free(abs);

    const id = try trashItem(io, gpa, p.root, abs);
    try std.testing.expect(!exists(io, abs));

    const entries = try listTrash(io, gpa, p.root);
    defer freeTrash(gpa, entries);
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    try std.testing.expectEqual(id, entries[0].id);
    try std.testing.expectEqualStrings("src/utils/math.zig", entries[0].origin_rel);

    // Restore into a wiped parent: the folder is recreated.
    const src_dir = try p.path("src");
    defer gpa.free(src_dir);
    try cwd().deleteTree(io, src_dir);
    const restored = try restoreItem(io, gpa, p.root, entries[0], null);
    defer gpa.free(restored);
    try std.testing.expectEqualStrings(abs, restored);

    var buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("math content", try p.read(io, "src/utils/math.zig", &buf));

    // The trash is empty again.
    const after = try listTrash(io, gpa, p.root);
    defer freeTrash(gpa, after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "trashing a folder keeps its contents and restores them all" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "src/utils/math.zig", "m");
    try p.write(io, "src/utils/vector.zig", "v");
    const abs = try p.path("src/utils");
    defer gpa.free(abs);

    _ = try trashItem(io, gpa, p.root, abs);
    try std.testing.expect(!exists(io, abs));

    const entries = try listTrash(io, gpa, p.root);
    defer freeTrash(gpa, entries);
    const restored = try restoreItem(io, gpa, p.root, entries[0], null);
    defer gpa.free(restored);

    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings("m", try p.read(io, "src/utils/math.zig", &buf));
    try std.testing.expectEqualStrings("v", try p.read(io, "src/utils/vector.zig", &buf));
    try std.testing.expectEqual(@as(usize, 2), countFiles(io, gpa, abs));
}

test "restoring onto a taken path fails until a new name is given" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "math.zig", "original");
    const abs = try p.path("math.zig");
    defer gpa.free(abs);
    _ = try trashItem(io, gpa, p.root, abs);

    // The original path is taken while the item sits in the trash.
    try p.write(io, "math.zig", "replacement");

    const entries = try listTrash(io, gpa, p.root);
    defer freeTrash(gpa, entries);
    try std.testing.expectError(error.DestinationExists, restoreItem(io, gpa, p.root, entries[0], null));

    // With a new name it lands beside the replacement.
    const restored = try restoreItem(io, gpa, p.root, entries[0], "math2.zig");
    defer gpa.free(restored);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("original", try p.read(io, "math2.zig", &buf));
    try std.testing.expectEqualStrings("replacement", try p.read(io, "math.zig", &buf));
}

test "emptyTrash removes everything" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "a.zig", "a");
    try p.write(io, "b.zig", "b");
    const a = try p.path("a.zig");
    defer gpa.free(a);
    const b = try p.path("b.zig");
    defer gpa.free(b);
    _ = try trashItem(io, gpa, p.root, a);
    _ = try trashItem(io, gpa, p.root, b);

    emptyTrash(io, gpa, p.root);
    const entries = try listTrash(io, gpa, p.root);
    defer freeTrash(gpa, entries);
    try std.testing.expectEqual(@as(usize, 0), entries.len);
    // Emptying twice is not an error.
    emptyTrash(io, gpa, p.root);
}

test "ensureGitignore creates and appends idempotently" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try ensureGitignore(io, gpa, p.root);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(".zap/\n", try p.read(io, ".gitignore", &buf));

    // A second call changes nothing.
    try ensureGitignore(io, gpa, p.root);
    try std.testing.expectEqualStrings(".zap/\n", try p.read(io, ".gitignore", &buf));

    // An existing file keeps its content and gains the entry.
    try p.write(io, ".gitignore", "zig-out/\n");
    try ensureGitignore(io, gpa, p.root);
    try std.testing.expectEqualStrings("zig-out/\n.zap/\n", try p.read(io, ".gitignore", &buf));

    // Already present in some form: untouched.
    try p.write(io, ".gitignore", ".zap\n");
    try ensureGitignore(io, gpa, p.root);
    try std.testing.expectEqualStrings(".zap\n", try p.read(io, ".gitignore", &buf));
}
