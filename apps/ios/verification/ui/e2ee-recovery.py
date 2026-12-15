"""Recovery page: this workspace, the shared ways to open the backup, the other workspaces, and restore only where it is needed."""
import sys
import catalog
from driver import UI

ui = UI(sys.argv[1], sys.argv[2])


def label(identifier):
    return ui.element(identifier).get('AXLabel') or ''


def present(identifier):
    return any(i.get('AXUniqueId') == identifier for i in ui.state())


def tap(identifier, delay='.8'):
    ui.axe('tap', '--id', identifier, '--post-delay', delay)


def scroll_to(identifier):
    """Brings a row fully on screen above any visible keyboard and returns its frame."""
    for _ in range(6):
        items = ui.state()
        node = next((i for i in items if i.get('AXUniqueId') == identifier), None)
        height = items[0]['frame']['height']
        keyboard = ui.visible_keyboard(items)
        bottom = keyboard['y'] - 8 if keyboard else height - 40
        if node and 120 < node['frame']['y'] and node['frame']['y'] + node['frame']['height'] < bottom:
            return node['frame']
        # A row above the visible part needs the list pulled down, one below it pushed up.
        start, end = (.35, .7) if node and node['frame']['y'] <= 120 else (.7, .35)
        ui.axe('drag', '--start-x', '80', '--start-y', str(bottom * start), '--end-x', '80', '--end-y', str(bottom * end),
               '--duration', '.4', '--post-delay', '.3')
    raise AssertionError('Not visible: ' + identifier)


def dismiss_keyboard():
    """End editing so the submit button is never covered by the keyboard."""
    ui.axe('key', '40')
    ui.restore_software_keyboard()
    for attempt in range(3):
        items = ui.state()
        keyboard = ui.visible_keyboard(items)
        if keyboard is None:
            return
        return_key = next(
            (
                i for i in items
                if i.get('type') == 'Button'
                and i.get('enabled') is not False
                and (i.get('AXLabel') or '').casefold() in ('return', 'done', 'go')
                and keyboard['y'] <= i.get('frame', {}).get('y', -1) < keyboard['y'] + keyboard['height']
            ),
            None,
        )
        if return_key is not None:
            ui.tap_frame(return_key['frame'], '.4')
        else:
            ui.axe('key', '40')
        try:
            ui.wait(lambda current: ui.visible_keyboard(current) is None, 'The keyboard stayed up after Return', timeout=8)
            return
        except AssertionError:
            if attempt == 2:
                raise


def close_sheet():
    """Dismiss the current Recovery sheet so the next preview does not stack above it."""
    close_label = f'Close {catalog.text("e2ee.recovery.title")}'
    button = ui.wait(
        lambda items: next((i for i in items if i.get('type') == 'Button' and i.get('AXLabel') == close_label), None),
        f'Missing {close_label} button',
    )
    ui.tap_frame(button['frame'], '.4')
    ui.wait(
        lambda items: not any((i.get('AXUniqueId') or '').startswith('e2ee-recovery-') for i in items),
        'Recovery sheet did not dismiss',
    )


def has_status(key):
    text = catalog.text(key)
    ui.wait(lambda items: any(i.get('AXUniqueId') == 'e2ee-recovery-workspace-status' and text in (i.get('AXLabel') or '') for i in items),
            f'The workspace status is not "{text}"')


# 1. A backup made elsewhere: unconfirmed, never "not backed up", and no restore for a workspace that opens.
has_status('e2ee.recovery.workspaceUnverified')
assert ui.element('e2ee-recovery-back-up-button')['frame']['height'] >= 44
assert not present('e2ee-recovery-restore-button'), 'Restore is offered for a workspace this device can open'
ui.capture('e2ee-recovery-page')

# 2. The other workspaces are one line of counts that expands to names.
summary = label('e2ee-recovery-others-summary')
assert '2' in summary and catalog.text('e2ee.recovery.countBackedUp').replace('%lld', '2') in summary, summary
ui.tap_frame(scroll_to('e2ee-recovery-others-summary'), '.8')
assert 'Research' in label('e2ee-recovery-other-ws-research')
ui.capture('e2ee-recovery-others')

# 3. Adding a passkey asks how to open the backup instead of reusing anything.
ui.tap_frame(scroll_to('e2ee-recovery-add-passkey'), '.8')
assert ui.element('e2ee-recovery-submit-button').get('enabled') is False, 'A passkey can be added without opening the backup'
ui.element('e2ee-recovery-open-password')
ui.capture('e2ee-recovery-add-passkey')
# A secure field reports bullets, so the enabled button is what shows that the text landed.
tap('e2ee-recovery-open-password-field', '.4')
ui.axe('type', 'preview-password')
ui.wait(lambda items: any(i.get('AXUniqueId') == 'e2ee-recovery-submit-button' and i.get('enabled') is True for i in items),
        'Add Passkey stays disabled after typing the password')
# Return ends editing; the button sits under the keyboard, where a tap would type a letter.
dismiss_keyboard()
ui.tap_frame(scroll_to('e2ee-recovery-submit-button'), '.8')
assert catalog.text('e2ee.recovery.passkeyAdded') in label('e2ee-recovery-status-banner')

# 4. A phone without access gets restore, and no way to change the backup.
close_sheet()
ui.open_case('e2ee-recovery-locked-preview')
# The page slides in as a sheet; measure the button once it has its full size.
ui.wait(lambda items: any(i.get('AXUniqueId') == 'e2ee-recovery-restore-button' and i['frame']['height'] >= 44 for i in items),
        'Restore is missing or shorter than 44 pt')
assert not present('e2ee-recovery-back-up-button') and not present('e2ee-recovery-add-passkey')
ui.capture('e2ee-recovery-locked')

# 5. The first backup: a file is made only when chosen. The preview skips the system save sheet.
close_sheet()
ui.open_case('e2ee-recovery-empty-preview')
has_status('e2ee.recovery.workspaceNotBackedUp')
tap('e2ee-recovery-back-up-button')
ui.capture('e2ee-recovery-choose-method')
tap('e2ee-recovery-new-file', '.3')
ui.capture('e2ee-recovery-save-file')
tap('e2ee-recovery-submit-button')
has_status('e2ee.recovery.workspaceBackedUp')
ui.capture('e2ee-recovery-backed-up')

# 6. After giving up a replacement the page names the workspaces that need a new backup.
close_sheet()
ui.open_case('e2ee-recovery-replacing-preview')
ui.element('e2ee-recovery-abandon-replace-button')
assert not present('e2ee-recovery-back-up-button'), 'A backup can be started during a replacement'
ui.capture('e2ee-recovery-replacing')
tap('e2ee-recovery-abandon-replace-button')
banner = label('e2ee-recovery-status-banner')
# Research had a backup; Design Team and Side Project never did, and Family keeps its own.
assert 'Research' in banner and not any(name in banner for name in ['Design Team', 'Side Project', 'Family']), banner
has_status('e2ee.recovery.workspaceNotBackedUp')
assert present('e2ee-recovery-back-up-button')
ui.capture('e2ee-recovery-abandoned')
# Rust may show status, but cannot create a verified recovery file.
close_sheet()
ui.open_case('e2ee-recovery-rust-preview')
has_status('e2ee.recovery.workspaceUnverified')
assert catalog.text('e2ee.recovery.manageElsewhere') in label('e2ee-recovery-manage-elsewhere')
assert not present('e2ee-recovery-back-up-button') and not present('e2ee-recovery-add-file')
ui.capture('e2ee-recovery-rust')
print('PASS: e2ee-recovery UI verification')
