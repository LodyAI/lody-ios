"""Verifies PR-4 E2EE encrypted workspace creation wizard and mandatory recovery export gate."""
import sys
from driver import UI

ui = UI(sys.argv[1], sys.argv[2])


def find_id(items, identifier):
    return next((i for i in items if i.get('AXUniqueId') == identifier), None)


# 1. Initial form renders name field + submit button (>= 44pt touch target).
form_items = ui.wait(
    lambda items: items if find_id(items, 'workspace-create-name-field') and find_id(items, 'workspace-create-submit-button') else None,
    'Missing E2EE create workspace form controls',
)
submit_btn = find_id(form_items, 'workspace-create-submit-button')
assert submit_btn['frame']['height'] >= 44, submit_btn
ui.capture('workspace-create-form', reuse_state=True)

# 2. Submit advances to mandatory recovery export step with safety number visible.
ui.tap_frame(submit_btn['frame'])
recovery_items = ui.wait(
    lambda items: items if find_id(items, 'workspace-create-safety-number') and find_id(items, 'workspace-create-save-recovery-button') and find_id(items, 'workspace-create-done-button') else None,
    'Missing E2EE recovery export step controls',
)
save_btn = find_id(recovery_items, 'workspace-create-save-recovery-button')
done_btn = find_id(recovery_items, 'workspace-create-done-button')
assert save_btn['frame']['height'] >= 44, save_btn
assert done_btn['frame']['height'] >= 44, done_btn
assert done_btn.get('enabled') is False, ('Done must remain disabled until recovery bundle is exported', done_btn)
ui.capture('workspace-create-recovery-locked', reuse_state=True)

# 3. Exporting the recovery bundle unlocks the Done button.
ui.tap_frame(save_btn['frame'])
unlocked_items = ui.wait(
    lambda items: items if (find_id(items, 'workspace-create-done-button') or {}).get('enabled') is True else None,
    'Done button did not unlock after saving recovery file',
)
ui.capture('workspace-create-recovery-saved', reuse_state=True)
