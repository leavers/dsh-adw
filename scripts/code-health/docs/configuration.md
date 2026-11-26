# code-health configuration

The tool looks for `code-health.toml` in the **working directory**; it does not search parent directories or the directory named by `PATH`.

- If the file is absent, built-in defaults apply.
- If the file exists, listed values override defaults and missing keys keep their defaults.
- Underscores and hyphens are equivalent in key names; hyphens are canonical.
- An unknown section or key is an error.

## Runtime choice

Projects require Python `>=3.15`, and `.python-version` pins `3.15` (not free-threaded). `3.14t` and `3.15t` also run, but `tree-sitter` re-enables the GIL when loaded, so free-threading does not add thread parallelism; the parallel speedup comes from `ProcessPoolExecutor`. `3.13t` cannot install `tree-sitter-language-pack`. Free-threaded `tree-sitter` has no prebuilt wheel, so the first install may need a C and Rust toolchain.

Full example:

```toml
[readability]
max-function-lines = 80
max-file-nonblank-lines = 1000
max-cognitive-complexity = 15
max-nesting-depth = 3
max-parameters = 4
max-if-branch-lines = 25
max-switch-branch-lines = 15
max-loop-lines = 25
max-handler-lines = 25
excludes = []

[code-growth]
min-function-lines = 100
growth-events = 3
growth-lines = 25
growth-ratio = 0.10
large-function-lines = 80
large-growth-ratio = 0.25
reset-ratio = 0.30
reset-lines = 100
excludes = []

[comment-coverage]
excludes = []

[directory-structure]
max-code-files = 6
# File names that do not count as code files; syntax is the same as .gitignore.
ignored-files = ["README.md", "AGENTS.md", "package.json", "pyproject.toml"]
# Directory-level gitignore patterns; skip directory file counts and single-file-subdirectory checks.
excludes = ["src/platform/linux/smoke/canvas/"]

[document-quality]
max-readme-units = 2000
excludes = []

[dependency-direction]
ignore-cycles = []
excludes = []

[gtk-rules]
scope = ["src/platform/linux/**/*.zig"]
ui-scope = ["src/ui/*.blp"]
forbid = ["gtk.Button.new", "gtk.ListBoxRow.new"]
exclude = []
lint-rules = []
ignore-rules = []
severity = "blocker"
canonical = "Create a GObject subclass with template.defineClass; put layout in ui/*.blp."
refactor = "Move the widget tree into a component, or communicate via actions/signals."

[common]
# Paths excluded during file discovery; same syntax as the other `excludes` lists.
excludes = [".git/", "node_modules/"]
```

`[common].excludes`, `[directory-structure].ignored-files`, and each dimension's `excludes` use the same gitignore syntax: a pattern without a slash matches a file name at any depth; a pattern with a slash matches a path relative to the check root (the root is `PATH` for a full scan); a leading `/` anchors at that root; `*`, `**`, `?`, character classes, and `!` negation are supported. A directory match also excludes everything below it; for example, `*.pdf` skips every PDF. `.git`, `node_modules`, `.venv`, and `.cache/code-health` are always skipped. During a full scan, directories matched by `[common].excludes` are skipped by default; if the list contains a `!` negation, filtering becomes item-by-item so those files can be re-included. A dimension's own `excludes` does not participate in that step.

The field semantics of `[gtk-rules]` are described in the [gtk-rules section of the code-health README](../README.md#gtk-rules) and in [docs/gtk-rules.md](gtk-rules.md).
