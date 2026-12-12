set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Extract translatable strings and merge them into the native catalogs.
update *args:
    @uv run --locked --project scripts/just -m dsh_just i18n update "$@"

# Verify that the gettext template and catalogs are current and well formed.
check *args:
    @uv run --locked --project scripts/just -m dsh_just i18n check "$@"
