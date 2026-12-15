"""Verify all-provider Agent Thinking in production SessionController (streaming, completion, history, legacy)."""
import sys
from driver import UI

ui = UI(*sys.argv[1:])
ui.element('session-preview-probe')


def by_id(items, identifier):
    return next((item for item in items if item.get('AXUniqueId') == identifier), None)


def label(item):
    return (item.get('AXLabel') or '') + ' ' + (item.get('AXValue') or '')


# 1. Completed history turn with thinking starts folded; live turn starts with closed thinking disclosure.
items = ui.wait(
    lambda s: s if by_id(s, 'history-user:duration') and by_id(s, 'live-answer:process') else None,
    'Thinking fixture did not render history and live turns',
)
assert by_id(items, 'history-answer:process') is None, 'Completed turn work must start folded'
assert by_id(items, 'history-answer:hist-thought') is None, 'Completed thought must start hidden'
assert by_id(items, 'live-answer:live-thought') is None, 'Live thought must default closed'
ui.capture('initial', reuse_state=True)

# 2. History has one closed disclosure for the thought and read.
ui.axe('tap', '--id', 'history-user:duration', '--post-delay', '.5')
items = ui.wait(
    lambda s: s if by_id(s, 'history-answer:process') else None,
    'Expanding completed work did not reveal its activity group',
)
thought_header = by_id(items, 'history-answer:process')
assert by_id(items, 'history-answer:process:hist-read') is None
assert by_id(items, 'history-answer:hist-thought') is None
assert by_id(items, 'history-answer:hist-read') is None
assert 'Read' in label(thought_header), thought_header
ui.capture('history-grouped', reuse_state=True)

# 3. Tap Thought disclosure -> thinking text expands inline aligned with disclosure label.
ui.axe('tap', '--id', 'history-answer:process', '--post-delay', '.5')
hist_thought = ui.wait(
    lambda s: by_id(s, 'history-answer:hist-thought'),
    'Tapping Thought disclosure did not expand inline thinking prose',
)
assert 'semantic secondary gray ink' in label(hist_thought), hist_thought
assert abs(hist_thought['frame']['x'] - thought_header['frame']['x']) <= 2, (
    'Inline thought prose should align flush with its disclosure label',
    thought_header['frame'], hist_thought['frame'],
)
items = ui.state()
read = by_id(items, 'history-answer:hist-read')
assert read and 'ChatTranscript.swift' in label(read), read
assert hist_thought['frame']['y'] < read['frame']['y'] < by_id(items, 'history-answer:hist-reply')['frame']['y']
ui.capture('history-expanded')

# 4. Scroll down to live streaming turn, open thinking disclosure, receive delta, then finish turn.
ui.axe('drag', '--start-x', '195', '--start-y', '620', '--end-x', '195', '--end-y', '220', '--duration', '0.35', '--post-delay', '.5')
ui.wait(
    lambda s: (
        by_id(s, 'live-answer:process')
        if by_id(s, 'live-answer:process') and by_id(s, 'live-answer:process')['frame']['y'] < 730
        else None
    ),
    'Live thinking disclosure did not scroll above the composer',
)
ui.axe('tap', '--id', 'live-answer:process', '--post-delay', '.5')
live_thought = ui.wait(
    lambda s: by_id(s, 'live-answer:live-thought'),
    'Tapping live Thinking disclosure did not expand streaming thought',
)
assert 'Tracing live delta chunks...' in label(live_thought), live_thought
ui.open_case('thinking-step-advance')
live_thought_updated = ui.wait(
    lambda s: (
        by_id(s, 'live-answer:live-thought')
        if by_id(s, 'live-answer:live-thought')
        and 'survives completion' in label(by_id(s, 'live-answer:live-thought'))
        else None
    ),
    'Streaming thought did not receive incremental delta inline',
)
assert 'survives completion' in label(live_thought_updated), live_thought_updated
live_read = ui.element('live-answer:live-read')
assert live_thought_updated['frame']['y'] < live_read['frame']['y']
assert by_id(ui.state(), 'live-answer:process:live-read') is None
# Opening a disclosure anchors its header. Scroll the new rows clear of the composer.
ui.axe('drag', '--start-x', '195', '--start-y', '615', '--end-x', '195', '--end-y', '320', '--duration', '0.35', '--post-delay', '.5')
assert ui.element('live-answer:live-read')['frame']['y'] < 730
ui.capture('streaming-expanded')

ui.open_case('thinking-step-finish')
items = ui.wait(
    lambda s: s if by_id(s, 'live-answer:live-reply') else None,
    'Live turn did not finish with its final answer',
)
assert by_id(items, 'live-answer:live-thought') is not None, (
    'Thought opened during streaming must stay open when the turn completes'
)
assert by_id(items, 'live-answer:live-read') is not None
ui.capture('completed-pinned', reuse_state=True)

# 5. Scroll to top and confirm legacy turn without thinking has no thought disclosure.
legacy_duration = None
for _ in range(4):
    found = by_id(ui.state(), 'legacy-user:duration')
    if found and found['frame']['y'] >= 130:
        legacy_duration = found
        break
    ui.axe('drag', '--start-x', '195', '--start-y', '240', '--end-x', '195', '--end-y', '700', '--duration', '0.35', '--post-delay', '.5')
assert legacy_duration is not None, 'Legacy turn duration row not found after scrolling up'
ui.axe('tap', '--id', 'legacy-user:duration', '--post-delay', '.5')
legacy_items = ui.wait(
    lambda s: s if by_id(s, 'legacy-answer:process') else None,
    'Legacy turn tool summary did not appear when expanded',
)
assert 'Thought' not in label(by_id(legacy_items, 'legacy-answer:process')), legacy_items
assert not any('thought' in (item.get('AXUniqueId') or '') and (item.get('AXUniqueId') or '').startswith('legacy-') for item in legacy_items)
ui.capture('legacy-expanded', reuse_state=True)
print('PASS: all-provider thinking works across streaming, completion, history, and legacy turns')
