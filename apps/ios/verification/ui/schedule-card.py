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
    tabs = {'home-tab-chats', 'home-tab-settings', 'home-tab-more'}
    ui.wait(lambda items: tabs <= {item.get('AXUniqueId') for item in items}, 'Missing Home bottom bar')
    assert ui.element('home-new-session').get('AXLabel') == catalog.text(create)


def open_tab(destination):
    tab_id = f'home-tab-{destination}'
    if any(item.get('AXUniqueId') == tab_id for item in ui.state()):
        tap(tab_id)
        return
    tap('home-tab-more')
    tap(f'home-menu-item-{destination}')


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
open_tab('schedules')
tap(task)
editor()
back()
ui.element(task)
home('schedules.new')
ui.capture('back-to-schedules', reuse_state=True)
open_tab('chats')
ui.element('ui-design')
home('tabs.newSession')
