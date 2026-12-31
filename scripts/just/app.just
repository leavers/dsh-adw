set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Compile and install the native binary into zig-out/.
build *args:
    @uv run --locked --project scripts/just -m just app build "$@"

# Build and run the application locally, as a Flatpak, or in a throwaway container.
run *args:
    @uv run --locked --project scripts/just -m just app run "$@"

# Launch an isolated, fast-starting demo instance for a named scenario.
demo *args:
    @uv run --locked --project scripts/just -m just app demo "$@"

# Remove build intermediates, installed artifacts, packages, and Flatpak build trees.
clean *args:
    @uv run --locked --project scripts/just -m just app clean "$@"
