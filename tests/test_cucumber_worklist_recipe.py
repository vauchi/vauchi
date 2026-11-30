# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""The root exposes the scripts checkout's SC-36 worklist after bootstrap."""

from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class CucumberWorklistRecipeTests(unittest.TestCase):
    def test_worklist_becomes_available_when_scripts_is_checked_out(self):
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory)
            shutil.copyfile(ROOT / "justfile", workspace / "justfile")
            shutil.copytree(ROOT / "just", workspace / "just")
            bootstrap = subprocess.run(
                ["just", "--summary"], cwd=workspace, capture_output=True, text=True
            )
            self.assertEqual(bootstrap.returncode, 0, bootstrap.stderr)

            recipe = workspace / "scripts/just/cucumber.just"
            recipe.parent.mkdir(parents=True)
            recipe.write_text("cucumber-worklist:\n    @echo loaded-from-scripts\n")
            worklist = subprocess.run(
                ["just", "cucumber-worklist"], cwd=workspace, capture_output=True, text=True
            )
            self.assertEqual(worklist.returncode, 0, worklist.stderr)
            self.assertEqual(worklist.stdout.strip(), "loaded-from-scripts")


if __name__ == "__main__":
    unittest.main()
