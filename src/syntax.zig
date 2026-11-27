//! A small Zig lexer used only to colour code on screen.
//!
//! This deliberately does not try to be a full parser: it recognises comments,
//! strings, character literals, numbers, keywords, builtins and type-ish names,
//! and treats everything else as plain punctuation. It runs on the *visible*
//! text (control markers already stripped), so a value inside a dot is coloured
//! like the code it represents.

const std = @import("std");

pub const Class = enum {
    plain,
    keyword,
    builtin,
    string,
    number,
    comment,
    type_name,
    punctuation,
};

const keywords = std.StaticStringMap(void).initComptime(.{
    .{ "addrspace", {} },   .{ "align", {} },      .{ "allowzero", {} },
    .{ "and", {} },         .{ "anyframe", {} },   .{ "anytype", {} },
    .{ "asm", {} },         .{ "async", {} },      .{ "await", {} },
    .{ "break", {} },       .{ "callconv", {} },   .{ "catch", {} },
    .{ "comptime", {} },    .{ "const", {} },      .{ "continue", {} },
    .{ "defer", {} },       .{ "else", {} },       .{ "enum", {} },
    .{ "errdefer", {} },    .{ "error", {} },      .{ "export", {} },
    .{ "extern", {} },      .{ "fn", {} },         .{ "for", {} },
    .{ "if", {} },          .{ "inline", {} },     .{ "noalias", {} },
    .{ "noinline", {} },    .{ "nosuspend", {} },  .{ "opaque", {} },
    .{ "or", {} },          .{ "orelse", {} },     .{ "packed", {} },
    .{ "pub", {} },         .{ "resume", {} },     .{ "return", {} },
    .{ "linksection", {} }, .{ "struct", {} },     .{ "suspend", {} },
    .{ "switch", {} },      .{ "test", {} },       .{ "threadlocal", {} },
    .{ "try", {} },         .{ "union", {} },      .{ "unreachable", {} },
    .{ "usingnamespace", {} }, .{ "var", {} },     .{ "volatile", {} },
    .{ "while", {} },
    // Values that read as keywords here; colouring them the same is fine.
    .{ "true", {} },        .{ "false", {} },      .{ "null", {} },
    .{ "undefined", {} },
});

pub fn isKeyword(word: []const u8) bool {
    return keywords.get(word) != null;
}

/// Writes the class of every byte in `text` into `classes`, which must be the
/// same length. Multi-byte tokens share one class across their bytes.
pub fn classify(text: []const u8, classes: []Class) void {
    std.debug.assert(classes.len >= text.len);

    var i: usize = 0;
    while (i < text.len) {
        const ch = text[i];

        // Line comments swallow everything to the newline but not the newline.
        if (ch == '/' and i + 1 < text.len and text[i + 1] == '/') {
            const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
            fill(classes, i, end, .comment);
            i = end;
            continue;
        }

        // Strings, including multi-line `\\` form.
        if (ch == '"') {
            const end = scanString(text, i);
            fill(classes, i, end, .string);
            i = end;
            continue;
        }
        if (ch == '\\' and i + 1 < text.len and text[i + 1] == '\\') {
            const end = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
            fill(classes, i, end, .string);
            i = end;
            continue;
        }

        // Character literals: 'a', '\n'.
        if (ch == '\'') {
            const end = scanChar(text, i);
            fill(classes, i, end, .number);
            i = end;
            continue;
        }

        // Builtins: @import, @intCast, ...
        if (ch == '@') {
            var j = i + 1;
            while (j < text.len and isIdentChar(text[j])) j += 1;
            fill(classes, i, j, .builtin);
            i = j;
            continue;
        }

        if (isDigit(ch)) {
            var j = i;
            while (j < text.len and (isIdentChar(text[j]) or text[j] == '.')) j += 1;
            fill(classes, i, j, .number);
            i = j;
            continue;
        }

        if (isIdentStart(ch)) {
            var j = i;
            while (j < text.len and isIdentChar(text[j])) j += 1;
            const word = text[i..j];
            const class: Class = if (isKeyword(word))
                .keyword
            else if (std.ascii.isUpper(word[0]))
                .type_name
            else
                .plain;
            fill(classes, i, j, class);
            i = j;
            continue;
        }

        if (isPunctuation(ch)) {
            fill(classes, i, i + 1, .punctuation);
        } else {
            fill(classes, i, i + 1, .plain);
        }
        i += 1;
    }
}

fn fill(classes: []Class, start: usize, end: usize, class: Class) void {
    const stop = @min(end, classes.len);
    var i = start;
    while (i < stop) : (i += 1) classes[i] = class;
}

fn scanString(text: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (text[i] == '"') return i + 1;
        if (text[i] == '\n') return i; // unterminated: stop at the line end
    }
    return text.len;
}

fn scanChar(text: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            continue;
        }
        if (text[i] == '\'') return i + 1;
        if (text[i] == '\n') return i;
    }
    return text.len;
}

fn isDigit(ch: u8) bool {
    return ch >= '0' and ch <= '9';
}

fn isIdentStart(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or ch == '_';
}

fn isIdentChar(ch: u8) bool {
    return isIdentStart(ch) or isDigit(ch);
}

fn isPunctuation(ch: u8) bool {
    return switch (ch) {
        '(', ')', '[', ']', '{', '}', ',', ';', ':', '.', '=', '+', '-', '*', '/', '%', '!', '<', '>', '&', '|', '^', '~', '?', '\\' => true,
        else => false,
    };
}

test "keywords and builtins are recognised" {
    const text = "const x = @import(\"std\");";
    var classes: [text.len]Class = undefined;
    classify(text, &classes);

    try std.testing.expectEqual(Class.keyword, classes[0]); // "const"
    try std.testing.expectEqual(Class.builtin, classes[10]); // "@import"
    try std.testing.expectEqual(Class.string, classes[19]); // the quote
}

test "comments run to the end of the line only" {
    const text = "// note\nconst a = 1;";
    var classes: [text.len]Class = undefined;
    classify(text, &classes);

    try std.testing.expectEqual(Class.comment, classes[0]);
    try std.testing.expectEqual(Class.comment, classes[6]);
    // The newline is not part of the comment.
    try std.testing.expect(classes[7] != .comment);
    try std.testing.expectEqual(Class.keyword, classes[8]);
}

test "numbers and char literals" {
    const text = "var n: u32 = 42; const c = 'a';";
    var classes: [text.len]Class = undefined;
    classify(text, &classes);

    const at_42 = std.mem.indexOf(u8, text, "42").?;
    try std.testing.expectEqual(Class.number, classes[at_42]);

    const at_char = std.mem.indexOf(u8, text, "'a'").?;
    try std.testing.expectEqual(Class.number, classes[at_char]);
}

test "capitalised names read as types" {
    const text = "const Point = struct {};";
    var classes: [text.len]Class = undefined;
    classify(text, &classes);

    const at_point = std.mem.indexOf(u8, text, "Point").?;
    try std.testing.expectEqual(Class.type_name, classes[at_point]);
}

test "a string does not swallow the rest of the file" {
    const text = "print(\"hi\") ;\nconst x = 1;";
    var classes: [text.len]Class = undefined;
    classify(text, &classes);

    const at_const = std.mem.indexOf(u8, text, "const").?;
    try std.testing.expectEqual(Class.keyword, classes[at_const]);
}
