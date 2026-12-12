set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Compile and install the native binary into zig-out/.
build *args:
    @uv run --locked --project scripts/just -m dsh_just app build "$@"

# Build and run the application locally, as a Flatpak, or in a throwaway container.
run *args:
    @uv run --locked --project scripts/just -m dsh_just app run "$@"

# Remove build intermediates, installed artifacts, packages, and Flatpak build trees.
clean *args:
    @uv run --locked --project scripts/just -m dsh_just app clean "$@"
