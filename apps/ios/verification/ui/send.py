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


def fixture_tap(name):
    # A split HID down/up can miss a fixture button on a busy Simulator.
    # Keep physical taps on the composer, whose keyboard session needs them.
    ui.axe('tap', '--id', name, '--tap-style', 'simulator')


def failure_alert(*, check_explanation=False):
    def visible(items):
        if any(i.get('AXLabel') == catalog.text('send.alert.title') for i in items):
            button = next((i for i in items if i.get('type') == 'Button' and i.get('AXLabel') == catalog.system('ok')), None)
            if button and check_explanation:
                assert any(i.get('AXLabel') == catalog.text('send.error.freeTurnLimit') for i in items), 'Free turn limit explanation missing'
            return button
        return None
    return ui.wait(visible, 'Failure alert is missing its OK button')


def pending_action(key):
    ui.axe('tap', '--id', 'stale-pending:delivery')
    label = catalog.text(key)
    return ui.wait(lambda items: next((i for i in items if i.get('type') == 'Button' and i.get('AXLabel') == label), None),
                   'Pending-input action missing: ' + label)


def pending_actions(calls):
    remove = pending_action('send.forget.action')
    capture('pending-input-actions')
    ui.tap_frame(remove['frame'])
    ui.wait(lambda items: any(i.get('AXLabel') == f'Calls: {calls} · idle' for i in items), 'Local removal did not clear the unknown input')
    capture('pending-input-removed')

    fixture_tap('send-toggle-pending')
    ui.wait(lambda items: any(i.get('AXLabel') == f'Calls: {calls} · unknown' for i in items), 'Unknown input did not reset')
    recover = pending_action('send.recover.action')
    ui.tap_frame(recover['frame'])
    ui.wait(lambda items: any(i.get('AXLabel') == f'Calls: {calls} · accepted' for i in items), 'Recovery must confirm delivery without a new send')
    ui.element('stale-pending:user')
    assert not any(i.get('AXUniqueId') == 'stale-pending:duration' for i in ui.state()), 'A delivery ACK must not infer working time'
    if not ui.element('session-input').get('AXValue'):
        ui.axe('tap', '--id', 'session-input')
        ui.type_into('session-input', 'draft for the next turn')
    ui.wait(lambda items: any(i.get('AXUniqueId') == 'session-send' and i.get('enabled') for i in items),
            'A confirmed handoff must unlock the composer')
    capture('delivery-confirmed-only')

    # Reset the fixture without creating a history entry for the later causal-reply check.
    fixture_tap('send-toggle-pending')
    ui.wait(lambda items: any(i.get('AXLabel') == f'Calls: {calls} · idle' for i in items), 'Confirmed fixture input did not reset')

if os.environ.get('LODY_UI_PENDING_ONLY') == '1':
    fixture_tap('send-toggle-pending')
    ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 0 · unknown' for i in items), 'Pending-input fixture missing')
    pending_actions(0)
    print('PASS: original-input recovery confirms delivery without replay or a working timer; local removal clears it')
    sys.exit(0)

progress = ui.element('send-upload-progress')['frame']
viewport = ui.element('chat-transcript')['frame']
assert progress['width'] >= 44 and progress['height'] >= 44, 'Upload progress must retain a 44 pt touch target'
assert progress['x'] + progress['width'] <= viewport['x'] + viewport['width'], 'Upload progress fell outside the screen'
ui.axe('tap', '--id', 'session-input')
ui.wait(lambda items: next((i for i in items if i.get('AXUniqueId') == 'inputView' and i['frame']['height'] > 200), None),
        'The software keyboard must be ready before typing')
ui.type_into('session-input', 'Offline send with enough text to wrap across multiple lines and keep my attachment')
draft = ui.element('session-input')['AXValue']
capture('draft')
ui.axe('tap', '--id', 'session-send', '--post-delay', '1')
ui.wait(lambda items: next((i for i in items if (i.get('AXUniqueId') or '').endswith(':user-text')), None), 'Offline message missing')
# Dismiss the keyboard away from the message that is still moving after Send.
frame = ui.element('chat-transcript')['frame']
ui.axe('tap', '-x', str(frame['x'] + 40), '-y', str(frame['y'] + 20), '--post-delay', '.5')
timer = ui.wait(lambda items: next((i for i in items if (i.get('AXUniqueId') or '').endswith(':delivery')), None), 'Offline delivery missing')
assert timer['frame']['y'] >= frame['y'] - 1, 'Collapsed composer scrolled the delivery status above the transcript'
turn = timer['AXUniqueId'].removesuffix(':delivery')
assert timer['AXLabel'] == catalog.text('send.status.awaitingConnection'), 'Unacked send must show its delivery phase below the message'
assert ui.element('send-status')['AXLabel'] == 'Calls: 0 · waiting'
assert ui.element(turn + ':user-text')['AXLabel'] == draft
message = ui.element(turn + ':user-text')['frame']
assert timer['frame']['y'] >= message['y'] + message['height'] - 1, 'Delivery status must follow the complete user message'
assert not ui.element('session-input').get('AXValue')
ui.element(turn + ':attachment:fixture-file')
capture('offline')

def sending(items):
    return any(i.get('AXLabel') == 'Calls: 1 · sending' for i in items)

fixture_tap('send-connect')
ui.wait(sending, 'Connected send did not start')
fixture_tap('send-fail')
ok = failure_alert(check_explanation=True)
capture('turn-limit-alert')
ui.tap_frame(ok['frame'])
assert not ui.element('session-input').get('AXValue'), 'Failed text jumped back into input'
assert ui.element(turn + ':user-text')['AXLabel'] == draft
ui.element(turn + ':attachment:fixture-file')
assert ui.element(turn + ':pending')['AXLabel'] == catalog.text('native.chat.message.retry')
capture('failure-retained')
ui.axe('tap', '--id', turn + ':pending')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 2 · sending' for i in items), 'Explicit retry did not start')
fixture_tap('send-complete')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 2 · accepted' for i in items), 'Receipt missing')
assert ui.element(turn + ':duration')['AXLabel'] != catalog.text('native.chat.transcript.status.confirming'), 'Accepted send must start working duration'
capture('waiting-reply')
fixture_tap('send-reply')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 2 · idle' for i in items), 'Reply did not reconcile pending')
assert ui.element(turn + ':user-text')['AXLabel'] == draft
ui.element(turn + ':attachment:fixture-file')
capture('reconciled')
ui.axe('tap', '--id', 'session-input')
# AXe `type` emits Shift+digit on this Simulator (2 → @, 3 → #). Use letters only.
ui.type_into('session-input', 'second next draft')
# Let the measured throw settle before driving another input mutation.
ui.axe('tap', '--id', 'session-send', '--post-delay', '1')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 3 · sending' for i in items), 'Next send missing')
ui.type_into('session-input', 'third next draft')
fixture_tap('send-fail')
ui.tap_frame(failure_alert()['frame'])
assert (ui.element('session-input').get('AXValue') or '').casefold() == 'third next draft', 'Failure overwrote new input'
assert ui.element('session-send')['enabled'], 'A definite failure must allow a fresh message'
capture('new-draft-preserved')
ui.axe('tap', '--id', 'session-send')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 4 · sending' for i in items), 'Fresh message after failure did not start')
fixture_tap('send-complete')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 4 · accepted' for i in items), 'Fresh message was not accepted')
capture('new-send-after-failure')

# A completed Session can retire a published outbox row while the native clear
# token is unchanged after view restoration. The empty pending prop owns this
# transition and must release only that published send.
fixture_tap('send-toggle-pending')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 4 · idle' for i in items), 'Accepted fixture did not retire')
fixture_tap('send-toggle-pending')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 4 · unknown' for i in items), 'Stale pending fixture did not load')
assert not ui.element('session-send')['enabled'], 'A pending send must lock duplicate submission'
capture('stale-pending')
fixture_tap('send-toggle-pending')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 4 · idle' for i in items), 'Completed fixture did not retire pending state')
send = ui.element('session-send')
assert send['AXLabel'] == catalog.text('native.chat.composer.send'), 'Completed Session left the composer stuck in Loading'
if not ui.element('session-input').get('AXValue'):
    ui.axe('tap', '--id', 'session-input')
    ui.type_into('session-input', 'after completion')
assert ui.element('session-send')['enabled'], 'Completed Session did not accept a new draft'
capture('completed-unlocked')
fixture_tap('send-toggle-pending')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 4 · unknown' for i in items), 'Unknown-send fixture did not load')
pending_actions(4)
fixture_tap('send-toggle-pending')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 4 · unknown' for i in items), 'Unknown-send fixture did not reset')
ui.axe('tap', '--id', 'session-input')
ui.type_into('session-input', 'draft during confirmation')
confirmation_draft = ui.element('session-input').get('AXValue') or ''
# AXe can leave Shift active on CI. Verify input separately, then compare the
# exact pre-reply value so this check detects edits as well as a cleared draft.
assert confirmation_draft.casefold() == 'draft during confirmation', 'Confirmation draft input did not arrive'
assert not ui.element('session-send')['enabled']
capture('causal-confirming')
fixture_tap('send-reply')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 4 · idle' for i in items), 'A causally matching reply without its user row did not retire pending state')
ui.wait(lambda items: any(i.get('AXUniqueId') == 'session-send' and i.get('enabled') for i in items), 'A confirmed reply left the next draft locked')
assert ui.element('session-input').get('AXValue') == confirmation_draft, 'Confirmation changed the next draft'
capture('causal-unlocked')
if not os.environ.get('LODY_UI_NATIVE'):
    trace.verify(2)
print('PASS: offline media/text, retained failure and explicit retry without another throw, history takeover, new draft preserved')
