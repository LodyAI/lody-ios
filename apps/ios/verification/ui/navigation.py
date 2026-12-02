"""Real native links open catalog sessions above one Home, including repeated opens and cold starts."""
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from driver import UI, allow_custom_scheme
import catalog

udid = sys.argv[1]
ui = UI(udid, sys.argv[2])


def stack(expected):
    wants_session = len(expected) > 1
    def matches(items):
        session = any(i.get('AXUniqueId') == 'session-input' for i in items)
        return items if session == wants_session else None
    return ui.wait(matches, f'Expected native {"session" if wants_session else "home"} above one shell root')


def identified(items, identifier):
    return next(i for i in items if i.get('AXUniqueId') == identifier)


def tap_back(items):
    back = ui.find(items, 'BackButton') or ui.element('BackButton')
    ui.tap_frame(back['frame'], post_delay='.3', style='simulator')


def swipe_back():
    # Explicit touch moves reach UIKit's interactive pop on iOS 27.
    ui.axe('drag', '--start-x', '2', '--start-y', '450', '--end-x', '365',
           '--end-y', '450', '--duration', '.5', '--post-delay', '1')


_scheme_allowed = os.environ.get('LODY_UI_SCHEME_ALLOWED') == '1'


def open_url(path):
    global _scheme_allowed
    subprocess.run(['xcrun', 'simctl', 'openurl', udid, f'lody:///{path}'], check=True, timeout=30)
    # First use of the custom scheme shows a SpringBoard confirmation. describe-ui
    # hangs on that alert, so tap Open without reading the tree. Later links must
    # not spend 8s per missing label or tap through the home catalog.
    if _scheme_allowed:
        time.sleep(0.5)
        return
    allow_custom_scheme(ui)
    _scheme_allowed = True


def session(title):
    def matches(items):
        has_input = any(i.get('AXUniqueId') == 'session-input' for i in items)
        has_title = any(i.get('AXUniqueId') == 'chat-navigation-title' and title in (i.get('AXLabel') or '') for i in items)
        return items if has_input and has_title else None
    return ui.wait(matches, f'Missing session titled {title} above Home')


embedded = bool(os.environ.get('LODY_UI_NATIVE'))
_root_swiped = False


def home(name, *, cold=False):
    label = catalog.workspace_switch('我的超长工作区名称不能折行')
    def workspace(items):
        return next((i['frame'] for i in items if i.get('AXLabel') == label and i.get('type') == 'Button'), None)
    def home_visible(items):
        if cold and not ui.find(items, 'ui-verify-ready'):
            return None
        if workspace(items) and not any(i.get('AXUniqueId') == 'session-input' for i in items):
            return items
    items = ui.wait(home_visible, 'Workspace button disappeared or Home is still covered by a conversation',
                    timeout=90 if cold else 30)
    frame = workspace(items)
    assert frame['width'] > 200 and frame['height'] >= 44, frame
    settings = next(i['frame'] for i in items if i.get('AXLabel') == catalog.text('inbox.settings.section.view') and i.get('type') == 'Button')
    assert frame['x'] + frame['width'] <= settings['x'], 'Workspace overlaps navigation actions'
    time.sleep(.5)
    items = ui.state()
    settled = workspace(items)
    assert all(abs(frame[key] - settled[key]) < 1 for key in ('x', 'y', 'width', 'height')), 'Workspace button moved after settling'
    assert not any(i.get('AXUniqueId') == 'BackButton' for i in items), 'Home has a back button'
    global _root_swiped
    if not embedded or not _root_swiped:
        swipe_back()
        items = stack(['index'])
        _root_swiped = True
    ui.capture(name, snapshot=ui.ax_snapshot)
    return items


home('initial-home')
# Recreate the process with the same offline launch contract to cover startup
# ordering between native header configuration and the workspace props.
for index in range(2 if embedded else 3):
    subprocess.run(['xcrun', 'simctl', 'terminate', udid, 'ai.lody.mobile'], check=True, timeout=30)
    ui.invalidate_axe()
    launch = ['xcrun', 'simctl', 'launch', udid, 'ai.lody.mobile', '--ui-verify', '--ui-verify-home', '--ui-verify-session-tabs',
              '-AppleLanguages', f'({catalog.LANGUAGE})',
              '-AppleLocale', 'en_US' if catalog.LANGUAGE == 'en' else 'zh_CN']
    launch.append('--ui-verify-tab-unread')
    subprocess.run(launch, check=True, timeout=30)
    home(f'cold-home-{index}', cold=True)
# iOS 18 aborted when a link replaced the open conversation: Home's queued pop and the
# detail navigation's queued swap both ran inside the keyboard-guide layout pass.
open_url('ui-home/sessions/ui-design')
session('首页交互设计')
open_url('ui-home/sessions/ui-chat')
items = session('纯对话草稿')
ui.capture('relinked-open-session', snapshot=ui.ax_snapshot)
tap_back(items)
items = stack(['index'])
# Exercise the production row push, then cancel an edge pop before completing
# it. The recording also covers toolbar retirement during the push itself.
# Separate HID down/up events can become a long press on a busy CI Simulator.
def design_row(nodes):
    return next((i for i in nodes if i.get('AXLabel') == '首页交互设计'), None)


row = design_row(items) or ui.wait(design_row, 'Missing home session row')
ui.tap_frame(row['frame'], post_delay='.6', style='simulator')
items = session('首页交互设计')
search_label = catalog.text('search.field.placeholder')


def no_home_search(items):
    assert not any((i.get('AXValue') == search_label or (i.get('AXLabel') == search_label and i.get('type') == 'Button')) for i in items), 'Home search leaked over the session'


no_home_search(items)
ui.capture('toolbar-pushed', snapshot=ui.ax_snapshot)

def conversation_header_geometry(items):
    back = identified(items, 'BackButton')['frame']
    title = identified(items, 'chat-navigation-title')['frame']
    assert back['width'] >= 44 and back['height'] >= 44, back
    return (title['x'] - back['x'], title['y'] - back['y'], title['width'], back['width'])

def held_pop():
    container = Path(subprocess.check_output(['xcrun', 'simctl', 'get_app_container', udid, 'ai.lody.mobile', 'data'], text=True).strip())
    signal = container / 'tmp/lody-header-mid.json'
    evidence = container / 'tmp/lody-header-transition.json'
    signal.unlink(missing_ok=True)
    evidence.unlink(missing_ok=True)
    # Non-back drags must not even start a navigation transition.
    for start, end in [((200, 600), (200, 350)), ((300, 450), (80, 450))]:
        ui.axe('drag', '--start-x', str(start[0]), '--start-y', str(start[1]),
               '--end-x', str(end[0]), '--end-y', str(end[1]), '--duration', '.5', '--post-delay', '.6')
        assert not evidence.exists(), 'A non-back drag started a pop'
    process = subprocess.Popen(['axe', 'drag', '--udid', udid, '--start-x', '2', '--start-y', '450',
                                '--end-x', '160', '--end-y', '450', '--duration', '8', '--steps', '4'])
    try:
        deadline = time.monotonic() + 25
        while not signal.exists() and process.poll() is None and time.monotonic() < deadline:
            time.sleep(.05)
        assert signal.exists(), 'No held interactive transition was observed'
        subprocess.run(['xcrun', 'simctl', 'io', udid, 'screenshot', str(ui.output / 'header-held.png')], check=True, timeout=20)
        assert process.wait(timeout=25) == 0
    finally:
        if process.poll() is None:
            process.kill()
            process.wait()
    deadline = time.monotonic() + 5
    while not evidence.exists() and time.monotonic() < deadline:
        time.sleep(.05)
    result = json.loads(evidence.read_text())
    (ui.output / 'header-transition.json').write_text(json.dumps(result))
    assert result['cancelled'], 'Short held drag must cancel'
    samples = [row for row in result['samples'] if .1 < row[0] < .8]
    assert samples and max(row[1] for row in samples) > 20, 'Page never moved'
    for column in (3, 5, 7):
        assert max(row[column] for row in samples) - min(row[column] for row in samples) < 1, ('Header moved relative to page', column)
    assert max(row[2] for row in samples) - min(row[2] for row in samples) > 20, 'Back remained screen-owned'

header_before_cancel = conversation_header_geometry(items)
held_pop()
items = session('首页交互设计')
no_home_search(items)
ui.capture('toolbar-pop-cancelled', snapshot=ui.ax_snapshot)
header_after_cancel = conversation_header_geometry(items)
assert all(abs(before - after) < 1 for before, after in zip(header_before_cancel, header_after_cancel)), (
    'Cancelled pop changed relative back/title geometry', header_before_cancel, header_after_cancel)
# A second cancellation must not accumulate offsets.
ui.axe('drag', '--start-x', '2', '--start-y', '450', '--end-x', '65',
       '--end-y', '450', '--duration', '1', '--post-delay', '.6')
items = session('首页交互设计')
assert all(abs(before - after) < 1 for before, after in zip(header_before_cancel, conversation_header_geometry(items)))

# A deeper native file page must keep its own bar and return to the page-owned header.
ui.open_case('home-file-preview')
file_row = 'diff-preview:changes:docs/superpowers/.diff-check.md'
ui.tap_frame(ui.element(file_row)['frame'], post_delay='.6')
ui.elements('diff-toolbar-stats', 'BackButton')
ui.capture('native-detail', snapshot=ui.ax_snapshot)
swipe_back()
ui.element(file_row)
# Portrait detail roots are native sheets; dismiss the sheet, not its root stack.
ui.axe('drag', '--start-x', '200', '--start-y', '100', '--end-x', '200',
       '--end-y', '820', '--duration', '.5', '--post-delay', '1')
ui.wait(lambda items: not any(i.get('AXUniqueId') == file_row for i in items), 'Detail sheet did not dismiss')
items = session('首页交互设计')
assert all(abs(before - after) < 1 for before, after in zip(header_before_cancel, conversation_header_geometry(items)))
ui.capture('detail-returned', snapshot=ui.ax_snapshot)

# The header dot announces unseen output in other Tabs. Working status belongs
# to each row in the expanded panel, even after all background output is viewed.
unread = catalog.text('session.relations.unread')
tabs = ui.find(items, 'chat-directory-tabs') or ui.element('chat-directory-tabs')
assert tabs.get('AXValue') == unread
ui.tap_frame(tabs['frame'], post_delay='.3')
history_tab, _ = ui.elements('tab:ui-history-tab', 'tab:ui-unread-tab')
ui.capture('tab-panel-working-and-unread', snapshot=ui.ax_snapshot)
ui.tap_frame(history_tab['frame'], post_delay='.3')
tabs = identified(session('Waiting for tab history'), 'chat-directory-tabs')
assert tabs.get('AXValue') == unread
ui.capture('tab-background-unread', snapshot=ui.ax_snapshot)
ui.tap_frame(tabs['frame'], post_delay='.3')
ui.tap_frame(ui.element('tab:ui-unread-tab')['frame'], post_delay='.3')
tabs = identified(session('Unread tab output'), 'chat-directory-tabs')
assert not tabs.get('AXValue'), 'The selected Tab must not light the header dot'
ui.tap_frame(tabs['frame'], post_delay='.3')
ui.tap_frame(ui.element('tab:ui-design')['frame'], post_delay='.3')
tabs = identified(session('首页交互设计'), 'chat-directory-tabs')
assert not tabs.get('AXValue'), 'Local viewing must clear the dot while the other Tab is still working'
ui.capture('tab-working-without-unread-dot', snapshot=ui.ax_snapshot)

swipe_back()
def home_search(items):
    return any(i.get('AXValue') == search_label or (i.get('AXLabel') == search_label and i.get('type') == 'Button') for i in items)


items = home('toolbar-returned')
if not home_search(items):
    ui.wait(home_search, 'Home search did not return')

for index in range(1 if embedded else 2):
    open_url('ui-home/sessions/ui-design')
    session('首页交互设计')
    ui.capture(f'linked-session-{index}', snapshot=ui.ax_snapshot)
    ui.axe('drag', '--start-x', '80', '--start-y', '450', '--end-x', '385',
           '--end-y', '450', '--duration', '.5', '--post-delay', '1')
    home(f'returned-{index}')

# A fresh link while a session is already open replaces the external path above Home.
open_url('ui-home/sessions/ui-design')
session('首页交互设计')
open_url('ui-home/sessions/ui-chat')
items = session('纯对话草稿')
ui.capture('relinked-session', snapshot=ui.ax_snapshot)
tap_back(items)
home('relinked-return')

print('PASS: warm, cold, toolbar and relinked session links return to one Home.')

# Exercise the real page-owned header over a long transcript without fixture controls.
ui.open_case('send-header-preview')
def header_scene(items):
    if (ui.find(items, 'session-input') and ui.find(items, 'chat-navigation-title') and ui.find(items, 'chat-transcript')
            and any('The first check is an ordinary new turn' in (i.get('AXLabel') or '') for i in items)):
        return items


items = ui.wait(header_scene, 'Header fixture transcript and composer did not load')
title = identified(items, 'chat-navigation-title')
assert 'Studio MacBook Pro' in title.get('AXLabel', ''), 'Missing machine subtitle'
header = title['frame']
transcript = identified(items, 'chat-transcript')['frame']
assert transcript['y'] < header['y'] + header['height'], 'Transcript no longer underlaps the header'
assert not ui.find(items, 'send-connect'), 'Debug controls obscure the header'
ui.capture('transparent-header-resting', snapshot=ui.ax_snapshot)
ui.axe('drag', '--start-x', '200', '--start-y', '320', '--end-x', '200',
       '--end-y', '570', '--duration', '1', '--post-delay', '1')
_, title = ui.elements('chat-scroll-to-bottom', 'chat-navigation-title')
after = title['frame']
assert all(abs(header[key] - after[key]) < 1 for key in ('x', 'y', 'width', 'height')), 'Scrolling moved the header'
ui.capture('transparent-header-underlap', snapshot=ui.ax_snapshot)
print('PASS: transparent header stays fixed over scrolled content; inspect the native soft edge visually.')
