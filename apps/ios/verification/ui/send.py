"""Immediate offline media/text, retained failure, explicit retry and history reconciliation."""
import os
import sys
from driver import UI
import catalog
from send_motion import ThrowTrace
ui = UI(*sys.argv[1:])
trace = ThrowTrace(ui)


def capture(name):
    # Preserve the tree that satisfied the assertion immediately before the screenshot.
    ui.capture(name, snapshot=ui.ax_snapshot)


def fixture_tap(name, items=None):
    # A split HID down/up can miss a fixture button on a busy Simulator.
    # Keep physical taps on the composer, whose keyboard session needs them.
    button = (ui.find(items, name) if items else None) or ui.element(name)
    ui.tap_frame(button['frame'], style='simulator')


def phase(label, message, *required):
    def matches(items):
        status = ui.find(items, 'send-status')
        if status and status.get('AXLabel') == label and all(ui.find(items, name) for name in required):
            return items
    return ui.wait(matches, message)


def failure_alert(*, check_explanation=False):
    def visible(items):
        if any(i.get('AXLabel') == catalog.text('send.alert.title') for i in items):
            button = next((i for i in items if i.get('type') == 'Button' and i.get('AXLabel') == catalog.system('ok')), None)
            if button and check_explanation:
                assert any(i.get('AXLabel') == catalog.text('send.error.freeTurnLimit') for i in items), 'Free turn limit explanation missing'
            return button
        return None
    return ui.wait(visible, 'Failure alert is missing its OK button')


def pending_action(key, items):
    delivery = ui.find(items, 'stale-pending:delivery') or ui.element('stale-pending:delivery')
    ui.tap_frame(delivery['frame'])
    label = catalog.text(key)
    return ui.wait(lambda items: next((i for i in items if i.get('type') == 'Button' and i.get('AXLabel') == label), None),
                   'Pending-input action missing: ' + label)


def pending_actions(calls, items):
    remove = pending_action('send.forget.action', items)
    capture('pending-input-actions')
    ui.tap_frame(remove['frame'])
    items = phase(f'Calls: {calls} · idle', 'Local removal did not clear the unknown input')
    capture('pending-input-removed')

    fixture_tap('send-toggle-pending', items)
    items = phase(f'Calls: {calls} · unknown', 'Unknown input did not reset')
    recover = pending_action('send.recover.action', items)
    ui.tap_frame(recover['frame'])
    items = phase(f'Calls: {calls} · accepted', 'Recovery must confirm delivery without a new send and retain the message',
                  'stale-pending:user', 'session-input')
    assert not ui.find(items, 'stale-pending:duration'), 'A delivery ACK must not infer working time'
    field = ui.find(items, 'session-input')
    if not field.get('AXValue'):
        ui.tap_frame(field['frame'])
        ui.type_into('session-input', 'draft for the next turn')
    items = ui.wait(lambda items: items if any(i.get('AXUniqueId') == 'session-send' and i.get('enabled') for i in items) else None,
                    'A confirmed handoff must unlock the composer')
    capture('delivery-confirmed-only')

    # Reset the fixture without creating a history entry for the later causal-reply check.
    fixture_tap('send-toggle-pending', items)
    return phase(f'Calls: {calls} · idle', 'Confirmed fixture input did not reset')

if os.environ.get('LODY_UI_PENDING_ONLY') == '1':
    fixture_tap('send-toggle-pending')
    items = phase('Calls: 0 · unknown', 'Pending-input fixture missing')
    pending_actions(0, items)
    print('PASS: original-input recovery confirms delivery without replay or a working timer; local removal clears it')
    sys.exit(0)

progress, viewport, field = ui.elements('send-upload-progress', 'chat-transcript', 'session-input')
progress, viewport = progress['frame'], viewport['frame']
assert progress['width'] >= 44 and progress['height'] >= 44, 'Upload progress must retain a 44 pt touch target'
assert progress['x'] + progress['width'] <= viewport['x'] + viewport['width'], 'Upload progress fell outside the screen'
ui.tap_frame(field['frame'])
ui.wait(lambda items: next((i for i in items if i.get('AXUniqueId') == 'inputView' and i['frame']['height'] > 200), None),
        'The software keyboard must be ready before typing')
ui.type_into('session-input', 'Offline send with enough text to wrap across multiple lines and keep my attachment')
field, send = ui.elements('session-input', 'session-send')
draft = field['AXValue']
capture('draft')
ui.tap_frame(send['frame'], post_delay='1')
items = ui.wait(lambda items: items if any((i.get('AXUniqueId') or '').endswith(':user-text') for i in items) else None, 'Offline message missing')
# Dismiss the keyboard away from the message that is still moving after Send.
frame = (ui.find(items, 'chat-transcript') or ui.element('chat-transcript'))['frame']
ui.axe('tap', '-x', str(frame['x'] + 40), '-y', str(frame['y'] + 20), '--post-delay', '.5')
def delivery(items):
    return next((item for item in items if (item.get('AXUniqueId') or '').endswith(':delivery')), None)


items = ui.wait(lambda items: items if delivery(items) else None, 'Offline delivery missing')
timer = delivery(items)
assert timer['frame']['y'] >= frame['y'] - 1, 'Collapsed composer scrolled the delivery status above the transcript'
turn = timer['AXUniqueId'].removesuffix(':delivery')
assert timer['AXLabel'] == catalog.text('send.status.awaitingConnection'), 'Unacked send must show its delivery phase below the message'
assert (ui.find(items, 'send-status') or ui.element('send-status'))['AXLabel'] == 'Calls: 0 · waiting'
message = ui.find(items, turn + ':user-text') or ui.element(turn + ':user-text')
assert message['AXLabel'] == draft
message = message['frame']
assert timer['frame']['y'] >= message['y'] + message['height'] - 1, 'Delivery status must follow the complete user message'
field = ui.find(items, 'session-input') or ui.element('session-input')
assert not field.get('AXValue')
assert ui.find(items, turn + ':attachment:fixture-file') or ui.element(turn + ':attachment:fixture-file')
capture('offline')

fixture_tap('send-connect', items)
items = phase('Calls: 1 · sending', 'Connected send did not start')
fixture_tap('send-fail', items)
ok = failure_alert(check_explanation=True)
capture('turn-limit-alert')
ui.tap_frame(ok['frame'])
field, message, _, retry = ui.elements('session-input', turn + ':user-text', turn + ':attachment:fixture-file', turn + ':pending')
assert not field.get('AXValue'), 'Failed text jumped back into input'
assert message['AXLabel'] == draft
assert retry['AXLabel'] == catalog.text('native.chat.message.retry')
capture('failure-retained')
ui.tap_frame(retry['frame'])
items = phase('Calls: 2 · sending', 'Explicit retry did not start')
fixture_tap('send-complete', items)
items = phase('Calls: 2 · accepted', 'Receipt or working duration missing', turn + ':duration')
duration = ui.find(items, turn + ':duration')
assert duration['AXLabel'] != catalog.text('native.chat.transcript.status.confirming'), 'Accepted send must start working duration'
capture('waiting-reply')
fixture_tap('send-reply', items)
items = phase('Calls: 2 · idle', 'Reply did not reconcile pending with its original text and attachment',
              turn + ':user-text', turn + ':attachment:fixture-file')
message = ui.find(items, turn + ':user-text')
assert message['AXLabel'] == draft
capture('reconciled')
field = ui.find(items, 'session-input') or ui.element('session-input')
ui.tap_frame(field['frame'])
# AXe `type` emits Shift+digit on this Simulator (2 → @, 3 → #). Use letters only.
ui.type_into('session-input', 'second next draft')
# Let the measured throw settle before driving another input mutation.
ui.tap_frame(ui.element('session-send')['frame'], post_delay='1')
items = phase('Calls: 3 · sending', 'Next send missing')
ui.type_into('session-input', 'third next draft')
fixture_tap('send-fail', items)
ui.tap_frame(failure_alert()['frame'])
field, send = ui.elements('session-input', 'session-send')
assert (field.get('AXValue') or '').casefold() == 'third next draft', 'Failure overwrote new input'
assert send['enabled'], 'A definite failure must allow a fresh message'
capture('new-draft-preserved')
ui.tap_frame(send['frame'])
items = phase('Calls: 4 · sending', 'Fresh message after failure did not start')
fixture_tap('send-complete', items)
items = phase('Calls: 4 · accepted', 'Fresh message was not accepted')
capture('new-send-after-failure')

# A completed Session can retire a published outbox row while the native clear
# token is unchanged after view restoration. The empty pending prop owns this
# transition and must release only that published send.
fixture_tap('send-toggle-pending', items)
items = phase('Calls: 4 · idle', 'Accepted fixture did not retire')
fixture_tap('send-toggle-pending', items)
items = phase('Calls: 4 · unknown', 'Stale pending fixture did not load')
assert not (ui.find(items, 'session-send') or ui.element('session-send'))['enabled'], 'A pending send must lock duplicate submission'
capture('stale-pending')
fixture_tap('send-toggle-pending', items)
items = phase('Calls: 4 · idle', 'Completed fixture did not retire pending state')
send = ui.find(items, 'session-send') or ui.element('session-send')
assert send['AXLabel'] == catalog.text('native.chat.composer.send'), 'Completed Session left the composer stuck in Loading'
field = ui.find(items, 'session-input') or ui.element('session-input')
if not field.get('AXValue'):
    ui.tap_frame(field['frame'])
    ui.type_into('session-input', 'after completion')
    send = ui.element('session-send')
assert send['enabled'], 'Completed Session did not accept a new draft'
capture('completed-unlocked')
fixture_tap('send-toggle-pending', items)
items = phase('Calls: 4 · unknown', 'Unknown-send fixture did not load')
items = pending_actions(4, items)
fixture_tap('send-toggle-pending', items)
items = phase('Calls: 4 · unknown', 'Unknown-send fixture did not reset')
field = ui.find(items, 'session-input') or ui.element('session-input')
ui.tap_frame(field['frame'])
ui.type_into('session-input', 'draft during confirmation')
field, send = ui.elements('session-input', 'session-send')
confirmation_draft = field.get('AXValue') or ''
# AXe can leave Shift active on CI. Verify input separately, then compare the
# exact pre-reply value so this check detects edits as well as a cleared draft.
assert confirmation_draft.casefold() == 'draft during confirmation', 'Confirmation draft input did not arrive'
assert not send['enabled']
capture('causal-confirming')
fixture_tap('send-reply', items)
items = phase('Calls: 4 · idle', 'A causally matching reply without its user row did not retire pending state')
if not (ui.find(items, 'session-send') or {}).get('enabled'):
    items = ui.wait(lambda items: items if any(i.get('AXUniqueId') == 'session-send' and i.get('enabled') for i in items) else None,
                    'A confirmed reply left the next draft locked')
field = ui.find(items, 'session-input') or ui.element('session-input')
assert field.get('AXValue') == confirmation_draft, 'Confirmation changed the next draft'
capture('causal-unlocked')
if not os.environ.get('LODY_UI_NATIVE'):
    trace.verify(2)
print('PASS: offline media/text, retained failure and explicit retry without another throw, history takeover, new draft preserved')
