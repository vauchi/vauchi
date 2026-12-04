# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""`just dup-check [repo]` runs CI's quality:jscpd ratchet where CI runs it.

The recipe body runs in a throwaway workspace whose dup-check.sh is a
stub: the script's own verdicts are pinned by its sentinel suite in the
scripts repository (vauchi/private#1506).
"""

import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
JOB = "quality:jscpd:\n  extends: .duplication-jscpd-job\n"


def recipe(name, arguments):
    match = re.search(rf"^{name} \*args:\n(.*?)(?=^\S)",
                      (ROOT / "justfile").read_text(encoding="utf-8"), re.M | re.S)
    if match is None:
        raise AssertionError(f"Missing recipe {name}")
    return match.group(1).replace("{{args}}", shlex.join(arguments))


class DupCheckRecipeTests(unittest.TestCase):
    def setUp(self):
        self._directory = tempfile.TemporaryDirectory()
        self.workspace = Path(self._directory.name).resolve()
        (self.workspace / "CLAUDE.md").touch()
        (self.workspace / "repos.toml").symlink_to(ROOT / "repos.toml")
        scripts = self.workspace / "scripts" / "scripts"
        scripts.mkdir(parents=True)
        for entry in (ROOT / "scripts" / "scripts").iterdir():
            if entry.name != "dup-check.sh":
                (scripts / entry.name).symlink_to(entry)
        (scripts / "dup-check.sh").write_text(
            '#!/bin/sh\nprintf "%s\\n" "$*" >> "$DUP_CHECK_CALLS"\n'
            'echo "dup-check: stub for $1"\nexit "${DUP_CHECK_EXIT:-0}"\n',
            encoding="utf-8")
        for repo, ci in (("core", JOB), ("relay", "test:\n  script: [true]\n")):
            (self.workspace / repo).mkdir()
            (self.workspace / repo / ".gitlab-ci.yml").write_text(ci, encoding="utf-8")
        self.calls = self.workspace / "calls.txt"

    def tearDown(self):
        self._directory.cleanup()

    def run_recipe(self, arguments, exit_code=0):
        self.calls.write_text("", encoding="utf-8")
        environment = os.environ.copy()
        environment.update(DUP_CHECK_CALLS=str(self.calls), DUP_CHECK_EXIT=str(exit_code))
        environment.pop("_QR_SHARED_DIR", None)
        environment.pop("VAUCHI_QUIET", None)
        return subprocess.run(["bash", "-c", recipe("dup-check", arguments)],
                              cwd=self.workspace, env=environment, text=True,
                              capture_output=True, timeout=30)

    def called(self):
        return self.calls.read_text(encoding="utf-8").split("\n")[:-1]

    # @internal — developer check orchestration, no product feature
    def test_named_repo_that_runs_the_job_is_checked_and_its_verdict_kept(self):
        for quiet in ([], ["--quiet"]):
            for exit_code in (0, 1, 2):
                with self.subTest(quiet=quiet, exit_code=exit_code):
                    result = self.run_recipe(["core", *quiet], exit_code)
                    self.assertEqual(self.called(), [str(self.workspace / "core")])
                    self.assertEqual(result.returncode != 0, exit_code != 0,
                                     result.stdout + result.stderr)

    # @internal — developer check orchestration, no product feature
    def test_named_repo_without_the_job_is_not_checked_and_says_so(self):
        result = self.run_recipe(["relay"], 1)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.called(), [])
        self.assertIn("does not run quality:jscpd", result.stdout + result.stderr)

    # @internal — developer check orchestration, no product feature
    def test_no_repo_checks_every_repo_whose_ci_runs_the_job(self):
        for target in ([], ["all"]):
            with self.subTest(target=target):
                result = self.run_recipe(target, 1)
                self.assertEqual(self.called(), [str(self.workspace / "core")])
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)

    def check_phases(self, arguments):
        """The `just` children `just check <arguments>` starts, by recipe name."""
        bin_dir = self.workspace / "bin"
        bin_dir.mkdir(exist_ok=True)
        just = bin_dir / "just"
        just.write_text('#!/bin/sh\nprintf "%s\\n" "$1" >> "$JUST_CALLS"\n', encoding="utf-8")
        just.chmod(0o755)
        ignored_results = self.workspace / "core" / "scripts" / "check-ignored-results.sh"
        ignored_results.parent.mkdir(exist_ok=True)
        ignored_results.write_text("exit 0\n", encoding="utf-8")
        log = self.workspace / "just-calls.txt"
        log.write_text("", encoding="utf-8")
        environment = os.environ.copy()
        environment.update(PATH=f"{bin_dir}:{environment['PATH']}", JUST_CALLS=str(log))
        environment.pop("_QR_SHARED_DIR", None)
        environment.pop("VAUCHI_QUIET", None)
        subprocess.run(["bash", "-c", recipe("check", arguments)], cwd=self.workspace,
                       env=environment, text=True, capture_output=True, timeout=30)
        return log.read_text(encoding="utf-8").split()

    # @internal — developer check orchestration, no product feature
    def test_check_runs_dup_check_for_a_repo_whose_ci_runs_the_job(self):
        for arguments in (["core"], ["core", "--quiet"], [], ["--quiet"]):
            with self.subTest(arguments=arguments):
                self.assertIn("dup-check", self.check_phases(arguments))

    # @internal — developer check orchestration, no product feature
    def test_check_leaves_dup_check_out_for_a_repo_whose_ci_does_not(self):
        for arguments in (["relay"], ["relay", "--quiet"]):
            with self.subTest(arguments=arguments):
                phases = self.check_phases(arguments)
                self.assertIn("fmt-check", phases)
                self.assertNotIn("dup-check", phases)


if __name__ == "__main__":
    unittest.main()
