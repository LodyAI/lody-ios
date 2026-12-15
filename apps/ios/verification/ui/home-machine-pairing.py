"""Onboarding copies the install command and follows a server through pairing."""
import subprocess
import sys

import catalog
import pad
from driver import UI

ui = UI(sys.argv[1], sys.argv[2])
COMMAND = 'home-copy-install-command'
STATUS = 'home-machine-pairing-status'
EXPIRY = 'home-machine-pairing-expiry'
GENERATE = 'home-machine-pairing-generate'
DISMISS = 'home-machine-pairing-dismiss'
SIGN_IN = 'home-machine-pairing-sign-in'
INSTALL = "curl -fsSL 'https://api.lody.ai/install.sh' | sh -s -- --channel 'stable'"


def visible(items, identifier):
    return next((i for i in items if i.get('AXUniqueId') == identifier), None)


def status(key):
    label = catalog.text(f'home.onboarding.pairing.{key}')
    return ui.wait(lambda items: next((i for i in items if i.get('AXUniqueId') == STATUS
                                       and i.get('AXLabel') == label), None), f'Missing {label}')


def tap(identifier):
    ui.axe('tap', '--id', identifier)


def command(attempt):
    return INSTALL + f" --auth 'example-token-{attempt}'\"'\"'fixture'"


status('waiting')
description = catalog.text('home.onboarding.description')
items = ui.state()
is_ipad = visible(items, 'ipad-home') is not None
description_frame = next(i['frame'] for i in items if i.get('AXLabel') == description)
assert description_frame['x'] >= 16, 'The guide description clips against the leading edge'
assert description_frame['x'] + description_frame['width'] <= items[0]['frame']['width'] - 16, \
    'The guide description clips against the trailing edge'
install_button = ui.element(COMMAND)
assert description_frame['width'] >= install_button['frame']['width'], 'The guide description is too narrow'
assert install_button['AXValue'] == command(1)
link = ui.element('home-open-download')
assert link['AXLabel'] == catalog.text('home.onboarding.downloadUrl')
assert link['frame']['y'] < install_button['frame']['y']
tap('home-copy-download')
ui.wait(lambda _: subprocess.check_output(['xcrun', 'simctl', 'pbpaste', ui.udid], text=True, timeout=10)
        == catalog.text('home.onboarding.downloadUrl'), 'Wrong desktop link')
first_countdown = ui.element(EXPIRY)['AXLabel']
tap(COMMAND)
ui.wait(lambda _: subprocess.check_output(['xcrun', 'simctl', 'pbpaste', ui.udid], text=True, timeout=10)
        == command(1), 'The copied command was not one line with a shell-quoted token')
ui.wait(lambda items: (expiry := visible(items, EXPIRY)) and expiry.get('AXLabel') != first_countdown,
        'The expiration countdown did not update')
ui.capture('waiting')

# On compact Home, switching tabs really removes Chats from the screen.
if not is_ipad:
    def leave_chats():
        ui.tap_frame(ui.element('home-tab-today')['frame'])
        ui.element('today-stream-page')

    def return_to_chats():
        ui.tap_frame(ui.element('home-tab-chats')['frame'])
        status('waiting')

    leave_chats()
    return_to_chats()
    assert ui.element(COMMAND)['AXValue'] == command(1), 'A tab switch replaced the active command'

tap(DISMISS)
ui.wait(lambda items: visible(items, GENERATE) and not visible(items, COMMAND), 'Cancelled command stayed visible')
tap(GENERATE)
assert ui.element(COMMAND)['AXValue'] == command(2), 'The first pairing must be cancelled before reopening'
ui.open_case('home-machine-pairing-step-expire')
status('expired')
assert not visible(ui.state(), COMMAND), 'An expired command can still be copied'
ui.capture('expired')

tap(GENERATE)
assert ui.element(COMMAND)['AXValue'] == command(3), 'Renewal must use a fresh token'
ui.open_case('home-machine-pairing-step-claim')
status('claimed')
assert not visible(ui.state(), COMMAND), 'A claimed command can still be copied'
ui.capture('signing-in')
ui.open_case('home-machine-pairing-step-register')
status('connected')
ui.capture('connected')
tap(GENERATE)
assert ui.element(COMMAND)['AXValue'] == command(4), 'A second machine must use a fresh token'
tap(DISMISS)
ui.wait(lambda items: not visible(items, STATUS) and not visible(items, COMMAND),
        'The guide stayed after closing with a populated catalog')


def fallback(items, can_retry):
    if is_ipad and not pad.list_visible(items) and any(i.get('AXLabel') == catalog.system('showSidebar') for i in items):
        pad.show_list(ui)
        return None
    if bool(visible(items, GENERATE)) == can_retry:
        return visible(items, SIGN_IN)
    return None


ui.open_case('home-machine-pairing-preview-failure')
hint = ui.wait(lambda items: fallback(items, can_retry=True), 'Missing the plaintext sign-in fallback')
assert hint['AXLabel'] == catalog.text('home.onboarding.commandSignIn')
assert ui.element(COMMAND)['AXValue'] == INSTALL
ui.capture('fallback-failure')

ui.open_case('home-machine-pairing-preview-encrypted')
status('waiting')
assert not visible(ui.state(), SIGN_IN)
encrypted = ui.element(COMMAND)['AXValue']
assert '--e2ee-offer' in encrypted and 'demo_offer' in encrypted and '--auth' not in encrypted
assert '--no-start' in encrypted
windows = ui.wait(lambda items: next((i for i in items if i.get('AXLabel') == 'Windows'), None),
                  'Missing Windows platform choice')
ui.tap_frame(windows['frame'])
powershell = ui.wait(lambda items: (i := visible(items, COMMAND)) and 'install.ps1' in i.get('AXValue', '') and i['AXValue'],
                     'Windows command not shown')
assert '--e2ee-offer' in powershell and 'demo_offer' in powershell and '-NoStart' in powershell
tap(COMMAND)
ui.wait(lambda _: subprocess.check_output(['xcrun', 'simctl', 'pbpaste', ui.udid], text=True, timeout=10)
        == powershell, 'The copied encrypted command was truncated')
ui.capture('encrypted-windows')
ui.open_case('home-machine-pairing-step-claim')
approve = 'home-machine-pairing-approve'
ui.element(approve)
review = ui.element(STATUS)['AXLabel']
assert all(field in review.splitlines() for field in ('demo-mac', '427 591', 'Studio')), review
assert not visible(ui.state(), COMMAND)
ui.capture('encrypted-review')
tap(approve)
status('connected')
ui.capture('encrypted-approved')

if not is_ipad:
    ui.open_case('home-machine-pairing-preview-account')
    status('waiting')
    assert ui.element(COMMAND)['AXValue'] == command(1)
    leave_chats()
    # Both account changes happen offscreen. The original request must already be cancelled
    # before Chats returns to the original account and creates attempt two.
    ui.open_case('home-machine-pairing-step-switch-account-back')
    return_to_chats()
    assert ui.element(COMMAND)['AXValue'] == command(2), 'An account switch kept the old request'

print('PASS: tab restoration, account switch, clipboard, countdown, cancellation, renewal, live states and plaintext fallback and explicit encrypted approval')
