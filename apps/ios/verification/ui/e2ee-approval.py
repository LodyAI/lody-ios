"""E2EE approval queue: #s= link generation, 3-state requestMac badges, tampered approve hard-disabled, verified approve, and tampered reject."""
import sys
from driver import UI

ui = UI(sys.argv[1], sys.argv[2])


def tap(identifier):
    ui.element(identifier)
    ui.axe('tap', '--id', identifier, '--post-delay', '.6')


def gone(identifier, message):
    ui.wait(lambda items: not any(i.get('AXUniqueId') == identifier for i in items), message)


# 1. Verify initial 3-state pending requests and tampered hard-disable.
ui.element('e2ee.approval.createLink')
ui.element('e2ee.approval.badge.req-verified')
ui.element('e2ee.approval.badge.req-tampered')
ui.element('e2ee.approval.tamperedBanner.req-tampered')
ui.element('e2ee.approval.badge.req-unverified')

tampered_approve = ui.element('e2ee.approval.approve.req-tampered')
assert tampered_approve.get('enabled') is False, (
    f'Tampered request approve button must be disabled: {tampered_approve}'
)
ui.capture('e2ee-approval-states')

# 2. Generate self-issued #s= invite link.
tap('e2ee.approval.createLink')
ui.element('e2ee.approval.copyLink')
ui.element('e2ee.approval.shareLink')
ui.capture('e2ee-approval-link-created')

# 3. Approve verified request directly.
tap('e2ee.approval.approve.req-verified')
gone('e2ee.approval.approve.req-verified', 'Verified join request did not clear after approval')

# 4. Reject tampered request.
tap('e2ee.approval.reject.req-tampered')
gone('e2ee.approval.reject.req-tampered', 'Tampered join request did not clear after rejection')
ui.capture('e2ee-approval-after-decisions')
print('PASS: e2ee-approval UI verification')
