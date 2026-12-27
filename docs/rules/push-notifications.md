# Push notifications (iOS)

Read before changing push registration, the Notification Service Extension or notification navigation. These rules bind every caller of the area, not only files in its directory.

- Native OneSignal SDK ownership stays in LodyKit `Notifications/PushNotifications.swift`;
  `PushLifecycle` initializes at app launch, retains SDK listeners and caches
  clicks until `LodyApplication` resolves and acknowledges them. `PushRegistration` serializes
  session-bound APNs writes; only the exact `configuration.selfHostedEnabled` Boolean
  selects direct APNs. OneSignal uses the original verified `userId`, unchanged, as does native ownership.

- `project.yml` and `App` persist the NSE, App Group,
  SDK pin and entitlements across prebuild. Never fix only the generated `Lody.xcodeproj` or `.generated` files.

- Notification navigation accepts only the legacy workspace/session route and resolves
  against the signed-in user's catalog. `recipientUserId` fences clicks after an
  account switch; payloads without a raw recipient are rejected.

- Debug's offline notification fixture never initializes OneSignal or requests real
  permission. See `apps/ios/PUSH_NOTIFICATIONS.md` for setup and verification limits.

- The conversation Live Activity uses the signed-in user and selected workspace. An encrypted workspace shows it once unlocked (`ConversationActivityPolicy.contentAccess`): `clearsNotifications` states and the lock-screen content switch end it, and a pending unlock leaves it unchanged. With that switch off the widget also hides titles as it draws, because a push can start an activity while the app is not running; it shows them only for workspaces in the App Group list of verified standard workspaces (`setPlaintext`), so an unread workspace fails closed. Judge each activity by its own workspace, also while the selected one is loading, and never reconcile before `AuthSession` is `localReady`. Permission approvals happen in the app. The Notifications page's Live Activities switch (`LodyPreferences.liveActivitiesEnabled`, on by default) ends the activity when turned off and lets reconciliation start it again when turned on; the iOS Settings permission still applies.

## Home Screen widgets

The three Home Screen widgets share the Live Activity extension. Preserve the
WidgetKit kinds in `HomeWidgetKind`. Keep them independent of push authorization
and the Live Activities preference. Tapping opens the app normally.

`HomeWidgetCoordinator` in LodyKit publishes display fields to a backend-scoped
App Group cache. Require a matching account, workspace and runtime and a verified
standard workspace. Clear on loss of scope. The extension checks the standard
workspace list again and never queries the network. Keep credentials, message
bodies, member details and raw provider records out of the cache.

A loading catalog may retain the same owner's snapshot without renewing it.
A matching `synced` commits local rows. It can replay on resume before a
network reply. Anchor expiry to the start of a successful check in the
current foreground, account, workspace, runtime generation and catalog cycle.
WebView compares the applied Meta cursor and each relevant computer cursor
with their [remote tails](../../packages/cloud-runtime/README.md#catalog-recovery).
Rust requires a successful `requestCatalog` and a decoded reset baseline.
Its per-computer pulls are best effort, so only a successful refresh of the
matching profile can renew its limits.

Conversation progress uses live session presence. A persisted running flag,
machine online status or pending input pointer cannot establish activity.
Keep a durable request for a response ahead of live work. Add a timeline entry
at each live status expiry so it falls back to unread or disappears while the
app is closed. Keep Live Activity policy independent.

Only configured widgets trigger foreground requests. The authenticated hourly usage
query is independent of catalog readiness. A final 401 or 403 for the current
session clears only the token usage snapshot. A network failure leaves its
original expiry in place.

Restrict limit refreshes to eligible profiles on the user's own online computers
with the query capability. If the catalog omits the query flag, require explicit
confirmation from the matching provider detail and recheck scope before the
request. Read values from the catalog, including after a refresh. Expire snapshots
at 15 minutes, measured from the server window end for usage. Hide a limit at its
reset.
