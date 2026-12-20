set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Verify Zig, Blueprint, Python, TOML, YAML, shell, Dockerfile, and justfile formatting.
[linux]
format *args:
    @uv run --locked --project scripts/just -m dsh_just check format "$@"

# Lint Python sources and type-check the helper packages.
py *args:
    @uv run --locked --project scripts/just -m dsh_just check py "$@"

# Verify that the Flatpak dsh dependency matches the tarball installer version.
dsh-version *args:
    @uv run --locked --project scripts/just -m dsh_just check dsh-version "$@"

# Verify that the latest metainfo release entry matches build.zig.zon.
metainfo-version *args:
    @uv run --locked --project scripts/just -m dsh_just check metainfo-version "$@"

# Run Python checks, version checks, Zig build/test, and Flatpak build check.
static *args:
    @uv run --locked --project scripts/just -m dsh_just check static "$@"

# Run the repository structure and quality checker.
health *args:
    @uv run --locked --project scripts/just -m dsh_just check health "$@"
