//! Path helpers shared by the navigator, the import index and the rename
//! engine.
//!
//! Everything here works on *normalised* paths: forward-slash separators on
//! every OS, no `.` or `..` components, no duplicate or trailing separators.
//! Import strings written into source are always forward-slash relative
//! paths, whatever platform Zap runs on, because that is what Zig expects.

const std = @import("std");
const builtin = @import("builtin");

/// Windows and macOS file systems are case-insensitive in practice, and the
/// spec asks for collision behaviour to match, so path *comparison* ignores
/// case there. POSIX stays exact.
pub const paths_ignore_case = builtin.os.tag == .windows or builtin.os.tag == .macos;

pub fn eql(a: []const u8, b: []const u8) bool {
    return if (paths_ignore_case)
        std.ascii.eqlIgnoreCase(a, b)
    else
        std.mem.eql(u8, a, b);
}

/// Rewrites every `\` in `path` to `/`, in place, and returns it.
pub fn toForwardSlash(path: []u8) []u8 {
    for (path) |*ch| {
        if (ch.* == '\\') ch.* = '/';
    }
    return path;
}

/// The Windows drive designator (`C:`) if the path starts with one, else "".
fn drivePrefix(path: []const u8) []const u8 {
    if (path.len >= 2 and path[1] == ':' and std.ascii.isAlphanumeric(path[0])) {
        return path[0..2];
    }
    return "";
}

/// Splits a forward-slash path into its root prefix and its components.
/// The root is `C:` for Windows-style paths, `/` for POSIX-absolute ones,
/// and empty for relative paths.
fn splitRoot(path: []const u8) struct { root: []const u8, rest: []const u8 } {
    const drive = drivePrefix(path);
    if (drive.len != 0) return .{ .root = drive, .rest = path[2..] };
    if (std.mem.startsWith(u8, path, "/")) return .{ .root = "/", .rest = path };
    return .{ .root = "", .rest = path };
}

/// Appends the components of `s` (split on `/`) to `out`, resolving `.` and
/// `..` against what is already there. `..` at a relative root accumulates;
/// at an absolute root it is a no-op.
fn appendComponents(out: *std.ArrayList(u8), gpa: std.mem.Allocator, s: []const u8) !void {
    var it = std.mem.splitScalar(u8, s, '/');
    while (it.next()) |raw| {
        if (raw.len == 0 or std.mem.eql(u8, raw, ".")) continue;
        if (std.mem.eql(u8, raw, "..")) {
            const rl = rootLen(out.items);
            var body = out.items[rl..];
            while (body.len > 0 and body[body.len - 1] == '/') body = body[0 .. body.len - 1];
            const last_comp = if (std.mem.lastIndexOfScalar(u8, body, '/')) |at| body[at + 1 ..] else body;
            if (rl == 0 and (body.len == 0 or std.mem.eql(u8, last_comp, ".."))) {
                if (out.items.len != 0 and out.items[out.items.len - 1] != '/') try out.append(gpa, '/');
                try out.appendSlice(gpa, "..");
            } else if (last_comp.len != 0) {
                const new_len = if (std.mem.lastIndexOfScalar(u8, body, '/')) |at| rl + at + 1 else rl;
                out.shrinkRetainingCapacity(new_len);
            }
            continue;
        }
        if (out.items.len != 0 and out.items[out.items.len - 1] != '/') {
            try out.append(gpa, '/');
        }
        try out.appendSlice(gpa, raw);
    }
}

fn rootLen(path: []const u8) usize {
    const drive = drivePrefix(path);
    if (drive.len != 0) return 2;
    if (std.mem.startsWith(u8, path, "/")) return 1;
    return 0;
}

/// Returns `path` with `\` converted to `/` and all `.`/`..`/duplicate
/// separators resolved. Absolute stays absolute; leading `..` components of a
/// relative path are preserved. Caller owns the result.
pub fn normalizeAlloc(gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    // Work on a forward-slash copy so Windows separators normalise too.
    const fwd = try gpa.dupe(u8, path);
    defer gpa.free(fwd);
    _ = toForwardSlash(fwd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, path.len + 1);

    const split = splitRoot(fwd);
    try out.appendSlice(gpa, split.root);
    try appendComponents(&out, gpa, split.rest);
    // Drop trailing separators left behind by `..` pops, keeping roots intact.
    while (out.items.len > rootLen(out.items) and out.items[out.items.len - 1] == '/') {
        out.shrinkRetainingCapacity(out.items.len - 1);
    }
    return out.toOwnedSlice(gpa);
}

/// Joins two paths with a single `/` between them, without normalising.
/// An absolute `b` replaces `a`. Caller owns the result.
pub fn joinFwd(gpa: std.mem.Allocator, a: []const u8, b: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(b) or drivePrefix(b).len != 0) {
        return normalizeAlloc(gpa, b);
    }
    if (a.len == 0) return normalizeAlloc(gpa, b);
    const sep: usize = if (a[a.len - 1] == '/') 0 else 1;
    var out = try std.ArrayList(u8).initCapacity(gpa, a.len + sep + b.len);
    defer out.deinit(gpa);
    out.appendSliceAssumeCapacity(a);
    if (sep != 0) out.appendAssumeCapacity('/');
    out.appendSliceAssumeCapacity(b);
    return normalizeAlloc(gpa, out.items);
}

/// True when `child` is `parent` itself or lives under it. Both paths must be
/// normalised (forward slashes, no `..`).
pub fn isInside(parent: []const u8, child: []const u8) bool {
    if (child.len < parent.len) return false;
    if (!eql(child[0..parent.len], parent)) return false;
    if (child.len == parent.len) return true;
    return child[parent.len] == '/';
}

/// Splits a normalised path into the components after the root.
pub fn components(path: []const u8) std.mem.SplitIterator(u8, .scalar) {
    const split = splitRoot(path);
    return std.mem.splitScalar(u8, std.mem.trim(u8, split.rest, "/"), '/');
}

/// The relative path from the *folder holding* `from_file` to `to`, with
/// forward slashes and no leading `./`. This is exactly the string that goes
/// inside `@import("...")`. Both inputs must be normalised absolute paths on
/// the same root. Caller owns the result.
pub fn relativeImport(gpa: std.mem.Allocator, from_file: []const u8, to: []const u8) ![]u8 {
    const from_dir = dirname(from_file) orelse from_file;
    return relativeTo(gpa, from_dir, to);
}

/// The relative path from directory `from_dir` to `to`, forward-slashed.
/// Caller owns the result.
pub fn relativeTo(gpa: std.mem.Allocator, from_dir: []const u8, to: []const u8) ![]u8 {
    // Walk both component lists, dropping the shared prefix.
    var from_it = components(from_dir);
    var to_it = components(to);

    var ups: usize = 0;
    var from_parts: std.ArrayList([]const u8) = .empty;
    defer from_parts.deinit(gpa);
    var to_parts: std.ArrayList([]const u8) = .empty;
    defer to_parts.deinit(gpa);

    // Collect first so the case-insensitive compare can look ahead properly.
    while (from_it.next()) |part| try from_parts.append(gpa, part);
    while (to_it.next()) |part| try to_parts.append(gpa, part);

    var shared: usize = 0;
    while (shared < from_parts.items.len and shared < to_parts.items.len) : (shared += 1) {
        if (!eql(from_parts.items[shared], to_parts.items[shared])) break;
    }
    ups = from_parts.items.len - shared;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var i: usize = 0;
    while (i < ups) : (i += 1) {
        if (out.items.len != 0) try out.append(gpa, '/');
        try out.appendSlice(gpa, "..");
    }
    for (to_parts.items[shared..]) |part| {
        if (out.items.len != 0) try out.append(gpa, '/');
        try out.appendSlice(gpa, part);
    }
    if (out.items.len == 0) return gpa.dupe(u8, ".");
    return out.toOwnedSlice(gpa);
}

/// The folder part of a normalised path, or null at a root.
pub fn dirname(path: []const u8) ?[]const u8 {
    const at = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    const drive = drivePrefix(path);
    // Keep "C:/" intact rather than cutting to "C:".
    if (drive.len != 0 and at <= 2) return if (at == 2) path[0..3] else null;
    if (at == 0) return "/";
    return path[0..at];
}

/// The last component of a normalised path.
pub fn basename(path: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[at + 1 ..];
}

/// `math.zig` -> `math`. A name without a dot returns itself.
pub fn stem(name: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, name, '.') orelse return name;
    if (at == 0) return name; // dotfiles keep their whole name
    return name[0..at];
}

/// `.zig` including the dot, or "" when there is none.
pub fn extension(name: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, name, '.') orelse return "";
    if (at == 0) return "";
    return name[at..];
}

/// Resolves a possibly-relative import string against the importing file.
/// The result is normalised; caller owns it. `import_str` must not be empty.
pub fn resolveImport(gpa: std.mem.Allocator, from_file: []const u8, import_str: []const u8) ![]u8 {
    const from_dir = dirname(from_file) orelse from_file;
    return joinFwd(gpa, from_dir, import_str);
}

test "normalize collapses dots, duplicates and backslashes" {
    const gpa = std.testing.allocator;
    {
        const n = try normalizeAlloc(gpa, "C:\\proj\\src\\..\\src\\utils\\.\\math.zig");
        defer gpa.free(n);
        try std.testing.expectEqualStrings("C:/proj/src/utils/math.zig", n);
    }
    {
        const n = try normalizeAlloc(gpa, "/home/u/p//a/../b/./c");
        defer gpa.free(n);
        try std.testing.expectEqualStrings("/home/u/p/b/c", n);
    }
    {
        const n = try normalizeAlloc(gpa, "a/b/../..");
        defer gpa.free(n);
        try std.testing.expectEqualStrings("", n);
    }
    {
        const n = try normalizeAlloc(gpa, "a/b/..");
        defer gpa.free(n);
        try std.testing.expectEqualStrings("a", n);
    }
    {
        const n = try normalizeAlloc(gpa, "C:/");
        defer gpa.free(n);
        try std.testing.expectEqualStrings("C:", n);
    }
    {
        const n = try normalizeAlloc(gpa, "C:/x/..");
        defer gpa.free(n);
        try std.testing.expectEqualStrings("C:", n);
    }
}

test "relative import in the same folder is just the name" {
    const gpa = std.testing.allocator;
    const r = try relativeImport(gpa, "/p/src/main.zig", "/p/src/util.zig");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("util.zig", r);
}

test "relative import into a child folder" {
    const gpa = std.testing.allocator;
    const r = try relativeImport(gpa, "/p/src/main.zig", "/p/src/utils/math.zig");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("utils/math.zig", r);
}

test "relative import into the parent folder" {
    const gpa = std.testing.allocator;
    const r = try relativeImport(gpa, "/p/src/utils/math.zig", "/p/src/main.zig");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("../main.zig", r);
}

test "relative import into a sibling folder" {
    const gpa = std.testing.allocator;
    const r = try relativeImport(gpa, "/p/src/a/one.zig", "/p/src/b/two.zig");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("../b/two.zig", r);
}

test "relative import with deep nesting" {
    const gpa = std.testing.allocator;
    const r = try relativeImport(gpa, "/p/src/a/b/c/deep.zig", "/p/x/y.zig");
    defer gpa.free(r);
    try std.testing.expectEqualStrings("../../../../x/y.zig", r);
}

test "relative import on Windows paths uses forward slashes" {
    const gpa = std.testing.allocator;
    const from = try normalizeAlloc(gpa, "C:\\proj\\src\\main.zig");
    defer gpa.free(from);
    const to = try normalizeAlloc(gpa, "C:\\proj\\src\\utils\\math.zig");
    defer gpa.free(to);
    const r = try relativeImport(gpa, from, to);
    defer gpa.free(r);
    try std.testing.expectEqualStrings("utils/math.zig", r);
}

test "isInside recognises parents, self and strangers" {
    try std.testing.expect(isInside("/p/src", "/p/src/utils/math.zig"));
    try std.testing.expect(isInside("/p/src", "/p/src"));
    try std.testing.expect(!isInside("/p/src", "/p/srcx/a.zig"));
    try std.testing.expect(!isInside("/p/src/utils", "/p/src"));
}

test "resolveImport joins against the importing file's folder" {
    const gpa = std.testing.allocator;
    {
        const r = try resolveImport(gpa, "/p/src/main.zig", "utils/math.zig");
        defer gpa.free(r);
        try std.testing.expectEqualStrings("/p/src/utils/math.zig", r);
    }
    {
        const r = try resolveImport(gpa, "/p/src/a/x.zig", "../../b/y.zig");
        defer gpa.free(r);
        try std.testing.expectEqualStrings("/p/b/y.zig", r);
    }
}

test "stem and extension split names" {
    try std.testing.expectEqualStrings("math", stem("math.zig"));
    try std.testing.expectEqualStrings("build.zig", stem("build.zig.zon"));
    try std.testing.expectEqualStrings("noext", stem("noext"));
    try std.testing.expectEqualStrings(".zon", extension("build.zig.zon"));
    try std.testing.expectEqualStrings("", extension("noext"));
}

test "dirname and basename on normalised paths" {
    try std.testing.expectEqualStrings("/p/src", dirname("/p/src/main.zig").?);
    try std.testing.expectEqualStrings("/", dirname("/main.zig").?);
    try std.testing.expectEqualStrings("main.zig", basename("/p/src/main.zig"));
    try std.testing.expectEqualStrings("C:/", dirname("C:/main.zig").?);
}
