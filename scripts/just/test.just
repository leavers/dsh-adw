set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Prepare offline GNOME E2E dependencies.
e2e-prepare *args:
    @uv run --locked --project scripts/just -m dsh_just test e2e-prepare "$@"

# Run GNOME end-to-end tests in an isolated Wayland session.
e2e *args:
    @uv run --locked --project scripts/just -m dsh_just test e2e "$@"

# Run the installed Flatpak image in a private headless session.
flatpak-smoke *args:
    @uv run --locked --project scripts/just -m dsh_just test flatpak-smoke "$@"
