//! The file navigator's data model: a scanned project tree plus the flattened
//! list of visible rows (entries and blue `[+]` insertion dots), focus, and
//! D-pad navigation.
//!
//! This module is pure logic over an in-memory snapshot — no rendering, no
//! SDL — so the layout invariant (a folder with n entries shows n+1 `[+]`
//! dots; an empty folder shows exactly one) and the navigation rules are all
//! unit-tested here. main.zig draws `rows` and forwards button presses.

const std = @import("std");
const paths = @import("paths.zig");

pub const Kind = enum { dir, file };

pub const Node = struct {
    /// Base name. Owned.
    name: []u8,
    /// Normalised absolute path. Owned.
    abs: []u8,
    kind: Kind,
    /// True for `build.zig` / `build.zig.zon` at the project root.
    pinned: bool = false,
    /// Index into `Snapshot.nodes`, or null for the root.
    parent: ?usize = null,
    /// Sorted child indices into `Snapshot.nodes`. Owned.
    children: []usize = &[_]usize{},
};

/// A scanned project tree. `nodes[0]` is always the root directory.
pub const Snapshot = struct {
    gpa: std.mem.Allocator,
    nodes: std.ArrayList(Node),
    /// abs path -> node index. Keys are borrowed from `nodes[].abs`.
    by_abs: std.StringHashMap(usize),

    pub fn init(gpa: std.mem.Allocator) Snapshot {
        return .{
            .gpa = gpa,
            .nodes = .empty,
            .by_abs = std.StringHashMap(usize).init(gpa),
        };
    }

    pub fn deinit(self: *Snapshot) void {
        for (self.nodes.items) |*n| {
            self.gpa.free(n.name);
            self.gpa.free(n.abs);
            self.gpa.free(n.children);
        }
        self.nodes.deinit(self.gpa);
        self.by_abs.deinit();
        self.* = undefined;
    }

    pub fn get(self: *const Snapshot, index: usize) Node {
        return self.nodes.items[index];
    }

    pub fn children(self: *const Snapshot, index: usize) []const usize {
        return self.nodes.items[index].children;
    }

    pub fn findByAbs(self: *const Snapshot, abs: []const u8) ?usize {
        return self.by_abs.get(abs);
    }
};

/// Folders and files that never appear in the navigator.
fn isHidden(name: []const u8) bool {
    if (name.len == 0) return true;
    if (name[0] == '.') return true; // dotfiles: .git, .zig-cache, .zap, .gitignore
    if (std.mem.eql(u8, name, "zig-out")) return true;
    return false;
}

fn isPinned(name: []const u8) bool {
    return std.mem.eql(u8, name, "build.zig") or std.mem.eql(u8, name, "build.zig.zon");
}

fn pinnedRank(node: Node) u8 {
    if (!node.pinned) return 2;
    if (std.mem.eql(u8, node.name, "build.zig")) return 0;
    return 1; // build.zig.zon
}

/// Orders a listing: pinned build files first (root only), then folders, then
/// files, each group alphabetically ignoring case.
fn lessThan(nodes: []const Node, a: usize, b: usize) bool {
    const na = nodes[a];
    const nb = nodes[b];
    const ra = pinnedRank(na);
    const rb = pinnedRank(nb);
    if (ra != rb) return ra < rb;
    if (na.kind != nb.kind) return na.kind == .dir; // folders before files
    return std.ascii.lessThanIgnoreCase(na.name, nb.name);
}

/// Scans `root_abs` into a Snapshot. Hidden entries are pruned; directories are
/// walked recursively.
pub fn scan(gpa: std.mem.Allocator, io: std.Io, root_abs: []const u8) !Snapshot {
    var snap = Snapshot.init(gpa);
    errdefer snap.deinit();

    const root_name = paths.basename(root_abs);
    _ = try snap.nodes.append(gpa, .{
        .name = try gpa.dupe(u8, root_name),
        .abs = try gpa.dupe(u8, root_abs),
        .kind = .dir,
    });
    try snap.by_abs.put(snap.nodes.items[0].abs, 0);

    try scanDir(&snap, io, 0, root_abs, true);
    return snap;
}

fn scanDir(snap: *Snapshot, io: std.Io, parent_index: usize, dir_abs: []const u8, is_root: bool) !void {
    const gpa = snap.gpa;
    var child_indices = std.ArrayList(usize).empty;
    errdefer child_indices.deinit(gpa);

    var dir = std.Io.Dir.cwd().openDir(io, dir_abs, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.NotDir => return,
        else => return err,
    };
    defer dir.close(io);

    var it = dir.iterate();
    while (try it.next(io)) |e| {
        if (isHidden(e.name)) continue;
        const kind: Kind = switch (e.kind) {
            .directory => .dir,
            .file => .file,
            else => continue,
        };
        const abs = try paths.joinFwd(gpa, dir_abs, e.name);
        const idx = snap.nodes.items.len;
        try snap.nodes.append(gpa, .{
            .name = try gpa.dupe(u8, e.name),
            .abs = abs, // ownership moves into the node
            .kind = kind,
            .pinned = is_root and isPinned(e.name),
            .parent = parent_index,
        });
        try snap.by_abs.put(snap.nodes.items[idx].abs, idx);
        try child_indices.append(gpa, idx);

        if (kind == .dir) try scanDir(snap, io, idx, snap.nodes.items[idx].abs, false);
    }

    std.mem.sort(usize, child_indices.items, snap.nodes.items, struct {
        fn lt(nodes: []const Node, a: usize, b: usize) bool {
            return lessThan(nodes, a, b);
        }
    }.lt);

    snap.nodes.items[parent_index].children = try child_indices.toOwnedSlice(gpa);
}

// ---- visible rows -----------------------------------------------------------

pub const Row = struct {
    tag: Tag,
    /// Indentation level; the root listing is 0.
    depth: usize,
    /// For `entry`: the node. For `plus`: the container node it inserts into.
    /// For `root` / `recently_deleted`: the root node (0).
    node: usize,
    /// For `plus`: 0 = the leading dot, i+1 = the dot after the i-th child.
    plus_index: usize = 0,

    pub const Tag = enum { root, entry, plus, recently_deleted };
};

pub const Mode = enum { browsing, carrying };

/// The navigator's interactive state: the snapshot, which folders are expanded,
/// the flattened rows, focus, and whether an entry is being carried (moved).
pub const State = struct {
    gpa: std.mem.Allocator,
    snap: Snapshot,
    /// Expanded folder abs paths. Keys owned. Survives rescans.
    expanded: std.StringHashMap(void),
    rows: std.ArrayList(Row),
    focus_row: usize = 0,
    /// Owned abs of the focused entry (for rescan stability), else null.
    focus_entry: ?[]u8 = null,
    /// Owned abs of the entry being moved, else null (browsing).
    carrying: ?[]u8 = null,
    trash_count: usize = 0,

    /// Scans `root_abs` and returns a ready state with collapsed folders.
    pub fn init(gpa: std.mem.Allocator, io: std.Io, root_abs: []const u8) !State {
        return .{
            .gpa = gpa,
            .snap = try scan(gpa, io, root_abs),
            .expanded = std.StringHashMap(void).init(gpa),
            .rows = .empty,
        };
    }

    /// Re-scans the tree from disk, keeping expansion and focus. When the
    /// focused entry disappeared, focus moves to its parent (restoreFocus).
    pub fn rescan(self: *State, io: std.Io) !void {
        const fresh = try scan(self.gpa, io, self.rootAbs());
        var old = self.snap;
        self.snap = fresh;
        old.deinit();
        try self.buildRows();
    }

    pub fn deinit(self: *State) void {
        const gpa = self.gpa;
        self.snap.deinit();
        var eit = self.expanded.keyIterator();
        while (eit.next()) |k| gpa.free(k.*);
        self.expanded.deinit();
        self.rows.deinit(gpa);
        if (self.focus_entry) |f| gpa.free(f);
        if (self.carrying) |c| gpa.free(c);
        self.* = undefined;
    }

    pub fn mode(self: *const State) Mode {
        return if (self.carrying != null) .carrying else .browsing;
    }

    pub fn rootAbs(self: *const State) []const u8 {
        return self.snap.nodes.items[0].abs;
    }

    pub fn focused(self: *const State) ?Row {
        if (self.focus_row >= self.rows.items.len) return null;
        return self.rows.items[self.focus_row];
    }

    pub fn focusedNode(self: *const State) ?Node {
        const row = self.focused() orelse return null;
        if (row.tag != .entry) return null;
        return self.snap.get(row.node);
    }

    pub fn isExpanded(self: *const State, abs: []const u8) bool {
        return self.expanded.contains(abs);
    }

    pub fn setExpanded(self: *State, abs: []const u8, on: bool) !void {
        if (on) {
            if (!self.expanded.contains(abs)) {
                try self.expanded.put(try self.gpa.dupe(u8, abs), {});
            }
        } else if (self.expanded.fetchRemove(abs)) |removed| {
            self.gpa.free(removed.key);
        }
    }

    /// Focuses the leading `[+]` inside a folder's listing.
    pub fn focusLeadingPlus(self: *State, folder_abs: []const u8) void {
        const idx = self.snap.findByAbs(folder_abs) orelse return;
        for (self.rows.items, 0..) |r, i| {
            if (r.tag == .plus and r.node == idx and r.plus_index == 0) {
                self.setFocusRow(i);
                return;
            }
        }
    }

    pub fn toggleExpanded(self: *State, abs: []const u8) !void {
        try self.setExpanded(abs, !self.isExpanded(abs));
    }

    /// Expands every ancestor folder of `abs` so it is visible.
    pub fn expandAncestors(self: *State, abs: []const u8) !void {
        var idx = self.snap.findByAbs(abs) orelse return;
        while (self.snap.get(idx).parent) |p| {
            try self.setExpanded(self.snap.get(p).abs, true);
            idx = p;
        }
    }

    // ---- row building -------------------------------------------------

    pub fn buildRows(self: *State) !void {
        self.rows.clearRetainingCapacity();
        if (self.carrying != null) {
            try self.rows.append(self.gpa, .{ .tag = .root, .depth = 0, .node = 0 });
        }
        try self.emitListing(0, 0);
        if (self.trash_count > 0) {
            try self.rows.append(self.gpa, .{ .tag = .recently_deleted, .depth = 0, .node = 0 });
        }
        try self.restoreFocus();
    }

    fn emitListing(self: *State, container: usize, depth: usize) !void {
        // A listing always opens with a `[+]`.
        try self.rows.append(self.gpa, .{ .tag = .plus, .depth = depth, .node = container, .plus_index = 0 });
        const kids = self.snap.children(container);
        for (kids, 0..) |child, i| {
            try self.rows.append(self.gpa, .{ .tag = .entry, .depth = depth, .node = child });
            if (self.snap.get(child).kind == .dir and self.isExpanded(self.snap.get(child).abs)) {
                try self.emitListing(child, depth + 1);
            }
            // ...and every entry is followed by a `[+]`.
            try self.rows.append(self.gpa, .{ .tag = .plus, .depth = depth, .node = container, .plus_index = i + 1 });
        }
    }

    fn restoreFocus(self: *State) !void {
        if (self.rows.items.len == 0) {
            self.focus_row = 0;
            return;
        }
        if (self.focus_entry) |abs| {
            if (self.findEntryRow(abs)) |row| {
                self.focus_row = row;
                return;
            }
            // The focused entry disappeared: fall back to its parent folder.
            if (paths.dirname(abs)) |parent| {
                if (self.findEntryRow(parent)) |row| {
                    self.setFocusRow(row);
                    return;
                }
            }
        }
        // Otherwise keep the row index in range, preferring a focusable row.
        const clamped = @min(self.focus_row, self.rows.items.len - 1);
        self.setFocusRow(clamped);
        if (!self.isFocusable(self.rows.items[self.focus_row])) {
            self.focus_row = self.firstFocusable() orelse 0;
        }
    }

    fn findEntryRow(self: *const State, abs: []const u8) ?usize {
        for (self.rows.items, 0..) |row, i| {
            if (row.tag != .entry) continue;
            if (paths.eql(self.snap.get(row.node).abs, abs)) return i;
        }
        return null;
    }

    /// Sets focus to a row index, recording the entry path for rescan stability.
    pub fn setFocusRow(self: *State, row: usize) void {
        self.focus_row = row;
        if (self.focus_entry) |f| self.gpa.free(f);
        self.focus_entry = null;
        if (row < self.rows.items.len and self.rows.items[row].tag == .entry) {
            self.focus_entry = self.gpa.dupe(u8, self.snap.get(self.rows.items[row].node).abs) catch null;
        }
    }

    fn firstFocusable(self: *const State) ?usize {
        for (self.rows.items, 0..) |row, i| {
            if (self.isFocusable(row)) return i;
        }
        return null;
    }

    /// In browsing every row takes focus. While carrying only the project root
    /// and folders outside the carried subtree do.
    pub fn isFocusable(self: *const State, row: Row) bool {
        const carried = self.carrying orelse return true;
        return switch (row.tag) {
            .root => true,
            .entry => blk: {
                const n = self.snap.get(row.node);
                if (n.kind != .dir) break :blk false;
                if (paths.eql(n.abs, carried)) break :blk false;
                if (paths.isInside(carried, n.abs)) break :blk false; // its own subfolder
                break :blk true;
            },
            .plus, .recently_deleted => false,
        };
    }

    // ---- navigation ---------------------------------------------------

    pub fn moveVertical(self: *State, dir: i32) void {
        if (self.rows.items.len == 0) return;
        var i: isize = @intCast(self.focus_row);
        const n: isize = @intCast(self.rows.items.len);
        while (true) {
            i += dir;
            if (i < 0 or i >= n) return; // fall off the edge: no move
            const row = self.rows.items[@intCast(i)];
            if (self.isFocusable(row)) {
                self.setFocusRow(@intCast(i));
                return;
            }
        }
    }

    pub fn moveUp(self: *State) void {
        self.moveVertical(-1);
    }
    pub fn moveDown(self: *State) void {
        self.moveVertical(1);
    }

    /// Right: expand a folder; if already expanded, move into it (its leading
    /// `[+]`).
    pub fn moveRight(self: *State) !void {
        const row = self.focused() orelse return;
        if (row.tag != .entry) return;
        const node = self.snap.get(row.node);
        if (node.kind != .dir) return;
        if (!self.isExpanded(node.abs)) {
            try self.setExpanded(node.abs, true);
            try self.buildRows();
            if (self.findEntryRow(node.abs)) |r| self.setFocusRow(r);
            return;
        }
        // Already expanded: focus the first row of its sublist (leading dot).
        for (self.rows.items, 0..) |r, i| {
            if (r.tag == .plus and r.node == row.node and r.depth == row.depth + 1 and r.plus_index == 0) {
                if (self.isFocusable(r)) {
                    self.setFocusRow(i);
                    return;
                }
            }
        }
    }

    /// Left: collapse a folder; if already collapsed (or focus is a file or a
    /// `[+]`), jump to the enclosing folder.
    pub fn moveLeft(self: *State) !void {
        const row = self.focused() orelse return;
        switch (row.tag) {
            .entry => {
                const node = self.snap.get(row.node);
                if (node.kind == .dir and self.isExpanded(node.abs)) {
                    try self.setExpanded(node.abs, false);
                    try self.buildRows();
                    if (self.findEntryRow(node.abs)) |r| self.setFocusRow(r);
                    return;
                }
                // A file or collapsed folder jumps to its parent folder.
                self.focusNode(node.parent);
            },
            // A `[+]` belongs to its container's listing; jump to that folder.
            .plus => self.focusNode(row.node),
            .root, .recently_deleted => {},
        }
    }

    /// Focuses the entry row for node `idx`, if it has one and it is focusable.
    /// The root (index 0) has no entry row, so this is a no-op there.
    fn focusNode(self: *State, idx: ?usize) void {
        const i = idx orelse return;
        const abs = self.snap.get(i).abs;
        if (self.findEntryRow(abs)) |r| {
            if (self.isFocusable(self.rows.items[r])) self.setFocusRow(r);
        }
    }

    // ---- open / carry -------------------------------------------------

    /// Expands the ancestors of `abs`, rebuilds rows and focuses its entry.
    pub fn focusEntry(self: *State, abs: []const u8) !void {
        try self.expandAncestors(abs);
        try self.buildRows();
        if (self.findEntryRow(abs)) |r| self.setFocusRow(r);
    }

    /// Opens the navigator focused on `current_file`, expanding its ancestors.
    /// Falls back to the first row when the file is not in the tree.
    pub fn openAt(self: *State, current_file: ?[]const u8) !void {
        if (current_file) |cf| {
            try self.expandAncestors(cf);
            try self.buildRows();
            if (self.findEntryRow(cf)) |r| {
                self.setFocusRow(r);
                return;
            }
        }
        try self.buildRows();
        self.focus_row = self.firstFocusable() orelse 0;
        if (self.rows.items.len != 0) self.setFocusRow(self.focus_row);
    }

    /// Begins carrying the focused entry (must be an entry). Returns false if
    /// the focus is not a movable entry.
    pub fn startCarry(self: *State) !bool {
        if (self.carrying != null) return false;
        const node = self.focusedNode() orelse return false;
        if (node.pinned) return false; // build files can't move
        self.carrying = try self.gpa.dupe(u8, node.abs);
        try self.buildRows();
        // The carried entry is no longer focusable; move to the first valid target.
        if (!self.isFocusable(self.rows.items[@min(self.focus_row, self.rows.items.len - 1)])) {
            self.focus_row = self.firstFocusable() orelse 0;
        }
        self.setFocusRow(self.focus_row);
        return true;
    }

    pub fn cancelCarry(self: *State) !void {
        if (self.carrying) |c| self.gpa.free(c);
        self.carrying = null;
        try self.buildRows();
    }

    /// The drop destination while carrying: the project root or the focused
    /// folder. Returns null when not carrying or focus is not a valid target.
    pub fn dropTarget(self: *const State) ?[]const u8 {
        if (self.carrying == null) return null;
        const row = self.focused() orelse return null;
        return switch (row.tag) {
            .root => self.rootAbs(),
            .entry => self.snap.get(row.node).abs, // isFocusable guarantees a folder
            else => null,
        };
    }
};

// ---- tests ------------------------------------------------------------------

const fsops = @import("fsops.zig");

const Tree = struct {
    tmp: std.testing.TmpDir,
    root: []u8,
    gpa: std.mem.Allocator,

    fn init(gpa: std.mem.Allocator) !Tree {
        const io = std.testing.io;
        var tmp = std.testing.tmpDir(.{});
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const len = try tmp.dir.realPath(io, &buf);
        const root = try paths.normalizeAlloc(gpa, buf[0..len]);
        return .{ .tmp = tmp, .root = root, .gpa = gpa };
    }
    fn deinit(self: *Tree) void {
        self.gpa.free(self.root);
        self.tmp.cleanup();
    }
    fn write(self: *Tree, io: std.Io, rel: []const u8) !void {
        const full = try paths.joinFwd(self.gpa, self.root, rel);
        defer self.gpa.free(full);
        if (paths.dirname(full)) |p| try std.Io.Dir.cwd().createDirPath(io, p);
        if (rel.len != 0 and rel[rel.len - 1] == '/') {
            try std.Io.Dir.cwd().createDirPath(io, full);
        } else {
            try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = "" });
        }
    }
    fn abs(self: *Tree, rel: []const u8) ![]u8 {
        return paths.joinFwd(self.gpa, self.root, rel);
    }
    /// Non-allocating form for lookups inside tests.
    fn absIn(self: *Tree, buf: []u8, rel: []const u8) ![]u8 {
        return std.fmt.bufPrint(buf, "{s}/{s}", .{ self.root, rel });
    }
};

fn countTag(rows: []const Row, tag: Row.Tag, container: ?usize) usize {
    var n: usize = 0;
    for (rows) |r| {
        if (r.tag != tag) continue;
        if (container) |c| {
            if (r.node != c) continue;
        }
        n += 1;
    }
    return n;
}

test "scan sorts folders before files and pins build files at root" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var t = try Tree.init(gpa);
    defer t.deinit();
    try t.write(io, "src/main.zig");
    try t.write(io, "build.zig");
    try t.write(io, "build.zig.zon");
    try t.write(io, "README.md");
    try t.write(io, "alpha/");
    try t.write(io, ".gitignore");
    try t.write(io, "zig-out/bin");
    try t.write(io, ".zap/trash/1");

    var snap = try scan(gpa, io, t.root);
    defer snap.deinit();

    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const root_kids = snap.children(0);
    // build.zig, build.zig.zon, then folders (alpha, src), then files (README.md).
    try std.testing.expectEqual(@as(usize, 5), root_kids.len);
    try std.testing.expectEqualStrings("build.zig", snap.get(root_kids[0]).name);
    try std.testing.expectEqualStrings("build.zig.zon", snap.get(root_kids[1]).name);
    try std.testing.expectEqualStrings("alpha", snap.get(root_kids[2]).name);
    try std.testing.expectEqualStrings("src", snap.get(root_kids[3]).name);
    try std.testing.expectEqualStrings("README.md", snap.get(root_kids[4]).name);
    // Hidden entries are pruned.
    try std.testing.expect(snap.findByAbs(try t.absIn(&pb, ".gitignore")) == null);
    try std.testing.expect(snap.findByAbs(try t.absIn(&pb, "zig-out")) == null);
    try std.testing.expect(snap.findByAbs(try t.absIn(&pb, ".zap")) == null);
}

test "insertion-dot invariant: empty folder has one [+], n entries have n+1" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var t = try Tree.init(gpa);
    defer t.deinit();
    try t.write(io, "empty/");
    try t.write(io, "three/a.zig");
    try t.write(io, "three/b.zig");
    try t.write(io, "three/c.zig");

    const snap = try scan(gpa, io, t.root);

    var st = State{
        .gpa = gpa,
        .snap = snap,
        .expanded = std.StringHashMap(void).init(gpa),
        .rows = .empty,
    };
    defer st.deinit();

    var pb: [std.fs.max_path_bytes]u8 = undefined;
    // Expand everything.
    try st.setExpanded(try t.absIn(&pb, "empty"), true);
    try st.setExpanded(try t.absIn(&pb, "three"), true);
    try st.buildRows();

    const empty_idx = snap.findByAbs(try t.absIn(&pb, "empty")).?;
    const three_idx = snap.findByAbs(try t.absIn(&pb, "three")).?;
    try std.testing.expectEqual(@as(usize, 1), countTag(st.rows.items, .plus, empty_idx));
    try std.testing.expectEqual(@as(usize, 4), countTag(st.rows.items, .plus, three_idx)); // 3 entries + 1
    // Root listing: empty, three (2 folders) -> 3 dots.
    try std.testing.expectEqual(@as(usize, 3), countTag(st.rows.items, .plus, 0));
}

test "openAt focuses the current file and expands its parents" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var t = try Tree.init(gpa);
    defer t.deinit();
    try t.write(io, "src/utils/math.zig");
    try t.write(io, "src/main.zig");

    const snap = try scan(gpa, io, t.root);
    var st = State{
        .gpa = gpa,
        .snap = snap,
        .expanded = std.StringHashMap(void).init(gpa),
        .rows = .empty,
    };
    defer st.deinit();

    var pb: [std.fs.max_path_bytes]u8 = undefined;
    try st.openAt(try t.absIn(&pb, "src/utils/math.zig"));

    const node = st.focusedNode().?;
    try std.testing.expectEqualStrings("math.zig", node.name);
    // Both ancestors expanded.
    try std.testing.expect(st.isExpanded(try t.absIn(&pb, "src")));
    try std.testing.expect(st.isExpanded(try t.absIn(&pb, "src/utils")));
}

test "vertical navigation walks entries and dots in visual order" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var t = try Tree.init(gpa);
    defer t.deinit();
    try t.write(io, "a.zig");
    try t.write(io, "b.zig");

    const snap = try scan(gpa, io, t.root);
    var st = State{ .gpa = gpa, .snap = snap, .expanded = std.StringHashMap(void).init(gpa), .rows = .empty };
    defer st.deinit();
    try st.buildRows();

    // Rows: [+] a.zig [+] b.zig [+]  (5 rows)
    try std.testing.expectEqual(@as(usize, 5), st.rows.items.len);
    st.setFocusRow(0);
    try std.testing.expectEqual(Row.Tag.plus, st.focused().?.tag);
    st.moveDown();
    try std.testing.expectEqual(Row.Tag.entry, st.focused().?.tag); // a.zig
    st.moveDown();
    try std.testing.expectEqual(Row.Tag.plus, st.focused().?.tag);
    st.moveUp();
    try std.testing.expectEqualStrings("a.zig", st.focusedNode().?.name);
    // Falling off the top is a no-op.
    st.setFocusRow(0);
    st.moveUp();
    try std.testing.expectEqual(@as(usize, 0), st.focus_row);
}

test "right expands then descends; left collapses then jumps to parent" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var t = try Tree.init(gpa);
    defer t.deinit();
    try t.write(io, "src/main.zig");

    const snap = try scan(gpa, io, t.root);
    var st = State{ .gpa = gpa, .snap = snap, .expanded = std.StringHashMap(void).init(gpa), .rows = .empty };
    defer st.deinit();
    try st.buildRows();

    var pb: [std.fs.max_path_bytes]u8 = undefined;
    // Focus the src folder (root listing: [+] src [+] -> entry at row 1).
    st.setFocusRow(1);
    try std.testing.expectEqualStrings("src", st.focusedNode().?.name);

    // Right expands (stays on src).
    try st.moveRight();
    try std.testing.expect(st.isExpanded(try t.absIn(&pb, "src")));
    try std.testing.expectEqualStrings("src", st.focusedNode().?.name);
    // Right again descends into src's leading dot.
    try st.moveRight();
    try std.testing.expectEqual(Row.Tag.plus, st.focused().?.tag);
    try std.testing.expectEqual(@as(usize, 1), st.focused().?.depth);

    // Left from a dot jumps to the parent folder entry (src).
    try st.moveLeft();
    try std.testing.expectEqualStrings("src", st.focusedNode().?.name);
    // Left on an expanded folder collapses it (stays on src).
    try st.moveLeft();
    try std.testing.expect(!st.isExpanded(try t.absIn(&pb, "src")));
    try std.testing.expectEqualStrings("src", st.focusedNode().?.name);
}

test "carrying focuses only folders, skipping the carried subtree" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var t = try Tree.init(gpa);
    defer t.deinit();
    try t.write(io, "src/inner/x.zig");
    try t.write(io, "docs/readme.md");

    const snap = try scan(gpa, io, t.root);
    var st = State{ .gpa = gpa, .snap = snap, .expanded = std.StringHashMap(void).init(gpa), .rows = .empty };
    defer st.deinit();
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    try st.setExpanded(try t.absIn(&pb, "src"), true);
    try st.buildRows();

    // Focus src and start carrying it.
    const src_row = st.findEntryRow(try t.absIn(&pb, "src")).?;
    st.setFocusRow(src_row);
    try std.testing.expect(try st.startCarry());
    try std.testing.expectEqual(Mode.carrying, st.mode());

    // Every focusable entry row is a folder outside the carried subtree.
    const src_abs = try t.absIn(&pb, "src");
    for (st.rows.items) |row| {
        if (!st.isFocusable(row)) continue;
        if (row.tag == .entry) {
            const n = snap.get(row.node);
            try std.testing.expectEqual(Kind.dir, n.kind);
            try std.testing.expect(!paths.isInside(src_abs, n.abs));
        }
    }
    // docs is a valid drop target.
    const docs_row = st.findEntryRow(try t.absIn(&pb, "docs")).?;
    try std.testing.expect(st.isFocusable(st.rows.items[docs_row]));

    try st.cancelCarry();
    try std.testing.expectEqual(Mode.browsing, st.mode());
}

test "recently deleted row appears only when the trash is non-empty" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var t = try Tree.init(gpa);
    defer t.deinit();
    try t.write(io, "a.zig");

    const snap = try scan(gpa, io, t.root);
    var st = State{ .gpa = gpa, .snap = snap, .expanded = std.StringHashMap(void).init(gpa), .rows = .empty };
    defer st.deinit();

    st.trash_count = 0;
    try st.buildRows();
    try std.testing.expectEqual(@as(usize, 0), countTag(st.rows.items, .recently_deleted, null));

    st.trash_count = 2;
    try st.buildRows();
    try std.testing.expectEqual(@as(usize, 1), countTag(st.rows.items, .recently_deleted, null));
    // It is the last row.
    try std.testing.expectEqual(Row.Tag.recently_deleted, st.rows.items[st.rows.items.len - 1].tag);
}
