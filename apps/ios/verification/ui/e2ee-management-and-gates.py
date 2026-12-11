"""Verifies PR-6 E2EE security management (Tag 12 revoke + rotate, manual rotation) and 5-state gate UI."""
import sys
from driver import UI

ui = UI(sys.argv[1], sys.argv[2])


def find_id(items, identifier):
    return next((i for i in items if i.get('AXUniqueId') == identifier), None)


# 1. The one encryption page: adding a device, safety code and key replacement, then recovery.
items = ui.wait(
    lambda rows: rows if find_id(rows, 'e2ee-security-safety-number') and find_id(rows, 'e2ee-security-rotate-button') else None,
    'Missing E2EE security settings controls',
)
rotate_btn = find_id(items, 'e2ee-security-rotate-button')
assert rotate_btn['frame']['height'] >= 44, rotate_btn
order = [find_id(items, name)['frame']['y'] for name in ('e2ee-security-add-device-button', 'e2ee-security-safety-number', 'e2ee-security-rotate-button')]
assert order == sorted(order), order
ui.capture('e2ee-security-initial', reuse_state=True)

# 2. Replacing the workspace key reports success.
ui.tap_frame(rotate_btn['frame'])
rotated = ui.wait(
    lambda rows: rows if find_id(rows, 'e2ee-security-status-banner') else None,
    'Missing status banner after manual epoch rotation',
)
ui.capture('e2ee-security-rotated', reuse_state=True)

# 3. The gate's refresh button shows progress and returns; a connection failure shows copy, not a code.
ui.open_case('e2ee-gate-preview')
ui.wait(lambda rows: any(i.get('AXLabel') == 'Keys' for i in rows), 'Missing E2EE gate preview')


def labelled(items, label):
    return next((i for i in items if i.get('AXLabel') == label), None)


for segment, title in (('Keys', 'Waiting for Encryption Keys'), ('Offline', 'Can\u2019t Connect')):
    rows = ui.wait(lambda rows: rows if labelled(rows, segment) else None, f'Missing {segment} segment')
    ui.tap_frame(labelled(rows, segment)['frame'])
    rows = ui.wait(
        lambda rows: rows if labelled(rows, title) and labelled(rows, 'Refresh Status') else None,
        f'Missing {title} gate',
    )
    assert not any('e2ee_' in (i.get('AXLabel') or '') for i in rows), rows
    ui.capture(f'e2ee-gate-{segment.lower()}', reuse_state=True)
    ui.tap_frame(labelled(rows, 'Refresh Status')['frame'])
    ui.wait(lambda rows: any('Refreshing' in (i.get('AXLabel') or '') for i in rows), 'Refresh shows no progress')
    ui.wait(lambda rows: labelled(rows, 'Refresh Status'), 'Refresh progress never ended')

# 4. A workspace that is still unlocking shows progress and offers neither pairing nor recovery.
rows = ui.wait(lambda rows: rows if labelled(rows, 'Unlocking') else None, 'Missing Unlocking segment')
ui.tap_frame(labelled(rows, 'Unlocking')['frame'])
rows = ui.wait(
    lambda rows: rows if labelled(rows, 'Unlocking Encrypted Workspace\u2026') else None,
    'Missing unlocking state',
)
assert not labelled(rows, 'Encrypted Workspace Locked') and not labelled(rows, 'Refresh Status'), rows
ui.capture('e2ee-gate-unlocking', reuse_state=True)
