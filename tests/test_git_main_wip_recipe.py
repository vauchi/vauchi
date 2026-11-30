# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""Coverage for `just git main wip` (vauchi/private#664).

A WIP checkpoint saves work on a branch you are leaving. On 2026-10-12 the
recipe also committed in repos that were already on main: twice it turned
an untracked screenshot in the workspace root into `wip: checkpoint …` on
the root repo's main, a commit that has to be undone by hand.
"""

from pathlib import Path
import os
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
# Stand-ins for the vauchi/scripts helpers the recipe sources: that repo
# is not part of the root checkout in CI. for_each_repo mirrors the real
# enumeration (the root, then every top-level directory with a .git).
OUTPUT_HELPERS = """GREEN=""; RED=""; YELLOW=""; DIM=""; NC=""
timer_start() { :; }
timer_elapsed() { echo 0s; }
progress_ok() { echo "ok $3: $4"; }
progress_fail() { echo "FAIL $3: $4"; }
status_ok() { echo "ok $1: $2"; }
summary_mix() { :; }
"""
# Merged-branch cleanup is out of scope here: nothing counts as merged.
GIT_HELPERS = """list_merged_branches() { :; }
"""
FOR_EACH_REPO = """for_each_repo() {
    local include_root=true
    if [[ "${1:-}" == "--no-root" ]]; then include_root=false; shift; fi
    local callback="$1"
    if $include_root && [[ -e ".git" ]]; then "$callback" "vauchi (root)" "."; fi
    local dir
    for dir in */; do
        [[ -e "${dir}.git" ]] || continue
        "$callback" "${dir%/}" "${dir%/}"
    done
}
"""


def git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
    ).stdout.strip()


def make_repo(path: Path, origin: Path) -> None:
    subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(origin)], check=True)
    subprocess.run(["git", "init", "-q", "-b", "main", str(path)], check=True)
    git(path, "config", "user.email", "test@example.invalid")
    git(path, "config", "user.name", "Test")
    git(path, "config", "commit.gpgsign", "false")
    (path / "README").write_text("seed\n", encoding="utf-8")
    git(path, "add", "README")
    git(path, "commit", "-q", "-m", "seed")
    git(path, "remote", "add", "origin", str(origin))
    git(path, "push", "-q", "-u", "origin", "main")


class GitMainWipTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        base = Path(self._tmp.name)
        self.ws = base / "ws"
        make_repo(self.ws, base / "root.git")
        for entry in ("justfile", "just"):
            subprocess.run(["cp", "-R", str(ROOT / entry), str(self.ws / entry)], check=True)
        helpers = self.ws / "scripts" / "scripts"
        helpers.mkdir(parents=True)
        (helpers / "output-helpers.sh").write_text(OUTPUT_HELPERS, encoding="utf-8")
        (helpers / "for-each-repo.sh").write_text(FOR_EACH_REPO, encoding="utf-8")
        (helpers / "git-helpers.sh").write_text(GIT_HELPERS, encoding="utf-8")
        # The copied recipes are tracked in the root's history, as in the
        # real workspace; only the screenshot below is new.
        (self.ws / ".gitignore").write_text("scripts/\ncore/\n", encoding="utf-8")
        git(self.ws, "add", "justfile", "just", ".gitignore")
        git(self.ws, "commit", "-q", "-m", "recipes")
        git(self.ws, "push", "-q")

        self.sub = self.ws / "core"
        make_repo(self.sub, base / "core.git")
        git(self.sub, "switch", "-q", "-c", "feature/work")
        (self.sub / "README").write_text("edited on a feature branch\n", encoding="utf-8")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def run_main_wip(self) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["just", "git", "main", "wip"],
            cwd=self.ws,
            env=dict(os.environ, JUST_UNSTABLE="1"),
            capture_output=True,
            text=True,
        )

    def test_an_untracked_file_on_main_is_left_untracked(self) -> None:
        (self.ws / "screenshot.png").write_bytes(b"\x89PNG")
        head_before = git(self.ws, "rev-parse", "HEAD")

        result = self.run_main_wip()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(git(self.ws, "rev-parse", "HEAD"), head_before,
                         "a repo already on main gets no WIP commit")
        self.assertEqual(git(self.ws, "status", "--porcelain"), "?? screenshot.png")

    def test_work_on_a_feature_branch_is_still_saved_as_wip(self) -> None:
        result = self.run_main_wip()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(git(self.sub, "branch", "--show-current"), "main")
        self.assertTrue(
            git(self.sub, "log", "-1", "--format=%s", "feature/work").startswith("wip: checkpoint"),
            "the feature branch keeps its work as a WIP commit",
        )

    def test_main_migrates_the_old_android_checkout_without_losing_feature_work(self) -> None:
        ignore = self.ws / ".gitignore"
        ignore.write_text(ignore.read_text() + "/android/\n/android-app/\n")
        git(self.ws, "add", ".gitignore")
        git(self.ws, "commit", "-qm", "ignore application checkouts")
        git(self.ws, "push", "-q")
        old = self.ws / "android"
        make_repo(old, self.ws.parent / "android.git")
        git(old, "switch", "-qc", "feature/rename")
        (old / "README").write_text("Android work before migration\n")

        result = self.run_main_wip()

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        new = self.ws / "android-app"
        self.assertTrue(new.is_dir(), result.stdout)
        self.assertFalse(old.exists())
        self.assertEqual(git(new, "branch", "--show-current"), "main")
        self.assertEqual(git(new, "show", "feature/rename:README"),
                         "Android work before migration")
        self.assertEqual(git(new, "status", "--porcelain"), "")

    def test_sync_migrates_android_and_preserves_its_uncommitted_feature_work(self) -> None:
        helpers = self.ws / "scripts/scripts"
        (helpers / "output-helpers.sh").write_text(OUTPUT_HELPERS + "\n" +
            "progress_ok() { :; }; progress_info() { :; }; progress_fail() { :; }; summary_mix() { :; }\n")
        (helpers / "path-overrides.sh").write_text("#!/bin/sh\nexit 1\n")
        ignore = self.ws / ".gitignore"
        ignore.write_text(ignore.read_text() + "/android/\n/android-app/\n")
        git(self.ws, "add", ".gitignore")
        git(self.ws, "commit", "-qm", "ignore application checkouts")
        git(self.ws, "push", "-q")
        old = self.ws / "android"
        make_repo(old, self.ws.parent / "android.git")
        git(old, "switch", "-qc", "feature/rename")
        (old / "README").write_text("uncommitted Android work\n")
        head = git(old, "rev-parse", "HEAD")

        git(old, "remote", "set-url", "origin", "git@gitlab.com:vauchi/android.git")
        real_git = shutil.which("git")
        stub_dir = self.ws / "stub-bin"
        stub_dir.mkdir()
        stub = stub_dir / "git"
        stub.write_text("""#!/bin/sh
if [ "$1" = -C ] && [ "$3" = fetch ]; then
    location="${2%/}"
    case "${location##*/}" in
        android|android-app)
            url=$("$REAL_GIT" -C "$2" config --get remote.origin.url)
            printf '%s\\n' "$url" >> "$APP_FETCH_LOG"
            case "$url" in *vauchi/android.git) exit 73;; esac
            exit 0;;
    esac
fi
exec "$REAL_GIT" "$@"
""")
        stub.chmod(0o755)
        fetch_log = self.ws / "app-fetch.log"
        result = subprocess.run(["just", "git", "sync"], cwd=self.ws,
                                env={**os.environ, "JUST_UNSTABLE": "1",
                                     "PATH": str(stub_dir) + os.pathsep + os.environ["PATH"],
                                     "REAL_GIT": real_git, "APP_FETCH_LOG": str(fetch_log)},
                                capture_output=True, text=True)
        self.assertEqual(fetch_log.read_text().splitlines(),
                         ["git@gitlab.com:vauchi/android-app.git"])

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        new = self.ws / "android-app"
        self.assertTrue(new.is_dir(), result.stdout)
        self.assertFalse(old.exists())
        self.assertEqual(git(new, "branch", "--show-current"), "feature/rename")
        self.assertEqual(git(new, "rev-parse", "HEAD"), head)
        self.assertEqual((new / "README").read_text(), "uncommitted Android work\n")

    def test_every_app_hardware_and_display_clone_is_switched_to_main(self) -> None:
        components = (
            "android-display", "android-hw", "apple-display", "apple-hw",
            "cli-display", "gtk-display", "linux-app", "linux-hw", "qt-display",
            "tui-display", "windows-app", "windows-display", "windows-hw",
        )
        for name in components:
            repo = self.ws / name
            make_repo(repo, self.ws.parent / f"{name}.git")
            git(repo, "switch", "-q", "-c", "feature/component")
        result = self.run_main_wip()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual({name: git(self.ws / name, "branch", "--show-current") for name in components},
                         {name: "main" for name in components})

    def test_a_gitfile_clone_is_switched_like_a_git_directory_clone(self) -> None:
        repo = self.ws / "future-display"
        make_repo(repo, self.ws.parent / "future-display.git")
        metadata = self.ws.parent / "future-display-metadata"
        shutil.move(str(repo / ".git"), metadata)
        (repo / ".git").write_text(f"gitdir: {metadata}\n", encoding="utf-8")
        git(repo, "switch", "-q", "-c", "feature/component")
        result = self.run_main_wip()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(git(repo, "branch", "--show-current"), "main")

    def test_a_rejected_wip_hook_stops_before_switching_the_dirty_repo(self) -> None:
        hooks = self.sub / ".git" / "review-hooks"
        hooks.mkdir()
        hook = hooks / "pre-commit"
        hook.write_text("#!/bin/sh\necho deliberate-hook-refusal >&2\nexit 1\n", encoding="utf-8")
        hook.chmod(0o755)
        git(self.sub, "config", "core.hooksPath", str(hooks))
        result = self.run_main_wip()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("deliberate-hook-refusal", result.stdout + result.stderr)
        self.assertEqual(git(self.sub, "branch", "--show-current"), "feature/work")
        self.assertEqual((self.sub / "README").read_text(), "edited on a feature branch\n")

    def test_a_failed_pull_makes_the_main_recipe_fail(self) -> None:
        git(self.sub, "remote", "set-url", "origin", str(self.ws.parent / "missing-origin.git"))
        result = self.run_main_wip()
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("FAIL core", result.stdout)
