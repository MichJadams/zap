//! The navigator's name-field interface.
//!
//! `TextEntry` is a vtable: start, insert, backspace, confirm, cancel, plus
//! the live validation result. Today the only implementation is the physical
//! keyboard (`Keyboard`, fed from SDL text events in main.zig); an on-screen
//! radial keyboard can replace it later without the navigator changing.
//!
//! Confirm is gated by a validation callback supplied by the caller (the
//! navigator passes the name rules plus the sibling list), so an invalid name
//! can never be confirmed.

const std = @import("std");
const name_rules = @import("name_rules.zig");

/// Asks whether `text` is acceptable. Returns a blocking error, the
/// non-blocking warning, or null.
pub const Validator = struct {
    func: *const fn (data: ?*anyopaque, text: []const u8) ?name_rules.Issue,
    data: ?*anyopaque = null,

    pub fn run(self: Validator, text: []const u8) ?name_rules.Issue {
        return self.func(self.data, text);
    }
};

pub const TextEntry = struct {
    ptr: *anyopaque,
    vt: *const VTable,

    pub const VTable = struct {
        start: *const fn (ptr: *anyopaque, initial: []const u8, sel_start: usize, sel_end: usize, validator: Validator) void,
        insert: *const fn (ptr: *anyopaque, chars: []const u8) void,
        backspace: *const fn (ptr: *anyopaque) void,
        /// Validates and, when valid (or warning-only), returns the text and
        /// marks the session confirmed. Returns null when invalid.
        confirm: *const fn (ptr: *anyopaque) ?[]const u8,
        cancel: *const fn (ptr: *anyopaque) void,
        text: *const fn (ptr: *anyopaque) []const u8,
        /// Selection start (caret when sel_start == sel_end).
        caret: *const fn (ptr: *anyopaque) usize,
        sel_end: *const fn (ptr: *anyopaque) usize,
        issue: *const fn (ptr: *anyopaque) ?name_rules.Issue,
        active: *const fn (ptr: *anyopaque) bool,
        confirmed: *const fn (ptr: *anyopaque) bool,
        cancelled: *const fn (ptr: *anyopaque) bool,
    };

    pub fn start(self: TextEntry, initial: []const u8, sel_start: usize, sel_end: usize, validator: Validator) void {
        self.vt.start(self.ptr, initial, sel_start, sel_end, validator);
    }
    pub fn insert(self: TextEntry, chars: []const u8) void {
        self.vt.insert(self.ptr, chars);
    }
    pub fn backspace(self: TextEntry) void {
        self.vt.backspace(self.ptr);
    }
    pub fn confirm(self: TextEntry) ?[]const u8 {
        return self.vt.confirm(self.ptr);
    }
    pub fn cancel(self: TextEntry) void {
        self.vt.cancel(self.ptr);
    }
    pub fn text(self: TextEntry) []const u8 {
        return self.vt.text(self.ptr);
    }
    pub fn caret(self: TextEntry) usize {
        return self.vt.caret(self.ptr);
    }
    pub fn selectionEnd(self: TextEntry) usize {
        return self.vt.sel_end(self.ptr);
    }
    pub fn issue(self: TextEntry) ?name_rules.Issue {
        return self.vt.issue(self.ptr);
    }
    pub fn isActive(self: TextEntry) bool {
        return self.vt.active(self.ptr);
    }
    pub fn isConfirmed(self: TextEntry) bool {
        return self.vt.confirmed(self.ptr);
    }
    pub fn isCancelled(self: TextEntry) bool {
        return self.vt.cancelled(self.ptr);
    }
};

/// The physical-keyboard implementation: a fixed buffer with a caret and an
/// optional initial selection (the rename field pre-selects the stem, so
/// typing replaces it).
pub const Keyboard = struct {
    buf: [192]u8 = undefined,
    len: usize = 0,
    caret_pos: usize = 0,
    sel_end_pos: usize = 0,
    validator: Validator = .{ .func = defaultValidate },
    current_issue: ?name_rules.Issue = null,
    is_active: bool = false,
    is_confirmed: bool = false,
    is_cancelled: bool = false,

    fn defaultValidate(_: ?*anyopaque, _: []const u8) ?name_rules.Issue {
        return null;
    }

    pub fn textEntry(self: *Keyboard) TextEntry {
        return .{ .ptr = self, .vt = &keyboard_vtable };
    }

    fn deleteSelection(self: *Keyboard) void {
        if (self.sel_end_pos == self.caret_pos) return;
        const lo = @min(self.caret_pos, self.sel_end_pos);
        const hi = @max(self.caret_pos, self.sel_end_pos);
        std.mem.copyForwards(u8, self.buf[lo..self.len - (hi - lo)], self.buf[hi..self.len]);
        self.len -= hi - lo;
        self.caret_pos = lo;
        self.sel_end_pos = lo;
    }

    fn revalidate(self: *Keyboard) void {
        self.current_issue = self.validator.run(self.buf[0..self.len]);
    }
};

fn kbStart(ptr: *anyopaque, initial: []const u8, sel_start: usize, sel_end: usize, validator: Validator) void {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    kb.len = @min(initial.len, kb.buf.len);
    @memcpy(kb.buf[0..kb.len], initial[0..kb.len]);
    kb.caret_pos = @min(sel_start, kb.len);
    kb.sel_end_pos = @min(@max(sel_end, kb.caret_pos), kb.len);
    kb.validator = validator;
    kb.is_active = true;
    kb.is_confirmed = false;
    kb.is_cancelled = false;
    kb.revalidate();
}

fn kbInsert(ptr: *anyopaque, chars: []const u8) void {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    if (!kb.is_active or kb.is_confirmed) return;
    kb.deleteSelection();
    for (chars) |ch| {
        if (ch < 0x20 or ch == 0x7f) continue; // control bytes are not name text
        if (kb.len >= kb.buf.len) break;
        std.mem.copyBackwards(u8, kb.buf[kb.caret_pos + 1 .. kb.len + 1], kb.buf[kb.caret_pos..kb.len]);
        kb.buf[kb.caret_pos] = ch;
        kb.len += 1;
        kb.caret_pos += 1;
    }
    kb.sel_end_pos = kb.caret_pos;
    kb.revalidate();
}

fn kbBackspace(ptr: *anyopaque) void {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    if (!kb.is_active or kb.is_confirmed) return;
    if (kb.sel_end_pos != kb.caret_pos) {
        kb.deleteSelection();
    } else if (kb.caret_pos > 0) {
        std.mem.copyForwards(u8, kb.buf[kb.caret_pos - 1 .. kb.len - 1], kb.buf[kb.caret_pos..kb.len]);
        kb.len -= 1;
        kb.caret_pos -= 1;
    }
    kb.sel_end_pos = kb.caret_pos;
    kb.revalidate();
}

fn kbConfirm(ptr: *anyopaque) ?[]const u8 {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    if (!kb.is_active) return null;
    kb.revalidate();
    if (kb.current_issue) |issue| {
        if (issue.isError()) return null; // confirm is disabled while invalid
    }
    kb.is_confirmed = true;
    kb.is_active = false;
    return kb.buf[0..kb.len];
}

fn kbCancel(ptr: *anyopaque) void {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    kb.is_cancelled = true;
    kb.is_active = false;
}

fn kbText(ptr: *anyopaque) []const u8 {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    return kb.buf[0..kb.len];
}

fn kbCaret(ptr: *anyopaque) usize {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    return kb.caret_pos;
}

fn kbSelEnd(ptr: *anyopaque) usize {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    return kb.sel_end_pos;
}

fn kbIssue(ptr: *anyopaque) ?name_rules.Issue {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    return kb.current_issue;
}

fn kbActive(ptr: *anyopaque) bool {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    return kb.is_active;
}

fn kbConfirmed(ptr: *anyopaque) bool {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    return kb.is_confirmed;
}

fn kbCancelled(ptr: *anyopaque) bool {
    const kb: *Keyboard = @ptrCast(@alignCast(ptr));
    return kb.is_cancelled;
}

const keyboard_vtable = TextEntry.VTable{
    .start = kbStart,
    .insert = kbInsert,
    .backspace = kbBackspace,
    .confirm = kbConfirm,
    .cancel = kbCancel,
    .text = kbText,
    .caret = kbCaret,
    .sel_end = kbSelEnd,
    .issue = kbIssue,
    .active = kbActive,
    .confirmed = kbConfirmed,
    .cancelled = kbCancelled,
};

// ---- tests ------------------------------------------------------------------

fn rejectAbc(_: ?*anyopaque, text: []const u8) ?name_rules.Issue {
    if (std.mem.indexOf(u8, text, "abc") != null) return .reserved_name;
    return null;
}

test "start with a selection: typing replaces the selected stem" {
    var kb = Keyboard{};
    const entry = kb.textEntry();
    entry.start("math.zig", 0, 4, .{ .func = defaultNoIssue });
    try std.testing.expectEqualStrings("math.zig", entry.text());
    try std.testing.expectEqual(@as(usize, 0), entry.caret());
    try std.testing.expectEqual(@as(usize, 4), entry.selectionEnd());

    entry.insert("vector");
    try std.testing.expectEqualStrings("vector.zig", entry.text());

    const confirmed = entry.confirm().?;
    try std.testing.expectEqualStrings("vector.zig", confirmed);
    try std.testing.expect(entry.isConfirmed());
    try std.testing.expect(!entry.isActive());
}

fn defaultNoIssue(_: ?*anyopaque, _: []const u8) ?name_rules.Issue {
    return null;
}

test "backspace deletes the selection, then characters" {
    var kb = Keyboard{};
    const entry = kb.textEntry();
    entry.start("math.zig", 0, 4, .{ .func = defaultNoIssue });
    entry.backspace(); // deletes the selection "math"
    try std.testing.expectEqualStrings(".zig", entry.text());
    entry.backspace(); // nothing before the caret: no-op
    try std.testing.expectEqualStrings(".zig", entry.text());
    try std.testing.expectEqual(@as(usize, 0), entry.caret());

    // With the caret at the end, backspace removes characters.
    entry.start("zig", 3, 3, .{ .func = defaultNoIssue });
    entry.backspace();
    try std.testing.expectEqualStrings("zi", entry.text());
    try std.testing.expectEqual(@as(usize, 2), entry.caret());
}

test "confirm is blocked while validation reports an error" {
    var kb = Keyboard{};
    const entry = kb.textEntry();
    entry.start("", 0, 0, .{ .func = rejectAbc });
    entry.insert("xabcx");
    try std.testing.expectEqual(name_rules.Issue.reserved_name, entry.issue().?);
    try std.testing.expect(entry.confirm() == null); // blocked
    try std.testing.expect(entry.isActive()); // still editing

    entry.backspace();
    entry.backspace();
    try std.testing.expectEqualStrings("xab", entry.text());
    try std.testing.expect(entry.issue() == null);
    try std.testing.expectEqualStrings("xab", entry.confirm().?);
}

test "a warning-only issue still confirms" {
    var kb = Keyboard{};
    const entry = kb.textEntry();
    entry.start("", 0, 0, .{ .func = struct {
        fn f(_: ?*anyopaque, text: []const u8) ?name_rules.Issue {
            return name_rules.validate(text, &.{}, null);
        }
    }.f });
    entry.insert("my-file.zig");
    try std.testing.expectEqual(name_rules.Issue.non_identifier_stem, entry.issue().?);
    try std.testing.expectEqualStrings("my-file.zig", entry.confirm().?);
}

test "cancel ends the session without confirming" {
    var kb = Keyboard{};
    const entry = kb.textEntry();
    entry.start("name", 0, 0, .{ .func = defaultNoIssue });
    entry.cancel();
    try std.testing.expect(entry.isCancelled());
    try std.testing.expect(!entry.isActive());
    try std.testing.expect(entry.confirm() == null); // inactive
}

test "inserting at the caret shifts the tail" {
    var kb = Keyboard{};
    const entry = kb.textEntry();
    entry.start("ac", 1, 1, .{ .func = defaultNoIssue });
    entry.insert("b");
    try std.testing.expectEqualStrings("abc", entry.text());
    try std.testing.expectEqual(@as(usize, 2), entry.caret());
}
