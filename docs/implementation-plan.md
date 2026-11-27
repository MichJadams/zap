# Zap — implementation plan

Chosen deliverable: **an implementation plan**. The repo already has a working
skeleton (window, dots, menus, file writes), so the highest-leverage artifact is
the plan that closes the gap between that skeleton and the workflows above.

---

## 1. Where the code is today

| File | Role | State |
|---|---|---|
| `src/main.zig` | window, renderer, input, menus, dot drawing | works |
| `src/document.zig` | text + dot model, insert/update/render | works |
| `src/projects.zig` | project dir, empty source file | works |
| `src/menus.zig` | menu data (sections, imports, statement kinds) | partial |
| `src/names.zig` | adjective+animal identifiers | works (placeholder for STT) |

What already matches this spec:

- Dots are a first-class concept with a kind encoded in the buffer.
- Dot **colour** encodes type; **focus is a ring**; every dot is the same size.
- `A`/`Y` activate the focused dot; addition dots open a menu, value dots open a
  picker that lists only legal values.
- Files start empty with exactly one insertion dot.
- Content is written back to `src/main.zig` on every change.

Gaps against the workflows (all are model problems, not UI problems):

1. **Only one insertion dot per list.** The spec needs a dot *between* every
   pair of items ("above and below"), so any gap can be filled later.
2. **No slot dots.** Nothing represents "a required hole" — `[_]()` has no
   model, so parameters, arguments, types and names have nowhere to live.
3. **No suffix dots.** `std[.]` → `.debug` → `.print` has no representation.
4. **No expression model at all.** Statements are free text.
5. **No deletion / rename / run.** `X`, `Y`-rename and `Start` are unimplemented.
6. **No scope awareness.** The name picker cannot know what `std`, `main` or
   `name` are.
7. **Text-splicing does not scale.** Editing nested argument lists by byte
   offsets will not survive (4).

---

## 2. Decisions to lock first

**D1 — Stop treating the buffer as the model.**
The current design is "text with markers; edit by splicing bytes". It works for
one inline value, but gaps-between-items, nested argument lists and deletion
merging cannot be expressed safely that way. Move to a **structured document
tree**; the text is a *rendering* of the tree. The control-byte encoding
survives only as the serialisation of a tree node, not as the source of truth.

**D2 — The editing model must be tolerant; `std.zig.Ast` is not the model.**
A file full of holes is not valid Zig, so it cannot be parsed. Use:

- a hand-written node model for editing (accepts holes),
- `std.zig.Ast.parse(gpa, source, .{})` for **loading existing files** and for
  **validating a completed construct** before committing it,
- `Ast`'s `rootDecls()` for top-level symbol names, and
- (later) `std.zig.AstGen` only if true scope resolution is needed — otherwise a
  small editor-maintained symbol table is cheaper and sufficient.

Trick worth using: to type-check a hole-filled function, render holes as
synthetic identifiers (`__hole3`) before parsing. That turns "is this legal?"
into a normal parse.

**D3 — Dots are data, never characters.**
`DotType` (insertion / slot / suffix) and the dot's *payload* (what fills it)
are fields on the node. Rendering walks the tree and draws dots; it never parses
markers out of user text.

---

## 3. Data model

```zig
// Colour is the only visual difference; shape and size are constant.
pub const DotType = enum { insertion, slot, suffix };

pub const TypeRef = union(enum) { hole: void, named: []const u8 };

pub const Expr = union(enum) {
    hole: void,                       // [_] waiting for a primary
    ident: []const u8,                // resolved in scope
    literal: Literal,                 // number, char, string, bool, null…
    chain: struct { base: *Expr, links: []Link },
    tuple: []*Expr,                   // .{ a, b }
    // …
};

pub const Link = union(enum) {
    member: []const u8,               // .debug
    call: []*Arg,                     // (fmt, args)
    index: *Expr,                     // [i]
    suffix: void,                     // the [.] dangling at the end
};

pub const Arg = struct { label: ?[]const u8, value: *Expr };

pub const Statement = union(enum) {
    // Each variant carries its own slots; `hole` = nothing typed yet.
    hole: void,                       // [+] gap
    call: *Expr,
    decl: struct { is_const: bool, name: ?[]const u8, ty: ?TypeRef, value: *Expr },
    assign: struct { target: *Expr, op: Op, value: *Expr },
    if_: struct { cond: *Expr, then: *Block, else_: ?*Block },
    loop: union(enum) { for_: ForSpec, while_: WhileSpec },
    switch_: struct { subject: *Expr, arms: []Arm },
    jump: union(enum) { ret: ?*Expr, brk: ?*Expr, cont: void, unreachable_ },
    defer_: struct { errdefer: bool, capture: ?[]const u8, body: *Block },
    block: *Block,
};

pub const Block = struct {
    /// Invariant: `items.len + 1` gaps, i.e. a dot above each item and one
    /// after the last. Gaps are the only insertion points.
    items: []*Statement,
};

pub const Item = union(enum) {           // top level
    gap: void,                           // [+]
    import: struct { binding: ?[]const u8, module: Module, suffix: DotType },
    function: Function,
    container: Container,                // struct / enum / union / opaque
    test_: Test,
    comptime_: *Block,
    extern_: Extern,
};

pub const Function = struct {
    modifiers: ModifierSet,              // slot dots, A/Y toggles
    name: ?[]const u8,                   // slot
    params: []Param,                     // like Block: gaps between
    ret: TypeRef,                        // slot, defaults to void
    body: *Block,
};
```

### Invariants (enforced in one place, asserted in tests)

- **I1** A `Block` or parameter list with `n` items always has `n + 1` gaps.
- **I2** Deleting an item removes it and merges the two gaps into one.
- **I3** A filled slot is no longer a dot; a cleared slot becomes one again
  (`X` on a slot reverts to `[_]`).
- **I4** Every inserted construct arrives with defaults filled *and* with a
  focus target the caller can name (so "focus moves into the body" is a return
  value, not a guess).
- **I5** A dot's colour is determined solely by `DotType`; no node may render a
  dot in a different colour for emphasis.
- **I6** Focus is drawn as a ring; rendering must never vary dot size or shape.

---

## 4. Workflow coverage

| Spec step | Model operation |
|---|---|
| `[+]` → top-level menu | `Item.gap` focused, A opens `menus.sections` |
| pick `import` → picker | picker lists `Module.all` + project `.zig`/`.zon` |
| pick `std` | insert `Item.import`, auto-name binding, keep gaps above/below, focus the new lower gap |
| `fn` → `main` | insert `Function{ name="main", ret=!void, body=empty }`, focus `body.gaps[0]` |
| body `[+]` → `call` | insert `Statement.call` with `Expr.hole` for the callee |
| `[_]()` | callee is `Expr.hole` until a name is picked |
| name picker | symbols in scope: imports, params, captures, file decls |
| pick `std` → `std[.]` | `Expr.ident` + a trailing `Link.suffix` |
| member picker | resolve `std` in the AST/curated index, list children |
| `print` | function → rewrite to `Link.call` with one `Arg` per parameter (labels from the signature) |
| `[_]fmt` → string | `Literal` menu; default to string; suggestion chips for `\n` |
| args prefill | scan the format string for `{}`/`{s}`; build a tuple with that many slots |
| Start | render the tree to text, `zig build-exe`/`zig run` in a child process, show stdout |

### Extensions (same treatment)

- **if / else** — `Statement.if_` with `cond` slot, `then`/`else_` blocks each
  carrying their own gaps. `else if` is just a nested `if_` in `else_`.
- **for with captures** — `ForSpec{ captures: []Capture, subject: *Expr,
  body: *Block, else_: ?*Block }`; captures are slot dots that also register
  names in the body's scope.
- **const / var locals** — `Statement.decl`; `ty` is a type slot that may stay
  `hole` (Zap renders `const x = …;` and lets inference work).
- **try / catch** — `Expr.try_` and `Link.catch`; `catch |err|` adds a capture
  slot that scopes into the handler block.
- **struct definitions** — `Container{ kind, fields: []Field, methods: []Function }`;
  fields are list items with gaps, so adding/removing members is uniform.
- **test blocks** — `Item.test_{ name: ?[]const u8, body: *Block }`; same body
  model, so every statement workflow works unchanged.

---

## 5. Milestones

**M0 — Make the current model coherent (small).**
Replace the single trailing insertion dot with the gap invariant (I1/I2) and
retire `ControlKind.isAddition` in favour of `DotType`. Keep the feature set.
*Accept: two imports render a gap above each and one below; deleting is not yet
required.*

**M1 — Introduce the tree (no new UI).**
Add `src/model.zig` with the types above; add `src/render.zig` to turn the tree
into text (gaps render as nothing, slots render their value or nothing). Port
imports + functions to the tree; keep menus identical.
*Accept: existing self-test output byte-identical to today.*

**M2 — Statements with real templates.**
`mkCall`, `mkDecl`, `mkIf`, `mkLoop`, `mkSwitch`, `mkJump`, `mkDefer`,
`mkBlock`, each returning the construct *and* its first focus target.
*Accept: `A → call` inserts `[_]()`; repeated A rebuilds the file top-to-bottom.*

**M3 — Slots, suffix dots and pickers.**
Name picker (scope table), member picker (curated index of `std`, then
`Ast`-derived), call expansion from a signature.
*Accept: workflows 3 and 4 complete end-to-end.*

**M4 — Editing rules.**
`X` delete with gap merge and slot revert; `Y` rename updating references;
`B` walks back one pick step.
*Accept: every rule in "Deletion and editing rules" has a test.*

**M5 — Run.**
`Start` renders, writes, runs `zig run` (or `zig build-exe` + exec), streams
stdout into an output panel.
*Accept: workflow 3 prints `Hello, world!`.*

**M6 — Persistence + load.**
Serialize the tree beside the file (JSON or marker encoding) so dots survive a
reopen; on load, prefer the sidecar, else `Ast.parse` an existing file and
synthesise gaps.
*Accept: reopen a project and every dot is where it was.*

---

## 6. Risks / open questions

- **`std.zig.Ast` is unstable.** It is usable (`Ast.parse`, `rootDecls`) but its
  API tracks the compiler; pin behaviour behind `src/zig_source.zig` so a Zig
  bump is a one-file fix.
- **Rendering vs. formatting.** Tree→text must not reformat code the user
  didn't touch, or diffs churn. Round-trip tests on every workflow output.
- **Member picker scope.** A curated `std` index is enough for the workflows;
  generating it from the real stdlib is a later optimisation.
- **Text entry.** Workflow 4 needs typing a name (`greet`) and a string. Decide
  whether that is on-screen keyboard, hardware keyboard, or the STT path
  (`names.zig` already exists as the placeholder).
- **`main` offered once.** Needs a root-file check: `Function.name == "main"`.

---

## 7. Suggested first commit

M0 + M1 together: introduce the tree behind an unchanged UI, with
`src/model.zig` unit tests covering I1–I4 and a round-trip test that today's
self-test output is unchanged. That makes every later milestone additive.
