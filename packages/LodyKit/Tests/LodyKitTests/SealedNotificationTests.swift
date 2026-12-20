import Foundation
import XCTest

@testable import LodyKit

/// Protected assumption: a push for an encrypted workspace shows decrypted text only when the
/// installed subkey opens the frame for exactly this recipient and event; every other case
/// leaves the relay's generic fallback and never exposes plaintext. Vectors come from the
/// public e2ee-core reference implementation (formats spec §12.1).
final class SealedNotificationTests: XCTestCase {
  private let genesis = "1111111111111111111111111111111111111111111111111111111111111111"
  private let recipient = "user-recipient-1"
  private let eventId = "turn-event-1"
  private struct Vector { let epoch: UInt32; let key: String; let frame: String; let title: String; let body: String }
  private let ascii = Vector(epoch: 16909060, key: "6e87988b0898f6cf06c70d4f43bcece1849ca291a544c91557cb978b9fa4c567", frame: "01010203040000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f000102030405060708090a0b0c0d0e0f10111213141516178a2d2c91628d53127ef3410e4d38aa05384f1ce62fef7f27352e4081728d4e998995b67c5d541e716969292a39066f6e5336cb8f2c68191cf365098ef5ebb032911e34d84e2899be5e946054c6abd10fc5b807f8739bddd5b85385b234e7e721c7ae224b181644f8a37d4fa8e6b80dbdb87120c148412ed562ffa2b4b2508c6cbe534a8d2a61d52e490ffa6b04bab24756ea47c758c5c371313e343e8a88fc0bafa6c6ba27c4", title: "Fix login bug", body: "Turn finished")
  private let unicode = Vector(epoch: 3, key: "0d3d37b57b3b75f9eb473158f9c806ae4e8ed19834ce72fd62f3cd86cff023e1", frame: "01000000030000000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f6465666768696a6b6c6d6e6f707172737475767778797a7b7670149690f01a9b6f156c7b5de67818298b8ee3ffef77cd23a10713f5642e00c6a277e1489bddd1ee2a92d769c2c8dc9f51a0602d6d569d2805878f64b9422e8f32b632e15e78045df74a33a63032d0d16765a1919fecc7c08894136ff80c9f59d231c299d28193381707697397c29b40467499dab62d94b97830c4e00028701525bbf1eb1e835f5f6235ee844a35b7b39c0b0c4ed159c20b2a4c4c1560ae5da2b6a29721a65d8bd790ded9630e7e9c6da61ab88b66b15de6d05f9e683e5dc835c326", title: "修复登录问题 ✅", body: "回复已完成：请查看结果")

  private func open(_ v: Vector, recipient: String? = nil, event: String? = nil, flip: Bool = false) -> SealedNotification.Content? {
    var frame = SealedNotification.hexBytes(v.frame)!
    if flip { frame[80] ^= 1 }
    return SealedNotification.open(
      key: Data(SealedNotification.hexBytes(v.key)!), genesisHex: genesis, frame: Data(frame),
      recipientUserId: recipient ?? self.recipient, eventId: event ?? eventId)
  }

  func testHChaCha20MatchesRfcDraftVector() {
    let key = (0..<32).map { UInt8($0) }
    let nonce = SealedNotification.hexBytes("000000090000004a0000000031415927")!
    let out = SealedNotification.hChaCha20(key: key, nonce16: nonce).map { String(format: "%02x", $0) }.joined()
    XCTAssertEqual(out, "82413b4227b27bfed30e42508a877d73a0f9e4d58a74a853c12ec41326d3ecdc")
  }

  func testOpensReferenceFramesIncludingUnicode() {
    XCTAssertEqual(open(ascii), .init(title: ascii.title, body: ascii.body))
    XCTAssertEqual(open(unicode), .init(title: unicode.title, body: unicode.body))
  }

  func testRefusesWrongRecipientEventOrTamperedFrame() {
    XCTAssertNil(open(ascii, recipient: "someone-else"))
    XCTAssertNil(open(ascii, event: "other-event"))
    XCTAssertNil(open(ascii, flip: true))
  }

  func testBase64URLFrameDecodesToTheSameBytes() {
    let raw = Data(SealedNotification.hexBytes(ascii.frame)!)
    let encoded = raw.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    XCTAssertEqual(SealedPush.base64URLDecode(encoded), raw)
  }

  func testLockScreenSettingOffKeepsGenericText() {
    let info: [AnyHashable: Any] = ["lodySealed": "AAEC", "recipientUserId": recipient, "eventId": eventId]
    XCTAssertNil(SealedPush.resolve(userInfo: info, showContent: false))
  }

  func testDirectAPNsAndOneSignalCustomAPayloadsOpenWhenKeyMatches() throws {
    let raw = Data(SealedNotification.hexBytes(ascii.frame)!)
    let b64 = raw.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    let key = Data(SealedNotification.hexBytes(ascii.key)!)

    let expectedEpoch = ascii.epoch
    let expectedGenesis = genesis
    let candidates: (UInt32) -> [(genesisHex: String, key: Data)] = { epoch in
      epoch == expectedEpoch ? [(expectedGenesis, key)] : []
    }

    let directInfo: [AnyHashable: Any] = [
      "lodySealed": b64,
      "recipientUserId": recipient,
      "eventId": eventId,
    ]
    XCTAssertEqual(SealedPush.payload(from: directInfo)?["lodySealed"] as? String, b64)
    XCTAssertEqual(
      SealedPush.resolve(userInfo: directInfo, showContent: true, candidatesForEpoch: candidates),
      .init(title: ascii.title, body: ascii.body)
    )

    let oneSignalInfo: [AnyHashable: Any] = [
      "aps": ["alert": ["title": "New message", "body": "Open Lody"]],
      "custom": [
        "i": "onesignal-msg-1",
        "a": [
          "lodySealed": b64,
          "recipientUserId": recipient,
          "eventId": eventId,
          "route": "/w/ws-1/s/sess-1",
        ],
      ],
    ]
    XCTAssertEqual(SealedPush.payload(from: oneSignalInfo)?["lodySealed"] as? String, b64)
    XCTAssertEqual(
      SealedPush.resolve(userInfo: oneSignalInfo, showContent: true, candidatesForEpoch: candidates),
      .init(title: ascii.title, body: ascii.body)
    )
    XCTAssertNil(SealedPush.resolve(userInfo: oneSignalInfo, showContent: false, candidatesForEpoch: candidates))
  }

  func testWorkspaceIdExtractionAndFailClosedFallback() throws {
    let encryptedIds: Set<String> = ["ws-secret"]
    let secretSlugHash = try XCTUnwrap(SealedNotificationWorkspaces.slugHash("my-secret-org"))
    XCTAssertEqual(secretSlugHash.count, 64)
    XCTAssertEqual(SealedNotificationWorkspaces.slugHash("  MY-SECRET-ORG "), secretSlugHash)
    XCTAssertNil(SealedNotificationWorkspaces.slugHash("   "))
    let encryptedSlugHashes: Set<String> = [secretSlugHash]

    let check: ([AnyHashable: Any]) -> Bool = { userInfo in
      SealedPush.requiresFailClosedFallback(
        userInfo: userInfo,
        isEncryptedWorkspace: { encryptedIds.contains($0) },
        isEncryptedSlugHash: { encryptedSlugHashes.contains($0) }
      )
    }

    XCTAssertEqual(SealedPush.workspaceId(fromRoute: "/ws-1/sessions/sess-1"), "ws-1")
    XCTAssertEqual(SealedPush.workspaceId(fromRoute: "/w/ws-1/s/sess-1"), "ws-1")
    XCTAssertEqual(SealedPush.workspaceId(fromRoute: "/session/sess-1?workspace=ws-1"), "ws-1")
    XCTAssertNil(SealedPush.workspaceId(fromRoute: "/unknown"))
    XCTAssertNil(SealedPush.explicitWorkspaceId(from: ["route": "/my-plain-org/sessions/123"]))
    XCTAssertEqual(SealedPush.explicitWorkspaceId(from: ["workspaceId": " ws-plain "]), "ws-plain")
    XCTAssertEqual(SealedPush.explicitWorkspaceId(from: ["custom": ["a": ["workspaceId": "ws-plain"]]]), "ws-plain")

    // Unsealed push with neither workspaceId nor route fails closed.
    XCTAssertTrue(check(["aps": ["alert": "hi"]]))
    XCTAssertTrue(check(["route": "/unknown"]))

    // Plaintext workspace push with route `/my-plain-org/sessions/123` (no workspaceId) preserves normal text.
    XCTAssertFalse(check(["route": "/my-plain-org/sessions/123"]))
    XCTAssertFalse(check(["custom": ["a": ["route": "/my-plain-org/sessions/123"]]]))

    // Encrypted workspace push with route `/my-secret-org/sessions/123` (no workspaceId, hashed slug match) fails closed.
    XCTAssertTrue(check(["route": "/my-secret-org/sessions/123"]))
    XCTAssertTrue(check(["custom": ["a": ["route": "/My-Secret-Org/sessions/123"]]]))
    XCTAssertTrue(check(["route": "/w/ws-secret/s/123"]))
    XCTAssertTrue(check(["route": "/session/123?workspace=ws-secret"]))

    // Unsealed push with explicit workspaceId matches encrypted IDs directly.
    XCTAssertTrue(check(["custom": ["a": ["workspaceId": "ws-secret", "route": "/other/sessions/s1"]]]))
    XCTAssertFalse(check(["workspaceId": "ws-plain", "route": "/ws-plain/sessions/s1"]))
    XCTAssertFalse(check(["custom": ["a": ["workspaceId": "ws-plain", "route": "/team-slug/sessions/s1"]]]))

    // Sealed push always requires fail-closed fallback if decryption fails.
    XCTAssertTrue(check(["lodySealed": "AAEC", "workspaceId": "ws-plain", "route": "/my-plain-org/sessions/s1"]))
  }

  func testLockedRecoveryStatesClearNotificationsButTransientLocksDoNot() {
    XCTAssertTrue(E2EEWorkspaceState(workspaceId: "ws-1", kind: .locked, reason: "missing_device_keys", requiresRecovery: true).clearsNotifications)
    XCTAssertTrue(E2EEWorkspaceState(workspaceId: "ws-1", kind: .locked, reason: "corrupt_device_slot", requiresRecovery: true).clearsNotifications)
    XCTAssertFalse(E2EEWorkspaceState(workspaceId: "ws-1", kind: .locked, reason: "sealing_held", requiresRecovery: false).clearsNotifications)
    XCTAssertFalse(E2EEWorkspaceState(workspaceId: "ws-1", kind: .locked).clearsNotifications)
    XCTAssertTrue(E2EEWorkspaceState(workspaceId: "ws-1", kind: .revoked).clearsNotifications)
    XCTAssertTrue(E2EEWorkspaceState(workspaceId: "ws-1", kind: .upgradeRequired).clearsNotifications)
    XCTAssertTrue(E2EEWorkspaceState(workspaceId: "ws-1", kind: .error, reason: "corrupt_local_data", requiresRecovery: true).clearsNotifications)
    XCTAssertFalse(E2EEWorkspaceState(workspaceId: "ws-1", kind: .error, reason: "offline", requiresRecovery: false).clearsNotifications)
    XCTAssertFalse(E2EEWorkspaceState(workspaceId: "ws-1", kind: .unlocked).clearsNotifications)
    XCTAssertFalse(E2EEWorkspaceState(workspaceId: "ws-1", kind: .awaitingKeys).clearsNotifications)
  }

  @MainActor
  func testRemoveDeliveredDoesNotCrashWithoutAppBundleAndMatchesWorkspace() {
    var removed: [(String, String?)] = []
    PushNotifications.shared.deliveredNotificationRemover = { wsId, slug in
      removed.append((wsId, slug))
    }
    defer { PushNotifications.shared.deliveredNotificationRemover = nil }

    PushNotifications.shared.removeDelivered(workspaceId: "ws-1", workspaceSlug: "team-slug")
    XCTAssertEqual(removed.count, 1)
    XCTAssertEqual(removed.first?.0, "ws-1")
    XCTAssertEqual(removed.first?.1, "team-slug")

    // Without an injected remover, SwiftPM xctest has no .app host bundle and must not crash.
    PushNotifications.shared.deliveredNotificationRemover = nil
    PushNotifications.shared.removeDelivered(workspaceId: "ws-1", workspaceSlug: "team-slug")

    XCTAssertTrue(PushNotifications.notificationMatchesWorkspace(["workspaceId": "ws-1"], workspaceId: "ws-1"))
    XCTAssertTrue(PushNotifications.notificationMatchesWorkspace(["route": "/team-slug/sessions/s1"], workspaceId: "ws-1", workspaceSlug: "team-slug"))
    XCTAssertFalse(PushNotifications.notificationMatchesWorkspace(["workspaceId": "ws-2"], workspaceId: "ws-1", workspaceSlug: "team-slug"))
  }
}
