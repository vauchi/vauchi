# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""@internal — repository membership and discovery, private#1358."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[1]
COMPONENTS = {
    "android-display": "gradle", "android-hw": "gradle",
    "apple-display": "swift", "apple-hw": "swift",
    "cli-display": "rust", "gtk-display": "rust",
    "linux-app": "rust", "linux-hw": "rust", "qt-display": "cmake",
    "tui-display": "rust", "windows-app": "dotnet",
    "windows-display": "dotnet", "windows-hw": "dotnet",
}


class ComponentRepoCoverageTests(unittest.TestCase):
    def registry(self):
        return {r["name"]: r for r in tomllib.loads((ROOT / "repos.toml").read_text())["repo"]}

    def test_all_active_component_projects_are_registered(self):
        self.assertEqual(sorted(set(COMPONENTS) - self.registry().keys()), [])

    def test_component_ecosystems_match_the_actual_package_sources(self):
        actual = {name: self.registry().get(name, {}).get("ecosystem") for name in COMPONENTS}
        self.assertEqual(actual, COMPONENTS)

    def test_each_component_declares_build_and_test_operations(self):
        missing = {
            name: sorted({"build", "test"} - set(self.registry().get(name, {}).get("ops", [])))
            for name in COMPONENTS
            if {"build", "test"} - set(self.registry().get(name, {}).get("ops", []))
        }
        self.assertEqual(missing, {})

    def test_no_repo_argument_at_workspace_root_selects_all_build_targets(self):
        result = subprocess.run(
            ["bash", "-c", 'source scripts/scripts/resolve-repo.sh; resolve_repo "" build'],
            cwd=ROOT, capture_output=True, text=True, timeout=15,
        )
        expected = [name for name, entry in self.registry().items() if "build" in entry.get("ops", [])]
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout.split(), expected)

    def test_standalone_resolver_knows_each_component_without_the_registry(self):
        for shell in ("bash", "zsh"):
            if shutil.which(shell) is None:
                continue
            with self.subTest(shell=shell), tempfile.TemporaryDirectory() as scratch:
                workspace = Path(scratch).resolve()
                (workspace / "CLAUDE.md").touch()
                scripts = workspace / "scripts/scripts"
                scripts.mkdir(parents=True)
                shutil.copy2(ROOT / "scripts/scripts/resolve-repo.sh", scripts)
                result = subprocess.run(
                    [shell, "-c", 'source scripts/scripts/resolve-repo.sh; for r in "$@"; do '
                     'printf "%s=" "$r"; repo_dir "$r" || exit 1; repo_toolchain "$r" || exit 1; done',
                     "review", *COMPONENTS],
                    cwd=workspace, capture_output=True, text=True, timeout=15,
                )
                expected = "".join(f"{name}={workspace}/{name}\n{kind}\n" for name, kind in COMPONENTS.items())
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual(result.stdout, expected)

    def test_consumer_search_includes_every_component(self):
        text = (ROOT / "justfile").read_text()
        match = re.search(r"^consumers pattern:\n(.*?)(?=^\S)", text, re.M | re.S)
        self.assertIsNotNone(match)
        script = match.group(1).replace("{{ pattern }}", "WorkspaceCoverageSentinel")
        with tempfile.TemporaryDirectory() as scratch:
            workspace = Path(scratch)
            (workspace / "CLAUDE.md").touch()
            (workspace / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
            shutil.copy2(ROOT / "repos.toml", workspace)
            for name, kind in COMPONENTS.items():
                directory = workspace / name / "src"
                directory.mkdir(parents=True)
                extension = {"gradle": "kt", "swift": "swift", "dotnet": "cs", "cmake": "cpp"}.get(kind, "rs")
                (directory / f"Sentinel.{extension}").write_text("WorkspaceCoverageSentinel\n")
            result = subprocess.run(["bash", "-c", script], cwd=workspace,
                                    capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            missing = [name for name in COMPONENTS if f"{name}/src/Sentinel." not in result.stdout]
            self.assertEqual(missing, [], result.stdout)

    def test_help_names_all_registered_component_repositories(self):
        result = subprocess.run(["just", "help"], cwd=ROOT,
                                env={**os.environ, "JUST_UNSTABLE": "1"},
                                capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        missing = [name for name in COMPONENTS if name not in result.stdout]
        self.assertEqual(missing, [])


if __name__ == "__main__":
    unittest.main()
