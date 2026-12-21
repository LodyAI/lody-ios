import sys

import catalog
from driver import UI


ui = UI(sys.argv[1], sys.argv[2])
receipt = 'preview-answer:schedule-created:confirm'
task = 'schedule:daily-review'


def tap(identifier):
    ui.tap_frame(ui.element(identifier)['frame'], post_delay='.7')


def editor():
    name = ui.element('schedule-name')
    assert name.get('AXValue') == 'Daily review', name
    ui.element('schedule-time')


def back():
    button = ui.wait(lambda items: next((item for item in items if item.get('type') == 'Button'
                     and item.get('AXLabel') == 'Back'), None), 'Missing navigation Back button')
    ui.tap_frame(button['frame'], post_delay='.8')


def home(create):
    tabs = {'home-tab-' + name for name in ('chats', 'today', 'schedules', 'settings')}
    ui.wait(lambda items: tabs <= {item.get('AXUniqueId') for item in items}, 'Missing Home tabs')
    assert ui.element('home-new-session').get('AXLabel') == catalog.text(create)


def list_state(state):
    ui.wait(lambda items: any(item.get('AXUniqueId') == 'schedule-fixture-list'
            and item.get('AXValue') == state for item in items), f'Expected schedule list to be {state}')


def open_while_loading():
    ui.open_case('schedule-fixture-hold-list')
    list_state('armed')
    tap(receipt)
    list_state('pending')


tap('ui-design')
ui.element(receipt)
ui.capture('schedule-receipt', reuse_state=True)
tap(receipt)
editor()
ui.capture('from-receipt', reuse_state=True)
back()
returned = ui.wait_for_any_id([receipt, 'home-schedules-list'])
assert returned.get('AXUniqueId') == receipt, 'Back from a schedule card stranded the user on a second Schedules list'
ui.element('session-input')
ui.capture('back-to-session', reuse_state=True)
open_while_loading()
back()
ui.element(receipt)
ui.open_case('schedule-fixture-release-list')
list_state('released')
ui.element('session-input')
open_while_loading()
ui.open_case('schedule-fixture-fail-list')
ui.element('schedule-retry')
ui.capture('load-failure', reuse_state=True)
tap('schedule-retry')
editor()
tap('schedule-last-chat')
ui.element(receipt)
back()
home('tabs.newSession')
ui.capture('back-to-chats', reuse_state=True)
tap('home-tab-schedules')
tap(task)
editor()
back()
ui.element(task)
home('schedules.new')
ui.capture('back-to-schedules', reuse_state=True)
tap('home-tab-chats')
ui.element('ui-design')
home('tabs.newSession')
