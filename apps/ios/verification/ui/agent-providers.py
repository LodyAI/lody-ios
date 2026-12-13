"""Provider settings verification across Level 1, Level 2A, Level 2B, and Level 3 flows."""
import sys
from driver import UI
import catalog

ui = UI(sys.argv[1], sys.argv[2])


def visible(identifier):
    for _ in range(8):
        items = ui.state()
        row = next((i for i in items if i.get('AXUniqueId') == identifier), None)
        height = items[0]['frame']['height']
        keyboard = ui.visible_keyboard(items)
        bottom = keyboard['y'] if keyboard else height - 35
        top = 80
        if row and top <= row['frame']['y'] and row['frame']['y'] + row['frame']['height'] < bottom:
            return row
        down = row is not None and row['frame']['y'] < top
        ui.axe('drag', '--start-x', '80', '--start-y', str(bottom * (.45 if down else .85)),
               '--end-x', '80', '--end-y', str(bottom * (.85 if down else .45)), '--duration', '.4')
    raise AssertionError('Not visible: ' + identifier)


def tap(identifier):
    visible(identifier)
    ui.axe('tap', '--id', identifier)


def go_back():
    back = ui.wait(lambda items: next(
        (i for i in items if i.get('type') == 'Button'
         and i.get('AXLabel') in ('Back', 'Agents', 'Codex')
         and i['frame']['x'] < 120 and 0 <= i['frame']['y'] < 160), None),
        'Missing Back button')['frame']
    ui.axe('tap', '-x', str(back['x'] + back['width'] / 2), '-y', str(back['y'] + back['height'] / 2))


# Level 1: Agents list with horizontal machine pill strip
ui.element('provider-machine-chip:studio')
ui.element('provider:codex')
ui.capture('01-agents-list')

# Level 1: each provider's persistent Refresh button sits just inside its chevron (no menu entry).
refresh_label = catalog.text('settings.providers.refreshModels')
codex = visible('provider:codex')
assert refresh_label in (codex.get('custom_actions') or []), 'VoiceOver offers Refresh models and modes'
assert catalog.text('settings.providers.refresh') not in (codex.get('custom_actions') or []), 'Refresh is not duplicated'
frame = codex['frame']
# Chevron at the trailing edge, the 44-point button just inside it.
ui.axe('tap', '-x', str(frame['x'] + frame['width'] - 52), '-y', str(frame['y'] + frame['height'] / 2), '--post-delay', '.3')
reading = catalog.text('settings.providers.readingModelOptions').split('%1$@')[0]
ui.wait(lambda items: any(i.get('AXUniqueId') == 'provider:codex' and reading in (i.get('AXLabel') or '') + (i.get('AXValue') or '')
                          for i in items), 'The refreshing row names the model being read')
assert all(refresh_label not in (i.get('custom_actions') or []) for i in ui.state() if i.get('AXUniqueId') == 'provider:claude'), \
    'Other providers cannot refresh while one runs'
ui.capture('01b-provider-refreshing', reuse_state=True)
ui.wait(lambda items: any(i.get('AXUniqueId') == 'provider:codex' and refresh_label in (i.get('custom_actions') or [])
                          for i in items), 'Refresh did not finish', timeout=30)
ui.element('provider-machine-chip:studio')

# Level 2B: Open Codex detail (clean icon-led layout, inline refresh, zero default labels)
tap('provider:codex')
ui.element('provider-name')
ui.element('provider-header-refresh')
ui.element('provider-title-generation')
assert not any(
    i.get('AXUniqueId') in ('provider-capabilities', 'provider-default-permission', 'provider-advanced')
    for i in ui.state()
), 'Removed mobile rows should not be visible'
ui.capture('02-provider-detail')

# Level 3: Title generation (unset shows no Default label)
tap('provider-title-generation')
ui.element('title-picker:model')
ui.capture('03-title-generation')
go_back()
ui.element('provider-title-generation')

# Level 3: Custom prompt
tap('provider-custom-prompt')
ui.element('provider-prompt-input')
ui.capture('04-custom-prompt')
go_back()
ui.element('provider-custom-prompt')

# Level 3: Environment variables
tap('provider-environment')
ui.element('provider-env:EXISTING_FIXTURE_VALUE')
ui.capture('05-environment')
go_back()
ui.element('provider-environment')

# Return to Level 1
go_back()
ui.element('provider:codex')

# Level 2A: Add provider type picker (Built-in / ACP Providers / Custom; no Presets)
add_label = catalog.text('settings.providers.add')
ui.wait(lambda items: any(i.get('AXLabel') == add_label and i.get('type') == 'Button' for i in items), 'Missing Add button')
ui.axe('tap', '--label', add_label)
ui.element('type:deepseek')
ui.element('type:custom')
ui.capture('06-type-picker')

# Level 2B (Create): DeepSeek Harness with Official/Custom segmented control + inline API key
tap('type:deepseek')
ui.element('provider-deepseek-mode')
ui.element('provider-credential')
ui.capture('07-create-deepseek')

print('PASS: streamlined mobile Agent Settings navigation, inline inputs, and subpages verified')
