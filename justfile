set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"

forward := '"$@"'
biome := './node_modules/.bin/biome'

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
        # FLATPAK_BINARY=flatpak: the builder's /app/bin/flatpak would be baked
        # into the exported desktop entry, where no host PATH can resolve it.
        flatpak run --env=FLATPAK_BINARY=flatpak --command=sh org.flatpak.Builder -c "export FLATPAK_USER_DIR=~/.local/share/flatpak && cd $PWD && flatpak-builder --user --install --force-clean build-dir io.github.leavers.dsh-adw.yml"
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

# The targets say which formats to build; they are required.
# Example: just package deb
# Example: just package deb rpm --runtime podman
# Build deb, rpm, and pacman packages into dist/<format>/.
[linux]
package *args:
    #!/bin/sh
    set -eu
    targets=""
    runtime=auto
    while [ $# -gt 0 ]; do
        case $1 in
            --runtime)
                [ $# -ge 2 ] || { echo "--runtime needs a value" >&2; exit 1; }
                runtime=$2
                shift 2
                ;;
            --runtime=*)
                runtime=${1#--runtime=}
                shift
                ;;
            -*)
                echo "unknown option: $1" >&2
                exit 1
                ;;
            *)
                targets="$targets $1"
                shift
                ;;
        esac
    done
    [ -n "$targets" ] || {
        echo "usage: just package <deb|rpm|pacman|all>... [--runtime auto|host|podman]" >&2
        exit 1
    }
    case $runtime in
        auto | host | podman) ;;
        *)
            echo "unknown runtime: $runtime (use auto, host, or podman)" >&2
            exit 1
            ;;
    esac
    formats=""
    for target in $targets; do
        case $target in
            all) formats="$formats deb rpm pacman" ;;
            deb | rpm | pacman) formats="$formats $target" ;;
            *)
                echo "unknown target: $target (use deb, rpm, pacman, or all)" >&2
                exit 1
                ;;
        esac
    done
    # auto keeps the whole run on one side: a host missing one tool would
    # otherwise build two formats there and the third somewhere else.
    if [ "$runtime" = auto ]; then
        runtime=host
        for format in $formats; do
            case $format in
                deb) tool=dpkg-deb ;;
                rpm) tool=rpmbuild ;;
                pacman) tool=makepkg ;;
            esac
            command -v $tool >/dev/null || runtime=podman
        done
    fi
    if [ "$runtime" = host ]; then
        for format in $formats; do
            case $format in
                deb) tool=dpkg-deb ;;
                rpm) tool=rpmbuild ;;
                pacman) tool=makepkg ;;
            esac
            command -v $tool >/dev/null || {
                echo "$tool is not installed; pass --runtime podman" >&2
                exit 1
            }
        done
    fi
    # A clean tree every time: the install step only adds files, so a removed
    # icon or catalog would otherwise stay behind and still be packaged.
    rm -rf zig-out dist
    zig build -Dcpu=baseline -Doptimize=ReleaseSafe
    mkdir -p dist
    for format in $formats; do
        out=dist/$format
        if [ "$runtime" = host ]; then
            sh ci/build-$format.sh zig-out "$out"
            continue
        fi
        # Each script needs the tool of its own distribution's package manager,
        # so the container is chosen per format rather than once for the run.
        case $format in
            deb)
                image=registry.fedoraproject.org/fedora:42
                # Rootless podman maps the container's root onto the host user,
                # so the archives come back owned by them.
                setup='dnf -y -q install dpkg binutils'
                build='sh ci/build-deb.sh zig-out /dist/deb'
                ;;
            rpm)
                image=registry.fedoraproject.org/fedora:42
                setup='dnf -y -q install rpm-build binutils cpio'
                build='sh ci/build-rpm.sh zig-out /dist/rpm'
                ;;
            pacman)
                image=archlinux:base
                # makepkg refuses to run as root, so the container starts as
                # root to install fakeroot, then hands a copy of the tree to a
                # normal user. /dist has to be theirs too, or the staging
                # directory root just created cannot be cleaned up.
                setup='pacman -Syu --noconfirm -q fakeroot && useradd -m builder &&
                    cp -a /src /tmp/src && chown -R builder /tmp/src /dist'
                build='su builder -c "sh /tmp/src/ci/build-pacman.sh /tmp/src/zig-out /dist/pacman"; chown -R 0:0 /dist'
                ;;
        esac
        podman run --rm \
            -e HOME=/tmp \
            -e "DSH_ADW_CN_MIRROR=${DSH_ADW_CN_MIRROR:-}" \
            -v "$PWD:/src:ro" \
            -v "$PWD/dist:/dist" \
            -w /src \
            "$image" \
            sh -c "sh /src/ci/cn-mirror.sh apply; $setup; sh /src/ci/cn-mirror.sh restore; $build"
    done
    ls -l dist/*

# Takes the same targets and --runtime arguments as `package`.
# Verify the archives without installing them; always builds first.
[linux]
package-check *args:
    #!/bin/sh
    set -eu
    # Not a dependency: `(package args)` joins the variadic arguments into one,
    # so `--runtime` would arrive glued to the targets.
    just --justfile "{{ justfile() }}" package "$@"
    formats=""
    while [ $# -gt 0 ]; do
        case $1 in
            --runtime) shift 2 ;;
            --runtime=*) shift ;;
            all) formats="$formats deb rpm pacman"; shift ;;
            deb | rpm | pacman)
                formats="$formats $1"
                shift
                ;;
            *) shift ;;
        esac
    done
    [ -n "$formats" ] || formats="deb rpm pacman"
    # The three archives list their contents differently; strip the prefix each
    # one uses so the paths compare against one list.
    list() {
        case $1 in
            *.deb) ar p "$1" data.tar.xz | tar -tJf - | sed 's|^\./||' ;;
            *.rpm)
                if command -v rpm >/dev/null; then
                    rpm -qlp "$1" | sed 's|^/||'
                else
                    bsdtar -tf "$1" | sed 's|^\./||'
                fi
                ;;
            *) tar -tf "$1" ;;
        esac
    }
    for format in $formats; do
        case $format in
            deb) pattern='dsh-adw_*.deb' ;;
            rpm) pattern='dsh-adw-*.rpm' ;;
            pacman) pattern='dsh-adw-*.pkg.tar.zst' ;;
        esac
        set -- dist/$format/$pattern
        [ -s "$1" ] || {
            echo "dist/$format/$pattern is missing or empty" >&2
            exit 1
        }
        files=$(list "$1")
        for path in \
            usr/bin/dsh-adw \
            usr/share/applications/io.github.leavers.dsh-adw.desktop \
            usr/share/glib-2.0/schemas/io.github.leavers.dsh-adw.gschema.xml \
            usr/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw.svg \
            usr/share/icons/hicolor/scalable/apps/io.github.leavers.dsh-adw-tray-symbolic.svg \
            usr/share/metainfo/io.github.leavers.dsh-adw.metainfo.xml \
            usr/share/locale/en/LC_MESSAGES/dsh-adw.mo \
            usr/share/locale/zh_CN/LC_MESSAGES/dsh-adw.mo; do
            printf '%s\n' "$files" | grep -qx "$path" || {
                echo "$1 lacks $path" >&2
                exit 1
            }
        done
        # The compiled schema covers every schema on the system and is unowned.
        if printf '%s\n' "$files" | grep -q gschemas.compiled; then
            echo "$1 ships the compiled schema" >&2
            exit 1
        fi
        echo "$1 ok"
    done

# Install each package on its distribution and render the built-in page there.
# Slow, so package-smoke.yml runs it on pull requests only.
[linux]
package-smoke:
    sh ci/smoke.sh

# Open a dsh-adw window from a throwaway Ubuntu or Fedora container.
# Examples: just try
# just try fedora --image registry.fedoraproject.org/fedora:45
[linux]
try *args:
    sh ci/manual-session.sh {{ forward }}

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

# Format Zig, Blueprint, Python, TOML, YAML, shell, Dockerfile, and just sources.
[linux]
[parallel]
format: format-zig format-blp format-py format-toml format-yaml format-sh format-dockerfile format-just

# Format all Zig sources.
format-zig:
    zig fmt --exclude .zig-cache --exclude zig-out --exclude zig-pkg --exclude flatpak/build-dir --exclude flatpak/.flatpak-builder --exclude scripts/just/.venv .

# Format GTK Blueprint UI files.
format-blp:
    git ls-files -z --cached --others --exclude-standard '*.blp' | xargs -0 -r blueprint-compiler format --fix

# Format Python sources in the helper packages and E2E tests.
format-py:
    uv run --locked ruff format tests ci/smoke
    uv run --locked --directory scripts/just ruff format
    uv run --project scripts/code-health --frozen ruff format scripts/code-health/src scripts/code-health/tests

# Format Python project files and the code-health config.
format-toml:
    tombi format --offline pyproject.toml scripts/just/pyproject.toml scripts/code-health/pyproject.toml code-health.toml

# Format every tracked YAML file. Local only: prefers YAML over the flatpak
# manifest's line breaks, so it must not rewrite that file in CI. `pnpm install`
# once puts biome in node_modules, keeping the checkout free of a global tool.
format-yaml:
    {{ biome }} format --write $(git ls-files --cached --others --exclude-standard '*.yml' '*.yaml')

# Format shell scripts and Git hooks.
format-sh:
    shfmt -w -i 2 -ci scripts/install.sh scripts/i18n.sh scripts/flatpak-session.sh ci/*.sh .githooks/pre-commit .githooks/pre-push

# Format the justfile. shfmt cannot: it parses a recipe body as shell.
format-just:
    just --fmt

# Format the E2E and CI Dockerfiles.
format-dockerfile:
    dockerfmt --write tests/e2e/Dockerfile ci/fedora.Dockerfile

# Check Zig, Blueprint, Python, TOML, YAML, shell, and Dockerfile formatting.
[linux]
format-check:
    #!/bin/sh
    set -eu
    failed=0
    zig fmt --check --exclude .zig-cache --exclude zig-out --exclude zig-pkg --exclude flatpak/build-dir --exclude flatpak/.flatpak-builder --exclude scripts/just/.venv . || failed=1
    git ls-files -z --cached --others --exclude-standard '*.blp' | xargs -0 -r blueprint-compiler format || failed=1
    uv run --locked ruff format --check tests ci/smoke || failed=1
    uv run --locked --directory scripts/just ruff format --check || failed=1
    uv run --project scripts/code-health --frozen ruff format --check scripts/code-health/src scripts/code-health/tests || failed=1
    tombi format --check --offline pyproject.toml scripts/just/pyproject.toml scripts/code-health/pyproject.toml code-health.toml || failed=1
    {{ biome }} format $(git ls-files --cached --others --exclude-standard '*.yml' '*.yaml') || failed=1
    shfmt -d -i 2 -ci scripts/install.sh scripts/i18n.sh scripts/flatpak-session.sh ci/*.sh .githooks/pre-commit .githooks/pre-push || failed=1
    dockerfmt --diff tests/e2e/Dockerfile ci/fedora.Dockerfile || failed=1
    just --fmt --check || failed=1
    if [ "$failed" -ne 0 ]; then
        echo "Formatting check failed. Run 'just format' to format the files." >&2
        exit 1
    fi

# Lint Python sources and type-check the helper packages.
check-py:
    uv run --locked ruff check tests ci/smoke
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
