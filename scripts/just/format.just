set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Format Zig, Blueprint, Python, TOML, YAML, shell, Dockerfile, and justfile sources.
[linux]
all *args:
    @uv run --locked --project scripts/just -m dsh_just format all "$@"

# Format all Zig sources.
zig *args:
    @uv run --locked --project scripts/just -m dsh_just format zig "$@"

# Format GTK Blueprint UI files.
blp *args:
    @uv run --locked --project scripts/just -m dsh_just format blp "$@"

# Format Python sources in the helper packages and E2E tests.
py *args:
    @uv run --locked --project scripts/just -m dsh_just format py "$@"

# Format Python project files and the code-health config.
toml *args:
    @uv run --locked --project scripts/just -m dsh_just format toml "$@"

# Format tracked YAML workflow and config files.
yaml *args:
    @uv run --locked --project scripts/just -m dsh_just format yaml "$@"

# Format shell scripts and Git hooks.
sh *args:
    @uv run --locked --project scripts/just -m dsh_just format sh "$@"

# Format the root justfile and all module files.
just *args:
    @uv run --locked --project scripts/just -m dsh_just format just "$@"

# Format the E2E and CI Dockerfiles.
dockerfile *args:
    @uv run --locked --project scripts/just -m dsh_just format dockerfile "$@"
