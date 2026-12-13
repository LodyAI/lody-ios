"""Run with --ui-verify --ui-verify-home --ui-verify-sticky-groups.
Switch grouping while scrolled, including transitions that remove visible sections.
"""
import sys
from driver import UI
import catalog
import pad

ui = UI(sys.argv[1], sys.argv[2])
if any(i.get('AXUniqueId') == 'ipad-home' for i in ui.state()):
    pad.show_list(ui)
ui.element('home-chat-list')
ui.axe('tap', '--label', catalog.text('inbox.settings.section.view'), '--post-delay', '.2')
ui.axe('tap', '--label', catalog.text('home.scope.team'), '--post-delay', '.4')
items = ui.state()
assert any((i.get('AXLabel') or '').startswith('Conversation ') for i in items), 'Fixture must contain visible conversations'
pid = next(i['pid'] for i in items if i.get('pid'))
groupings = ['time', 'project', 'status', 'machine']
for index, grouping in enumerate(groupings * 2):
    # Bring lower section headers into view before replacing the snapshot.
    ui.axe('drag', '--start-x', '220', '--start-y', '700', '--end-x', '220',
           '--end-y', '180', '--duration', '.6', '--post-delay', '.15')
    ui.axe('tap', '--label', catalog.text('inbox.settings.section.view'), '--post-delay', '.2')
    # Project also appears in the row-detail options; grouping is the upper menu section.
    option = ui.wait(lambda items: min((i for i in items if i.get('AXLabel') == catalog.text('home.grouping.' + grouping)),
                     key=lambda i: i['frame']['y'], default=None), 'Missing grouping option')
    frame = option['frame']
    if index == len(groupings):
        menu = ui.capture('machine-selected')
        status = next(i['frame'] for i in menu if i.get('AXLabel') == catalog.text('home.grouping.status'))
        machine = next(i['frame'] for i in menu if i.get('AXLabel') == catalog.text('home.grouping.machine'))
        assert abs(status['y'] - machine['y']) < 1, 'Machine should share a button row with Status'
    ui.axe('tap', '-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2), '--post-delay', '.4')
    items = ui.wait(lambda items: items if any(i.get('AXUniqueId') == 'home-chat-list' for i in items) else None,
                    'Grouping must retain the conversation list')
    assert any((i.get('AXLabel') or '').startswith('Conversation ') for i in items), 'Grouping must retain conversation rows'
    assert any(i.get('pid') == pid for i in items), 'App must remain alive across grouping updates'
    assert any(i.get('type') == 'Heading' or 'Header' in i.get('traits', []) for i in items), 'Grouping labels must remain semantic headings'
    if grouping == 'machine':
        ui.wait(lambda items: any(i.get('AXLabel') in ('Fixture Mac', 'Mac mini', 'Studio')
                                  and (i.get('AXUniqueId') or '').startswith('label:machine:') for i in items),
                'Missing machine name above the conversations')
    if index < len(groupings):
        ui.capture('grouping-' + grouping, reuse_state=True)
ui.capture('grouping-survived')
print('PASS: scrolled list survived eight grouping changes without restarting')
