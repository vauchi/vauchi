# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest


ROOT = Path(__file__).resolve().parents[1]


class AndroidProjectMetadataTests(unittest.TestCase):
    def test_drift_configuration_matches_the_canonical_registry_and_platform_tag(self):
        with (ROOT / 'driftconfig.toml').open('rb') as stream:
            config = tomllib.load(stream)
        result = subprocess.run([sys.executable, str(ROOT / 'scripts/scripts/lib/repo-registry.py'), 'list'],
                                cwd=ROOT, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        registry = {line.split(':')[0]: line.split(':')[1:] for line in result.stdout.splitlines()}
        self.assertEqual(registry['android-app'], ['android-app', 'gradle'])
        repositories = {repo['name']: repo['path'].rstrip('/') for repo in config['workspace']['repos']}
        self.assertIn('android-app', repositories)
        self.assertEqual(repositories['android-app'], registry['android-app'][0])
        self.assertNotIn('android', repositories)
        self.assertEqual(config['concepts']['aliases']['android-app'], 'mobile')
        self.assertEqual(config['concepts']['aliases']['android'], 'mobile')

    def test_published_dashboard_reads_each_checkout_and_reports_its_actual_version(self):
        for name in ('android-app', 'android'):
            with self.subTest(checkout=name), tempfile.TemporaryDirectory() as scratch:
                workspace = Path(scratch)
                shutil.copy2(ROOT / 'justfile', workspace)
                shutil.copytree(ROOT / 'just', workspace / 'just')
                (workspace / 'CLAUDE.md').touch()
                helper = workspace / 'scripts/scripts/resolve-repo.sh'
                helper.parent.mkdir(parents=True)
                shutil.copy2(ROOT / 'scripts/scripts/resolve-repo.sh', helper)
                app = workspace / name
                (app / 'app').mkdir(parents=True)
                (app / '.git').touch()
                (app / 'app/build.gradle.kts').write_text('implementation("app.vauchi:vauchi-platform:0.112.7")\n')
                tools = workspace / 'bin'
                tools.mkdir()
                glab = tools / 'glab'
                glab.write_text('#!/bin/sh\ncase "$1" in auth) exit 0 ;; api) echo "[]" ;; *) exit 9 ;; esac\n')
                git = tools / 'git'
                git.write_text('''#!/usr/bin/env python3
from pathlib import Path
import json, os, sys
args = sys.argv[1:]
with open(os.environ['GIT_CALLS'], 'a') as output:
    output.write(json.dumps(args) + '\\n')
if args[0] != '-C':
    sys.exit(9)
if args[2] == 'ls-remote':
    print('abcdef refs/tags/v0.112.7')
elif args[2] == 'show':
    source = Path(args[1]) / args[3].split(':', 1)[1]
    if not source.is_file():
        sys.exit(1)
    print(source.read_text())
else:
    sys.exit(9)
''')
                glab.chmod(0o755)
                git.chmod(0o755)
                calls = workspace / 'git-calls'
                result = subprocess.run(['just', 'gitlab', 'published'], cwd=workspace,
                                        env={**os.environ, 'PATH': f"{tools}:{os.environ['PATH']}",
                                             'GIT_CALLS': str(calls), 'JUST_UNSTABLE': '1',
                                             'JUST_INVOCATION_DIRECTORY': str(workspace)},
                                        capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                row = next(line.split() for line in result.stdout.splitlines()
                           if line.startswith('android (consumer)'))
                self.assertEqual(row, ['android', '(consumer)', '0.112.7'])
                observed = [json.loads(line) for line in calls.read_text().splitlines()]
                self.assertIn(['-C', str(app), 'show', 'origin/main:app/build.gradle.kts'], observed)


if __name__ == '__main__':
    unittest.main()
