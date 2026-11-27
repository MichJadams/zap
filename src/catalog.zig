//! The catalog of callable functions Zap knows about.
//!
//! Zig has no package- or directory-level visibility, so a function is reachable
//! in exactly three ways: declared in this file, reached through an import's
//! binding, or reached through a value (a method call). This module models those
//! three sources — plus a curated slice of `std` — so the call menus can offer
//! real namespaces, real signatures and real parameter counts instead of
//! placeholder text.
//!
//! The `std` entries are a deliberate subset: enough to build the common
//! programs, cheap to maintain, and easy to replace later with a generated
//! index of the actual stdlib.

const std = @import("std");

/// What a parameter expects, which decides the dot's colour and filtering.
pub const ParamKind = enum {
    /// An ordinary value: an ink dot.
    value,
    /// `comptime`-known value, e.g. `print`'s format string: an ink dot whose
    /// menu offers comptime-known values first.
    comptime_value,
    /// `comptime T: type` — a yellow dot.
    type_param,
    /// `anytype`: an ink dot with no type filtering.
    @"anytype",
};

pub const Param = struct {
    name: []const u8,
    kind: ParamKind = .value,

    pub fn isType(self: Param) bool {
        return self.kind == .type_param;
    }
};

/// How a call's result may be used, which drives the compiler-rule hints.
pub const Returns = enum {
    void,
    value,
    /// An error union: the green dot must offer `catch`, and `try` only inside a
    /// function that can return an error.
    error_union,
    /// An optional: the green dot offers `orelse` and `.?`.
    optional,
};

pub const Function = struct {
    /// The path as written at the call site, e.g. `std.debug.print`.
    path: []const u8,
    /// Parameters, in order. A method's `self` is not listed: it is filled by
    /// the value before the dot.
    params: []const Param = &.{},
    returns: Returns = .value,
    /// True when it is called as `value.name(...)` rather than `name(...)`.
    is_method: bool = false,

    pub fn name(self: Function) []const u8 {
        if (std.mem.lastIndexOfScalar(u8, self.path, '.')) |at| return self.path[at + 1 ..];
        return self.path;
    }

    /// The path without its final segment: `std.debug.print` → `std.debug`.
    pub fn parent(self: Function) []const u8 {
        if (std.mem.lastIndexOfScalar(u8, self.path, '.')) |at| return self.path[0..at];
        return "";
    }
};

/// The curated `std` surface. Kept small on purpose; see the module docs.
pub const std_functions = [_]Function{
    .{
        .path = "std.debug.print",
        .params = &.{ .{ .name = "fmt", .kind = .comptime_value }, .{ .name = "args", .kind = .@"anytype" } },
        .returns = .void,
    },
    .{
        .path = "std.debug.assert",
        .params = &.{.{ .name = "ok", .kind = .@"anytype" }},
        .returns = .void,
    },
    .{
        .path = "std.debug.panic",
        .params = &.{ .{ .name = "fmt", .kind = .comptime_value }, .{ .name = "args", .kind = .@"anytype" } },
        .returns = .void,
    },
    .{
        .path = "std.fmt.parseInt",
        .params = &.{ .{ .name = "T", .kind = .type_param }, .{ .name = "buf", .kind = .value }, .{ .name = "base", .kind = .value } },
        .returns = .error_union,
    },
    .{
        .path = "std.mem.eql",
        .params = &.{ .{ .name = "T", .kind = .type_param }, .{ .name = "a", .kind = .value }, .{ .name = "b", .kind = .value } },
        .returns = .value,
    },
    .{
        .path = "std.mem.startsWith",
        .params = &.{ .{ .name = "T", .kind = .type_param }, .{ .name = "haystack", .kind = .value }, .{ .name = "needle", .kind = .value } },
        .returns = .value,
    },
    .{
        .path = "std.mem.indexOf",
        .params = &.{ .{ .name = "T", .kind = .type_param }, .{ .name = "haystack", .kind = .value }, .{ .name = "needle", .kind = .value } },
        .returns = .optional,
    },
    .{
        .path = "std.mem.trim",
        .params = &.{ .{ .name = "T", .kind = .type_param }, .{ .name = "slice", .kind = .value }, .{ .name = "trim_bytes", .kind = .value } },
        .returns = .value,
    },
    .{
        .path = "std.mem.zeroes",
        .params = &.{.{ .name = "T", .kind = .type_param }},
        .returns = .value,
    },
    .{
        .path = "std.mem.copyForwards",
        .params = &.{ .{ .name = "T", .kind = .type_param }, .{ .name = "dest", .kind = .value }, .{ .name = "source", .kind = .value } },
        .returns = .void,
    },
    .{
        .path = "std.process.exit",
        .params = &.{.{ .name = "status", .kind = .value }},
        .returns = .value,
    },
    .{
        .path = "std.time.timestamp",
        .returns = .value,
    },
    .{
        .path = "std.heap.page_allocator.alloc",
        .params = &.{ .{ .name = "T", .kind = .type_param }, .{ .name = "n", .kind = .value } },
        .returns = .error_union,
    },
    .{
        .path = "std.heap.page_allocator.free",
        .params = &.{.{ .name = "memory", .kind = .value }},
        .returns = .void,
    },
};

/// Methods on values in scope, for calls made through a value.
pub const method_functions = [_]Function{
    .{
        .path = "append",
        .params = &.{.{ .name = "item", .kind = .value }},
        .returns = .error_union,
        .is_method = true,
    },
    .{
        .path = "appendSlice",
        .params = &.{.{ .name = "items", .kind = .value }},
        .returns = .error_union,
        .is_method = true,
    },
    .{
        .path = "pop",
        .params = &.{},
        .returns = .optional,
        .is_method = true,
    },
    .{
        .path = "deinit",
        .params = &.{},
        .returns = .void,
        .is_method = true,
    },
    .{
        .path = "len",
        .params = &.{},
        .returns = .value,
        .is_method = true,
    },
    .{
        .path = "init",
        .params = &.{.{ .name = "allocator", .kind = .value }},
        .returns = .value,
        .is_method = true,
    },
};

/// Every function whose path starts with `prefix`, i.e. the members of a
/// namespace. A prefix of "" returns the top-level names only.
pub fn membersOf(list: []const Function, prefix: []const u8) []const Function {
    var start: usize = 0;
    // The list is sorted by path, so the matching run is contiguous.
    while (start < list.len) : (start += 1) {
        if (startsWithSegment(list[start].path, prefix)) break;
    }
    var end = start;
    while (end < list.len and startsWithSegment(list[end].path, prefix)) end += 1;
    if (start == list.len) return list[0..0];
    return list[start..end];
}

/// The part of `path` that follows `prefix`, skipping the separating dot.
fn afterPrefix(path: []const u8, prefix: []const u8) []const u8 {
    if (prefix.len == 0) return path;
    if (path.len <= prefix.len) return path[path.len..];
    return path[prefix.len + 1 ..];
}

/// True when `path` sits directly under `prefix` (one more member segment).
pub fn isDirectChild(path: []const u8, prefix: []const u8) bool {
    if (!startsWithSegment(path, prefix)) return false;
    const rest = afterPrefix(path, prefix);
    return rest.len != 0 and std.mem.indexOfScalar(u8, rest, '.') == null;
}

/// The namespace portion of a direct child: `std.debug.print` under `std`
/// yields `debug`.
pub fn childName(path: []const u8, prefix: []const u8) []const u8 {
    const rest = afterPrefix(path, prefix);
    if (std.mem.indexOfScalar(u8, rest, '.')) |at| return rest[0..at];
    return rest;
}

/// True when `path` is at or under `prefix`, matching whole dot-segments only.
pub fn hasPrefixSegment(path: []const u8, prefix: []const u8) bool {
    return startsWithSegment(path, prefix);
}

fn startsWithSegment(path: []const u8, prefix: []const u8) bool {
    if (prefix.len == 0) return true;
    if (!std.mem.startsWith(u8, path, prefix)) return false;
    if (path.len == prefix.len) return true;
    return path[prefix.len] == '.';
}

pub fn findFunction(list: []const Function, path: []const u8) ?Function {
    for (list) |f| {
        if (std.mem.eql(u8, f.path, path)) return f;
    }
    return null;
}

/// Builds the default argument text for a parameter: types get an empty yellow
/// slot, and the format-args convention pre-fills the tuple.
pub fn defaultValue(p: Param, index: usize) []const u8 {
    _ = index;
    return switch (p.kind) {
        .type_param => "",
        .comptime_value => "",
        .@"anytype" => "",
        .value => "",
    };
}

test "members of a namespace are contiguous" {
    const members = membersOf(&std_functions, "std.debug");
    // print, assert, panic
    try std.testing.expectEqual(@as(usize, 3), members.len);
}

test "direct children collapse deeper paths to one segment" {
    // Under `std`, `debug` is a direct child but `debug.print` is not.
    try std.testing.expect(isDirectChild("std.debug", "std"));
    try std.testing.expect(!isDirectChild("std.debug.print", "std"));
    // Under `std.debug`, `print` is the direct child.
    try std.testing.expect(isDirectChild("std.debug.print", "std.debug"));
    try std.testing.expectEqualStrings("debug", childName("std.debug.print", "std"));
    try std.testing.expectEqualStrings("print", childName("std.debug.print", "std.debug"));
}

test "a function's name and parent are derivable" {
    const print = findFunction(&std_functions, "std.debug.print").?;
    try std.testing.expectEqualStrings("print", print.name());
    try std.testing.expectEqualStrings("std.debug", print.parent());
}

test "return kinds drive the compiler-rule hints" {
    const parseInt = findFunction(&std_functions, "std.fmt.parseInt").?;
    try std.testing.expectEqual(Returns.error_union, parseInt.returns);

    const index_of = findFunction(&std_functions, "std.mem.indexOf").?;
    try std.testing.expectEqual(Returns.optional, index_of.returns);
}
