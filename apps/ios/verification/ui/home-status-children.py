"""Fold a family, lift children independently and verify a refused move."""
import sys

import catalog
from driver import UI

ui = UI(*sys.argv[1:])


def drag_to_review(row):
    start = ui.element(row)['frame']
    end = ui.element('label:pinned:review')['frame']
    x = str(start['width'] * .45)
    ui.axe('drag', '--start-x', x, '--start-y', str(start['y'] + start['height'] / 2),
           '--end-x', x, '--end-y', str(end['y'] + end['height'] / 2), '--hold', '.42', '--duration', '.52')


states = [('waiting', 'waiting'), ('running', 'working'), ('error', 'failed'), ('unread', 'unread')]
ui.element('waiting')
ui.capture('expanded')
for index, (child, state) in enumerate(states):
    first = ui.element(child)['frame']
    ui.axe('tap', '-x', '24', '-y', str(first['y'] + first['height'] / 2))
    counts = [catalog.format_value(catalog.text('home.tree.' + key), [1]) for _, key in states[index:]]
    parent = ui.wait(lambda items: next((i for i in items if i.get('AXUniqueId') == 'parent'
                     and ', '.join(counts) in (i.get('AXValue') or '')), None), f'Missing folded counts {counts}')
    assert not any(i.get('AXUniqueId') == child for i in ui.state())
    ui.capture('folded-' + state)
    if state == 'unread':
        break
    frame = parent['frame']
    ui.axe('tap', '-x', '100', '-y', str(frame['y'] + frame['height'] - 20))
    ui.element(child)
    drag_to_review(child)
    ui.wait(lambda items: any(i.get('AXUniqueId') == child and i['frame']['y'] < j['frame']['y']
                              for i in items for j in items if j.get('AXUniqueId') == 'label:focus'),
            f'{child} did not move into Review')
    assert ui.element('parent')['frame']['y'] > ui.element('label:focus')['frame']['y']
    ui.capture('moved-' + state)

drag_to_review('refused')
ui.wait(lambda items: any(catalog.text('home.status.toast.refused') in (i.get('AXLabel') or '')
                          for i in items), 'Refused drop did not display a notice')
ui.capture('refused-drop')
assert ui.element('refused')['frame']['y'] > ui.element('parent')['frame']['y']
print('PASS: folded child priorities and counts, individual child drags, refusal notice and rollback')
