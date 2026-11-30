# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
#
# SPDX-License-Identifier: GPL-3.0-or-later

"""A workspace follows a renamed repository by moving its checkout.

ADR-078 renamed linux-gtk to gtk-display and linux-qt to qt-display
(private#1029). The registry names the new directories, and a slot cloned
before the rename holds the old ones, with their branches and local work.
"""

import subprocess
import tempfile
import unittest
from pathlib import Path

LIB = Path(__file__).resolve().parent.parent / "just" / "renamed-repos-lib.sh"


def git(cwd: Path, *args: str) -> str:
    done = subprocess.run(
        ["git", "-C", str(cwd), *args], capture_output=True, text=True, check=True
    )
    return done.stdout.strip()


def checkout(path: Path, url: str) -> None:
    path.mkdir(parents=True)
    git(path, "init", "-q")
    git(path, "remote", "add", "origin", url)


def migrate(workspace: Path) -> subprocess.CompletedProcess:
    return subprocess.run(
        ["bash", "-c", f'source "{LIB}" && migrate_renamed_repo_dirs "$1"', "_", str(workspace)],
        capture_output=True,
        text=True,
    )


class RenamedRepoDirs(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.workspace = Path(scratch.name)

    def test_an_old_checkout_moves_to_the_new_name_with_its_work(self):
        tmp_path = self.workspace
        checkout(tmp_path / "linux-gtk", "git@gitlab.com:vauchi/linux-gtk.git")
        (tmp_path / "linux-gtk" / "uncommitted.txt").write_text("local work\n", encoding="utf-8")

        done = migrate(tmp_path)

        assert done.returncode == 0, done.stderr
        assert not (tmp_path / "linux-gtk").exists()
        assert (tmp_path / "gtk-display" / "uncommitted.txt").read_text(encoding="utf-8") == "local work\n"
        assert git(tmp_path / "gtk-display", "config", "--get", "remote.origin.url") == (
            "git@gitlab.com:vauchi/gtk-display.git"
        )
        assert "linux-gtk -> gtk-display" in done.stdout

    def test_the_windows_checkout_follows_its_rename_to_windows_app(self):
        # private#1234, ADR-078 step 4: renamed in GitLab on 2026-11-22.
        tmp_path = self.workspace
        checkout(tmp_path / "windows", "git@gitlab.com:vauchi/windows.git")

        done = migrate(tmp_path)

        assert done.returncode == 0, done.stderr
        assert not (tmp_path / "windows").exists()
        assert git(tmp_path / "windows-app", "config", "--get", "remote.origin.url") == (
            "git@gitlab.com:vauchi/windows-app.git"
        )
        assert "windows -> windows-app" in done.stdout

    def test_the_cli_and_tui_checkouts_follow_their_renames_to_cli_display_and_tui_display(self):
        # private#1233, ADR-078 step 3: renamed in GitLab on 2026-11-23.
        tmp_path = self.workspace
        checkout(tmp_path / "cli", "git@gitlab.com:vauchi/cli.git")
        checkout(tmp_path / "tui", "https://gitlab.com/vauchi/tui.git")

        done = migrate(tmp_path)

        assert done.returncode == 0, done.stderr
        assert not (tmp_path / "cli").exists()
        assert not (tmp_path / "tui").exists()
        assert git(tmp_path / "cli-display", "config", "--get", "remote.origin.url") == (
            "git@gitlab.com:vauchi/cli-display.git"
        )
        assert git(tmp_path / "tui-display", "config", "--get", "remote.origin.url") == (
            "https://gitlab.com/vauchi/tui-display.git"
        )
        assert "cli -> cli-display" in done.stdout
        assert "tui -> tui-display" in done.stdout

    def test_a_move_the_os_refuses_is_reported_and_leaves_the_checkout_where_it_was(self):
        # Seen on Windows, 2026-11-22: mv answered "Device or resource busy"
        # and the move was still reported as done.
        tmp_path = self.workspace
        checkout(tmp_path / "windows", "git@gitlab.com:vauchi/windows.git")

        done = subprocess.run(
            ["bash", "-c", f'source "{LIB}" && mv() {{ return 1; }} && migrate_renamed_repo_dirs "$1"', "_", str(tmp_path)],
            capture_output=True,
            text=True,
        )

        assert done.returncode == 1, done.stdout
        assert "could not move windows to windows-app" in done.stderr
        assert "windows -> windows-app" not in done.stdout
        assert git(tmp_path / "windows", "config", "--get", "remote.origin.url") == "git@gitlab.com:vauchi/windows.git"

    def test_an_https_remote_keeps_its_scheme(self):
        tmp_path = self.workspace
        checkout(tmp_path / "linux-qt", "https://gitlab.com/vauchi/linux-qt.git")

        migrate(tmp_path)

        assert git(tmp_path / "qt-display", "config", "--get", "remote.origin.url") == (
            "https://gitlab.com/vauchi/qt-display.git"
        )

    def test_a_remote_that_is_not_the_renamed_project_is_left_alone(self):
        tmp_path = self.workspace
        checkout(tmp_path / "linux-qt", "git@example.org:someone/fork.git")

        migrate(tmp_path)

        assert git(tmp_path / "qt-display", "config", "--get", "remote.origin.url") == (
            "git@example.org:someone/fork.git"
        )

    def test_both_directories_present_is_refused_and_nothing_moves(self):
        tmp_path = self.workspace
        checkout(tmp_path / "linux-gtk", "git@gitlab.com:vauchi/linux-gtk.git")
        checkout(tmp_path / "gtk-display", "git@gitlab.com:vauchi/gtk-display.git")
        (tmp_path / "linux-gtk" / "kept.txt").write_text("still here\n", encoding="utf-8")

        done = migrate(tmp_path)

        assert done.returncode == 1
        assert (tmp_path / "linux-gtk" / "kept.txt").read_text(encoding="utf-8") == "still here\n"
        assert "both linux-gtk and gtk-display exist" in done.stderr

    def test_a_workspace_that_already_followed_is_untouched_and_silent(self):
        tmp_path = self.workspace
        checkout(tmp_path / "gtk-display", "git@gitlab.com:vauchi/gtk-display.git")

        done = migrate(tmp_path)

        assert done.returncode == 0
        assert done.stdout == ""
        assert (tmp_path / "gtk-display" / ".git").is_dir()

    def test_a_plain_directory_with_the_old_name_is_not_moved(self):
        tmp_path = self.workspace
        (tmp_path / "linux-gtk").mkdir()
        (tmp_path / "linux-gtk" / "notes.txt").write_text("not a checkout\n", encoding="utf-8")

        done = migrate(tmp_path)

        assert done.returncode == 0
        assert (tmp_path / "linux-gtk" / "notes.txt").exists()
        assert not (tmp_path / "gtk-display").exists()


    def test_android_rename_preserves_branch_index_work_and_build_files(self):
        old = self.workspace / "android"
        checkout(old, "git@gitlab.com:vauchi/android.git")
        git(old, "config", "user.name", "Rename test")
        git(old, "config", "user.email", "test@example.invalid")
        git(old, "config", "commit.gpgsign", "false")
        (old / "tracked").write_text("base\n")
        git(old, "add", "tracked")
        git(old, "commit", "-qm", "fixture")
        git(old, "switch", "-c", "issue/1234")
        (old / "tracked").write_text("staged\n")
        git(old, "add", "tracked")
        (old / "tracked").write_text("unstaged\n")
        (old / "build").mkdir()
        (old / "build/kept").write_text("local artifact\n")
        before = [git(old, *args) for args in [
            ("rev-parse", "HEAD"), ("branch", "--show-current"),
            ("status", "--porcelain"), ("diff",), ("diff", "--cached")]]

        result = migrate(self.workspace)

        self.assertEqual(result.returncode, 0, result.stderr)
        new = self.workspace / "android-app"
        self.assertTrue(new.is_dir(), result.stdout)
        self.assertFalse(old.exists())
        after = [git(new, *args) for args in [
            ("rev-parse", "HEAD"), ("branch", "--show-current"),
            ("status", "--porcelain"), ("diff",), ("diff", "--cached")]]
        self.assertEqual(after, before)
        self.assertEqual((new / "build/kept").read_text(), "local artifact\n")
        self.assertEqual(git(new, "remote", "get-url", "origin"),
                         "git@gitlab.com:vauchi/android-app.git")
        again = migrate(self.workspace)
        self.assertEqual((again.returncode, again.stdout), (0, ""))

    def test_already_moved_android_checkout_repairs_its_old_origin(self):
        new = self.workspace / "android-app"
        checkout(new, "https://gitlab.com/vauchi/android.git")

        result = migrate(self.workspace)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(git(new, "remote", "get-url", "origin"),
                         "https://gitlab.com/vauchi/android-app.git")

    def test_android_rename_updates_explicit_push_url_and_keeps_other_mirrors(self):
        old = self.workspace / "android"
        checkout(old, "git@gitlab.com:vauchi/android.git")
        git(old, "config", "--add", "remote.origin.pushurl",
            "ssh://git@gitlab.com/vauchi/android.git")
        git(old, "config", "--add", "remote.origin.pushurl",
            "git@example.invalid:owner/fork.git")

        result = migrate(self.workspace)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(git(self.workspace / "android-app", "config", "--get-all",
                             "remote.origin.pushurl").splitlines(), [
            "ssh://git@gitlab.com/vauchi/android-app.git",
            "git@example.invalid:owner/fork.git"])

    def test_remote_write_failure_is_reported_and_work_remains_recoverable(self):
        old = self.workspace / "android"
        checkout(old, "git@gitlab.com:vauchi/android.git")
        (old / "kept").write_text("work\n")
        script = ('source "$1"; git() { '
                  'case "$*" in *"remote set-url"*|*"config --fixed-value --replace-all"*) return 73;; esac; '
                  'command git "$@"; }; migrate_renamed_repo_dirs "$2"')

        result = subprocess.run(["bash", "-c", script, "_", str(LIB),
                                 str(self.workspace)], capture_output=True, text=True)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("could not update origin", result.stderr)
        self.assertNotIn("android -> android-app", result.stdout)
        new = self.workspace / "android-app"
        self.assertEqual((new / "kept").read_text(), "work\n")
        recovered = migrate(self.workspace)
        self.assertEqual(recovered.returncode, 0, recovered.stderr)
        self.assertEqual(git(new, "remote", "get-url", "origin"),
                         "git@gitlab.com:vauchi/android-app.git")


    def test_push_url_write_failure_does_not_report_completed_migration(self):
        old = self.workspace / "android"
        checkout(old, "git@gitlab.com:vauchi/android.git")
        git(old, "config", "remote.origin.pushurl", "git@gitlab.com:vauchi/android.git")
        (old / "kept").write_text("work\n")
        script = ('source "$1"; git() { '
                  'case "$*" in *"config --fixed-value"*"remote.origin.pushurl"*) return 73;; esac; '
                  'command git "$@"; }; migrate_renamed_repo_dirs "$2"')

        result = subprocess.run(["bash", "-c", script, "_", str(LIB),
                                 str(self.workspace)], capture_output=True, text=True)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("could not update origin push URL", result.stderr)
        self.assertNotIn("android -> android-app", result.stdout)
        new = self.workspace / "android-app"
        self.assertEqual((new / "kept").read_text(), "work\n")
        recovered = migrate(self.workspace)
        self.assertEqual(recovered.returncode, 0, recovered.stderr)
        self.assertEqual(git(new, "remote", "get-url", "--push", "origin"),
                         "git@gitlab.com:vauchi/android-app.git")


if __name__ == "__main__":
    unittest.main()
