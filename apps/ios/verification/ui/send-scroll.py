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
reply = ui.element('running-reply:text')['frame']
if mode != 'normal':
    status = ui.element('send-context-current-user:duration')['frame']
    assert status['y'] >= reply['y'] + reply['height'] - 1, 'Live status must follow the long reply'
    assert status['y'] + status['height'] <= ui.element('session-input')['frame']['y'], 'Composer covers live status'
ui.capture('context-at-tail')
viewport = ui.element('chat-transcript')['frame']
ui.axe('drag', '--start-x', '180', '--start-y', str(viewport['y'] + 100),
       '--end-x', '180', '--end-y', str(viewport['y'] + 360), '--duration', '.5', '--post-delay', '.6')
button = ui.element('chat-scroll-to-bottom')
working = catalog.text('native.chat.transcript.status.running')
assert (button.get('AXValue') == working) == (mode != 'normal'), 'Scroll button has the wrong working state'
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
    ui.capture('before-steer')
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
ui.capture('after-send')
ui.axe('tap', '--id', 'send-complete', '--post-delay', '.6')
if mode != 'normal':
    request = json.loads(ui.element('control-request')['AXLabel'])
    assert request['action'] == 'steer' and request['messageId'] == turn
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
trace.verify(1)
traces = [json.loads(path.read_text()) for path in (set(trace.folder.glob('lody-throw-*.json')) - trace.existing)]
samples = [s for t in traces for s in t['samples'] if 'listFrame' in s]
assert samples and max(s['contentHeight'] / s['listFrame'][3] for s in samples) > 2, 'Context did not exceed two full viewports'
(ui.output / 'scroll-result.json').write_text(json.dumps({
    'mode': mode, 'messageTop': bubble['y'], 'viewportTop': viewport['y'],
    'visibleHeight': available, 'gapBelowMessage': gap, 'reservedSpace': reserved,
    'contextViewportCount': max(s['contentHeight'] / s['listFrame'][3] for s in samples),
}, indent=2) + '\n')
print('PASS: long-context ' + mode + ' send has the expected message position and reply space')
