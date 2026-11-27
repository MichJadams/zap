//! The rename/move engine: plans every change an operation implies, then
//! applies it as one transaction.
//!
//! A plan collects, from the import index (never a text search):
//!   * every `@import` string whose resolved path is the renamed file or lies
//!     inside the renamed folder,
//!   * every `build.zig` string literal matching the old project-relative
//!     path (exactly for a file, as a prefix for a folder),
//!   * top-level bindings in importing files named after the old stem (files
//!     only), offered to the user as a pre-selected toggle,
//!   * module-root violations, which block the operation.
//!
//! `apply` runs the transaction in the spec's order — (1) rename on disk,
//! (2) rewrite importers, (3) rewrite build.zig — rolling back completed
//! steps in reverse order if any step fails. New import strings are always
//! recomputed from the importer's new absolute path and the target's new
//! absolute path (paths.relativeImport), never patched from the old string.

const std = @import("std");
const paths = @import("paths.zig");
const fsops = @import("fsops.zig");
const import_index = @import("import_index.zig");

/// One string-literal rewrite inside one file.
pub const Edit = struct {
    /// Normalised absolute path of the file to rewrite. This is the file's
    /// path *after* the disk rename (apply rewrites importers after step 1).
    /// Owned.
    file: []u8,
    /// Byte range of the literal content (quotes excluded).
    start: usize,
    end: usize,
    /// Owned.
    old_text: []u8,
    /// Owned.
    new_text: []u8,

    fn deinit(self: Edit, gpa: std.mem.Allocator) void {
        gpa.free(self.file);
        gpa.free(self.old_text);
        gpa.free(self.new_text);
    }
};

/// An offered rename of every `old_name` identifier token in one file.
pub const BindingRename = struct {
    /// Post-rename absolute path. Owned.
    file: []u8,
    old_name: []u8,
    new_name: []u8,
    /// Identifier occurrences found at plan time (includes the declaration).
    count: usize,

    fn deinit(self: BindingRename, gpa: std.mem.Allocator) void {
        gpa.free(self.file);
        gpa.free(self.old_name);
        gpa.free(self.new_name);
    }
};

/// An import whose new path would leave its module root. Drawn red in the
/// preview; any violation blocks applying.
pub const Violation = struct {
    file: []u8,
    old_text: []u8,
    new_text: []u8,

    fn deinit(self: Violation, gpa: std.mem.Allocator) void {
        gpa.free(self.file);
        gpa.free(self.old_text);
        gpa.free(self.new_text);
    }
};

pub const Options = struct {
    /// Module root used for the boundary check.
    /// TODO: parse module roots from build.zig when the project defines
    /// several; until then the project root is the single module root.
    module_root: ?[]const u8 = null,
};

pub const Plan = struct {
    gpa: std.mem.Allocator,
    /// Normalised absolute paths. Owned.
    old_abs: []u8,
    new_abs: []u8,
    is_dir: bool,
    /// `@import` literal rewrites.
    edits: std.ArrayList(Edit) = .empty,
    /// `build.zig` literal rewrites.
    build_edits: std.ArrayList(Edit) = .empty,
    /// Offered binding renames (files only).
    binding_renames: std.ArrayList(BindingRename) = .empty,
    /// Blocking module-root violations.
    violations: std.ArrayList(Violation) = .empty,

    pub fn deinit(self: *Plan) void {
        const gpa = self.gpa;
        for (self.edits.items) |e| e.deinit(gpa);
        self.edits.deinit(gpa);
        for (self.build_edits.items) |e| e.deinit(gpa);
        self.build_edits.deinit(gpa);
        for (self.binding_renames.items) |b| b.deinit(gpa);
        self.binding_renames.deinit(gpa);
        for (self.violations.items) |v| v.deinit(gpa);
        self.violations.deinit(gpa);
        gpa.free(self.old_abs);
        gpa.free(self.new_abs);
        self.* = undefined;
    }

    /// True when a module-root violation forbids applying.
    pub fn blocked(self: *const Plan) bool {
        return self.violations.items.len != 0;
    }

    /// True when anything outside the renamed item changes, i.e. when the
    /// preview dialog is needed before applying.
    pub fn hasExternalChanges(self: *const Plan) bool {
        return self.edits.items.len != 0 or
            self.build_edits.items.len != 0 or
            self.binding_renames.items.len != 0;
    }

    /// True when the operation touches `abs` (moves it or rewrites it), so
    /// the caller knows which open buffer to flush and reload.
    pub fn touches(self: *const Plan, abs: []const u8) bool {
        if (paths.eql(abs, self.old_abs) or paths.eql(abs, self.new_abs)) return true;
        if (paths.isInside(self.old_abs, abs) or paths.isInside(self.new_abs, abs)) return true;
        for (self.edits.items) |e| {
            if (paths.eql(e.file, abs)) return true;
        }
        for (self.build_edits.items) |e| {
            if (paths.eql(e.file, abs)) return true;
        }
        for (self.binding_renames.items) |b| {
            if (paths.eql(b.file, abs)) return true;
        }
        return false;
    }
};

/// Where `p` lands after the old→new move: inside the moved item it is
/// re-rooted, everywhere else it is unchanged. `tmp` receives any allocation.
fn remap(gpa: std.mem.Allocator, plan_old: []const u8, plan_new: []const u8, is_dir: bool, p: []const u8, tmp: *std.ArrayList(u8)) ![]const u8 {
    if (is_dir) {
        if (!paths.isInside(plan_old, p) or paths.eql(plan_old, p)) return p;
        tmp.clearRetainingCapacity();
        try tmp.appendSlice(gpa, plan_new);
        try tmp.appendSlice(gpa, p[plan_old.len..]);
        return tmp.items;
    }
    if (!paths.eql(plan_old, p)) return p;
    return plan_new;
}

/// Builds the full change set for renaming or moving `old_abs` to `new_abs`.
/// Both paths must be normalised and `old_abs` must exist on disk (it decides
/// file vs folder). All index lookups come from the import index.
pub fn planOp(
    gpa: std.mem.Allocator,
    index: *import_index.Index,
    io: std.Io,
    old_abs: []const u8,
    new_abs: []const u8,
    opts: Options,
) !Plan {
    // Byte-identical is a true no-op. A case-only rename (`math.zig` ->
    // `Math.zig`) differs in bytes but is the same file on a case-insensitive
    // file system, so it is allowed through and handled by renameSmart.
    if (std.mem.eql(u8, old_abs, new_abs)) return error.NoOp;
    // Moving a folder strictly inside itself is impossible; a case-only rename
    // of a folder is `isInside` only because the comparison ignores case, so
    // exclude the same-path (case-insensitive) case.
    if (fsops.isDir(io, old_abs) and paths.isInside(old_abs, new_abs) and
        !paths.eql(old_abs, new_abs))
    {
        return error.CannotMoveIntoSelf;
    }
    // A case-only rename legitimately "exists" on case-insensitive file
    // systems; paths.eql ignores case there, so this only fires for a real
    // collision.
    if (!paths.eql(old_abs, new_abs) and fsops.exists(io, new_abs)) return error.DestinationExists;

    var plan = Plan{
        .gpa = gpa,
        .old_abs = try gpa.dupe(u8, old_abs),
        .new_abs = try gpa.dupe(u8, new_abs),
        .is_dir = fsops.isDir(io, old_abs),
    };
    errdefer plan.deinit();

    const module_root = opts.module_root orelse index.root;

    // Scratch buffers for remapped paths that need joining. Importer and
    // target remaps must not share one buffer: both results are alive at the
    // same time inside the loop.
    var tmp_importer = std.ArrayList(u8).empty;
    defer tmp_importer.deinit(gpa);
    var tmp_target = std.ArrayList(u8).empty;
    defer tmp_target.deinit(gpa);

    // Pass 1: every indexed import that the move changes.
    var files_it = index.files.iterator();
    while (files_it.next()) |entry| {
        const importer_old = entry.key_ptr.*;
        const importer_new = try remap(gpa, old_abs, new_abs, plan.is_dir, importer_old, &tmp_importer);
        const importer_moved = !std.mem.eql(u8, importer_new, importer_old);

        for (entry.value_ptr.imports.items) |imp| {
            const target_old = imp.resolved orelse continue;
            const target_new = try remap(gpa, old_abs, new_abs, plan.is_dir, target_old, &tmp_target);
            const target_moved = !std.mem.eql(u8, target_new, target_old);
            if (!importer_moved and !target_moved) continue;

            const new_raw = try paths.relativeImport(gpa, importer_new, target_new);

            if (!std.mem.eql(u8, new_raw, imp.raw)) {
                if (!paths.isInside(module_root, target_new)) {
                    try plan.violations.append(gpa, .{
                        .file = try gpa.dupe(u8, importer_new),
                        .old_text = try gpa.dupe(u8, imp.raw),
                        .new_text = new_raw, // ownership moves to the plan
                    });
                } else {
                    try plan.edits.append(gpa, .{
                        .file = try gpa.dupe(u8, importer_new),
                        .start = imp.lit_start,
                        .end = imp.lit_end,
                        .old_text = try gpa.dupe(u8, imp.raw),
                        .new_text = new_raw,
                    });
                }
            } else {
                gpa.free(new_raw);
            }
        }

        // Pass 2 (files only): top-level bindings named after the old stem.
        if (!plan.is_dir) {
            const old_stem = paths.stem(paths.basename(old_abs));
            const new_stem = paths.stem(paths.basename(new_abs));
            if (!std.mem.eql(u8, old_stem, new_stem)) {
                for (entry.value_ptr.imports.items) |imp| {
                    const target_old = imp.resolved orelse continue;
                    if (!paths.eql(target_old, old_abs)) continue;
                    const binding = imp.binding orelse continue;
                    if (!std.mem.eql(u8, binding, old_stem)) continue;

                    const count = countIdentifiers(gpa, io, importer_old, old_stem) catch 0;
                    try plan.binding_renames.append(gpa, .{
                        .file = try gpa.dupe(u8, importer_new),
                        .old_name = try gpa.dupe(u8, old_stem),
                        .new_name = try gpa.dupe(u8, new_stem),
                        .count = count,
                    });
                }
            }
        }
    }

    // Pass 3: build.zig string literals matching the old root-relative path.
    const build_zig = try paths.joinFwd(gpa, index.root, "build.zig");
    defer gpa.free(build_zig);
    const build_key = try buildKey(gpa, build_zig);
    defer gpa.free(build_key);
    if (index.files.getPtr(build_key)) |build_entry| {
        const old_rel = try paths.relativeTo(gpa, index.root, old_abs);
        defer gpa.free(old_rel);
        const new_rel = try paths.relativeTo(gpa, index.root, new_abs);
        defer gpa.free(new_rel);

        for (build_entry.build_strings.items) |bs| {
            const matched = std.mem.eql(u8, bs.raw, old_rel) or
                (plan.is_dir and std.mem.startsWith(u8, bs.raw, old_rel) and
                    bs.raw.len > old_rel.len and bs.raw[old_rel.len] == '/');
            if (!matched) continue;

            const new_text = try std.mem.concat(gpa, u8, &.{ new_rel, bs.raw[old_rel.len..] });
            try plan.build_edits.append(gpa, .{
                .file = try gpa.dupe(u8, build_zig),
                .start = bs.lit_start,
                .end = bs.lit_end,
                .old_text = try gpa.dupe(u8, bs.raw),
                .new_text = new_text,
            });
        }
    }

    return plan;
}

fn buildKey(gpa: std.mem.Allocator, abs: []const u8) ![]u8 {
    const key = try gpa.dupe(u8, abs);
    if (paths.paths_ignore_case) {
        for (key) |*ch| ch.* = std.ascii.toLower(ch.*);
    }
    return key;
}

fn countIdentifiers(gpa: std.mem.Allocator, io: std.Io, file: []const u8, name: []const u8) !usize {
    const cwd = std.Io.Dir.cwd();
    const content = try cwd.readFileAlloc(io, file, gpa, .unlimited);
    defer gpa.free(content);
    const z = try gpa.dupeSentinel(u8, content, 0);
    defer gpa.free(z);
    const ranges = try import_index.identifierOccurrences(gpa, z, name);
    defer gpa.free(ranges);
    return ranges.len;
}

// ---- transactional apply ----------------------------------------------------

pub const FailPoint = enum { disk, importers, build };

pub const ApplyOptions = struct {
    /// Apply the offered binding renames (the toggle was left on).
    rename_bindings: bool = true,
    /// Test hook: fail before performing this step, then roll back.
    fail_at: ?FailPoint = null,
};

const Replacement = struct {
    start: usize,
    end: usize,
    text: []const u8,
};

/// Splices replacements into `content`, applying them back-to-front so byte
/// offsets stay valid. Returns new content; caller owns it.
fn splice(gpa: std.mem.Allocator, content: []const u8, replacements: []const Replacement) ![]u8 {
    // Sort descending by start; ranges never overlap (distinct literals or
    // distinct identifier tokens).
    const sorted = try gpa.alloc(Replacement, replacements.len);
    defer gpa.free(sorted);
    @memcpy(sorted, replacements);
    std.mem.sort(Replacement, sorted, {}, struct {
        fn gt(_: void, a: Replacement, b: Replacement) bool {
            return a.start > b.start;
        }
    }.gt);

    var out = std.ArrayList(u8).empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, content);
    for (sorted) |r| {
        if (r.start > out.items.len or r.end > out.items.len or r.start > r.end) return error.InvalidRange;
        try out.replaceRange(gpa, r.start, r.end - r.start, r.text);
    }
    return out.toOwnedSlice(gpa);
}

const UndoStep = union(enum) {
    /// The rename that was performed; undo renames `to` back to `from`.
    rename: struct { from: []u8, to: []u8 },
    /// The previous content of a rewritten file; undo writes it back.
    content: struct { file: []u8, bytes: []u8 },
};

fn runUndo(gpa: std.mem.Allocator, io: std.Io, undo: []const UndoStep) void {
    const cwd = std.Io.Dir.cwd();
    var i: usize = undo.len;
    while (i > 0) {
        i -= 1;
        switch (undo[i]) {
            .rename => |r| fsops.renameSmart(io, r.to, r.from) catch {},
            .content => |c| cwd.writeFile(io, .{ .sub_path = c.file, .data = c.bytes }) catch {},
        }
    }
    for (undo) |step| {
        switch (step) {
            .rename => |r| {
                gpa.free(r.from);
                gpa.free(r.to);
            },
            .content => |c| {
                gpa.free(c.file);
                gpa.free(c.bytes);
            },
        }
    }
}

/// Applies the plan as one transaction: (1) rename on disk, (2) rewrite
/// importers (and, when enabled, their bindings), (3) rewrite build.zig.
/// Any failure rolls back everything already done, in reverse order.
pub fn apply(gpa: std.mem.Allocator, io: std.Io, plan: *const Plan, opts: ApplyOptions) !void {
    if (plan.blocked()) return error.ModuleRootViolation;

    var undo = std.ArrayList(UndoStep).empty;
    defer {
        // On success the undo steps were never run, so free their memory here.
        // On failure, runUndo already freed them and cleared the list, so this
        // loop runs zero times — no double free.
        for (undo.items) |step| {
            switch (step) {
                .rename => |r| {
                    gpa.free(r.from);
                    gpa.free(r.to);
                },
                .content => |c| {
                    gpa.free(c.file);
                    gpa.free(c.bytes);
                },
            }
        }
        undo.deinit(gpa);
    }

    // ---- step 1: the rename itself ------------------------------------
    if (opts.fail_at == .disk) return error.InjectedFailure;
    fsops.renameSmart(io, plan.old_abs, plan.new_abs) catch |err| {
        runUndo(gpa, io, undo.items);
        undo.clearRetainingCapacity();
        return err;
    };
    try undo.append(gpa, .{ .rename = .{
        .from = try gpa.dupe(u8, plan.old_abs),
        .to = try gpa.dupe(u8, plan.new_abs),
    } });

    // ---- step 2: rewrite importers ------------------------------------
    if (opts.fail_at == .importers) {
        runUndo(gpa, io, undo.items);
        undo.clearRetainingCapacity();
        return error.InjectedFailure;
    }
    rewriteFiles(gpa, io, plan, opts.rename_bindings, &undo, false) catch |err| {
        runUndo(gpa, io, undo.items);
        undo.clearRetainingCapacity();
        return err;
    };

    // ---- step 3: rewrite build.zig ------------------------------------
    if (opts.fail_at == .build) {
        runUndo(gpa, io, undo.items);
        undo.clearRetainingCapacity();
        return error.InjectedFailure;
    }
    rewriteFiles(gpa, io, plan, false, &undo, true) catch |err| {
        runUndo(gpa, io, undo.items);
        undo.clearRetainingCapacity();
        return err;
    };
}

/// Groups the edits (and binding renames) per file, splices each file once
/// and records the previous content on the undo stack.
fn rewriteFiles(
    gpa: std.mem.Allocator,
    io: std.Io,
    plan: *const Plan,
    include_bindings: bool,
    undo: *std.ArrayList(UndoStep),
    build_only: bool,
) !void {
    const cwd = std.Io.Dir.cwd();
    const edits = if (build_only) plan.build_edits.items else plan.edits.items;

    // Collect the distinct files to rewrite.
    var files = std.ArrayList([]const u8).empty;
    defer files.deinit(gpa);
    for (edits) |e| {
        var seen = false;
        for (files.items) |f| {
            if (paths.eql(f, e.file)) seen = true;
        }
        if (!seen) try files.append(gpa, e.file);
    }
    if (include_bindings) {
        for (plan.binding_renames.items) |b| {
            var seen = false;
            for (files.items) |f| {
                if (paths.eql(f, b.file)) seen = true;
            }
            if (!seen) try files.append(gpa, b.file);
        }
    }

    for (files.items) |file| {
        const content = try cwd.readFileAlloc(io, file, gpa, .unlimited);
        defer gpa.free(content);

        var replacements = std.ArrayList(Replacement).empty;
        defer replacements.deinit(gpa);

        for (edits) |e| {
            if (!paths.eql(e.file, file)) continue;
            try replacements.append(gpa, .{ .start = e.start, .end = e.end, .text = e.new_text });
        }
        if (include_bindings) {
            const content_z = try gpa.dupeSentinel(u8, content, 0);
            defer gpa.free(content_z);
            for (plan.binding_renames.items) |b| {
                if (!paths.eql(b.file, file)) continue;
                const ranges = try import_index.identifierOccurrences(gpa, content_z, b.old_name);
                defer gpa.free(ranges);
                for (ranges) |r| {
                    try replacements.append(gpa, .{ .start = r.start, .end = r.end, .text = b.new_name });
                }
            }
        }
        if (replacements.items.len == 0) continue;

        const updated = try splice(gpa, content, replacements.items);
        defer gpa.free(updated);

        try cwd.writeFile(io, .{ .sub_path = file, .data = updated });
        try undo.append(gpa, .{ .content = .{
            .file = try gpa.dupe(u8, file),
            .bytes = try gpa.dupe(u8, content),
        } });
    }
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
        if (paths.dirname(abs)) |parent| try std.Io.Dir.cwd().createDirPath(io, parent);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = abs, .data = data });
    }

    fn readAlloc(self: *TestProject, io: std.Io, rel: []const u8) ![]u8 {
        const abs = try self.path(rel);
        defer self.gpa.free(abs);
        return std.Io.Dir.cwd().readFileAlloc(io, abs, self.gpa, .unlimited);
    }

    fn indexAll(self: *TestProject, io: std.Io) !import_index.Index {
        var index = try import_index.Index.init(self.gpa, self.root);
        errdefer index.deinit();
        try index.refreshAll(io);
        return index;
    }
};

test "renaming a file updates every importer and build.zig" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "src/main.zig", "const math = @import(\"utils/math.zig\");\n");
    try p.write(io, "src/physics.zig", "const math = @import(\"utils/math.zig\");\n");
    try p.write(io, "src/utils/math.zig", "pub const pi = 3;\n");
    try p.write(io, "build.zig", "const b = @import(\"std\");\npub fn build() void {\n    _ = b.path(\"src/utils/math.zig\");\n    _ = b.path(\"src/other.zig\");\n}\n");

    var index = try p.indexAll(io);
    defer index.deinit();

    const old = try p.path("src/utils/math.zig");
    defer gpa.free(old);
    const new = try p.path("src/utils/vector.zig");
    defer gpa.free(new);

    var plan = try planOp(gpa, &index, io, old, new, .{});
    defer plan.deinit();

    try std.testing.expectEqual(@as(usize, 2), plan.edits.items.len);
    for (plan.edits.items) |e| {
        try std.testing.expectEqualStrings("utils/math.zig", e.old_text);
        try std.testing.expectEqualStrings("utils/vector.zig", e.new_text);
    }
    try std.testing.expectEqual(@as(usize, 1), plan.build_edits.items.len);
    try std.testing.expectEqualStrings("src/utils/math.zig", plan.build_edits.items[0].old_text);
    try std.testing.expectEqualStrings("src/utils/vector.zig", plan.build_edits.items[0].new_text);
    // Bindings named `math` are offered for rename.
    try std.testing.expectEqual(@as(usize, 2), plan.binding_renames.items.len);
    try std.testing.expectEqual(@as(usize, 1), plan.binding_renames.items[0].count);

    try apply(gpa, io, &plan, .{});

    const main_src = try p.readAlloc(io, "src/main.zig");
    defer gpa.free(main_src);
    try std.testing.expectEqualStrings("const vector = @import(\"utils/vector.zig\");\n", main_src);
    const physics_src = try p.readAlloc(io, "src/physics.zig");
    defer gpa.free(physics_src);
    try std.testing.expectEqualStrings("const vector = @import(\"utils/vector.zig\");\n", physics_src);
    const build_src = try p.readAlloc(io, "build.zig");
    defer gpa.free(build_src);
    try std.testing.expect(std.mem.indexOf(u8, build_src, "b.path(\"src/utils/vector.zig\")") != null);
    // Unrelated build strings are untouched.
    try std.testing.expect(std.mem.indexOf(u8, build_src, "b.path(\"src/other.zig\")") != null);
    try std.testing.expect(fsops.exists(io, new));
    try std.testing.expect(!fsops.exists(io, old));
}

test "the binding toggle renames only bindings that match the old stem" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "src/main.zig", "const math = @import(\"utils/math.zig\");\nconst other = @import(\"utils/other.zig\");\n");
    try p.write(io, "src/utils/math.zig", "");
    try p.write(io, "src/utils/other.zig", "");

    var index = try p.indexAll(io);
    defer index.deinit();
    const old = try p.path("src/utils/math.zig");
    defer gpa.free(old);
    const new = try p.path("src/utils/vector.zig");
    defer gpa.free(new);

    var plan = try planOp(gpa, &index, io, old, new, .{});
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 1), plan.binding_renames.items.len);
    try std.testing.expectEqualStrings("math", plan.binding_renames.items[0].old_name);

    // Toggle off: imports rewrite, bindings stay.
    try apply(gpa, io, &plan, .{ .rename_bindings = false });
    const main_src = try p.readAlloc(io, "src/main.zig");
    defer gpa.free(main_src);
    try std.testing.expectEqualStrings(
        "const math = @import(\"utils/vector.zig\");\nconst other = @import(\"utils/other.zig\");\n",
        main_src,
    );
}

test "renaming a folder updates imports into it and out of it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    // main imports into the folder; inside.zig imports out of the folder and
    // sideways within it; the sideways import must stay untouched.
    try p.write(io, "src/main.zig", "const a = @import(\"utils/inside.zig\");\n");
    try p.write(io, "src/utils/inside.zig", "const m = @import(\"../main.zig\");\nconst s = @import(\"sibling.zig\");\n");
    try p.write(io, "src/utils/sibling.zig", "");
    // The move destination's parent must exist, as it does when the navigator
    // drops a folder onto an existing folder.
    try p.write(io, "src/deep/.keep", "");

    var index = try p.indexAll(io);
    defer index.deinit();
    const old = try p.path("src/utils");
    defer gpa.free(old);
    const new = try p.path("src/deep/helpers");
    defer gpa.free(new);

    var plan = try planOp(gpa, &index, io, old, new, .{});
    defer plan.deinit();

    try apply(gpa, io, &plan, .{});

    const main_src = try p.readAlloc(io, "src/main.zig");
    defer gpa.free(main_src);
    try std.testing.expectEqualStrings("const a = @import(\"deep/helpers/inside.zig\");\n", main_src);

    const inside_src = try p.readAlloc(io, "src/deep/helpers/inside.zig");
    defer gpa.free(inside_src);
    // One level deeper: ../main.zig becomes ../../main.zig; the sibling import
    // is unchanged because both files moved together.
    try std.testing.expectEqualStrings(
        "const m = @import(\"../../main.zig\");\nconst s = @import(\"sibling.zig\");\n",
        inside_src,
    );
}

test "moving a folder into its own subfolder is rejected" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "src/utils/inner/x.zig", "");
    var index = try p.indexAll(io);
    defer index.deinit();

    const old = try p.path("src/utils");
    defer gpa.free(old);
    const new = try p.path("src/utils/inner/utils");
    defer gpa.free(new);

    try std.testing.expectError(error.CannotMoveIntoSelf, planOp(gpa, &index, io, old, new, .{}));
}

test "a module-root violation blocks the operation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "src/main.zig", "const a = @import(\"util.zig\");\n");
    try p.write(io, "src/util.zig", "");
    try p.write(io, "out/.keep", "");

    var index = try p.indexAll(io);
    defer index.deinit();
    const old = try p.path("src/util.zig");
    defer gpa.free(old);
    const new = try p.path("out/util.zig");
    defer gpa.free(new);

    // The module root is src/, so moving util.zig out of it would make the
    // import path leave the module.
    const module_root = try p.path("src");
    defer gpa.free(module_root);
    var plan = try planOp(gpa, &index, io, old, new, .{ .module_root = module_root });
    defer plan.deinit();

    try std.testing.expect(plan.blocked());
    try std.testing.expectEqual(@as(usize, 1), plan.violations.items.len);
    try std.testing.expectEqual(@as(usize, 0), plan.edits.items.len);
    try std.testing.expectError(error.ModuleRootViolation, apply(gpa, io, &plan, .{}));

    // Nothing happened on disk.
    try std.testing.expect(fsops.exists(io, old));
    const main_src = try p.readAlloc(io, "src/main.zig");
    defer gpa.free(main_src);
    try std.testing.expectEqualStrings("const a = @import(\"util.zig\");\n", main_src);
}

test "transaction rollback restores everything at each step" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    const fail_points = [_]?FailPoint{ .disk, .importers, .build };
    for (fail_points) |fail_at| {
        var p = try TestProject.init(gpa);
        defer p.deinit();

        const main_src = "const math = @import(\"utils/math.zig\");\n";
        const build_src = "const std = @import(\"std\");\npub fn build() void {\n    _ = std;\n    _ = root_path;\n}\nconst root_path = \"src/utils/math.zig\";\n";
        try p.write(io, "src/main.zig", main_src);
        try p.write(io, "src/utils/math.zig", "pub const pi = 3;\n");
        try p.write(io, "build.zig", build_src);

        var index = try p.indexAll(io);
        defer index.deinit();
        const old = try p.path("src/utils/math.zig");
        defer gpa.free(old);
        const new = try p.path("src/utils/vector.zig");
        defer gpa.free(new);

        var plan = try planOp(gpa, &index, io, old, new, .{});
        defer plan.deinit();

        try std.testing.expectError(
            error.InjectedFailure,
            apply(gpa, io, &plan, .{ .fail_at = fail_at }),
        );

        // The file system is exactly as it started.
        try std.testing.expect(fsops.exists(io, old));
        try std.testing.expect(!fsops.exists(io, new));
        const after_main = try p.readAlloc(io, "src/main.zig");
        defer gpa.free(after_main);
        try std.testing.expectEqualStrings(main_src, after_main);
        const after_build = try p.readAlloc(io, "build.zig");
        defer gpa.free(after_build);
        try std.testing.expectEqualStrings(build_src, after_build);
        const after_math = try p.readAlloc(io, "src/utils/math.zig");
        defer gpa.free(after_math);
        try std.testing.expectEqualStrings("pub const pi = 3;\n", after_math);
    }
}

test "a case-only rename applies through the temporary name" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var p = try TestProject.init(gpa);
    defer p.deinit();

    try p.write(io, "src/main.zig", "const math = @import(\"utils/math.zig\");\n");
    try p.write(io, "src/utils/math.zig", "");

    var index = try p.indexAll(io);
    defer index.deinit();
    const old = try p.path("src/utils/math.zig");
    defer gpa.free(old);
    const new = try p.path("src/utils/Math.zig");
    defer gpa.free(new);

    var plan = try planOp(gpa, &index, io, old, new, .{});
    defer plan.deinit();
    try std.testing.expectEqual(@as(usize, 1), plan.edits.items.len);
    try std.testing.expectEqualStrings("utils/Math.zig", plan.edits.items[0].new_text);

    try apply(gpa, io, &plan, .{});
    const main_src = try p.readAlloc(io, "src/main.zig");
    defer gpa.free(main_src);
    try std.testing.expectEqualStrings("const Math = @import(\"utils/Math.zig\");\n", main_src);
}
