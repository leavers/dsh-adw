# GTK and Blueprint review

## 1. Overview

`just code-health gtk-rules` enforces mechanical GObject layout, encapsulation, and template sync rules. Use this guide for the layout, ownership, and consistency checks that static analysis leaves behind, and to decide when a new finding belongs in `code-health`.

## 2. What to inspect

### 2.1 Styles and resources

Static CSS belongs in [style.css](../../../src/ui/style.css), which `Adw.Application` loads automatically from the compiled GResource bundle. Flag any Zig code using `gtk.CssProvider` for static styles, or adding a `CssProvider` to a display without releasing the local reference.

### 2.2 Ownership and redundant state

Check `Private` fields against the widget tree. Do not cache a widget pointer in `Private` when a parent container already holds and exposes it (for example via `adw.ToolbarView.getContent` or `adw.Bin.getChild`), unless a non-null cache is strictly needed. Verify that any cached raw pointer cannot outlive the child widget across `dispose`.

### 2.3 Blueprint layout and bindings

- Check single-child wrapper boxes inside a spaced container (`spacing > 0`). If the wrapper binds `visible` to condition A while its child binds `visible` to condition B, the wrapper stays visible when A holds and B fails, inserting an empty spacing gap. Combine the conditions in a Blueprint `$closure(...)` expression on the child instead.
- Remove object IDs in `.blp` that neither Zig (`bindTemplateChild*`) nor another Blueprint binding or property references.
- Verify `$fn(...)` closure expressions and their `template.<prop>` lookups match `bindTemplateCallback` and registered or inherited properties.
- Check comments near moved or refactored widgets so they still describe the actual children and spacing.

### 2.4 Cross-file consistency

- Keep `bindTemplateChildPrivate` vs `bindTemplateChild` + `C.templateChild` consistent with how the class uses each handle (`init`-only or rare lookups via `bindTemplateChild`; frequent runtime handles in `Private`).
- Check accelerator strings for consistent modifier casing (`<Control>`, `<Shift>`), and remove commented-out debug or lifetime remnants.

## 3. Verification

Run `just static-check` and `just code-health check` after edits. For layout, spacing, or visibility changes, run the relevant Wayland scenario under [tests/e2e/cases](../../../tests/e2e/cases/) (`just e2e <file>`) rather than relying on static inspection alone.

## 4. Feeding checks back into code-health

After fixing a review finding, evaluate whether [gtk_rules](../../../scripts/code-health/src/code_health/checks/gtk_rules/) missed a deterministic pattern or emitted a false positive.

- **Precision first, zero false positives**: promote a rule to `code-health` only when every match is provably wrong from Zig AST, compiled `.ui` XML, or GIR metadata (for example `<closure>` callbacks, `<lookup>` template properties, and `bindTemplateChild` ID checks).
- **Keep heuristic checks out of blockers**: if a pattern admits legitimate exceptions (dynamic runtime `CssProvider`, intentional spacer `Gtk.Box`, readability IDs in templates, or lookup frequency trade-offs), document it in this checklist instead of encoding a brittle rule.
- Add a regression test in [test_gtk_rules.py](../../../scripts/code-health/tests/test_gtk_rules.py) and update [gtk-rules.md](../../../scripts/code-health/docs/gtk-rules.md) with every rule change.
