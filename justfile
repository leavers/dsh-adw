set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"

forward := '"$@"'

# List root commands.
[default]
default:
    @just --list

# Build the native binary into zig-out/bin.
build:
    zig build

# Build, then run the final artifact. `--target flatpak` builds and runs the image.
run *args:
    #!/bin/sh
    set -eu
    target=host
    while [ $# -gt 0 ]; do
        case "$1" in
        --target) target=${2:?--target needs host or flatpak}; shift 2 ;;
        --target=*) target=${1#--target=}; shift ;;
        *) target=$1; shift ;;
        esac
    done
    case "$target" in
    host)
        zig build
        zig-out/bin/dsh-adw
        ;;
    flatpak)
        cd flatpak
        flatpak run --command=sh org.flatpak.Builder -c "export FLATPAK_USER_DIR=~/.local/share/flatpak && cd $PWD && flatpak-builder --user --install --force-clean build-dir io.github.leavers.dsh-adw.yml"
        # `--force-clean` discards it next build, and `just format-check` walks it.
        rm -rf build-dir
        flatpak run io.github.leavers.dsh-adw
        ;;
    *)
        echo "unknown target: $target (expected host or flatpak)" >&2
        exit 2
        ;;
    esac

# Run the installed image in a private headless session, never on the user's desktop.
flatpak-check *args:
    sh scripts/flatpak-session.sh {{ forward }}

# Prepare offline GNOME E2E dependencies; pass --host for the local toolchain.
e2e-prepare *args:
    uv run --locked pytest --e2e-prepare {{ forward }}

# Run GNOME E2E tests; pass --host to run locally or --show to watch.
e2e *args:
    uv run --locked pytest {{ forward }}

# Remove build intermediates, the installed artifact, and the fetched dependency copy.
clean:
    rm -rf .zig-cache zig-out zig-pkg

# Worktree helpers below are interactive, for humans only; agents need worktree-remove.

# Example: just worktree-add feat/my-change
# Example: just worktree-add "修复登录页的布局问题"
# Create a worktree from the current local branch without fetching, then start the agent in it.
[unix]
worktree-add *args:
    uv run --locked --project scripts/just -m just worktree-add {{ forward }}

# Pick a worktree with fzf and enter it.
[unix]
worktree-switch:
    #!/bin/sh
    set -eu
    command -v fzf >/dev/null || { echo "worktree-switch needs fzf" >&2; exit 1; }
    dir=$(git worktree list --porcelain | sed -n 's/^worktree //p' | fzf --prompt='Git worktree> ' --height=40% --reverse) || exit 0
    [ -n "$dir" ] || exit 0
    if [ -t 0 ]; then
        cd "$dir"
        exec "${SHELL:-sh}" -i
    fi
    printf '%s\n' "$dir"

# Example: just worktree-remove feat/my-change
# Mark a worktree and its local branch for deletion; removal happens later.
[unix]
worktree-remove *args:
    uv run --locked --project scripts/just -m just worktree-remove {{ forward }}

# Run the repository structure checker with forwarded arguments.
code-health *args:
    uv run --project scripts/code-health --frozen code-health {{ forward }}

# Format Zig, Blueprint, Python, TOML, shell, and Dockerfile sources.
[linux]
[parallel]
format: format-zig format-blp format-py format-toml format-sh format-dockerfile

# Format all Zig sources.
format-zig:
    zig fmt --exclude .zig-cache --exclude zig-out --exclude zig-pkg --exclude flatpak/build-dir --exclude flatpak/.flatpak-builder --exclude scripts/just/.venv .

# Format GTK Blueprint UI files.
format-blp:
    git ls-files -z --cached --others --exclude-standard '*.blp' | xargs -0 -r blueprint-compiler format --fix

# Format Python sources in the helper packages and E2E tests.
format-py:
    uv run --locked ruff format tests
    uv run --locked --directory scripts/just ruff format
    uv run --project scripts/code-health --frozen ruff format scripts/code-health/src scripts/code-health/tests

# Format Python project files and the code-health config.
format-toml:
    tombi format --offline pyproject.toml scripts/just/pyproject.toml scripts/code-health/pyproject.toml code-health.toml

# Format shell scripts and Git hooks.
format-sh:
    shfmt -w -i 2 -ci scripts/install.sh scripts/i18n.sh scripts/flatpak-session.sh .githooks/pre-commit .githooks/pre-push

# Format the E2E Dockerfile.
format-dockerfile:
    dockerfmt --write tests/e2e/Dockerfile

# Check Zig, Blueprint, Python, TOML, shell, and Dockerfile formatting.
[linux]
format-check:
    #!/bin/sh
    set -eu
    failed=0
    zig fmt --check --exclude .zig-cache --exclude zig-out --exclude zig-pkg --exclude flatpak/build-dir --exclude flatpak/.flatpak-builder --exclude scripts/just/.venv . || failed=1
    git ls-files -z --cached --others --exclude-standard '*.blp' | xargs -0 -r blueprint-compiler format || failed=1
    uv run --locked ruff format --check tests || failed=1
    uv run --locked --directory scripts/just ruff format --check || failed=1
    uv run --project scripts/code-health --frozen ruff format --check scripts/code-health/src scripts/code-health/tests || failed=1
    tombi format --check --offline pyproject.toml scripts/just/pyproject.toml scripts/code-health/pyproject.toml code-health.toml || failed=1
    shfmt -d -i 2 -ci scripts/install.sh scripts/i18n.sh scripts/flatpak-session.sh .githooks/pre-commit .githooks/pre-push || failed=1
    dockerfmt --diff tests/e2e/Dockerfile || failed=1
    if [ "$failed" -ne 0 ]; then
        echo "Formatting check failed. Run 'just format' to format the files." >&2
        exit 1
    fi

# Lint Python sources and type-check the helper packages.
check-py:
    uv run --locked ruff check tests
    uv run --locked --directory scripts/just ruff check
    uv run --locked --directory scripts/just ty check
    uv run --project scripts/code-health --frozen ruff check scripts/code-health/src scripts/code-health/tests
    uv run --project scripts/code-health --frozen ty check scripts/code-health

# The image's dsh and the one the tarball installer fetches must not drift apart.
check-dsh-version:
    #!/bin/sh
    set -eu
    packaged=$(sed -n 's/.*"@deepseek-ai\/dsh": "\^\{0,1\}\([^"]*\)".*/\1/p' flatpak/package.json)
    fetched=$(sed -n 's/.*const dsh_version = "\([^"]*\)".*/\1/p' src/connect/builtin_dsh.zig)
    if [ -z "$packaged" ] || [ "$packaged" != "$fetched" ]; then
        echo "dsh version drift: package.json has '$packaged', builtin_dsh.zig has '$fetched'" >&2
        exit 1
    fi

# Run static checks across Python packages and Zig sources.
static-check: check-py check-dsh-version
    zig build
    zig build test
    zig build -Dflatpak=true --prefix /tmp/dsh-adw-flatpak-check

# Extract messages and merge them into the native catalogs.
i18n-update:
    sh scripts/i18n.sh update

# Verify the template and catalogs are current and well formed.
i18n-check:
    sh scripts/i18n.sh check
