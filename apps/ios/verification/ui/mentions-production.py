"""Actual product screens open the docked reference panel, keep short references, and preserve targets across copy and paste."""
import subprocess
import sys
import time
from driver import UI
import catalog

ui = UI(*sys.argv[1:])

def tap(identifier):
    if identifier.startswith('mention-item:'):
        for attempt in range(5):
            items = ui.state()
            panel = next(i['frame'] for i in items if i.get('AXUniqueId') == 'mention-panel')
            target = next((i['frame'] for i in items if i.get('AXUniqueId') == identifier), None)
            if target and target['y'] >= panel['y'] and target['y'] + target['height'] <= panel['y'] + panel['height']:
                break
            rows = [i['frame'] for i in items if (i.get('AXUniqueId') or '').startswith('mention-item:') and i.get('frame')]
            assert rows, 'Reference panel missing'
            x = rows[0]['x'] + rows[0]['width'] / 2
            # The panel keeps its scroll between triggers: return to the top first, then page down.
            start, end = panel['y'] + panel['height'] - 24, panel['y'] + 24
            if attempt == 0:
                start, end = end, start
            ui.axe('drag', '--start-x', str(x), '--start-y', str(start), '--end-x', str(x), '--end-y', str(end),
                   '--duration', '.4', '--post-delay', '.4')
    ui.element(identifier)
    ui.axe('tap', '--id', identifier, '--post-delay', '.4')

def value(field):
    return ui.element(field).get('AXValue') or ''

def type_text(text):
    ui.axe('type', text)
    ui.restore_software_keyboard()

def shortcut(field, host):
    tap(field)
    # A listed prompt shortcut replaces its trigger with its body; nothing of "/rev" remains.
    ui.type_into(field, '/rev')
    tap('mention-item:ui-review-shortcut')
    assert value(field) == 'Review the diff ', f'The shortcut left its trigger or lost its body: {value(field)!r}'
    ui.capture(host + '-shortcut')
    for _ in range(len(value(field)) + 4):
        ui.axe('key', '42')
    ui.restore_software_keyboard()
    ui.wait(lambda items: not value(field), 'Could not clear the shortcut body')

def choose(field, host):
    tap(field)
    type_text('@')
    files = ui.element('mention-item:file')
    assert catalog.text('mentions.truncated') in str(files.get('AXLabel', '')) + str(files.get('AXValue', '')), 'Truncated file listing lost its notice'
    tap('mention-item:file')
    tap('mention-item:src')
    ui.element('mention-use-directory')
    ui.capture(host + '-files')
    tap('mention-item:src/session.ts')
    assert value(field) == '@src/session.ts ', f'Selected file did not reach the real composer: {value(field)!r}'
    type_text('@')
    tap('mention-item:skill')
    tap('mention-item:/fixture/skills/auth/SKILL.md')
    assert value(field) == '@src/session.ts $auth-review ', f'The real composer lost the machine skill path or prior draft: {value(field)!r}'
    # Sessions and Agent Roles read as their names; they still send their tokens.
    for kind, path, shown in [
        ('session', 'ui-review', '@Review authentication'),
        ('role', 'role-reviewer', '🪼 Reviewer'),
        ('issue', 'issue:11', '#11'),
        ('pr', 'pr:12', '#12'),
        ('cmd', 'compact', '/compact'),
    ]:
        previous = value(field)
        type_text('@')
        tap('mention-item:' + kind)
        ui.element('mention-item:' + path)
        tap('mention-item:' + path)
        assert value(field) == previous + shown + ' ', f'Lost or expanded a reference before send: {value(field)!r}'
    ui.capture(host + '-draft')

def pbpaste():
    return subprocess.check_output(['xcrun', 'simctl', 'pbpaste', ui.udid], text=True, timeout=15)


def allow_paste():
    for _ in range(12):
        if any(item.get('AXLabel') == 'Allow Paste' for item in ui.state()):
            ui.axe('tap', '--label', 'Allow Paste', '--post-delay', '.5')
            return True
        time.sleep(.2)
    return False


def clear_field(field):
    tap(field)
    if value(field):
        ui.axe('key-combo', '--modifiers', '227', '--key', '4')
        time.sleep(.25)
        ui.axe('key', '42')
        time.sleep(.3)
    for _ in range(len(value(field)) + 4):
        if not value(field):
            break
        ui.axe('key', '42')
    ui.wait(lambda items: not value(field), f'Could not clear {field}')


# Start from the real inbox, not a manually wired composer preview.
tap('ui-design')
shortcut('session-input', 'chat')
choose('session-input', 'chat')

# Copy from composer -> clipboard preserves Skill path, session link, and Role ID; send creates user bubble -> Copy -> New Session paste restores chips.
subprocess.run(['xcrun', 'simctl', 'pbcopy', ui.udid], input='copy-sentinel', text=True, check=True, timeout=10)
ui.axe('key-combo', '--modifiers', '227', '--key', '4')
time.sleep(.3)
ui.axe('key-combo', '--modifiers', '227', '--key', '6')
time.sleep(.5)
composer_clip = pbpaste()
for expected in (
    'use /auth-review [Skill Path](/fixture/skills/auth/SKILL.md)',
    '[@Review authentication](lody://session/ui-review)',
    '[Agent Role: Reviewer (agentRoleId: role-reviewer)]',
):
    assert expected in composer_clip, f'Composer copy lost {expected!r}: {composer_clip!r}'

tap('session-send')
bubble = ui.wait(
    lambda items: next(
        (
            i for i in items
            if '@Review authentication' in str(i.get('AXLabel') or '')
            and str(i.get('AXUniqueId') or '').endswith(':user')
            and i.get('frame')
        ),
        None,
    ),
    'Sent/pending user bubble did not appear',
)
assert '[Skill Path]' not in str(bubble.get('AXLabel') or ''), 'User bubble must render compact chips'
subprocess.run(['xcrun', 'simctl', 'pbcopy', ui.udid], input='bubble-sentinel', text=True, check=True, timeout=10)
old_copy_frames = {
    tuple(i['frame'][k] for k in ('x', 'y', 'width', 'height'))
    for i in ui.state()
    if (i.get('AXLabel') or '').casefold() == catalog.system('copy').casefold() and i.get('frame')
}
bf = bubble['frame']
ui.axe('touch', '-x', str(bf['x'] + bf['width'] / 2), '-y', str(bf['y'] + bf['height'] / 2), '--down', '--up', '--delay', '.8')
copy_btn = ui.wait(
    lambda items: next(
        (
            i for i in items
            if (i.get('AXLabel') or '').casefold() == catalog.system('copy').casefold()
            and i.get('frame')
            and tuple(i['frame'][k] for k in ('x', 'y', 'width', 'height')) not in old_copy_frames
        ),
        None,
    ),
    'Context menu Copy did not appear on user bubble',
)
ui.capture('bubble-context-menu')
cf = copy_btn['frame']
ui.axe('tap', '-x', str(cf['x'] + cf['width'] / 2), '-y', str(cf['y'] + cf['height'] / 2), '--post-delay', '.6')
bubble_clip = pbpaste()
assert bubble_clip.rstrip() == composer_clip.rstrip(), f'Bubble Copy mismatch: {bubble_clip!r} vs {composer_clip!r}'

for _ in range(3):
    if not any(i.get('AXUniqueId') == 'BackButton' for i in ui.state()):
        break
    ui.axe('tap', '--id', 'BackButton', '--post-delay', '1')
ui.element('ui-design')
ui.axe('tap', '--label', catalog.text('tabs.newSession'), '--post-delay', '1')
clear_field('create-session-input')
ui.axe('key-combo', '--modifiers', '227', '--key', '25')
time.sleep(.6)
if not value('create-session-input'):
    allow_paste()
ui.wait(lambda items: '$auth-review' in value('create-session-input'), f'Bubble copy did not restore mention chips: {value("create-session-input")!r}')
pasted_sheet = value('create-session-input')
assert '@Review authentication' in pasted_sheet and 'Reviewer' in pasted_sheet, pasted_sheet
assert '[Skill Path]' not in pasted_sheet and 'lody://session/' not in pasted_sheet, pasted_sheet
ui.capture('sheet-pasted-chips')
clear_field('create-session-input')

shortcut('create-session-input', 'sheet')
choose('create-session-input', 'sheet')
print('PASS: production chat and new-session screens preserve reference targets across copy and restore mention chips on paste')
