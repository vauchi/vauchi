# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


JUSTFILE = Path(sys.argv.pop(1)).resolve()
TARGET_SHA = "16d384c8f2b0d2c28d7f5557941f9ef0d2e29c19"
TARGET_DIGEST = (
    "sha256:4c8b528bcc06aa02dc78b1fefa5e5b165f207f85ece456b0474b92f8dd21242f"
)


class DeployRollbackRecipeTests(unittest.TestCase):
    def run_recipe(
        self,
        service: str = "relay",
        sha: str = TARGET_SHA,
        is_ancestor: bool = True,
        sha_digest: str = TARGET_DIGEST,
        sha_pipelines_json: str = '[{"id":101,"status":"success"}]',
        created_variables_json: str | None = None,
    ) -> tuple[subprocess.CompletedProcess[str], str]:
        with tempfile.TemporaryDirectory() as temporary_directory:
            temporary_path = Path(temporary_directory)
            fake_bin = temporary_path / "bin"
            fake_bin.mkdir()
            glab_log = temporary_path / "glab.log"

            fake_git = fake_bin / "git"
            fake_git.write_text(
                "\n".join(
                    [
                        "#!/bin/sh",
                        'if [ "$1" = "-C" ] && [ "$3" = "fetch" ]; then',
                        "  exit 0",
                        "fi",
                        'if [ "$1" = "-C" ] && [ "$3" = "rev-parse" ]; then',
                        '  printf "%s\\n" "$DEPLOY_ROLLBACK_TEST_SHA"',
                        "  exit 0",
                        "fi",
                        'if [ "$1" = "-C" ] && [ "$3" = "merge-base" ]; then',
                        '  [ "$DEPLOY_ROLLBACK_TEST_ANCESTOR" = "1" ] && exit 0',
                        "  exit 1",
                        "fi",
                        'if [ "$1" = "-C" ] && [ "$3" = "log" ]; then',
                        '  printf "%s prev commit\\n" "$DEPLOY_ROLLBACK_TEST_SHA"',
                        "  exit 0",
                        "fi",
                        'printf "unsupported fake git invocation: %s\\n" "$*" >&2',
                        "exit 2",
                        "",
                    ]
                ),
                encoding="utf-8",
            )
            fake_git.chmod(0o755)

            fake_glab = fake_bin / "glab"
            fake_glab.write_text(
                "\n".join(
                    [
                        "#!/bin/sh",
                        '{ printf "CALL\\n"; printf "%s\\n" "$@"; } '
                        '>> "$DEPLOY_ROLLBACK_TEST_GLAB_LOG"',
                        'case "$*" in',
                        '  *"--input -"*)',
                        '    { printf "BODY\\n"; cat; } '
                        '>> "$DEPLOY_ROLLBACK_TEST_GLAB_LOG"',
                        "    ;;",
                        "esac",
                        'case "$*" in',
                        '  *"pipelines?sha="*)',
                        '    printf "%s\\n" "$DEPLOY_ROLLBACK_TEST_SHA_PIPELINES_JSON"',
                        "    ;;",
                        '  *"registry/repositories/12/tags/"*)',
                        '    if [ -n "$DEPLOY_ROLLBACK_TEST_SHA_DIGEST" ]; then',
                        '      printf \'{"digest":"%s"}\\n\' '
                        '"$DEPLOY_ROLLBACK_TEST_SHA_DIGEST"',
                        "    else",
                        "      printf '{}\\n'",
                        "    fi",
                        "    ;;",
                        '  *"registry/repositories"*)',
                        "    printf '%s\\n' '[",
                        '      {"id":12,"path":"vauchi/relay"},',
                        '      {"id":12,"path":"vauchi/ohttp-relay"}',
                        "    ]'",
                        "    ;;",
                        '  *"projects/vauchi%2Fprivate/pipelines/9002/jobs"*)',
                        "    printf '%s\\n' '[",
                        '      {"name":"kamal:rollback:relay-production",'
                        '"web_url":"https://gitlab.example/jobs/rb-relay"},',
                        '      {"name":"kamal:rollback:ohttp-relay-production",'
                        '"web_url":"https://gitlab.example/jobs/rb-ohttp"}',
                        "    ]'",
                        "    ;;",
                        '  *"projects/vauchi%2Fprivate/pipelines/9002/variables"*)',
                        '    printf "%s\\n" '
                        '"$DEPLOY_ROLLBACK_TEST_CREATED_VARIABLES_JSON"',
                        "    ;;",
                        '  *"projects/vauchi%2Fprivate/pipeline"*)',
                        '    printf \'{"id":9002}\\n\'',
                        "    ;;",
                        "  *)",
                        '    printf "unsupported fake glab invocation: %s\\n" '
                        '"$*" >&2',
                        "    exit 2",
                        "    ;;",
                        "esac",
                        "",
                    ]
                ),
                encoding="utf-8",
            )
            fake_glab.chmod(0o755)

            environment = os.environ.copy()
            environment["PATH"] = (
                f"{fake_bin}{os.pathsep}{environment.get('PATH', '')}"
            )
            environment["DEPLOY_ROLLBACK_TEST_SHA"] = TARGET_SHA
            environment["DEPLOY_ROLLBACK_TEST_ANCESTOR"] = (
                "1" if is_ancestor else "0"
            )
            environment["DEPLOY_ROLLBACK_TEST_SHA_DIGEST"] = sha_digest
            environment["DEPLOY_ROLLBACK_TEST_SHA_PIPELINES_JSON"] = (
                sha_pipelines_json
            )
            environment["DEPLOY_ROLLBACK_TEST_GLAB_LOG"] = str(glab_log)
            expected_vars = json.dumps(
                [
                    {"key": "DEPLOY_SERVICE", "value": "rollback"},
                    {"key": "ROLLBACK_SERVICE", "value": service},
                    {
                        "key": "DEPLOY_IMAGE",
                        "value": f"registry.gitlab.com/vauchi/{service}:{TARGET_SHA}",
                    },
                    {"key": "DEPLOY_IMAGE_DIGEST", "value": TARGET_DIGEST},
                ]
            )
            environment["DEPLOY_ROLLBACK_TEST_CREATED_VARIABLES_JSON"] = (
                expected_vars
                if created_variables_json is None
                else created_variables_json
            )

            args = ["just", "-f", str(JUSTFILE), "deploy-rollback", service]
            if sha:
                args.append(sha)
            result = subprocess.run(
                args,
                cwd=JUSTFILE.parent,
                env=environment,
                capture_output=True,
                text=True,
                check=False,
            )
            log = (
                glab_log.read_text(encoding="utf-8") if glab_log.exists() else ""
            )
            return result, log

    def test_mints_pinned_rollback_pipeline_for_relay_and_ohttp(self) -> None:
        for service, expected_url in (
            ("relay", "https://gitlab.example/jobs/rb-relay"),
            ("ohttp-relay", "https://gitlab.example/jobs/rb-ohttp"),
        ):
            with self.subTest(service=service):
                result, log = self.run_recipe(service=service)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn(expected_url, result.stdout)
                self.assertIn(f'"value": "{service}"', log)
                self.assertIn('"key": "ROLLBACK_SERVICE"', log)
                self.assertIn('"value": "rollback"', log)
                self.assertIn(TARGET_DIGEST, log)

    def test_refuses_missing_sha_without_calling_gitlab(self) -> None:
        result, log = self.run_recipe(service="relay", sha="")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("just deploy-rollback relay <commit-sha>", result.stderr)
        self.assertEqual(log, "")

    def test_refuses_non_ancestor_commit(self) -> None:
        result, log = self.run_recipe(service="relay", is_ancestor=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not an ancestor of origin/main", result.stderr)
        self.assertEqual(log, "")

    def test_refuses_missing_registry_tag(self) -> None:
        result, _ = self.run_recipe(service="relay", sha_digest="")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("no registry image", result.stderr)

    def test_refuses_unsupported_service(self) -> None:
        result, log = self.run_recipe(service="landing")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(log, "")

    def test_refuses_dropped_pipeline_variables(self) -> None:
        result, _ = self.run_recipe(
            service="relay", created_variables_json="[]"
        )
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("did not retain", result.stderr)


if __name__ == "__main__":
    unittest.main()
