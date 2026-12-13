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
reading = catalog.text('settings.providers.readingModelOptions').split('%1$@')[0]


def refresh_provider(identifier, other, capture):
    provider = visible(identifier)
    actions = provider.get('custom_actions') or []
    assert refresh_label in actions, 'VoiceOver offers Refresh models and modes'
    assert catalog.text('settings.providers.refresh') not in actions, 'Refresh is not duplicated'
    frame = provider['frame']
    button = ui.element(identifier + ':refresh')['frame']
    assert button['width'] >= 44 and button['height'] >= 44, button
    assert abs(button['y'] + button['height'] / 2 - frame['y'] - frame['height'] / 2) <= 1, button
    # The 16-point margin alone means the button displaced the disclosure to its left.
    assert frame['x'] + frame['width'] - button['x'] - button['width'] >= 24, button
    ui.tap_frame(button, post_delay='.3')
    items = ui.wait(lambda items: items if any(i.get('AXUniqueId') == identifier and
                    reading in (i.get('AXLabel') or '') + (i.get('AXValue') or '') for i in items) else None,
                    'The refreshing row names the model being read')
    for row_id in (identifier, other):
        row = next(i for i in items if i.get('AXUniqueId') == row_id)
        assert refresh_label not in (row.get('custom_actions') or []), 'Only one refresh can run'
    spinner = next(i for i in items if i.get('AXUniqueId') == identifier + ':refresh')
    assert not spinner['enabled'] and all(abs(spinner['frame'][k] - button[k]) <= 1 for k in button), spinner
    ui.capture(capture, reuse_state=True)
    ui.wait(lambda items: any(i.get('AXUniqueId') == identifier and refresh_label in (i.get('custom_actions') or [])
                              for i in items), 'Refresh did not finish', timeout=30)


refresh_provider('provider:codex', 'provider:claude', '01b-provider-refreshing')
assert catalog.text('settings.providers.usage') in (visible('provider:claude').get('custom_actions') or [])
refresh_provider('provider:claude', 'provider:codex', '01c-quota-provider-refreshing')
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
