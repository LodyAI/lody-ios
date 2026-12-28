"""Exercise the native picker's home warning, nested pushes and new-folder transition."""
import sys

import catalog
from driver import UI


ui = UI(*sys.argv[1:])
ui.open_case('directory-preview')


def tap(text):
    ui.tap_frame(ui.wait_for_text(text)['frame'])


def ready(path):
    use = catalog.text('directory.accessibility.use')
    ui.wait(lambda items: ui.find_text(items, path) and any(
        item.get('AXLabel') == use and item.get('enabled') for item in items
    ), f'Folder did not become selectable: {path}')


tap('Studio Mac')
ready('/Users/demo')
ui.wait_for_text('Documents')
tap(catalog.text('directory.accessibility.use'))
ui.wait_for_text(catalog.text('directory.homeWarning.title'))
ui.capture('home-confirmation')
tap(catalog.text('common.cancel'))
tap('Projects')
ready('/Users/demo/Projects')
tap('lody-ios')
ready('/Users/demo/Projects/lody-ios')
ui.capture('nested-folder')
tap(catalog.text('directory.newFolder.title'))
ui.wait(lambda items: any(i.get('type') == 'TextField' for i in items) and ui.keyboard_ready(items),
        'Expected the new folder name field and keyboard')
try:
    ui.axe('type', 'scratch')
    ui.wait(lambda items: any(i.get('type') == 'TextField' and i.get('AXValue') == 'scratch' for i in items),
            'Folder name did not commit')
    ui.axe('tap', '--label', catalog.text('directory.newFolder.create'))
    ready('/Users/demo/Projects/lody-ios/scratch')
finally:
    # Restoring the keyboard while the alert is open moves its buttons.
    ui.restore_software_keyboard()
ui.capture('created-folder')
print('PASS: dismissed the home warning, navigated two levels and entered the newly created folder')
