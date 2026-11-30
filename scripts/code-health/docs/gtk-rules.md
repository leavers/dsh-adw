# GTK coding rules (`gtk-rules`)

`gtk-rules` checks Zig GObject subclasses and Blueprint (`.blp`) templates for structural correctness, component encapsulation, and GObject lifetime safety.

Run it directly or as part of `code-health check`:

```sh
just code-health gtk-rules
```

Configure `scope`, `ui-scope`, `forbid`, `exclude`, `lint-rules`, `ignore-rules`, and `severity` under `[gtk-rules]` in [code-health.toml](../../../code-health.toml) (see [configuration.md](configuration.md)).

---

## 1. Forbidden Widget Construction (`forbid-call`)

**What it checks:** Exact Zig callee names listed in `[gtk-rules].forbid` (such as `gtk.Button.new` and `gtk.ListBoxRow.new`) across every file in `scope`.

**How to fix:** Move static widget trees into a `.blp` template under `src/ui/` instead of imperatively building widgets in Zig. Use `gobject.Object.new` only when a widget requires construct-only properties or runtime parameters (such as `WebKit.NetworkSession`).

**Bad**

```zig
fn buildRow() *gtk.ListBoxRow {
    const row = gtk.ListBoxRow.new();
    const button = gtk.Button.new();
    row.setChild(gobject.ext.as(gtk.Widget, button));
    return row;
}
```

**Good**

```blueprint
using Gtk 4.0;
using Adw 1;

template $dsh-adw-example: Adw.Bin {
  child: ListBoxRow {
    child: Button {
      action-name: "win.reload";
    };
  };
}
```

---

## 2. GObject Class Layout and `dispose`

**Rule IDs:** `class-not-extern`, `missing-parent-instance`, `missing-dispose`

**What it checks:** Every Zig struct defining `getGObjectType` must be an `extern struct` with `parent_instance: Parent` as its first field and must implement `gobject.Object.virtual_methods.dispose.implement` in `classInit`.

**How to fix:** Declare the struct as `extern struct`, place `parent_instance: Parent` first so the C ABI layout matches the parent GObject, and hook `dispose` (calling `C.dispose(self)` or `C.beginDispose` / `C.disposeTemplate` / `C.chainDispose`).

**Bad**

```zig
pub const Panel = struct {
    pub const Parent = adw.Bin;
    const Self = @This();
    const Private = struct { pub var offset: c_int = 0; };
    const C = template.Common(Self, Private);
    pub const getGObjectType = C.defineClass("dsh-adw-panel", &init, &.{});
    fn classInit(_: *anyopaque) callconv(.c) void {}
};
```

**Good**

```zig
pub const Panel = extern struct {
    parent_instance: Parent,
    pub const Parent = adw.Bin;
    const Self = @This();
    const Private = struct { disposed: bool = false, pub var offset: c_int = 0; };
    const C = template.Common(Self, Private);
    pub const getGObjectType = C.defineClass("dsh-adw-panel", &init, &.{});
    pub const Class = C.Class(classInit);

    fn classInit(ptr: *anyopaque) callconv(.c) void {
        const class: *Class = @ptrCast(@alignCast(ptr));
        gobject.Object.virtual_methods.dispose.implement(class, &dispose);
    }

    fn dispose(self: *Self) callconv(.c) void {
        C.dispose(self);
    }
};
```

---

## 3. Private State Encapsulation and Modern Template API

**Rule IDs:** `public-private-state`, `legacy-template-api`, `non-protocol-pub-fn`

**What it checks:**

- `Private` and `private` (and legacy `State`/`state`) must not be `pub`.
- Retired APIs (`State`, `template.Methods`, `template.defineClass`, `template.setTemplate`, `gtk.ext.impl_helpers.bindTemplateChildPrivate`, `gtk.Widget.Class.bindTemplateCallbackFull`) are forbidden.
- Component classes may only expose protocol members (`getGObjectType`, `new`, `create`, `widget`, `native`, `run`, `signals`) as `pub`.

**How to fix:** Use `const Private = struct { ... };`, `const C = template.Common(Self, Private);`, and non-`pub` `const private = C.private;`. Call `class.setTemplate`, `class.bindTemplateChildPrivate`, and `class.bindTemplateCallback` on `C.Class(classInit)`. Keep helper methods non-`pub` and expose commands as GActions.

**Bad**

```zig
pub const Panel = extern struct {
    parent_instance: Parent,
    pub const Parent = adw.Bin;
    pub const State = struct { disposed: bool = false };
    const M = template.Methods(Self);
    pub const state = M.state;
    pub const getGObjectType = template.defineClass(Self, "dsh-adw-panel", &init);
    pub fn refresh(_: *Self) void {}
};
```

**Good**

```zig
pub const Panel = extern struct {
    parent_instance: Parent,
    pub const Parent = adw.Bin;
    const Self = @This();
    const Private = struct { disposed: bool = false, pub var offset: c_int = 0; };
    const C = template.Common(Self, Private);
    const private = C.private;
    pub const getGObjectType = C.defineClass("dsh-adw-panel", C.instanceInit, &.{});
    pub const widget = C.widget;

    fn refresh(_: *Self) void {}
};
```

---

## 4. Component Boundaries and Handle Isolation

**Rule IDs:** `cross-widget-call`, `non-protocol-window-ref`, `widget-handle-escape`, `widget-tree-crawl`, `action-only-component-field`

**What it checks:**

- **`cross-widget-call`**: Calling non-protocol methods on another custom component (via import alias, `Private` field, or local variable).
- **`non-protocol-window-ref`**: Storing a `*Window` / `*ApplicationWindow` pointer in any non-`Application` component's `Private` struct.
- **`widget-handle-escape`**: Passing or returning GTK/Adwaita/WebKit widget pointers or custom component pointers in `pub fn` signatures (outside protocol `widget`/`native` returns and `*adw.Application` in `new`/`create`), `gobject.ext.defineSignal` argument/return types, or `gobject.ext.defineProperty` value types.
- **`widget-tree-crawl`**: Traversing widget hierarchies with `getFirstChild`, `getLastChild`, `getNextSibling`, `getPrevSibling`, `getAncestor`, `observeChildren`, or GTK/Adwaita `getParent`.
- **`action-only-component-field`**: Storing a custom component type (such as `?*WebView`) in `Private` when every use of that field in the file only passes `.widget()` to `gtk.Widget.activateAction*`.

**How to fix:**

- Send commands downward with `gtk.Widget.activateAction*` and upward with GObject signals or `win.*` / `app.*` actions.
- Declare needed child widgets explicitly in `.blp` instead of walking parent/child/sibling pointers.
- Change component-typed `Private` fields that only trigger actions to `?*gtk.Widget` and pass the field directly to `activateAction*`.

**Bad**

```zig
// In window.zig: coupling to WebView Zig type and leaking internal handles
const Private = struct {
    web_view: ?*WebView = null,
    pub var offset: c_int = 0;
};

pub fn getHeader(self: *Self) *adw.HeaderBar {
    return gobject.ext.cast(adw.HeaderBar, gtk.Widget.getFirstChild(self.widget())).?;
}

fn reload(self: *Self) void {
    const view = private(self).web_view orelse return;
    _ = gtk.Widget.activateAction(view.widget(), "view.reload", null);
}
```

**Good**

```zig
// In window.zig: hold ?*gtk.Widget for action targets and omit handle getters
const Private = struct {
    web_view: ?*gtk.Widget = null,
    pub var offset: c_int = 0;
};

fn reload(self: *Self) void {
    const view = private(self).web_view orelse return;
    _ = gtk.Widget.activateAction(view, "view.reload", null);
}
```

---

## 5. Blueprint Sync, Properties, and Unused Child Handles

**Rule IDs:** `missing-ui-template`, `template-class-mismatch`, `template-parent-mismatch`, `missing-template-child`, `unbound-template-child`, `unused-template-child`, `unused-template-callback`, `missing-template-callback`, `unregistered-property`, `missing-template-property`, `readonly-property-bidirectional-bind`, `blp-compile-error`, `blp-lint`

**What it checks:**

- Every `setTemplate` resource matches a `.blp` file in `ui-scope` with matching `$ClassName` and parent GType.
- Every name in `template_children` / `bindTemplateChildPrivate` exists as an object `id` in `.blp`, has a matching field in `Private`, and is actually referenced in at least one method (`unused-template-child`).
- Every `bindTemplateCallback` matches a `$handler()` signal in `.blp` (two-way check).
- Every `pub const` property in `properties` is registered with `gobject.ext.registerProperties`, every `bind template.<prop>` exists on the Zig class or on a GType of its parent class chain, and `bidirectional` bindings target a writable property (with a setter or `privateFieldAccessor`).
- Inherited properties are resolved from the GObject introspection files (`*.gir`, located through `pkg-config --variable=girdir gobject-introspection-1.0`); when no GIR files are installed the check falls back to Zig-declared properties only.
- Blueprint files compile cleanly and pass configured `lint-rules`.

**How to fix:** Keep `Private`, `template_children`, `properties`, `classInit`, and the `.blp` file synchronized. Remove any `template_children` entry and `Private` field that can be replaced by a `bind template.<prop>` binding or is no longer read in Zig. When a child component needs the window state, bind the inherited parent property in `.blp` instead of writing the binding in Zig.

**Bad**

```blueprint
template $DshChrome: Adw.Bin {
  child: Gtk.Box box {
    visible: bind template.header-visible;  // not declared or inherited
  };
}
```

**Good**

```blueprint
template $DshWindow: Adw.ApplicationWindow {
  child: $dsh-adw-chrome {
    fullscreened: bind template.fullscreened;  // inherited from Gtk.Window
  };
}
```

**Bad**

```zig
const Private = struct {
    unused_label: ?*gtk.Label = null,
    remember: bool = false,
    pub var offset: c_int = 0;
};
const template_children = [_][:0]const u8{"unused_label"};

pub const properties = struct {
    // Missing setter: cannot be bound with `bidirectional` in .blp
    pub const remember = gobject.ext.defineProperty("remember", Self, bool, .{
        .accessor = gobject.ext.typedAccessor(Self, bool, .{ .getter = &getRemember }),
    });
};
```

**Good**

```zig
const Private = struct {
    remember: bool = false,
    pub var offset: c_int = 0;
};

pub const properties = struct {
    pub const remember = C.boolProperty("remember", "remember");
};

fn classInit(ptr: *anyopaque) callconv(.c) void {
    const class: *Class = @ptrCast(@alignCast(ptr));
    class.setTemplate("/ui/example.ui");
    gobject.ext.registerProperties(class, &.{properties.remember.impl});
    gobject.Object.virtual_methods.dispose.implement(class, &dispose);
}
```

---

## 6. Blueprint Translation Domains

**Rule IDs:** `missing-translation-domain`, `translation-domain-mismatch`

**What it checks:** Any `.blp` file containing translatable strings (`_()`) must declare `translation-domain "...";`, and all `.blp` templates must share the same domain name.

**How to fix:** Add `translation-domain "dsh-adw";` at the top of every `.blp` file that uses `_()`.

**Bad**

```blueprint
using Gtk 4.0;
using Adw 1;

template $dsh-adw-example: Adw.Bin {
  child: Label { label: _("Ready"); };
}
```

**Good**

```blueprint
using Gtk 4.0;
using Adw 1;
translation-domain "dsh-adw";

template $dsh-adw-example: Adw.Bin {
  child: Label { label: _("Ready"); };
}
```

---

## 7. Action Wiring (`unregistered-action`)

**What it checks:** Every action referenced under an application-owned prefix (`app.*`, `win.*`, or a widget `SimpleActionGroup` prefix such as `view.*` / `page.*`) in `activateAction*`, `setAccelsForAction`, or `.blp` `action-name` must have a matching `actions.add` or `gio.PropertyAction.new` registration.

**How to fix:** Register the missing action on the owning scope (`Application`, `Window`, or widget `SimpleActionGroup`), or fix the typo in the action name.

**Bad**

```zig
_ = gtk.Widget.activateAction(self.widget(), "win.relooad", null);
```

**Good**

```zig
actions.add(Self, self, map, .{ .name = "reload", .callback = &onReload });
_ = gtk.Widget.activateAction(self.widget(), "win.reload", null);
```

---

## 8. Ownership and Lifecycle Safety

**Rule IDs:** `consumed-variant-unref`, `singleton-signal-leak`, `startup-resource-order`

**What it checks:**

- **`consumed-variant-unref`**: Calling `.unref()` on a `GVariant` variable already passed to `gtk.Widget.activateActionVariant`, which consumes floating references.
- **`singleton-signal-leak`** (warning): Connecting to a singleton (`*getDefault()`) with `gobject.signalConnectData` instead of `gobject.signalConnectObject`.
- **`startup-resource-order`**: Registering `gio.Resource` after chaining up to `gio.Application.virtual_methods.startup.call` in `Application.startup`.

**How to fix:**

- Never `.unref()` a `GVariant` passed into `activateActionVariant`.
- Use `gobject.signalConnectObject` for singletons so handlers disconnect automatically when `self` disposes.
- Call `prepareResources` / `gio.resourcesRegister` before chaining up to the parent `startup`.

**Bad**

```zig
fn onToggle(w: *gtk.Widget) void {
    const val = glib.Variant.newString("dark");
    _ = gtk.Widget.activateActionVariant(w, "app.color-scheme", val);
    val.unref();
}

fn startup(self: *Self) callconv(.c) void {
    gio.Application.virtual_methods.startup.call(Class.parent, gobject.ext.as(Parent, self));
    _ = self.prepareResources() catch {};
}
```

**Good**

```zig
fn onToggle(w: *gtk.Widget) void {
    _ = gtk.Widget.activateActionVariant(w, "app.color-scheme", glib.Variant.newString("dark"));
}

fn startup(self: *Self) callconv(.c) void {
    _ = self.prepareResources() catch {};
    gio.Application.virtual_methods.startup.call(Class.parent, gobject.ext.as(Parent, self));
}
```

---

## 9. Wayland-only UI Verification

**Rule:** No `gtk-rules` check enforces this; reviewers and the [tests standard](../../../tests/AGENTS.md) do. Verify GTK behaviour on Wayland only, inside the private session that `just e2e --host` / `just e2e` starts. Do not add Xvfb, Xwayland, `xdotool`, `xwd`, `import`, `wmctrl`, or any other X11 tool to the repository, and never point a test at the session you are sitting in.

dsh-adw is a GTK4/libadwaita application. X11 changes metrics, input delivery, and screenshot authority, so an X11 result says nothing about what ships. The harness already provides what the X11 tools were standing in for:

- `tests/e2e/conftest.py` starts `gnome-shell --wayland --no-x11 --unsafe-mode`; `--unsafe-mode` is what lets the harness call `org.gnome.Shell.Screenshot` in that throwaway session.
- `tests/e2e/desktop.py` drives and inspects the session: `desktop.key` for input, `desktop.find` / `desktop.tree` for AT-SPI assertion, `desktop.screenshot(path)` for pixels.

**Bad**

```python
# A shell one-liner instead of a scenario: starts a second display stack,
# types into whatever has focus, and never touches the Wayland session.
subprocess.run("Xvfb :77 -screen 0 1024x768x24 &", shell=True)
env = {"DISPLAY": ":77", "GDK_BACKEND": "x11"}
app = Popen([binary, "--choose"], env=env)
subprocess.run(["xdotool", "key", "F1"])
subprocess.run(["import", "-window", "root", "about.png"])
```

```python
# Equally wrong, and worse: it photographs the developer's own desktop.
env = {"DISPLAY": ":0"}
Popen([binary], env=env)
subprocess.run(["import", "-window", "root", "about.png"])
```

**Good**

```python
"""Open the About dialog from the setup menu and with F1."""

import os
from subprocess import Popen

from desktop import Desktop, wait_for


def test_about_from_menu_and_f1(desktop: Desktop, app: Popen[bytes]):
    root = wait_for(desktop.application, "dsh-adw to register with AT-SPI")
    assert app.poll() is None
    wait_for(desktop.app_active, "dsh-adw to receive keyboard focus")

    desktop.key(0xFFBE)  # F1
    wait_for(lambda: desktop.find(root, "Details", "list item"), "About dialog")

    # Assert first, then keep the pixels for a human.
    assert desktop.find(root, "Report an Issue", "link")
    desktop.screenshot(f"{os.environ['E2E_LOGS']}/about.png")
```

Run it with `just e2e --host tests/e2e/cases/test_about.py`. Write screenshots under `$E2E_LOGS` or a cache directory the run keeps: the private session's `/tmp` and its log directory are removed when a run passes.
