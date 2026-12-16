"""Run offline UI baselines on a managed Simulator lease; see README.md."""
import argparse
import json
import os
from pathlib import Path
import signal
import select
import shutil
import subprocess
import sys
import time
from orchestrator import run_batches
from driver import UI, allow_custom_scheme, launch_covered
import pad as pad_motion

ROOT = Path(__file__).resolve().parents[4]
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
from simulator import DEVICE_TYPES, run_with_simulator, SimulatorPool

BATCHES = {
    'pages': ['navigation', 'home-grouping-crash', 'home-status-drag', 'morph', 'sheet-zoom-project'],
    'send': ['create-parity', 'create-keyboard', 'create-composer-resize',
             'send-scroll-normal', 'send-scroll-guide', 'send-scroll-queue'],
}
SUITES = {
    'core-home': ['navigation', 'home-grouping-crash'],
    'core-send': ['create-parity', 'create-composer-resize', 'send-scroll-normal'],
}
SUITES['core'] = SUITES['core-home'] + SUITES['core-send']
PHONE_CASES = [case for batch in BATCHES.values() for case in batch]
PAD_CASES = ['ipad-create', 'ipad-chrome', 'ipad-sidebar']
CASES = PHONE_CASES + PAD_CASES
HOME_CASES = set(BATCHES['pages'] + PAD_CASES)
PREVIEW = {
    'create-parity': ('create-parity', 'create-session-input'),
    'create-keyboard': ('create-parity', 'create-session-input'),
    'create-composer-resize': ('create-parity', 'create-session-input'),
    **{case: (case, 'send-status') for case in BATCHES['send'] if case.startswith('send-scroll-')},
}
TIMEOUTS = {'navigation': 900, 'morph': 300, 'create-parity': 300, 'ipad-chrome': 360, 'ipad-sidebar': 360}


def script_for(case):
    name = 'send-scroll' if case.startswith('send-scroll-') else case
    return Path(__file__).with_name(f'{name}.py')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        '--udid',
        default=os.environ.get('LODY_VERIFY_UDID') or None,
        help='Existing Simulator; omit to lease a clean Lody Verify Simulator',
    )
    parser.add_argument('--app', required=True, type=Path)
    parser.add_argument('--output', type=Path, default=ROOT / '.artifacts/ui')
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument('--case', choices=CASES)
    selection.add_argument('--batch', choices=BATCHES)
    selection.add_argument('--suite', choices=SUITES, help='Named case set; core* is the PR regression')
    selection.add_argument('--parallel', action='store_true', help='Run native batches on separate leased Simulators')
    parser.add_argument('--language', choices=['en'], default='en', help='UI verification runs in English only')
    parser.add_argument('--appearance', choices=['light', 'dark'], help='One appearance; omit to run light and dark, or light only for --suite core')
    parser.add_argument('--fail-fast', action='store_true', help='Stop after the first failed case')
    parser.add_argument(
        '--embedded',
        action='store_true',
        help=argparse.SUPPRESS,
    )
    parser.add_argument(
        '--require-video',
        action=argparse.BooleanOptionalAction,
        default=None,
        help='Require a captured run.mp4; --suite core defaults to off',
    )
    args = parser.parse_args()
    if args.parallel and args.udid:
        parser.error('--parallel owns its Simulator leases; omit --udid')
    args.output = args.output.resolve()
    # Stale evidence is replaced in place; only a run needing A/B comparison picks a different --output.
    if any((args.output / marker).exists() for marker in ['results.json', 'batches.json', 'environment.json']):
        shutil.rmtree(args.output)
    args.output.mkdir(parents=True, exist_ok=True)
    if args.parallel:
        commands = {
            batch: [sys.executable, __file__, '--app', str(args.app.resolve()), '--batch', batch,
                    '--output', str(args.output / batch),
                    '--language', args.language, '--embedded']
            for batch in BATCHES
        }
        raise SystemExit(run_batches(commands, args.output))
    selected = PHONE_CASES
    if args.suite:
        selected = SUITES[args.suite]
    elif args.batch:
        selected = BATCHES[args.batch]
    elif args.case:
        selected = [args.case]
    core_suite = args.suite is not None
    if args.appearance:
        appearances = [args.appearance]
    elif core_suite:
        appearances = ['light']
    else:
        appearances = ['light', 'dark']
    fail_fast = args.fail_fast
    if args.require_video is None:
        require_video = not core_suite
    else:
        require_video = args.require_video
    if args.udid is None:
        verify_name = f'UI {args.batch}' if args.batch else 'UI'
        if args.suite is not None:
            verify_name = f'UI {args.suite}'
        if args.case is not None:
            verify_name = args.case.replace('-', ' ').title()
        command = [sys.executable, __file__, *sys.argv[1:]]
        device_type = DEVICE_TYPES['ipad'] if args.case in PAD_CASES else DEVICE_TYPES['iphone']
        raise SystemExit(
            run_with_simulator(
                SimulatorPool(device_type=device_type), verify_name, command
            )
        )
    def sim(*command, check=True, timeout=60):
        # A freshly booted iOS 27 Simulator can ignore the first spawn for a minute.
        last = None
        for _ in range(3):
            try:
                return subprocess.run(['xcrun', 'simctl', *command], check=check, timeout=timeout, capture_output=True, text=True)
            except subprocess.TimeoutExpired as error:
                last = error
                time.sleep(2)
        raise last

    def terminate_app():
        # Reinstall/reset can already have stopped the app. Some runtime versions
        # wait indefinitely when asked to terminate an absent UIKit process.
        running = sim('spawn', args.udid, 'launchctl', 'list').stdout.splitlines()
        if any(line.split()[0].isdigit() and 'UIKitApplication:ai.lody.mobile[' in line for line in running):
            sim('terminate', args.udid, 'ai.lody.mobile', check=False)

    results = []
    links_ready = False
    # Each worker owns only its Simulator lease and native app process.
    try:
        (args.output / 'environment.json').write_text(json.dumps({
            'node': subprocess.check_output(['node', '--version'], text=True).strip(),
            'batch': args.batch, 'suite': args.suite, 'cases': selected, 'appearances': appearances,
            'failFast': fail_fast, 'requireVideo': require_video, 'native': True,
            'udid': args.udid, 'app': str(args.app.resolve()), 'language': args.language,
            'baseCommit': subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip(),
            'worktreeDirty': bool(subprocess.check_output(['git', 'status', '--porcelain'], cwd=ROOT, text=True).strip()),
            'xcode': subprocess.check_output(['xcodebuild', '-version'], text=True).strip(),
            'axe': subprocess.check_output(['axe', '--version'], text=True).strip(),
        }, indent=2))
        sim('spawn', args.udid, 'defaults', 'write', 'com.apple.keyboard.preferences', 'AutomaticMinimizationEnabled', '-bool', 'false')
        # A Chinese App Language otherwise brings up the pinyin IME, which buffers typed
        # fixture text as composition instead of committing it to the field.
        sim('spawn', args.udid, 'defaults', 'write', 'com.apple.Preferences', 'AppleKeyboards', '-array', 'en_US@sw=QWERTY')
        # A pending autocorrection is accepted by the next touch anywhere outside the field, so
        # typed fixture text would change with whatever the keyboard has learned on this device.
        sim('spawn', args.udid, 'defaults', 'write', 'com.apple.keyboard.preferences', 'KeyboardAutocorrection', '-bool', 'false')
        keyboard = args.output / 'software-keyboard'
        for attempt in range(2):
            try:
                subprocess.run(['xcrun', 'clang', '-fobjc-arc', '-framework', 'Foundation', str(Path(__file__).with_name('software-keyboard.m')), '-o', str(keyboard)], check=True, timeout=300)
                break
            except subprocess.TimeoutExpired:
                if attempt:
                    raise
        developer_dir = subprocess.check_output(['xcode-select', '-p'], text=True, timeout=15).strip()
        for attempt in range(3):
            try:
                subprocess.run([str(keyboard), developer_dir, args.udid], check=True, timeout=60)
                break
            except subprocess.TimeoutExpired:
                if attempt == 2:
                    raise
                time.sleep(1)
        sim('install', args.udid, str(args.app.resolve()))
        sim('ui', args.udid, 'content_size', 'large')
        cases = sorted(HOME_CASES.intersection(selected)) + [case for case in selected if case not in HOME_CASES]
        for appearance in appearances:
            sim('ui', args.udid, 'appearance', appearance)
            for case in cases:
                output = args.output / appearance / case
                ui = UI(args.udid, output)
                recording = None
                started = time.monotonic()
                result = {'case': case, 'appearance': appearance, 'language': args.language, 'status': 'failed'}
                try:
                    result['appLifecycle'] = 'launch'
                    terminate_app()
                    launch = ['launch', args.udid, 'ai.lody.mobile', '--ui-verify']
                    if case in HOME_CASES:
                        launch.append('--ui-verify-home')
                    if case == 'home-grouping-crash':
                        launch.append('--ui-verify-sticky-groups')
                    if case == 'home-status-drag':
                        launch.append('--ui-review-status')
                    if case == 'navigation':
                        launch.append('--ui-verify-session-tabs')
                    if case in {'morph', 'sheet-zoom-project', *PAD_CASES}:
                        launch.append('--ui-verify-mentions')
                    if case.startswith('send-scroll-') or case == 'ipad-chrome':
                        launch.append('--ui-verify-throw')
                    launch += ['-AppleLanguages', f'({args.language})', '-AppleLocale', 'en_US',
                               '-AppleKeyboards', '(en_US@sw=QWERTY)']
                    sim(*launch)
                    processes = sim('spawn', args.udid, 'launchctl', 'list').stdout.splitlines()
                    result['appPid'] = next((line.split()[0] for line in processes if 'UIKitApplication:ai.lody.mobile[' in line), None)
                    assert result['appPid'], 'Lody process is missing'
                    activated = time.monotonic()

                    def verify_ready(items):
                        global activated
                        if any(item.get('AXUniqueId') == 'ui-verify-ready' for item in items):
                            return True
                        # A cold AXe session can resign the app to SpringBoard before
                        # the first tree arrives. Bring it forward again, then keep waiting.
                        if launch_covered(items, result.get('appPid')) and time.monotonic() - activated >= 5:
                            activated = time.monotonic()
                            sim(*launch)
                        return False

                    ui.wait(verify_ready, 'Missing ui-verify-ready', timeout=180)
                    if not links_ready:
                        sim('openurl', args.udid, 'lody:///')
                        allow_custom_scheme(ui)
                        ui.element('ui-verify-ready')
                        links_ready = True
                    if require_video:
                        recording = subprocess.Popen(['xcrun', 'simctl', 'io', args.udid, 'recordVideo', '--codec=hevc', str(output / 'run.mp4')], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
                        deadline = time.monotonic() + 20
                        while time.monotonic() < deadline:
                            if select.select([recording.stderr], [], [], .5)[0]:
                                line = recording.stderr.readline()
                                if b'Recording started' in line:
                                    (output / 'run-video-started').write_text(str(time.time()))
                                    break
                                if not line:
                                    raise RuntimeError('Video recorder exited before its first frame')
                        else:
                            raise TimeoutError('Video recorder did not start')
                    entry_started = time.monotonic()
                    if case in PREVIEW:
                        preview, ready = PREVIEW[case]
                        ui.open_case(preview)
                        result['caseEntry'] = 'deep-link'
                        ui.element(ready)
                    result['caseEntrySeconds'] = round(time.monotonic() - entry_started, 2)
                    ui.capture('before')
                    command = [sys.executable, str(script_for(case)), args.udid, str(output)]
                    if case.startswith('send-scroll-'):
                        command.append(case.removeprefix('send-scroll-'))
                    check_timeout = TIMEOUTS.get(case, 180)
                    check_started = time.monotonic()
                    with (output / 'check.log').open('w') as log:
                        env = {**os.environ, 'LODY_UI_LANGUAGE': args.language}
                        env['LODY_UI_NATIVE'] = '1'
                        if links_ready:
                            env['LODY_UI_LINKS_READY'] = '1'
                        subprocess.run(command, check=True, timeout=check_timeout, stdout=log, stderr=subprocess.STDOUT, env=env)
                    result['checkSeconds'] = round(time.monotonic() - check_started, 2)
                    ui.capture('after')
                    result['status'] = 'passed'
                except Exception as error:
                    # A failed case may have crashed or left a system modal; recover explicitly.
                    result['error'] = str(error)
                    try:
                        native_log = sim('spawn', args.udid, 'log', 'show', '--last', '5m', '--style', 'compact', '--predicate', 'process == "Lody"', check=False)
                        (output / 'native.log').write_text(native_log.stdout + native_log.stderr)
                    except Exception as log_error:
                        result['nativeLogError'] = str(log_error)
                    try:
                        ui.screenshot('failure')
                    except Exception as screenshot_error:
                        result['screenshotError'] = str(screenshot_error)
                    try:
                        (output / 'failure.json').write_text(ui.axe('describe-ui'))
                    except Exception as capture_error:
                        result['captureError'] = str(capture_error)
                    failure_png = output / 'failure.png'
                    if failure_png.exists():
                        failures = args.output / 'failures'
                        failures.mkdir(parents=True, exist_ok=True)
                        shutil.copy2(failure_png, failures / f'{appearance}-{case}.png')
                finally:
                    if recording is not None:
                        recording.send_signal(signal.SIGINT)
                        try:
                            recording.wait(timeout=15)
                        except subprocess.TimeoutExpired:
                            recording.kill()
                            recording.wait()
                        recording.stderr.close()
                    if require_video and recording is not None and (not (output / 'run.mp4').exists() or (output / 'run.mp4').stat().st_size == 0):
                        result['status'] = 'failed'
                        result.setdefault('error', 'Required video was not captured')
                    if result['status'] == 'passed' and (output / 'motion.json').exists():
                        try:
                            assert (output / 'run-video-started').exists(), 'Motion checks need the run recording'
                            result['motionFrames'] = pad_motion.check_motion(output)
                        except Exception as motion_error:
                            result['status'] = 'failed'
                            result['error'] = f'Motion: {motion_error}'
                    result['seconds'] = round(time.monotonic() - started, 2)
                    results.append(result)
                    (args.output / 'results.json').write_text(json.dumps(results, indent=2))
                    print(json.dumps(result), flush=True)
                if fail_fast and result['status'] != 'passed':
                    break
            if fail_fast and results and results[-1]['status'] != 'passed':
                break
    finally:
        terminate_app()
    if not results or any(r['status'] != 'passed' for r in results):
        raise SystemExit(1)
