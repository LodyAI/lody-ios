"""Verify Home bottom new-chat button stays enabled across syncing/offline, unknown, e2ee and live states."""
import subprocess
import sys
import time
from pathlib import Path
from driver import UI
import catalog

ui = UI(sys.argv[1], sys.argv[2])


def create_button():
    return ui.element('home-new-session')


def assert_create_enabled(label):
    button = create_button()
    assert button.get('enabled', False) is True, (f'Create button disabled in {label}', button)
    assert button.get('AXLabel') == catalog.text('tabs.newSession'), button
    return button


def tap_create():
    frame = assert_create_enabled('tap')['frame']
    ui.axe('tap', '-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2), '--post-delay', '.8')


def close_create_page():
    back = ui.wait(
        lambda items: next((i for i in items if i.get('type') == 'Button' and i.get('AXLabel') == catalog.text('common.back')), None),
        'Missing Back button on pushed create page',
    )
    frame = back['frame']
    ui.axe('tap', '-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2), '--post-delay', '.8')
    ui.element('home-new-session')


def workspace_capsule(predicate, message):
    return ui.wait(
        lambda items: next((i['frame'] for i in items if i.get('AXUniqueId') == 'workspace-menu' and predicate(i['frame'])), None),
        message,
    )


def no_status(items):
    return not any(i.get('AXUniqueId') == 'home-sync-status' for i in items)


def capsule_difference(baseline, shot, frame, screen):
    """Mean RGB difference of the capsule between two screenshots (0 = identical)."""
    rect = [frame['x'] / screen['width'], frame['y'] / screen['height'], frame['width'] / screen['width'], frame['height'] / screen['height']]
    helper = Path(__file__).with_name('image-region-diff.swift')
    return float(subprocess.check_output(['xcrun', 'swift', str(helper), str(baseline), str(shot), *map(str, rect)], text=True, timeout=60))


# 0. Connection changes collapse the capsule to its logo and back without moving its leading edge (the avatar).
ui.open_case('home-fixture-state-live')
ui.wait(no_status, 'Connection status stayed while live')
live_capsule = workspace_capsule(lambda frame: frame['width'] > 60, 'The live capsule lost its name')
screen = ui.state()[0]['frame']
live_shot = ui.screenshot('home-capsule-live')
ui.open_case('home-fixture-state-syncing')
ui.element('home-sync-status')
synced_capsule = workspace_capsule(lambda frame: frame['width'] <= 60, 'The capsule did not collapse to its logo while syncing')
assert abs(synced_capsule['x'] - live_capsule['x']) < 0.5, ('The capsule slid while collapsing', live_capsule, synced_capsule)
ui.capture('home-capsule-syncing')
ui.open_case('home-fixture-state-live')
ui.wait(no_status, 'Connection status stayed after recovering')
recovered_capsule = workspace_capsule(lambda frame: abs(frame['width'] - live_capsule['width']) < 0.5, 'The capsule did not restore its name')
assert abs(recovered_capsule['x'] - live_capsule['x']) < 0.5, ('The capsule slid while expanding', live_capsule, recovered_capsule)
# The expanded capsule must draw its name again by itself: on device it kept the collapsed layout (no name,
# shifted avatar) until a tap. Allow the cross-fade to finish, then require the live rendering back.
deadline, difference = time.monotonic() + 8, None
while time.monotonic() < deadline:
    difference = capsule_difference(live_shot, ui.screenshot('home-capsule-recovered'), live_capsule, screen)
    if difference < 0.02:
        break
assert difference is not None and difference < 0.02, ('The recovered capsule does not match its live rendering without a tap', difference)
ui.capture('home-capsule-recovered')

# 1. Syncing + offline + no online machines (plaintext workspace): button stays enabled and opens CreateSession.
ui.open_case('home-fixture-state-syncing')
ui.element('home-sync-status')
assert_create_enabled('syncing-offline')
ui.capture('home-create-syncing')
tap_create()
ui.element('create-session-input')
ui.capture('create-opened-while-syncing')
close_create_page()

# 2. Unconfirmed workspace encryption mode (.unknown): button stays enabled (never gray), tap stays on Home with standard feedback.
ui.open_case('home-fixture-state-unknown')
ui.wait(
    lambda items: any('Unconfirmed Workspace' in (i.get('AXLabel') or '') for i in items),
    'Missing unconfirmed workspace capsule',
)
assert_create_enabled('unknown-mode')
ui.capture('home-create-unknown')
tap_create()
assert not any(i.get('AXUniqueId') == 'create-session-input' for i in ui.state()), 'Unknown workspace must not open plaintext creation'
ui.capture('home-create-unknown-tapped')

# 3. Encrypted workspace (.e2ee): button stays enabled (never gray), tap stays on Home with standard E2EE feedback.
ui.open_case('home-fixture-state-e2ee')
ui.wait(
    lambda items: any('Encrypted Workspace' in (i.get('AXLabel') or '') for i in items),
    'Missing encrypted workspace capsule',
)
assert_create_enabled('e2ee-mode')
ui.capture('home-create-e2ee')
tap_create()
assert not any(i.get('AXUniqueId') == 'create-session-input' for i in ui.state()), 'E2EE workspace must not open plaintext creation'
ui.capture('home-create-e2ee-tapped')

# 4. Live plaintext workspace: button stays enabled, normal style, and opens CreateSession cleanly.
ui.open_case('home-fixture-state-live')
ui.element('ui-design')
assert_create_enabled('live-normal')
ui.capture('home-create-live')
tap_create()
ui.element('create-session-input')
ui.capture('create-opened-live')
close_create_page()

print('PASS: the workspace capsule keeps its leading edge across connection changes; Home create button stays enabled across syncing/offline, unknown, e2ee and live states, opens standard CreateSession when admitted, and enforces workspace boundaries.')
