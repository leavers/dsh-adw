"""Check Flatpak run arguments without invoking flatpak-builder."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


class FlatpakRunRecipe(unittest.TestCase):
    def test_offline_flag_and_target_guard(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            home = base / "home"
            fake_bin = base / "bin"
            (home / ".local/share/flatpak").mkdir(parents=True)
            fake_bin.mkdir()
            fake_flatpak = fake_bin / "flatpak"
            calls_log = base / "calls"
            fake_flatpak.write_text(
                "#!/bin/sh\n"
                'for a in "$@"; do printf \'%s\\n\' "$a"; done >> "'
                + str(calls_log)
                + '"\n'
            )
            # Log the temporary manifest too, since the recipe unlinks it
            # once flatpak exits.
            fake_flatpak.write_text(
                "#!/bin/sh\n"
                'for a in "$@"; do printf \'%s\\n\' "$a"; done >> "'
                + str(calls_log)
                + '"\n'
                'case " $* " in\n'
                '  *" -c "*)\n'
                '    for last in "$@"; do :; done\n'
                "    mf=${last##* }\n"
                '    cat "'
                + str(ROOT)
                + '/flatpak/$mf" >> "'
                + str(calls_log)
                + '" 2>/dev/null || true\n'
                "    ;;\n"
                "esac\n"
            )
            fake_flatpak.chmod(0o755)
            env = {
                **os.environ,
                "HOME": str(home),
                "PATH": f"{fake_bin}:{os.environ['PATH']}",
            }

            def run(*args: str) -> subprocess.CompletedProcess[bytes]:
                return subprocess.run(
                    [
                        "uv",
                        "run",
                        "--locked",
                        "--project",
                        "scripts/just",
                        "-m",
                        "just",
                        "app",
                        "run",
                        *args,
                    ],
                    cwd=ROOT,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                )

            result = run("--target", "flatpak")
            self.assertEqual(result.returncode, 0, result.stderr)
            text = (base / "calls").read_text()
            self.assertIn("flatpak-builder --user --install --force-clean ", text)
            self.assertNotIn("--disable-download", text)
            self.assertIn("--bind-mount=/run/zig-global=", text)
            self.assertIn("ZIG_LOCAL_CACHE_DIR: /run/zig-local", text)

            result = run("--target", "flatpak", "--offline")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("--disable-download", calls_log.read_text())

            result = run("--offline")
            self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
