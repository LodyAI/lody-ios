"""Rejoin after a revocation and device approval: notice with recovery link, empty submit blocked, visible success, approval only by tap."""
import sys
import catalog
from driver import UI

ui = UI(sys.argv[1], sys.argv[2])


def tap(identifier):
    ui.element(identifier)
    ui.axe('tap', '--id', identifier, '--post-delay', '.6')


def close_keyboard():
    """Return ends editing; the submit buttons sit under the keyboard, where a tap would type a letter."""
    for attempt in range(3):
        items = ui.state()
        keyboard = ui.visible_keyboard(items)
        if keyboard is None and attempt > 0:
            return
        return_key = next(
            (
                i for i in items
                if keyboard is not None
                and i.get('type') == 'Button'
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


def present(items, identifier):
    return any(i.get('AXUniqueId') == identifier for i in items)


def outcome(key):
    text = catalog.text(key)
    ui.wait(lambda items: any(i.get('AXUniqueId') == 'e2ee-pairing-outcome' and text in (i.get('AXLabel') or '') for i in items),
            f'Missing pairing result {key}')


# 1. A revoked device sees why it is here, the way to recovery, and no submit without a code.
ui.element('e2ee-pairing-revoked')
assert ui.element('e2ee-pairing-recovery-button')['frame']['height'] >= 44
assert ui.element('e2ee-pairing-submit-button').get('enabled') is False, 'Submit is enabled without a code'
ui.capture('e2ee-pairing-revoked')

# 2. Once the other device approves, this side says so and the notice goes away.
# The driver keeps Shift down after a capital, which turns the digits into symbols.
# Codes are read in any case, so type it in lowercase.
ui.type_into('e2ee-pairing-code-field', '7h4k9m2pq8r5s3t6v1w4x9y2z5a8')
close_keyboard()
tap('e2ee-pairing-submit-button')
outcome('e2ee.pairing.joined')
assert not present(ui.state(), 'e2ee-pairing-revoked'), 'The revoked notice stayed after joining'
ui.capture('e2ee-pairing-joined')

# 3. Looking up a new device's code shows its request; only Approve approves it.
ui.axe('tap', '--label', catalog.text('e2ee.pairing.modeAddDevice'), '--post-delay', '.6')
ui.type_into('e2ee-pairing-approver-code-field', '7h4k9m2pq8r5s3t6v1w4x9y2z5a8')
close_keyboard()
tap('e2ee-pairing-approver-submit-button')
ui.element('e2ee-pairing-approve-button')
assert not present(ui.state(), 'e2ee-pairing-outcome'), 'The device was approved without a tap'
ui.capture('e2ee-pairing-request')
tap('e2ee-pairing-approve-button')
outcome('e2ee.pairing.approved')
ui.capture('e2ee-pairing-approved')
print('PASS: e2ee-pairing UI verification')
