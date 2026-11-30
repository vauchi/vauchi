# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""Known repository renames preserve all remote routes and report read failures."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from tests.test_renamed_repos_lib import LIB, checkout, git, migrate

PAIRS = (("android", "android-app"), ("linux-gtk", "gtk-display"),
         ("linux-qt", "qt-display"), ("windows", "windows-app"),
         ("cli", "cli-display"), ("tui", "tui-display"))


class RenamedRepoRemotes(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)

    def test_all_known_pairs_repair_origin_upstream_and_multiple_urls(self):
        for old_name, new_name in PAIRS:
            with self.subTest(old=old_name):
                old = self.root / old_name
                checkout(old, f"git@gitlab.com:vauchi/{old_name}.git")
                git(old, "config", "--add", "remote.origin.url",
                    f"https://gitlab.com/vauchi/{old_name}.git")
                git(old, "remote", "add", "upstream",
                    f"ssh://git@gitlab.com/vauchi/{old_name}.git")
                git(old, "config", "--add", "remote.upstream.pushurl",
                    f"https://github.com/vauchi/{old_name}.git")
                git(old, "config", "--add", "remote.upstream.pushurl",
                    "git@example.invalid:owner/fork.git")
                git(old, "remote", "add", "fork",
                    f"git@example.invalid:vauchi/{old_name}.git")
                (old / "kept").write_text("local work\n")

                result = migrate(self.root)

                self.assertEqual(result.returncode, 0, result.stderr)
                new = self.root / new_name
                self.assertEqual(git(new, "config", "--get-all", "remote.origin.url").splitlines(), [
                    f"git@gitlab.com:vauchi/{new_name}.git",
                    f"https://gitlab.com/vauchi/{new_name}.git"])
                self.assertEqual(git(new, "remote", "get-url", "upstream"),
                                 f"ssh://git@gitlab.com/vauchi/{new_name}.git")
                self.assertEqual(git(new, "config", "--get-all", "remote.upstream.pushurl").splitlines(), [
                    f"https://github.com/vauchi/{new_name}.git",
                    "git@example.invalid:owner/fork.git"])
                self.assertEqual(git(new, "remote", "get-url", "fork"),
                                 f"git@example.invalid:vauchi/{old_name}.git")
                self.assertEqual((new / "kept").read_text(), "local work\n")
                again = migrate(self.root)
                self.assertEqual((again.returncode, again.stdout), (0, ""))

    def test_foreign_host_with_an_official_hostname_in_its_path_is_preserved(self):
        old = self.root / 'android'
        foreign = 'https://mirror.invalid/@gitlab.com/vauchi/android.git'
        checkout(old, foreign)
        result = migrate(self.root)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(git(self.root / 'android-app', 'remote', 'get-url', 'origin'), foreign)

    def test_inherited_legacy_remote_refuses_before_moving_or_changing_configuration(self):
        for duplicate in (False, True):
            with self.subTest(duplicate_local_value=duplicate):
                workspace = self.root / str(duplicate)
                old = workspace / 'android'
                checkout(old, 'git@gitlab.com:vauchi/android.git')
                if not duplicate:
                    git(old, 'config', '--unset-all', 'remote.origin.url')
                config = workspace / 'global.gitconfig'
                content = '[remote "origin"]\n    url = git@gitlab.com:vauchi/android.git\n'
                config.write_text(content)
                result = subprocess.run(['bash', '-c', 'source "$1"; migrate_renamed_repo_dirs "$2"',
                                         '_', str(LIB), str(workspace)], capture_output=True, text=True,
                                        env={**os.environ, 'GIT_CONFIG_GLOBAL': str(config)})
                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertIn('inherited', result.stderr)
                self.assertTrue(old.is_dir())
                self.assertFalse((workspace / 'android-app').exists())
                self.assertEqual(config.read_text(), content)
                local = subprocess.run(['git', '-C', str(old), 'config', '--local',
                                        '--get-all', 'remote.origin.url'], capture_output=True, text=True)
                self.assertEqual(local.returncode, 0 if duplicate else 1)
                self.assertEqual(local.stdout.strip(), 'git@gitlab.com:vauchi/android.git' if duplicate else '')

    def test_unsupported_fixed_value_option_refuses_before_moving_checkout(self):
        old = self.root / 'android'
        checkout(old, 'git@gitlab.com:vauchi/android.git')
        script = ('source "$1"; git() { '
                  'case "$*" in *"config --fixed-value"*) return 129;; esac; '
                  'command git "$@"; }; migrate_renamed_repo_dirs "$2"')
        result = subprocess.run(['bash', '-c', script, '_', str(LIB), str(self.root)],
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertTrue(old.is_dir())
        self.assertFalse((self.root / 'android-app').exists())

    def test_config_read_failure_preserves_the_original_checkout(self):
        old = self.root / "android"
        checkout(old, "git@gitlab.com:vauchi/android.git")
        (old / "kept").write_text("work\n")
        script = ('source "$1"; git() { '
                  'case "$*" in *"config --get"*) return 73;; esac; '
                  'command git "$@"; }; migrate_renamed_repo_dirs "$2"')

        result = subprocess.run(["bash", "-c", script, "_", str(LIB), str(self.root)],
                                capture_output=True, text=True)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("could not read", result.stderr)
        self.assertNotIn("android -> android-app", result.stdout)
        self.assertEqual((old / "kept").read_text(), "work\n")
        self.assertFalse((self.root / "android-app").exists())

    def test_remote_list_failure_does_not_report_an_already_moved_checkout_clean(self):
        new = self.root / "android-app"
        checkout(new, "git@gitlab.com:vauchi/android.git")
        script = ('source "$1"; git() { '
                  'case "$*" in *" remote") return 73;; esac; '
                  'command git "$@"; }; migrate_renamed_repo_dirs "$2"')

        result = subprocess.run(["bash", "-c", script, "_", str(LIB), str(self.root)],
                                capture_output=True, text=True)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("could not read", result.stderr)
        self.assertEqual(git(new, "remote", "get-url", "origin"),
                         "git@gitlab.com:vauchi/android.git")


if __name__ == "__main__":
    unittest.main()
