//! The project-wide import index.
//!
//! Maps every indexed file to the `@import("...")` string-literal nodes it
//! contains (byte range, raw string, resolved absolute path), plus a reverse
//! lookup from a target file to its importers. Built with `std.zig.Ast` —
//! this module is the only place Zap parses Zig, so a compiler bump is a
//! one-file fix. Rename, move, delete warnings and the broken-import quick
//! fixes all read from here; nothing searches text for imports.

const std = @import("std");
const paths = @import("paths.zig");
const document = @import("document.zig");

/// One `@import("literal")` occurrence inside an indexed file.
pub const Import = struct {
    /// Byte range of the literal's *content* (quotes excluded) in the file.
    lit_start: usize,
    lit_end: usize,
    /// The literal as written, e.g. `utils/math.zig`. Owned.
    raw: []u8,
    /// Normalised absolute path the literal resolves to, or null when the
    /// import is not a project path (`std`, a package module, outside root).
    resolved: ?[]u8 = null,
    /// True when the literal is a module name rather than a project path.
    external: bool = false,
    /// True when `resolved` points at a file that is not on disk.
    missing: bool = false,
    /// The binding name when this import initialises a top-level
    /// `const <name> = @import(...)`. Owned.
    binding: ?[]u8 = null,

    fn deinit(self: Import, gpa: std.mem.Allocator) void {
        gpa.free(self.raw);
        if (self.resolved) |r| gpa.free(r);
        if (self.binding) |b| gpa.free(b);
    }
};

/// One arbitrary string literal in `build.zig`, for `b.path(...)` rewriting.
pub const BuildString = struct {
    lit_start: usize,
    lit_end: usize,
    /// Owned.
    raw: []u8,
};

pub const FileEntry = struct {
    imports: std.ArrayListUnmanaged(Import) = .empty,
    build_strings: std.ArrayListUnmanaged(BuildString) = .empty,

    fn deinit(self: *FileEntry, gpa: std.mem.Allocator) void {
        for (self.imports.items) |imp| imp.deinit(gpa);
        self.imports.deinit(gpa);
        for (self.build_strings.items) |bs| gpa.free(bs.raw);
        self.build_strings.deinit(gpa);
        self.* = .{};
    }
};

/// An importer of some target, as reported by `importersOf`.
pub const Importer = struct {
    /// Normalised absolute path, owned by the index.
    file: []const u8,
    /// The import occurrence; owned by the index.
    import: *const Import,
};

pub const Index = struct {
    gpa: std.mem.Allocator,
    /// Normalised absolute project root.
    root: []u8,
    /// Key: normalised absolute path (case-folded per `keyOf`). Owned.
    files: std.StringHashMap(FileEntry),

    pub fn init(gpa: std.mem.Allocator, root: []const u8) !Index {
        const normalized = try paths.normalizeAlloc(gpa, root);
        errdefer gpa.free(normalized);
        return .{
            .gpa = gpa,
            .root = normalized,
            .files = std.StringHashMap(FileEntry).init(gpa),
        };
    }

    pub fn deinit(self: *Index) void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            var value = entry.value_ptr.*;
            value.deinit(self.gpa);
        }
        self.files.deinit();
        self.gpa.free(self.root);
        self.* = undefined;
    }

    /// The map key for a normalised absolute path. On case-insensitive
    /// platforms two spellings of one path must land on one entry.
    fn keyOf(self: *const Index, gpa: std.mem.Allocator, abs: []const u8) ![]u8 {
        _ = self;
        const key = try gpa.dupe(u8, abs);
        if (paths.paths_ignore_case) {
            for (key) |*ch| ch.* = std.ascii.toLower(ch.*);
        }
        return key;
    }

    /// Normalises `abs` and returns the index key form. Caller owns.
    pub fn canonical(self: *const Index, abs: []const u8) ![]u8 {
        return paths.normalizeAlloc(self.gpa, abs);
    }

    fn getEntryPtr(self: *Index, key: []const u8) ?*FileEntry {
        return self.files.getPtr(key);
    }

    pub fn fileEntry(self: *const Index, key: []const u8) ?*const FileEntry {
        return self.files.getPtr(key);
    }

    /// Looks up an entry by normalised absolute path, folding case when the
    /// platform needs it.
    pub fn entryFor(self: *const Index, abs: []const u8) ?*const FileEntry {
        var key_buf: [std.fs.max_path_bytes]u8 = undefined;
        const key = std.fmt.bufPrint(&key_buf, "{s}", .{abs}) catch return null;
        if (paths.paths_ignore_case) {
            for (key) |*ch| ch.* = std.ascii.toLower(ch.*);
        }
        return self.files.getPtr(key);
    }

    /// Re-reads one file from disk and rebuilds its entry.
    pub fn updateFile(self: *Index, io: std.Io, abs_path: []const u8) !void {
        const normalized = try paths.normalizeAlloc(self.gpa, abs_path);
        defer self.gpa.free(normalized);

        const cwd = std.Io.Dir.cwd();
        const data = cwd.readFileAlloc(io, normalized, self.gpa, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return self.remove(normalized),
            else => return err,
        };
        defer self.gpa.free(data);
        const source = try self.gpa.dupeSentinel(u8, data, 0);
        defer self.gpa.free(source);

        try self.updateSource(normalized, source, io);
    }

    /// Parses `source` (already NUL-terminated) and replaces the entry for
    /// `abs_path`, which must be normalised. `io` is only used to check
    /// whether resolved paths exist.
    pub fn updateSource(self: *Index, abs_path: []const u8, source: [:0]const u8, io: std.Io) !void {
        const key = try self.keyOf(self.gpa, abs_path);
        errdefer self.gpa.free(key);

        var entry: FileEntry = .{};
        errdefer entry.deinit(self.gpa);

        const is_build = paths.eql(paths.basename(abs_path), "build.zig");

        var tree = std.zig.Ast.parse(self.gpa, source, .{ .mode = .zig }) catch return self.put(key, entry);
        defer tree.deinit(self.gpa);

        // Top-level `const <name> = @import(...)` bindings, keyed by the
        // literal's start byte so the general pass can attach the name.
        var binding_names = std.AutoHashMap(usize, []const u8).init(self.gpa);
        defer binding_names.deinit();

        for (tree.rootDecls()) |decl| {
            const var_decl = tree.fullVarDecl(decl) orelse continue;
            const init_node = var_decl.ast.init_node.unwrap() orelse continue;
            const lit_start = self.importLiteralStart(&tree, init_node) orelse continue;
            const name_token = var_decl.ast.mut_token + 1;
            if (tree.tokenTag(name_token) != .identifier) continue;
            try binding_names.put(lit_start, tree.tokenSlice(name_token));
        }

        // Record every `@import("literal")` and remember which literal tokens
        // belong to imports, so build.zig's string scan can skip them.
        var import_lit_tokens = std.AutoHashMap(std.zig.Ast.TokenIndex, void).init(self.gpa);
        defer import_lit_tokens.deinit();

        const node_count = tree.nodes.items(.tag).len;
        for (0..node_count) |i| {
            const node: std.zig.Ast.Node.Index = @enumFromInt(@as(u32, @intCast(i)));
            if (tree.nodeTag(node) != .builtin_call_two and tree.nodeTag(node) != .builtin_call_two_comma and
                tree.nodeTag(node) != .builtin_call and tree.nodeTag(node) != .builtin_call_comma) continue;

            const builtin_token = tree.nodeMainToken(node);
            if (!std.mem.eql(u8, tree.tokenSlice(builtin_token), "@import")) continue;

            var buf: [2]std.zig.Ast.Node.Index = undefined;
            const params = tree.builtinCallParams(&buf, node) orelse continue;
            if (params.len < 1) continue;
            if (tree.nodeTag(params[0]) != .string_literal) continue;

            const lit_token = tree.nodeMainToken(params[0]);
            const slice = tree.tokenSlice(lit_token);
            if (slice.len < 2 or slice[0] != '"') continue; // multiline literals are never import paths
            const start = tree.tokens.items(.start)[lit_token];
            const imp = try self.makeImport(abs_path, start, slice, binding_names.get(start + 1), io);
            try entry.imports.append(self.gpa, imp);
            try import_lit_tokens.put(lit_token, {});
        }

        if (is_build) {
            // Every non-import string literal in build.zig is a rewrite
            // candidate (e.g. the path inside `b.path("src/main.zig")`).
            const starts = tree.tokens.items(.start);
            const tags = tree.tokens.items(.tag);
            for (tags, starts, 0..) |tag, start, ti| {
                if (tag != .string_literal) continue;
                const token: std.zig.Ast.TokenIndex = @intCast(ti);
                if (import_lit_tokens.contains(token)) continue;
                const slice = tree.tokenSlice(token);
                if (slice.len < 2 or slice[0] != '"') continue;
                const content = slice[1 .. slice.len - 1];
                try entry.build_strings.append(self.gpa, .{
                    .lit_start = start + 1,
                    .lit_end = start + slice.len - 1,
                    .raw = try self.gpa.dupe(u8, content),
                });
            }
        }

        try self.put(key, entry);
    }

    /// The literal-content start byte of `node` when it is `@import("...")`.
    fn importLiteralStart(self: *const Index, tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) ?usize {
        _ = self;
        const tag = tree.nodeTag(node);
        if (tag != .builtin_call_two and tag != .builtin_call_two_comma and
            tag != .builtin_call and tag != .builtin_call_comma) return null;
        const builtin_token = tree.nodeMainToken(node);
        if (!std.mem.eql(u8, tree.tokenSlice(builtin_token), "@import")) return null;
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, node) orelse return null;
        if (params.len < 1 or tree.nodeTag(params[0]) != .string_literal) return null;
        const lit_token = tree.nodeMainToken(params[0]);
        return tree.tokens.items(.start)[lit_token] + 1;
    }

    fn makeImport(
        self: *Index,
        file_abs: []const u8,
        lit_start: usize,
        quoted: []const u8,
        binding: ?[]const u8,
        io: std.Io,
    ) !Import {
        const content = quoted[1 .. quoted.len - 1];
        var imp = Import{
            .lit_start = lit_start + 1,
            .lit_end = lit_start + quoted.len - 1,
            .raw = try self.gpa.dupe(u8, content),
        };
        errdefer self.gpa.free(imp.raw);
        if (binding) |b| {
            imp.binding = try self.gpa.dupe(u8, b);
        }
        errdefer if (imp.binding) |b| self.gpa.free(b);

        if (!isPathLiteral(content)) {
            imp.external = true;
            return imp;
        }

        const resolved = try paths.resolveImport(self.gpa, file_abs, content);
        if (!paths.isInside(self.root, resolved)) {
            imp.external = true;
            self.gpa.free(resolved);
            return imp;
        }
        imp.resolved = resolved;
        imp.missing = !fileExists(io, resolved);
        return imp;
    }

    /// Stores `entry` under `key`, replacing any previous entry. Ownership of
    /// `key` transfers to the index in both cases.
    fn put(self: *Index, key: []u8, entry: FileEntry) !void {
        errdefer self.gpa.free(key);
        const gop = try self.files.getOrPut(key);
        if (gop.found_existing) {
            self.gpa.free(key);
            var old = gop.value_ptr.*;
            old.deinit(self.gpa);
        } else {
            gop.key_ptr.* = key;
        }
        gop.value_ptr.* = entry;
    }

    /// Drops a file from the index. `abs_path` must be normalised.
    pub fn remove(self: *Index, abs_path: []const u8) void {
        const key = self.keyOf(self.gpa, abs_path) catch return;
        defer self.gpa.free(key);
        if (self.files.fetchRemove(key)) |removed| {
            self.gpa.free(removed.key);
            var old = removed.value;
            old.deinit(self.gpa);
        }
    }

    /// Re-indexes every `.zig` file under the project root.
    pub fn refreshAll(self: *Index, io: std.Io) !void {
        // Collect first, then update: iterating and mutating the map at once
        // would invalidate entries.
        var found = std.ArrayList([]u8).empty;
        defer {
            for (found.items) |p| self.gpa.free(p);
            found.deinit(self.gpa);
        }
        try self.collectZigFiles(io, self.root, &found);

        // Drop entries whose files are gone.
        var stale = std.ArrayList([]const u8).empty;
        defer stale.deinit(self.gpa);
        {
            var it = self.files.keyIterator();
            while (it.next()) |key_ptr| {
                const original = self.denormalize(key_ptr.*);
                if (!fileExists(io, original)) try stale.append(self.gpa, key_ptr.*);
            }
        }
        for (stale.items) |key| {
            if (self.files.fetchRemove(key)) |removed| {
                self.gpa.free(removed.key);
                var old = removed.value;
                old.deinit(self.gpa);
            }
        }

        for (found.items) |file| {
            try self.updateFile(io, file);
        }
    }

    /// Keys are case-folded on some platforms; for existence checks the
    /// original spelling doesn't matter, so the key itself is used.
    fn denormalize(self: *const Index, key: []const u8) []const u8 {
        _ = self;
        return key;
    }

    fn collectZigFiles(self: *Index, io: std.Io, dir_path: []const u8, out: *std.ArrayList([]u8)) !void {
        const cwd = std.Io.Dir.cwd();
        var dir = cwd.openDir(io, dir_path, .{ .iterate = true }) catch return;
        defer dir.close(io);

        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (entry.name.len == 0 or entry.name[0] == '.') continue; // dotfiles and .zig-cache/.zap
            if (std.mem.eql(u8, entry.name, "zig-out")) continue;
            const child = try paths.joinFwd(self.gpa, dir_path, entry.name);
            switch (entry.kind) {
                .directory => {
                    try self.collectZigFiles(io, child, out);
                    self.gpa.free(child);
                },
                .file => {
                    if (std.mem.eql(u8, paths.extension(entry.name), ".zig")) {
                        try out.append(self.gpa, child);
                    } else {
                        self.gpa.free(child);
                    }
                },
                else => self.gpa.free(child),
            }
        }
    }

    /// Every recorded import of `target_abs` (normalised), across the project.
    pub fn importersOf(self: *Index, target_abs: []const u8, out: *std.ArrayList(Importer)) !void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.imports.items) |*imp| {
                const resolved = imp.resolved orelse continue;
                if (paths.eql(resolved, target_abs)) {
                    try out.append(self.gpa, .{ .file = entry.key_ptr.*, .import = imp });
                }
            }
        }
    }

    /// Every recorded import *under* `target_dir` (normalised), i.e. imports
    /// whose resolved path lives inside that folder.
    pub fn importsUnder(self: *Index, target_dir: []const u8, out: *std.ArrayList(Importer)) !void {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.imports.items) |*imp| {
                const resolved = imp.resolved orelse continue;
                if (paths.isInside(target_dir, resolved) and !paths.eql(resolved, target_dir)) {
                    try out.append(self.gpa, .{ .file = entry.key_ptr.*, .import = imp });
                }
            }
        }
    }

    /// True when any indexed file imports something under `abs_path` (a file
    /// or folder). Used by the delete toast without collecting everything.
    pub fn isImported(self: *Index, abs_path: []const u8) bool {
        var it = self.files.iterator();
        while (it.next()) |entry| {
            for (entry.value_ptr.imports.items) |*imp| {
                const resolved = imp.resolved orelse continue;
                if (paths.eql(resolved, abs_path) or paths.isInside(abs_path, resolved)) return true;
            }
        }
        return false;
    }
};

/// A string literal is treated as a project path when it names a `.zig`/`.zon`
/// file or contains a slash; anything else is a module name.
fn isPathLiteral(raw: []const u8) bool {
    if (std.mem.indexOfScalar(u8, raw, '/') != null or std.mem.indexOfScalar(u8, raw, '\\') != null) return true;
    const ext = paths.extension(raw);
    return std.mem.eql(u8, ext, ".zig") or std.mem.eql(u8, ext, ".zon");
}

/// Byte range of one identifier token in `source`.
pub const IdentRange = struct { start: usize, end: usize };

/// Every identifier *token* in `source` whose text equals `name`, found with
/// the Zig tokenizer (never a text search, so strings and comments are
/// excluded). Used by the binding rename. Caller owns the slice.
pub fn identifierOccurrences(gpa: std.mem.Allocator, source: [:0]const u8, name: []const u8) ![]IdentRange {
    var out = std.ArrayList(IdentRange).empty;
    errdefer out.deinit(gpa);

    var tokenizer = std.zig.Tokenizer.init(source);
    while (true) {
        const token = tokenizer.next();
        if (token.tag == .eof) break;
        if (token.tag != .identifier) continue;
        const text = source[token.loc.start..token.loc.end];
        if (!std.mem.eql(u8, text, name)) continue;
        try out.append(gpa, .{ .start = token.loc.start, .end = token.loc.end });
    }
    return out.toOwnedSlice(gpa);
}

fn fileExists(io: std.Io, abs: []const u8) bool {
    std.Io.Dir.cwd().access(io, abs, .{}) catch return false;
    return true;
}

/// Wraps every project-path `@import("...")` literal (and the binding of a
/// top-level `const x = @import("...")`) in document control markers, so a
/// file loaded from disk gains editable dots on its import lines. Markers
/// render back to the exact original text, so `Document.rendered` round-trips.
/// Unparseable files are returned unchanged. Caller owns the result.
pub fn markupImports(gpa: std.mem.Allocator, source: []const u8) ![]u8 {
    const z = try gpa.dupeSentinel(u8, source, 0);
    defer gpa.free(z);
    var tree = std.zig.Ast.parse(gpa, z, .{ .mode = .zig }) catch return gpa.dupe(u8, source);
    defer tree.deinit(gpa);

    const Repl = struct { start: usize, end: usize, kind_byte: u8 };
    var repls = std.ArrayList(Repl).empty;
    defer repls.deinit(gpa);

    // Bindings of top-level `const <name> = @import("<path>")`.
    for (tree.rootDecls()) |decl| {
        const var_decl = tree.fullVarDecl(decl) orelse continue;
        const init_node = var_decl.ast.init_node.unwrap() orelse continue;
        if (!isPathImport(&tree, init_node)) continue;
        const name_token = var_decl.ast.mut_token + 1;
        if (tree.tokenTag(name_token) != .identifier) continue;
        const start = tree.tokens.items(.start)[name_token];
        try repls.append(gpa, .{
            .start = start,
            .end = start + tree.tokenSlice(name_token).len,
            .kind_byte = document.ControlKind.decl_binding.byte(),
        });
    }

    // Every `@import("<path>")` literal's content.
    const node_count = tree.nodes.items(.tag).len;
    for (0..node_count) |i| {
        const node: std.zig.Ast.Node.Index = @enumFromInt(@as(u32, @intCast(i)));
        if (!isPathImport(&tree, node)) continue;
        var buf: [2]std.zig.Ast.Node.Index = undefined;
        const params = tree.builtinCallParams(&buf, node).?;
        const lit_token = tree.nodeMainToken(params[0]);
        const slice = tree.tokenSlice(lit_token);
        const start = tree.tokens.items(.start)[lit_token];
        try repls.append(gpa, .{
            .start = start + 1, // inside the quotes
            .end = start + slice.len - 1,
            .kind_byte = document.ControlKind.import_module.byte(),
        });
    }

    // Splice back-to-front so earlier offsets stay valid.
    std.mem.sort(Repl, repls.items, {}, struct {
        fn gt(_: void, a: Repl, b: Repl) bool {
            return a.start > b.start;
        }
    }.gt);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, source);
    for (repls.items) |r| {
        try out.insertSlice(gpa, r.end, &[_]u8{document.close_byte});
        try out.insertSlice(gpa, r.start, &[_]u8{ document.open_byte, r.kind_byte });
    }
    return out.toOwnedSlice(gpa);
}

/// True when `node` is `@import("<literal>")` with a project-path literal.
fn isPathImport(tree: *const std.zig.Ast, node: std.zig.Ast.Node.Index) bool {
    const tag = tree.nodeTag(node);
    if (tag != .builtin_call_two and tag != .builtin_call_two_comma and
        tag != .builtin_call and tag != .builtin_call_comma) return false;
    const builtin_token = tree.nodeMainToken(node);
    if (!std.mem.eql(u8, tree.tokenSlice(builtin_token), "@import")) return false;
    var buf: [2]std.zig.Ast.Node.Index = undefined;
    const params = tree.builtinCallParams(&buf, node) orelse return false;
    if (params.len < 1 or tree.nodeTag(params[0]) != .string_literal) return false;
    const slice = tree.tokenSlice(tree.nodeMainToken(params[0]));
    if (slice.len < 2 or slice[0] != '"') return false;
    return isPathLiteral(slice[1 .. slice.len - 1]);
}

// ---- tests ------------------------------------------------------------------

fn testIndex(gpa: std.mem.Allocator, root: []const u8) !Index {
    return Index.init(gpa, root);
}

test "markupImports wraps path imports and round-trips through Document" {
    const gpa = std.testing.allocator;
    const source =
        \\const std = @import("std");
        \\const math = @import("utils/math.zig");
        \\pub fn main() void {}
        \\
    ;
    const marked = try markupImports(gpa, source);
    defer gpa.free(marked);

    // The std import is external: untouched. The math import gets binding and
    // module markers.
    try std.testing.expect(std.mem.indexOf(u8, marked, "\x01dstd\x02") == null);
    try std.testing.expect(std.mem.indexOf(u8, marked, "const \x01dmath\x02 = @import(\"\x01mutils/math.zig\x02\")") != null);

    // Rendering the document restores the exact original bytes (seed appends
    // its own trailing dot, so compare only the source prefix).
    var doc = document.Document.init(gpa);
    defer doc.deinit();
    try doc.seed(marked);
    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings(source, rendered[0..source.len]);

    // The marked-up file exposes the import as editable controls.
    try std.testing.expect(doc.firstOfKind(.import_module) != null);
    try std.testing.expect(doc.firstOfKind(.decl_binding) != null);
}

test "identifierOccurrences finds identifier tokens only" {
    const gpa = std.testing.allocator;
    const source =
        \\const math = @import("utils/math.zig");
        \\const s = "math is not code"; // math comment
        \\pub fn f() void { _ = math; _ = s; }
    ;
    const z = try gpa.dupeSentinel(u8, source, 0);
    defer gpa.free(z);
    const ranges = try identifierOccurrences(gpa, z, "math");
    defer gpa.free(ranges);
    try std.testing.expectEqual(@as(usize, 2), ranges.len);
    for (ranges) |r| {
        try std.testing.expectEqualStrings("math", source[r.start..r.end]);
    }
}

test "imports of a project file are recorded with resolved paths" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index = try testIndex(gpa, "/proj");
    defer index.deinit();

    const source =
        \\const std = @import("std");
        \\const math = @import("utils/math.zig");
        \\const far = @import("../../outside/other.zig");
        \\const dep = @import("some_package");
    ;
    const z = try gpa.dupeSentinel(u8, source, 0);
    defer gpa.free(z);
    try index.updateSource("/proj/src/main.zig", z, io);

    const key = try index.keyOf(gpa, "/proj/src/main.zig");
    defer gpa.free(key);
    const entry = index.fileEntry(key).?;

    try std.testing.expectEqual(@as(usize, 4), entry.imports.items.len);

    const std_imp = entry.imports.items[0];
    try std.testing.expect(std_imp.external);
    try std.testing.expectEqualStrings("std", std_imp.binding.?);

    const math_imp = entry.imports.items[1];
    try std.testing.expectEqualStrings("utils/math.zig", math_imp.raw);
    try std.testing.expectEqualStrings("/proj/src/utils/math.zig", math_imp.resolved.?);
    try std.testing.expectEqualStrings("math", math_imp.binding.?);
    // Nothing is on disk in this test, so the resolved import reads missing.
    try std.testing.expect(math_imp.missing);
    // Byte range covers exactly the literal content.
    try std.testing.expectEqualStrings(source[math_imp.lit_start..math_imp.lit_end], "utils/math.zig");

    // Outside the project root: external, never rewritten.
    const far_imp = entry.imports.items[2];
    try std.testing.expect(far_imp.external);
    try std.testing.expect(far_imp.resolved == null);

    // A package module name: external, never resolved or rewritten.
    const dep_imp = entry.imports.items[3];
    try std.testing.expect(dep_imp.external);
    try std.testing.expect(dep_imp.resolved == null);
    try std.testing.expectEqualStrings("dep", dep_imp.binding.?);
}

test "build.zig string literals are all recorded" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index = try testIndex(gpa, "/proj");
    defer index.deinit();

    const source =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    const exe = b.addExecutable(.{ .root_source_file = b.path("src/main.zig") });
        \\    exe.root_module.addIncludePath(b.path("deps"));
        \\}
    ;
    const z = try gpa.dupeSentinel(u8, source, 0);
    defer gpa.free(z);
    try index.updateSource("/proj/build.zig", z, io);

    const key = try index.keyOf(gpa, "/proj/build.zig");
    defer gpa.free(key);
    const entry = index.fileEntry(key).?;

    try std.testing.expectEqual(@as(usize, 2), entry.build_strings.items.len);
    try std.testing.expectEqualStrings("src/main.zig", entry.build_strings.items[0].raw);
    try std.testing.expectEqualStrings("deps", entry.build_strings.items[1].raw);
    try std.testing.expectEqualStrings(
        source[entry.build_strings.items[0].lit_start..entry.build_strings.items[0].lit_end],
        "src/main.zig",
    );
}

test "importersOf finds reverse references" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index = try testIndex(gpa, "/proj");
    defer index.deinit();

    const a = try gpa.dupeSentinel(u8, "const m = @import(\"utils/math.zig\");\n", 0);
    defer gpa.free(a);
    const b = try gpa.dupeSentinel(u8, "const m = @import(\"../utils/math.zig\");\n", 0);
    defer gpa.free(b);
    try index.updateSource("/proj/src/main.zig", a, io);
    try index.updateSource("/proj/src/deep/x.zig", b, io);

    var importers = std.ArrayList(Importer).empty;
    defer importers.deinit(gpa);
    try index.importersOf("/proj/src/utils/math.zig", &importers);
    try std.testing.expectEqual(@as(usize, 2), importers.items.len);
}

test "importsUnder finds imports pointing into a folder" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index = try testIndex(gpa, "/proj");
    defer index.deinit();

    const a = try gpa.dupeSentinel(u8, "const m = @import(\"utils/math.zig\");\nconst v = @import(\"utils/vector.zig\");\nconst o = @import(\"other.zig\");\n", 0);
    defer gpa.free(a);
    try index.updateSource("/proj/src/main.zig", a, io);

    var under = std.ArrayList(Importer).empty;
    defer under.deinit(gpa);
    try index.importsUnder("/proj/src/utils", &under);
    try std.testing.expectEqual(@as(usize, 2), under.items.len);
}

test "updating a file replaces its stale entries" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var index = try testIndex(gpa, "/proj");
    defer index.deinit();

    const a = try gpa.dupeSentinel(u8, "const m = @import(\"one.zig\");\n", 0);
    defer gpa.free(a);
    try index.updateSource("/proj/src/main.zig", a, io);
    const b = try gpa.dupeSentinel(u8, "const m = @import(\"two.zig\");\n", 0);
    defer gpa.free(b);
    try index.updateSource("/proj/src/main.zig", b, io);

    const key = try index.keyOf(gpa, "/proj/src/main.zig");
    defer gpa.free(key);
    const entry = index.fileEntry(key).?;
    try std.testing.expectEqual(@as(usize, 1), entry.imports.items.len);
    try std.testing.expectEqualStrings("two.zig", entry.imports.items[0].raw);
}
