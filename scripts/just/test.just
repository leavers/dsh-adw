set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Run Zig and Python unit tests across the repository.
unit-tests *args:
    @uv run --locked --project scripts/just -m dsh_just test unit-tests "$@"

# Run fast PR CI GUI/CLI tests in headless Weston/Mutter.
ci *args:
    @uv run --locked --project scripts/just -m dsh_just test ci "$@"

# Prepare offline GNOME E2E dependencies.
e2e-prepare *args:
    @uv run --locked --project scripts/just -m dsh_just test e2e-prepare "$@"

# Run GNOME end-to-end tests in an isolated Wayland session.
e2e *args:
    @uv run --locked --project scripts/just -m dsh_just test e2e "$@"

# Run the installed Flatpak image in a private headless session.
flatpak-smoke *args:
    @uv run --locked --project scripts/just -m dsh_just test flatpak-smoke "$@"

# Run dsh compatibility matrix integration tests.
matrix *args:
    @uv run --locked --project scripts/just -m dsh_just test matrix "$@"
