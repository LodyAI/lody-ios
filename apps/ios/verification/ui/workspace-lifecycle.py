"""Workspace lifecycle: create from switcher -> sync & switch -> owner delete via type-to-confirm -> fallback."""
import sys
from driver import UI
import catalog

ui = UI(*sys.argv[1:])

initial = '我的超长工作区名称不能折行'
created = 'Lifecycle Team'


def tap_id(identifier, delay='.6'):
    node = ui.element(identifier)
    ui.tap_frame(node['frame'], post_delay=delay)


def tap_label(label, delay='.6'):
    ui.wait(lambda items: any(item.get('AXLabel') == label for item in items), f'Missing {label}')
    ui.axe('tap', '--label', label, '--post-delay', delay)


# 1. Home starts on the initial fixture workspace.
ui.wait(
    lambda items: any(item.get('AXLabel') == catalog.workspace_switch(initial) for item in items),
    'Home fixture missing initial workspace capsule',
)

# 2. Open workspace switcher -> tap New Workspace -> create "Lifecycle Team".
tap_label(catalog.workspace_switch(initial), '.5')
tap_id('workspace-create-row', '.8')
ui.element('workspace-create-name-field')
ui.capture('create-form-empty')
ui.type_into('workspace-create-name-field', created)
actual = (ui.element('workspace-create-name-field').get('AXValue') or '').strip()
assert actual.casefold() == created.casefold(), f'Unexpected created name: {actual!r}'
ui.capture('create-form-filled')
tap_id('workspace-create-submit-button', '1.0')

# 3. Verify switcher capsule updated and switched to the created workspace.
ui.wait(
    lambda items: any(
        item.get('AXUniqueId') == 'workspace-menu' and actual in (item.get('AXLabel') or '')
        for item in items
    ),
    'Created workspace did not become active in Home capsule',
)
ui.capture('home-switched-to-created')

# 4. Open Settings -> General -> Delete Workspace (owner) with type-to-confirm.
tap_label(catalog.text('tabs.settings'), '.6')
ui.wait(
    lambda items: any(catalog.text('settings.section.workspaceNamed', name=actual) in (item.get('AXLabel') or '') for item in items),
    'Settings did not reflect newly created workspace',
)
tap_id('workspace-general', '.8')
ui.element('workspace-name')
ui.wait(lambda items: any(item.get('AXUniqueId') == 'workspace-delete-button' for item in items), 'Owner must see Delete Workspace button')
ui.capture('general-with-delete')

tap_id('workspace-delete-button', '.8')
ui.element('workspace-delete-confirm-field')
ui.capture('delete-confirm-empty')

# Typing a mismatched name must keep the destructive confirm button disabled.
ui.type_into('workspace-delete-confirm-field', 'Lifecycle')
btn = ui.element('workspace-delete-confirm-button')
assert btn.get('enabled') is False, f'Delete button should stay disabled on mismatch: {btn}'

# Clear and type the exact workspace name to enable deletion.
tap_id('workspace-delete-confirm-field', '.3')
tap_label(catalog.system('clear'), '.3')
ui.type_into('workspace-delete-confirm-field', actual)
btn = ui.element('workspace-delete-confirm-button')
assert btn.get('enabled') is True, f'Delete button should enable on exact match: {btn}'
ui.capture('delete-confirm-ready')

tap_id('workspace-delete-confirm-button', '1.0')

# 5. Verify Settings and Home fell back to the remaining workspace and removed the deleted one.
ui.wait(
    lambda items: any(catalog.text('settings.section.workspaceNamed', name=initial) in (item.get('AXLabel') or '') for item in items),
    'Settings did not fall back to remaining workspace after delete',
)
ui.capture('settings-after-delete-fallback')
tap_id('home-tab-chats', '.6')
ui.wait(
    lambda items: any(
        item.get('AXUniqueId') == 'workspace-menu' and initial in (item.get('AXLabel') or '')
        for item in items
    ),
    'Home capsule did not fall back to remaining workspace after delete',
)
ui.capture('home-after-delete-fallback')

tap_id('workspace-menu', '.5')
state = ui.state()
assert not any(item.get('AXLabel') == actual for item in state), 'Deleted workspace still appears in switcher'
ui.capture('switcher-after-delete')
print('PASS: Created workspace from switcher, switched immediately, verified owner type-to-confirm deletion, and fell back to remaining workspace.')
