"""Role management, Composer-style run-config sheet, failure recovery and scope isolation."""
import json,sys
from driver import UI
from settings_states import pull,unavailable,no_header_refresh
import catalog
ui=UI(*sys.argv[1:3])
def spoken(item):return ' '.join([str(item.get(key) or '') for key in ('AXLabel','AXValue')]+[spoken(child) for child in item.get('children') or []])
def tap(identifier):
    f=ui.element(identifier)['frame']
    if identifier=='role-shared':
        # UISwitch needs a real finger interval; an instantaneous simulator tap may miss its recognizer.
        step=f"touch -x {f['x']+f['width']*.75} -y {f['y']+f['height']/2} --down --up --delay .15"
        ui.axe('batch','--step',step,'--step','sleep .5')
    else:ui.axe('tap','--id',identifier,'--post-delay','.4')
def toolbar(key):
    node=ui.wait(lambda items:max((item for item in items if item.get('AXLabel')==catalog.text(key) and item.get('type')=='Button'),key=lambda item:item['frame']['y'],default=None),'Missing '+key)
    f=node['frame'];ui.axe('tap','-x',str(f['x']+f['width']/2),'-y',str(f['y']+f['height']/2),'--post-delay','.5')
def go_back():
    node=ui.wait(lambda items:next((item for item in items if item.get('AXUniqueId')=='BackButton' or (item.get('type')=='Button' and item['frame']['x']<60 and item['frame']['y']<120)),None),'Missing Back button')
    f=node['frame'];ui.axe('tap','-x',str(f['x']+f['width']/2),'-y',str(f['y']+f['height']/2),'--post-delay','.5')
def reveal_name():
    for _ in range(3):
        if ui.element('role-name')['frame']['y'] >= 145:break
        ui.axe('drag','--start-x','70','--start-y','350','--end-x','70','--end-y','650','--duration','.4','--post-delay','.3')
def name(value):
    reveal_name()
    tap('role-name')
    ui.wait(lambda items:any((item.get('AXUniqueId') or '').startswith('UIKeyboardLayoutStar') and item['frame']['y']<items[0]['frame']['height']-150 for item in items),'Keyboard did not open')
    if ui.element('role-name').get('AXValue'):ui.axe('tap','--label',catalog.system('clear'),'--post-delay','.2')
    ui.axe('type',value)
    ui.wait(lambda items:any(item.get('AXUniqueId')=='role-name' and item.get('AXValue')==value for item in items),'Name input did not commit')
def failure(key):ui.wait(lambda items:any(item.get('AXUniqueId')=='role-error' and catalog.text(key) in spoken(item) for item in items),'Missing '+key)
def run_config_row(machine_id, expected):
    identifier = f'role-run-config:{machine_id}'
    ui.wait(lambda items: any(item.get('AXUniqueId') == identifier and expected in spoken(item)
                              for item in items), f'Expected {expected} in {identifier}')
def scroll_to(identifier):
    for _ in range(4):
        items=ui.state();node=next((item for item in items if item.get('AXUniqueId')==identifier),None)
        if node and 120<node['frame']['y']<items[0]['frame']['height']-80:return
        h=items[0]['frame']['height'];ui.axe('drag','--start-x','80','--start-y',str(h*.7),'--end-x','80','--end-y',str(h*.35),'--duration','.4','--post-delay','.3')
    raise AssertionError('Not visible: '+identifier)

retry_ids = {'list-unavailable-action', 'list-notice-action'}
retry = ui.wait(lambda items: next((item['AXUniqueId'] for item in items if item.get('AXUniqueId') in retry_ids), None),
                'Missing role list retry action')
if retry == 'list-unavailable-action':
    unavailable(ui, 'settings.roles.unavailable')
ui.capture('roles-load-failed')
tap(retry)
ui.wait(lambda items: not any(item.get('AXUniqueId') in retry_ids for item in items), 'Role list retry did not complete')

ui.element('role:review');no_header_refresh(ui)
assert catalog.text('settings.roles.agentUnavailable') in spoken(ui.element('role:missing'))
ui.capture('roles-list')
tap('role:search');ui.element('role-name')
ui.wait(lambda items: any(catalog.text('settings.roles.readOnly') in spoken(item) for item in items), 'Missing read-only notice')
assert not any(item.get('AXLabel')==catalog.text('common.save') for item in ui.state()),'Non-owner can save'
assert not any(item.get('AXUniqueId')=='role-delete' for item in ui.state()),'Non-owner can delete'
assert not ui.element('role-run-config:m1')['enabled'], 'Non-owner can open run config'
ui.capture('roles-readonly');go_back()

tap('role:multi')
run_config_row('m1', 'Coder')
run_config_row('m2', 'Reviewer')
ui.capture('roles-multiple-targets');go_back()

tap('role:review');name('Search');failure('settings.roles.duplicate');reveal_name();ui.capture('roles-duplicate')
name('Mobile');toolbar('common.save');failure('settings.remote.conflict')
assert ui.element('role-name')['AXValue']=='Mobile';reveal_name();ui.capture('roles-draft-retained');go_back()

tap('role:review');tap('role-shared');ui.wait(lambda items:any(item.get('AXUniqueId')=='role-shared' and item.get('AXValue')=='1' for item in items),'Sharing toggle did not change');name('Mobile');toolbar('common.save')
ui.wait(lambda items:any(item.get('AXUniqueId')=='role:review' and 'Mobile' in spoken(item) for item in items),'Edit was not read back')
assert catalog.text('settings.roles.sharedValue') in spoken(ui.element('role:review'));tap('role:review');assert ui.element('role-name')['AXValue']=='Mobile';reveal_name();ui.capture('roles-edit-readback')
run_config_row('m1', 'Coder')
tap('role-run-config:m1')
ui.wait(lambda items: any(item.get('AXUniqueId') == 'create-picker-agent' for item in items), 'Run config sheet did not open')
ui.capture('roles-run-config-sheet')
tap('create-picker-agent')
ui.wait(lambda items: any(item.get('AXLabel') == 'Researcher' for item in items), 'Missing Researcher option')
ui.axe('tap', '--label', 'Researcher', '--post-delay', '.4')
ui.axe('drag','--start-x','200','--start-y','240','--end-x','200','--end-y','780','--duration','.35','--post-delay','.5')
run_config_row('m1', 'Researcher')
go_back()

tap('role:review')
run_config_row('m1', 'Coder')
tap('role-machine')
ui.wait(lambda items: any(item.get('AXLabel') == 'Laptop' for item in items), 'Missing Laptop option')
ui.axe('tap', '--label', 'Laptop', '--post-delay', '.4')
run_config_row('m2', 'Reviewer')
toolbar('common.save')
tap('role:review')
run_config_row('m2', 'Reviewer')
go_back()

toolbar('settings.roles.add');ui.element('role-name');assert ui.element('role-shared')['AXValue']=='0'
assert not next(item for item in ui.state() if item.get('AXLabel')==catalog.text('common.save'))['enabled']
reveal_name();ui.capture('roles-empty-create')
tap('role-machine')
ui.wait(lambda items: any(item.get('AXLabel') == 'Laptop' for item in items), 'Missing Laptop option')
ui.axe('tap', '--label', 'Laptop', '--post-delay', '.4')
run_config_row('m2', 'Reviewer')
name('Helper');toolbar('common.save')
created=ui.wait(lambda items:next((item for item in items if (item.get('AXUniqueId') or '').startswith('role:') and 'Helper' in spoken(item)),None),'New role missing')
created_id=created['AXUniqueId'];assert 'Laptop' in spoken(created)
ui.capture('roles-created');tap(created_id);assert ui.element('role-name')['AXValue']=='Helper'
scroll_to('role-delete');tap('role-delete');ui.capture('roles-delete-confirmation');toolbar('common.cancel')
tap('role-delete');toolbar('common.delete');failure('settings.roles.unknown');ui.capture('roles-delete-unconfirmed')
assert not next(item for item in ui.state() if item.get('AXLabel')==catalog.text('common.save'))['enabled'],'Unknown write allows replay'
go_back();pull(ui,'role:review',lambda items:not any(item.get('AXUniqueId')==created_id for item in items))
ui.capture('roles-deleted-readback')
tap('role:review');name('Switch');toolbar('common.save')
ui.element('role-scope-switched')
assert not any(item.get('AXUniqueId')=='role-name' for item in ui.state()),'Old account role editor remains visible'
ui.capture('roles-account-switched')
ui.open_case('settings-baseline-live');ui.element('agent-roles');ui.capture('roles-settings-entry');tap('agent-roles');ui.element('list-unavailable-action');ui.capture('roles-entry-offline')
ui.open_case('settings-baseline-live');ui.element('agent-roles');ui.capture('roles-entry-return')
print(json.dumps({'accessRecovered':True,'ownerOnly':True,'multiTargets':True,'composerRunConfigSheet':True,'cancelledChangeDiscarded':True,'savedAgentReadBack':True,'draftRetained':True,'privateCreate':True,'readback':True,'uncertainDeleteNeverReplayed':True,'accountSwitchClosesEditor':True}))
