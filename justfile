set shell := ["sh", "-eu", "-c"]
set positional-arguments
set dotenv-load
set dotenv-filename := ".agents/local/.env"

mod app 'scripts/just/app.just'
mod check 'scripts/just/check.just'
mod format 'scripts/just/format.just'
mod i18n 'scripts/just/i18n.just'
mod package 'scripts/just/package.just'
mod release 'scripts/just/release.just'
mod test 'scripts/just/test.just'
mod worktree 'scripts/just/worktree.just'

# List all available commands across modules.
[default]
default:
    @just --list --list-submodules
