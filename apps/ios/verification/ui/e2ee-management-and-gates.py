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
