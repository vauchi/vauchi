# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""Exercise the actual audit recipe against Cargo's exit-status boundary.

`just audit` must decide as CI decides (ADR-086 amendment 2026-11-29,
vauchi/private#1277): cargo-audit takes its ignores from the repository's
deny.toml through check-advisory-exceptions.py, cargo-deny checks
advisories with every feature enabled and the other checks at default
features. The checker has its own contract tests in vauchi/scripts; here it
is a stub that prints fixed flags."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CARGO = """#!/usr/bin/env python3
import argparse, json, os, sys
with open(os.environ["CARGO_LOG"], "a", encoding="utf-8") as log:
    log.write(json.dumps(sys.argv[1:]) + "\\n")
if sys.argv[1] == "audit":
    if os.environ.get("AUDIT_WARNING") == "1":
        print("Warning: unmaintained", flush=True)
        parser = argparse.ArgumentParser(add_help=False)
        parser.add_argument("--deny", action="append", default=[])
        policy, _ = parser.parse_known_args(sys.argv[2:])
        sys.exit(1 if "warnings" in policy.deny else 0)
    sys.exit(0)
if sys.argv[1] == "deny":
    failing = os.environ.get("DENY_FAIL", "")
    sys.exit(1 if failing and failing == " ".join(sys.argv[2:]) else 0)
sys.exit(2)
"""
CHECKER = """#!/usr/bin/env python3
import sys
assert sys.argv[1] == "audit-flags", sys.argv
print("--ignore RUSTSEC-2026-0543 --ignore RUSTSEC-2026-0555")
"""
ADVISORIES = "--all-features check advisories"
OTHER_CHECKS = "check bans licenses sources"


class AuditRecipeTest(unittest.TestCase):
    def run_audit(self, deny_toml: bool = False, checker: bool = True,
                  **settings: str) -> tuple[subprocess.CompletedProcess[str], list[list[str]]]:
        with tempfile.TemporaryDirectory() as directory:
            workspace = Path(directory)
            shutil.copy(ROOT / "justfile", workspace / "justfile")
            shutil.copytree(ROOT / "just", workspace / "just")
            (workspace / "example").mkdir()
            if deny_toml:
                (workspace / "example" / "deny.toml").write_text("[advisories]\n", encoding="utf-8")
            scripts = workspace / "scripts" / "scripts"
            scripts.mkdir(parents=True)
            (scripts / "resolve-repo.sh").write_text(
                "repos_by_toolchain() { echo example; }\n"
                'repo_dir() { printf "%s\\n" "$1"; }\n'
            , encoding="utf-8")
            if checker:
                (scripts / "check-advisory-exceptions.py").write_text(CHECKER, encoding="utf-8")
            binary = workspace / "bin"
            binary.mkdir()
            cargo = binary / "cargo"
            cargo.write_text(CARGO, encoding="utf-8")
            cargo.chmod(0o755)
            log = workspace / "cargo.log"
            environment = {
                **os.environ,
                "PATH": f"{binary}{os.pathsep}{os.environ['PATH']}",
                "JUST_UNSTABLE": "1",
                "CARGO_LOG": str(log),
                **settings,
            }
            result = subprocess.run(
                ["just", "--justfile", str(workspace / "justfile"), "audit", "example"],
                cwd=workspace,
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )
            calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            return result, calls

    def test_a_warning_denied_by_ci_fails_the_local_recipe(self) -> None:
        result, _ = self.run_audit(AUDIT_WARNING="1")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("ERROR: cargo audit failed for example", result.stderr)

    def test_clean_dependencies_pass(self) -> None:
        result, _ = self.run_audit()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_cargo_audit_takes_its_ignores_from_deny_toml(self) -> None:
        result, calls = self.run_audit(deny_toml=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(calls[0], ["audit", "--deny", "warnings",
                                    "--ignore", "RUSTSEC-2026-0543",
                                    "--ignore", "RUSTSEC-2026-0555"])

    def test_without_deny_toml_cargo_audit_runs_without_ignores(self) -> None:
        _, calls = self.run_audit()
        self.assertEqual(calls[0], ["audit", "--deny", "warnings"])

    def test_cargo_deny_runs_advisories_with_all_features_and_the_rest_at_defaults(self) -> None:
        _, calls = self.run_audit(deny_toml=True)
        self.assertEqual(calls[1:], [["deny", *ADVISORIES.split()], ["deny", *OTHER_CHECKS.split()]])

    def test_an_advisory_failure_still_fails(self) -> None:
        result, calls = self.run_audit(deny_toml=True, DENY_FAIL=ADVISORIES)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("ERROR: cargo deny check failed for example", result.stderr)
        self.assertEqual(len(calls), 3)

    def test_a_dependency_policy_failure_still_fails(self) -> None:
        result, _ = self.run_audit(deny_toml=True, DENY_FAIL=OTHER_CHECKS)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("ERROR: cargo deny check failed for example", result.stderr)

    def test_a_missing_checker_fails_instead_of_auditing_without_ignores(self) -> None:
        result, calls = self.run_audit(deny_toml=True, checker=False)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("check-advisory-exceptions.py", result.stderr)
        self.assertNotIn(["audit", "--deny", "warnings"], calls)


if __name__ == "__main__":
    unittest.main()
