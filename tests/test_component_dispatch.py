# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""@internal — execute real recipes with SDK process boundaries replaced."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
PACKAGES = {"android-hw": "gradle", "apple-hw": "swift", "windows-hw": "dotnet"}


class ComponentDispatchTests(unittest.TestCase):
    def run_recipe(self, operation, repo, quiet=False, failure=0, windows_only=False):
        with tempfile.TemporaryDirectory() as scratch:
            workspace = Path(scratch)
            shutil.copy2(ROOT / "justfile", workspace)
            shutil.copytree(ROOT / "just", workspace / "just")
            (workspace / "CLAUDE.md").touch()
            (workspace / "scripts").symlink_to(ROOT / "scripts", target_is_directory=True)
            registry = []
            for name, ecosystem in PACKAGES.items():
                ops = ["build", "test"] + (["lint"] if ecosystem == "gradle" else [])
                if ecosystem == "swift":
                    ops += ["fmt", "lint"]
                registry.append(
                    f'[[repo]]\nname="{name}"\npath="{name}"\necosystem="{ecosystem}"\n'
                    f'public=true\nops={ops!r}\nscenario_root=true\n'
                )
                (workspace / name).mkdir()
            (workspace / "repos.toml").write_text("\n".join(registry))
            tools = workspace / "bin"
            tools.mkdir()
            log = workspace / "commands.log"
            for name in ("swift", "swiftformat", "swiftlint", "dotnet"):
                executable = tools / name
                executable.write_text(
                    f'#!/bin/sh\nprintf "{name} %s\\n" "$*" >> "$TOOL_LOG"\nexit "$TOOL_EXIT"\n'
                )
                executable.chmod(0o755)
            uname = tools / "uname"
            uname.write_text('#!/bin/sh\necho Darwin\n')
            uname.chmod(0o755)
            gradle = workspace / "android-hw/gradlew"
            gradle.write_text('#!/bin/sh\nprintf "gradlew %s\\n" "$*" >> "$TOOL_LOG"\nexit "$TOOL_EXIT"\n')
            gradle.chmod(0o755)
            (workspace / "apple-hw/Package.swift").write_text("// swift-tools-version: 5.9\n")
            framework = "net8.0-windows10.0.22621.0" if windows_only else "net8.0"
            for path in ("src/Hw/Hw.csproj", "tests/Hw.Tests/Hw.Tests.csproj"):
                project = workspace / "windows-hw" / path
                project.parent.mkdir(parents=True)
                project.write_text(f"<Project><PropertyGroup><TargetFramework>{framework}</TargetFramework></PropertyGroup></Project>")
            environment = {**os.environ, "PATH": f"{tools}:{os.environ['PATH']}",
                           "TOOL_LOG": str(log), "TOOL_EXIT": str(failure), "JUST_UNSTABLE": "1"}
            for name in ("_QR_SHARED_DIR", "VAUCHI_QUIET"):
                environment.pop(name, None)
            result = subprocess.run(["just", operation, repo, *(["--quiet"] if quiet else [])],
                                    cwd=workspace, env=environment, capture_output=True,
                                    text=True, timeout=30)
            return result, log.read_text().splitlines() if log.exists() else []

    def test_build_dispatches_each_component_to_its_package_tool(self):
        for repo, command in (("android-hw", "gradlew assembleDebug"),
                              ("apple-hw", "swift build"), ("windows-hw", "dotnet build")):
            with self.subTest(repo=repo):
                result, commands = self.run_recipe("build", repo)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual([" ".join(c.split()[:2]) for c in commands], [command])

    def test_test_dispatches_each_component_to_its_package_tool(self):
        for repo, command in (("android-hw", "gradlew test"),
                              ("apple-hw", "swift test"), ("windows-hw", "dotnet test")):
            with self.subTest(repo=repo):
                result, commands = self.run_recipe("test", repo)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual([" ".join(c.split()[:2]) for c in commands], [command])

    def test_check_runs_only_declared_phases_in_both_modes(self):
        expected = {
            "android-hw": ["gradlew lint", "gradlew test"],
            "apple-hw": ["swiftformat --lint", "swiftlint lint", "swift test"],
            "windows-hw": ["dotnet test"],
        }
        for repo, wanted in expected.items():
            for quiet in (False, True):
                with self.subTest(repo=repo, quiet=quiet):
                    result, commands = self.run_recipe("check", repo, quiet=quiet)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    self.assertCountEqual([" ".join(c.split()[:2]) for c in commands], wanted)

    def test_backend_failure_is_not_hidden_by_any_component_runner(self):
        for repo in PACKAGES:
            for operation in ("build", "test", "check"):
                for quiet in (False, True):
                    with self.subTest(repo=repo, operation=operation, quiet=quiet):
                        result, commands = self.run_recipe(operation, repo, quiet=quiet, failure=9)
                        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                        self.assertNotEqual(commands, [], "the package tool was never invoked")

    def test_windows_only_projects_are_not_reported_as_executed_on_macos(self):
        for operation in ("build", "test"):
            with self.subTest(operation=operation):
                result, commands = self.run_recipe(operation, "windows-hw", windows_only=True)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("no compatible .NET", result.stdout + result.stderr)
                self.assertEqual(commands, [])


if __name__ == "__main__":
    unittest.main()
