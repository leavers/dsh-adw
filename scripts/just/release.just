set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Bump the built-in dsh baseline and Flatpak pin to a verified stable/RC version.
bump-dsh *args:
    @python3 scripts/ci/compat_matrix.py bump "$@"
