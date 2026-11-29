# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""@internal — public component discovery includes native-language sources."""

from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ComponentSearchTests(unittest.TestCase):
    def test_android_display_lint_rejects_a_view_domain_read(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            shutil.copy2(ROOT / "justfile", root)
            shutil.copytree(ROOT / "just", root / "just")
            (root / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
            (root / "CLAUDE.md").touch()
            (root / "repos.toml").write_text('[[repo]]\nname="android-display"\npath="android-display"\necosystem="gradle"\nops=["lint"]\n')
            library = root / "android-display"
            source = library / "src/main/kotlin/app/vauchi/ui/Display.kt"
            source.parent.mkdir(parents=True)
            source.write_text("val imported = contact.isImported\n")
            (library / "settings.gradle.kts").write_text('rootProject.name = "android-display"\n')
            gradle = library / "gradlew"
            gradle.write_text('#!/bin/sh\nexit 0\n')
            gradle.chmod(0o755)
            for quiet in ([], ["--quiet"]):
                with self.subTest(quiet=quiet):
                    result = subprocess.run(["just", "lint", "android-display", *quiet], cwd=root,
                                            env={**os.environ, "JUST_UNSTABLE": "1"},
                                            capture_output=True, text=True, timeout=20)
                    self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertIn("Display.kt", result.stdout + result.stderr)

    def test_concept_finds_sources_and_tests_in_each_component_language(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            shutil.copy2(ROOT / "justfile", root)
            shutil.copytree(ROOT / "just", root / "just")
            (root / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
            (root / "CLAUDE.md").touch()
            (root / "driftconfig.toml").write_text('[concepts.aliases]\n')
            entries = []
            expected = []
            for name, extension in (("android-display", "kt"), ("apple-hw", "swift"),
                                    ("linux-app", "rs"), ("qt-display", "cpp"),
                                    ("windows-display", "cs"), ("future-display", "java")):
                entries.append(f'[[repo]]\nname="{name}"\npath="{name}"\npublic=true\n')
                for path in (f"{name}/src/Display.{extension}", f"{name}/tests/DisplayTest.{extension}"):
                    file = root / path
                    file.parent.mkdir(parents=True, exist_ok=True)
                    file.write_text("component_search_probe\n")
                    expected.append(path)
            private = root / "_private/src/Secret.rs"
            private.parent.mkdir(parents=True)
            private.write_text("component_search_probe\n")
            (root / "repos.toml").write_text("\n".join(entries))
            result = subprocess.run(["just", "concept", "component_search_probe"], cwd=root,
                                    env={**os.environ, "JUST_UNSTABLE": "1"},
                                    capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            for path in expected:
                self.assertIn(path, result.stdout)
            self.assertNotIn("Secret.rs", result.stdout)

    def test_rust_annotation_scan_discovers_components_and_names_missing_annotations(self):
        with tempfile.TemporaryDirectory() as scratch:
            root = Path(scratch)
            shutil.copy2(ROOT / "justfile", root)
            shutil.copytree(ROOT / "just", root / "just")
            (root / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
            (root / "CLAUDE.md").touch()
            (root / "repos.toml").write_text('[[repo]]\nname="future-hw"\npath="future-hw"\necosystem="rust"\n')
            tests = root / "future-hw/tests"
            tests.mkdir(parents=True)
            (tests / "probe.rs").write_text('#[test]\nfn missing_annotation() {}\n')
            result = subprocess.run(["just", "check-annotations", "all"], cwd=root,
                                    env={**os.environ, "JUST_UNSTABLE": "1"},
                                    capture_output=True, text=True, timeout=20)
            self.assertIn("0/1 tests", result.stdout)
            self.assertIn("missing_annotation", result.stdout)


if __name__ == "__main__":
    unittest.main()
