# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""A broken git credential helper stops `just git` before the first repository (vauchi/private#1547).

On 2026-12-09 `just git main` updated twenty public repositories and then
asked `Username for 'https://gitlab.com':` at the first private one. The
credential helper (`glab auth git-credential`) could not start because its
config file had mode 640. Public repositories fetch anonymously, so the
helper's own message never reached the recipe output.
"""

from pathlib import Path
import os
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
HOST = "git.example.invalid"
RECIPE_FILES = ("git.just", "git-wip.just", "git-audit.just")
RECIPE_HEADER = re.compile(r"^(?P<name>[a-z][a-z0-9-]*)(?P<params>(?: [^:]*)?):(?!=)")
REMOTE_CALL = re.compile(r"\bgit\b.*\b(fetch|pull|push|ls-remote)\b")

# Stand-ins for the vauchi/scripts helpers the recipes source: that repo
# is not part of the root checkout in CI.
OUTPUT_HELPERS = """GREEN=""; RED=""; YELLOW=""; DIM=""; NC=""
timer_start() { :; }
timer_elapsed() { echo 0s; }
header() { echo "== $*"; }
status_ok() { echo "ok $1: $2"; }
status_fail() { echo "FAIL $1: $2"; }
status_info() { echo "info $1: $2"; }
status_skip() { echo "skip $1: $2"; }
progress_ok() { echo "ok $3: $4"; }
progress_fail() { echo "FAIL $3: $4"; }
progress_info() { echo "info $3: $4"; }
summary_mix() { :; }
out_begin() { :; }
out_ok() { echo "ok $1: $2"; }
out_fail() { echo "FAIL $1: $2"; }
out_info() { echo "info $1: $2"; }
out_end() { :; }
"""
GIT_HELPERS = """is_branch_in_main() { return 1; }
list_merged_branches() { :; }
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

# glab's words on 2026-12-09, shortened.
HELPER_ERROR = "config.yml has the permissions 640, but glab requires 600."
BROKEN_HELPER = f"""#!/bin/sh
echo "$1" >> "$HELPER_LOG"
echo "failed to read configuration: {HELPER_ERROR}" >&2
exit 1
"""
ANSWERING_HELPER = """#!/bin/sh
echo "$1" >> "$HELPER_LOG"
[ "$1" = get ] || exit 0
printf 'username=oauth2\\npassword=s3cret-from-helper\\n'
"""
EMPTY_HELPER = """#!/bin/sh
echo "$1" >> "$HELPER_LOG"
"""
ASKPASS = """#!/bin/sh
echo "$1" >> "$ASKPASS_LOG"
echo typed-by-hand
"""


def git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
    ).stdout.strip()


def make_repo(path: Path, origin: str) -> None:
    subprocess.run(["git", "init", "-q", "-b", "main", str(path)], check=True)
    git(path, "config", "user.email", "test@example.invalid")
    git(path, "config", "user.name", "Test")
    git(path, "config", "commit.gpgsign", "false")
    (path / "README").write_text("seed\n", encoding="utf-8")
    git(path, "add", "README")
    git(path, "commit", "-q", "-m", "seed")
    git(path, "remote", "add", "origin", origin)


def recipes_that_reach_a_remote() -> dict[str, list[str]]:
    """Recipe name -> a placeholder for each parameter without a default."""
    found: dict[str, list[str]] = {}
    for file_name in RECIPE_FILES:
        name, placeholders = None, []
        for line in (ROOT / "just" / file_name).read_text(encoding="utf-8").splitlines():
            header = RECIPE_HEADER.match(line)
            if header:
                name = header["name"]
                placeholders = ["x" for param in header["params"].split() if "=" not in param]
            elif name and line[:1] in (" ", "\t") and not line.lstrip().startswith("#"):
                if REMOTE_CALL.search(line) and "stash push" not in line:
                    found[name] = placeholders
    return found


class GitCredentialCheck(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        base = Path(self._tmp.name)
        self.ws = base / "ws"
        subprocess.run(
            ["git", "init", "-q", "--bare", "-b", "main", str(base / "root.git")], check=True
        )
        make_repo(self.ws, str(base / "root.git"))
        for entry in ("justfile", "just"):
            subprocess.run(["cp", "-R", str(ROOT / entry), str(self.ws / entry)], check=True)
        helpers = self.ws / "scripts" / "scripts"
        helpers.mkdir(parents=True)
        (helpers / "output-helpers.sh").write_text(OUTPUT_HELPERS, encoding="utf-8")
        (helpers / "for-each-repo.sh").write_text(FOR_EACH_REPO, encoding="utf-8")
        (helpers / "git-helpers.sh").write_text(GIT_HELPERS, encoding="utf-8")
        (self.ws / ".gitignore").write_text("scripts/\ncore/\ndocs/\nrelay/\n", encoding="utf-8")
        git(self.ws, "add", "justfile", "just", ".gitignore")
        git(self.ws, "commit", "-q", "-m", "recipes")
        git(self.ws, "push", "-q", "-u", "origin", "main")

        self.core = self.ws / "core"
        make_repo(self.core, f"https://{HOST}/vauchi/core.git")

        self.home = base / "home"
        self.home.mkdir()
        self.gitconfig = self.home / ".gitconfig"
        self.gitconfig.write_text("", encoding="utf-8")
        self.stubs = base / "stubs"
        self.stubs.mkdir()
        self.helper_log = base / "helper.log"
        self.askpass_log = base / "askpass.log"

    def use_helper(self, script: str, key: str = f"credential.https://{HOST}.helper") -> None:
        helper = self.stubs / "credential-helper"
        helper.write_text(script, encoding="utf-8")
        subprocess.run(
            ["git", "config", "--file", str(self.gitconfig), key, f"!sh '{helper}'"], check=True
        )

    def just_git(self, *args: str, **extra_env: str) -> subprocess.CompletedProcess:
        return self.just("git", *args, **extra_env)

    def just(self, *args: str, **extra_env: str) -> subprocess.CompletedProcess:
        inherited = {
            key: value
            for key, value in os.environ.items()
            if key not in ("GIT_ASKPASS", "SSH_ASKPASS", "GIT_TERMINAL_PROMPT")
        }
        return subprocess.run(
            ["just", *args],
            cwd=self.ws,
            env={
                **inherited,
                "JUST_UNSTABLE": "1",
                "HOME": str(self.home),
                "XDG_CONFIG_HOME": str(self.home / ".config"),
                "GIT_CONFIG_GLOBAL": str(self.gitconfig),
                "GIT_CONFIG_NOSYSTEM": "1",
                "HELPER_LOG": str(self.helper_log),
                "ASKPASS_LOG": str(self.askpass_log),
                **extra_env,
            },
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=120,
        )

    def test_every_recipe_that_reaches_a_remote_stops_before_its_first_repository(self) -> None:
        self.use_helper(BROKEN_HELPER)
        recipes = recipes_that_reach_a_remote()
        self.assertLessEqual({"main", "fetch", "sync", "push-all", "branch-health"}, set(recipes))

        for name, placeholders in sorted(recipes.items()):
            with self.subTest(recipe=name):
                result = self.just_git(name, *placeholders)

                self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
                self.assertEqual(result.stdout, "", "no repository is touched")
                self.assertIn(f"https://{HOST}", result.stderr)
                self.assertIn(HELPER_ERROR, result.stderr)

    def test_a_helper_with_nothing_stored_stops_the_run_too(self) -> None:
        self.use_helper(EMPTY_HELPER)

        result = self.just_git("fetch")

        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual(result.stdout, "")
        self.assertIn(f"https://{HOST}", result.stderr)
        self.assertIn("printed no error", result.stderr)

    def test_a_helper_that_answers_lets_the_run_start_and_its_secret_stays_unprinted(self) -> None:
        self.use_helper(ANSWERING_HELPER)

        result = self.just_git("_credentials")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout + result.stderr, "")
        self.assertEqual(self.helper_log.read_text(encoding="utf-8"), "get\n")

    def test_a_host_shared_by_several_repositories_is_asked_once(self) -> None:
        self.use_helper(ANSWERING_HELPER)
        make_repo(self.ws / "docs", f"https://{HOST}/vauchi/docs.git")
        make_repo(self.ws / "relay", f"https://{HOST}/vauchi/relay.git")

        result = self.just_git("_credentials")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.helper_log.read_text(encoding="utf-8"), "get\n")

    def test_without_a_helper_git_is_left_to_fetch_anonymously(self) -> None:
        result = self.just_git("_credentials")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stderr, "")

    def test_an_ssh_remote_is_not_checked(self) -> None:
        self.use_helper(BROKEN_HELPER, key="credential.helper")
        git(self.core, "remote", "set-url", "origin", "git@gitlab.com:vauchi/core.git")

        result = self.just_git("_credentials")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse(self.helper_log.exists(), "the helper is not run for an SSH remote")

    def test_a_remote_url_that_carries_its_own_token_needs_no_helper(self) -> None:
        self.use_helper(BROKEN_HELPER)
        git(self.core, "remote", "set-url", "origin",
            f"https://oauth2:s3cret-in-url@{HOST}/vauchi/core.git")

        result = self.just_git("_credentials")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stdout + result.stderr, "")
        self.assertFalse(self.helper_log.exists())

    def test_the_message_names_the_host_without_the_user_in_the_remote_url(self) -> None:
        self.use_helper(BROKEN_HELPER)
        git(self.core, "remote", "set-url", "origin", f"https://deploy-user@{HOST}/vauchi/core.git")

        result = self.just_git("_credentials")

        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(f"https://{HOST}", result.stderr)
        self.assertNotIn("deploy-user", result.stderr)

    def test_with_an_askpass_program_the_run_goes_on_with_a_warning_and_no_dialog_opens(self) -> None:
        # An askpass program can still supply the credential the helper
        # did not, so the helper's failure does not decide the run.
        self.use_helper(BROKEN_HELPER)
        askpass = self.stubs / "askpass"
        askpass.write_text(ASKPASS, encoding="utf-8")
        askpass.chmod(0o755)
        subprocess.run(
            ["git", "config", "--file", str(self.gitconfig), "core.askPass", str(askpass)],
            check=True,
        )

        for variable in ("GIT_ASKPASS", "SSH_ASKPASS"):
            with self.subTest(askpass=variable):
                result = self.just_git("_credentials", **{variable: str(askpass)})

                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"https://{HOST}", result.stderr)
                self.assertIn(HELPER_ERROR, result.stderr)
                self.assertFalse(self.askpass_log.exists(), "the check itself asks nobody")

    def test_session_init_stops_before_it_holds_the_slot_or_fetches(self) -> None:
        # session-init fetches every repository with stderr discarded: a
        # broken helper showed there as a username prompt per repository,
        # or as "offline?" without a terminal.
        self.use_helper(BROKEN_HELPER)

        result = self.just("session-init")

        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertNotIn("── slot ──", result.stdout)
        self.assertFalse((self.ws / ".slot.lock").exists(), "the slot is not held")
        self.assertIn(f"https://{HOST}", result.stderr)
        self.assertIn(HELPER_ERROR, result.stderr)

    def test_session_init_goes_on_when_the_helper_answers(self) -> None:
        self.use_helper(ANSWERING_HELPER)

        # The fixture workspace has no hooks to install, so the run ends
        # there; only what happens up to the slot is asserted.
        result = self.just("session-init")

        self.assertIn("── slot ──", result.stdout, result.stderr)
        self.assertNotIn("git credentials", result.stderr)
        self.assertEqual(self.helper_log.read_text(encoding="utf-8"), "get\n")



if __name__ == "__main__":
    unittest.main()
