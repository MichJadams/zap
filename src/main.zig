//! Zap — a controller-first IDE for the Zig programming language.
//!
//! This module owns the application shell: window, renderer, gamepad input, and
//! the screen state machine (welcome -> editor -> menus -> import value editor).

const std = @import("std");
const c = @import("sdl");

const names = @import("names.zig");
const projects = @import("projects.zig");
const menus = @import("menus.zig");
const document = @import("document.zig");
const syntax = @import("syntax.zig");
const catalog = @import("catalog.zig");
const font_mod = @import("font.zig");

pub const std_options: std.Options = .{ .log_level = .warn };

const window_w: c_int = 900;
const window_h: c_int = 700;

const Screen = enum { welcome, editor };
const MenuLevel = enum {
    none,
    sections,
    import_kind,
    import_builtin,
    function_kind,
    /// The statement classes offered on a body dot.
    edit_value,
    /// constant / variable / destructure, after choosing `declare`.
    declare_form,
    /// struct / enum / union / error set, after choosing `define ▸`.
    define_kind,
    /// Browsing the function tree for a call: namespaces, then functions.
    call_browse,
    typing,
};

const welcome_items = [_][]const u8{ "Create a new project", "Exit" };

// Dark blue on a white-gray page: a light theme that still reads as code.
const bg = [4]u8{ 244, 245, 247, 255 }; // white-gray page
const panel = [4]u8{ 231, 234, 239, 255 }; // slightly cooler panel
const ink = [4]u8{ 26, 46, 90, 255 }; // dark blue
const muted = [4]u8{ 108, 122, 148, 255 }; // desaturated blue-gray
const accent = [4]u8{ 30, 74, 145, 255 }; // stronger dark blue for emphasis
const code_plain = [4]u8{ 26, 46, 90, 255 };

/// Focus is drawn as a ring around a dot; the dot itself never changes shape,
/// size, or colour.
const dot_ring = [4]u8{ 26, 46, 90, 255 };

/// Dot colours. Shape and size are always identical; only the colour carries
/// meaning:
///   green  — a file-level insertion point
///   blue   — a statement insertion point inside a function body
///   orange — a name slot (identifier text entry)
///   yellow — a type slot, which also accepts "infer"
///   ink    — a value slot (an expression)
const dot_green = [4]u8{ 0, 158, 115, 255 };
const dot_blue = [4]u8{ 0, 114, 178, 255 };
const dot_orange = [4]u8{ 230, 159, 0, 255 };
const dot_yellow = [4]u8{ 240, 228, 66, 255 };
const dot_ink = [4]u8{ 26, 46, 90, 255 };
/// The suffix dot that extends a finished expression.
const dot_suffix = [4]u8{ 0, 158, 115, 255 };

/// A span that is highlighted rather than dotted (a function's name and its
/// return type) gets a blue box.
const span_highlight_bg = [4]u8{ 205, 224, 245, 255 };
const span_highlight_border = [4]u8{ 0, 114, 178, 255 };

/// Syntax colours, tuned to sit on the white-gray page.
const keyword_color = [4]u8{ 0, 92, 160, 255 };
const builtin_color = [4]u8{ 122, 66, 158, 255 };
const string_color = [4]u8{ 24, 122, 74, 255 };
const number_color = [4]u8{ 168, 90, 12, 255 };
const comment_color = [4]u8{ 122, 134, 152, 255 };
const type_color = [4]u8{ 26, 76, 138, 255 };

/// Menu grid cells: a soft card with a border, brighter when selected.
const cell_selected_bg = [4]u8{ 222, 235, 250, 255 };
const cell_border = [4]u8{ 196, 205, 218, 255 };

/// Which colour a dot is drawn in. `add` is green at file level and blue inside
/// a function body; the `pub` slot and parameter slots are orange.
fn dotColor(kind: document.ControlKind) [4]u8 {
    return switch (kind) {
        // Names and the optional `pub` are orange.
        .fn_modifier, .param_slot, .decl_name => dot_orange,
        // Type slots are yellow, including the hidden-until-set `const` one.
        .decl_type, .decl_type_opt => dot_yellow,
        // Values are ink.
        .decl_value => dot_ink,
        // The suffix dot is bluish green: it extends the expression before it.
        .suffix => dot_suffix,
        .add, .container_body => if (kind.inFunction()) dot_blue else dot_green,
        else => dot_blue,
    };
}

/// Every dot is this diameter, whatever its type or focus state.
const dot_diameter: c_int = 11;

const App = struct {
    window: *c.SDL_Window,
    renderer: *c.SDL_Renderer,
    io: std.Io,
    gpa: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    font: font_mod.Font,

    gamepad: ?*c.SDL_Gamepad = null,

    screen: Screen = .welcome,
    welcome_index: usize = 0,
    menu_level: MenuLevel = .none,
    /// Selection in whichever menu is open. Every menu is a grid, so this is a
    /// flat cell index.
    menu_index: usize = 0,
    /// Which dot Y is currently editing.
    edit_target: usize = 0,
    /// Which dot the D-pad has highlighted.
    cursor: usize = 0,

    doc: document.Document,

    project_dir: ?[]u8 = null,
    project_name: [48]u8 = undefined,
    project_name_len: usize = 0,
    /// The identifier bound to the next import. Regenerated per import; later
    /// this becomes an STT call.
    import_var: [48]u8 = undefined,
    import_var_len: usize = 0,
    status: [96]u8 = undefined,
    status_len: usize = 0,

    /// Text typed into the current input box. This is where an STT transcript
    /// will land once the microphone path exists.
    typed: [64]u8 = undefined,
    typed_len: usize = 0,

    /// The namespace path being browsed for a call, e.g. "std.debug". Empty
    /// means the root of the tree. This is the breadcrumb the header shows.
    browse_path: [64]u8 = undefined,
    browse_len: usize = 0,
    /// Which source of functions is being browsed.
    browse_source: BrowseSource = .std,

    fn browsePrefix(self: *const App) []const u8 {
        return self.browse_path[0..self.browse_len];
    }

    fn functions(self: *const App) []const catalog.Function {
        return switch (self.browse_source) {
            .std => &catalog.std_functions,
            .methods => &catalog.method_functions,
        };
    }

    fn setBrowsePath(self: *App, path: []const u8) void {
        const n = @min(path.len, self.browse_path.len);
        @memcpy(self.browse_path[0..n], path[0..n]);
        self.browse_len = n;
    }

    fn typedText(self: *const App) []const u8 {
        return self.typed[0..self.typed_len];
    }

    fn beginTyping(self: *App, target: usize) void {
        self.edit_target = target;
        self.typed_len = 0;
        self.menu_level = .typing;
        _ = c.SDL_StartTextInput(self.window);
    }

    fn endTyping(self: *App) void {
        _ = c.SDL_StopTextInput(self.window);
        self.menu_level = .none;
    }

    /// Commits whatever is in the box to the dot that asked for it.
    fn commitTyping(self: *App) void {
        const value = self.typedText();
        if (value.len != 0) {
            self.doc.setValue(self.edit_target, value) catch {
                self.setStatus("could not set name", .{});
            };
        }
        self.persist();
        self.endTyping();
    }

    fn name(self: *const App) []const u8 {
        return self.project_name[0..self.project_name_len];
    }

    fn importName(self: *const App) []const u8 {
        return self.import_var[0..self.import_var_len];
    }

    fn statusText(self: *const App) []const u8 {
        return self.status[0..self.status_len];
    }

    fn setStatus(self: *App, comptime fmt: []const u8, args: anytype) void {
        const written = std.fmt.bufPrint(&self.status, fmt, args) catch return;
        self.status_len = written.len;
    }

    fn resetImportName(self: *App) void {
        var seed: u64 = undefined;
        self.io.random(std.mem.asBytes(&seed));
        var prng = std.Random.DefaultPrng.init(seed);
        var buf: [48]u8 = undefined;
        const generated = names.random(prng.random()).write(&buf) catch return;
        @memcpy(self.import_var[0..generated.len], generated);
        self.import_var_len = generated.len;
    }

    fn commitImport(self: *App, module_text: []const u8) void {
        // Importing `std` conventionally binds it to the same name; anything
        // else gets a generated identifier (later, an STT suggestion).
        const binding = if (std.mem.eql(u8, module_text, "std")) "std" else self.importName();
        const value_index = self.doc.addImport(binding, module_text) catch {
            self.setStatus("could not write import", .{});
            return;
        };
        // Land on the module dot so it can be changed immediately.
        self.cursor = value_index + 2;
        self.setStatus("added import", .{});
        self.persist();
    }

    /// Inserts a function skeleton. Every part that can be edited becomes its
    /// own dot, plus one at the top of the body.
    fn commitFunction(self: *App) void {
        var seed: u64 = undefined;
        self.io.random(std.mem.asBytes(&seed));
        var prng = std.Random.DefaultPrng.init(seed);
        var buf: [48]u8 = undefined;
        const fname = names.random(prng.random()).write(&buf) catch return;

        const modifier_index = self.doc.addFunction("", fname, "void") catch {
            self.setStatus("could not write function", .{});
            return;
        };
        self.cursor = modifier_index;
        self.setStatus("added fn {s}", .{fname});
        self.persist();
    }

    /// How many options the currently open edit menu offers.
    fn optionCount(self: *const App) usize {
        const ctl = self.doc.control(self.edit_target) orelse return 1;
        return @max(1, ctl.kind.options().len);
    }

    /// A readable, scope-unique local name. Zig forbids shadowing, so the
    /// counter suffix keeps repeated declarations distinct.
    fn nextLocalName(self: *App) []const u8 {
        var seed: u64 = undefined;
        self.io.random(std.mem.asBytes(&seed));
        var prng = std.Random.DefaultPrng.init(seed);
        var buf: [48]u8 = undefined;
        const generated = names.random(prng.random()).write(&buf) catch "value";
        @memcpy(self.import_var[0..generated.len], generated);
        self.import_var_len = generated.len;
        return self.importName();
    }

    /// Writes a call to `f` at the dot being edited, with one dot per
    /// parameter. A non-void result used as a bare statement is discarded so
    /// the file keeps compiling.
    fn buildCallInto(self: *App, f: catalog.Function) void {
        const returns_value = f.returns != .void;
        // In statement position a non-void result may not be ignored, so it gets
        // the idiomatic `_ = ` discard. In a value slot the result is used.
        const in_statement = if (self.doc.control(self.edit_target)) |ctl| ctl.kind == .add else false;
        const needs_discard = in_statement and returns_value;

        _ = self.doc.buildCall(self.edit_target, f.path, f.params, f.returns, needs_discard) catch {
            self.setStatus("could not build call", .{});
            return;
        };
        self.persist();
    }

    /// Converts the most recent declaration's binding to TitleCase, which is the
    /// convention when a constant becomes a type.
    fn titleCaseBinding(self: *App) void {
        const index = self.doc.firstOfKind(.decl_name) orelse return;
        const value = self.doc.valueText(index);
        if (value.len == 0) return;

        var buf: [64]u8 = undefined;
        var upper_next = true;
        var n: usize = 0;
        for (value) |ch| {
            if (n >= buf.len - 1) break;
            if (ch == '_') {
                upper_next = true;
                continue;
            }
            buf[n] = if (upper_next) std.ascii.toUpper(ch) else ch;
            upper_next = false;
            n += 1;
        }
        self.doc.setValue(index, buf[0..n]) catch {};
    }

    /// Reads a file into the editable document. Failure leaves it empty, so the
    /// editor still opens.
    fn loadDocument(self: *App, path: []const u8) void {
        var buf: [16 * 1024]u8 = undefined;
        const source = std.Io.Dir.cwd().readFile(self.io, path, &buf) catch {
            self.setStatus("could not read source", .{});
            return;
        };
        self.doc.seed(source) catch {
            self.setStatus("could not load source", .{});
        };
    }

    fn persist(self: *App) void {
        const dir = self.project_dir orelse return;
        const path = std.fs.path.join(self.gpa, &.{ dir, "src", "main.zig" }) catch return;
        defer self.gpa.free(path);
        const body = self.doc.rendered(self.gpa) catch return;
        defer self.gpa.free(body);
        std.Io.Dir.cwd().writeFile(self.io, .{ .sub_path = path, .data = body }) catch {
            self.setStatus("could not save file", .{});
        };
    }
};

/// Chooses a window size that is actually large on this display. Sizing in raw
/// pixels is a trap: on a 200%-scaled panel a 900px window is physically small,
/// so this starts from the display's usable area instead.
fn desiredWindowSize() struct { w: c_int, h: c_int } {
    var bounds: c.SDL_Rect = undefined;
    const display = c.SDL_GetPrimaryDisplay();
    if (!c.SDL_GetDisplayBounds(display, &bounds) or bounds.w <= 0 or bounds.h <= 0) {
        return .{ .w = 1400, .h = 950 };
    }
    // 85% of the screen leaves room to grab an edge, while filling it visually.
    var w: c_int = @intFromFloat(@as(f32, @floatFromInt(bounds.w)) * 0.85);
    var h: c_int = @intFromFloat(@as(f32, @floatFromInt(bounds.h)) * 0.85);

    // Never smaller than the old default, never larger than the screen.
    w = std.math.clamp(w, 900, bounds.w);
    h = std.math.clamp(h, 700, bounds.h);
    return .{ .w = w, .h = h };
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;

    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const selftest = for (args) |arg| {
        if (std.mem.eql(u8, arg, "--selftest")) break true;
    } else false;

    if (!c.SDL_Init(c.SDL_INIT_VIDEO | c.SDL_INIT_GAMEPAD)) {
        std.log.err("SDL_Init failed: {s}", .{c.SDL_GetError()});
        return error.SdlInitFailed;
    }

    const window_flags: c.SDL_WindowFlags = c.SDL_WINDOW_RESIZABLE |
        (if (selftest) c.SDL_WINDOW_HIDDEN else 0);

    const size = desiredWindowSize();
    var window: ?*c.SDL_Window = null;
    var renderer: ?*c.SDL_Renderer = null;
    if (!c.SDL_CreateWindowAndRenderer("Zap", size.w, size.h, window_flags, &window, &renderer)) {
        std.log.err("window creation failed: {s}", .{c.SDL_GetError()});
        c.SDL_Quit();
        return error.SdlError;
    }

    var app = App{
        .window = window.?,
        .renderer = renderer.?,
        .io = io,
        .gpa = gpa,
        .env = init.environ_map,
        .font = font_mod.Font.init(renderer.?, gpa) catch |err| {
            std.log.err("font load failed: {s}", .{@errorName(err)});
            c.SDL_DestroyRenderer(renderer.?);
            c.SDL_DestroyWindow(window.?);
            c.SDL_Quit();
            return err;
        },
        .doc = document.Document.init(gpa),
    };
    defer deinit(&app);
    active_font = &app.font;

    app.setStatus("A: choose   D-pad: move   Y: edit   B: back", .{});

    if (selftest) return runSelftest(&app, io);

    // Pick up any controller already connected at launch.
    var count: c_int = 0;
    const pads = c.SDL_GetGamepads(&count);
    defer if (pads != null) c.SDL_free(pads);
    if (count > 0) app.gamepad = c.SDL_OpenGamepad(pads[0]);

    running: while (true) {
        var event: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&event)) {
            switch (event.type) {
                c.SDL_EVENT_QUIT => break :running,
                c.SDL_EVENT_GAMEPAD_ADDED => {
                    if (app.gamepad == null) app.gamepad = c.SDL_OpenGamepad(event.gdevice.which);
                },
                c.SDL_EVENT_GAMEPAD_REMOVED => {
                    if (app.gamepad) |g| {
                        c.SDL_CloseGamepad(g);
                        app.gamepad = null;
                    }
                },
                c.SDL_EVENT_GAMEPAD_BUTTON_DOWN => handleButton(&app, event.gbutton.button),
                // Typed characters land in the input box. This same path will
                // carry STT transcripts later.
                c.SDL_EVENT_TEXT_INPUT => handleTextInput(&app, std.mem.span(event.text.text)),
                // Keyboard mirrors the pad so the IDE is testable without hardware.
                c.SDL_EVENT_KEY_DOWN => handleKey(&app, event.key.scancode, event.key.mod),
                else => {},
            }
        }

        render(&app);
        _ = c.SDL_RenderPresent(app.renderer);
    }
}

/// Appends typed characters to the input box while it is open.
fn handleTextInput(app: *App, text: []const u8) void {
    if (app.menu_level != .typing) return;
    for (text) |ch| {
        if (app.typed_len >= app.typed.len) break;
        app.typed[app.typed_len] = ch;
        app.typed_len += 1;
    }
}

fn handleKey(app: *App, scancode: c_uint, mod: c.SDL_Keymod) void {
    // While typing, the keyboard belongs to the box, not the menus.
    if (app.menu_level == .typing) {
        switch (scancode) {
            c.SDL_SCANCODE_BACKSPACE => {
                if (app.typed_len != 0) app.typed_len -= 1;
            },
            c.SDL_SCANCODE_RETURN => app.commitTyping(),
            c.SDL_SCANCODE_ESCAPE => app.endTyping(),
            else => {},
        }
        return;
    }
    _ = mod;

    switch (scancode) {
        c.SDL_SCANCODE_DOWN => handleButton(app, c.SDL_GAMEPAD_BUTTON_DPAD_DOWN),
        c.SDL_SCANCODE_UP => handleButton(app, c.SDL_GAMEPAD_BUTTON_DPAD_UP),
        c.SDL_SCANCODE_RIGHT => handleButton(app, c.SDL_GAMEPAD_BUTTON_DPAD_RIGHT),
        c.SDL_SCANCODE_LEFT => handleButton(app, c.SDL_GAMEPAD_BUTTON_DPAD_LEFT),
        c.SDL_SCANCODE_RETURN, c.SDL_SCANCODE_SPACE => handleButton(app, c.SDL_GAMEPAD_BUTTON_SOUTH),
        c.SDL_SCANCODE_ESCAPE, c.SDL_SCANCODE_BACKSPACE => handleButton(app, c.SDL_GAMEPAD_BUTTON_EAST),
        c.SDL_SCANCODE_Y => handleButton(app, c.SDL_GAMEPAD_BUTTON_NORTH),
        else => {},
    }
}

fn handleButton(app: *App, button: u8) void {
    switch (app.screen) {
        .welcome => switch (button) {
            c.SDL_GAMEPAD_BUTTON_DPAD_DOWN => app.welcome_index = (app.welcome_index + 1) % welcome_items.len,
            c.SDL_GAMEPAD_BUTTON_DPAD_UP => app.welcome_index = (app.welcome_index + welcome_items.len - 1) % welcome_items.len,
            c.SDL_GAMEPAD_BUTTON_SOUTH => activateWelcome(app),
            else => {},
        },
        .editor => switch (app.menu_level) {
            .none => switch (button) {
                // Up/down cross lines, left/right move along the current line.
                c.SDL_GAMEPAD_BUTTON_DPAD_DOWN => moveTo(app, app.doc.down(app.cursor)),
                c.SDL_GAMEPAD_BUTTON_DPAD_UP => moveTo(app, app.doc.up(app.cursor)),
                c.SDL_GAMEPAD_BUTTON_DPAD_RIGHT => moveTo(app, app.doc.horizontal(app.cursor, 1)),
                c.SDL_GAMEPAD_BUTTON_DPAD_LEFT => moveTo(app, app.doc.horizontal(app.cursor, -1)),
                // A acts on the dot under the cursor: addition dots open the
                // add menu, value dots open their own set of legal values.
                c.SDL_GAMEPAD_BUTTON_SOUTH, c.SDL_GAMEPAD_BUTTON_NORTH => activateDot(app),
                c.SDL_GAMEPAD_BUTTON_EAST => app.screen = .welcome,
                else => {},
            },
            // Every menu is a grid: the D-pad moves between boxes, A chooses.
            .sections, .import_kind, .import_builtin, .function_kind, .edit_value, .declare_form, .define_kind, .call_browse => switch (button) {
                c.SDL_GAMEPAD_BUTTON_DPAD_LEFT => menuNavigate(app, -1, 0),
                c.SDL_GAMEPAD_BUTTON_DPAD_RIGHT => menuNavigate(app, 1, 0),
                c.SDL_GAMEPAD_BUTTON_DPAD_UP => menuNavigate(app, 0, -1),
                c.SDL_GAMEPAD_BUTTON_DPAD_DOWN => menuNavigate(app, 0, 1),
                c.SDL_GAMEPAD_BUTTON_SOUTH => menuConfirm(app),
                c.SDL_GAMEPAD_BUTTON_EAST => menuBack(app),
                else => {},
            },
            // While the box is open the pad only confirms or cancels.
            .typing => switch (button) {
                c.SDL_GAMEPAD_BUTTON_SOUTH => app.commitTyping(),
                c.SDL_GAMEPAD_BUTTON_EAST => app.endTyping(),
                else => {},
            },
        },
    }
}

// ---- grid menus ------------------------------------------------------------

/// A cell in a menu grid.
const MenuItem = struct {
    label: []const u8,
    detail: []const u8 = "",
};

/// Where the call browser is drawing functions from.
const BrowseSource = enum { std, methods };

/// One entry in the call browser: a namespace to descend into, or a function
/// to call. `fn_target` is null for a namespace.
const CallEntry = struct {
    label: []const u8,
    fn_target: ?catalog.Function = null,
};

/// The entries under the current browse path: namespaces first, then functions.
fn callEntries(app: *const App, out: []CallEntry) []CallEntry {
    var n: usize = 0;
    const list = app.functions();
    const prefix = app.browsePrefix();

    // Namespaces: each distinct first segment of a deeper path.
    for (list) |f| {
        if (!catalog.hasPrefixSegment(f.path, prefix)) continue;
        if (catalog.isDirectChild(f.path, prefix)) continue;

        const name = catalog.childName(f.path, prefix);
        var seen = false;
        for (out[0..n]) |existing| {
            if (existing.fn_target == null and std.mem.eql(u8, existing.label, name)) seen = true;
        }
        if (!seen and n < out.len) {
            out[n] = .{ .label = name };
            n += 1;
        }
    }

    // Then the functions reachable directly at this level.
    for (list) |f| {
        if (!catalog.isDirectChild(f.path, prefix)) continue;
        if (n < out.len) {
            out[n] = .{ .label = f.name(), .fn_target = f };
            n += 1;
        }
    }
    return out[0..n];
}

/// Fills `out` with the boxes for the open menu and returns how many there are.
fn menuItems(app: *const App, out: []MenuItem) []MenuItem {
    var n: usize = 0;
    switch (app.menu_level) {
        .sections => for (menus.sections) |section| {
            out[n] = .{ .label = section.title, .detail = section.blurb };
            n += 1;
        },
        .import_kind => for (menus.declaration_items) |item| {
            out[n] = .{ .label = item };
            n += 1;
        },
        .import_builtin => for (menus.builtin_imports) |item| {
            out[n] = .{ .label = item.name, .detail = item.blurb };
            n += 1;
        },
        .function_kind => for (menus.function_items) |item| {
            out[n] = .{ .label = item.label, .detail = item.detail };
            n += 1;
        },
        .edit_value => {
            if (app.doc.control(app.edit_target)) |ctl| {
                // Branch on the dot's kind, most specific first: a suffix dot is
                // drawn empty but extends an expression, so it must not fall
                // into the statement branch.
                if (ctl.kind == .suffix) {
                    for (document.suffix_options) |option| {
                        out[n] = .{ .label = option };
                        n += 1;
                    }
                } else if (ctl.kind.isStatementSlot()) {
                    // A body dot offers statement shapes.
                    for (menus.statement_kinds) |statement_kind| {
                        out[n] = .{ .label = statement_kind };
                        n += 1;
                    }
                } else if (ctl.kind == .container_body) {
                    // A container body offers what that container may hold.
                    for (containerOf(app).bodyItems()) |item| {
                        out[n] = .{ .label = item };
                        n += 1;
                    }
                } else if (ctl.kind == .decl_value) {
                    // The ink menu offers starting points and prefix forms only;
                    // anything that extends an existing value lives on the
                    // green suffix dot.
                    for (document.value_options) |option| {
                        out[n] = .{ .label = option };
                        n += 1;
                    }
                } else {
                    for (ctl.kind.options()) |option| {
                        out[n] = .{ .label = if (option.len == 0) "(infer)" else option };
                        n += 1;
                    }
                }
            }
        },
        .declare_form => for (menus.declaration_forms) |form| {
            out[n] = .{ .label = form.label, .detail = form.detail };
            n += 1;
        },
        .define_kind => for (document.ContainerKind.all) |kind| {
            out[n] = .{ .label = kind.label(), .detail = kind.text() };
            n += 1;
        },
        .call_browse => {
            var entries_buf: [64]CallEntry = undefined;
            for (callEntries(app, &entries_buf)) |entry| {
                // A function shows its parameter count; a namespace shows how to
                // descend into it.
                const detail = if (entry.fn_target) |f|
                    signatureDetail(app, f)
                else
                    "namespace >";
                out[n] = .{ .label = entry.label, .detail = detail };
                n += 1;
            }
        },
        else => {},
    }
    return out[0..n];
}

/// A short human description of a function's signature, used in the browser.
fn signatureDetail(app: *const App, f: catalog.Function) []const u8 {
    _ = app;
    if (f.params.len == 0) return "()";
    // Parameter names are stable static text, so this is cheap and allocation
    // free: the browser only needs a hint of the shape.
    return switch (f.returns) {
        // ASCII only: the font atlas covers 32-126, so ellipses and arrows
        // would render as placeholder boxes.
        .void => "(..)",
        .value => "(..) -> value",
        .error_union => "(..) -> !T",
        .optional => "(..) -> ?T",
    };
}

/// Which container a body dot belongs to, read from the keyword before it.
/// Defaults to struct, which is the common case.
fn containerOf(app: *const App) document.ContainerKind {
    const ctl = app.doc.control(app.edit_target) orelse return .struct_;
    const text = app.doc.contents();
    const before = text[0..@min(ctl.outer_start, text.len)];

    // Look back for the nearest container keyword.
    var best: ?document.ContainerKind = null;
    var best_at: usize = 0;
    inline for (document.ContainerKind.all) |kind| {
        if (std.mem.lastIndexOf(u8, before, kind.text())) |at| {
            if (best == null or at > best_at) {
                best_at = at;
                best = kind;
            }
        }
    }
    // `error` is a prefix of nothing else here, but `union(enum)` contains
    // `enum`, so the later match wins and that is the correct one.
    return best orelse .struct_;
}

fn menuItemCount(app: *const App) usize {
    var buf: [64]MenuItem = undefined;
    return menuItems(app, &buf).len;
}

/// Columns in the grid for `count` boxes. Picks the landscape shape that
/// leaves the fewest empty cells, so e.g. three items form one row with a true
/// middle box rather than a 2×2 with a gap.
fn gridColumns(count: usize) usize {
    if (count <= 1) return 1;
    var best_cols: usize = count;
    var best_empty: usize = 0;
    var best_balance: usize = count - 1; // |cols - rows| for a single row

    var cols: usize = 1;
    while (cols <= count) : (cols += 1) {
        const rows = (count + cols - 1) / cols;
        if (cols < rows) continue; // keep the grid landscape
        const occupied = cols * rows;
        const empty = occupied - count;
        const balance = cols - rows;
        if (empty < best_empty or (empty == best_empty and balance < best_balance)) {
            best_empty = empty;
            best_balance = balance;
            best_cols = cols;
        }
    }
    return best_cols;
}

fn gridRows(count: usize, cols: usize) usize {
    return (count + cols - 1) / cols;
}

/// Layout constants for the menu grid, shared by drawing and navigation so the
/// two can never disagree about where a cell is.
const grid_gap: c_int = 16;
const grid_margin: c_int = 24;
const grid_pad_x: c_int = 28;
const grid_pad_y: c_int = 20;
const grid_min_w: c_int = 200;

const GridMetrics = struct {
    cols: usize,
    rows: usize,
    cell_w: c_int,
    cell_h: c_int,
};

/// Measures the open menu and decides the grid shape.
///
/// Cells are uniform and sized to the widest and tallest content. When that
/// would overflow the window, columns are dropped rather than clipping the
/// text, so a wide menu becomes taller and narrower instead of unreadable.
fn menuMetrics(app: *const App) GridMetrics {
    var buf: [64]MenuItem = undefined;
    const items = menuItems(app, &buf);
    if (items.len == 0) return .{ .cols = 1, .rows = 1, .cell_w = grid_min_w, .cell_h = 0 };

    var widest: c_int = 0;
    var tallest: c_int = 0;
    for (items) |item| {
        const label_w: c_int = @intFromFloat(@round(active_font.widthAt(item.label, size_body)));
        const detail_w: c_int = @intFromFloat(@round(active_font.widthAt(item.detail, size_small)));
        widest = @max(widest, @max(label_w, detail_w));

        var text_h = lineHeight(2);
        if (item.detail.len != 0) text_h += lineHeight(1);
        tallest = @max(tallest, text_h);
    }

    const wanted_w = @max(widest, grid_min_w) + grid_pad_x * 2;
    const wanted_h = tallest + grid_pad_y * 2;

    // How many content-sized columns fit side by side?
    const avail_w = window_size.w - grid_margin * 2;
    const fit_cols = @max(1, @divTrunc(avail_w + grid_gap, wanted_w + grid_gap));
    const cols = @min(gridColumns(items.len), @min(fit_cols, items.len));
    const rows = gridRows(items.len, cols);

    // If even one row still overflows (very long text), shrink the cells and
    // let the detail line drop rather than run off screen.
    const max_cell_w = @divTrunc(avail_w - grid_gap * @as(c_int, @intCast(cols - 1)), @as(c_int, @intCast(cols)));
    const cell_w = @max(@min(wanted_w, max_cell_w), 80);

    return .{ .cols = cols, .rows = rows, .cell_w = cell_w, .cell_h = wanted_h };
}

/// The most central cell, which is where selection starts.
fn centerIndex(count: usize, cols: usize, rows: usize) usize {
    const center_row = @divTrunc(rows, 2);
    const center_col = @divTrunc(cols, 2);
    return @min(center_row * cols + center_col, count - 1);
}

/// Opens a menu, focusing its middle box.
fn openMenu(app: *App, level: MenuLevel) void {
    app.menu_level = level;
    const count = menuItemCount(app);
    if (count == 0) {
        app.menu_index = 0;
        return;
    }
    // Use the same metrics as drawing so the "middle" is the middle on screen.
    const m = menuMetrics(app);
    app.menu_index = centerIndex(count, m.cols, m.rows);
}

fn menuNavigate(app: *App, dx: i32, dy: i32) void {
    const count = menuItemCount(app);
    if (count == 0) return;

    // Use the same metrics as drawing, so a move follows the grid on screen.
    const m = menuMetrics(app);
    const cols = m.cols;
    const rows = m.rows;

    var row: i32 = @intCast(app.menu_index / cols);
    var col: i32 = @intCast(app.menu_index % cols);
    row = std.math.clamp(row + dy, 0, @as(i32, @intCast(rows)) - 1);
    col = std.math.clamp(col + dx, 0, @as(i32, @intCast(cols)) - 1);

    app.menu_index = @min(@as(usize, @intCast(row * @as(i32, @intCast(cols)) + col)), count - 1);

    // In a value picker the code updates as the selection moves, so the choice
    // can be made by looking at the result rather than at the label.
    if (app.menu_level == .edit_value) previewOption(app);
}

/// Writes the selected option into the dot without closing the menu.
fn previewOption(app: *App) void {
    const ctl = app.doc.control(app.edit_target) orelse return;
    // Only plain value lists preview live; expressions and statement shapes
    // write specific text and must not be re-applied on every cursor move.
    if (ctl.kind.isInsertion() or ctl.kind == .decl_value or ctl.kind == .container_body) return;
    const options = ctl.kind.options();
    if (options.len == 0) return;
    const chosen = options[@min(app.menu_index, options.len - 1)];

    if (ctl.kind == .fn_modifier) {
        app.doc.setModifier(app.edit_target, chosen) catch return;
    } else {
        app.doc.setValue(app.edit_target, chosen) catch return;
    }
    app.persist();
}

/// A in an open menu.
fn menuConfirm(app: *App) void {
    switch (app.menu_level) {
        .sections => switch (app.menu_index) {
            0 => openMenu(app, .import_kind),
            1 => openMenu(app, .function_kind),
            else => {},
        },
        .import_kind => {
            if (app.menu_index == 0) {
                app.resetImportName();
                openMenu(app, .import_builtin);
            }
        },
        .import_builtin => {
            const name = menus.builtin_imports[app.menu_index].name;
            app.commitImport(name);
            app.menu_level = .none;
        },
        .function_kind => {
            app.commitFunction();
            app.menu_level = .none;
        },
        .edit_value => {
            applyEdit(app);
            if (app.menu_level != .typing and app.menu_level != .declare_form and app.menu_level != .define_kind) {
                app.menu_level = .none;
            }
        },
        .declare_form => {
            // `declare` writes the chosen form, named automatically. The name
            // dot stays focusable for renaming.
            const at = app.edit_target;
            switch (app.menu_index) {
                0 => {
                    _ = app.doc.addDeclaration(at, .constant, app.nextLocalName()) catch return;
                },
                1 => {
                    _ = app.doc.addDeclaration(at, .variable, app.nextLocalName()) catch return;
                },
                else => {
                    _ = app.doc.addDestructure(at) catch return;
                },
            }
            app.persist();
            app.menu_level = .none;
        },
        .define_kind => {
            const kind = document.ContainerKind.all[app.menu_index];
            _ = app.doc.defineContainer(app.edit_target, kind) catch {
                app.menu_level = .none;
                return;
            };
            // Title-case the binding to follow Zig's convention for types.
            app.titleCaseBinding();
            app.persist();
            app.menu_level = .none;
        },
        .call_browse => {
            var entries_buf: [64]CallEntry = undefined;
            const entries = callEntries(app, &entries_buf);
            if (app.menu_index >= entries.len) return;
            const entry = entries[app.menu_index];

            if (entry.fn_target) |f| {
                // A function is called by default: build the call with one dot
                // per parameter.
                app.buildCallInto(f);
                app.menu_level = .none;
                return;
            }

            // Otherwise descend into the namespace and start its selection at
            // the middle again.
            var next_buf: [80]u8 = undefined;
            const prefix = app.browsePrefix();
            const next = if (prefix.len == 0)
                std.fmt.bufPrint(&next_buf, "{s}", .{entry.label}) catch return
            else
                std.fmt.bufPrint(&next_buf, "{s}.{s}", .{ prefix, entry.label }) catch return;
            app.setBrowsePath(next);
            openMenu(app, .call_browse);
        },
        else => {},
    }
}

/// B in an open menu.
fn menuBack(app: *App) void {
    switch (app.menu_level) {
        .import_kind, .function_kind => app.menu_level = .sections,
        .import_builtin => app.menu_level = .import_kind,
        .declare_form => app.menu_level = .edit_value,
        .define_kind => app.menu_level = .edit_value,
        // B in the browser walks back one link, dropping the last segment.
        .call_browse => {
            const prefix = app.browsePrefix();
            if (std.mem.lastIndexOfScalar(u8, prefix, '.')) |at| {
                app.setBrowsePath(prefix[0..at]);
                openMenu(app, .call_browse);
            } else if (prefix.len != 0) {
                app.setBrowsePath("");
                openMenu(app, .call_browse);
            } else {
                // At the root, B leaves the browser.
                app.menu_level = .edit_value;
            }
        },
        else => app.menu_level = .none,
    }
}

/// Applies a movement result, leaving the cursor alone when there is nothing in
/// that direction.
fn moveTo(app: *App, target: ?usize) void {
    if (target) |index| app.cursor = index;
}

/// A on a dot. An empty insertion dot opens the "add to top level" menu; a dot
/// that wraps existing code opens a picker of the values legal there.
fn activateDot(app: *App) void {
    const ctl = app.doc.control(app.cursor) orelse return;

    if (ctl.kind.isStatementSlot()) {
        if (isTopLevel(app, app.cursor)) {
            openMenu(app, .sections);
        } else {
            app.edit_target = app.cursor;
            openMenu(app, .edit_value);
        }
        return;
    }

    // Names are free text, so they open an input box rather than a picker.
    if (ctl.kind.isTextEntry()) {
        app.beginTyping(app.cursor);
        return;
    }

    app.edit_target = app.cursor;
    openMenu(app, .edit_value);

    // Start on the value the dot already holds.
    const current = std.mem.trimEnd(u8, app.doc.valueText(app.cursor), " ");
    for (ctl.kind.options(), 0..) |option, i| {
        if (std.mem.eql(u8, option, current)) app.menu_index = i;
    }
}

/// A dot is top level when it is not inside a pair of braces. The document is
/// linear, so depth is counted from the start of the text.
fn isTopLevel(app: *const App, index: usize) bool {
    const ctl = app.doc.control(index) orelse return false;
    const text = app.doc.contents();
    var depth: i32 = 0;
    for (text[0..@min(ctl.outer_start, text.len)]) |ch| {
        if (ch == '{') depth += 1;
        if (ch == '}') depth -= 1;
    }
    return depth <= 0;
}

fn applyEdit(app: *App) void {
    const ctl = app.doc.control(app.edit_target) orelse return;

    // A statement dot branches into the statement menu rather than writing
    // anything directly.
    if (ctl.kind.isStatementSlot()) {
        const chosen = menus.statement_kinds[@min(app.menu_index, menus.statement_kinds.len - 1)];
        if (std.mem.eql(u8, chosen, "declare")) {
            // Keep editing the same dot, but now choose the declaration form.
            openMenu(app, .declare_form);
            return;
        }
        if (std.mem.eql(u8, chosen, "call")) {
            app.doc.addCall(app.edit_target, "std.debug.print", &.{ "\"Hello, world!\\n\"", ".{}" }) catch {
                app.setStatus("could not add statement", .{});
                return;
            };
            app.setStatus("added call", .{});
            app.persist();
            return;
        }
        // The remaining statement shapes are not expanded yet.
        app.setStatus("{s} is not available yet", .{chosen});
        return;
    }

    // A container body dot offers members, which are not expanded yet.
    if (ctl.kind == .container_body) {
        app.setStatus("container members are not available yet", .{});
        return;
    }

    // The ink menu: starting points and prefix forms. Each writes an
    // expression and leaves a green suffix dot behind it.
    if (ctl.kind == .decl_value) {
        const chosen = document.value_options[@min(app.menu_index, document.value_options.len - 1)];

        // `call/builtin` opens the browsable function tree, which reaches
        // `std.debug.print` in one menu instead of stepping green dots.
        if (std.mem.startsWith(u8, chosen, "call")) {
            app.setBrowsePath("");
            app.browse_source = .std;
            openMenu(app, .call_browse);
            return;
        }

        // Type-producing choices branch instead of writing text.
        if (std.mem.startsWith(u8, chosen, "type/define")) {
            openMenu(app, .define_kind);
            return;
        }

        const expr: []const u8 = if (std.mem.eql(u8, chosen, "reference"))
            "value"
        else if (std.mem.eql(u8, chosen, "literal"))
            "\"go\""
        else if (std.mem.eql(u8, chosen, "special"))
            "undefined"
        else if (std.mem.eql(u8, chosen, "prefix op"))
            "try value"
        else if (std.mem.eql(u8, chosen, "comptime"))
            "comptime value"
        else if (std.mem.eql(u8, chosen, "if"))
            "if (cond) a else b"
        else if (std.mem.eql(u8, chosen, "switch"))
            "switch (x) {}"
        else if (std.mem.eql(u8, chosen, "block"))
            "blk: {}"
        else {
            app.setStatus("{s} is not available yet", .{chosen});
            return;
        };

        const suffix = app.doc.setExpression(app.edit_target, expr) catch {
            app.setStatus("could not write expression", .{});
            return;
        };
        // Land on the new suffix dot so the expression can be extended.
        app.cursor = suffix;
        app.persist();
        return;
    }

    // The green suffix dot: close the expression or wrap it.
    if (ctl.kind == .suffix) {
        const chosen = document.suffix_options[@min(app.menu_index, document.suffix_options.len - 1)];

        const link: []const u8 = if (std.mem.eql(u8, chosen, ".member"))
            ".field"
        else if (std.mem.eql(u8, chosen, "(call)"))
            "()"
        else if (std.mem.eql(u8, chosen, "[index]"))
            "[0]"
        else if (std.mem.eql(u8, chosen, "[a..b] slice"))
            "[0..]"
        else if (std.mem.eql(u8, chosen, ".? unwrap"))
            ".?"
        else if (std.mem.eql(u8, chosen, ".* deref"))
            ".*"
        else {
            // Infix operators wrap the current value and open a new ink dot.
            app.doc.extendInfix(app.edit_target, chosen) catch {
                app.setStatus("could not add operator", .{});
                return;
            };
            app.persist();
            return;
        };

        app.doc.extendSuffix(app.edit_target, link) catch {
            app.setStatus("could not extend expression", .{});
            return;
        };
        app.persist();
        return;
    }

    const options = ctl.kind.options();
    if (options.len == 0) return;
    const chosen = options[@min(app.menu_index, options.len - 1)];
    if (ctl.kind == .fn_modifier) {
        app.doc.setModifier(app.edit_target, chosen) catch {
            app.setStatus("could not change modifier", .{});
            return;
        };
    } else {
        app.doc.setValue(app.edit_target, chosen) catch {
            app.setStatus("could not change value", .{});
            return;
        };
    }
    app.persist();
}

fn activateWelcome(app: *App) void {
    switch (app.welcome_index) {
        0 => {
            var seed: u64 = undefined;
            app.io.random(std.mem.asBytes(&seed));
            var prng = std.Random.DefaultPrng.init(seed);
            var buf: [48]u8 = undefined;
            const wanted = names.random(prng.random()).write(&buf) catch return;

            const created = projects.create(app.io, app.gpa, app.env, wanted) catch |err| {
                app.setStatus("could not create project: {s}", .{@errorName(err)});
                return;
            };
            app.project_dir = created.dir;
            @memcpy(app.project_name[0..wanted.len], wanted);
            app.project_name_len = wanted.len;
            app.screen = .editor;
            app.menu_level = .none;
            app.cursor = 0;
            app.resetImportName();
            app.loadDocument(created.root_file);
            app.gpa.free(created.root_file);
            app.setStatus("created src/main.zig", .{});
        },
        1 => std.process.exit(0),
        else => {},
    }
}

// ---- rendering -------------------------------------------------------------

var window_size: struct { w: c_int, h: c_int } = .{ .w = window_w, .h = window_h };

fn render(app: *App) void {
    const r = app.renderer;
    _ = c.SDL_GetRenderOutputSize(r, &window_size.w, &window_size.h);

    setColor(r, bg);
    _ = c.SDL_RenderClear(r);

    switch (app.screen) {
        .welcome => renderWelcome(app),
        .editor => renderEditor(app),
    }
}

fn renderWelcome(app: *App) void {
    const r = app.renderer;
    const center = @divTrunc(window_size.w, 2);

    drawCentered(r, "ZAP", center, @divTrunc(window_size.h, 5), 6, accent);
    drawCentered(r, "a controller-first IDE for Zig", center, @divTrunc(window_size.h, 5) + 70, 2, muted);

    var y: c_int = @divTrunc(window_size.h, 2) - 20;
    for (welcome_items, 0..) |item, i| {
        const selected = i == app.welcome_index;
        if (selected) {
            setColor(r, panel);
            const rect = c.SDL_FRect{ .x = @as(f32, @floatFromInt(center)) - 220, .y = @as(f32, @floatFromInt(y)) - 12, .w = 440, .h = 40 };
            _ = c.SDL_RenderFillRect(r, &rect);
        }
        drawCentered(r, item, center, y, 3, if (selected) ink else muted);
        y += 56;
    }

    drawCentered(r, app.statusText(), center, window_size.h - 56, 2, muted);
}

fn renderEditor(app: *App) void {
    const r = app.renderer;

    // Header heights come from the font so larger text never collides.
    const title_h = lineHeight(3);

    // Header: a round dot beside the project name, in the file-level colour.
    setColor(r, dot_green);
    fillCircle(r, 30, @floatFromInt(14 + @divTrunc(title_h, 2)), 7);

    drawText(r, app.name(), 48, 14, 3, ink);

    // The file itself, with the current import's value highlighted.
    drawDocument(app);

    switch (app.menu_level) {
        .none => drawText(r, "D-pad: move dot   A/Y: add or change   B: back", textLeft(), window_size.h - 76, 2, muted),
        .typing => renderTyping(app),
        else => renderMenuGrid(app),
    }

    // Menus draw their own hint, so this only applies to the editor itself.
    if (app.menu_level == .none) {
        drawText(r, "B: back", textLeft(), window_size.h - 40, 2, muted);
    }
}

/// The name input box. Typed characters accumulate here; once the microphone
/// path exists an STT transcript will arrive through the same field.
fn renderTyping(app: *App) void {
    const r = app.renderer;
    drawPanel(r, panel_left, panelTop(), panelWidth(), panelHeight());
    drawText(r, "Name", panel_left + 20, headingY(), 3, accent);
    drawText(r, "Type a name, then A or Enter to confirm", panel_left + 20, hintY(), 1, muted);

    // The field itself, with a caret after the text.
    const field_y = rowsTop() + 10;
    const field = c.SDL_FRect{
        .x = @floatFromInt(panel_left + 20),
        .y = @floatFromInt(field_y - 8),
        .w = @floatFromInt(panelWidth() - 40),
        .h = @floatFromInt(lineHeight(2) + 12),
    };
    setColor(r, bg);
    _ = c.SDL_RenderFillRect(r, &field);
    setColor(r, span_highlight_border);
    _ = c.SDL_RenderRect(r, &field);

    const text_x = panel_left + 34;
    const pen = drawCodeText(r, app.typedText(), text_x, field_y, ink);

    // Caret.
    setColor(r, span_highlight_border);
    const caret = c.SDL_FRect{
        .x = @floatFromInt(pen + 2),
        .y = @floatFromInt(field_y),
        .w = 2,
        .h = size_body,
    };
    _ = c.SDL_RenderFillRect(r, &caret);
}

/// Zig's conventional line width. The code column is this many characters wide
/// and centred horizontally.
const columns: usize = 80;

/// Left edge of the centred code column.
fn textLeft() c_int {
    const width = @as(c_int, @intFromFloat(@round(active_font.widthAt("M", size_body)))) * @as(c_int, @intCast(columns));
    return @max(24, @divTrunc(window_size.w - width, 2));
}

/// Draws the document. Every line is lexed for syntax colour; dots mark
/// insertion points and the `pub` slot, while existing spans are highlighted.
fn drawDocument(app: *App) void {
    const r = app.renderer;
    const text = app.doc.contents();
    const row = lineHeight(2);
    const left = textLeft();

    // One reusable buffer: a line's visible text plus its colour classes.
    var visible: [512]u8 = undefined;
    var classes: [512]syntax.Class = undefined;

    var y: c_int = docTop();
    var line_start: usize = 0;
    var ctl_index: usize = 0;

    while (line_start <= text.len) {
        const line_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;

        var x: c_int = left;
        var i = line_start;

        while (i < line_end) {
            if (text[i] != document.open_byte) {
                // A run of ordinary source: lex it, then draw in colour.
                var run_start = i;
                while (i < line_end and text[i] != document.open_byte) i += 1;
                const run = text[run_start..line_end][0 .. i - run_start];
                var n: usize = 0;
                while (n < run.len and n < visible.len) : (n += 1) visible[n] = run[n];
                syntax.classify(visible[0..n], classes[0..n]);
                x = drawSyntaxText(r, visible[0..n], classes[0..n], x, y, null);
                run_start = i;
                continue;
            }

            const kind = document.ControlKind.fromByte(text[i + 1]) orelse {
                i += 1;
                continue;
            };
            const close = std.mem.indexOfScalarPos(u8, text, i + 2, document.close_byte) orelse break;
            const value = text[i + 2 .. close];
            const active = ctl_index == app.cursor;

            // A `const` type slot is inferred and hidden until a type is
            // actually chosen, so it takes no space while empty.
            if (kind == .decl_type_opt and value.len == 0) {
                ctl_index += 1;
                i = close + 1;
                continue;
            }

            if (kind.hasDot()) {
                // A slot: a dot sitting exactly where the code will go.
                x = drawDot(r, x, y, kind, active);
                if (value.len != 0) {
                    // A filled slot shows its code after the dot.
                    var n: usize = 0;
                    while (n < value.len and n < visible.len) : (n += 1) visible[n] = value[n];
                    syntax.classify(visible[0..n], classes[0..n]);
                    x = drawSyntaxText(r, visible[0..n], classes[0..n], x, y, null);
                }
            } else {
                // Existing code: focus is a blue box around the span.
                if (active) drawSpanBox(r, x, y, spanWidth(value));
                var n: usize = 0;
                while (n < value.len and n < visible.len) : (n += 1) visible[n] = value[n];
                syntax.classify(visible[0..n], classes[0..n]);
                // A focused span switches to plain ink so the box reads clearly.
                x = drawSyntaxText(r, visible[0..n], classes[0..n], x, y, if (active) ink else null);
            }

            ctl_index += 1;
            i = close + 1;
        }

        y += row;
        if (line_end == text.len) break;
        line_start = line_end + 1;
    }
}

/// Draws one run of text at body size and returns the x just past it.
fn drawCodeText(r: *c.SDL_Renderer, text: []const u8, x: c_int, y: c_int, color: [4]u8) c_int {
    if (text.len == 0) return x;
    drawText(r, text, x, y, 2, color);
    const advance = active_font.widthAt(text, size_body);
    return x + @as(c_int, @intFromFloat(@round(advance)));
}

/// Draws one run of code text in syntax colours and returns the x just past it.
/// `classes` is parallel to `text`.
fn drawSyntaxText(
    r: *c.SDL_Renderer,
    text: []const u8,
    classes: []const syntax.Class,
    x: c_int,
    y: c_int,
    override_color: ?[4]u8,
) c_int {
    var pen = x;
    var i: usize = 0;
    while (i < text.len) {
        const class = if (i < classes.len) classes[i] else .plain;
        // Group the run that shares a class so each colour is one draw call.
        var j = i + 1;
        while (j < text.len and j < classes.len and classes[j] == class) j += 1;

        const color = override_color orelse colorFor(class);
        pen = drawCodeText(r, text[i..j], pen, y, color);
        i = j;
    }
    return pen;
}

fn colorFor(class: syntax.Class) [4]u8 {
    return switch (class) {
        .keyword => keyword_color,
        .builtin => builtin_color,
        .string => string_color,
        .number => number_color,
        .comment => comment_color,
        .type_name => type_color,
        .punctuation => code_plain,
        .plain => code_plain,
    };
}

/// Width of a span in pixels, used to size its highlight box.
fn spanWidth(text: []const u8) c_int {
    return @intFromFloat(@round(active_font.widthAt(text, size_body)));
}

/// A blue box behind a focused span: fill plus a one-pixel border so it reads
/// as a highlight rather than a background change.
fn drawSpanBox(r: *c.SDL_Renderer, x: c_int, y: c_int, w: c_int) void {
    const h = lineHeight(2);
    const rect = c.SDL_FRect{
        .x = @floatFromInt(x - 3),
        .y = @floatFromInt(y - 2),
        .w = @floatFromInt(w + 6),
        .h = @floatFromInt(h - 2),
    };
    setColor(r, span_highlight_bg);
    _ = c.SDL_RenderFillRect(r, &rect);

    setColor(r, span_highlight_border);
    _ = c.SDL_RenderRect(r, &rect);
}

/// Draws a round dot in the colour for its scope. Focus adds a ring around it
/// and changes nothing else. Returns the x just past the dot.
fn drawDot(r: *c.SDL_Renderer, x: c_int, y: c_int, kind: document.ControlKind, focused: bool) c_int {
    // `y` is the text's top edge. Centre the dot on the text's visible height
    // (cap height), not the full line box, or it drifts above its own line.
    const cap = size_body * 0.72;
    const cx = @as(f32, @floatFromInt(x + 2)) + @as(f32, @floatFromInt(dot_diameter)) / 2;
    const cy = @as(f32, @floatFromInt(y)) + cap / 2;

    setColor(r, dotColor(kind));
    fillCircle(r, cx, cy, @as(f32, @floatFromInt(dot_diameter)) / 2);

    if (focused) {
        setColor(r, dot_ring);
        strokeCircle(r, cx, cy, @as(f32, @floatFromInt(dot_diameter)) / 2 + 3);
    }

    return x + dot_diameter + 8;
}

/// A filled circle, drawn as horizontal spans so it looks smooth at small sizes.
fn fillCircle(r: *c.SDL_Renderer, cx: f32, cy: f32, radius: f32) void {
    var dy: f32 = -radius;
    while (dy <= radius) : (dy += 1) {
        const half = @sqrt(@max(0, radius * radius - dy * dy));
        const rect = c.SDL_FRect{
            .x = @round(cx - half),
            .y = @round(cy + dy),
            .w = @round(half * 2),
            .h = 1,
        };
        _ = c.SDL_RenderFillRect(r, &rect);
    }
}

/// A one-pixel circle outline.
fn strokeCircle(r: *c.SDL_Renderer, cx: f32, cy: f32, radius: f32) void {
    var dy: f32 = -radius;
    while (dy <= radius) : (dy += 1) {
        const half = @sqrt(@max(0, radius * radius - dy * dy));
        const row = @round(cy + dy);
        const left = c.SDL_FRect{ .x = @round(cx - half), .y = row, .w = 1, .h = 1 };
        const right = c.SDL_FRect{ .x = @round(cx + half), .y = row, .w = 1, .h = 1 };
        _ = c.SDL_RenderFillRect(r, &left);
        _ = c.SDL_RenderFillRect(r, &right);
    }
    // Close the top and bottom so the outline reads as a ring, not a bracket.
    var dx: f32 = -radius;
    while (dx <= radius) : (dx += 1) {
        const half = @sqrt(@max(0, radius * radius - dx * dx));
        const top = c.SDL_FRect{ .x = @round(cx + dx), .y = @round(cy - half), .w = 1, .h = 1 };
        const bottom = c.SDL_FRect{ .x = @round(cx + dx), .y = @round(cy + half), .w = 1, .h = 1 };
        _ = c.SDL_RenderFillRect(r, &top);
        _ = c.SDL_RenderFillRect(r, &bottom);
    }
}

/// Menu panels occupy everything below the document area, so a larger window
/// gives more room rather than leaving dead space on the right.
const panel_left: c_int = 24;
const doc_top_pad: c_int = 18;
const panel_gap: c_int = 60;

fn panelWidth() c_int {
    return window_size.w - panel_left * 2;
}

/// Just below the project name.
fn docTop() c_int {
    return 14 + lineHeight(3) + doc_top_pad;
}

/// Where menus start. They sit in the lower half so the document stays visible.
fn panelTop() c_int {
    return @max(docTop() + lineHeight(2) * 6, @divTrunc(window_size.h, 2));
}

fn panelHeight() c_int {
    return window_size.h - panelTop() - panel_gap;
}

/// Menus stack a heading, an optional hint, then rows. These derive from the
/// font so the layout holds at any size.
fn headingY() c_int {
    return panelTop() + 14;
}

fn hintY() c_int {
    return headingY() + lineHeight(3);
}

fn rowsTop() c_int {
    return hintY() + lineHeight(1) + 8;
}

fn rowStep() c_int {
    return lineHeight(2) + 6;
}

/// Draws the open menu as a grid of uniform boxes. Every box is the same size,
/// sized to the widest and tallest content in the menu, and the whole grid is
/// centred in the window.
fn renderMenuGrid(app: *App) void {
    const r = app.renderer;

    var items_buf: [64]MenuItem = undefined;
    const items = menuItems(app, &items_buf);
    if (items.len == 0) return;

    // The grid owns the whole screen, so clear it first: otherwise the code
    // underneath shows through the gutters between cells.
    setColor(r, bg);
    _ = c.SDL_RenderClear(r);

    const m = menuMetrics(app);
    const cell_w = m.cell_w;
    const cell_h = m.cell_h;

    const grid_w = cell_w * @as(c_int, @intCast(m.cols)) + grid_gap * @as(c_int, @intCast(m.cols - 1));
    const grid_h = cell_h * @as(c_int, @intCast(m.rows)) + grid_gap * @as(c_int, @intCast(m.rows - 1));

    const hint_room: c_int = 64;
    const origin_x = @max(grid_margin, @divTrunc(window_size.w - grid_w, 2));
    const avail_h = window_size.h - hint_room;
    const origin_y = @max(16, @divTrunc(avail_h - grid_h, 2));

    for (items, 0..) |item, i| {
        const col: c_int = @intCast(i % m.cols);
        const row: c_int = @intCast(i / m.cols);
        const x = origin_x + col * (cell_w + grid_gap);
        const y = origin_y + row * (cell_h + grid_gap);
        const selected = i == app.menu_index;

        drawMenuCell(r, item, x, y, cell_w, cell_h, selected);
    }

    // The call browser shows where it is in the tree, so B's "back one link"
    // is visible rather than guessed at.
    if (app.menu_level == .call_browse) {
        var crumb_buf: [96]u8 = undefined;
        const prefix = app.browsePrefix();
        const crumb = if (prefix.len == 0)
            std.fmt.bufPrint(&crumb_buf, "{s} >", .{menuTitle(app)}) catch "call >"
        else
            std.fmt.bufPrint(&crumb_buf, "{s} > {s} >", .{ menuTitle(app), prefix }) catch "call >";
        drawCentered(r, crumb, @divTrunc(window_size.w, 2), 12, 2, accent);
    }

    // Hint sits below everything, centred.
    drawCentered(
        r,
        "D-pad: choose   A: select   B: back",
        @divTrunc(window_size.w, 2),
        window_size.h - hint_room + 12,
        2,
        muted,
    );
}

/// A human title for the open menu, used as the browser's breadcrumb root.
fn menuTitle(app: *const App) []const u8 {
    return switch (app.menu_level) {
        .sections => "add",
        .import_kind => "declarations",
        .import_builtin => "imports",
        .function_kind => "functions",
        .edit_value => "value",
        .declare_form => "declare",
        .define_kind => "define",
        .call_browse => if (app.browse_source == .methods) "method" else "call",
        .typing => "name",
        .none => "",
    };
}

/// One box in the grid: label and detail stacked and centred, outline when
/// selected. The box is sized to its content by the caller, so the text here
/// simply centres within it.
fn drawMenuCell(r: *c.SDL_Renderer, item: MenuItem, x: c_int, y: c_int, w: c_int, h: c_int, selected: bool) void {
    setColor(r, if (selected) cell_selected_bg else panel);
    const rect = c.SDL_FRect{
        .x = @floatFromInt(x),
        .y = @floatFromInt(y),
        .w = @floatFromInt(w),
        .h = @floatFromInt(h),
    };
    _ = c.SDL_RenderFillRect(r, &rect);

    setColor(r, if (selected) span_highlight_border else cell_border);
    _ = c.SDL_RenderRect(r, &rect);
    if (selected) {
        // A second inset outline so the focus reads clearly at any size.
        const inset = c.SDL_FRect{
            .x = @floatFromInt(x + 4),
            .y = @floatFromInt(y + 4),
            .w = @floatFromInt(w - 8),
            .h = @floatFromInt(h - 8),
        };
        _ = c.SDL_RenderRect(r, &inset);
    }

    // Stack label and (optional) detail as a block, centred in the box.
    const has_detail = item.detail.len != 0;
    const block_h = lineHeight(2) + (if (has_detail) lineHeight(1) else 0);
    const block_y = y + @divTrunc(h - block_h, 2);

    const label_w = active_font.widthAt(item.label, size_body);
    const label_x = @as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(w)) - label_w) / 2;
    active_font.drawAt(r, item.label, @round(label_x), @floatFromInt(block_y), size_body, if (selected) accent else ink);

    if (has_detail) {
        const detail_w = active_font.widthAt(item.detail, size_small);
        const fits = detail_w <= @as(f32, @floatFromInt(w - 16));
        // Only draw the detail when it genuinely fits; a clipped blurb reads as
        // a rendering bug, so dropping it is the honest choice.
        if (fits) {
            active_font.drawAt(
                r,
                item.detail,
                @round(@as(f32, @floatFromInt(x)) + (@as(f32, @floatFromInt(w)) - detail_w) / 2),
                @floatFromInt(block_y + lineHeight(2)),
                size_small,
                if (selected) accent else muted,
            );
        }
    }
}

fn drawPanel(r: *c.SDL_Renderer, x: c_int, y: c_int, w: c_int, h: c_int) void {
    setColor(r, panel);
    const rect = c.SDL_FRect{
        .x = @floatFromInt(x),
        .y = @floatFromInt(y),
        .w = @floatFromInt(w),
        .h = @floatFromInt(h),
    };
    _ = c.SDL_RenderFillRect(r, &rect);
}

/// Set once at startup so the drawing helpers do not have to thread the font
/// through every call site.
var active_font: *const font_mod.Font = undefined;

/// Type sizes in pixels. Pixel Operator is a pixel face, so whole multiples of
/// its design grid stay crisp.
const size_heading: f32 = 64;
const size_title: f32 = 96;
const size_body: f32 = 40;
const size_small: f32 = 30;

fn sizeFor(scale: c_int) f32 {
    return switch (scale) {
        1 => size_small,
        2 => size_body,
        3 => size_heading,
        else => size_title,
    };
}

fn lineHeight(scale: c_int) c_int {
    return @intFromFloat(@round(active_font.lineHeightAt(sizeFor(scale)) + 6));
}

fn drawText(r: *c.SDL_Renderer, text: []const u8, x: c_int, y: c_int, scale: c_int, color: [4]u8) void {
    if (text.len == 0) return;
    active_font.drawAt(r, text, @floatFromInt(x), @floatFromInt(y), sizeFor(scale), color);
}

fn drawCentered(r: *c.SDL_Renderer, text: []const u8, center: c_int, y: c_int, scale: c_int, color: [4]u8) void {
    const width = active_font.widthAt(text, sizeFor(scale));
    const x = @as(f32, @floatFromInt(center)) - width / 2;
    active_font.drawAt(r, text, @round(x), @floatFromInt(y), sizeFor(scale), color);
}

fn setColor(r: *c.SDL_Renderer, color: [4]u8) void {
    _ = c.SDL_SetRenderDrawColor(r, color[0], color[1], color[2], color[3]);
}

fn deinit(app: *App) void {
    app.font.deinit();
    app.doc.deinit();
    if (app.project_dir) |d| app.gpa.free(d);
    if (app.gamepad) |g| c.SDL_CloseGamepad(g);
    c.SDL_DestroyRenderer(app.renderer);
    c.SDL_DestroyWindow(app.window);
    c.SDL_Quit();
}

// ---- self test -------------------------------------------------------------

fn runSelftest(app: *App, io: std.Io) !void {
    var w: c_int = 0;
    var h: c_int = 0;
    _ = c.SDL_GetWindowSize(app.window, &w, &h);
    std.debug.print("window size: {d}x{d}\n", .{ w, h });

    const created = projects.create(io, app.gpa, app.env, "snappy_ferret") catch |err| {
        std.log.err("selftest project creation failed: {s}", .{@errorName(err)});
        return err;
    };
    // Transfer `dir` ownership to the app so persist() works; `root_file` is
    // not needed here, so free just that.
    app.project_dir = created.dir;
    app.gpa.free(created.root_file);
    @memcpy(app.project_name[0.."snappy_ferret".len], "snappy_ferret");
    app.project_name_len = "snappy_ferret".len;

    // Start from the project's real source file.
    const root_path = try std.fs.path.join(app.gpa, &.{ app.project_dir.?, "src", "main.zig" });
    defer app.gpa.free(root_path);
    app.loadDocument(root_path);

    app.screen = .welcome;
    app.welcome_index = 0;
    try capture(app, "welcome");

    app.screen = .editor;
    app.menu_level = .none;
    app.setStatus("created src/main.zig", .{});
    try capture(app, "editor-empty");

    // Add two imports and a function through the real code path.
    app.resetImportName();
    app.commitImport("std");
    app.resetImportName();
    app.commitImport("builtin");
    app.commitFunction();
    app.cursor = 0;
    app.setStatus("added import", .{});
    try capture(app, "editor-imports");

    openMenu(app, .sections);
    try capture(app, "menu-sections");

    openMenu(app, .function_kind);
    try capture(app, "menu-functions");

    app.resetImportName();
    openMenu(app, .import_builtin);
    try capture(app, "menu-builtin");

    // Edit an import's module by activating its dot. Moving in the grid
    // switches the value live, which is the point of the picker.
    app.menu_level = .none;
    app.cursor = app.doc.firstOfKind(.import_module).?;
    activateDot(app);
    try capture(app, "edit-import");

    menuNavigate(app, 1, 0); // live-switch to the next module
    try capture(app, "edit-import-switched");
    menuNavigate(app, -1, 0); // and back to the original
    menuConfirm(app);
    try capture(app, "editor-edited");

    // The function's modifier offers a different option set.
    app.cursor = app.doc.firstOfKind(.fn_modifier).?;
    activateDot(app);
    try capture(app, "edit-modifier");

    // Its body dot offers statement kinds and writes a call in.
    app.menu_level = .none;
    app.cursor = app.doc.firstOfKind(.add).?;
    activateDot(app);
    try capture(app, "edit-body");
    applyEdit(app);
    app.menu_level = .none;
    try capture(app, "editor-statement");

    // The function name and return type are highlighted spans, not dots.
    app.menu_level = .none;
    app.cursor = app.doc.firstOfKind(.fn_name).?;
    try capture(app, "focus-name");

    app.cursor = app.doc.firstOfKind(.fn_ret).?;
    try capture(app, "focus-ret");

    // The name box: activate the name dot, then type into it.
    app.menu_level = .none;
    app.cursor = app.doc.firstOfKind(.fn_name).?;
    activateDot(app);
    handleTextInput(app, "main");
    try capture(app, "typing-name");
    app.commitTyping();
    app.menu_level = .none;
    try capture(app, "named-main");

    // The orange dot before `fn` adds `pub`, which makes the file a program.
    app.cursor = app.doc.firstOfKind(.fn_modifier).?;
    activateDot(app);
    app.menu_index = 1; // "pub"
    applyEdit(app);
    app.menu_level = .none;
    try capture(app, "with-pub");

    // declare → constant: a body dot, the statement menu, then the form.
    app.menu_level = .none;
    const body = app.doc.firstOfKind(.add).?;
    app.cursor = body;
    activateDot(app);
    try capture(app, "statement-menu");
    app.menu_index = 0; // "declare"
    applyEdit(app);
    try capture(app, "declare-menu");
    app.menu_index = 0; // "constant"
    menuConfirm(app);
    try capture(app, "declared-const");

    // Constant → value dot → `define ▸` → struct, which turns the constant
    // into a type declaration with an empty body dot.
    app.menu_level = .none;
    app.cursor = app.doc.firstOfKind(.decl_value).?;
    activateDot(app);
    try capture(app, "value-menu");
    app.menu_index = 5; // "type/define"
    applyEdit(app);
    try capture(app, "define-menu");
    app.menu_index = 3; // "union"
    menuConfirm(app);
    try capture(app, "defined-struct");

    // Ink → literal on a fresh declaration, then extend with the suffix dot.
    // (The struct consumed the previous value slot, so start a new one.)
    app.menu_level = .none;
    const body_dot = app.doc.firstOfKind(.add).?;
    app.cursor = body_dot;
    activateDot(app);
    app.menu_index = 0; // "declare"
    applyEdit(app);
    app.menu_index = 0; // "constant"
    menuConfirm(app);
    app.menu_level = .none;

    app.cursor = app.doc.firstOfKind(.decl_value).?;
    activateDot(app);
    try capture(app, "ink-menu");
    app.menu_index = 2; // "literal"
    applyEdit(app);
    try capture(app, "ink-literal");

    // The suffix dot sits after the new expression.
    app.menu_level = .none;
    app.cursor = app.doc.firstOfKind(.suffix).?;
    activateDot(app);
    try capture(app, "suffix-menu");
    app.menu_index = 0; // ".member"
    // `activateDot` records the target; `applyEdit` reads that, not the cursor.
    applyEdit(app);
    try capture(app, "suffix-extended");

    // The call browser: ink → call/builtin → descend std → debug → print.
    // `call/builtin` lives on the *ink* menu, so this starts from a value dot.
    app.menu_level = .none;
    app.cursor = app.doc.firstOfKind(.decl_value).?;
    activateDot(app);
    app.menu_index = 1; // "call/builtin"
    applyEdit(app);
    try capture(app, "call-root");

    // Root lists the `std` namespace.
    app.menu_index = 0;
    menuConfirm(app);
    try capture(app, "call-std");
    // std lists `debug` among its namespaces.
    app.menu_index = 0;
    menuConfirm(app);
    try capture(app, "call-debug");
    // debug lists print/assert/panic; pick print.
    app.menu_index = 0;
    menuConfirm(app);
    try capture(app, "call-inserted");

    const rendered = try app.doc.rendered(app.gpa);
    defer app.gpa.free(rendered);
    std.debug.print("--- rendered document ---\n{s}----------------\n", .{rendered});
}

fn capture(app: *App, name: []const u8) !void {
    const r = app.renderer;
    render(app);
    const surface = c.SDL_RenderReadPixels(r, null);
    defer c.SDL_DestroySurface(surface);

    var path_buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buf, ".zig-cache/{s}.bmp", .{name}, 0);
    if (!c.SDL_SaveBMP(surface, path.ptr)) {
        std.log.err("SDL_SaveBMP failed: {s}", .{c.SDL_GetError()});
        return error.SdlError;
    }
    _ = c.SDL_RenderPresent(r);
    std.debug.print("captured {s}\n", .{name});
}

test {
    std.testing.refAllDecls(@This());
    _ = names;
    _ = projects;
    _ = menus;
    _ = document;
}
