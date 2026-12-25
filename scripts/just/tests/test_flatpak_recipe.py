"""Check Flatpak run arguments without invoking flatpak-builder."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


class FlatpakRunRecipe(unittest.TestCase):
    def test_shared_state_dir_offline_and_target_guard(self) -> None:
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
                        "dsh_just",
                        "app",
                        "run",
                        *args,
                    ],
                    cwd=ROOT,
                    env=env,
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                )

            state_dir = str(home / ".cache/dsh-adw/flatpak-builder")
            result = run("--target", "flatpak")
            self.assertEqual(result.returncode, 0, result.stderr)
            text = (base / "calls").read_text()
            self.assertIn(f"--state-dir '{state_dir}'", text)
            self.assertNotIn("--disable-download", text)
            self.assertTrue((home / ".cache/dsh-adw/flatpak-builder").is_dir())

            result = run("--target", "flatpak", "--offline")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("--disable-download", calls_log.read_text())

            result = run("--offline")
            self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
