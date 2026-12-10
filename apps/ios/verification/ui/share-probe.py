"""Real system share sheet check for the Share Extension, with no login and no cloud.

python3 apps/ios/verification/ui/share-probe.py --app /path/to/Lody.app --branches

Verifies on a real iOS Simulator:
- Signed out: extension loads with Lody stopped, explains sign-in, keeps Send disabled, closes cleanly.
- Multi-machine snapshot (including an unnamed/cached-offline computer) + cached GitHub branches:
  both computers stay visible & selectable, inline branch picker picks a cached branch, run-config
  sheet toggles Fast mode (preserving explicit false), Send writes one `intent: "send"` inbox entry
  carrying the full draft/selection and brings Lody forward (cold launch).
- Warm launch + file attachment: sharing text + file with Lody already running copies the attachment
  into the App Group inbox and brings Lody forward.
- Missing branch cache + explicit "Edit in App": branch row reads "Not synced yet" (not "Unavailable"),
  and tapping "Edit in App" writes an `intent: "edit"` manifest with `draft: null` while preserving
  all chosen machine/project/agent/model selections and text.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import shutil
import signal
import subprocess
import sys
import time
from urllib.parse import quote

from driver import UI

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from simulator import SimulatorPool, run_with_simulator

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--app', required=True)
parser.add_argument('--udid', default=os.environ.get('LODY_VERIFY_UDID'))
parser.add_argument('--output', default='.artifacts/share-probe/ui')
parser.add_argument('--appearance', choices=['light', 'dark'], default='light')
parser.add_argument('--branches', action='store_true', help='Exercise cached GitHub branch selection and missing-cache Edit-in-App handoff')
args = parser.parse_args()
if not args.udid:
    raise SystemExit(run_with_simulator(SimulatorPool(), 'Share Probe', [sys.executable, __file__, *sys.argv[1:]]))

app = Path(args.app).resolve()
assert (app / 'PlugIns/LodyShare.appex').is_dir(), 'Build the Share Extension target first'
output = Path(args.output).resolve()
output.mkdir(parents=True, exist_ok=True)


def sim(*command, **kwargs):
    return subprocess.run(['xcrun', 'simctl', *command], check=True, timeout=120, **kwargs)


host = output / 'ShareProbeHost.app'
host.mkdir(exist_ok=True)
(host / 'Info.plist').write_bytes(plistlib.dumps({
    'CFBundleIdentifier': 'ai.lody.mobile.share-probe-host',
    'CFBundleExecutable': 'ShareProbeHost',
    'CFBundleName': 'ShareProbeHost',
    'CFBundlePackageType': 'APPL',
    'CFBundleShortVersionString': '1.0',
    'CFBundleVersion': '1',
    'MinimumOSVersion': '18.0',
    'LSRequiresIPhoneOS': True,
    'UIDeviceFamily': [1],
    'UILaunchScreen': {},
    'UIApplicationSceneManifest': {
        'UIApplicationSupportsMultipleScenes': False,
        'UISceneConfigurations': {'UIWindowSceneSessionRoleApplication': [{
            'UISceneConfigurationName': 'Share Source',
            'UISceneDelegateClassName': 'ShareProbeHost.ShareProbeHostScene',
        }]},
    },
}))
sdk = subprocess.check_output(['xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path'], text=True).strip()
arch = 'arm64' if platform.machine() == 'arm64' else 'x86_64'
subprocess.run([
    'xcrun', '--sdk', 'iphonesimulator', 'swiftc', '-swift-version', '6', '-parse-as-library', '-module-name', 'ShareProbeHost',
    '-sdk', sdk, '-target', f'{arch}-apple-ios18.0-simulator',
    str(Path(__file__).with_name('share-probe-host.swift')), '-o', str(host / 'ShareProbeHost'),
], check=True, timeout=120)
subprocess.run(['codesign', '--force', '--sign', '-', str(host)], check=True, timeout=30)
sim('install', args.udid, str(app))
sim('install', args.udid, str(host))
sim('ui', args.udid, 'appearance', args.appearance)
for bundle in ['ai.lody.mobile.share', 'ai.lody.mobile.share-probe-host']:
    sim('spawn', args.udid, 'defaults', 'write', bundle, 'AppleLanguages', '-array', 'en')
    sim('spawn', args.udid, 'defaults', 'write', bundle, 'AppleLocale', 'en_US')
group = Path(subprocess.check_output(
    ['xcrun', 'simctl', 'get_app_container', args.udid, 'ai.lody.mobile', 'group.ai.lody.mobile'], text=True).strip())
store = group / 'Library/LodyShare'
ui = UI(args.udid, output)


def flatten(node):
    yield node
    for child in node.get('children', []):
        yield from flatten(child)


SEND_POINTS = ['362,835', '362,808', '362,790', '200,835', '200,808']


def find_send():
    for point in SEND_POINTS:
        nodes = list(flatten(json.loads(ui.axe('describe-ui', '--point', point))))
        send = next((n for n in nodes if n.get('AXUniqueId') == 'session-send'), None)
        if send:
            return send
    return None


def open_extension(name, button_id='share-probe-host.open', cold=True):
    if cold:
        subprocess.run(['xcrun', 'simctl', 'terminate', args.udid, 'ai.lody.mobile'], capture_output=True, timeout=30)
    subprocess.run(['xcrun', 'simctl', 'terminate', args.udid, 'ai.lody.mobile.share-probe-host'], capture_output=True, timeout=30)
    sim('launch', args.udid, 'ai.lody.mobile.share-probe-host', '-AppleLanguages', '(en)', '-AppleLocale', 'en_US')
    ui.element(button_id)
    ui.axe('tap', '--id', button_id, '--tap-style', 'physical', '--post-delay', '1')
    ui.capture(f'{name}-tray')
    items = ui.state()
    if any(item.get('AXLabel') == 'Lody' for item in items):
        ui.axe('tap', '--label', 'Lody', '--tap-style', 'physical', '--post-delay', '1')
    else:
        root = next(item for item in items if item.get('role') == 'AXApplication')
        assert root['frame']['width'] == 402 and root['frame']['height'] == 874
        ui.axe('tap', '-x', '156', '-y', '653', '--tap-style', 'physical', '--post-delay', '1')
    deadline = time.monotonic() + 30
    retried_tray = False
    while True:
        send = find_send()
        if send and send['frame']['y'] < 860:
            return send
        if not retried_tray and time.monotonic() > deadline - 25:
            items = ui.state()
            if any(item.get('AXLabel') in ['Lody', 'dismiss popup'] for item in items):
                ui.axe('tap', '-x', '156', '-y', '653', '--tap-style', 'physical', '--post-delay', '1')
            retried_tray = True
        if time.monotonic() >= deadline:
            ui.capture(f'{name}-unsettled')
            log = subprocess.run(['xcrun', 'simctl', 'spawn', args.udid, 'log', 'show', '--last', '2m', '--style', 'compact',
                '--predicate', 'process == "LodyShare" OR (eventMessage CONTAINS "LodyShare")'], capture_output=True, text=True, timeout=120)
            (output / f'{name}-extension.log').write_text(log.stdout)
            raise AssertionError('Extension did not settle')
        time.sleep(.2)


def remote_nodes(*points):
    found = []
    for point in points:
        found.extend(flatten(json.loads(ui.axe('describe-ui', '--point', point))))
    return found


def labels_at(*points):
    return [n.get('AXLabel') or '' for n in remote_nodes(*points)]


def remote(identifier, match=None, points=None):
    match = match or (lambda node: node.get('AXUniqueId') == identifier)
    probe_points = points or ['75,112', '120,835', '200,480', '200,560', '200,640', '200,700', '200,760', '200,320', '200,240']
    deadline = time.monotonic() + 15
    nodes = []
    while time.monotonic() < deadline:
        nodes = []
        for point in probe_points:
            chunk = list(flatten(json.loads(ui.axe('describe-ui', '--point', point))))
            nodes.extend(chunk)
            item = next((n for n in chunk if match(n)), None)
            if item:
                return item
        time.sleep(.25)
    (output / ('missing-' + identifier.replace(':', '-') + '.json')).write_text(json.dumps(nodes, indent=2))
    ui.capture('missing-remote-element')
    raise AssertionError('Missing remote extension element: ' + identifier)


def tap_frame(node, delay='.6'):
    frame = node['frame']
    ui.axe('tap', '-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2), '--tap-style', 'physical', '--post-delay', delay)


def wait_for_handoff(name):
    deadline = time.monotonic() + 12
    while any(item.get('AXUniqueId') == 'share-probe-host.open' for item in ui.state()):
        if time.monotonic() >= deadline:
            ui.capture(f'{name}-handoff-missing')
            raise AssertionError('Lody did not come forward')
        time.sleep(.5)
    ui.capture(f'{name}-handoff')


def dismiss_system_alert():
    items = ui.state()
    buttons = [i for i in items if i.get('type') == 'Button' and i.get('frame', {}).get('y', 0) > 400 and i.get('frame', {}).get('y', 0) < 620]
    if any(i.get('role') == 'AXSheet' or i.get('type') == 'Alert' for i in items) or (len(buttons) == 2 and not any(i.get('AXUniqueId') == 'share-probe-host.open' for i in items)):
        if buttons:
            tap_frame(buttons[-1], delay='.8')


def write_fixture_snapshot(include_branches):
    shutil.rmtree(store / 'options', ignore_errors=True)
    shutil.rmtree(store / 'branches', ignore_errors=True)
    (store / 'options').mkdir(parents=True, exist_ok=True)
    project = {'id': 'ui:local:alpha', 'machineId': 'ui', 'name': 'Alpha', 'rootPath': '/tmp/alpha'}
    if args.branches:
        project = {'id': 'github:Owner/Repo', 'machineId': '', 'name': 'Owner/Repo', 'rootPath': ''}
        if include_branches:
            (store / 'branches').mkdir(exist_ok=True)
            (store / 'branches' / 'Owner%2FRepo.json').write_text(json.dumps({
                'names': ['trunk', 'feature/cached'], 'defaultBranch': 'trunk', 'nextPage': 2,
            }))
    # Include a second machine (including an unnamed machine id) to prove Share Extension never hides/disables machines.
    (store / 'catalog.json').write_text(json.dumps({
        'userId': 'probe-user',
        'workspaceId': 'probe-ws',
        'projects': [project],
        'machineIds': ['ui', 'mac-two'],
        'machineNames': {'ui': 'Fixture Mac'},
        'machineOs': {'ui': 'darwin', 'mac-two': 'linux'},
    }))
    options = {
        'sessionId': 'cached',
        'project': project,
        'agents': [
            {'id': 'agent', 'name': 'Fixture Agent', 'machineId': 'ui', 'machineName': 'Fixture Mac', 'cliType': 'builtin', 'agentType': 'codex'},
            {'id': 'agent-2', 'name': 'Second Agent', 'machineId': 'mac-two', 'machineName': 'Unnamed computer', 'cliType': 'builtin', 'agentType': 'claude'},
        ],
        'capabilities': [
            {
                'machineId': 'ui', 'agentConfigId': 'agent', 'cliType': 'builtin', 'agentType': 'codex',
                'models': [{'id': 'a', 'name': 'Model A'}, {'id': 'b', 'name': 'Model B'}],
                'modes': [], 'reasoningEfforts': {},
                'configOptions': [{'id': 'fast-mode', 'name': 'Fast mode', 'category': 'model_config', 'type': 'boolean', 'currentValue': False, 'options': []}],
            },
            {
                'machineId': 'mac-two', 'agentConfigId': 'agent-2', 'cliType': 'builtin', 'agentType': 'claude',
                'models': [{'id': 'c1', 'name': 'Claude'}], 'modes': [], 'reasoningEfforts': {}, 'configOptions': [],
            },
        ],
    }
    for target in ['chat', quote(project['id'], safe='')]:
        (store / 'options' / f'{target}.json').write_text(json.dumps(options))


video = subprocess.Popen(['xcrun', 'simctl', 'io', args.udid, 'recordVideo', '--codec=h264', '--force', str(output / 'run.mp4')],
    stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
try:
    # 1. Signed-out state
    shutil.rmtree(store, ignore_errors=True)
    send = open_extension('signed-out')
    assert send['enabled'] is False, 'Send must stay disabled without a snapshot'
    ui.capture('signed-out')
    assert any('sign in' in label for label in labels_at('200,300', '200,450', '200,760')), 'Missing sign-in guidance'
    close = next((n for n in remote_nodes('362,112') if n.get('AXLabel') == 'Close New Session'), None)
    assert close, 'Close button missing'
    tap_frame(close, delay='1')
    ui.element('share-probe-host.open')

    # 2. Multi-machine + cached branches + run-config + confirmed Send (cold launch)
    write_fixture_snapshot(include_branches=True)

    send = open_extension('ready', cold=True)
    deadline = time.monotonic() + 10
    while not send['enabled']:
        assert time.monotonic() < deadline, 'Send stayed disabled with a ready snapshot'
        time.sleep(.3)
        send = find_send() or send
    ui.capture('ready')

    # Verify both computers are visible and selectable in the inline machine picker.
    machine_btn = remote('machine-picker', lambda n: 'Fixture Mac' in (n.get('AXLabel') or ''), points=['150,580', '150,620', '150,650', '150,520'])
    tap_frame(machine_btn)
    ui.capture('machines-expanded')
    unnamed_option = remote('unnamed-machine', lambda n: 'Unnamed computer' in (n.get('AXLabel') or ''), points=['150,620', '150,660', '150,580', '150,540'])
    assert unnamed_option.get('enabled', True) is True, 'Second machine must stay selectable in offline Share Extension'
    # Close machine picker by picking Fixture Mac back.
    fixture_option = remote('fixture-machine-opt', lambda n: 'Fixture Mac' in (n.get('AXLabel') or ''), points=['150,540', '150,580', '150,620'])
    tap_frame(fixture_option)

    # Open Run Config sheet from the composer chip and toggle Fast mode on then off (explicit false).
    chip = remote('session-model', lambda n: n.get('AXUniqueId') == 'session-model' or 'Fixture Agent' in (n.get('AXLabel') or ''), points=['130,835', '150,835', '130,810'])
    tap_frame(chip)
    fast_row = remote('run-config-fast', lambda n: n.get('AXUniqueId') == 'run-config-fast' or 'Fast' in (n.get('AXLabel') or ''), points=['50,800', '100,800', '345,800', '345,795', '100,760', '200,760'])
    ui.capture('run-config-sheet')
    # Toggle Fast on then off via the switch on the trailing side of the Fast row.
    fast_y = fast_row['frame']['y'] + fast_row['frame']['height'] / 2
    for enabled in [True, False]:
        ui.axe('tap', '-x', '350', '-y', str(fast_y), '--tap-style', 'physical', '--post-delay', '.6')
        ui.capture('model-fast-' + ('on' if enabled else 'off'))
    # Dismiss the run-config sheet by tapping above it.
    ui.axe('tap', '-x', '200', '-y', '120', '--tap-style', 'physical', '--post-delay', '.6')

    if args.branches:
        trunk_btn = remote('branch-trunk', lambda n: 'trunk' in (n.get('AXLabel') or ''), points=['100,700', '100,720', '100,680', '100,640'])
        tap_frame(trunk_btn)
        ui.capture('cached-branches')
        cached_opt = remote('branch-feature-cached', lambda n: 'feature/cached' in (n.get('AXLabel') or ''), points=['150,720', '150,680', '150,640', '150,600'])
        tap_frame(cached_opt)
        ui.capture('cached-selected')

    send = find_send()
    assert send and send['enabled'], 'Send must stay enabled after configuring machine, branch and model options'
    tap_frame(send, delay='3')
    entries = [json.loads((entry / 'manifest.json').read_text()) for entry in (store / 'inbox').iterdir()]
    assert len(entries) == 1, f'Expected one inbox entry, found {len(entries)}'
    entry = entries[0]
    assert entry.get('intent') == 'send', f"Expected intent 'send', got {entry.get('intent')}"
    assert 'Lody share probe' in entry['text'], 'Shared text must reach the manifest'
    assert entry['draft']['agent']['id'] == 'agent' and entry['draft']['sessionId'] != 'cached', 'Draft must carry the agent and a fresh session id'
    assert entry['draft']['choice']['configOptionValues']['fast-mode'] is False, 'Explicit false model option must reach the share inbox'
    if args.branches:
        assert entry['draft']['branch'] == 'feature/cached', 'Selected branch must reach the inbox draft'
    (output / 'manifest.json').write_text(json.dumps(entry, indent=2))
    wait_for_handoff('cold-send')
    dismiss_system_alert()

    # 3. Warm launch + attachment share (Lody is already running from cold handoff!)
    shutil.rmtree(store / 'inbox', ignore_errors=True)
    write_fixture_snapshot(include_branches=True)
    send = open_extension('warm-attachment', button_id='share-probe-host.open-attachment', cold=False)
    deadline = time.monotonic() + 10
    while not send['enabled']:
        assert time.monotonic() < deadline, 'Send stayed disabled for attachment share'
        time.sleep(.3)
        send = find_send() or send
    time.sleep(1)  # allow async NSItemProvider attachment ingest
    ui.capture('warm-attachment-ready')
    tap_frame(send, delay='3')
    inbox_dirs = list((store / 'inbox').iterdir())
    assert len(inbox_dirs) == 1, f'Expected one attachment inbox entry, found {len(inbox_dirs)}'
    att_entry = json.loads((inbox_dirs[0] / 'manifest.json').read_text())
    assert att_entry.get('intent') == 'send', 'Attachment share must carry send intent'
    assert len(att_entry.get('attachments', [])) == 1, f"Expected 1 attachment, got {att_entry.get('attachments')}"
    stored_file = inbox_dirs[0] / 'files' / att_entry['attachments'][0]['uri']
    assert stored_file.is_file() and stored_file.read_text() == 'Attached share payload', 'Attachment file must be durably copied into App Group inbox'
    (output / 'attachment-manifest.json').write_text(json.dumps(att_entry, indent=2))
    wait_for_handoff('warm-attachment')
    dismiss_system_alert()

    # 4. Missing branch cache shows "Not synced yet" (NOT "Unavailable") + explicit "Edit in App" preserves selection without draft
    if args.branches:
        shutil.rmtree(store / 'inbox', ignore_errors=True)
        write_fixture_snapshot(include_branches=False)
        send = open_extension('missing-cache', cold=True)
        ui.capture('missing-cache')
        not_synced = remote('branch-not-synced', lambda n: 'Not synced yet' in (n.get('AXLabel') or ''), points=['100,700', '100,720', '100,680', '100,640'])
        assert 'Unavailable' not in (not_synced.get('AXLabel') or ''), 'Missing branch cache must read Not synced yet, not Unavailable'
        edit_btn = remote('share-edit-in-app', lambda n: n.get('AXUniqueId') == 'share-edit-in-app' or n.get('AXLabel') == 'Edit in App', points=['75,112', '80,108'])
        tap_frame(edit_btn, delay='3')
        entries = [json.loads((entry / 'manifest.json').read_text()) for entry in (store / 'inbox').iterdir()]
        assert len(entries) == 1, f'Expected one edit-in-app entry, found {len(entries)}'
        edit_entry = entries[0]
        assert edit_entry.get('intent') == 'edit' and edit_entry.get('draft') is None, 'Edit-in-App must set intent=edit and draft=null'
        assert 'Lody share probe' in edit_entry['text'], 'Edit-in-App must preserve shared text'
        sel = edit_entry.get('selection') or {}
        assert sel.get('machineId') == 'ui' and sel.get('projectId') == 'github:Owner/Repo' and sel.get('agentConfigId') == 'agent', f'Edit-in-App must preserve selection: {sel}'
        (output / 'edit-in-app-manifest.json').write_text(json.dumps(edit_entry, indent=2))
        wait_for_handoff('edit-in-app')

    print('PASS: signed-out, multi-machine visibility, cached branches, run-config, cold confirmed send, warm attachment handoff, Not-synced-yet branch state, and Edit-in-App selection preservation')
finally:
    video.send_signal(signal.SIGINT)
    video.wait(timeout=20)
    shutil.rmtree(store, ignore_errors=True)
