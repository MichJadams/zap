# Taste
- Windowed apps should open large — sized relative to the actual display (DPI-aware) rather than a small fixed pixel size — and layout should expand to fill the window. Confidence: 0.65
- D-pad/arrow navigation should be spatial, matching how the content is laid out on screen: up/down cross between lines, left/right move within the current line — not a cyclic walk through a flat list of items. Confidence: 0.6
- Menus should be a full-screen grid of boxes (not a small list panel), navigated box-to-box with the D-pad, with the selection starting on the middle box. Confidence: 0.6
- Grid cells should be uniform in size and content-sized — as wide as the longest text and as tall as the text needs — with the whole grid centred, rather than boxes stretched to fill the window. Confidence: 0.7
- No status/narration line that announces what was just changed; the UI should stay quiet and show the resulting state instead of describing it. Confidence: 0.65
- For open-ended values (names, identifiers), use a real text-input box rather than a list of predefined options. Confidence: 0.65
- UI markers (dots, badges, slots) should keep one identical shape and size everywhere, with role conveyed by colour alone — colour carries the meaning, form never varies. Confidence: 0.55
- When a menu browses a hierarchy (e.g. namespaces, imports), show the current path as breadcrumbs in the menu header and have back step up exactly one level, rather than silently jumping out of the browser. Confidence: 0.55
- Don't auto-generate build files (`build.zig`, `build.zig.zon`) when creating a project; a new project should get only its source file, and build configuration should be an explicit action the user adds themselves. Confidence: 0.8
