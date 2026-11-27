//! Name validation for the navigator's inline name field.
//!
//! Every rule the file navigator applies while a name is being typed lives
//! here as a pure function, so the UI and the tests read the same logic.
//! Errors block confirmation; the one warning does not.

const std = @import("std");
const paths = @import("paths.zig");

/// Why a name is rejected, or the single non-blocking warning.
pub const Issue = enum {
    empty,
    forbidden_char,
    trailing_space,
    trailing_period,
    reserved_name,
    /// An existing entry in the same folder already has this name (compared
    /// ignoring case).
    exists,
    /// The stem of a `.zig` file is not a valid Zig identifier; bindings will
    /// need `@"..."`. A warning, never an error.
    non_identifier_stem,

    pub fn isError(self: Issue) bool {
        return self != .non_identifier_stem;
    }

    pub fn message(self: Issue) []const u8 {
        return switch (self) {
            .empty => "Name can't be empty.",
            .forbidden_char => "Name can't contain / \\ : * ? \" < > |",
            .trailing_space => "Name can't end with a space.",
            .trailing_period => "Name can't end with a period.",
            .reserved_name => "Name is reserved on Windows.",
            .exists => "An item with this name already exists here.",
            .non_identifier_stem => "Bindings for this file will need @\"...\".",
        };
    }
};

const forbidden_chars = "/\\:*?\"<>|";

/// The Windows reserved device names, checked with or without an extension
/// and in any case.
const reserved_names = [_][]const u8{
    "con", "prn", "aux", "nul",
    "com1", "com2", "com3", "com4", "com5", "com6", "com7", "com8", "com9",
    "lpt1", "lpt2", "lpt3", "lpt4", "lpt5", "lpt6", "lpt7", "lpt8", "lpt9",
};

pub fn isReservedName(name: []const u8) bool {
    // The reservation applies to the stem: `con`, `con.zig`, `CON.TXT` all hit.
    const stem = paths.stem(name);
    for (reserved_names) |reserved| {
        if (std.ascii.eqlIgnoreCase(stem, reserved)) return true;
    }
    return false;
}

/// True when `name` is a plain Zig identifier (letters, digits, underscore,
/// not starting with a digit).
pub fn isZigIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_') return false;
    }
    return true;
}

/// Validates a name typed into the field.
///
/// `siblings` are the existing entry names in the destination folder, and
/// `self_name` is the entry's current name when renaming (null when creating).
/// A case-only rename of the entry itself (`math.zig` -> `Math.zig`) is legal
/// even though it "collides" with itself; every other case-insensitive match
/// is an error, so behaviour matches macOS and Windows.
///
/// Returns the blocking error first, else the warning, else null.
pub fn validate(
    name: []const u8,
    siblings: []const []const u8,
    self_name: ?[]const u8,
) ?Issue {
    if (name.len == 0) return .empty;

    for (name) |ch| {
        if (std.mem.indexOfScalar(u8, forbidden_chars, ch) != null) return .forbidden_char;
    }
    if (name[name.len - 1] == ' ') return .trailing_space;
    if (name[name.len - 1] == '.') return .trailing_period;
    if (isReservedName(name)) return .reserved_name;

    for (siblings) |sibling| {
        // The entry being renamed never collides with itself; comparing by
        // exact name identifies it, so a case-only rename stays legal.
        if (self_name) |own| {
            if (std.mem.eql(u8, sibling, own)) continue;
        }
        if (std.ascii.eqlIgnoreCase(name, sibling)) return .exists;
    }

    // Warning only: a .zig file whose stem isn't a valid identifier.
    if (std.ascii.eqlIgnoreCase(paths.extension(name), ".zig")) {
        if (!isZigIdentifier(paths.stem(name))) return .non_identifier_stem;
    }
    return null;
}

/// The distinct error kinds, separated from the warning, for callers that
/// want "can I confirm?" in one call.
pub fn validateError(
    name: []const u8,
    siblings: []const []const u8,
    self_name: ?[]const u8,
) ?Issue {
    const issue = validate(name, siblings, self_name);
    if (issue) |i| {
        if (i.isError()) return i;
    }
    return null;
}

test "empty names are rejected" {
    try std.testing.expectEqual(Issue.empty, validate("", &.{}, null).?);
}

test "forbidden characters are rejected" {
    for (forbidden_chars) |ch| {
        var name = [_]u8{ 'a', ch, 'b' };
        try std.testing.expectEqual(Issue.forbidden_char, validate(&name, &.{}, null).?);
    }
}

test "trailing space and period are rejected" {
    try std.testing.expectEqual(Issue.trailing_space, validate("math ", &.{}, null).?);
    try std.testing.expectEqual(Issue.trailing_period, validate("math.", &.{}, null).?);
    // A period in the middle is fine.
    try std.testing.expect(validate("math.zig", &.{}, null) == null);
}

test "reserved names are rejected with and without extensions, any case" {
    try std.testing.expectEqual(Issue.reserved_name, validate("con", &.{}, null).?);
    try std.testing.expectEqual(Issue.reserved_name, validate("CON.zig", &.{}, null).?);
    try std.testing.expectEqual(Issue.reserved_name, validate("Nul.txt", &.{}, null).?);
    try std.testing.expectEqual(Issue.reserved_name, validate("lpt9", &.{}, null).?);
    try std.testing.expectEqual(Issue.reserved_name, validate("Com1", &.{}, null).?);
    // Not reserved: a name that merely contains one.
    try std.testing.expect(validate("console.zig", &.{}, null) == null);
    try std.testing.expect(validate("connect", &.{}, null) == null);
}

test "case-insensitive collisions are rejected" {
    const siblings = [_][]const u8{ "Math.zig", "utils" };
    try std.testing.expect(validate("math.zig", &siblings, null) != null);
    try std.testing.expect(validate("MATH.ZIG", &siblings, null) != null);
    try std.testing.expect(validate("UTILS", &siblings, null) != null);
    try std.testing.expect(validate("other.zig", &siblings, null) == null);
}

test "a case-only rename of the entry itself is allowed" {
    const siblings = [_][]const u8{ "math.zig", "other.zig" };
    // Renaming math.zig -> Math.zig: the only collision is with itself.
    try std.testing.expect(validate("Math.zig", &siblings, "math.zig") == null);
    // But renaming other.zig -> Math.zig still collides with math.zig.
    try std.testing.expect(validate("Math.zig", &siblings, "other.zig") != null);
}

test "a non-identifier .zig stem is a warning, not an error" {
    const issue = validate("my-file.zig", &.{}, null).?;
    try std.testing.expectEqual(Issue.non_identifier_stem, issue);
    try std.testing.expect(!issue.isError());
    try std.testing.expectEqualStrings(
        "Bindings for this file will need @\"...\".",
        issue.message(),
    );
    // validateError reports no blocker for a warning-only name.
    try std.testing.expect(validateError("my-file.zig", &.{}, null) == null);
}

test "valid names pass cleanly" {
    try std.testing.expect(validate("math.zig", &.{}, null) == null);
    try std.testing.expect(validate("utils", &.{}, null) == null);
    try std.testing.expect(validate("build.zig.zon", &.{}, null) == null);
    try std.testing.expect(validate("_private.zig", &.{}, null) == null);
    // A leading digit is not a valid identifier stem -> warning only.
    try std.testing.expectEqual(Issue.non_identifier_stem, validate("2fast.zig", &.{}, null).?);
}

test "isZigIdentifier recognises plain identifiers" {
    try std.testing.expect(isZigIdentifier("math"));
    try std.testing.expect(isZigIdentifier("_x9"));
    try std.testing.expect(!isZigIdentifier("my-file"));
    try std.testing.expect(!isZigIdentifier("9x"));
    try std.testing.expect(!isZigIdentifier(""));
}
