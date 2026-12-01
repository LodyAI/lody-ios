"""Cross-day drag and Move to today through the native outline."""
import sys
from driver import UI

ui = UI(*sys.argv[1:])


def center(node):
    frame = node['frame']
    return ('-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2))


def has_id(items, identifier):
    return any(item.get('AXUniqueId') == identifier for item in items)


def open_node_menu(row_id):
    row = ui.element(row_id)
    _, _, _, y = center(row)
    ui.axe('touch', '-x', '26', '-y', y, '--down', '--up', '--delay', '.65')
    return menu_action('Select')


def menu_action(title):
    return ui.wait(lambda items: next((n for n in items if n.get('AXLabel') == title), None),
                   f'Today node menu is missing {title}')


open_node_menu('today-row-text-n-1')
assert not any(n.get('AXLabel') == 'Move to today' for n in ui.state())
ui.capture('today-node-menu')
ui.axe('tap', '-x', '24', '-y', '173')
ui.wait(lambda items: not any(n.get('AXLabel') == 'Select' for n in items), 'Today menu did not dismiss')
ui.axe('tap', *center(ui.element('today-nav-calendar')))
ui.axe('tap', *center(ui.element('today-cal-yesterday')))
ui.element('today-back-to-today')
open_node_menu('today-row-text-y-1')
menu_action('Move to today')
ui.capture('earlier-node-menu')
ui.axe('tap', *center(menu_action('Select')))
ui.axe('tap', *center(ui.element('today-row-text-y-2')))
ui.wait(lambda items: any(n.get('AXLabel') == '2 selected' for n in items), 'Two earlier rows were not selected')
today_batch = ui.element('today-batch-move-to-today')
ui.capture('earlier-batch-bar')
ui.axe('tap', *center(today_batch))
moved = ui.element('today-row-text-y-1')
ui.element('today-batch-bar')
assert ui.element('today-row-text-n-9')['frame']['y'] < moved['frame']['y']
assert moved['frame']['y'] < ui.element('today-row-text-y-2')['frame']['y']
assert not has_id(ui.state(), 'today-batch-move-to-today')
ui.capture('moved-to-today-selected')
ui.axe('tap', *center(ui.element('today-batch-done')))
ui.wait(lambda items: not has_id(items, 'today-batch-bar'), 'Batch mode did not end')
source = ui.element('today-row-text-y-3')['frame']
target = ui.element('today-row-text-y-1')['frame']
ui.axe('drag', '--start-x', '30', '--start-y', str(source['y'] + source['height'] / 2),
       '--end-x', '16', '--end-y', str(target['y'] + 2), '--hold', '.65', '--duration', '.85')
ui.element('today-batch-bar')
assert ui.element('today-row-text-y-3')['frame']['y'] < ui.element('today-row-text-y-1')['frame']['y']
ui.capture('cross-day-drag-result')


