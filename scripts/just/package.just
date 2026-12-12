set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"
set working-directory := "../.."

# Build deb, rpm, and pacman packages into dist/<format>/.
[linux]
build *args:
    @sh scripts/just/package/build.sh "$@"

# Build packages and verify the archive payloads without installing them.
[linux]
check *args:
    @sh scripts/just/package/check.sh "$@"

# Install each built package on its distribution and verify headless rendering.
[linux]
smoke *args:
    @sh scripts/just/package/smoke.sh "$@"
