# code-health

A structural checker for a repository. The tool never modifies the tree it checks.

## Requirements

- Python 3.15 and uv. Git is only needed for `--base`/`--head`. Checks run in a process pool by default; set `CODE_HEALTH_SERIAL=1` to force serial execution.

```bash
uv sync --project scripts/code-health --frozen
```

## Commands

| Command                   | What it checks                                                        |
| ------------------------- | --------------------------------------------------------------------- |
| `check`                   | All checks, or the checks selected by `--metrics`                     |
| `readability`             | Function/file/scope size, cognitive complexity, nesting, parameters   |
| `parameter-sanity`        | Confusing same-type positions and narrow required option values      |
| `code-growth`             | Function growth over Git history; skipped without a Git range         |
| `comment-coverage`        | Documentation comments on changed declarations                        |
| `duplication`             | Duplicate code blocks compared across the whole tree                  |
| `directory-structure`     | Code-file count and single-file subdirectories                        |
| `document-quality`        | README length/growth and Markdown link validity                       |
| `dependency-direction`    | Import direction and cross-directory dependency cycles                |
| `gtk-rules`               | GTK/GObject component rules, Blueprint sync, and lifetimes            |

`--metrics` only works with `check` and may be repeated:

```bash
code-health check \
  --metrics readability \
  --metrics dependency-direction
```

## Options

| Option           | Default      | Meaning                                                       |
| ---------------- | ------------ | ------------------------------------------------------------- |
| `PATH`           | current dir  | Tree to check; does not change where the config is read       |
| `--base REV`     | none         | Check changes after this commit                               |
| `--head REV`     | none         | Check this commit alone, or use it as the right boundary      |
| `--metrics NAME` | all          | Limit `check` to these checks; repeats are deduplicated       |
| `--output FILE`  | stdout       | Write to this file; one target per run, no Markdown output    |
| `--format json`  | human text   | Emit JSON; only `json` is supported today                     |
| `-h`, `--help`   | —            | Print help and exit 0                                         |

### Ranges

| Arguments            | Checked set                                                     |
| -------------------- | --------------------------------------------------------------- |
| none                 | Current full tree; no Git required, historical issues are `introduced` |
| `--base X`           | `(X, working tree]`, including uncommitted changes              |
| `--head Y`           | `(Y^, Y]`; a root commit uses the empty tree as its parent      |
| `--base X --head Y`  | `(X, Y]`, left-open and right-closed                            |

`REV` is resolved like Git: commit SHA prefixes, branch names, `HEAD~1`, and so on. An unknown revision is an error. When both boundaries are given, base must be an ancestor of head; with only `--base`, a non-ancestor base is allowed. `gtk-rules` does not shrink with the range: it always scans the current full tree.

Without a range, `PATH` is walked directly through the filesystem. The result does not depend on Git history or tracked state.

## Output

```bash
code-health check --base main --head HEAD --format json --output /tmp/report.json
```

Exit codes:

| Code | Meaning                                                              |
| ---- | -------------------------------------------------------------------- |
| `0`  | Completed with no findings that require action                       |
| `1`  | An issue or blocking candidate was found                              |
| `2`  | Usage, configuration, Git revision, I/O, or worker error             |
| `4`  | Parse coverage is incomplete                                        |

## Configuration

The tool looks for `code-health.toml` in the **working directory**, not in parent directories or in `PATH`. If absent, built-in defaults apply. If present, listed values override defaults, unknown sections or keys are errors, and underscores and hyphens are equivalent in key names.

See [docs/configuration.md](docs/configuration.md) for a full example and the semantics of `excludes`.

## Checks

### parameter-sanity

Checks declarations in `[parameter-sanity].includes` across the complete current tree. It reports at least three fixed positional parameters with the same explicit type when each value flows directly into a different named object, dictionary, or struct field. It skips variadic, keyword-only, defaulted, symmetric, arithmetic, indexing, forwarding, externally constrained, and ambiguous cases. Python findings should use keyword-only parameters. TypeScript findings should use an options object. Zig findings should use an options struct.

It also reports a typed `bool`, integer, or string parameter when one small `if` guard is its only use and every one of at least two statically resolved direct calls passes the same literal. Calls with variables, expressions, omitted arguments, inconsistent literals, unresolved bindings, or public API declarations are skipped. Findings are blocking candidates, including existing findings in a Git-range scan.

```toml
[parameter-sanity]
includes = ["src/**/*.zig"]
excludes = ["src/generated/**"]
```

### readability

In range mode only changed files are measured; in full mode every code file is measured. Thresholds live in `[readability]`. Cognitive complexity is a tree-sitter approximation, not Biome's original metric.

Scope sizes use `max-if-branch-lines`, `max-switch-branch-lines`, `max-loop-lines`, and `max-handler-lines`. The comparison uses `>`, and only non-empty, non-comment lines count. Nested scopes are checked independently. New or larger violations are reported in range mode.

Add a comment on the scope's first line or the line immediately above it:

```ts
if (condition) { // code-health:scope-off
```

- `code-health:scope-off` skips scope-size checks for this scope and its nested scopes.
- `code-health:scope-on` restores checking inside an inherited ignore range.

### code-growth

Uses `[code-growth]` thresholds and Git history to count function growth events. Without a range it passes silently. `--base` compares to the working tree, while `--head` compares to that commit's parent.

### comment-coverage

Range mode reports only new or worsened undocumented declarations in changed files. Full mode has no base to compare, so every current undocumented declaration is marked `introduced`. Zig functions and types local to a test use a plain `//` comment on the adjacent line because Zig does not allow `///` there. Module-level types, members, and methods still require documentation comments.

### duplication

Compares normalized code lines across the whole checked tree; any hit is `introduced`. The default threshold is 6 lines, configured by `[duplication]`. See [docs/duplication.md](docs/duplication.md) for the ignore list, range exemptions, and window matching. The check does not rename tokens or model scope boundaries; confirm hits manually before merging.

### directory-structure

Checks the directories touched by the checked set. A full scan checks every directory; a range scan checks only directories touched by changes. Existing violations are notes; newly introduced or worsened violations become candidates. Directories in `excludes` skip both checks; files in `ignored-files` do not count as code files.

### document-quality

Checks the Markdown files in the checked set. A full scan checks README length and link validity and does not report historical growth; a range scan additionally compares README growth against base.

### dependency-direction

Builds a file-level import graph for the checked tree and compares only strongly connected components in head and base. A new cycle is a blocker; cycles already present in base are not reported. `ignore-cycles` matches a substring of the cycle text and skips a hit. The current implementation does not report notes and does not detect a new edge into an existing cycle. Python parsing supports relative and absolute package imports; Zig parsing supports local and ancestor `@import`; TS/JS only parses relative paths.

### gtk-rules

Checks GTK/GObject component rules, Blueprint templates, boundaries, and ownership/lifecycle rules. The config section is `[gtk-rules]`; the command is `code-health gtk-rules [PATH]`, and `check` includes it automatically. See [docs/gtk-rules.md](docs/gtk-rules.md) for rule definitions and refactoring examples.

- `includes` selects the files handled by this check. The file extension chooses the rule set for Zig and `.blp` files. Blueprint files are compiled once with `blueprint-compiler batch-compile` and skipped with a note if the compiler is missing.
- `forbid` is an exact Zig callee-name list enforced across every included Zig file (no file-wide bypass).
- `lint-rules` runs allowlisted `blueprint-compiler lint -r <rule>` checks; `ignore-rules` suppresses specific `rule_id` or `rule_id:path` findings.
- `severity = "warning"` prints `[warning]` and does not fail the command; the default `blocker` exits 1.
- The implementation lives in `src/code_health/checks/gtk_rules/`. For a new check, create a directory with the same name as the command; its `check.py` exposes `invoke(context) -> CheckResult`, and its `__init__.py` re-exports it with `from . import check` and `invoke = check.invoke`. `dimensions.py` only scans subdirectories that also contain `__init__.py`.

## Development checks

```bash
uv run --project scripts/code-health --frozen \
  ruff check scripts/code-health/{src,tests}
uv run --project scripts/code-health --frozen \
  ty check scripts/code-health
uv run --project scripts/code-health --frozen \
  pytest -q scripts/code-health/tests
```

## Limits

The tool checks structure and documentation. It does not prove that a design is sound, that tests cover behavior, or that a change is correct, and it does not replace review. `gtk-rules` relies on AST and Blueprint pattern matching rather than full Zig semantic compilation.
