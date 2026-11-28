//! The menu of top-level items that can be added to a Zig program.
//!
//! This mirrors what may legally appear at the top level of a Zig file. Only the
//! top level is modelled for now; each entry will later open its own sub-menu of
//! "dots" (one per place a value may be supplied).

const std = @import("std");

pub const Section = struct {
    title: []const u8,
    blurb: []const u8,
    count: usize,
};

/// The eight top-level sections, in the order they are presented.
pub const sections = [_]Section{
    .{
        .title = "Declarations",
        .blurb = "const / var bindings, types, constants, globals",
        .count = 4,
    },
    .{
        .title = "Functions",
        .blurb = "fn, pub / export / extern, inline, callconv",
        .count = 3,
    },
    .{
        .title = "Extern / linkage",
        .blurb = "extern fn, extern var, export var, export fn",
        .count = 3,
    },
    .{
        .title = "Container fields",
        .blurb = "fields of the file-as-struct, e.g. x: i32, y: i32,",
        .count = 1,
    },
    .{
        .title = "Test declarations",
        .blurb = "test \"name\" { ... } and doctests test decl { ... }",
        .count = 2,
    },
    .{
        .title = "comptime blocks",
        .blurb = "comptime { ... } static assertions and forced analysis",
        .count = 1,
    },
    .{
        .title = "Comments",
        .blurb = "//! module docs, /// declaration docs, // ordinary",
        .count = 3,
    },
    .{
        .title = "Special root declarations",
        .blurb = "by-convention hooks the root file may define",
        .count = 1,
    },
};

/// Items within "Declarations", the section that most code lands in.
pub const declaration_items = [_][]const u8{
    "Imports",
    "Type definitions",
    "Constants",
    "Global variables",
};

/// The three built-in modules. All are viable today, so none are greyed out.
pub const builtin_imports = [_]struct {
    name: []const u8,
    blurb: []const u8,
    enabled: bool,
}{
    .{ .name = "std", .blurb = "The standard library.", .enabled = true },
    .{ .name = "builtin", .blurb = "Compiler-generated build description.", .enabled = true },
    .{ .name = "root", .blurb = "The program's root source file.", .enabled = true },
};

pub const non_builtin_import_hints = [_][]const u8{
    "Relative file paths - @import(\"utils.zig\")",
    ".zon files - @import(\"config.zon\")",
    "Named dependency modules - @import(\"raylib\")",
    "C headers - @cImport or a translate-c build step",
};

/// Items within "Functions". Only a plain function is offered for now; the
/// other shapes (entry point, helpers) come later.
pub const function_items = [_]struct {
    label: []const u8,
    detail: []const u8,
}{
    .{ .label = "function", .detail = "fn name(params) void { }" },
};

/// Statement classes offered on a body dot, in the order they are presented.
pub const statement_kinds = [_][]const u8{
    "declare",
    "assign",
    "call",
    "if",
    "loop",
    "switch",
    "return/break",
    "defer",
    "block",
    "nosuspend",
};

/// What `declare` expands to. Types are values in Zig, so struct/enum/union
/// definitions are reached from a constant's *value* dot rather than being a
/// separate declaration form.
pub const declaration_forms = [_]struct {
    label: []const u8,
    detail: []const u8,
}{
    .{ .label = "constant", .detail = "const name = value;" },
    .{ .label = "variable", .detail = "var name: type = value;" },
    .{ .label = "destructure", .detail = "const a, const b = value;" },
};

/// The file navigator's `[+]` dot menu.
pub const navigator_create = [_][]const u8{ "file", "folder" };

/// The file navigator's Y actions menu.
pub const navigator_actions = [_][]const u8{ "rename", "move" };

/// Quick fixes offered on a broken `@import` line.
pub const import_fixes = [_][]const u8{ "remove import", "point to another file" };

test "every section is presented" {
    try std.testing.expectEqual(@as(usize, 8), sections.len);
}
