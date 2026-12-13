"""Verify all-provider Agent Thinking in production SessionController (streaming, deferred collapse/expand, completion, history, legacy)."""
import sys
from driver import UI

ui = UI(*sys.argv[1:])
ui.element('session-preview-probe')


def by_id(items, identifier):
    return next((item for item in items if item.get('AXUniqueId') == identifier), None)


def label(item):
    return (item.get('AXLabel') or '') + ' ' + (item.get('AXValue') or '')


def scroll_until_visible(identifier, direction='down', max_y=700, min_y=130, attempts=8):
    for _ in range(attempts):
        found = by_id(ui.state(), identifier)
        if found and min_y <= found['frame']['y'] <= max_y:
            return found
        if direction == 'down':
            ui.axe('drag', '--start-x', '195', '--start-y', '620', '--end-x', '195', '--end-y', '220', '--duration', '0.35', '--post-delay', '.45')
        else:
            ui.axe('drag', '--start-x', '195', '--start-y', '240', '--end-x', '195', '--end-y', '680', '--duration', '0.35', '--post-delay', '.45')
    return None


# 1. Completed history turn with thinking starts folded; live turn starts with closed thinking disclosures.
items = ui.wait(
    lambda s: s if by_id(s, 'history-user:duration') and by_id(s, 'live-answer:process:live-thought') else None,
    'Thinking fixture did not render history and live turns',
)
assert by_id(items, 'history-answer:process') is None, 'Completed turn work must start folded'
assert by_id(items, 'history-answer:hist-thought') is None, 'Completed thought must start hidden'
assert by_id(items, 'live-answer:live-prior-thought') is None, 'Prior thought in live turn must default closed'
assert by_id(items, 'live-answer:live-thought') is None, 'Live thought must default closed'
ui.capture('initial', reuse_state=True)

# 2. Expand completed history turn's "Worked for …" -> Thought disclosure defaults closed alongside tool summary.
ui.axe('tap', '--id', 'history-user:duration', '--post-delay', '.5')
items = ui.wait(
    lambda s: s if by_id(s, 'history-answer:process') and by_id(s, 'history-answer:process:hist-read') else None,
    'Expanding completed work did not reveal Thought disclosure and tool summary',
)
assert by_id(items, 'history-answer:hist-thought') is None, 'Thought inside expanded work must still start closed'
thought_header = by_id(items, 'history-answer:process')
tool_summary = by_id(items, 'history-answer:process:hist-read')
hist_reply = by_id(items, 'history-answer:hist-reply')
assert thought_header['frame']['y'] < tool_summary['frame']['y'] < hist_reply['frame']['y'], (
    'Expanded work must preserve thought -> tool -> answer order',
    thought_header['frame'], tool_summary['frame'], hist_reply['frame'],
)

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
ui.capture('history-expanded')

# 4. Scroll down to live streaming turn, open live thinking disclosure, and grow it past the viewport so it defers.
assert scroll_until_visible('live-answer:process:live-thought', direction='down', max_y=700) is not None, (
    'Live thinking disclosure did not scroll above the composer'
)
ui.axe('tap', '--id', 'live-answer:process:live-thought', '--post-delay', '.5')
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

# Position the live disclosure near the upper half so the long streaming thought's tail sits offscreen below the viewport,
# activating deferred offscreen Markdown streaming, then send another delta while deferred.
ui.axe('drag', '--start-x', '195', '--start-y', '420', '--end-x', '195', '--end-y', '300', '--duration', '0.25', '--post-delay', '.5')
assert scroll_until_visible('live-answer:process:live-thought', direction='up', max_y=520, min_y=130) is not None, (
    'Live thinking disclosure was not visible near the upper viewport'
)
ui.open_case('thinking-step-delta')
ui.wait(
    lambda s: by_id(s, 'live-answer:live-thought'),
    'Deferred streaming thought disappeared unexpectedly before collapse',
)
ui.capture('streaming-expanded', reuse_state=True)

# 5. Collapse the live streaming thought while its tail is deferred offscreen -> prose must collapse, not just flip the chevron.
ui.axe('tap', '--id', 'live-answer:process:live-thought', '--post-delay', '.5')
ui.wait(
    lambda s: s if by_id(s, 'live-answer:process:live-thought') and by_id(s, 'live-answer:live-thought') is None else None,
    'Tapping live Thinking disclosure while deferred did not collapse its thought content',
    timeout=12,
)
ui.capture('streaming-collapsed', reuse_state=True)

# 6. Re-expand the live streaming thought (catching up with the latest delta and re-deferring its offscreen tail),
# then expand and collapse the earlier collapsed Thought row in the same deferred entry.
ui.axe('tap', '--id', 'live-answer:process:live-thought', '--post-delay', '.5')
ui.wait(
    lambda s: (
        by_id(s, 'live-answer:live-thought')
        if by_id(s, 'live-answer:live-thought')
        and 'Streaming Tail Update' in label(by_id(s, 'live-answer:live-thought'))
        else None
    ),
    'Re-expanding live Thinking disclosure did not show the updated streaming thought',
)
assert scroll_until_visible('live-answer:process', direction='up', max_y=450, min_y=130) is not None, (
    'Earlier Thought disclosure in live turn was not visible'
)
ui.axe('tap', '--id', 'live-answer:process', '--post-delay', '.5')
items = ui.wait(
    lambda s: s if by_id(s, 'live-answer:live-prior-thought') else None,
    'Expanding an earlier Thought disclosure while the live tail is deferred did not reveal its content',
)
prior_header = by_id(items, 'live-answer:process')
prior_body = by_id(items, 'live-answer:live-prior-thought')
prior_tool = by_id(items, 'live-answer:process:live-prior-tool')
assert 'Catalogued earlier architecture notes' in label(prior_body), prior_body
assert prior_header['frame']['y'] < prior_body['frame']['y'] < prior_tool['frame']['y'], (
    'Expanded prior thought while deferred must appear between its disclosure header and the following tool summary',
    prior_header['frame'], prior_body['frame'], prior_tool['frame'],
)
ui.capture('deferred-prior-thought-expanded', reuse_state=True)

ui.axe('tap', '--id', 'live-answer:process', '--post-delay', '.5')
ui.wait(
    lambda s: s if by_id(s, 'live-answer:live-prior-thought') is None and by_id(s, 'live-answer:live-thought') is not None else None,
    'Collapsing an earlier Thought disclosure while deferred did not hide its content cleanly',
)

# 7. Finish the live turn while live thinking is open -> final answer lands and opened thought stays pinned open.
ui.open_case('thinking-step-finish')
ui.wait(
    lambda s: by_id(s, 'session-send') or by_id(s, 'live-answer:live-reply'),
    'Live turn did not complete after thinking-step-finish',
)
if by_id(ui.state(), 'chat-scroll-to-bottom'):
    ui.axe('tap', '--id', 'chat-scroll-to-bottom', '--post-delay', '.6')
items = ui.wait(
    lambda s: s if by_id(s, 'live-answer:live-reply') and by_id(s, 'live-answer:live-thought') else None,
    'Completed live turn must show both its final answer and the pinned-open thought',
)
ui.capture('completed-pinned', reuse_state=True)

# 8. Scroll to top and confirm legacy turn without thinking has no thought disclosure.
legacy_duration = None
for _ in range(8):
    found = by_id(ui.state(), 'legacy-user:duration')
    if found and found['frame']['y'] >= 130:
        legacy_duration = found
        break
    ui.axe('drag', '--start-x', '195', '--start-y', '220', '--end-x', '195', '--end-y', '740', '--duration', '0.25', '--post-delay', '.4')
assert legacy_duration is not None, 'Legacy turn duration row not found after scrolling up'
ui.axe('tap', '--id', 'legacy-user:duration', '--post-delay', '.5')
legacy_items = ui.wait(
    lambda s: s if by_id(s, 'legacy-answer:process') else None,
    'Legacy turn tool summary did not appear when expanded',
)
assert 'Thought' not in label(by_id(legacy_items, 'legacy-answer:process')), legacy_items
assert not any('thought' in (item.get('AXUniqueId') or '') and (item.get('AXUniqueId') or '').startswith('legacy-') for item in legacy_items)
ui.capture('legacy-expanded', reuse_state=True)
print('PASS: all-provider thinking works across streaming, deferred collapse/expand, completion, history, and legacy turns')
