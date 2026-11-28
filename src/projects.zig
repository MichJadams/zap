//! Creates and locates Zag projects. Every project lives under one standard
//! store so the IDE can find them again without the user picking a folder.

const std = @import("std");
const builtin = @import("builtin");
const fsops = @import("fsops.zig");

pub const app_dir_name = "zag";

/// Returns the directory that holds every Zag project, creating nothing.
/// Caller owns the returned memory.
///
/// * Windows: `%APPDATA%\zag\projects`
/// * macOS:   `$HOME/Library/Application Support/zag/projects`
/// * other:   `$XDG_DATA_HOME/zag/projects`, else `$HOME/.local/share/zag/projects`
pub fn rootPath(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) ![]u8 {
    return switch (builtin.os.tag) {
        .windows => blk: {
            const appdata = env.get("APPDATA") orelse return error.AppDataDirUnavailable;
            break :blk try std.fs.path.join(gpa, &.{ appdata, app_dir_name, "projects" });
        },
        .macos => blk: {
            const home = env.get("HOME") orelse return error.HomeDirUnavailable;
            break :blk try std.fs.path.join(gpa, &.{ home, "Library", "Application Support", app_dir_name, "projects" });
        },
        else => blk: {
            if (env.get("XDG_DATA_HOME")) |xdg| {
                break :blk try std.fs.path.join(gpa, &.{ xdg, app_dir_name, "projects" });
            }
            const home = env.get("HOME") orelse return error.HomeDirUnavailable;
            break :blk try std.fs.path.join(gpa, &.{ home, ".local", "share", app_dir_name, "projects" });
        },
    };
}

pub const Created = struct {
    /// Absolute path to the project directory.
    dir: []u8,
    /// Absolute path to the project's root source file.
    root_file: []u8,

    pub fn deinit(self: Created, gpa: std.mem.Allocator) void {
        gpa.free(self.dir);
        gpa.free(self.root_file);
    }
};

/// Creates `<root>/<name>` containing a single source file. Build files are
/// deliberately not generated — they are something the user adds themselves.
/// If that directory is already taken, a numeric suffix is added so callers
/// always get a fresh one.
pub fn create(
    io: std.Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    name: []const u8,
) !Created {
    const root = try rootPath(gpa, env);
    defer gpa.free(root);

    const cwd = std.Io.Dir.cwd();
    try cwd.createDirPath(io, root);

    const dir = try uniqueDir(gpa, io, root, name);
    errdefer gpa.free(dir);
    try cwd.createDirPath(io, dir);

    // The project's own ignore file keeps Zap's local state out of git.
    try fsops.ensureGitignore(io, gpa, dir);

    const root_file = try std.fs.path.join(gpa, &.{ dir, "src", "main.zig" });
    errdefer gpa.free(root_file);

    try writeSource(io, gpa, dir, name, root_file);

    return .{ .dir = dir, .root_file = root_file };
}

fn uniqueDir(gpa: std.mem.Allocator, io: std.Io, root: []const u8, name: []const u8) ![]u8 {
    const cwd = std.Io.Dir.cwd();
    var suffix: usize = 0;
    while (suffix < 1000) : (suffix += 1) {
        const dir = if (suffix == 0)
            try std.fs.path.join(gpa, &.{ root, name })
        else
            try std.fmt.allocPrint(gpa, "{s}{s}{s}-{d}", .{ root, std.fs.path.sep_str, name, suffix + 1 });
        if (cwd.openDir(io, dir, .{})) |handle| {
            handle.close(io);
            gpa.free(dir);
            continue;
        } else |err| switch (err) {
            error.FileNotFound => return dir,
            else => return err,
        }
    }
    return error.TooManyProjects;
}

fn writeSource(io: std.Io, gpa: std.mem.Allocator, dir: []const u8, name: []const u8, root_file: []const u8) !void {
    _ = name;
    const cwd = std.Io.Dir.cwd();
    const src_dir = try std.fs.path.join(gpa, &.{ dir, "src" });
    defer gpa.free(src_dir);
    try cwd.createDirPath(io, src_dir);

    // A new file is intentionally empty: the editor opens it with a single
    // addition dot, and everything in it is something the user chose to add.
    try cwd.writeFile(io, .{ .sub_path = root_file, .data = "" });
}

test "rootPath follows the platform convention" {
    const gpa = std.testing.allocator;
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("APPDATA", "C:\\Users\\test\\AppData\\Roaming");
    try env.put("HOME", "/home/test");
    try env.put("XDG_DATA_HOME", "/home/test/.local/share");

    const root = try rootPath(gpa, &env);
    defer gpa.free(root);
    if (builtin.os.tag == .windows) {
        try std.testing.expect(std.mem.endsWith(u8, root, "zag\\projects") or std.mem.endsWith(u8, root, "zag/projects"));
    } else if (builtin.os.tag == .macos) {
        try std.testing.expect(std.mem.indexOf(u8, root, "Application Support") != null);
    } else {
        try std.testing.expectEqualStrings("/home/test/.local/share/zag/projects", root);
    }
}

test "create writes only a source file" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();

    // Point the project store at a private temp directory.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var base_buf: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &base_buf);
    const base = base_buf[0..base_len];
    try env.put("XDG_DATA_HOME", base);
    try env.put("HOME", base);
    try env.put("APPDATA", base);

    const created = try create(io, gpa, &env, "brave_otter");
    defer created.deinit(gpa);

    try std.testing.expect(std.mem.endsWith(u8, created.dir, "brave_otter"));

    const cwd = std.Io.Dir.cwd();
    var buf: [4096]u8 = undefined;
    const main_source = try cwd.readFile(io, created.root_file, &buf);
    // New files contain nothing: the editor supplies the first addition dot.
    try std.testing.expectEqualStrings("", main_source);

    // Build files are the user's choice to add, never generated for them.
    var build_path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const build_zig = try std.fmt.bufPrintSentinel(&build_path_buf, "{s}{s}build.zig", .{ created.dir, std.fs.path.sep_str }, 0);
    try std.testing.expectError(error.FileNotFound, cwd.access(io, build_zig, .{}));

    // Project creation ignores Zap's local state directory.
    var ignore_buf: [std.fs.max_path_bytes]u8 = undefined;
    const gitignore = try std.fmt.bufPrintSentinel(&ignore_buf, "{s}{s}.gitignore", .{ created.dir, std.fs.path.sep_str }, 0);
    var ignore_content: [256]u8 = undefined;
    const ignore = try cwd.readFile(io, gitignore, &ignore_content);
    try std.testing.expect(std.mem.indexOf(u8, ignore, ".zap/") != null);

    // A second project with the same name must not collide with the first.
    const second = try create(io, gpa, &env, "brave_otter");
    defer second.deinit(gpa);
    try std.testing.expect(!std.mem.eql(u8, created.dir, second.dir));
}
