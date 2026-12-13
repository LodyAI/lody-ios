"""Idle and Settled placement, pin restoration and parent changes on the offline Home list."""
import sys

import catalog
from driver import UI

ui = UI(*sys.argv[1:])


def tap(item):
    ui.tap_frame(item['frame'], post_delay='.45')


def hold(row):
    frame = ui.element(row)['frame']
    ui.axe('touch', '-x', str(frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2),
           '--down', '--up', '--delay', '.85')
    ui.element('session-preview')


def action(key):
    title = catalog.text(key)
    return ui.wait(lambda items: min((i for i in items if i.get('AXLabel') == title and i.get('type') == 'Button'),
                   key=lambda i: i['frame']['y'], default=None), f'Missing {title}')


def order(*ids):
    def ordered(items):
        positions = {i.get('AXUniqueId'): i['frame']['y'] for i in items if i.get('AXUniqueId') in ids}
        return len(positions) == len(ids) and all(positions[a] < positions[b] for a, b in zip(ids, ids[1:]))
    ui.wait(ordered, f'Expected {ids} in order')


def group(name):
    ui.axe('tap', '--label', catalog.text('inbox.settings.section.view'), '--post-delay', '.45')
    tap(action('home.grouping.' + name))


for name in ('status', 'time', 'project'):
    if name != 'status':
        group(name)
    if name == 'status':
        order('label:focus', 'quiet-week', 'label:settled')
    if name == 'project':
        ui.element('label:group:ui:docs')
    assert catalog.text('home.status.idle') in ui.element('quiet-week')['AXValue']
    ui.element('label:settled')
    ids = [i.get('AXUniqueId') for i in ui.state()]
    assert ids.count('label:settled') == 1 and 'settled-new' not in ids and 'settled-old' not in ids
    ui.capture(name + '-collapsed')
    tap(ui.element('label:settled'))
    order('quiet-week', 'label:settled', 'settled-new', 'settled-old')
    for row, project in [('settled-new', 'Lody iOS'), ('settled-old', 'Docs')]:
        assert sum(i.get('AXUniqueId') == row for i in ui.state()) == 1
        assert project in ui.element(row)['AXValue']
    ui.capture(name + '-settled')
    tap(ui.element('label:settled'))

group('status')
hold('ui-pinned')
action('home.status.settle')
action('session.action.unpin')
ui.capture('pinned-menu')
ui.axe('tap', '-x', '8', '-y', '90', '--post-delay', '.45')

tap(ui.element('label:settled'))
pin = ui.element('pin-b')['frame']
y = str(pin['y'] + pin['height'] / 2)
ui.axe('drag', '--start-x', str(pin['width'] * .75), '--start-y', y,
       '--end-x', str(pin['width'] * .25), '--end-y', y, '--duration', '.4')
settle = action('home.status.settle')
ui.capture('custom-pin-swipe')
tap(settle)
order('label:settled', 'pin-b', 'settled-new')
ui.capture('unpinned-settled', reuse_state=True)
ui.axe('tap', '--label', catalog.text('home.status.toast.undo'), '--tap-style', 'simulator')
order('label:pinned:maintenance', 'pin-b', 'label:focus')
ui.capture('pin-restored')
tap(ui.element('label:settled'))

for verb, target in [('set', 'focus-b'), ('change', 'quiet-week')]:
    hold('focus-a')
    command = action('session.parent.' + verb)
    if verb == 'change':
        action('session.parent.detach')
    ui.capture(verb + '-menu')
    tap(command)
    ui.element('parent-candidate:' + target)
    search = ui.wait(lambda items: next((i for i in items if i.get('type') in ('TextField', 'SearchField')
                     and i.get('AXValue') == catalog.text('session.parent.search')), None),
                     'Parent picker must include search')
    tap(search)
    ui.axe('type', target.split('-')[0])
    ui.wait(lambda items: [i['AXUniqueId'] for i in items if (i.get('AXUniqueId') or '').startswith('parent-candidate:')]
            == ['parent-candidate:' + target], 'Search did not filter the candidate list')
    ui.capture(verb + '-search')
    tap(ui.element('parent-candidate:' + target))
    ui.wait(lambda items: not any(i.get('AXUniqueId') == 'parent-conversation-picker' for i in items),
            'Choosing a search result did not close the picker')
    order(target, 'focus-a')
    assert catalog.text('home.tree.expanded') in ui.element(target)['AXValue']
    ui.capture(verb + '-result')

hold('focus-a')
tap(action('session.parent.detach'))
ui.wait(lambda items: any(i.get('AXUniqueId') == 'quiet-week'
        and catalog.text('home.tree.expanded') not in (i.get('AXValue') or '') for i in items), 'Parent still has a child')
ui.capture('standalone')
hold('focus-a')
action('session.parent.set')
assert not any(i.get('AXLabel') == catalog.text('session.parent.detach') for i in ui.state())
ui.axe('tap', '-x', '8', '-y', '90', '--post-delay', '.45')

tap(ui.element('ui-pinned'))
tap(ui.element('chat-more'))
tap(action('session.status.title'))
action('home.status.settle')
ui.capture('pinned-conversation-status')
print('PASS: idle, global Settled, pinned Settle and Undo, Set/Change parent with search, Detach and pinned conversation menu')
