//! Minimal external-change watcher.
//!
//! Snapshots the mtime of every visible directory under the project root and
//! reports when any of them changes between polls (a file created, deleted or
//! renamed touches its directory's mtime). Content-only edits do not change a
//! directory mtime, but the navigator only cares about tree shape; the import
//! index refresh is driven by the same signal plus Zap's own edits.
//!
//! Deliberately a polling implementation behind a tiny interface so a native
//! watcher (ReadDirectoryChangesW / FSEvents / inotify) can replace it later.

const std = @import("std");
const paths = @import("paths.zig");

pub const Watcher = struct {
    gpa: std.mem.Allocator,
    root: []u8,
    /// dir path (owned) -> last seen mtime in nanoseconds.
    seen: std.StringHashMap(i128),
    primed: bool = false,

    pub fn init(gpa: std.mem.Allocator, root: []const u8) !Watcher {
        return .{
            .gpa = gpa,
            .root = try gpa.dupe(u8, root),
            .seen = std.StringHashMap(i128).init(gpa),
        };
    }

    pub fn deinit(self: *Watcher) void {
        var it = self.seen.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.seen.deinit();
        self.gpa.free(self.root);
        self.* = undefined;
    }

    /// Re-points the watcher at a new project root.
    pub fn reset(self: *Watcher, root: []const u8) !void {
        var it = self.seen.keyIterator();
        while (it.next()) |k| self.gpa.free(k.*);
        self.seen.clearRetainingCapacity();
        self.gpa.free(self.root);
        self.root = try self.gpa.dupe(u8, root);
        self.primed = false;
    }

    const Sample = struct { key: []u8, mtime: i128 };

    /// Scans directory mtimes. The first call only builds the baseline and
    /// reports no change; later calls return true when any directory mtime
    /// differs, appeared, or disappeared.
    pub fn poll(self: *Watcher, io: std.Io) bool {
        var fresh = std.StringHashMap(i128).init(self.gpa);
        var fresh_keys = std.ArrayList(Sample).empty;
        defer fresh_keys.deinit(self.gpa);
        defer {
            // Free any keys that never made it into a map (error paths).
            for (fresh_keys.items) |s| {
                if (!fresh.contains(s.key)) self.gpa.free(s.key);
            }
            var it = fresh.keyIterator();
            while (it.next()) |k| self.gpa.free(k.*);
            fresh.deinit();
        }

        self.collect(io, self.root, &fresh, &fresh_keys) catch {};

        var changed = self.seen.count() != fresh.count();
        if (!changed) {
            var it = fresh.iterator();
            while (it.next()) |entry| {
                const old = self.seen.get(entry.key_ptr.*) orelse {
                    changed = true;
                    break;
                };
                if (old != entry.value_ptr.*) {
                    changed = true;
                    break;
                }
            }
        }

        // Replace the stored snapshot with the fresh one, reusing keys: drop
        // the old map (freeing its keys) and move `fresh` into place.
        {
            var it = self.seen.keyIterator();
            while (it.next()) |k| self.gpa.free(k.*);
            self.seen.deinit();
        }
        self.seen = fresh;
        // Disarm the defers: the keys now belong to self.seen.
        fresh_keys.clearRetainingCapacity();
        fresh = std.StringHashMap(i128).init(self.gpa);

        if (!self.primed) {
            self.primed = true;
            return false;
        }
        return changed;
    }

    fn collect(
        self: *Watcher,
        io: std.Io,
        dir_path: []const u8,
        out: *std.StringHashMap(i128),
        keys: *std.ArrayList(Sample),
    ) !void {
        const cwd = std.Io.Dir.cwd();
        var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);

        const stat = dir.stat(io) catch return;
        const key = try self.gpa.dupe(u8, dir_path);
        // The keys list owns `key` from here: poll's defer frees it unless it
        // made it into `out`.
        try keys.append(self.gpa, .{ .key = key, .mtime = stat.mtime.nanoseconds });
        try out.put(key, stat.mtime.nanoseconds);

        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.kind != .directory) continue;
            if (entry.name.len == 0 or entry.name[0] == '.') continue; // dotfiles, .zig-cache, .zap
            if (std.mem.eql(u8, entry.name, "zig-out")) continue;
            const child = try paths.joinFwd(self.gpa, dir_path, entry.name);
            defer self.gpa.free(child);
            try self.collect(io, child, out, keys);
        }
    }
};

test "first poll primes, a new directory reports a change" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(io, &buf);
    const root = try paths.normalizeAlloc(gpa, buf[0..len]);
    defer gpa.free(root);

    var w = try Watcher.init(gpa, root);
    defer w.deinit();

    // Baseline: no change reported.
    try std.testing.expect(!w.poll(io));
    // Nothing changed: still no change.
    try std.testing.expect(!w.poll(io));

    // A new subdirectory changes the tree.
    const sub = try paths.joinFwd(gpa, root, "new_dir");
    defer gpa.free(sub);
    try std.Io.Dir.cwd().createDirPath(io, sub);
    try std.testing.expect(w.poll(io));
    // And settles afterwards.
    try std.testing.expect(!w.poll(io));
}
