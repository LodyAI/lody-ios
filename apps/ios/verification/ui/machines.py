"""Machines v2: failure + retry, headerless mine/team groups, cloud hidden, hero detail, ping, folders,
rename with discard guard, revoke, teammate read-only, offline removal, E2EE and search for large fleets."""
import json
import sys
from driver import UI
from settings_states import spoken, try_again, unavailable
import catalog

ui = UI(sys.argv[1], sys.argv[2])


def text(key):
    return catalog.text('machines.' + key)


def ids(items=None):
    return {i.get('AXUniqueId') for i in (items or ui.state())}


def button(label):
    node = ui.wait(
        lambda items: max(
            (i for i in items if i.get('AXLabel') == label and i.get('type') == 'Button'),
            key=lambda i: i['frame']['y'],
            default=None,
        ),
        f'Missing button {label}',
    )
    ui.tap_frame(node['frame'], post_delay='.35')


def reveal(identifier, up=False):
    for _ in range(8):
        items = ui.state()
        row = next((i for i in reversed(items) if i.get('AXUniqueId') == identifier), None)
        if row and 100 <= row['frame']['y'] and row['frame']['y'] + row['frame']['height'] < items[0]['frame']['height'] - 20:
            return row
        start, end = ('320', '700') if up else ('700', '320')
        ui.axe('drag', '--start-x', '200', '--start-y', start, '--end-x', '200', '--end-y', end, '--duration', '.35', '--post-delay', '.25')
    raise AssertionError(f'Could not reveal {identifier}')


def tap(identifier, up=False):
    ui.tap_frame(reveal(identifier, up)['frame'], post_delay='.35')


def back():
    node = ui.wait(lambda items: next((i for i in reversed(items) if i.get('AXUniqueId') == 'BackButton'), None), 'Missing BackButton')
    ui.tap_frame(node['frame'], post_delay='.4')


def gone(identifier, message):
    ui.wait(lambda items: identifier not in ids(items), message)


def has_search(items):
    return any(i.get('AXUniqueId') == 'magnifyingglass' or i.get('type') == 'SearchField' for i in items)


# 1. Load failure + Try Again
unavailable(ui, 'machines.unavailableTitle')
try_again(ui)

# 2. Headerless groups: mine (online first) then teammates + cloud; filters, add button and search absent
ui.element('machine:m-studio')
items = ui.state()
frames = {i.get('AXUniqueId'): i['frame']['y'] for i in items if str(i.get('AXUniqueId', '')).startswith('machine:')}
assert 'machine:m-cloud-1' in frames, 'Plaintext cloud machine must be visible'
assert frames['machine:m-studio'] < frames['machine:m-build'] < frames['machine:m-alice'] < frames['machine:m-cloud-1'] < frames['machine:m-ben'], frames
assert 'machines-add-cloud' not in ids(items), 'Cloud creation must not be offered'
assert not has_search(items), 'Search is only for large fleets'
build = next(i for i in items if i.get('AXUniqueId') == 'machine:m-build')
assert text('private') in spoken(build), 'Unshared own machine lacks the private mark'
ui.capture('machines-list')

# 2b. Cloud machine detail: read-only, no personal controls
tap('machine:m-cloud-1')
ui.element('hero')
cloud_visible = ids()
for control in ('share-toggle', 'revoke-credentials', 'remove-offline', 'ping'):
    assert control not in cloud_visible, f'Cloud machine exposes {control}'
back()

# 3. Own online machine: hero, ping
tap('machine:m-studio')
ui.element('hero')
tap('ping')
ui.wait(lambda items: any('38 ms' in spoken(i) for i in items), 'Ping latency not shown')
ui.capture('machine-detail-own')

# 4. Folders drill-down
tap('folders')
ui.element('folder:m-studio:local:p1')
back()

# 5. Rename from the hero, discard guard, save
tap('hero', up=True)
ui.element('machine-rename-input')
clear_btn = next((i for i in ui.state() if i.get('AXLabel') == 'Clear text' and i.get('type') == 'Button'), None)
if clear_btn:
    ui.tap_frame(clear_btn['frame'], post_delay='.2')
ui.type_into('machine-rename-input', 'Studio Mac Pro')
button(catalog.text('common.cancel'))
ui.wait(lambda items: any(i.get('AXLabel') == text('discardTitle') for i in items), 'Missing discard alert')
ui.capture('machine-rename-discard')
button(text('keepEditing'))
button(catalog.text('settings.remote.save'))
ui.wait(lambda items: any(i.get('AXUniqueId') == 'hero' and 'studio mac pro' in spoken(i).lower() for i in items), 'Rename not reflected in hero')

# 6. Revoke access with confirmation
tap('revoke-credentials')
ui.wait(lambda items: any(i.get('AXLabel') == text('revokeTitle') for i in items), 'Missing revoke confirmation')
button(text('revokeAction'))
gone('revoke-credentials', 'Revoke row still shown after revoking')

# 7. Rename persisted in the list
back()
ui.wait(lambda items: any('studio mac pro' in spoken(i).lower() for i in items), 'Rename did not persist to list')

# 8. Teammate machine: read only
tap('machine:m-alice')
ui.element('hero')
visible = ids()
for control in ('share-toggle', 'revoke-credentials', 'remove-offline', 'ping'):
    assert control not in visible, f'Teammate machine exposes {control}'
ui.capture('machine-detail-teammate')
back()

# 9. Own offline machine removal
tap('machine:m-build')
tap('remove-offline')
ui.wait(lambda items: any(i.get('AXLabel') == text('removeTitle') for i in items), 'Missing remove confirmation')
button(text('removeAction'))
gone('machine:m-build', 'Removed machine still listed')

# 10. E2EE: cloud machines hidden, no sharing, no revoke
ui.open_case('machines-e2ee-preview')
# m-build was removed in step 9, so its reappearance guarantees the E2EE sheet is loaded.
ui.element('machine:m-build')
e2ee_all = ui.state()
headers = [idx for idx, item in enumerate(e2ee_all) if item.get('AXUniqueId') == 'Machines']
e2ee_front = e2ee_all[headers[-1]:] if headers else e2ee_all
assert 'machine:m-cloud-1' not in ids(e2ee_front), 'Cloud machine must stay hidden in E2EE'
tap('machine:m-studio')
ui.element('hero')
visible = ids()
assert 'share-toggle' not in visible and 'revoke-credentials' not in visible, 'E2EE must not offer sharing or revoke'
ui.capture('machine-detail-e2ee')

# 11. Large fleet gets search
ui.open_case('machines-many-preview')
ui.element('machine:m-studio')
ui.wait(has_search, 'Large fleet lacks search')
ui.capture('machines-many')

print(json.dumps({
    'loadRetry': True, 'cloudVisiblePlaintext': True, 'groups': True, 'ping': True, 'folders': True,
    'renameDiscardGuard': True, 'renamePersisted': True, 'revoke': True, 'teammateReadOnly': True,
    'offlineRemove': True, 'e2ee': True, 'search': True,
}))
