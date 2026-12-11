"""Native read-only session page: cached then live transcript, title menu, header actions, find, offline reconnect and deletion return."""
import sys
import os
import time
from driver import UI
import catalog

ui = UI(sys.argv[1], sys.argv[2])


def spoken(item):
    return ' '.join([str(item.get(key) or '') for key in ('AXLabel', 'AXValue')] + [spoken(child) for child in item.get('children') or []])


def find_id(items, identifier):
    return next((i for i in items if i.get('AXUniqueId') == identifier), None)


def find_label(items, label):
    return (
        next((i for i in items if i.get('type') == 'Button' and i.get('AXLabel') == label), None)
        or next((i for i in items if i.get('AXLabel') == label), None)
    )


def probe(items=None):
    match = find_id(items or ui.state(), 'session-preview-probe')
    return (match or {}).get('AXValue') or ''


def wait_probe(entry, message):
    return ui.wait(lambda items: items if entry in probe(items).split(',') else None, message)


def wait_text(text):
    return ui.wait(lambda items: items if any(text in spoken(i) for i in items) else None, f'Missing {text}')


def wait_clipboard(text):
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        copied = ui.simctl('pbpaste', ui.udid, timeout=15).stdout.strip()
        if copied == text:
            return
        time.sleep(.2)
    raise AssertionError(f'Clipboard did not receive {text}')


def tap_label(label, post_delay='.6', items=None):
    item = find_label(items, label) if items is not None else None
    if item is None:
        item = ui.wait(lambda current: find_label(current, label), f'Missing {label}')
    ui.tap_frame(item['frame'], post_delay=post_delay, tap_style='simulator')


def tap_more(items=None):
    find_title = catalog.text('session.action.find')

    def menu_is_open(current):
        return any(item.get('type') == 'Button' and item.get('AXLabel') == find_title for item in current)

    # Copy feedback can briefly cover the button. Retry only while the menu is still closed.
    for attempt in range(2):
        current = items if attempt == 0 and items is not None else ui.state()
        if menu_is_open(current):
            return current
        more = find_id(current, 'chat-more') or ui.element('chat-more')
        ui.tap_frame(more['frame'], post_delay='.6', tap_style='simulator')
        try:
            opened = ui.wait(lambda rows: rows if menu_is_open(rows) else None, 'More menu did not open', timeout=6)
            time.sleep(.2)
            return opened
        except AssertionError:
            if attempt == 1:
                raise


def tap_back(items=None):
    back = next((item for item in reversed(items or ()) if item.get('AXUniqueId') == 'BackButton'), None)
    if back is None:
        back = next(item for item in reversed(ui.state()) if item.get('AXUniqueId') == 'BackButton')
    ui.tap_frame(back['frame'], post_delay='.6', tap_style='simulator')


def tap_menu_item(title, items=None):
    # Menu items with a subtitle expose "title, subtitle" as one label.
    item = next((i for i in (items or ()) if (i.get('AXLabel') or '').startswith(title)), None)
    if item is None:
        item = ui.wait(lambda current: next((i for i in current if (i.get('AXLabel') or '').startswith(title)), None), f'Missing {title}')
    ui.tap_frame(item['frame'], post_delay='.6', tap_style='simulator')


def check_reconnect():
    wait_probe('offline', 'Offline scenario did not start')
    ui.capture('offline', reuse_state=True)
    # Disconnected conversations auto-reconnect with exponential backoff without requiring a tap.
    wait_probe('reconnect', 'Auto-reconnect did not reach the session feed')
    wait_text('Live reply with a needle')
    ui.wait(lambda items: not any(i.get('AXUniqueId') == 'chat-overlay-status' for i in items),
            'Pending history sync should not show a floating status on a connected conversation')
    ui.capture('reconnected', reuse_state=True)


def check_archive(items=None):
    menu_items = tap_more(items)
    tap_label(catalog.text('session.action.archive'), items=menu_items)
    ui.wait(lambda rows: not any(i.get('AXUniqueId') == 'session-preview-probe' for i in rows),
            'Archived session page did not return', timeout=10)
    archive_return = ui.capture('archive-return', reuse_state=True)
    assert not any(i.get('AXLabel') == catalog.text('session.toast.archived') for i in archive_return), 'Archive success must be silent'

    ui.open_case('session-preview-archive-error')
    err_items = wait_probe('live', 'Archive failure scenario did not start')
    menu_items = tap_more(err_items)
    tap_label(catalog.text('session.action.archive'), post_delay='.2', items=menu_items)
    # The session-info-bar native check verifies the scoped failure callback after the pop.
    ui.wait(lambda rows: not any(i.get('AXUniqueId') == 'session-preview-probe' for i in rows),
            'Failed archive did not return immediately')
    ui.capture('archive-failure-return', reuse_state=True)

    ui.open_case('session-preview-archived')
    arch_items = wait_probe('live', 'Archived scenario did not start')
    menu_items = tap_more(arch_items)
    unarchive_label = catalog.text('session.action.unarchive')
    if not any(i.get('AXLabel') == unarchive_label for i in menu_items):
        menu_items = ui.wait(lambda rows: rows if any(i.get('AXLabel') == unarchive_label for i in rows) else None,
                             'Archive state did not refresh the menu')
    ui.capture('archived-menu', reuse_state=True)
    tap_label(unarchive_label, items=menu_items)
    unarchived_items = wait_probe('unarchive', 'Unarchive did not reach the session service')
    if not find_id(unarchived_items, 'chat-navigation-title'):
        ui.element('chat-navigation-title')
    return ui.capture('unarchive-stays', reuse_state=True)


if os.environ.get("LODY_VERIFY_SESSION_ARCHIVE_ONLY") == "1":
    live_items = wait_probe("live", "Archive scenario did not start")
    check_archive(live_items)
    sys.exit(0)

if os.environ.get('LODY_VERIFY_SESSION_RECONNECT_ONLY') == '1':
    check_reconnect()
    print('PASS: reconnect works and pending history sync does not show a floating status.')
    sys.exit(0)


live_items = ui.wait(
    lambda items: items if 'live' in probe(items).split(',') and any('Live reply with a needle' in spoken(i) for i in items) else None,
    'Live envelope with reply was not delivered',
)
ui.capture('live', reuse_state=True)
assert not any('Cached reply' in spoken(i) for i in live_items), 'The live revision must replace the cached history'
title = find_id(live_items, 'chat-navigation-title') or ui.element('chat-navigation-title')
assert 'Native session preview' in spoken(title), title

details_btn = find_id(live_items, 'preview-answer:meta:details') or ui.element('preview-answer:meta:details')
ui.tap_frame(details_btn['frame'], post_delay='.5')
details_items = ui.wait(lambda items: items if find_id(items, 'model') else None, 'Missing model')
assert 'Native fixture model' in spoken(find_id(details_items, 'model'))
ui.capture('message-details', reuse_state=True)
tap_label(catalog.text('common.done'), items=details_items)
return_items = ui.wait(lambda items: items if not find_id(items, 'model') and find_id(items, 'session-preview-probe') else None,
                       'Details sheet did not dismiss')
ui.capture('details-return', reuse_state=True)
assert probe(return_items).split(',').count('watch') == 1, 'Opening details started another runtime subscription'
assert 'unwatch' not in probe(return_items).split(','), 'Closing details stopped the owning session feed'

output_ids = (
    'preview-user:duration', 'preview-answer:reply', 'preview-answer:tasks',
    'preview-answer:changes', 'preview-answer:meta:details',
)
output_nodes = {identifier: (find_id(return_items, identifier) or ui.element(identifier)) for identifier in output_ids}
output_rows = [output_nodes[identifier]['frame'] for identifier in output_ids]
assert all(a['y'] + a['height'] <= b['y'] + 1 for a, b in zip(output_rows, output_rows[1:])), \
    'The folded work precedes the answer, tasks, changed files and footer in order'
assert not any(item.get('AXUniqueId') == 'preview-answer:process' for item in return_items), 'Completed tools should start folded'
ui.capture('native-turn-output', reuse_state=True)

files_title = catalog.plural('native.chat.transcript.fileCount', 1)
ui.tap_frame(output_nodes['preview-answer:changes']['frame'], post_delay='.5')
files_items = wait_text('src/App.tsx')
ui.capture('native-turn-files', reuse_state=True)
tap_label(catalog.text('accessibility.closeSheet', title=files_title), items=files_items)

ui.tap_frame(output_nodes['preview-user:duration']['frame'], post_delay='.5')
process_node = ui.element('preview-answer:process')
ui.tap_frame(process_node['frame'], post_delay='.5')
process_items = ui.wait(lambda items: items if find_id(items, 'preview-answer:edit') else None, 'Missing preview-answer:edit')
edit_node = find_id(process_items, 'preview-answer:edit')
assert edit_node['type'] == 'Button'
ui.capture('native-process-sheet', reuse_state=True)
ui.tap_frame(edit_node['frame'])
item_detail_items = wait_text('Native session tool detail')
ui.capture('native-item-details', reuse_state=True)
tap_label(catalog.text('common.done'), items=item_detail_items)
after_item_items = ui.wait(lambda items: items if find_id(items, 'preview-answer:edit') else None, 'Missing preview-answer:edit')
duration_node = find_id(after_item_items, 'preview-user:duration') or ui.element('preview-user:duration')
ui.tap_frame(duration_node['frame'], post_delay='.5')
after_tools_items = ui.wait(
    lambda items: items if find_id(items, 'session-preview-probe') and not find_id(items, 'preview-answer:edit') else None,
    'Missing session-preview-probe',
)
probe_after_tools = probe(after_tools_items)
assert probe_after_tools.split(',').count('watch') == 1, 'Tool details started another runtime subscription'
assert 'unwatch' not in probe_after_tools.split(','), 'Closing tool details stopped the owning feed'


# The task card opens a sheet whose details use the same feed.
tasks_node = find_id(after_tools_items, 'preview-answer:tasks') or ui.element('preview-answer:tasks')
ui.tap_frame(tasks_node['frame'], post_delay='.5')
task_label = 'test-runner, Verify the native session'
tap_label(task_label)
subagent_items = ui.wait(lambda items: items if find_id(items, 'subagent-detail-result') else None, 'Missing subagent-detail-result')
assert 'Native task summary: all checks passed.' in spoken(find_id(subagent_items, 'subagent-detail-result'))
ui.simctl('pbcopy', ui.udid, input='before subagent copy')
copy_btn = find_id(subagent_items, 'subagent-detail-copy') or ui.element('subagent-detail-copy')
ui.tap_frame(copy_btn['frame'], post_delay='.3')
wait_clipboard('Native task summary: all checks passed.')
ui.capture('native-subagent', reuse_state=True)
tap_back(subagent_items)
tasks_list_items = wait_text(task_label)
tap_label(catalog.text('accessibility.closeSheet', title=catalog.text('process.tasks')), items=tasks_list_items)
after_tasks_items = ui.wait(lambda items: items if find_id(items, 'preview-answer:tasks') else None, 'Missing preview-answer:tasks')
assert probe(after_tasks_items).split(',').count('watch') == 1

# Browser preview commands use the injected native service, with no cloud access.
chip = (find_id(after_tasks_items, 'session-preview') or ui.element('session-preview'))['frame']
x, y = chip['x'] + chip['width'] / 2, chip['y'] + chip['height'] / 2
ui.axe('touch', '-x', str(x), '-y', str(y), '--down')
time.sleep(.7)
ui.axe('touch', '-x', str(x), '-y', str(y), '--up')
tap_label(catalog.text('session.preview.copyLink'))
wait_clipboard('https://native-fixture.trycloudflare.com')
preview_items = ui.capture('native-browser-preview')

# The native session owns PR draft handoff.
input_node = find_id(preview_items, 'session-input') or ui.element('session-input')
ui.tap_frame(input_node['frame'], post_delay='.3')
ui.type_into('session-input', 'Keep this draft')
draft_items = ui.state()
original_draft = (find_id(draft_items, 'session-input') or ui.element('session-input')).get('AXValue') or ''
transcript_top = (find_id(draft_items, 'chat-transcript') or ui.element('chat-transcript'))['frame']['y']
ui.axe('tap', '-x', '5', '-y', str(transcript_top + 10), '--post-delay', '.6')
context_btn = ui.element('session-bar:context')
ui.tap_frame(context_btn['frame'], post_delay='.5')
tap_menu_item(catalog.text('bar.context.viewPR'))
pr_items = ui.wait(lambda items: items if find_id(items, 'pr-title') and find_id(items, 'pr-checks') else None, 'Missing pr-title or pr-checks')
ui.tap_frame(find_id(pr_items, 'pr-checks')['frame'], post_delay='.4')
checks_items = ui.wait(lambda items: items if find_id(items, 'pr-check-1') else None, 'Missing pr-check-1')
tap_label(catalog.text('pr.investigate'), items=checks_items)
alert_items = wait_text(catalog.text('pr.draftAdded'))
tap_label(catalog.text('common.ok'), items=alert_items)
tap_back()
pr_returned_items = ui.wait(
    lambda items: items if find_id(items, 'pr-title') and any(i.get('type') == 'Heading' and i.get('AXLabel') == 'PR #31' for i in items) else None,
    'Missing PR sheet heading',
)
# The PR sheet exposes its grabber alongside its own toolbar actions.
pr_header = next(i for i in pr_returned_items if i.get('type') == 'Heading' and i.get('AXLabel') == 'PR #31')['frame']
grabber_x = pr_header['x'] + pr_header['width'] / 2
grabber_y = pr_header['y'] - 12
ui.axe('drag', '--start-x', str(grabber_x), '--start-y', str(grabber_y),
       '--end-x', str(grabber_x), '--end-y', str(grabber_y + 300), '--duration', '.5', '--post-delay', '.6')
after_pr_items = ui.wait(
    lambda items: items if not find_id(items, 'pr-title') and find_id(items, 'session-input') else None,
    'PR sheet did not dismiss',
)
draft = find_id(after_pr_items, 'session-input').get('AXValue') or ''
assert draft.startswith(original_draft + '\n\n') and 'github.com/Innei/lody-ios/pull/31' in draft, draft
ui.capture('native-pr-draft', reuse_state=True)

context_btn = find_id(after_pr_items, 'session-bar:context') or ui.element('session-bar:context')
ui.tap_frame(context_btn['frame'], post_delay='.5')
tap_label(catalog.text('session.title.copyBranch'))
wait_clipboard('feature/native-session')

current_items = check_archive()

# Web SessionHeaderMenu's Copy submenu: every option reaches the clipboard.
copy_menu = catalog.text('session.copy.title')
for option, expected in [
    ('session.copy.baseBranch', 'main'),
    ('session.copy.path', '/Users/preview/.lody/repos/github---innei---lody-ios/worktrees/native-session'),
    ('session.copy.markdown', '# Native session preview\n\nLive reply with a needle'),
    ('session.copy.url', 'https://lody.ai/preview/sessions/native-session'),
    ('session.copy.deeplink', 'lody://session/native-session?workspace=preview-workspace'),
]:
    menu_items = tap_more(current_items)
    tap_label(copy_menu, items=menu_items)
    option_title = catalog.text(option)
    sub_items = ui.wait(
        lambda rows: rows if any((i.get('AXLabel') or '').startswith(option_title) for i in rows) else None,
        f'Missing {option_title}',
    )
    if option == 'session.copy.baseBranch':
        ui.capture('copy-submenu', reuse_state=True)
    tap_menu_item(option_title, items=sub_items)
    wait_clipboard(expected)
    # The clipboard can update before UIKit finishes dismissing the menu.
    current_items = ui.wait(
        lambda rows: rows if not any(i.get('AXLabel') == copy_menu for i in rows) else None,
        'The Copy menu did not close after copying ' + option_title,
    )

# Share submenu groups Share conversation and Share as image under one Share menu.
share_menu = catalog.text('session.action.share')
share_conversation = catalog.text('session.share.conversation')
share_image = catalog.text('session.action.shareImage')
more_items = tap_more(current_items)
more_labels = {i.get('AXLabel') for i in more_items}
assert share_menu in more_labels, 'More menu must include Share submenu'
assert share_conversation not in more_labels, 'Share conversation must live inside Share submenu'
assert share_image not in more_labels, 'Share as image must live inside Share submenu'
tap_label(share_menu, items=more_items)
share_items = ui.wait(
    lambda rows: rows if any(i.get('AXLabel') == share_conversation for i in rows)
    and any(i.get('AXLabel') == share_image for i in rows) else None,
    'Share submenu must offer Share conversation and Share as image',
)
ui.capture('share-submenu', reuse_state=True)
tap_menu_item(share_image, items=share_items)
selection_items = ui.wait(
    lambda rows: rows if find_id(rows, 'chat.shareSelection.toolbar') and find_id(rows, 'chat.shareSelection.cancel') else None,
    'Missing chat.shareSelection.toolbar',
)
ui.tap_frame(find_id(selection_items, 'chat.shareSelection.cancel')['frame'], post_delay='.5')
current_items = ui.wait(
    lambda rows: rows if not find_id(rows, 'chat.shareSelection.toolbar') else None,
    'Share image selection toolbar did not dismiss',
)

# Rename and Change owner write through the session service.
menu_items = tap_more(current_items)
tap_label(catalog.text('session.action.rename'), items=menu_items)
rename_items = ui.wait(lambda rows: rows if any(i.get('type') == 'TextField' for i in rows) else None,
                       'Rename sheet has no title field')
title_field = next(i for i in rename_items if i.get('type') == 'TextField')
renamed = (title_field.get('AXValue') or '') + ' revised'
ui.axe('type', ' revised')
typed_items = ui.wait(
    lambda rows: rows if any(i.get('type') == 'TextField' and (i.get('AXValue') or '').casefold() == renamed.casefold() for i in rows) else None,
    'The new title did not reach the rename field',
)
save_btn = find_id(typed_items, 'rename-session-save') or ui.element('rename-session-save')
ui.tap_frame(save_btn['frame'], post_delay='.5')
current_items = ui.wait(
    lambda rows: rows if 'rename' in probe(rows).split(',')
    and any(i.get('AXUniqueId') == 'chat-navigation-title' and renamed.casefold() in spoken(i).casefold() for i in rows) else None,
    'Rename did not reach the session service and update the header',
)

menu_items = tap_more(current_items)
tap_label(catalog.text('session.owner.change'), items=menu_items)
owner_items = ui.wait(lambda rows: rows if any((i.get('AXLabel') or '').startswith('Ada Lovelace') for i in rows) else None,
                      'Missing Ada Lovelace')
ui.capture('owner-submenu', reuse_state=True)
tap_menu_item('Ada Lovelace', items=owner_items)
current_items = ui.wait(
    lambda rows: rows if 'owner:preview-teammate' in probe(rows).split(',')
    and not any(i.get('AXLabel') == 'Ada Lovelace' for i in rows) else None,
    'Change owner did not update the session and close the menu',
)

menu_items = tap_more(current_items)
tap_label(catalog.text('session.action.find'), items=menu_items)
ui.element('chat-find-field')
ui.axe('type', 'needle')
find_items = ui.wait(
    lambda rows: rows if any(i.get('AXUniqueId') == 'chat-find-count' and (i.get('AXLabel') or i.get('AXValue')) for i in rows) else None,
    'Find did not match the transcript',
)
ui.capture('find', reuse_state=True)
close_find = find_id(find_items, 'chat-find-close') or ui.element('chat-find-close')
ui.tap_frame(close_find['frame'], post_delay='.5')

menu_items = tap_more()
tap_label(catalog.text('session.action.delete'), items=menu_items)
delete_items = ui.wait(
    lambda rows: rows if any(i.get('AXLabel') == catalog.text('session.delete.title') for i in rows) else None,
    'Missing deletion confirmation',
)
buttons = [i for i in delete_items if i.get('type') == 'Button' and i.get('AXLabel') == catalog.text('session.action.delete')]
frame = max(buttons, key=lambda i: i['frame']['y'])['frame']
ui.axe('tap', '-x', str(frame['x'] + frame['width'] / 2), '-y', str(frame['y'] + frame['height'] / 2), '--post-delay', '.5')
ui.wait(lambda rows: not find_id(rows, 'session-preview-probe'), 'Deleted session page did not return', timeout=10)

ui.open_case('session-preview-offline')
check_reconnect()

ui.open_case('session-preview-find')
ui.wait(lambda items: any(i.get('AXUniqueId') == 'chat-find-field' and 'needle' in (i.get('AXValue') or '') for i in items), 'Find query did not open the find bar')
ui.capture('find-query', reuse_state=True)

print('PASS: native session page renders cached then live history, title and header actions (copy submenu, rename, change owner), find, deletion return, offline reconnect and an incoming find query.')
