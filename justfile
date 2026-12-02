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

# Build, then run the final artifact.
run: build
    zig-out/bin/dsh-adw

# The optional argument picks one format; it defaults to all of them.
# Example: just package rpm
# Build deb, rpm, and Arch Linux packages into dist/. Needs nfpm.
[linux]
package format="all":
    #!/bin/sh
    set -eu
    case $1 in
        all) formats="deb rpm archlinux" ;;
        # nfpm calls the third one archlinux; the container and the docs say pacman.
        pacman) formats=archlinux ;;
        deb | rpm | archlinux) formats=$1 ;;
        *)
            echo "unknown format: $1 (use all, deb, rpm, or pacman)" >&2
            exit 1
            ;;
    esac
    version=$(sed -n 's/^    \.version = "\(.*\)",$/\1/p' build.zig.zon)
    [ -n "$version" ] || { echo "cannot read .version from build.zig.zon" >&2; exit 1; }
    # Every version scheme marks a pre-release below the release and a post
    # release above it, with its own separator: `~rc.1` / `+post1` for deb and
    # rpm, `rc.1` / `.post1` for pacman. nfpm only rewrites the leading hyphen
    # to `~`, which inverts `-post1`, and drops a pre-release from .PKGINFO.
    deb_version=$(printf '%s\n' "$version" | sed 's/-post/+post/')
    arch_version=$(printf '%s\n' "$version" | sed -e 's/-\(alpha\|beta\|rc\)/\1/' -e 's/-post/.post/')
    # A clean tree every time: the install step only adds files, so a removed
    # icon or catalog would otherwise stay behind and still be packaged.
    rm -rf zig-out
    zig build -Dcpu=baseline -Doptimize=ReleaseSafe
    # The packages land outside zig-out, which the build above just wiped.
    rm -rf dist
    mkdir -p dist
    # nfpm writes whole seconds into the tar header but the fractional part into
    # .MTREE, and pacman compares the two, so every file reads as modified.
    # Pin one whole second for the whole archive, as reproducible builds do.
    SOURCE_DATE_EPOCH=$(find zig-out -type f -exec stat -c %Y {} + | sort -n | tail -1)
    export SOURCE_DATE_EPOCH
    for format in $formats; do
        case $format in
            archlinux) package_version=$arch_version ;;
            *) package_version=$deb_version ;;
        esac
        # uname -m rather than a variable: a prebuilt binary can only be packaged
        # for the machine that built it, so a separate label only lies.
        DSH_ADW_VERSION=$package_version DSH_ADW_PKG_ARCH=$(uname -m) \
            nfpm package -p $format -t dist -f packaging/nfpm.yaml
    done

# Takes the same format argument as `package`.
# Verify the install tree and the archives made from it, without installing.
[linux]
package-check format="all": (package format)
    #!/bin/sh
    set -eu
    cd zig-out
    case $1 in
        all) formats="deb rpm archlinux" ;;
        pacman) formats=archlinux ;;
        deb | rpm | archlinux) formats=$1 ;;
        *)
            echo "unknown format: $1 (use all, deb, rpm, or pacman)" >&2
            exit 1
            ;;
    esac
    deb=""
    rpm=""
    arch=""
    for want in $formats; do
        case $want in
            deb) deb=$(set -- ../dist/*.deb && echo "$1") ;;
            rpm) rpm=$(set -- ../dist/*.rpm && echo "$1") ;;
            archlinux) arch=$(set -- ../dist/*.pkg.tar.zst && echo "$1") ;;
        esac
    done
    for package in $deb $rpm $arch; do
        [ -s "$package" ] || { echo "$package is missing or empty" >&2; exit 1; }
    done
    # The install tree is shared, so asserting it once covers all three archives.
    for path in \
        bin/dsh-adw \
        share/applications/io.github.leavers.dsh-adw.desktop \
        share/glib-2.0/schemas/io.github.leavers.dsh-adw.gschema.xml \
        share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw.svg \
        share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw-tray-symbolic.svg \
        share/locale/en/LC_MESSAGES/dsh-adw.mo \
        share/locale/zh_CN/LC_MESSAGES/dsh-adw.mo; do
        [ -f "$path" ] || { echo "$path is missing from the install tree" >&2; exit 1; }
    done
    # The compiled schema covers every schema on the system and is unowned, so
    # it must stay out of the archives even though the build leaves it in the
    # install tree for `just run`.
    if [ -n "$arch" ]; then
        tar -tf "$arch" | grep -q gschemas.compiled && { echo "$arch ships the compiled schema" >&2; exit 1; }
    fi
    if [ -n "$deb" ]; then
        ar p "$deb" data.tar.gz | tar -tzf - | grep -q gschemas.compiled && {
            echo "$deb ships the compiled schema" >&2
            exit 1
        }
    fi
    if [ -n "$rpm" ] && command -v rpm >/dev/null; then
        rpm -qlp "$rpm" | grep -q gschemas.compiled && { echo "$rpm ships the compiled schema" >&2; exit 1; }
    fi
    # The install tree is shared, but its mapping into each archive is not.
    # rpm is absent on an Arch host, where the recipe also runs.
    if [ -n "$arch" ]; then
        tar -tf "$arch" | grep -qx usr/bin/dsh-adw || { echo "$arch lacks the binary" >&2; exit 1; }
        tar -tf "$arch" | grep -qx usr/share/applications/io.github.leavers.dsh-adw.desktop || {
            echo "$arch put the desktop entry in the wrong place" >&2
            exit 1
        }
    fi
    if [ -n "$deb" ]; then
        ar p "$deb" data.tar.gz | tar -tzf - | grep -qx ./usr/bin/dsh-adw || {
            echo "$deb lacks the binary" >&2
            exit 1
        }
    fi
    if [ -n "$rpm" ] && command -v rpm >/dev/null; then
        rpm -qlp "$rpm" | grep -qx /usr/bin/dsh-adw || { echo "$rpm lacks the binary" >&2; exit 1; }
        rpm -qlp "$rpm" | grep -qx /usr/share/applications/io.github.leavers.dsh-adw.desktop || {
            echo "$rpm put the desktop entry in the wrong place" >&2
            exit 1
        }
    fi
    ls ../dist

# Install each package in its distribution's container and start it headless.
# Slow, so packaging.yml runs it on dispatch only.
[linux]
package-smoke:
    sh packaging/smoke.sh

# Prepare offline GNOME E2E dependencies; pass --host for the local toolchain.
e2e-prepare *args:
    uv run --locked pytest --e2e-prepare {{ forward }}

# Run GNOME E2E tests; pass --host to run locally or --show to watch.
e2e *args:
    uv run --locked pytest {{ forward }}

# Remove build intermediates, the installed artifact, the packages, and the fetched dependency copy.
clean:
    rm -rf .zig-cache zig-out zig-pkg dist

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
    zig fmt --exclude .zig-cache --exclude zig-out --exclude zig-pkg --exclude scripts/just/.venv .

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
    shfmt -w -i 2 -ci scripts/install.sh scripts/i18n.sh packaging/smoke.sh .githooks/pre-commit .githooks/pre-push

# Format the E2E Dockerfile.
format-dockerfile:
    dockerfmt --write tests/e2e/Dockerfile

# Check Zig, Blueprint, Python, TOML, shell, and Dockerfile formatting.
[linux]
format-check:
    #!/bin/sh
    set -eu
    failed=0
    zig fmt --check --exclude .zig-cache --exclude zig-out --exclude zig-pkg --exclude scripts/just/.venv . || failed=1
    git ls-files -z --cached --others --exclude-standard '*.blp' | xargs -0 -r blueprint-compiler format || failed=1
    uv run --locked ruff format --check tests || failed=1
    uv run --locked --directory scripts/just ruff format --check || failed=1
    uv run --project scripts/code-health --frozen ruff format --check scripts/code-health/src scripts/code-health/tests || failed=1
    tombi format --check --offline pyproject.toml scripts/just/pyproject.toml scripts/code-health/pyproject.toml code-health.toml || failed=1
    shfmt -d -i 2 -ci scripts/install.sh scripts/i18n.sh packaging/smoke.sh .githooks/pre-commit .githooks/pre-push || failed=1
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

# Run static checks across Python packages and Zig sources.
static-check: check-py
    zig build
    zig build test

# Extract messages and merge them into the native catalogs.
i18n-update:
    sh scripts/i18n.sh update

# Verify the template and catalogs are current and well formed.
i18n-check:
    sh scripts/i18n.sh check
