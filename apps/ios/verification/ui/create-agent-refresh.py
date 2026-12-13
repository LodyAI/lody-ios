"""New chat: refresh the selected agent's models and modes from the run-config sheet's Agent list."""
import sys
from driver import UI
import catalog

ui = UI(sys.argv[1], sys.argv[2])


def tap_id(value):
    ui.tap_frame(ui.element(value)['frame'], post_delay='.6')


def has_label(items, label):
    return any((i.get('AXLabel') or '').split(', ', 1)[0] == label for i in items)


def refresh_row(items):
    return next((i for i in items if i.get('AXUniqueId') == 'run-config-agent-refresh'), None)


ui.element('create-session-input')
tap_id('session-model')
ui.element('run-config-agent')

# Before the refresh the agent offers Model A and Model B only.
tap_id('run-config-model')
ui.wait(lambda items: has_label(items, 'Model B'), 'Missing Model B')
assert not has_label(ui.state(), 'Model C'), 'Model C appears only after the refresh'
tap_id('run-config-model')

# The last action in the Agent list names the selection.
tap_id('run-config-agent')
row = ui.element('run-config-agent-refresh')
assert row.get('AXLabel') == catalog.text('create.runConfig.refreshAgent').replace('%@', 'Fixture Agent'), row
assert row.get('enabled', True), 'Refresh is offered for a manageable online agent'
assert row['frame']['height'] >= 44, row
ui.capture('01-agent-refresh-offered', reuse_state=True)

# Running: per-model progress, and a second tap is impossible.
ui.tap_frame(row['frame'], post_delay='.3')
reading = catalog.text('settings.providers.readingModelOptions').split('%1$@')[0]
running = ui.wait(lambda items: (lambda r: r if r and (r.get('AXValue') or '').startswith(reading) else None)(refresh_row(items)),
                  'Missing per-model progress')
assert not running.get('enabled', True), 'A running refresh cannot be started again'
assert all(abs(running['frame'][k] - row['frame'][k]) <= 1 for k in row['frame']), running
ui.capture('02-agent-refresh-running', reuse_state=True)
ui.wait(lambda items: (lambda r: r if r and r.get('enabled', True) and not r.get('AXValue') else None)(refresh_row(items)),
        'Refresh did not finish', timeout=30)

# The refreshed model reaches the Model row without leaving the page.
tap_id('run-config-agent')
tap_id('run-config-model')
model = ui.wait(lambda items: next((i for i in items if i.get('type') == 'Button' and i.get('AXLabel') == 'Model C'), None),
                'Refreshed model missing from the Model row', timeout=20)
ui.capture('03-agent-refresh-applied', reuse_state=True)
ui.tap_frame(model['frame'], post_delay='.6')
assert ui.element('run-config-model')['AXValue'] == 'Model C'
tap_id('run-config-effort')
ui.wait(lambda items: has_label(items, 'low') and has_label(items, 'high'), 'Missing Model C reasoning options')
tap_id('run-config-permission')
ui.wait(lambda items: has_label(items, 'Read Only') and has_label(items, 'Full Access'), 'Missing modes after refresh')

print('PASS: new-chat Agent list refreshes the selected agent with progress, once at a time, and applies its new models in place')
