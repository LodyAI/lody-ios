"""Desktop-created medium thinking session opens directly on Medium without sending and without artificial Default entries."""
import sys
from driver import UI

ui = UI(*sys.argv[1:])


def visible(items, identifier):
    return next(
        (item for item in items if item.get('AXUniqueId') == identifier and item.get('frame', {}).get('height', 0) > 0),
        None,
    )


def text_of(item):
    return ' '.join(part for part in (item.get('AXLabel'), item.get('AXValue')) if part)


def assert_no_artificial_default(items, context):
    for item in items:
        combined = text_of(item).strip().lower()
        if not combined:
            continue
        assert 'use the assistant default' not in combined, f'Artificial assistant default leaked ({context}): {item}'
        assert 'default model' not in combined, f'Artificial default model leaked ({context}): {item}'
        assert combined != 'default', f'Artificial Default entry leaked ({context}): {item}'


# 1. Immediately after opening the native conversation (no send), composer chip shows GPT-5 + Medium (not probed Low).
collapsed = ui.wait(
    lambda items: (
        item
        if (item := visible(items, 'session-model-collapsed'))
        and 'GPT-5' in text_of(item)
        and 'Medium' in text_of(item)
        else None
    ),
    'Native conversation composer did not display Desktop GPT-5 / Medium before sending',
)
assert 'Low' not in text_of(collapsed), f'Probed Low effort leaked onto collapsed composer chip: {collapsed}'
assert 'Default' not in text_of(collapsed), f'Artificial Default leaked onto collapsed composer chip: {collapsed}'
ui.capture('desktop-medium-initial')

# 2. Open the run-config sheet and verify Model, Reasoning, Mode, and dynamic Preset values.
ui.axe('tap', '--id', 'session-model-collapsed', '--post-delay', '.6')
model_row = ui.wait(lambda items: visible(items, 'run-config-model'), 'Missing run-config-model row')
effort_row = ui.wait(lambda items: visible(items, 'run-config-effort'), 'Missing run-config-effort row')
permission_row = ui.wait(lambda items: visible(items, 'run-config-permission'), 'Missing run-config-permission row')
preset_row = ui.wait(lambda items: visible(items, 'run-config-config:agent_preset'), 'Missing dynamic agent_preset row')

assert 'GPT-5' in text_of(model_row), f'Model row did not show GPT-5: {model_row}'
assert 'Medium' in text_of(effort_row), f'Effort row did not show Medium: {effort_row}'
assert 'Low' not in text_of(effort_row), f'Effort row fell back to probed Low: {effort_row}'
assert 'Auto' in text_of(permission_row), f'Mode row did not show Auto: {permission_row}'
assert 'Coder' in text_of(preset_row), f'Dynamic Preset row did not show Coder: {preset_row}'
assert_no_artificial_default(ui.state(), 'run-config-sheet')
ui.capture('desktop-medium-sheet')

# 3. Expand each dropdown in turn and confirm zero artificial Default entries exist.
for row_id, expected_option, capture_name in (
    ('run-config-model', 'GPT-5 mini', 'dropdown-model'),
    ('run-config-effort', 'High', 'dropdown-effort'),
    ('run-config-permission', 'Full Access', 'dropdown-permission'),
    ('run-config-config:agent_preset', 'Balanced', 'dropdown-preset'),
):
    ui.axe('tap', '--id', row_id, '--post-delay', '.5')
    items = ui.wait(
        lambda tree: tree if any(expected_option in text_of(node) for node in tree) else None,
        f'Dropdown {row_id} did not reveal option {expected_option}',
    )
    assert_no_artificial_default(items, f'expanded-{row_id}')
    ui.capture(capture_name, reuse_state=True)
    # Collapse row before expanding the next one so every dropdown fits comfortably on screen.
    ui.axe('tap', '--id', row_id, '--post-delay', '.4')

print('PASS: Desktop-created medium thinking session displays Medium immediately without sending and dropdowns contain no artificial Default entries')
