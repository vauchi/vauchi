# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""@internal — setup and session discovery cover every component clone."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
COMPONENTS = (
    "android-display", "android-hw", "apple-display", "apple-hw", "cli-display",
    "gtk-display", "linux-app", "linux-hw", "qt-display", "tui-display",
    "windows-app", "windows-display", "windows-hw",
    "future-app", "future-hw", "future-display",
)
GIT_STUB = """#!/bin/sh
printf '%s\\n' "$*" >> "$GIT_COMMANDS"
if [ "$1" = clone ]; then
    for destination in "$@"; do :; done
    if [ "$destination" = "$FAIL_CLONE" ]; then
        echo deliberate-clone-failure >&2
        exit 7
    fi
    mkdir -p "$destination/.git"
    if [ "$destination" = scripts ]; then
        mkdir -p scripts/scripts/lib
        cp "$BOOTSTRAP_HELPER" scripts/scripts/lib/repo-registry.py
    fi
fi
if [ "$1" = -C ] && [ "$3" = fetch ] && [ "$2" = "$FAIL_FETCH" ]; then
    echo deliberate-fetch-failure >&2
    exit 8
fi
"""


class ComponentLifecycleTests(unittest.TestCase):
    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.root = Path(self.scratch.name)
        shutil.copy2(ROOT / "justfile", self.root)
        shutil.copytree(ROOT / "just", self.root / "just")
        (self.root / "CLAUDE.md").touch()
        (self.root / ".git").mkdir()
        (self.root / "_private/.git").mkdir(parents=True)
        helpers = self.root / "scripts/scripts"
        (helpers / "lib").mkdir(parents=True)
        (self.root / "scripts/.git").mkdir()
        for name in ("for-each-repo.sh", "resolve-repo.sh"):
            shutil.copy2(ROOT / "scripts/scripts" / name, helpers)
        shutil.copy2(ROOT / "scripts/scripts/lib/repo-registry.py", helpers / "lib")
        (self.root / "repos.toml").write_text("\n".join(
            f'[[repo]]\nname="{name}"\npath="{name}"\necosystem="none"\npublic=true\n'
            for name in COMPONENTS
        ))
        bin_dir = self.root / "bin"
        bin_dir.mkdir()
        git = bin_dir / "git"
        git.write_text(GIT_STUB)
        git.chmod(0o755)
        self.log = self.root / "git.log"
        self.environment = {
            **os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "GIT_COMMANDS": str(self.log), "FAIL_CLONE": "", "FAIL_FETCH": "",
            "JUST_UNSTABLE": "1",
            "BOOTSTRAP_HELPER": str(ROOT / "scripts/scripts/lib/repo-registry.py"),
        }

    def tearDown(self):
        self.scratch.cleanup()

    def clone(self, failure=""):
        return subprocess.run(["just", "clone-repos"], cwd=self.root,
                              env={**self.environment, "FAIL_CLONE": failure},
                              capture_output=True, text=True, timeout=20)

    def fetch(self, failure=""):
        setup = (ROOT / "just/setup.just").read_text()
        match = re.search(r'    # Fetch all repos in parallel.*?(?=    # Record repo HEADs)', setup, re.S)
        self.assertIsNotNone(match)
        script = "set -euo pipefail\nWARN=0\n" + match.group() + '\nprintf "WARN=%s\\n" "$WARN"\n'
        return subprocess.run(["bash", "-c", script], cwd=self.root,
                              env={**self.environment, "FAIL_FETCH": failure},
                              capture_output=True, text=True, timeout=20)

    def test_setup_clone_includes_all_components_and_future_suffixes(self):
        result = self.clone()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual({name: (self.root / name / ".git").is_dir() for name in COMPONENTS},
                         {name: True for name in COMPONENTS})
        clone_lines = [line for line in self.log.read_text().splitlines() if line.startswith("clone ")]
        self.assertEqual(sorted(line.split()[-1] for line in clone_lines), sorted(COMPONENTS))

    def test_setup_preserves_an_existing_component_clone(self):
        existing = self.root / "linux-app"
        (existing / ".git").mkdir(parents=True)
        retained = existing / "local-work"
        retained.write_text("preserved")
        result = self.clone()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(retained.read_text(), "preserved")
        self.assertNotIn(" linux-app\n", self.log.read_text())

    def test_a_failed_required_public_clone_cannot_report_success(self):
        result = self.clone("windows-hw")
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("windows-hw", result.stdout + result.stderr)
        self.assertEqual((self.root / "future-display/.git").is_dir(), True)

    def test_a_broken_registry_cannot_report_successful_setup(self):
        (self.root / "repos.toml").write_text("not valid [toml")
        result = self.clone()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_fresh_setup_bootstraps_the_registry_helper_before_cloning_components(self):
        shutil.rmtree(self.root / "scripts")
        result = self.clone()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertTrue((self.root / "scripts/scripts/lib/repo-registry.py").is_file())
        for name in COMPONENTS:
            self.assertTrue((self.root / name / ".git").is_dir(), name)

    def test_session_fetch_visits_every_component_and_future_suffix(self):
        cloned = self.clone()
        self.assertEqual(cloned.returncode, 0, cloned.stdout + cloned.stderr)
        self.log.write_text("")
        result = self.fetch()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        fetched = {line.split()[1] for line in self.log.read_text().splitlines() if " fetch " in line}
        self.assertEqual(fetched, set(COMPONENTS) | {".", "scripts", "_private"})
        self.assertIn("WARN=0", result.stdout)

    def test_session_fetch_names_a_failed_component_and_preserves_continuation(self):
        cloned = self.clone()
        self.assertEqual(cloned.returncode, 0, cloned.stdout + cloned.stderr)
        result = self.fetch("windows-hw")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("WARN=1", result.stdout)
        self.assertIn("windows-hw", result.stdout + result.stderr)
        self.assertNotIn("All repos fetched + pruned", result.stdout)

    def test_gitlab_metrics_status_queries_every_registered_component(self):
        glab = self.root / "bin/glab"
        glab.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$GIT_COMMANDS"\nprintf "[]\\n"\n')
        glab.chmod(0o755)
        result = subprocess.run(["just", "gitlab", "metrics-status"], cwd=self.root,
                                env=self.environment, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        requests = self.log.read_text()
        for name in COMPONENTS:
            self.assertIn(f"vauchi%2F{name}/pipelines", requests)


if __name__ == "__main__":
    unittest.main()
