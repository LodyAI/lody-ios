import XCTest
@testable import LodyCore

final class AppRoutingTests: XCTestCase {
  func testSessionLinksDecodeSegmentsWithoutAllowingPathInjection() {
    XCTAssertEqual(AppLink.parse("lody://team/sessions/session%201"), .session(workspace: "team", session: "session 1"))
    for path in ["lody://team/sessions/a%2Fb", "lody://team/sessions/%2e%2e", "https://team/sessions/a", "lody://team/sessions/a/extra"] {
      XCTAssertNil(AppLink.parse(path), path)
    }
  }

  func testWebConversationURLsParseStrictlyAndRejectNonConversationRoutes() {
    XCTAssertEqual(
      AppLink.parse("https://lody.ai/my-team/sessions/sess_123"),
      .session(workspace: "my-team", session: "sess_123")
    )
    XCTAssertEqual(
      AppLink.parse("https://lody.ai/my-team/sessions/sess_123/"),
      .session(workspace: "my-team", session: "sess_123")
    )
    XCTAssertEqual(
      AppLink.parse("https://lody.ai/my-team/sessions/root_1?tab=session:child_2&utm_source=slack#msg"),
      .session(workspace: "my-team", session: "child_2")
    )
    XCTAssertEqual(
      AppLink.parse("https://lody.ai/my-team/sessions/root_1?tab=draft:abc"),
      .session(workspace: "my-team", session: "root_1")
    )
    XCTAssertEqual(
      AppLink.parse("https://LODY.AI/my-team/sessions/sess-1?pr=42"),
      .session(workspace: "my-team", session: "sess-1")
    )
    for rejected in [
      "http://lody.ai/my-team/sessions/sess_123",
      "https://www.lody.ai/my-team/sessions/sess_123",
      "https://lody.ai:443/my-team/sessions/sess_123",
      "https://user:pass@lody.ai/my-team/sessions/sess_123",
      "https://lody.ai/",
      "https://lody.ai/docs/sessions/sess_123",
      "https://lody.ai/zh/sessions/sess_123",
      "https://lody.ai/recovery/sessions/sess_123",
      "https://lody.ai/invite/abc",
      "https://lody.ai/my-team/today",
      "https://lody.ai/my-team/sessions/",
      "https://lody.ai/sessions/sess_123",
      "https://lody.ai/my-team/sessions/sess_123/extra",
      "https://lody.ai/my-team/sessions/a%2Fb",
      "https://lody.ai/my-team/sessions/..",
    ] {
      XCTAssertNil(AppLink.parse(rejected), rejected)
    }
  }

  func testCanonicalLodySessionLinksMatchDeepLinkSpec() {
    XCTAssertEqual(
      AppLink.parse("lody://session/s_1?workspace=ws_1"),
      .session(workspace: "ws_1", session: "s_1")
    )
    XCTAssertEqual(
      AppLink.parse("lody://session/s_1?workspace=ws_1&tab=s_2"),
      .session(workspace: "ws_1", session: "s_2")
    )
    XCTAssertEqual(
      AppLink.parse("lody://session/s_1"),
      .session(workspace: nil, session: "s_1")
    )
    for bad in [
      "lody://session/s_1?workspace=ws_1&workspace=ws_2",
      "lody://session/s_1?workspace=ws_1&unknown=1",
      "lody://session/s_1#frag",
      "lody://session/a%20b?workspace=ws_1",
      "lody://session/",
    ] {
      XCTAssertNil(AppLink.parse(bad), bad)
    }
  }

  func testNotificationRoutesEncryptedWorkspacesByUnlockStateAndMatchesCaseInsensitiveSlugs() {
    let baseState = NotificationNavigation.Context(
      ready: true,
      userId: "alice",
      workspaces: [("w-plain", "Team-One"), ("w-e2ee", "Secret")],
      selectedId: "w-plain",
      loading: false,
      connected: true,
      sessionIds: ["s-1"],
      e2eeWorkspaceIds: ["w-e2ee"]
    )
    XCTAssertEqual(
      NotificationNavigation.resolve(workspace: "team-one", session: "s-1", recipient: nil, context: baseState),
      .session("s-1")
    )
    XCTAssertEqual(
      NotificationNavigation.resolve(workspace: nil, session: "s-1", recipient: nil, context: baseState),
      .session("s-1")
    )
    XCTAssertEqual(
      NotificationNavigation.resolve(workspace: "secret", session: "s-9", recipient: nil, context: baseState),
      .workspace("w-e2ee")
    )

    let lockedSelected = NotificationNavigation.Context(
      ready: true,
      userId: "alice",
      workspaces: [("w-plain", "Team-One"), ("w-e2ee", "Secret")],
      selectedId: "w-e2ee",
      loading: false,
      connected: true,
      sessionIds: [],
      e2eeWorkspaceIds: ["w-e2ee"],
      unlockedE2EEWorkspaceIds: []
    )
    XCTAssertEqual(
      NotificationNavigation.resolve(workspace: "secret", session: "s-9", recipient: "alice", context: lockedSelected),
      .unlockWorkspace("w-e2ee")
    )

    var cold = lockedSelected
    cold.pendingE2EEWorkspaceIds = ["w-e2ee"]
    cold.sessionIds = ["s-9"]
    XCTAssertEqual(NotificationNavigation.resolve(workspace: "secret", session: "s-9", recipient: "alice", context: cold), .wait)
    cold.pendingE2EEWorkspaceIds = []
    cold.unlockedE2EEWorkspaceIds = ["w-e2ee"]
    XCTAssertEqual(NotificationNavigation.resolve(workspace: "secret", session: "s-9", recipient: "alice", context: cold), .session("s-9"))

    let unlockedSelected = NotificationNavigation.Context(
      ready: true,
      userId: "alice",
      workspaces: [("w-plain", "Team-One"), ("w-e2ee", "Secret")],
      selectedId: "w-e2ee",
      loading: false,
      connected: true,
      sessionIds: ["s-9"],
      e2eeWorkspaceIds: ["w-e2ee"],
      unlockedE2EEWorkspaceIds: ["w-e2ee"]
    )
    XCTAssertEqual(
      NotificationNavigation.resolve(workspace: "secret", session: "s-9", recipient: "alice", context: unlockedSelected),
      .session("s-9")
    )

    let unlockedLoading = NotificationNavigation.Context(
      ready: true,
      userId: "alice",
      workspaces: [("w-plain", "Team-One"), ("w-e2ee", "Secret")],
      selectedId: "w-e2ee",
      loading: true,
      connected: true,
      sessionIds: [],
      e2eeWorkspaceIds: ["w-e2ee"],
      unlockedE2EEWorkspaceIds: ["w-e2ee"]
    )
    XCTAssertEqual(
      NotificationNavigation.resolve(workspace: "secret", session: "s-9", recipient: "alice", context: unlockedLoading),
      .wait
    )
  }

  func testDesktopMemberOfferV2SuppliesJoinTokenAndRedactsInvitation() throws {
    // Public v2 fields from e2ee-members.ts, without the signature or genesis record.
    let token = String(repeating: "ab", count: 32)
    let genesis = String(repeating: "12", count: 32)
    let endorser = String(repeating: "34", count: 32)
    let secret = "AAECAwQFBgcICQoLDA0ODw"
    let offer = """
      {"version":2,"workspaceId":"ws_test","genesisHash":"\(genesis)","endorser":"\(endorser)",\
      "token":"\(token)","mode":"link","expiresAt":1893456000000,"checkpointPosition":0,"checkpointHash":"\(genesis)"}
      """
    let encoded = AppLink.encodeURIComponent(offer)
    let desktop = "lody://invite/open?memberOffer=\(encoded)"
    for url in [
      "\(desktop)#s=\(secret)",
      "\(desktop)&inviteId=\(token)&workspace=ws_test#s=\(secret)",
      "https://lody.ai/join/\(token)#e2ee=\(encoded)&s=\(secret)",
    ] {
      let link = try XCTUnwrap(AppLink.parse(url))
      XCTAssertEqual(link, .e2eeInvite(workspace: "ws_test", inviteId: token, offerJson: offer, secret: secret))
      XCTAssertEqual(AppLink.parseInviteInput(url), link)
      for text in [String(describing: link), String(reflecting: link), AppLink.redactURL(url)] {
        XCTAssertFalse(text.contains(token))
        XCTAssertFalse(text.contains(genesis))
        XCTAssertFalse(text.contains(secret))
      }
    }
  }

  func testInviteRejectsMissingUnsafeAndConflictingIdentifiers() {
    let desktop = "lody://invite/open?"
    let token = String(repeating: "ab", count: 32)
    let offer = AppLink.encodeURIComponent(#"{"version":2,"token":"\#(token)","workspaceId":"ws_test"}"#)
    for query in [
      "inviteId=other&memberOffer=\(offer)", "workspace=other&memberOffer=\(offer)",
      "token=a&inviteId=b", "token=a&token=b", "token=a%2Fb&memberOffer=\(offer)",
      "memberOffer=\(offer)#e2ee=other", "memberOffer=\(offer)#s=one&s=two",
    ] {
      XCTAssertNil(AppLink.parse(desktop + query))
      XCTAssertNil(AppLink.parseInviteInput(desktop + query + "#s=private"))
    }
    XCTAssertNil(AppLink.parse("https://lody.ai/join/other#e2ee=\(offer)"))
    for invalid in [
      "{}", "not-json", #"{"token":42}"#, #"{"token":""}"#, #"{"token":"a/b"}"#,
      #"{"version":2,"token":"too-short"}"#,
      #"{"token":"\#(token)","invitationId":"other"}"#,
      #"{"token":"\#(token)","workspaceId":"a/b"}"#,
    ] {
      XCTAssertNil(AppLink.parse(desktop + "memberOffer=" + AppLink.encodeURIComponent(invalid)))
    }
  }

  func testLegacyInviteIdentifiersAndBase64URL() {
    XCTAssertEqual(AppLink.parseInviteInput("invite-token"),
                   .e2eeInvite(workspace: nil, inviteId: "invite-token", offerJson: nil, secret: nil))
    for key in ["invitationId", "inviteId", "requestId"] {
      let json = #"{"\#(key)":"legacy_1"}"#
      let encoded = Data(json.utf8).base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
      XCTAssertEqual(AppLink.parse("lody://invite/open#e2ee=\(encoded)"),
                     .e2eeInvite(workspace: nil, inviteId: "legacy_1", offerJson: encoded, secret: nil))
    }
    for key in ["inviteId", "token", "id"] {
      XCTAssertEqual(AppLink.parse("lody://invite/open?\(key)=legacy_1"),
                     .e2eeInvite(workspace: nil, inviteId: "legacy_1", offerJson: nil, secret: nil))
    }
  }

  func testE2EEInviteAndPairingLinksParseAndNeverLeakSecretsInDescriptions() {
    let secret = "top-secret-share-key-999"
    let offer = #"{"workspaceId":"ws_e2ee","invitationId":"inv_42"}"#
    let encodedOffer = AppLink.encodeURIComponent(offer)

    let desktopURL = "lody://invite/open?memberOffer=\(encodedOffer)#s=\(secret)"
    let desktopLink = AppLink.parse(desktopURL)
    XCTAssertEqual(
      desktopLink,
      .e2eeInvite(workspace: "ws_e2ee", inviteId: "inv_42", offerJson: offer, secret: secret)
    )
    XCTAssertFalse(String(describing: desktopLink!).contains(secret))
    XCTAssertFalse(String(reflecting: desktopLink!).contains(secret))
    XCTAssertFalse(String(describing: desktopLink!).contains(offer))
    XCTAssertFalse(AppLink.stripFragment(desktopURL).contains(secret))
    XCTAssertFalse(AppLink.redactURL(desktopURL).contains(secret))

    let webURL = "https://lody.ai/join/tok_abc123?workspace=ws_e2ee#e2ee=\(encodedOffer)&s=\(secret)"
    let webLink = AppLink.parse(webURL)
    XCTAssertEqual(
      webLink,
      .e2eeInvite(workspace: "ws_e2ee", inviteId: "tok_abc123", offerJson: offer, secret: secret)
    )
    XCTAssertFalse(String(describing: webLink!).contains(secret))
    XCTAssertFalse(String(reflecting: webLink!).contains(secret))
    XCTAssertFalse(AppLink.stripFragment(webURL).contains(secret))
    XCTAssertFalse(AppLink.stripFragment(webURL).contains("e2ee="))

    let pairingCode = "0123-4567-89AB-CDEF-GHJK-MNPR-STVW"
    let pairingURL = "lody://pair/\(pairingCode)"
    let pairingLink = AppLink.parse(pairingURL)
    XCTAssertEqual(pairingLink, .e2eePairing(code: pairingCode))
    XCTAssertFalse(String(describing: pairingLink!).contains(pairingCode))
    XCTAssertFalse(String(reflecting: pairingLink!).contains(pairingCode))
    XCTAssertEqual(AppLink.redactURL(pairingURL), "lody://pair/<redacted>")

    XCTAssertEqual(AppLink.parse("lody://pair#s=\(pairingCode)"), .e2eePairing(code: pairingCode))

    for bad in [
      "lody://invite/open",
      "lody://invite/open#s=\(secret)",
      "https://lody.ai/join/",
      "https://lody.ai/join/a%2Fb#s=\(secret)",
      "http://lody.ai/join/tok_abc123#s=\(secret)",
      "lody://pair/",
      "lody://pair/short",
      "lody://pair/bad/extra",
    ] {
      XCTAssertNil(AppLink.parse(bad), bad)
    }
  }

  func testShareWakeRequiresAnInboxIdentifier() {
    XCTAssertEqual(AppLink.parse("lody://share/90A118A4-1FBC-4459-9D23-D32ED9BD8FCA"), .share)
    XCTAssertNil(AppLink.parse("lody://share/arbitrary"))
  }

  func testTodayLinksValidateCanonicalUserIdRealDatesWorkspaceAndFocus() {
    XCTAssertEqual(
      AppLink.parse("lody://today/local%3Aalice/2026-11-29?workspace=ws-1"),
      .today(workspace: "ws-1", userId: "local:alice", date: "2026-11-29", focus: nil)
    )
    XCTAssertEqual(
      AppLink.parse("lody://today/user_1/2026-02-28?workspace=team"),
      .today(workspace: "team", userId: "user_1", date: "2026-02-28", focus: nil)
    )
    XCTAssertEqual(
      AppLink.parse("lody://today/user_1/2026-12-17?workspace=ws_1&focus=3%407"),
      .today(workspace: "ws_1", userId: "user_1", date: "2026-12-17", focus: "3@7")
    )
    XCTAssertEqual(
      AppLink.parse("lody://today/user_1/2026-12-17?workspace=ws_1&focus=day"),
      .today(workspace: "ws_1", userId: "user_1", date: "2026-12-17", focus: "day")
    )
    XCTAssertEqual(
      AppLink.parse("https://lody.ai/team/today?member=u1&date=2026-12-17&workspace=ws_1&focus=3%407"),
      .today(workspace: "ws_1", userId: "u1", date: "2026-12-17", focus: "3@7")
    )
    XCTAssertEqual(
      AppLink.parse("https://app.lody.ai/team/today/?member=local%3Aalice&date=2026-12-17&workspace=ws_1"),
      .today(workspace: "ws_1", userId: "local:alice", date: "2026-12-17", focus: nil)
    )
    for bad in [
      "lody://today/local%3aalice/2026-11-29?workspace=ws-1",
      "lody://today/alice/2026-02-30?workspace=ws-1",
      "lody://today/alice/2026-11-29",
      "lody://today/alice/2026-11-29?workspace=",
      "lody://today/a%2Fb/2026-11-29?workspace=ws-1",
      "lody://today/user_1/2026-12-17?workspace=ws_1&focus=not-a-tree-id",
      "lody://today/user_1/2026-12-17?workspace=ws_1&focus=3@7",
      "lody://today/user_1/2026-12-17?workspace=ws_1&extra=1",
      "lody://today/user_1/2026-12-17?workspace=ws_1&workspace=ws_2",
      "lody://today/user_1/2026-12-17?workspace=ws_1#frag",
      "https://evil.example/team/today?member=u1&date=2026-12-17&workspace=ws_1",
      "https://user:pass@lody.ai/team/today?member=u1&date=2026-12-17&workspace=ws_1",
      "https://lody.ai/team/today?member=u1&date=2026-12-17&workspace=ws_1#frag",
      "https://lody.ai/team/today?member=u1&date=2026-12-17&workspace=ws_1&extra=1",
      "https://lody.ai/team/today?member=u1&member=u2&date=2026-12-17&workspace=ws_1",
      "https://lody.ai/team/today?member=u1&date=2026-12-17&workspace=ws_1&focus=bad",
      "https://lody.ai/team/today?date=2026-12-17&workspace=ws_1",
      "https://lody.ai//today?member=u1&date=2026-12-17&workspace=ws_1",
    ] {
      XCTAssertNil(AppLink.parse(bad), bad)
    }
  }

  func testNotificationCannotCrossAccountsOrInventSessions() {
    var state = NotificationNavigation.Context(ready: true, userId: "alice", workspaces: [("w", "team")],
      selectedId: "w", loading: false, connected: true, sessionIds: ["s"])
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: "bob", context: state), .discard(.wrongAccount))
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: "alice", context: state), .session("s"))
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/missing", recipient: "alice", context: state), .discard(.sessionMissing))
    state.connected = false
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/missing", recipient: "alice", context: state), .wait)
  }

  func testNotificationSwitchesWorkspaceBeforeResolvingItsCatalog() {
    let state = NotificationNavigation.Context(ready: true, userId: "alice", workspaces: [("w", "team")],
      selectedId: "other", loading: false, connected: true, sessionIds: ["s"])
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: "alice", context: state), .workspace("w"))
  }
  func testColdStartLinkWaitsForRestorationWithoutAnAccountFence() {
    var state = NotificationNavigation.Context(ready: false, userId: "", workspaces: [],
      selectedId: "", loading: true, connected: false, sessionIds: [])
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: nil, context: state), .wait)
    state = .init(ready: true, userId: "alice", workspaces: [("w", "team")],
      selectedId: "w", loading: false, connected: true, sessionIds: ["s"])
    XCTAssertEqual(NotificationNavigation.resolve(route: "/team/sessions/s", recipient: nil, context: state), .session("s"))
  }

  func testShareInboxDiscardsOtherAccountsAndRemovedWorkspaces() {
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: false,
      entryUser: "bob", entryWorkspace: "w"), .discard)
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: false,
      entryUser: "alice", entryWorkspace: "removed"), .discard)
  }

  func testShareInboxSwitchesBeforeWaitingForTheTargetCatalog() {
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "other", loading: true,
      entryUser: "alice", entryWorkspace: "w"), .workspace("w"))
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: true,
      entryUser: "alice", entryWorkspace: "w"), .wait)
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: false,
      entryUser: "alice", entryWorkspace: "w"), .deliver)
  }

  func testShareInboxRoutingEnforcesWorkspaceAdmissionAndDeliveryKind() {
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: true,
      entryUser: "alice", entryWorkspace: "w", workspaceAdmission: .encrypted, delivery: .directOutbox), .discardUnsupported)
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: true,
      entryUser: "alice", entryWorkspace: "w", workspaceAdmission: .unknown, delivery: .directOutbox), .skip)
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: true,
      entryUser: "alice", entryWorkspace: "w", workspaceAdmission: .plaintext, delivery: .directOutbox), .deliver)
    XCTAssertEqual(ShareInboxRouting.resolve(user: "alice", workspaces: ["w"], selected: "w", loading: true,
      entryUser: "alice", entryWorkspace: "w", workspaceAdmission: .plaintext, delivery: .editForm), .wait)
  }

}
