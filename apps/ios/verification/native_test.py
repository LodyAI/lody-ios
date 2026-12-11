"""The native runner reports every failed check and still fails the run."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

RUNNER = Path(__file__).with_name('native.py')
# Stands in for xcrun: compiles write a runnable file, except for the checks named in FAIL.
XCRUN = '''#!{python}
import os, sys
args = sys.argv[1:]
if '--show-sdk-path' in args:
    print('/sdk')
elif '-o' in args:
    output = args[args.index('-o') + 1]
    name = os.path.basename(output)
    if name in os.environ['FAIL'].split(','):
        sys.exit('error: ' + name + ' does not compile')
    with open(output, 'w') as file:
        file.write('#!/bin/sh\\necho ran ' + name + '\\n')
    os.chmod(output, 0o755)
'''


class NativeRunnerTest(unittest.TestCase):
    def run_checks(self, cases, fail=()):
        with tempfile.TemporaryDirectory() as tools:
            xcrun = Path(tools) / 'xcrun'
            xcrun.write_text(XCRUN.format(python=sys.executable))
            xcrun.chmod(0o755)
            command = [sys.executable, str(RUNNER), '--udid', 'owned-simulator']
            for case in cases:
                command += ['--case', case]
            return subprocess.run(command, capture_output=True, text=True, timeout=60, env={
                **os.environ, 'PATH': tools + os.pathsep + os.environ['PATH'], 'FAIL': ','.join(fail),
            })

    def test_later_checks_run_and_every_failure_is_reported(self):
        result = self.run_checks(['home-layout', 'watchdog', 'unified-patch', 'page-progress'], fail=['home-layout', 'unified-patch'])
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('ran watchdog', result.stdout)
        self.assertIn('ran page-progress', result.stdout)
        self.assertNotIn('ran home-layout', result.stdout)
        self.assertIn('2 native checks failed: home-layout, unified-patch', result.stdout)

    def test_failed_shared_setup_does_not_hide_the_checks(self):
        result = self.run_checks(['home-layout'], fail=['ChatEffortHeat.air'])
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn('ran home-layout', result.stdout)
        self.assertIn('1 native check failed: shaders', result.stdout)

    def test_passing_checks_pass_the_run(self):
        result = self.run_checks(['home-layout', 'watchdog'])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertNotIn('failed', result.stdout)


if __name__ == '__main__':
    unittest.main()
