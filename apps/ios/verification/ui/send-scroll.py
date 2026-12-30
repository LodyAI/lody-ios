"""Show pinning versus guidance against several screens of real chat content."""
import json
import sys
import catalog
from driver import UI
from send_motion import ThrowTrace

ui = UI(sys.argv[1], sys.argv[2])
mode = sys.argv[3]
trace = ThrowTrace(ui)
ui.axe('tap', '--id', 'send-connect')
ui.element('running-reply:text')
ui.capture('context-at-tail')
viewport = ui.element('chat-transcript')['frame']
ui.axe('drag', '--start-x', '180', '--start-y', str(viewport['y'] + 100),
       '--end-x', '180', '--end-y', str(viewport['y'] + 360), '--duration', '.5', '--post-delay', '.6')
ui.capture('earlier-context')
ui.axe('tap', '--id', 'chat-scroll-to-bottom', '--post-delay', '.6')

ui.axe('tap', '--id', 'session-input')
ui.type_into('session-input', 'keep the existing draft when the connection fails')
ui.axe('tap', '-x', '5', '-y', str(viewport['y'] + 10), '--post-delay', '.6')
# Resume following after dismissing the keyboard through the transcript margin.
ui.axe('drag', '--start-x', '180', '--start-y', str(viewport['y'] + 180),
       '--end-x', '180', '--end-y', str(viewport['y'] + 120), '--duration', '.3', '--post-delay', '.6')
ui.capture('before-send')
ui.axe('tap', '--id', 'session-send')
ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 1 · sending' for i in items), 'Send did not start')
if mode == 'queue':
    ui.axe('tap', '--id', 'send-complete')
    queued = ui.wait(lambda items: next((i for i in items if (i.get('AXUniqueId') or '').endswith(':queue-more') and i.get('enabled')), None), 'Queued message actions did not appear')
    turn = queued['AXUniqueId'].removesuffix(':queue-more')
    before = ui.capture('before-steer')
    assert sum(i.get('AXUniqueId') == turn + ':queue-row' for i in before) == 1, 'Queue acknowledgement duplicated the local draft'
    ui.axe('tap', '--id', queued['AXUniqueId'])
    steer = catalog.text('native.chat.composer.steer')
    ui.wait(lambda items: any(i.get('AXLabel') == steer and i.get('enabled') for i in items), 'Queued message did not become steerable')
    interrupt = catalog.text('native.chat.queue.interruptAndSend')
    ui.wait(lambda items: any(i.get('AXLabel') == interrupt and i.get('enabled') for i in items), 'Interrupt and send missing alongside Steer')
    ui.capture('queue-actions')
    ui.axe('tap', '--label', steer)
else:
    row = ui.wait(lambda items: next((i for i in items if (i.get('AXUniqueId') or '').endswith(':user') and not i['AXUniqueId'].startswith('send-context-')), None), 'Sent message missing')
    turn = row['AXUniqueId'].removesuffix(':user')

bubble = ui.element(turn + ':user')['frame']
field = ui.element('session-input')['frame']
available = field['y'] - viewport['y']
gap = field['y'] - bubble['y'] - bubble['height']
ui.wait(lambda _: trace.reserved_space() is not None, 'Native landing geometry missing')
reserved = trace.reserved_space()
if mode == 'normal':
    # This preview owns a 56 pt page header. The AX frame includes that
    # inset, while the pinned user row starts at the content edge.
    expected_top = viewport['y'] + 56
    assert abs(bubble['y'] - expected_top) <= 1, f"Expected pinned row at {expected_top}, got {bubble['y']}"
    assert gap > available * .4 and reserved > 100, 'Ordinary send did not reserve reply space'
else:
    assert bubble['y'] > viewport['y'] + available * .45, 'Guidance was pushed toward the top'
    assert 0 <= gap < 80 and abs(reserved) < 1, 'Guidance left an empty viewport below its message'
    ui.element('running-reply:text')
if mode == 'queue':
    # A committed handoff releases controls before the provider replies.
    confirming = catalog.text('native.chat.message.guide.confirming')
    ui.wait(lambda items: any(i.get('AXUniqueId') == 'session-stop' and i.get('enabled') for i in items)
            and any(i.get('AXUniqueId') == turn + ':delivery' and i.get('AXLabel') == confirming for i in items),
            'A transferred Steer locked the composer or showed a lost receipt while still applying')
ui.capture('after-send')
ui.axe('tap', '--id', 'send-complete', '--post-delay', '.6')
if mode != 'normal':
    request = json.loads(ui.element('control-request')['AXLabel'])
    assert request['action'] == 'steer' and request['messageId'] == turn
    if mode == 'queue':
        assert request['queueSourceCid'] == turn and request['queueSourceRevision'] == 'a' * 64
        ui.wait(lambda items: sum(i.get('AXUniqueId') == turn + ':user' for i in items) == 1
                and not any(i.get('AXUniqueId') in (turn + ':delivery', turn + ':queue-more', turn + ':queue-row') for i in items),
                'The accepted Steer kept a stale receipt or queue item')
ui.element(turn + ':user')
ui.capture('after-history')
if mode == 'normal':
    # Keep a full shine cycle on video and check that the ticking title stays put.
    duration_id = turn + ':duration'
    title = ui.element(duration_id)
    for _ in range(2):
        tick = ui.wait(lambda items: next((i for i in items if i.get('AXUniqueId') == duration_id
                                           and i.get('AXLabel') != title['AXLabel']), None),
                       'Working duration did not advance', timeout=6)
        assert tick['frame'] == title['frame'], 'Working duration moved while ticking'
        title = tick
    ui.capture('working-duration', reuse_state=True)
if mode == 'guide':
    # Submit again while the first receipt is still pending. Both turns
    # must remain independently visible through the two acknowledgements.
    first = turn + ':user'
    ui.element(turn + ':delivery')
    ui.axe('tap', '--id', 'session-input')
    follow_up = 'keep both directions in order'
    ui.type_into('session-input', follow_up)
    ui.axe('tap', '-x', '5', '-y', str(viewport['y'] + 10))
    ui.axe('tap', '--id', 'session-send')
    ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 2 · sending' for i in items), 'Second Steer did not start')

    def ordered_pair(items):
        messages = [i for i in items if (i.get('AXUniqueId') or '').endswith(':user')
                    and not i['AXUniqueId'].startswith('send-context-')]
        messages.sort(key=lambda item: item['frame']['y'])
        if (len(messages) == 2 and messages[0]['AXUniqueId'] == first
                and messages[1]['AXUniqueId'] != first and (messages[1].get('AXLabel') or '').casefold() == follow_up):
            return messages[1]['AXUniqueId'].removesuffix(':user')

    second = ui.wait(ordered_pair, 'Second Steer replaced or duplicated the first local message')
    ui.capture('two-guides-sending')
    ui.axe('tap', '--id', 'send-complete')
    ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 2 · uploaded' for i in items), 'Second Steer did not upload')
    next_request = json.loads(ui.element('control-request')['AXLabel'])
    assert next_request['messageId'] == second and next_request['turnId'] == request['turnId']

    def pair_with_receipts(items, expected):
        states = {i.get('AXUniqueId') for i in items}
        pending = {mid for mid in (turn, second) if mid + ':delivery' in states}
        return ordered_pair(items) == second and pending == expected

    ui.wait(lambda items: pair_with_receipts(items, {turn, second}), 'Both pending directions should be visible')
    ui.axe('tap', '--id', 'send-complete')
    ui.wait(lambda items: pair_with_receipts(items, {second}), 'The first acknowledgement changed the wrong direction')
    ui.axe('tap', '--id', 'send-fail')
    unknown = catalog.text('native.chat.message.guide.unknown')
    ui.wait(lambda items: pair_with_receipts(items, {second}) and any(
        i.get('AXUniqueId') == second + ':delivery' and unknown in (i.get('AXLabel') or '') for i in items
    ), 'The lost receipt must remain visible and recoverable')
    ui.axe('tap', '--id', second + ':delivery')
    actions = {catalog.text(key) for key in ('send.steer.check', 'send.steer.resend', 'send.steer.warning')}
    ui.wait(lambda items: actions <= {i.get('AXLabel') for i in items}, 'Missing Steer recovery action or warning')
    ui.capture('steer-recovery')
    ui.axe('tap', '--label', catalog.text('send.steer.check'))
    ui.wait(lambda items: pair_with_receipts(items, {second}) and any(
        i.get('AXLabel') == 'Recovered original input: ' + second for i in items
    ), 'A read-only check lost the original message')
    ui.axe('tap', '--id', second + ':delivery')
    ui.axe('tap', '--label', catalog.text('send.steer.resend'))
    ui.wait(lambda items: any(i.get('AXLabel') == 'Calls: 3 · sending' for i in items),
            'Explicit copy did not send a new message')
    ui.axe('tap', '--id', 'send-complete')

    def queued_copy(items):
        ids = [i['AXUniqueId'].removesuffix(':queue-more') for i in items
               if (i.get('AXUniqueId') or '').endswith(':queue-more')]
        rows = [i['AXUniqueId'] for i in items if (i.get('AXUniqueId') or '').endswith(':queue-row')]
        if len(ids) == 1 and ids[0] not in {turn, second} and rows == [ids[0] + ':queue-row']:
            return ids[0]

    copy = ui.wait(lambda items: queued_copy(items) if pair_with_receipts(items, {second}) else None,
                   'Sending a new copy replaced the uncertain message or reused its ID')
    ui.capture('steer-copy-queued')
    ui.axe('tap', '--id', 'send-complete')
    ui.wait(lambda items: pair_with_receipts(items, set()) and queued_copy(items) == copy,
            'The delayed receipt changed the new copy or did not settle its own message')
    ui.capture('two-guides-accepted')

trace.verify(2 if mode == 'guide' else 1)
traces = [json.loads(path.read_text()) for path in (set(trace.folder.glob('lody-throw-*.json')) - trace.existing)]
samples = [s for t in traces for s in t['samples'] if 'listFrame' in s]
assert samples and max(s['contentHeight'] / s['listFrame'][3] for s in samples) > 2, 'Context did not exceed two full viewports'
(ui.output / 'scroll-result.json').write_text(json.dumps({
    'mode': mode, 'messageTop': bubble['y'], 'viewportTop': viewport['y'],
    'visibleHeight': available, 'gapBelowMessage': gap, 'reservedSpace': reserved,
    'contextViewportCount': max(s['contentHeight'] / s['listFrame'][3] for s in samples),
}, indent=2) + '\n')
print('PASS: long-context ' + mode + ' send has the expected message position and reply space')
