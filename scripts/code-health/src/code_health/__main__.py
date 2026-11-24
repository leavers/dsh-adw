"""Module entry point for `python -m code_health`."""

from code_health.cli import main  # pyright: ignore[reportMissingImports]

if __name__ == "__main__":
    raise SystemExit(main())
