# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later
"""@internal — run Android recipes against only the renamed app checkout."""

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class AndroidCheckoutRecipeTests(unittest.TestCase):
    CHECKOUT = "android-app"

    def setUp(self):
        self.scratch = tempfile.TemporaryDirectory()
        self.addCleanup(self.scratch.cleanup)
        self.workspace = Path(self.scratch.name)
        shutil.copy2(ROOT / "justfile", self.workspace)
        shutil.copytree(ROOT / "just", self.workspace / "just")
        self.checkout = self.CHECKOUT
        self.apk_debug = f"{self.checkout}/app/build/outputs/apk/debug/app-debug.apk"
        self.apk_release = f"{self.checkout}/app/build/outputs/apk/release/app-release.apk"
        self.write("CLAUDE.md", "")
        self.write(f"{self.checkout}/.git", "fixture checkout marker")
        self.write("scripts/scripts/resolve-repo.sh",
                   (ROOT / "scripts/scripts/resolve-repo.sh").read_text(), executable=True)
        self.tools = self.workspace / "bin"
        self.tools.mkdir()
        self.log = self.workspace / "commands.log"
        self.env = {
            **os.environ,
            "PATH": f"{self.tools}:{os.environ['PATH']}",
            "TOOL_LOG": str(self.log),
            "TOOL_EXIT": "0",
            "ANDROID_SERIAL": "fixture-device",
            "ANDROID_KEYSTORE_PATH": "/fixture/debug.keystore",
            "JUST_UNSTABLE": "1",
        }
        for name in ("_QR_SHARED_DIR", "VAUCHI_QUIET", "DT_GRADLE_ARGS"):
            self.env.pop(name, None)
        self.write(f"{self.checkout}/gradlew", (
            '#!/bin/sh\n'
            'printf "gradlew %s %s\\n" "$PWD" "$*" >> "$TOOL_LOG"\n'
            'exit "$TOOL_EXIT"\n'
        ), executable=True)
        self.write("core/scripts/build-android.sh", (
            '#!/bin/sh\n'
            'printf "native %s\\n" "$*" >> "$TOOL_LOG"\n'
        ), executable=True)
        self.write("bin/adb", (
            '#!/bin/sh\n'
            'printf "adb %s\\n" "$*" >> "$TOOL_LOG"\n'
            'case "$*" in\n'
            '  *"install -r "*) for arg do apk="$arg"; done; '
            '[ -f "$apk" ] || exit 7 ;;\n'
            '  *"shell pidof "*) echo 314 ;;\n'
            '  *"logcat -d"*) [ "${ADB_CRASH:-0}" = 0 ] || '
            'echo "FATAL EXCEPTION: fixture" ;;\n'
            'esac\n'
            'exit 0\n'
        ), executable=True)
        self.write("bin/sleep", '#!/bin/sh\nexit 0\n', executable=True)
        self.write(self.apk_debug, "debug fixture")
        self.write(self.apk_release, "release fixture")

    def write(self, path, content, executable=False):
        destination = self.workspace / path
        destination.parent.mkdir(parents=True, exist_ok=True)
        destination.write_text(content, encoding="utf-8")
        if executable:
            destination.chmod(0o755)
        return destination

    def run_recipe(self, *args):
        return subprocess.run(
            ["just", *args], cwd=self.workspace, env=self.env,
            capture_output=True, text=True, check=False, timeout=30,
        )

    def commands(self):
        lines = self.log.read_text().splitlines() if self.log.exists() else []
        normalized = []
        for line in lines:
            prefix, marker, apk = line.partition("install -r ")
            normalized.append(prefix + marker + str((self.workspace / apk).resolve()) if marker else line)
        return normalized

    def test_android_recipe_builds_the_renamed_checkout(self):
        result = self.run_recipe("android", "release")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.commands(), [
            "native release",
            f"gradlew {self.workspace}/{self.checkout} assembleRelease",
        ])

    def test_android_default_recipe_builds_the_actual_checkout(self):
        result = self.run_recipe("android")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.commands(), [
            "native debug",
            f"gradlew {self.workspace}/{self.checkout} assembleDebug",
        ])

    def test_android_checks_run_in_the_renamed_checkout(self):
        result = self.run_recipe("check-android")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.commands(), [
            f"gradlew {self.workspace}/{self.checkout} {operation}"
            for operation in ("lint", "assembleDebug", "test")
        ])

    def test_failed_checkout_lookup_never_runs_gradle_in_the_workspace(self):
        self.write('bin/bash', '#!/bin/sh\nexec /bin/bash "$@"\n', executable=True)
        self.write('scripts/scripts/resolve-repo.sh', 'repo_dir() { return 19; }\n')
        self.write('gradlew', '#!/bin/sh\nprintf "wrong-root\\n" >> "$TOOL_LOG"\n', executable=True)
        for recipe in (('android', 'debug'), ('check-android',)):
            with self.subTest(recipe=recipe):
                result = self.run_recipe(*recipe)
                self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertNotIn('wrong-root', self.commands())

    def test_android_checks_propagate_gradle_failure(self):
        self.env["TOOL_EXIT"] = "9"
        result = self.run_recipe("check-android")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(self.commands(), [
            f"gradlew {self.workspace}/{self.checkout} lint",
        ])

    def test_run_android_installs_the_apk_from_the_renamed_checkout(self):
        result = self.run_recipe("run", "android")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.commands(), [
            "native release",
            f"gradlew {self.workspace}/{self.checkout} assembleRelease",
            f"adb install -r {self.workspace / self.apk_release}",
            "adb shell am start -n app.vauchi/.MainActivity",
        ])

    def test_device_packaging_copies_native_and_kotlin_bindings(self):
        self.write("core/target/aarch64-linux-android/release/libvauchi_platform.so", "native fixture")
        kotlin = "uniffi/vauchi_platform/vauchi_platform.kt"
        self.write(f"core/target/bindings/android/kotlin/{kotlin}", "kotlin fixture")
        stale = self.write(f"{self.checkout}/app/src/main/kotlin/{kotlin}", "stale")
        self.write("scripts/scripts/check-binding-abi.sh", (
            '#!/bin/sh\n'
            'printf "abi %s\\n" "$*" >> "$TOOL_LOG"\n'
        ), executable=True)
        result = self.run_recipe("_dt-package-android", "core")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        native = f"{self.checkout}/app/src/main/jniLibs/arm64-v8a/libvauchi_platform.so"
        bindings = f"{self.checkout}/app/src/local-bindings/kotlin/{kotlin}"
        self.assertEqual((self.workspace / native).is_file(), True)
        self.assertEqual((self.workspace / native).read_text(), "native fixture")
        self.assertEqual((self.workspace / bindings).read_text(), "kotlin fixture")
        self.assertFalse(stale.exists())
        self.assertFalse((self.workspace / ("android" if self.checkout == "android-app" else "android-app")).exists())
        self.assertEqual(self.commands(), [
            f"abi --platform android --artifact {self.workspace}/{native} "
            f"--bindings {self.workspace}/{bindings}",
        ])

    def test_device_build_uses_the_renamed_checkout_and_local_bindings(self):
        result = self.run_recipe("_dt-build-android")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.commands(), [
            f"gradlew {self.workspace}/{self.checkout} assembleDebug -PlocalBindings",
        ])

    def test_device_install_uses_the_renamed_checkout(self):
        result = self.run_recipe("_dt-install-android")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.commands(), [
            f"adb -s fixture-device install -r {self.workspace / self.apk_debug}",
        ])

    def test_release_smoke_uses_renamed_apk_and_retrace_paths(self):
        self.env["ADB_CRASH"] = "1"
        result = self.run_recipe("device-smoke-release")
        self.assertNotEqual(result.returncode, 0)
        commands = self.commands()
        self.assertEqual(commands[:1], [
            f"gradlew {self.workspace}/{self.checkout} assembleRelease -PlocalBindings",
        ])
        self.assertIn(f"adb -s fixture-device install -r {self.workspace / self.apk_release}", commands)
        mapping = next(line.removeprefix("Retrace with: ") for line in result.stdout.splitlines()
                       if line.startswith("Retrace with: "))
        self.assertEqual((self.workspace / mapping).resolve(),
                         self.workspace / self.checkout / "app/build/outputs/mapping/release/mapping.txt")
        self.assertEqual(commands[-1], "adb -s fixture-device uninstall app.vauchi")

    def test_permission_test_uses_the_renamed_checkout(self):
        result = self.run_recipe("dt-android-permission-test")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.commands(), [
            f"gradlew {self.workspace}/{self.checkout} connectedDebugAndroidTest -PlocalBindings "
            "-Pandroid.testInstrumentationRunnerArguments.class=app.vauchi.ui.PermissionDeniedExchangeTest",
        ])

    def test_core_freshness_reports_bindings_from_the_renamed_checkout(self):
        self.write(f"{self.checkout}/app/src/local-bindings/kotlin/fixture.kt", "bindings")
        self.write("scripts/scripts/output-helpers.sh", "GREEN=''\nYELLOW=''\nDIM=''\nNC=''\n")
        self.write("scripts/scripts/core-pins.py", "pass\n")
        self.write("bin/git", (
            '#!/bin/sh\n'
            'case "$3" in\n'
            ' rev-parse) echo abcdef012345 ;;\n'
            ' log) echo fixture ;;\n'
            ' describe) echo v1.0.0 ;;\n'
            ' rev-list) echo 0 ;;\n'
            'esac\n'
        ), executable=True)
        result = self.run_recipe("core-freshness")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        status = next(line.split() for line in result.stdout.splitlines()
                      if line.strip().startswith("Android:"))
        self.assertEqual(status, ["Android:", "wired"])


class LegacyAndroidCheckoutRecipeTests(AndroidCheckoutRecipeTests):
    CHECKOUT = "android"


if __name__ == "__main__":
    unittest.main()
