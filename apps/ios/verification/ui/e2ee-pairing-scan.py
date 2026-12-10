"""Scan to join: the scanner opens first, explains a missing camera, and typing the code leads to the same progress and success."""
import sys
import catalog
from driver import UI

ui = UI(sys.argv[1], sys.argv[2])


def present(items, identifier):
    return any(i.get('AXUniqueId') == identifier for i in items)


# 1. The Simulator has no camera, so the scanner says so and offers typing.
assert ui.element('e2ee-scanner-type-code')['frame']['height'] >= 44
assert catalog.text('e2ee.pairing.cameraUnavailable') in (ui.element('e2ee-scanner-message').get('AXLabel') or '')
ui.capture('e2ee-scan-no-camera')
ui.axe('tap', '--id', 'e2ee-scanner-type-code', '--post-delay', '.8')

# 2. Scanning leads, this device's own code stays as the fallback, and adding a device is not offered here.
assert ui.element('e2ee-pairing-scan-qr-button')['frame']['height'] >= 44
ui.element('e2ee-pairing-requester-generate-button')
assert not present(ui.state(), 'e2ee-pairing-mode-picker'), 'Scan to join offers adding another device'
ui.capture('e2ee-scan-join')

# 3. The request waits for "Allow" on the computer, then reports success.
# The driver keeps Shift down after a capital, which turns the digits into symbols.
# Codes are read in any case, so type it in lowercase.
ui.type_into('e2ee-pairing-code-field', '7h4k9m2pq8r5s3t6v1w4x9y2z5a8')
ui.axe('tap', '--id', 'e2ee-pairing-submit-button', '--post-delay', '.2')
ui.element('e2ee-pairing-waiting')
ui.capture('e2ee-scan-waiting')
ui.wait(lambda items: any(i.get('AXUniqueId') == 'e2ee-pairing-outcome' and catalog.text('e2ee.pairing.joined') in (i.get('AXLabel') or '') for i in items),
        'Missing success after joining')
ui.capture('e2ee-scan-joined')
print('PASS: e2ee-pairing-scan UI verification')
