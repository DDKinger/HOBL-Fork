# Copyright (c) Microsoft. All rights reserved.
# Licensed under the MIT license. See LICENSE file in the project root.

"""Exercise the non-login Mac launcher without running the Rust engine."""

import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SH = shutil.which("sh")
if os.name == "nt" and shutil.which("git"):
    git_sh = Path(shutil.which("git")).parents[1] / "bin" / "sh.exe"
    if git_sh.is_file():
        SH = str(git_sh)

# Use the real interpreter for the probe and venv, adapting only the Windows layout.
PYTHON = r'''#!/bin/sh
set -eu
if [ "${3:-}" = -m ]; then
    [ "$4" = venv ] && [ "$5" = --without-pip ] || exit 2
    "$TEST_PYTHON" "$@"
    if [ -f "$6/Scripts/python.exe" ]; then
        "$TEST_MKDIR" "$6/bin"
        printf '#!/bin/sh\nexec "%s/Scripts/python.exe" "$@"\n' "$6" > "$6/bin/python"
        "$TEST_CHMOD" +x "$6/bin/python"
    fi
    exit 0
fi
exec "$TEST_PYTHON" "$@"
'''

PYENV = r'''#!/bin/sh
printf '%s %s\n' "${PYENV_VERSION:-}" "$*" >> pyenv-calls
[ "${PYENV_VERSION:-}" = 3.12.10 ] && [ "$*" = "which python" ] || exit 2
printf '%s\n' "$HOME/runtime/python3"
'''


@unittest.skipUnless(SH, "requires a POSIX shell or Git for Windows")
class LauncherTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="hobl mac launcher ")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.venv = self.root / ".venvs" / ROOT.parent.name
        # Redirect absolute macOS paths into the fixture, even on a real Mac.
        launcher = (ROOT / "invoke.sh").read_text(encoding="utf-8")
        for prefix in ("/opt/homebrew", "/usr/local", "/usr/bin", "/usr/sbin"):
            launcher = launcher.replace(prefix + "/", "." + prefix + "/")
        (self.root / "invoke.sh").write_text(launcher, encoding="utf-8", newline="\n")
        (self.root / "build.py").write_text(
            "from pathlib import Path\nimport sys\n"
            "assert Path(sys.prefix).name == 'mac_rust_analyzer_build'\n"
            "print('engine:', sys.argv[1])\n", encoding="utf-8")

    def install(self, path, body):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(body, encoding="utf-8", newline="\n")
        file.chmod(0o755)

    def launch(self, phase="prep", *extra, arch=None, success=True):
        bootstrap = r'''
            export TEST_MKDIR="$(command -v mkdir)" TEST_CHMOD="$(command -v chmod)"
            export HOME="$PWD/home dir" PATH="$PWD/minimal"
            unset PYENV_ROOT PYENV_VERSION
            dirname() { printf '.\n'; }
            uname() { if [ "$1" = -s ]; then echo Darwin; else echo "$TEST_ARCH"; fi; }
            . "$0"
        '''
        env = dict(os.environ, TEST_PYTHON=sys.executable, TEST_ARCH=arch or platform.machine())
        for key in ("BASH_ENV", "ENV", "PYTHONHOME", "PYTHONPATH"):
            env.pop(key, None)
        result = subprocess.run(
            [SH, "-c", bootstrap, "./invoke.sh", phase, "rust_analyzer_build", ROOT.parent.name,
             "work", "data", "1.100.0", "16", "1", *extra],
            cwd=self.root, env=env, capture_output=True, text=True, timeout=30,
        )
        self.assertEqual(result.returncode == 0, success, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def test_pyenv_outside_path_only_queries_installed_pin(self):
        self.install("home dir/runtime/python3", PYTHON)
        for path in ("home dir/.pyenv/bin/pyenv", "opt/homebrew/bin/pyenv", "usr/local/bin/pyenv"):
            with self.subTest(path=path):
                self.install(path, PYENV)
                self.assertIn("engine: prep", self.launch())
                self.assertEqual((self.root / "pyenv-calls").read_text().splitlines(), ["3.12.10 which python"])
                (self.root / "pyenv-calls").unlink()
                (self.root / path).unlink()
                shutil.rmtree(self.venv)

    def test_shim_then_cached_venv_without_pyenv(self):
        self.install("home dir/.pyenv/shims/python3", PYTHON)
        self.assertIn("engine: prep", self.launch())
        (self.root / "home dir/.pyenv/shims/python3").unlink()
        self.assertIn("engine: run", self.launch("run", "--timing-mode", "diagnostic", "--loops", "1"))
        self.assertIn("engine: kill", self.launch("kill"))

    def test_incompatible_shim_falls_back_to_native_python3(self):
        self.install("home dir/.pyenv/shims/python3", "#!/bin/sh\nexit 1\n")
        self.install("minimal/python3", PYTHON)
        self.assertIn("engine: prep", self.launch())

    def test_missing_pyenv_pin_falls_back_to_homebrew_without_installing(self):
        self.install("home dir/.pyenv/bin/pyenv", PYENV)
        self.install("opt/homebrew/bin/python3", PYTHON)
        self.assertIn("engine: prep", self.launch())
        self.assertEqual((self.root / "pyenv-calls").read_text().splitlines(), ["3.12.10 which python"])

    def test_explicit_interpreter_is_authoritative_and_must_be_native(self):
        self.install("opt/homebrew/bin/python3", PYTHON)
        self.install("explicit python", PYTHON)
        self.assertIn("Explicit Python must be native",
                      self.launch("prep", "./explicit python", arch="other", success=False))
        self.assertFalse(self.venv.exists())
        self.assertIn("Python: ./explicit python", self.launch("prep", "./explicit python"))

    def test_missing_python_fails_prep_but_cleanup_is_a_noop(self):
        self.assertIn("No native", self.launch(success=False))
        self.assertIn("environment missing", self.launch("run", success=False))
        for phase in ("kill", "teardown"):
            self.assertNotIn("engine:", self.launch(phase))
        self.assertFalse(self.venv.exists())
