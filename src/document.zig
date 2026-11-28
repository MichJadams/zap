//! The editable text of one Zig source file.
//!
//! A file is plain text plus *dots*: the spans the controller can navigate to.
//! Some dots are empty insertion points (a place to add an item); others wrap a
//! piece of existing code that can be changed. Each kind is encoded in its
//! marker so byte positions never have to be re-inferred after an edit, and so
//! the UI can offer only values that are legal in that position.
//!
//! Encoding: `\x01 <kind byte> value \x02`. Control bytes cannot appear in Zig
//! source, so real operators like `<<` or `}}` are never mistaken for markers.

const std = @import("std");
const call_param = @import("catalog.zig");

pub const open_byte: u8 = 0x01;
pub const close_byte: u8 = 0x02;

pub const ControlKind = enum {
    /// Empty slot: add a top-level declaration or a statement here.
    add,
    /// The binding name in `const <name> = @import(...)`.
    decl_binding,
    /// The builtin that loads a module: `@import`, `@cImport`.
    import_builtin,
    /// The module name inside `@import("<module>")`.
    import_module,
    /// The keyword before `fn`, stored with its trailing space.
    fn_modifier,
    /// The function's name. Highlighted, not dotted.
    fn_name,
    /// The function's return type. Highlighted, not dotted.
    fn_ret,
    /// An empty slot in a parameter list, inside the parentheses.
    param_slot,
    /// The callee of a call statement, e.g. `std.debug.print`.
    call_target,
    /// One argument of a call.
    call_arg,
    /// A declaration's name, in `const <name> = ...`.
    decl_name,
    /// A declaration's type, stored with its `: ` prefix so an empty value
    /// renders as nothing. Always dotted (used by `var`).
    decl_type,
    /// A declaration's type for `const`, where the dot is hidden until a type
    /// has actually been chosen.
    decl_type_opt,
    /// A declaration's value expression.
    decl_value,
    /// An empty slot inside a struct / enum / union / error-set body.
    container_body,
    /// The green dot that trails a completed expression and extends it.
    suffix,

    pub fn byte(self: ControlKind) u8 {
        return switch (self) {
            .add => 'a',
            .decl_binding => 'd',
            .import_builtin => 'i',
            .import_module => 'm',
            .fn_modifier => 'f',
            .fn_name => 'n',
            .fn_ret => 'r',
            .param_slot => 'p',
            .call_target => 'c',
            .call_arg => 'g',
            .decl_name => 'N',
            .decl_type => 'T',
            .decl_type_opt => 't',
            .decl_value => 'V',
            .container_body => 'B',
            .suffix => 'S',
        };
    }

    pub fn fromByte(b: u8) ?ControlKind {
        inline for (std.meta.tags(ControlKind)) |kind| {
            if (kind.byte() == b) return kind;
        }
        return null;
    }

    /// True when the span is drawn as a dot. Dots mark *insertion points* and
    /// the slots that hold a declaration's pieces; a function's name and return
    /// type are highlighted instead.
    pub fn hasDot(self: ControlKind) bool {
        return switch (self) {
            .fn_name, .fn_ret, .import_builtin, .import_module, .decl_binding, .call_target, .call_arg => false,
            else => true,
        };
    }

    /// True when the dot exists to have something written into it, so it is
    /// drawn as an empty dot rather than beside existing text.
    pub fn isInsertion(self: ControlKind) bool {
        return self == .add or self == .param_slot or self == .container_body or self == .suffix;
    }

    /// True when this dot starts a new *statement*, which is a different
    /// question from "is it drawn empty": the suffix dot is empty but extends
    /// an existing expression instead.
    pub fn isStatementSlot(self: ControlKind) bool {
        return self == .add;
    }

    /// True when this dot can only appear inside a function body or signature.
    pub fn inFunction(self: ControlKind) bool {
        return switch (self) {
            .add, .param_slot, .call_target, .call_arg => true,
            else => false,
        };
    }

    /// True when activating the dot opens a text box rather than a picker.
    pub fn isTextEntry(self: ControlKind) bool {
        return self == .fn_name or self == .decl_binding or self == .decl_name;
    }

    /// The values offered when this dot is activated. Ordered, deduplicated.
    pub fn options(self: ControlKind) []const []const u8 {
        return switch (self) {
            .add, .container_body => &.{},
            .suffix => &suffix_options,
            .import_builtin => &.{ "@import", "@cImport" },
            .import_module => &.{ "std", "builtin", "root" },
            .fn_modifier => &.{ "", "pub", "export", "extern", "inline", "noinline" },
            .fn_ret => &.{ "void", "!void", "i32", "u32", "bool", "[]const u8" },
            .decl_binding => &.{ "std", "builtin", "root" },
            .fn_name => &.{ "main", "greet", "run", "init" },
            .param_slot => &.{ "name: []const u8", "x: i32", "list: []const u8" },
            .call_target => &.{ "std.debug.print", "std.debug.assert" },
            .call_arg => &.{ "\"Hello, world!\\n\"", ".{}" },
            .decl_name => &.{},
            .decl_type, .decl_type_opt => &.{ "", ": i32", ": u32", ": bool", ": []const u8", ": f64", ": type" },
            .decl_value => &value_options,
        };
    }
};

/// The grouped value menu. `define ▸` opens its own submenu rather than
/// inserting text, which is why it carries a marker glyph.
///
/// The ink menu only offers *starting points and prefix forms*. Anything that
/// builds on an existing value — member access, calls, indexing, infix
/// operators, `catch`, `orelse` — belongs to the green suffix dot instead.
pub const value_options = [_][]const u8{
    "reference",
    "call/builtin",
    "literal",
    "special",
    "composite",
    "type/define",
    "prefix op",
    "if",
    "switch",
    "block",
    "comptime",
};

/// What the green suffix dot offers. Each choice either closes the expression
/// (`.member`, `.?`, `.*`) or wraps it and opens new ink dots (`+ [value]`).
pub const suffix_options = [_][]const u8{
    ".member",
    "(call)",
    "[index]",
    "[a..b] slice",
    ".? unwrap",
    ".* deref",
    "+",
    "-",
    "*",
    "/",
    "%",
    "==",
    "!=",
    "<",
    ">",
    "<=",
    ">=",
    "and",
    "or",
    "++",
    "**",
    "catch",
    "orelse",
};

/// The `reference` group sources, nearest scope first.
pub const reference_sources = [_][]const u8{
    "captures",
    "locals in this block",
    "enclosing blocks",
    "parameters",
    "file declarations",
    "imports",
};

/// The ink menu's `prefix op` group.
pub const prefix_ops = [_][]const u8{
    "try",
    "& address-of",
    "- negate",
    "! not",
    "~ bitwise not",
};

/// Value-producing builtins offered under `call/builtin ▸ builtin`.
pub const value_builtins = [_][]const u8{
    "@as",
    "@intCast",
    "@floatCast",
    "@truncate",
    "@bitCast",
    "@TypeOf",
    "@sizeOf",
    "@typeName",
    "@min",
    "@max",
    "@abs",
    "@sqrt",
    "@splat",
    "@import",
    "@errorName",
    "@tagName",
};

/// Which keyword introduces a declaration.
pub const DeclKind = enum { constant, variable, comptime_var };

/// The container kinds a constant's value can become. Types are values in Zig,
/// so there is no separate "type definition" entry in the statement menu.
pub const ContainerKind = enum {
    struct_,
    enum_,
    @"union",
    error_set,

    pub fn label(self: ContainerKind) []const u8 {
        return switch (self) {
            .struct_ => "struct",
            .enum_ => "enum",
            .@"union" => "union",
            .error_set => "error set",
        };
    }

    /// The Zig keywords that open this container. A tagged union carries its
    /// tag in the type, which is what makes `union(enum)` useful.
    pub fn text(self: ContainerKind) []const u8 {
        return switch (self) {
            .struct_ => "struct",
            .enum_ => "enum",
            .@"union" => "union(enum)",
            .error_set => "error",
        };
    }

    pub const all = [_]ContainerKind{ .struct_, .enum_, .@"union", .error_set };

    /// What a container body offers once it exists.
    pub fn bodyItems(self: ContainerKind) []const []const u8 {
        return switch (self) {
            .struct_ => &.{ "field", "fn", "const" },
            .enum_ => &.{ "tag", "fn" },
            .@"union" => &.{ "field", "fn" },
            .error_set => &.{ "error name" },
        };
    }
};

/// Which declaration form the `declare` statement menu opens.
pub const declare_options = [_][]const u8{ "constant", "variable", "destructure" };

pub const Control = struct {
    kind: ControlKind,
    /// Byte range of the value between the markers.
    start: usize,
    end: usize,
    /// Byte range of the whole thing including markers.
    outer_start: usize,
    outer_end: usize,
};

/// Where a dot sits, in screen terms: a zero-based line, and the column in
/// visible characters (markers and control values excluded from the count the
/// way the renderer draws them).
pub const Position = struct { line: usize, column: usize };

/// A brand new file: a single insertion dot on its own line.
const empty_document = "\x01a\x02\n";

pub const Document = struct {
    gpa: std.mem.Allocator,
    text: std.ArrayList(u8),
    cursor: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Document {
        var doc = Document{ .gpa = gpa, .text = .empty };
        doc.text.appendSlice(gpa, empty_document) catch {};
        return doc;
    }

    pub fn deinit(self: *Document) void {
        self.text.deinit(self.gpa);
    }

    pub fn contents(self: *const Document) []const u8 {
        return self.text.items;
    }

    /// Loads file text. An empty file becomes one insertion dot; existing
    /// content keeps a trailing dot so more can always be added.
    pub fn seed(self: *Document, source: []const u8) !void {
        self.text.clearRetainingCapacity();
        if (std.mem.trim(u8, source, " \t\r\n").len == 0) {
            try self.text.appendSlice(self.gpa, empty_document);
        } else {
            try self.text.appendSlice(self.gpa, source);
            if (self.text.items[self.text.items.len - 1] != '\n') try self.text.append(self.gpa, '\n');
            try self.text.appendSlice(self.gpa, empty_document);
        }
        self.cursor = 0;
    }

    // ---- authoring ---------------------------------------------------------

    /// Inserts an import at the trailing insertion dot, keeping that dot so
    /// another can follow. Returns the index of the new binding dot.
    pub fn addImport(self: *Document, binding: []const u8, module: []const u8) !usize {
        const at = self.firstOfKind(.add) orelse self.controlCount();
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);
        try body.appendSlice(self.gpa, "const ");
        try appendControl(&body, self.gpa, .decl_binding, binding);
        try body.appendSlice(self.gpa, " = ");
        try appendControl(&body, self.gpa, .import_builtin, "@import");
        try body.appendSlice(self.gpa, "(\"");
        try appendControl(&body, self.gpa, .import_module, module);
        try body.appendSlice(self.gpa, "\");\n");
        try self.insertBeforeControl(at, body.items);
        return at;
    }

    /// Inserts a function skeleton above the trailing insertion dot. The name
    /// and return type are highlight-only spans; the parameter list opens with
    /// an insertion dot inside the parentheses, and the body with one inside
    /// the braces. Returns the index of the modifier dot.
    pub fn addFunction(self: *Document, modifier: []const u8, name: []const u8, ret: []const u8) !usize {
        const at = self.firstOfKind(.add) orelse self.controlCount();
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);
        // The modifier dot holds the keyword plus its separating space, so an
        // empty modifier renders as `fn` rather than ` fn`.
        const modifier_with_space = if (modifier.len == 0)
            try self.gpa.dupe(u8, "")
        else
            try std.fmt.allocPrint(self.gpa, "{s} ", .{modifier});
        defer self.gpa.free(modifier_with_space);

        try appendControl(&body, self.gpa, .fn_modifier, modifier_with_space);
        try body.appendSlice(self.gpa, "fn ");
        try appendControl(&body, self.gpa, .fn_name, name);
        try body.append(self.gpa, '(');
        try appendControl(&body, self.gpa, .param_slot, "");
        try body.appendSlice(self.gpa, ") ");
        try appendControl(&body, self.gpa, .fn_ret, ret);
        try body.appendSlice(self.gpa, " {\n    ");
        try appendControl(&body, self.gpa, .add, "");
        try body.appendSlice(self.gpa, "\n}\n");
        try self.insertBeforeControl(at, body.items);
        return at;
    }

    /// Inserts a declaration above `at`, keeping that insertion dot. `kind` is
    /// `const`, `var` or `comptime var`.
    ///
    /// A `const` starts fully inferred: the type dot is hidden (`decl_type_opt`
    /// holds nothing) and the value slot is what the user fills. A `var` shows
    /// its type dot from the start, since `var x = 5;` has no usable inferred
    /// type for a runtime variable.
    pub fn addDeclaration(self: *Document, at: usize, kind: DeclKind, name: []const u8) !usize {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);

        try body.appendSlice(self.gpa, switch (kind) {
            .constant => "const ",
            .variable => "var ",
            .comptime_var => "comptime var ",
        });
        // The name slot, orange, is the first control added.
        try appendControl(&body, self.gpa, .decl_name, name);

        switch (kind) {
            .constant => try appendControl(&body, self.gpa, .decl_type_opt, ""),
            else => try appendControl(&body, self.gpa, .decl_type, ""),
        }

        try body.appendSlice(self.gpa, " = ");
        try appendControl(&body, self.gpa, .decl_value, "");
        try body.appendSlice(self.gpa, ";\n");

        try self.insertBeforeControl(at, body.items);
        return at;
    }

    /// Inserts a destructuring declaration: `const a, const b = <value>;`
    /// Returns the index of the `a` name dot.
    pub fn addDestructure(self: *Document, at: usize) !usize {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);

        try body.appendSlice(self.gpa, "const ");
        try appendControl(&body, self.gpa, .decl_name, "");
        try body.appendSlice(self.gpa, ", const ");
        try appendControl(&body, self.gpa, .decl_name, "");
        try body.appendSlice(self.gpa, " = ");
        try appendControl(&body, self.gpa, .decl_value, "");
        try body.appendSlice(self.gpa, ";\n");

        try self.insertBeforeControl(at, body.items);
        return at;
    }

    /// Replaces the value slot at `index` with a container definition, so
    /// `const Point = <value>` becomes `const Point = struct { … }`.
    ///
    /// The whole slot — markers included — is replaced rather than filled,
    /// because markers cannot nest: the body dot would otherwise sit inside
    /// another control and break the scan. Returns the index of the new body
    /// insertion dot.
    pub fn defineContainer(self: *Document, index: usize, kind: ContainerKind) !usize {
        const ctl = self.control(index) orelse return error.NoSuchControl;

        var replacement: std.ArrayList(u8) = .empty;
        defer replacement.deinit(self.gpa);
        if (kind == .error_set) {
            try replacement.appendSlice(self.gpa, "error{ ");
            try appendControl(&replacement, self.gpa, .container_body, "");
            try replacement.appendSlice(self.gpa, " }");
        } else {
            try replacement.appendSlice(self.gpa, kind.text());
            try replacement.appendSlice(self.gpa, " {\n    ");
            try appendControl(&replacement, self.gpa, .container_body, "");
            try replacement.appendSlice(self.gpa, "\n}");
        }

        try self.text.replaceRange(self.gpa, ctl.outer_start, ctl.outer_end - ctl.outer_start, replacement.items);

        // The new body dot takes the old value slot's position.
        return index;
    }

    /// Inserts a call statement above a body insertion dot, keeping that dot
    /// below. The callee and each argument are separate dots.
    pub fn addCall(self: *Document, body_dot: usize, target: []const u8, args: []const []const u8) !void {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);
        try appendControl(&body, self.gpa, .call_target, target);
        try body.append(self.gpa, '(');
        for (args, 0..) |arg, i| {
            if (i != 0) try body.appendSlice(self.gpa, ", ");
            try appendControl(&body, self.gpa, .call_arg, arg);
        }
        try body.appendSlice(self.gpa, ");\n    ");
        try self.insertBeforeControl(body_dot, body.items);
    }

    /// A parameter slot inside a call. `kind` picks the dot colour: a value
    /// parameter is ink, a type parameter is yellow.
    fn appendParam(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, kind: ControlKind) !void {
        try appendControl(buf, gpa, kind, "");
    }

    /// Builds a call at `at`, replacing the dot there. The callee becomes plain
    /// text and each parameter gets its own dot, coloured by what the parameter
    /// expects.
    ///
    /// There are two placements, and they differ in how the statement ends:
    ///
    /// * a declaration's value slot (`const x = <here>;`) — the declaration
    ///   already supplies the `;`, so nothing is appended;
    /// * a statement dot in a body — the call *is* the statement, so it gets
    ///   its own `;` and a trailing newline.
    ///
    /// Returns the index of the first parameter dot, or of the trailing suffix
    /// dot when there are none.
    pub fn buildCall(
        self: *Document,
        at: usize,
        callee: []const u8,
        params: []const call_param.Param,
        returns: call_param.Returns,
        needs_discard: bool,
    ) !usize {
        const ctl = self.control(at) orelse return error.NoSuchControl;
        const as_statement = ctl.kind == .add;

        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(self.gpa);

        // A call that can't be ignored is written as `_ = callee(...)`, which
        // is the idiomatic discard and keeps the file compiling.
        if (needs_discard) try body.appendSlice(self.gpa, "_ = ");
        try body.appendSlice(self.gpa, callee);
        try body.append(self.gpa, '(');

        for (params, 0..) |p, i| {
            if (i != 0) try body.appendSlice(self.gpa, ", ");
            // A type parameter is a yellow slot; everything else is ink.
            try appendParam(&body, self.gpa, if (p.isType()) .decl_type else .decl_value);
        }
        try body.append(self.gpa, ')');

        // The result is a value, so a suffix dot follows for chaining. A void
        // call has nothing to extend.
        if (returns != .void) try appendControl(&body, self.gpa, .suffix, "");

        if (as_statement) {
            try body.appendSlice(self.gpa, ";\n    ");
            // A statement replaces the dot it was built from; the body keeps
            // the trailing insertion dot below.
            try self.insertBeforeControl(at, body.items);
            return at;
        }

        // In a value slot the declaration supplies the terminator.
        try self.text.replaceRange(self.gpa, ctl.outer_start, ctl.outer_end - ctl.outer_start, body.items);
        return at;
    }

    /// Fills the parameter dot at `index` with an expression. The dot stays a
    /// single control, so filling one argument never shifts the indices of the
    /// ones after it.
    pub fn setArgument(self: *Document, index: usize, expr: []const u8) !void {
        try self.setValue(index, expr);
    }

    fn insertBeforeControl(self: *Document, index: usize, body: []const u8) !void {
        const ctl = self.control(index) orelse {
            try self.text.appendSlice(self.gpa, body);
            try self.text.appendSlice(self.gpa, empty_document);
            return;
        };
        try self.text.insertSlice(self.gpa, ctl.outer_start, body);
    }

    // ---- controls ----------------------------------------------------------

    pub fn controlCount(self: *const Document) usize {
        var n: usize = 0;
        var from: usize = 0;
        while (self.nextControl(from)) |ctl| {
            n += 1;
            from = ctl.outer_end;
        }
        return n;
    }

    pub fn control(self: *const Document, index: usize) ?Control {
        var from: usize = 0;
        var i: usize = 0;
        while (self.nextControl(from)) |ctl| {
            if (i == index) return ctl;
            from = ctl.outer_end;
            i += 1;
        }
        return null;
    }

    pub fn valueText(self: *const Document, index: usize) []const u8 {
        const ctl = self.control(index) orelse return "";
        return self.text.items[ctl.start..ctl.end];
    }

    fn nextControl(self: *const Document, from: usize) ?Control {
        const text = self.text.items;
        const open = std.mem.indexOfScalarPos(u8, text, from, open_byte) orelse return null;
        if (open + 1 >= text.len) return null;
        const kind = ControlKind.fromByte(text[open + 1]) orelse return null;
        const close = std.mem.indexOfScalarPos(u8, text, open + 2, close_byte) orelse return null;
        return .{
            .kind = kind,
            .start = open + 2,
            .end = close,
            .outer_start = open,
            .outer_end = close + 1,
        };
    }

    pub fn setValue(self: *Document, index: usize, value: []const u8) !void {
        const ctl = self.control(index) orelse return error.NoSuchControl;
        try self.text.replaceRange(self.gpa, ctl.start, ctl.end - ctl.start, value);
    }

    /// Writes a modifier, keeping the space that separates it from `fn`.
    pub fn setModifier(self: *Document, index: usize, modifier: []const u8) !void {
        if (modifier.len == 0) return self.setValue(index, "");
        const with_space = try std.fmt.allocPrint(self.gpa, "{s} ", .{modifier});
        defer self.gpa.free(with_space);
        try self.setValue(index, with_space);
    }

    pub fn firstOfKind(self: *const Document, kind: ControlKind) ?usize {
        var i: usize = 0;
        while (i < self.controlCount()) : (i += 1) {
            if (self.control(i).?.kind == kind) return i;
        }
        return null;
    }

    // ---- spatial navigation ------------------------------------------------

    /// Line and column of a dot, counted in the characters the renderer draws.
    /// A filled dot occupies its value's width; an empty one occupies a single
    /// cell, which is what the dot glyph takes up.
    pub fn position(self: *const Document, index: usize) ?Position {
        const ctl = self.control(index) orelse return null;
        const text = self.text.items;

        const before = text[0..ctl.outer_start];
        const line = std.mem.count(u8, before, "\n");
        const line_start = if (std.mem.lastIndexOfScalar(u8, before, '\n')) |at| at + 1 else 0;

        return .{ .line = line, .column = visibleWidth(text[line_start..ctl.outer_start], ctl.kind) };
    }

    /// The dot above the one at `from`, preferring the closest column.
    pub fn up(self: *const Document, from: usize) ?usize {
        return self.vertical(from, -1);
    }

    /// The dot below the one at `from`, preferring the closest column.
    pub fn down(self: *const Document, from: usize) ?usize {
        return self.vertical(from, 1);
    }

    /// Moves to the nearest dot on the next populated line in `direction`.
    ///
    /// Lines without dots are skipped rather than blocking movement: a closing
    /// `}` often has no dot, and getting stuck inside a function because the
    /// brace in between is empty would make the outer dot unreachable.
    fn vertical(self: *const Document, from: usize, direction: i32) ?usize {
        const origin = self.position(from) orelse return null;

        var best: ?usize = null;
        var best_line: usize = if (direction < 0) 0 else std.math.maxInt(usize);
        var best_distance: usize = std.math.maxInt(usize);

        var i: usize = 0;
        while (i < self.controlCount()) : (i += 1) {
            if (i == from) continue;
            const pos = self.position(i) orelse continue;

            const is_beyond = if (direction < 0) pos.line < origin.line else pos.line > origin.line;
            if (!is_beyond) continue;

            // Prefer the closest line in that direction; within it, the closest
            // column. Comparing (line distance, column distance) keeps this a
            // single pass.
            const line_gap = if (direction < 0) origin.line - pos.line else pos.line - origin.line;
            const current_gap = if (direction < 0) origin.line - best_line else best_line - origin.line;

            const column_gap = if (pos.column > origin.column) pos.column - origin.column else origin.column - pos.column;

            if (best == null or line_gap < current_gap or (line_gap == current_gap and column_gap < best_distance)) {
                best = i;
                best_line = pos.line;
                best_distance = column_gap;
            }
        }
        return best;
    }

    /// The previous or next dot on the same line.
    pub fn horizontal(self: *const Document, from: usize, direction: i32) ?usize {
        const origin = self.position(from) orelse return null;
        var best: ?usize = null;
        var best_column: usize = if (direction < 0) 0 else std.math.maxInt(usize);

        var i: usize = 0;
        while (i < self.controlCount()) : (i += 1) {
            if (i == from) continue;
            const pos = self.position(i) orelse continue;
            if (pos.line != origin.line) continue;

            if (direction < 0) {
                // Nearest dot strictly to the left.
                if (pos.column < origin.column and pos.column >= best_column) {
                    best_column = pos.column;
                    best = i;
                }
            } else if (pos.column > origin.column and pos.column <= best_column) {
                best_column = pos.column;
                best = i;
            }
        }
        return best;
    }

    /// Writes an expression into the ink dot at `index`, leaving a green
    /// suffix dot after it so the value can be extended. `expr` is the
    /// expression text with any of its own inner dots already encoded.
    ///
    /// The whole slot is replaced rather than filled, because the trailing
    /// suffix dot would otherwise nest inside another control's markers.
    /// Returns the index the suffix dot now occupies.
    pub fn setExpression(self: *Document, index: usize, expr: []const u8) !usize {
        const ctl = self.control(index) orelse return error.NoSuchControl;

        var replacement: std.ArrayList(u8) = .empty;
        defer replacement.deinit(self.gpa);
        try appendControl(&replacement, self.gpa, .decl_value, expr);
        try appendControl(&replacement, self.gpa, .suffix, "");

        try self.text.replaceRange(self.gpa, ctl.outer_start, ctl.outer_end - ctl.outer_start, replacement.items);

        // The value dot still starts at `index`; the suffix follows it.
        return index + 1;
    }

    /// Extends the expression ending at the suffix dot `index` with `link`,
    /// which is text appended after the expression (`.len`, `.?`, `[0]`, …).
    /// A fresh suffix dot is kept at the end so chains keep growing.
    pub fn extendSuffix(self: *Document, index: usize, link: []const u8) !void {
        const ctl = self.control(index) orelse return error.NoSuchControl;
        if (ctl.kind != .suffix) return error.NotASuffix;

        // Insert the link just before this dot's markers: it becomes part of
        // the expression, and the dot stays at the end of the chain.
        try self.text.insertSlice(self.gpa, ctl.outer_start, link);
    }

    /// Turns the suffix dot at `index` into an infix operator: the operator is
    /// inserted before the dot and a new ink dot opens on its right, so
    /// `price[.]` + `*` becomes `price * [value][.]`.
    pub fn extendInfix(self: *Document, index: usize, op: []const u8) !void {
        const ctl = self.control(index) orelse return error.NoSuchControl;
        if (ctl.kind != .suffix) return error.NotASuffix;

        var insert: std.ArrayList(u8) = .empty;
        defer insert.deinit(self.gpa);
        try insert.appendSlice(self.gpa, " ");
        try insert.appendSlice(self.gpa, op);
        try insert.appendSlice(self.gpa, " ");
        try appendControl(&insert, self.gpa, .decl_value, "");

        try self.text.insertSlice(self.gpa, ctl.outer_start, insert.items);
    }

    pub fn countKind(self: *const Document, kind: ControlKind) usize {
        var n: usize = 0;
        var i: usize = 0;
        while (i < self.controlCount()) : (i += 1) {
            if (self.control(i).?.kind == kind) n += 1;
        }
        return n;
    }

    /// Writes `_ = <name>;` after the declaration at `index`, which is how Zig
    /// silences the "unused local" error.
    pub fn discardDeclaration(self: *Document, index: usize) !void {
        const ctl = self.control(index) orelse return error.NoSuchControl;
        if (ctl.kind != .decl_name) return error.NotADeclaration;

        const line_end = std.mem.indexOfScalarPos(u8, self.text.items, ctl.end, '\n') orelse self.text.items.len;
        // Insert on the line after the declaration.
        const insert_at = if (line_end < self.text.items.len) line_end + 1 else self.text.items.len;

        var stmt: std.ArrayList(u8) = .empty;
        defer stmt.deinit(self.gpa);
        try stmt.appendSlice(self.gpa, "    _ = ");
        try stmt.appendSlice(self.gpa, self.text.items[ctl.start..ctl.end]);
        try stmt.appendSlice(self.gpa, ";\n");

        try self.text.insertSlice(self.gpa, insert_at, stmt.items);
    }

    /// Switches `var` to `const` for the declaration whose name is at `index`.
    /// Zig rejects a `var` that is never mutated.
    pub fn makeConst(self: *Document, index: usize) !void {
        const ctl = self.control(index) orelse return error.NoSuchControl;
        if (ctl.kind != .decl_name) return error.NotADeclaration;

        // Find the keyword immediately before the name on the same line.
        const line_start = if (std.mem.lastIndexOfScalar(u8, self.text.items[0..ctl.outer_start], '\n')) |at| at + 1 else 0;
        const prefix = self.text.items[line_start..ctl.outer_start];
        if (std.mem.indexOf(u8, prefix, "comptime var ")) |at| {
            try self.text.replaceRange(self.gpa, line_start + at, "comptime var ".len, "comptime const ");
        } else if (std.mem.indexOf(u8, prefix, "var ")) |at| {
            try self.text.replaceRange(self.gpa, line_start + at, "var ".len, "const ");
        }
    }

    /// Removes the whole declaration containing the control at `index`: from
    /// the start of its line through its terminating `;` and newline. This is
    /// the deletion rule for single-line declarations such as imports (used by
    /// the broken-import quick fix).
    pub fn removeDeclaration(self: *Document, index: usize) !void {
        const ctl = self.control(index) orelse return error.NoSuchControl;
        const text = self.text.items;
        const line_start = if (std.mem.lastIndexOfScalar(u8, text[0..ctl.outer_start], '\n')) |at| at + 1 else 0;
        // The declaration ends at its first `;`; fall back to the line end.
        var end = std.mem.indexOfScalarPos(u8, text, ctl.end, ';') orelse
            std.mem.indexOfScalarPos(u8, text, ctl.outer_start, '\n') orelse text.len;
        if (end < text.len and text[end] == ';') end += 1;
        if (end < text.len and text[end] == '\r') end += 1;
        if (end < text.len and text[end] == '\n') end += 1;
        try self.text.replaceRange(self.gpa, line_start, end - line_start, "");
    }

    /// Text with all markers removed, ready to be written to disk.
    pub fn rendered(self: *const Document, gpa: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        const text = self.text.items;
        var pos: usize = 0;
        var search_from: usize = 0;
        while (self.nextControl(search_from)) |ctl| {
            try out.appendSlice(gpa, text[pos..ctl.outer_start]);
            try out.appendSlice(gpa, text[ctl.start..ctl.end]);
            pos = ctl.outer_end;
            search_from = ctl.outer_end;
        }
        try out.appendSlice(gpa, text[pos..]);
        return out.toOwnedSlice(gpa);
    }
};

fn appendControl(buf: *std.ArrayList(u8), gpa: std.mem.Allocator, kind: ControlKind, value: []const u8) !void {
    try buf.append(gpa, open_byte);
    try buf.append(gpa, kind.byte());
    try buf.appendSlice(gpa, value);
    try buf.append(gpa, close_byte);
}

/// Columns the renderer will occupy for `text`, which ends just before a dot.
/// Markers take no space; a completed control counts as its value, while an
/// empty insertion dot counts as the single cell its glyph is drawn in.
fn visibleWidth(text: []const u8, next_kind: ControlKind) usize {
    _ = next_kind;
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == open_byte and i + 1 < text.len) {
            const close = std.mem.indexOfScalarPos(u8, text, i + 2, close_byte) orelse {
                width += 1;
                i += 1;
                continue;
            };
            // The markers themselves are invisible; the value is the code shown.
            width += close - (i + 2);
            i = close + 1;
            continue;
        }
        width += 1;
        i += 1;
    }
    return width;
}

test "removeDeclaration deletes the whole import line" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addImport("math", "utils/math.zig");
    _ = try doc.addImport("other", "other.zig");

    // Remove the math import via its module control.
    const math_module = doc.firstOfKind(.import_module).?;
    try std.testing.expectEqualStrings("utils/math.zig", doc.valueText(math_module));
    try doc.removeDeclaration(math_module);

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const other = @import(\"other.zig\");\n\n", rendered);
    try std.testing.expectEqual(@as(usize, 1), doc.countKind(.decl_binding));
}

test "a new document is one insertion dot" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    try std.testing.expectEqual(@as(usize, 1), doc.controlCount());
    try std.testing.expectEqual(ControlKind.add, doc.control(0).?.kind);

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("\n", rendered);
}

test "an import exposes binding, builtin and module dots" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addImport("std", "std");
    try std.testing.expectEqual(ControlKind.decl_binding, doc.control(0).?.kind);
    try std.testing.expectEqualStrings("std", doc.valueText(0));
    try std.testing.expectEqual(ControlKind.import_builtin, doc.control(1).?.kind);
    try std.testing.expectEqualStrings("@import", doc.valueText(1));
    try std.testing.expectEqual(ControlKind.import_module, doc.control(2).?.kind);
    try std.testing.expectEqualStrings("std", doc.valueText(2));
    // The trailing insertion dot is preserved.
    try std.testing.expectEqual(@as(usize, 1), doc.countKind(.add));

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const std = @import(\"std\");\n\n", rendered);
}

test "a function exposes modifier, name, parameter and return spans" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addFunction("pub", "main", "void");
    try std.testing.expectEqualStrings("pub ", doc.valueText(0));
    try std.testing.expectEqualStrings("main", doc.valueText(1));
    // The parameter dot sits between the parentheses, so it starts empty.
    try std.testing.expectEqual(ControlKind.param_slot, doc.control(2).?.kind);
    try std.testing.expectEqualStrings("", doc.valueText(2));
    try std.testing.expectEqualStrings("void", doc.valueText(3));
    // Three insertion dots: parameter list, body, and the trailing top-level one.
    try std.testing.expectEqual(@as(usize, 3), doc.countKind(.add) + doc.countKind(.param_slot));

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("pub fn main() void {\n    \n}\n\n", rendered);
}

test "only insertion points are drawn as dots" {
    try std.testing.expect(ControlKind.add.hasDot());
    try std.testing.expect(ControlKind.param_slot.hasDot());
    // Existing code is highlighted, never dotted.
    try std.testing.expect(!ControlKind.fn_name.hasDot());
    try std.testing.expect(!ControlKind.fn_ret.hasDot());
    try std.testing.expect(!ControlKind.decl_binding.hasDot());
    try std.testing.expect(!ControlKind.import_module.hasDot());
    try std.testing.expect(!ControlKind.call_target.hasDot());
}

test "dots inside a function differ from file-level dots" {
    // File level.
    try std.testing.expect(!ControlKind.decl_binding.inFunction());
    try std.testing.expect(!ControlKind.fn_modifier.inFunction());
    // In a function.
    try std.testing.expect(ControlKind.param_slot.inFunction());
    try std.testing.expect(ControlKind.call_target.inFunction());
    try std.testing.expect(ControlKind.call_arg.inFunction());
    try std.testing.expect(ControlKind.add.inFunction());
}

test "the target layout round-trips" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addImport("std", "std");
    _ = try doc.addFunction("pub", "main", "void");

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings(
        "const std = @import(\"std\");\npub fn main() void {\n    \n}\n\n",
        rendered,
    );
}

test "a call contributes a target dot and one dot per argument" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    try doc.seed("");
    // Write into the only dot, then call into it.
    _ = try doc.addFunction("pub", "main", "void");

    const body_dot = doc.firstOfKind(.add).?;
    try doc.addCall(body_dot, "std.debug.print", &.{ "\"hi\"", ".{}" });

    try std.testing.expectEqual(@as(usize, 2), doc.countKind(.call_arg));
    const target = doc.control(doc.firstOfKind(.call_target).?).?;
    try std.testing.expectEqualStrings("std.debug.print", doc.text.items[target.start..target.end]);

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "std.debug.print(\"hi\", .{});") != null);
}

test "changing a module resizes the text safely" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addImport("std", "std");
    try doc.setValue(2, "builtin");
    try std.testing.expectEqualStrings("builtin", doc.valueText(2));
    try doc.setValue(2, "root");
    try std.testing.expectEqualStrings("root", doc.valueText(2));

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const std = @import(\"root\");\n\n", rendered);
}

test "real Zig operators survive round-tripping" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    try doc.seed("const shifted = 1 << 3;");
    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const shifted = 1 << 3;\n\n", rendered);
}

test "positions reflect the line each dot is drawn on" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addImport("std", "std");
    // The parameter dot sits at index 4, on the function line.
    _ = try doc.addFunction("pub", "main", "void");

    // binding, builtin, module are all on the import line.
    try std.testing.expectEqual(@as(usize, 0), doc.position(0).?.line);
    try std.testing.expectEqual(@as(usize, 0), doc.position(2).?.line);
    // The modifier, name and return type are on the function line.
    try std.testing.expectEqual(@as(usize, 1), doc.position(3).?.line);
    try std.testing.expectEqual(@as(usize, 1), doc.position(5).?.line);
    // Columns increase along the line.
    try std.testing.expect(doc.position(4).?.column > doc.position(3).?.column);
    try std.testing.expect(doc.position(6).?.column > doc.position(4).?.column);
}

test "vertical movement changes line and keeps the nearest column" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addImport("std", "std");
    _ = try doc.addFunction("pub", "main", "void");

    // From the import's module dot, moving down lands on the function line.
    const module = 2;
    const next = doc.down(module).?;
    try std.testing.expectEqual(@as(usize, 1), doc.position(next).?.line);

    // Coming back up returns to the import line.
    const back = doc.up(next).?;
    try std.testing.expectEqual(@as(usize, 0), doc.position(back).?.line);
}

test "horizontal movement stays on the same line" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addImport("std", "std");

    // binding -> builtin -> module going right.
    const first = 0;
    const second = doc.horizontal(first, 1).?;
    const third = doc.horizontal(second, 1).?;
    try std.testing.expectEqual(@as(usize, 1), second);
    try std.testing.expectEqual(@as(usize, 2), third);

    // ...and back left again.
    try std.testing.expectEqual(@as(usize, 1), doc.horizontal(third, -1).?);
}

test "movement off the edge of the document yields nothing" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    // A fresh document has a single dot on line 0, so there is nothing above.
    try std.testing.expectEqual(@as(?usize, null), doc.up(0));
    try std.testing.expectEqual(@as(?usize, null), doc.horizontal(0, 1));
}

test "a constant starts inferred with an ink value dot" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "result");

    // The name, a hidden type slot, and the value slot.
    try std.testing.expectEqual(ControlKind.decl_name, doc.control(0).?.kind);
    try std.testing.expectEqualStrings("result", doc.valueText(0));
    try std.testing.expectEqual(ControlKind.decl_type_opt, doc.control(1).?.kind);
    try std.testing.expectEqualStrings("", doc.valueText(1));
    try std.testing.expectEqual(ControlKind.decl_value, doc.control(2).?.kind);

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const result = ;\n\n", rendered);
}

test "a variable shows its type slot, and comptime var is a keyword form" {
    const gpa = std.testing.allocator;

    {
        var doc = Document.init(gpa);
        defer doc.deinit();

        const at = doc.firstOfKind(.add).?;
        _ = try doc.addDeclaration(at, .variable, "counter");
        try std.testing.expectEqual(ControlKind.decl_type, doc.control(1).?.kind);

        const rendered = try doc.rendered(gpa);
        defer gpa.free(rendered);
        try std.testing.expectEqualStrings("var counter = ;\n\n", rendered);
    }

    {
        var doc = Document.init(gpa);
        defer doc.deinit();

        const at = doc.firstOfKind(.add).?;
        _ = try doc.addDeclaration(at, .comptime_var, "count");

        const rendered = try doc.rendered(gpa);
        defer gpa.free(rendered);
        try std.testing.expectEqualStrings("comptime var count = ;\n\n", rendered);
    }
}

test "setting a type renders the annotation" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "max");
    const type_index = doc.firstOfKind(.decl_type_opt).?;
    try doc.setValue(type_index, ": u32");

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const max: u32 = ;\n\n", rendered);
}

test "destructure writes both names and one value" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDestructure(at);

    const first = doc.control(0).?;
    const second = doc.control(1).?;
    try std.testing.expectEqual(ControlKind.decl_name, first.kind);
    try std.testing.expectEqual(ControlKind.decl_name, second.kind);
    try doc.setValue(0, "a");
    try doc.setValue(1, "b");

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const a, const b = ;\n\n", rendered);
}

test "define turns a value slot into a struct with a body dot" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "point");
    const value_index = doc.firstOfKind(.decl_value).?;

    _ = try doc.defineContainer(value_index, .struct_);
    try std.testing.expectEqual(@as(usize, 1), doc.countKind(.container_body));

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const point = struct {\n    \n};\n\n", rendered);
}

test "error set definition uses brace syntax without a newline body" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "parse_error");
    const value_index = doc.firstOfKind(.decl_value).?;

    _ = try doc.defineContainer(value_index, .error_set);
    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const parse_error = error{  };\n\n", rendered);
}

test "unused declarations can be discarded or made const" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .variable, "counter");
    const name = doc.firstOfKind(.decl_name).?;

    // A `var` that is never mutated is a compile error, so `const` is the fix.
    try doc.makeConst(name);
    const as_const = try doc.rendered(gpa);
    defer gpa.free(as_const);
    try std.testing.expect(std.mem.startsWith(u8, as_const, "const counter = "));

    // An unused local is silenced the idiomatic way, with `_ = name;`.
    try doc.discardDeclaration(name);
    const discarded = try doc.rendered(gpa);
    defer gpa.free(discarded);
    try std.testing.expect(std.mem.indexOf(u8, discarded, "_ = counter;") != null);
}

test "an expression leaves a green suffix dot so it can grow" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "label");
    const value_index = doc.firstOfKind(.decl_value).?;

    const suffix = try doc.setExpression(value_index, "\"go\"");
    try std.testing.expectEqual(ControlKind.suffix, doc.control(suffix).?.kind);

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const label = \"go\";\n\n", rendered);
}

test "a suffix link closes the expression" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "n");
    const value_index = doc.firstOfKind(.decl_value).?;
    const suffix = try doc.setExpression(value_index, "list");

    // `.len` closes the expression; the dot remains for further links.
    try doc.extendSuffix(suffix, ".len");

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const n = list.len;\n\n", rendered);

    // Chaining again extends the same expression.
    try doc.extendSuffix(suffix, ".ptr");
    const chained = try doc.rendered(gpa);
    defer gpa.free(chained);
    try std.testing.expectEqualStrings("const n = list.len.ptr;\n\n", chained);
}

test "an infix operator wraps the value and opens a new ink dot" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "total");
    const value_index = doc.firstOfKind(.decl_value).?;
    const suffix = try doc.setExpression(value_index, "price");

    try doc.extendInfix(suffix, "*");

    // price * <new ink dot> [suffix]
    try std.testing.expectEqual(@as(usize, 2), doc.countKind(.decl_value));
    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const total = price * ;\n\n", rendered);
}

test "the ink menu starts expressions and the suffix menu extends them" {
    // The two menus must not overlap: anything that builds on a value belongs
    // to the suffix dot only.
    for (document_options(.decl_value)) |option| {
        for (suffix_menu()) |suffix_option| {
            try std.testing.expect(!std.mem.eql(u8, option, suffix_option));
        }
    }
}

fn document_options(kind: ControlKind) []const []const u8 {
    return kind.options();
}

fn suffix_menu() []const []const u8 {
    return &suffix_options;
}

test "a call gets one dot per parameter, coloured by kind" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "n");
    const value_index = doc.firstOfKind(.decl_value).?;

    const print = call_param.findFunction(&call_param.std_functions, "std.debug.print").?;
    _ = try doc.buildCall(value_index, "std.debug.print", print.params, print.returns, false);

    // fmt and args are both ink dots.
    try std.testing.expectEqual(@as(usize, 2), doc.countKind(.decl_value));
    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const n = std.debug.print(, );\n\n", rendered);
}

test "type parameters are yellow slots, not ink" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "n");
    const value_index = doc.firstOfKind(.decl_value).?;

    const parse = call_param.findFunction(&call_param.std_functions, "std.fmt.parseInt").?;
    _ = try doc.buildCall(value_index, "std.fmt.parseInt", parse.params, parse.returns, false);

    // parseInt(T, buf, base): one type slot and two ink slots.
    try std.testing.expectEqual(@as(usize, 1), doc.countKind(.decl_type));
    try std.testing.expectEqual(@as(usize, 2), doc.countKind(.decl_value));
}

test "a call that cannot be ignored is written with a discard" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .variable, "n");
    const value_index = doc.firstOfKind(.decl_value).?;

    // A non-void result in statement position must be discarded.
    _ = try doc.buildCall(value_index, "std.time.timestamp", &.{}, .value, true);

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("var n = _ = std.time.timestamp();\n\n", rendered);
}

test "an error-union call leaves a suffix dot for the catch" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "n");
    const value_index = doc.firstOfKind(.decl_value).?;

    const parse = call_param.findFunction(&call_param.std_functions, "std.fmt.parseInt").?;
    _ = try doc.buildCall(value_index, "std.fmt.parseInt", parse.params, parse.returns, false);
    try std.testing.expectEqual(@as(usize, 1), doc.countKind(.suffix));
}

test "a void call leaves no suffix dot" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "n");
    const value_index = doc.firstOfKind(.decl_value).?;

    const print = call_param.findFunction(&call_param.std_functions, "std.debug.print").?;
    _ = try doc.buildCall(value_index, "std.debug.print", print.params, print.returns, false);

    // Nothing to extend, so no trailing dot.
    try std.testing.expectEqual(@as(usize, 0), doc.countKind(.suffix));
}

test "an argument can be filled and then chained" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    const at = doc.firstOfKind(.add).?;
    _ = try doc.addDeclaration(at, .constant, "n");
    const value_index = doc.firstOfKind(.decl_value).?;

    const print = call_param.findFunction(&call_param.std_functions, "std.debug.print").?;
    _ = try doc.buildCall(value_index, "std.debug.print", print.params, print.returns, false);

    // Fill `fmt`.
    try doc.setArgument(value_index, "\"Hi {s}\\n\"");
    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("const n = std.debug.print(\"Hi {s}\\n\", );\n\n", rendered);
}

test "planned function chain" {
    // The dot chain from the spec's walkthrough, asserted end to end.
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addFunction("pub", "main", "void");
    const body = doc.firstOfKind(.add).?;

    // Step 1: a statement dot, replaced by the call.
    const print = call_param.findFunction(&call_param.std_functions, "std.debug.print").?;
    _ = try doc.buildCall(body, "std.debug.print", print.params, print.returns, false);

    // Step 5: fill the format string.
    try doc.setArgument(body, "\"Hi {s}\\n\"");

    // Step 6: fill the tuple argument with a reference. The next dot on the
    // line is the second parameter.
    const second = body + 1;
    try std.testing.expectEqual(ControlKind.decl_value, doc.control(second).?.kind);
    try doc.setArgument(second, ".{name}");

    const rendered = try doc.rendered(gpa);
    defer gpa.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "std.debug.print(\"Hi {s}\\n\", .{name});") != null);
}

test "vertical movement skips lines that hold no dots" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    // A body dot, then a closing brace with nothing on it, then a trailing
    // top-level dot. Moving down from inside the function must cross the bare
    // `}` line rather than getting stuck.
    _ = try doc.addFunction("pub", "main", "void");

    const body = doc.firstOfKind(.add).?;
    const body_line = doc.position(body).?.line;

    const next = doc.down(body) orelse return error.StuckInsideFunction;
    try std.testing.expect(doc.position(next).?.line > body_line + 1);

    // And back up again, crossing the same gap.
    const back = doc.up(next) orelse return error.CannotReturn;
    try std.testing.expectEqual(ControlKind.add, doc.control(back).?.kind);
}

test "vertical movement picks the nearest populated line first" {
    const gpa = std.testing.allocator;
    var doc = Document.init(gpa);
    defer doc.deinit();

    _ = try doc.addImport("std", "std");
    _ = try doc.addFunction("pub", "main", "void");

    // From the import line, down should land on the function line (the next
    // line that has dots), not somewhere further away.
    const from = doc.firstOfKind(.decl_binding).?;
    const next = doc.down(from).?;
    try std.testing.expectEqual(doc.position(from).?.line + 1, doc.position(next).?.line);
}
