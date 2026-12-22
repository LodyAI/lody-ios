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

- The conversation Live Activity uses the signed-in user and selected workspace. An encrypted workspace shows it once unlocked (`ConversationActivityPolicy.contentAccess`): `clearsNotifications` states and the lock-screen content switch end it, and a pending unlock leaves it unchanged. With that switch off the widget also hides titles and commands as it draws, because a push can start an activity while the app is not running; it shows them only for workspaces in the App Group list of verified standard workspaces (`setPlaintext`), so an unread workspace fails closed. Judge each activity by its own workspace, also while the selected one is loading, and never reconcile before `AuthSession` is `localReady`. Its remote summaries carry titles visible to the push provider and no permission request ID, so approvals happen in the app; the backend refuses `permission-response` for encrypted workspaces. Keep permission actions bound to the displayed request and use the app Keychain when the intent executes. The Notifications page's Live Activities switch (`LodyPreferences.liveActivitiesEnabled`, on by default) ends the activity when turned off and lets reconciliation start it again when turned on; the iOS Settings permission still applies.
