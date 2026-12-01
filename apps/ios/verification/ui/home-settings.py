"""Native Home Settings tab, Debug return and a nested settings page."""
import sys
import subprocess
from driver import UI
import catalog

ui = UI(*sys.argv[1:])
workspace_name = '我的超长工作区名称不能折行'
avatar_label = catalog.workspace_switch(workspace_name)
def home_ready():
    ui.wait(lambda items: any(i.get('AXLabel') == avatar_label for i in items), 'Missing workspace avatar')
home_ready()
ui.element('home-tab-today')
assert not any(i.get('AXUniqueId') == 'home-today-button' for i in ui.state()), 'Today button must not appear in top bar'
assert not any(i.get('AXUniqueId') == 'OverflowBarButtonItem' for i in ui.state()), 'Home navigation bar overflowed'

ui.axe('tap', '--id', 'home-tab-today', '--tap-style', 'simulator')
ui.element('today-stream-page')
ui.axe('tap', '--id', 'home-tab-settings', '--tap-style', 'simulator')
ui.element('account')
subprocess.run(['xcrun', 'simctl', 'openurl', ui.udid, 'lody:///debug'], check=True, timeout=30)
ui.element('permission-native-preview')
assert not any(i.get('AXUniqueId') == 'account' for i in ui.state())
ui.capture('debug')
ui.axe('tap', '--id', 'BackButton', '--tap-style', 'simulator', '--post-delay', '1')
ui.element('account')
assert not any(i.get('AXUniqueId') == 'permission-native-preview' for i in ui.state())


ui.capture('settings')
preferences = ui.element('preferences')
general = ui.element('workspace-general')
agent = ui.element('remote-agent')
assert preferences['AXLabel'] == catalog.text('settings.preferences.title'), preferences
assert general['AXLabel'] == catalog.text('settings.workspace.general'), general
assert abs(preferences['frame']['height'] - agent['frame']['height']) < 1, (preferences, agent)
assert abs(general['frame']['height'] - agent['frame']['height']) < 1, (general, agent)
ui.axe('tap', '--id', 'preferences', '--tap-style', 'simulator')
ui.element('app-icon')
ui.capture('preferences')
ui.axe('tap', '--label', catalog.text('common.back'), '--tap-style', 'simulator')
ui.element('account')
ui.axe('tap', '--id', 'home-tab-chats', '--tap-style', 'simulator')
home_ready()
ui.element('home-tab-today')
assert not any(i.get('AXUniqueId') == 'OverflowBarButtonItem' for i in ui.state()), 'Home navigation bar overflowed'
ui.capture('settings-closed')

print('PASS: Home switches to Settings, enters Debug and Preferences, and returns to Chats.')
