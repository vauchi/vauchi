# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

"""`just commit-repo` takes its message as text, never as shell (vauchi/private#1548).

On 2026-12-09 the recipe ended in a shell syntax error for every message
with a `Tools used: "Claude (Anthropic)"` trailer: the message was pasted
into the script between double quotes, so its own quotes closed them.
"""

from pathlib import Path
import os
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
TRAILER = 'Tools used: "Claude (Anthropic)"'


def git(repo: Path, *args: str) -> str:
    return subprocess.run(
        ["git", "-C", str(repo), *args], check=True, capture_output=True, text=True
    ).stdout


class CommitRepoTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.ws = Path(self._tmp.name) / "ws"
        self.ws.mkdir()
        for entry in ("justfile", "just"):
            subprocess.run(["cp", "-R", str(ROOT / entry), str(self.ws / entry)], check=True)
        self.repo = self.ws / "core"
        subprocess.run(["git", "init", "-q", "-b", "main", str(self.repo)], check=True)
        git(self.repo, "config", "user.email", "test@example.invalid")
        git(self.repo, "config", "user.name", "Test")
        git(self.repo, "config", "commit.gpgsign", "false")
        git(self.repo, "config", "core.hooksPath", str(self.repo / ".git" / "no-hooks"))
        (self.repo / "README").write_text("seed\n", encoding="utf-8")
        git(self.repo, "add", "README")
        git(self.repo, "commit", "-q", "-m", "seed")
        (self.repo / "README").write_text("changed\n", encoding="utf-8")

    def commit(self, message: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["just", "commit-repo", "core", message],
            cwd=self.ws,
            env=dict(os.environ, JUST_UNSTABLE="1"),
            capture_output=True,
            text=True,
        )

    def head_message(self) -> str:
        return git(self.repo, "log", "-1", "--format=%B").strip()

    def test_a_message_with_double_quotes_is_committed_as_written(self) -> None:
        message = f'fix: the gate says "no" when it means no\n\n{TRAILER}'

        result = self.commit(message)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.head_message(), message)

    def test_shell_syntax_in_a_message_is_text_and_runs_nothing(self) -> None:
        message = "docs: $(touch ran-substitution) `touch ran-backticks` $HOME 'single' \\ end"

        result = self.commit(message)

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.head_message(), message)
        for marker in ("ran-substitution", "ran-backticks"):
            self.assertEqual(list(self.ws.rglob(marker)), [], f"{marker} was created")

    def test_a_plain_message_still_commits(self) -> None:
        result = self.commit("chore: plain")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.head_message(), "chore: plain")
        self.assertEqual(git(self.repo, "status", "--porcelain"), "")


if __name__ == "__main__":
    unittest.main()
