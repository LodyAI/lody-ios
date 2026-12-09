import Foundation

var launchPermissionRequests = 0
PushPermissionLaunchRequest.perform {
  launchPermissionRequests += 1
}
precondition(launchPermissionRequests == 1, "app launch requests notification permission")

var clicks = PushClickBuffer()
clicks.receive(id: "first", route: "/work/sessions/one", userId: "alice")
precondition(clicks.pending?["id"] == "first")
clicks.identify("alice")
precondition(clicks.pending?["id"] == "first", "same-account cold restoration preserves intent")
clicks.receive(id: "second", route: "/work/sessions/two", userId: "alice")
clicks.acknowledge("first")
precondition(clicks.pending?["id"] == "second", "stale JS ack must not erase a newer click")
clicks.identify("bob")
precondition(clicks.pending == nil)
clicks.receive(id: "third", route: "/work/sessions/two", userId: "bob")
clicks.identify(nil)
precondition(clicks.pending == nil)
clicks.receive(id: "bad", route: String(repeating: "/", count: 2049), userId: "bob")
precondition(clicks.pending == nil)
for id: String? in [nil, "", "local-placeholder"] { precondition(!PushClickBuffer.isRegistered(id)) }
precondition(PushClickBuffer.isRegistered("server-assigned-subscription"))
print("PASS: launch permission request, cold click retention, latest-intent acknowledgement, account/logout isolation, subscription placeholders")

// Delivery belongs to the current login session, not a raw account ID alone.
@MainActor final class Backend {
  var configuration = Data(#"{"selfHostedEnabled":true}"#.utf8)
  var binding: [String: String]?
  var owner: String?
  var fail = false
  var failRemoval = false
  var hold: CheckedContinuation<Void, Never>?
  var entered: CheckedContinuation<Void, Never>?
  var suspendRegister = false
  func call(_ session: PushRegistration.Session, _ kind: String, _ path: String, _ args: [String: String]) async throws -> Data {
    if fail { throw NSError(domain: "offline", code: 1) }
    if path == "pushSubscriptions:configuration" { return configuration }
    if path == "pushSubscriptions:unregister", failRemoval { throw NSError(domain: "offline", code: 2) }
    if path == "pushSubscriptions:register" {
      if suspendRegister {
        await withCheckedContinuation { continuation in
          hold = continuation
          entered?.resume(); entered = nil
        }
      }
      binding = args; owner = session.credential
    } else if owner == session.credential { binding = nil; owner = nil }
    return Data("null".utf8)
  }
}
let backend = Backend()
var ready = false
var failures = 0
let registration = PushRegistration(installation: "fixture-installation", call: backend.call,
  changed: { _, registered in ready = registered }, failure: { failures += 1 })
registration.deviceToken(String(repeating: "ab", count: 32), bundle: "ai.lody.actual-test-app")
registration.identify(user: "alice", credential: "session-a")
registration.refresh(authorized: false)
await registration.drain()
precondition(backend.binding == nil && !ready, "denied permission cannot register an installation")
registration.refresh(authorized: true)
await registration.drain()
precondition(backend.binding?["bundleId"] == "ai.lody.actual-test-app" && ready, "APNs binds the running app, not a hardcoded topic")
precondition(backend.binding?["purpose"] == "notification", "notifications never register ActivityKit tokens")
registration.deviceToken(String(repeating: "cd", count: 32), bundle: "ai.lody.actual-test-app")
registration.refresh(authorized: true)
await registration.drain()
precondition(backend.binding?["token"] == String(repeating: "cd", count: 32), "APNs token rotation replaces the current installation token")
registration.refresh(authorized: false)
precondition(!ready, "permission revocation immediately clears readiness")
await registration.drain()
precondition(backend.binding == nil, "permission revocation retires remote delivery")
registration.refresh(authorized: true)
await registration.drain()

backend.configuration = Data(#"{"selfHostedEnabled":false}"#.utf8)
registration.refresh(authorized: true)
await registration.drain()
precondition(registration.provider == .oneSignal && backend.binding == nil, "switching to OneSignal retires direct APNs delivery")
backend.configuration = Data(#"{"selfHostedEnabled":"true"}"#.utf8)
registration.refresh(authorized: true)
await registration.drain()
precondition(registration.provider == .oneSignal && failures == 1, "malformed capability must not select a provider")
backend.configuration = Data(#"{"selfHostedEnabled":true}"#.utf8)
backend.fail = true
registration.refresh(authorized: true)
await registration.drain()
backend.fail = false
registration.refresh(authorized: true)
await registration.drain()
precondition(ready && backend.owner == "session-a", "network failure is retryable on foreground refresh")

// An already-dispatched old write completes before retirement and the successor.
backend.suspendRegister = true
await withCheckedContinuation { continuation in
  backend.entered = continuation
  registration.refresh(authorized: true)
}
registration.identify(user: nil, credential: nil)
precondition(!ready, "logout immediately invalidates native readiness")
registration.identify(user: "alice", credential: "session-b")
registration.refresh(authorized: true)
backend.suspendRegister = false
backend.hold?.resume(); backend.hold = nil
await registration.drain()
precondition(backend.owner == "session-b" && ready, "late old-session registration and cleanup cannot overwrite a new login for the same user")
registration.identify(user: nil, credential: nil)
await registration.drain()
precondition(backend.binding == nil && !ready, "logout drains remote registration without retaining a deliverable installation")
print("PASS: session-authorized APNs lifecycle, exact capability, topic binding, transitions, failure recovery and stale write fencing")

for recipient: String? in [nil, "", "bob", " alice "] {
  precondition(!PushClickBuffer.shouldDisplay(userId: "alice", recipient: recipient, route: "/work/sessions/a", visibleRoute: ""), "missing or mismatched recipients cannot display for a raw account")
}
precondition(!PushClickBuffer.shouldDisplay(userId: nil, recipient: "alice", route: nil, visibleRoute: ""), "signed-out foreground delivery is suppressed")
precondition(!PushClickBuffer.shouldDisplay(userId: "alice", recipient: "alice", route: "/work/sessions/a", visibleRoute: "/work/sessions/a"), "the visible conversation does not notify twice")
precondition(PushClickBuffer.shouldDisplay(userId: "alice", recipient: "alice", route: "/work/sessions/b", visibleRoute: "/work/sessions/a"), "another conversation still notifies its owner")
print("PASS: verified recipient foreground ownership")

let direct: [AnyHashable: Any] = ["route": "/work/sessions/a", "recipientUserId": "alice"]
let wrapped: [AnyHashable: Any] = ["custom": ["i": "push-a", "a": direct]]
precondition(PushClickBuffer.payload(direct)?.recipient == "alice")
precondition(PushClickBuffer.payload(wrapped)?.route == "/work/sessions/a", "cold OneSignal clicks retain their raw owner before SDK initialization")
precondition(PushClickBuffer.payload(["route": "/work/sessions/a"]) == nil, "ownerless pushes are never attributed to the next login")
clicks.receive(id: "push-a", route: "/work/sessions/a", userId: "alice")
clicks.acknowledge("push-a")
clicks.receive(id: "push-a", route: "/work/sessions/a", userId: "alice")
precondition(clicks.pending == nil, "native and SDK callbacks for one click must not navigate twice")
print("PASS: cold provider payload decoding and duplicate click acknowledgement")

registration.identify(user: "alice", credential: "session-c")
registration.refresh(authorized: true)
await registration.drain()
backend.failRemoval = true
registration.identify(user: nil, credential: nil)
registration.identify(user: "bob", credential: "session-d")
registration.refresh(authorized: true)
await registration.drain()
precondition(backend.owner == "session-d" && ready, "persistent retirement failure must not block a new session from safely replacing the installation")
backend.failRemoval = false
registration.identify(user: nil, credential: nil)
await registration.drain()
precondition(backend.binding == nil)
print("PASS: failed cleanup stays push-scoped and does not fence safe replacement")

// Direct-APNs ActivityKit token sync must wait for confirmed installation registration,
// re-sync on each committed registration epoch, retry failed uploads, and stop on logout/switch.
let activitySync = ActivityTokenSync()
var syncEvents: [ActivityTokenSync.Action] = []
var activityRegistration: PushRegistration!
activityRegistration = PushRegistration(installation: "activity-fixture", call: backend.call, changed: { provider, isRegistered in
  let action = activitySync.transition(
    provider: provider,
    authorized: activityRegistration.authorized,
    registered: isRegistered,
    session: activityRegistration.session,
    registrationEpoch: activityRegistration.registrationEpoch
  )
  if action != .unchanged { syncEvents.append(action) }
}, failure: {})
backend.configuration = Data(#"{"selfHostedEnabled":true}"#.utf8)
activityRegistration.identify(user: "alice", credential: "session-1")
activityRegistration.refresh(authorized: true)
await activityRegistration.drain()
precondition(syncEvents.isEmpty && activitySync.active == nil, "ActivityKit token upload must wait until pushSubscriptions:register commits")
activityRegistration.deviceToken(String(repeating: "ef", count: 32), bundle: "ai.lody.actual-test-app")
activityRegistration.refresh(authorized: true)
await activityRegistration.drain()
let firstTarget = ActivityTokenSync.Target(
  session: PushRegistration.Session(user: "alice", credential: "session-1", installation: "activity-fixture"),
  epoch: 1
)
precondition(syncEvents == [.start(firstTarget)], "first committed registration starts ActivityKit token upload")
activityRegistration.refresh(authorized: true)
await activityRegistration.drain()
let secondTarget = ActivityTokenSync.Target(session: firstTarget.session, epoch: 2)
precondition(syncEvents == [.start(firstTarget), .start(secondTarget)], "re-registration advances epoch so ActivityKit tokens re-upload after server-side resets without tearing down mid-refresh")
activitySync.recordUploadFailure(for: firstTarget)
precondition(
  activitySync.transition(provider: .apns, authorized: true, registered: true, session: firstTarget.session, registrationEpoch: 2) == .unchanged,
  "stale upload failure from an older epoch must not retrigger sync"
)
activitySync.recordUploadFailure(for: secondTarget)
precondition(
  activitySync.transition(provider: .apns, authorized: true, registered: true, session: firstTarget.session, registrationEpoch: 2) == .start(secondTarget),
  "current-epoch upload failure retries on next refresh"
)
activityRegistration.identify(user: nil, credential: nil)
precondition(syncEvents.last == .stop && activitySync.active == nil, "logout immediately fences ActivityKit token upload")
print("PASS: ActivityKit token registration gating, epoch re-sync, failure retry and logout fencing")

// Live Activity reconciliation must not tear down valid same-user activities during transient
// catalog loading or unresolved workspace mode, while still fencing logout, disabled toggles,
// wrong-user activities, and E2EE workspaces immediately.
let aliceWorkActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-1",
  activityId: "lody-conversations:v5:ws-b:alice",
  workspaceId: "ws-b",
  lifecycle: .active,
  workspaceMode: .plaintext
)
let bobActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-2",
  activityId: "lody-conversations:v5:ws-b:bob",
  workspaceId: "ws-b",
  lifecycle: .active,
  workspaceMode: .plaintext
)
let encryptedActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-3",
  activityId: "lody-conversations:v5:ws-e2ee:alice",
  workspaceId: "ws-e2ee",
  lifecycle: .active,
  workspaceMode: .e2ee
)
let loadingPlan = ConversationActivityPolicy.planExisting(
  [aliceWorkActivity, bobActivity, encryptedActivity],
  context: ConversationActivityPolicy.ReconcileContext(
    supported: true,
    preferenceEnabled: true,
    systemAuthorized: true,
    userId: "alice",
    workspaceId: "ws-a",
    workspaceMode: .plaintext,
    loading: true
  )
)
precondition(
  loadingPlan == .deferReconcile(endImmediately: ["native-2", "native-3"]),
  "transient loading preserves same-user plaintext activities across workspace scoping while fencing wrong-user and E2EE activities"
)
let unknownModePlan = ConversationActivityPolicy.planExisting(
  [aliceWorkActivity, encryptedActivity],
  context: ConversationActivityPolicy.ReconcileContext(
    supported: true,
    preferenceEnabled: true,
    systemAuthorized: true,
    userId: "alice",
    workspaceId: "ws-b",
    workspaceMode: .unknown,
    loading: false
  )
)
precondition(
  unknownModePlan == .deferReconcile(endImmediately: ["native-3"]),
  "unresolved workspace mode defers killing same-user non-E2EE activity without starting plaintext work"
)
let e2eeSelectedPlan = ConversationActivityPolicy.planExisting(
  [aliceWorkActivity],
  context: ConversationActivityPolicy.ReconcileContext(
    supported: true,
    preferenceEnabled: true,
    systemAuthorized: true,
    userId: "alice",
    workspaceId: "ws-e2ee",
    workspaceMode: .e2ee,
    loading: false
  )
)
precondition(
  e2eeSelectedPlan == .disabled(endImmediately: ["native-1"]),
  "selecting an E2EE workspace immediately ends existing Live Activities"
)
let duplicateActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-4",
  activityId: "lody-conversations:v5:ws-b:alice",
  workspaceId: "ws-b",
  lifecycle: .stale,
  workspaceMode: .plaintext
)
let endedSummaryActivity = ConversationActivityPolicy.ExistingActivity(
  id: "native-5",
  activityId: "lody-conversations:v5:ws-b:alice",
  workspaceId: "ws-b",
  lifecycle: .ended,
  workspaceMode: .plaintext
)
let steadyPlan = ConversationActivityPolicy.planExisting(
  [endedSummaryActivity, aliceWorkActivity, duplicateActivity, bobActivity],
  context: ConversationActivityPolicy.ReconcileContext(
    supported: true,
    preferenceEnabled: true,
    systemAuthorized: true,
    userId: "alice",
    workspaceId: "ws-b",
    workspaceMode: .plaintext,
    loading: false
  )
)
precondition(
  steadyPlan == .ready(keepId: "native-1", endImmediately: ["native-4", "native-2"], endedSummaryIds: ["native-5"]),
  "steady state keeps the first live activity, separates ended summary cards, and removes duplicates/mismatches"
)

let now = Date(timeIntervalSince1970: 1_700_000_000)
precondition(
  ConversationActivityPolicy.needsStaleRefresh(staleDate: nil, now: now),
  "missing staleDate triggers proactive refresh"
)
precondition(
  ConversationActivityPolicy.needsStaleRefresh(staleDate: now.addingTimeInterval(600), now: now),
  "staleDate within 15 minutes triggers proactive refresh on foreground reconcile"
)
precondition(
  !ConversationActivityPolicy.needsStaleRefresh(staleDate: now.addingTimeInterval(1500), now: now),
  "fresh staleDate avoids redundant ActivityKit updates"
)
precondition(
  ConversationActivityPolicy.endStrategy(activeCount: 1, hasItems: true, hasActiveActivity: true) == .none,
  "running work keeps the Live Activity active"
)
precondition(
  ConversationActivityPolicy.endStrategy(activeCount: 0, hasItems: true, hasActiveActivity: true) == .keepCompletedSummary,
  "completing active work with unread items preserves the Lock Screen summary instead of immediate dismissal"
)
precondition(
  ConversationActivityPolicy.endStrategy(activeCount: 0, hasItems: true, hasActiveActivity: false) == .preserveEndedSummary,
  "subsequent catalog ticks keep an already-ended unread Lock Screen summary until items are read"
)
precondition(
  ConversationActivityPolicy.endStrategy(activeCount: 0, hasItems: false, hasActiveActivity: true) == .dismissImmediately,
  "clearing all unread items immediately dismisses the Live Activity"
)
print("PASS: Live Activity loading/mode preservation, E2EE fencing, proactive stale refresh, and completion summary policy")

// Semantic diffing, sticky same-tier ordering, host/push race protection, and coalescing.
let baseCounts = ConversationActivityPolicy.StatusCountsSnapshot(permission: 0, question: 0, running: 2, unread: 1)
let runningA = ConversationActivityPolicy.ItemSnapshot(
  id: "s-a", status: "running", agentLogoKind: "claude", agentLogoText: "CL", title: "Refactor auth", updatedAt: 1_700_000_000_000
)
let runningB = ConversationActivityPolicy.ItemSnapshot(
  id: "s-b", status: "running", agentLogoKind: "antigravity", agentLogoText: "AN", title: "Fix battery", updatedAt: 1_699_999_990_000
)
let unreadC = ConversationActivityPolicy.ItemSnapshot(
  id: "s-c", status: "unread", agentLogoKind: "codex", agentLogoText: "CX", title: "Release notes", updatedAt: 1_699_999_000_000
)
let existingRunning = ConversationActivityPolicy.ContentSnapshot(
  totalCount: 3, statusCounts: baseCounts, items: [runningA, runningB, unreadC], updatedAt: 1_700_000_000_000
)

// 1. Streaming timestamp churn and CLI-vs-host wire formatting differences must not trigger updates.
let streamingChurnNext = ConversationActivityPolicy.ContentSnapshot(
  totalCount: 3,
  statusCounts: baseCounts,
  items: [
    ConversationActivityPolicy.ItemSnapshot(
      id: "s-a", status: "running", agentLogoKind: "claude-code", agentLogoText: "CC", title: "Refactor auth", updatedAt: 1_700_000_045_123
    ),
    ConversationActivityPolicy.ItemSnapshot(
      id: "s-b", status: "running", agentLogoKind: "antigravity-acp", agentLogoText: "AG", title: "Fix battery", updatedAt: 1_700_000_046_987
    ),
    unreadC,
  ],
  updatedAt: 1_700_000_046_987
)
precondition(
  ConversationActivityPolicy.classifyChange(existing: existingRunning, next: streamingChurnNext) == .none,
  "timestamp churn, logo alias, and known-brand abbreviation differences must not register as a visual change"
)
let freshStale = now.addingTimeInterval(6000)
precondition(
  ConversationActivityPolicy.decideUpdate(
    existing: existingRunning,
    next: streamingChurnNext,
    existingLifecycle: .active,
    staleDate: freshStale,
    now: now,
    lastUpdateAt: now.addingTimeInterval(-3),
    inBackground: false,
    flushingForBackground: false
  ) == .skip,
  "steady-state streaming chunk updates must skip ActivityKit writes"
)

// 2. CLI remote push using generic "agent" icon for non-enumerated brands must not cause host/push ping-pong.
let cliPushExisting = ConversationActivityPolicy.ContentSnapshot(
  totalCount: 3,
  statusCounts: baseCounts,
  items: [
    ConversationActivityPolicy.ItemSnapshot(
      id: "s-a", status: "running", agentLogoKind: "claude", agentLogoText: "CC", title: "Refactor auth", updatedAt: 1_700_000_000_000
    ),
    ConversationActivityPolicy.ItemSnapshot(
      id: "s-b", status: "running", agentLogoKind: "agent", agentLogoText: "AG", title: "Fix battery", updatedAt: 1_699_999_990_000
    ),
    unreadC,
  ],
  updatedAt: 1_700_000_000_000
)
precondition(
  ConversationActivityPolicy.classifyChange(existing: cliPushExisting, next: existingRunning) == .none,
  "host must not fight a CLI remote push solely over generic 'agent' logo fallback"
)

// 3. Sticky same-tier ordering prevents [A, B] <-> [B, A] oscillation across parallel streaming agents.
let alternatingOrder = ConversationActivityPolicy.stabilizeOrder(
  candidates: [
    .init(id: "s-b", status: "running", priority: 2, activityAt: 1_700_000_050_000),
    .init(id: "s-a", status: "running", priority: 2, activityAt: 1_700_000_040_000),
    .init(id: "s-d", status: "running", priority: 2, activityAt: 1_700_000_060_000),
    .init(id: "s-c", status: "unread", priority: 3, activityAt: 1_699_999_000_000),
  ],
  existingItems: [runningA, runningB, unreadC],
  limit: 4
)
precondition(
  alternatingOrder.map(\.id) == ["s-a", "s-b", "s-d", "s-c"],
  "already-displayed running sessions keep their slot order while new running sessions append behind them"
)

// Higher-priority permission request still jumps to the top immediately.
let permissionJump = ConversationActivityPolicy.stabilizeOrder(
  candidates: [
    .init(id: "s-a", status: "running", priority: 2, activityAt: 1_700_000_050_000),
    .init(id: "s-b", status: "permission", priority: 1, activityAt: 1_700_000_040_000),
  ],
  existingItems: [runningA, runningB],
  limit: 4
)
precondition(
  permissionJump.map(\.id) == ["s-b", "s-a"],
  "higher-priority permission transition must jump above running sessions"
)

// 4. Remote-push & AppIntent permission metadata preservation across host reconciles.
let existingPermItem = ConversationActivityPolicy.ItemSnapshot(
  id: "s-b", status: "permission", agentLogoKind: "antigravity", agentLogoText: "AN", title: "Fix battery",
  permissionRequestId: "req-42", permissionCommand: "git push", permissionResponseState: "sending"
)
let hostRawPermItem = ConversationActivityPolicy.ItemSnapshot(
  id: "s-b", status: "permission", agentLogoKind: "antigravity", agentLogoText: "AN", title: "Fix battery"
)
let mergedPerm = ConversationActivityPolicy.preservingPermissionMetadata(
  into: [hostRawPermItem, runningA],
  from: [existingPermItem, runningA]
)
precondition(
  mergedPerm[0].permissionRequestId == "req-42"
    && mergedPerm[0].permissionCommand == "git push"
    && mergedPerm[0].permissionResponseState == "sending",
  "host reconcile must preserve remote-push and AppIntent permission metadata while still waiting for permission"
)
let resolvedRunning = ConversationActivityPolicy.preservingPermissionMetadata(
  into: [runningB, runningA],
  from: [existingPermItem, runningA]
)
precondition(
  resolvedRunning[0].permissionRequestId == nil && resolvedRunning[0].permissionResponseState == nil,
  "permission metadata clears once the session leaves permission status"
)

// 5. Urgent transitions update immediately; non-urgent title/unread updates coalesce and flush on background.
let titleRefined = ConversationActivityPolicy.ContentSnapshot(
  totalCount: 3,
  statusCounts: baseCounts,
  items: [
    ConversationActivityPolicy.ItemSnapshot(
      id: "s-a", status: "running", agentLogoKind: "claude", agentLogoText: "CL", title: "Refactor OAuth flow", updatedAt: 1_700_000_005_000
    ),
    runningB,
    unreadC,
  ],
  updatedAt: 1_700_000_005_000
)
let titleDecision = ConversationActivityPolicy.decideUpdate(
  existing: existingRunning,
  next: titleRefined,
  existingLifecycle: .active,
  staleDate: freshStale,
  now: now,
  lastUpdateAt: now.addingTimeInterval(-3),
  inBackground: false,
  flushingForBackground: false
)
precondition(
  titleDecision == .deferUpdate(after: 12),
  "non-urgent title change inside foreground coalesce window defers instead of thrashing ActivityKit"
)
precondition(
  ConversationActivityPolicy.decideUpdate(
    existing: existingRunning,
    next: titleRefined,
    existingLifecycle: .active,
    staleDate: freshStale,
    now: now,
    lastUpdateAt: now.addingTimeInterval(-3),
    inBackground: true,
    flushingForBackground: true
  ) == .updateNow,
  "entering background flushes pending coalesced Live Activity state once"
)
precondition(
  ConversationActivityPolicy.decideUpdate(
    existing: existingRunning,
    next: titleRefined,
    existingLifecycle: .active,
    staleDate: freshStale,
    now: now,
    lastUpdateAt: now.addingTimeInterval(-60),
    inBackground: true,
    flushingForBackground: false
  ) == .skip,
  "low-priority updates do not fire from host while already backgrounded"
)

let permissionTransition = ConversationActivityPolicy.ContentSnapshot(
  totalCount: 3,
  statusCounts: .init(permission: 1, question: 0, running: 1, unread: 1),
  items: [existingPermItem, runningA, unreadC],
  updatedAt: 1_700_000_005_000
)
precondition(
  ConversationActivityPolicy.decideUpdate(
    existing: existingRunning,
    next: permissionTransition,
    existingLifecycle: .active,
    staleDate: freshStale,
    now: now,
    lastUpdateAt: now.addingTimeInterval(-1),
    inBackground: false,
    flushingForBackground: false
  ) == .updateNow,
  "permission transition bypasses foreground coalescing and updates immediately"
)

// 6. Stale-catalog / remote-push race fence.
let nowMs = 1_700_000_100_000.0
precondition(
  ConversationActivityPolicy.isCatalogStaleRelativeToExisting(
    existingUpdatedAtMs: nowMs - 1_000,
    catalogSyncedAtMs: nowMs - 60_000,
    connected: true,
    nowMs: nowMs,
    waitingForPostResumeCatalogSync: false
  ),
  "newer remote push must not be overwritten by an older local catalog snapshot"
)
precondition(
  !ConversationActivityPolicy.isCatalogStaleRelativeToExisting(
    existingUpdatedAtMs: nowMs - 60_000,
    catalogSyncedAtMs: nowMs - 1_000,
    connected: true,
    nowMs: nowMs,
    waitingForPostResumeCatalogSync: false
  ),
  "freshly synced catalog reconciles normally"
)
precondition(
  ConversationActivityPolicy.isCatalogStaleRelativeToExisting(
    existingUpdatedAtMs: nowMs - 10_000,
    catalogSyncedAtMs: nowMs - 1_000,
    connected: false,
    nowMs: nowMs,
    waitingForPostResumeCatalogSync: false
  ),
  "offline local cache must not overwrite an active Live Activity"
)
precondition(
  !ConversationActivityPolicy.isCatalogStaleRelativeToExisting(
    existingUpdatedAtMs: nowMs + 120_000,
    catalogSyncedAtMs: nowMs - 1_000,
    connected: true,
    nowMs: nowMs,
    waitingForPostResumeCatalogSync: false
  ),
  "far-future device/server clock skew outside the 30s window must not permanently freeze host reconciliation"
)
print("PASS: Live Activity semantic diff, sticky parallel ordering, permission preservation, coalescing, and push-race fence")
