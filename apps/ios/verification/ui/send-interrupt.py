"""Agent without acknowledged steer: Interrupt & send stays queue-only until cancel advances FIFO."""
import json
import sys
from driver import UI
import catalog

ui = UI(*sys.argv[1:])
ui.axe('tap', '--id', 'send-connect')
turns = []
for index in [1, 2]:
    ui.axe('tap', '--id', 'session-input')
    ui.type_into('session-input', f'{index} queued message')
    ui.axe('tap', '--id', 'session-send')
    pending = ui.wait(
        lambda items: next(
            (i for i in items if (i.get('AXUniqueId') or '').endswith(':queued') and f'{index} queued message' in (i.get('AXLabel') or '')),
            None,
        ),
        'Pending queue card missing',
    )
    turns.append(pending['AXUniqueId'].removesuffix(':queued'))
    ui.axe('tap', '--id', 'send-complete')
    ui.wait(
        lambda items: any(i.get('AXUniqueId') == turns[-1] + ':queue-more' for i in items),
        'Queue row actions missing',
    )

interrupt_title = catalog.text('native.chat.queue.interruptAndSend')
interrupting_text = catalog.text('native.chat.queue.interrupting')
details_title = catalog.text('native.chat.queue.details')

# Second queued item must NOT offer Interrupt & send.
ui.axe('tap', '--id', turns[1] + ':queue-more', '--post-delay', '.4')
second_menu = ui.wait(
    lambda items: items if any(i.get('AXLabel') == details_title for i in items) else None,
    'Second row menu did not open',
)
assert not any(i.get('AXLabel') == interrupt_title for i in second_menu), 'Interrupt fallback must only offer Interrupt & send on the first queued message'
ui.axe('tap', '-x', '200', '-y', '220', '--post-delay', '.3')

# First queued item MUST offer Interrupt & send.
ui.axe('tap', '--id', turns[0] + ':queue-more', '--post-delay', '.4')
ui.wait(lambda items: any(i.get('AXLabel') == interrupt_title for i in items), 'First queued message must offer Interrupt & send')
ui.capture('interrupt-menu')

ui.axe('tap', '--label', interrupt_title, '--post-delay', '.4')
state_during = ui.wait(
    lambda items: items if any(i.get('AXUniqueId') == turns[0] + ':steering' for i in items) else None,
    'Interrupting spinner missing on queue row',
)
control_item = next(i for i in state_during if i.get('AXUniqueId') == 'control-request')
request = json.loads(control_item['AXLabel'])
assert request['action'] == 'steer' and request['interrupt'] is True and request['messageId'] == turns[0] and request['turnId'] == 'running-reply', request
assert not any(i.get('AXUniqueId') == turns[0] + ':user' for i in state_during), 'Interrupt-steer must NOT duplicate the queued message as a transcript bubble'
assert not any(i.get('AXUniqueId') == turns[0] + ':delivery' for i in state_during), 'Interrupt-steer must NOT show a Steering delivery row in the transcript'
assert any(interrupting_text in (i.get('AXLabel') or '') for i in state_during), 'Interrupting status caption missing on queue row'
assert not any(i.get('AXUniqueId') == turns[0] + ':queue-more' for i in state_during), 'More button must be replaced by spinner while interrupting'
ui.capture('interrupting')

# Failure clears interrupting state cleanly and restores row actions.
ui.axe('tap', '--id', 'send-fail', '--post-delay', '.4')
after_fail = ui.wait(
    lambda items: items if any(i.get('AXUniqueId') == turns[0] + ':queue-more' for i in items) else None,
    'Failed interrupt did not restore queue row actions',
)
assert not any(i.get('AXUniqueId') == turns[0] + ':steering' for i in after_fail), 'Failed interrupt left steering spinner active'
assert not any(i.get('AXUniqueId') == turns[0] + ':user' for i in after_fail), 'Failed interrupt leaked a transcript bubble'

# Trigger Interrupt & send again and complete cancellation + FIFO advance.
ui.axe('tap', '--id', turns[0] + ':queue-more', '--post-delay', '.4')
ui.wait(lambda items: any(i.get('AXLabel') == interrupt_title for i in items), 'Retry Interrupt & send missing')
ui.axe('tap', '--label', interrupt_title, '--post-delay', '.4')
ui.wait(lambda items: any(i.get('AXUniqueId') == turns[0] + ':steering' for i in items), 'Retry interrupting spinner missing')

ui.axe('tap', '--id', 'send-complete', '--post-delay', '.6')
after = ui.wait(
    lambda items: items if any(i.get('AXUniqueId') == turns[0] + ':reply:text' for i in items) else None,
    'Interrupt did not advance the queue',
)
assert any(i.get('AXUniqueId') == turns[0] + ':user' for i in after), 'Promoted message must appear in the transcript'
assert not any(i.get('AXUniqueId') == turns[0] + ':queued' for i in after), 'Promoted message must leave the queue'
assert not any(i.get('AXUniqueId') == turns[0] + ':delivery' for i in after), 'Promoted message must not show a steer delivery status'
assert any(i.get('AXUniqueId') == 'running-reply:text' for i in after), 'Previous canceled reply must remain visible without jumping away'
assert any(i.get('AXUniqueId') == turns[1] + ':queued' for i in after), 'Second queued message must remain in the queue'

# Now the second item is head and offers Interrupt & send.
ui.axe('tap', '--id', turns[1] + ':queue-more', '--post-delay', '.4')
ui.wait(lambda items: any(i.get('AXLabel') == interrupt_title for i in items), 'The next queued message must offer Interrupt & send')
ui.capture('interrupt-advanced-first')
print('PASS: interrupt-and-send stays queue-only with clear interrupting status, recovers on failure, and advances FIFO cleanly without duplicate bubbles or viewport jump')
