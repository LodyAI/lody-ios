"""Switch computers on a prefilled creation page using the inline picker."""
import sys
from driver import UI

ui = UI(*sys.argv[1:])


def picker(value):
    return ui.wait(lambda items: next((item for item in items
                   if item.get('type') == 'Button' and item.get('AXValue') == value), None),
                   f'Missing picker for {value}')


draft = ui.element('create-session-input')['AXValue']
assert draft == 'https://github.com/acme/widget/pull/19', draft
picker('main')
ui.tap_frame(picker("lz's mac studio")['frame'])
alternative = ui.wait_for_text('dev-linux')
ui.screenshot('computer-picker')
ui.tap_frame(alternative['frame'])
picker('dev-linux')
picker('acme/widget')
picker('main')
assert ui.element('create-session-input')['AXValue'] == draft, 'Switching computers lost the draft'
print('PASS: switched computers and kept the repository, branch and draft')
