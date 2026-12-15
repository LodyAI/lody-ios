import Foundation
import Security
import Testing
@testable import LodyKit

@Suite("Selfhost Integration (Tier 1)")
struct SelfhostIntegrationTests {
  private static var selfhostURLString: String? {
    guard let raw = ProcessInfo.processInfo.environment["LODY_SELFHOST_URL"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !raw.isEmpty else {
      return nil
    }
    return raw
  }

  private static var hasSelfhostURL: Bool {
    guard let urlString = selfhostURLString, let url = URL(string: urlString) else {
      return false
    }
    return url.scheme?.lowercased() == "https" && url.host != nil
  }

  private static var hasSelfhostCredentials: Bool {
    guard hasSelfhostURL else { return false }
    let env = ProcessInfo.processInfo.environment
    let email = env["LODY_SELFHOST_EMAIL"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let password = env["LODY_SELFHOST_PASSWORD"] ?? ""
    return !email.isEmpty && !password.isEmpty
  }

  @Test("LODY_E2E_REQUIRE_RUST_LINKED parses strict gate values")
  func rustLinkedGateParsing() {
    #expect(!MobileLodyClientFactory.requiresRustLinked(environment: [:]))
    #expect(!MobileLodyClientFactory.requiresRustLinked(environment: ["LODY_E2E_REQUIRE_RUST_LINKED": "0"]))
    #expect(!MobileLodyClientFactory.requiresRustLinked(environment: ["LODY_E2E_REQUIRE_RUST_LINKED": "false"]))
    #expect(MobileLodyClientFactory.requiresRustLinked(environment: ["LODY_E2E_REQUIRE_RUST_LINKED": "1"]))
    #expect(MobileLodyClientFactory.requiresRustLinked(environment: ["LODY_E2E_REQUIRE_RUST_LINKED": "true"]))
    #expect(MobileLodyClientFactory.requiresRustLinked(environment: ["LODY_E2E_REQUIRE_RUST_LINKED": "YES"]))
  }

  @Test("RustRuntimeBackend records client errors instead of swallowing them")
  @MainActor
  func rustRuntimeBackendRecordsErrors() async throws {
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("lody-selfhost-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let pins = WorkspaceModePins(file: tempDir.appendingPathComponent("pins.json"))
    try pins.observe("ws-err", mode: .plaintext)

    let failingClient = FailingMobileLodyClient()
    var states: [(String, String)] = []
    let backend = RustRuntimeBackend(
      rustRepoURL: tempDir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.selfhost-err",
        installationIdURL: tempDir.appendingPathComponent("installation_id"),
        backend: InMemoryCustodyBackend()
      ),
      modePins: pins,
      clientFactory: { _ in failingClient },
      authTokenProvider: { _ in "tok" },
      onStatePublish: { state, reason in states.append((state, reason)) }
    )

    backend.start(workspace: "ws-err", owner: "owner-1", userId: "user-1", genesisHash: nil)
    #expect(backend.errorCount == 0)

    backend.openSession(.init(sessionId: "sess-1"))
    let deadline = ContinuousClock.now + .seconds(3)
    while backend.errorCount == 0, ContinuousClock.now < deadline {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(backend.errorCount == 1)
    #expect(backend.lastErrorOperation == "open_session")
    #expect(backend.lastErrorCode == "session_open_failed")

    backend.resume()
    #expect(backend.errorCount == 2)
    #expect(backend.lastErrorOperation == "resume")
    #expect(backend.lastErrorCode == "resume_failed")
    #expect(states.last?.0 == "failed")
    #expect(states.last?.1 == "rust_resume_failed")

    backend.stop(owner: "owner-1")
  }

  @Test(
    "HTTPS connectivity to self-host backend",
    .enabled(if: hasSelfhostURL, "Skipped: set LODY_SELFHOST_URL to an HTTPS origin to run Tier 1 connectivity check")
  )
  func selfhostHttpsConnectivity() async throws {
    let base = try #require(Self.selfhostURLString)
    let baseURL = try #require(URL(string: base))
    #expect(baseURL.scheme?.lowercased() == "https")

    let session = try Self.makePinnedOrSystemSession()
    defer { session.invalidateAndCancel() }

    let probeURL = baseURL.appendingPathComponent("api/auth/get-session")
    var request = URLRequest(url: probeURL)
    request.httpMethod = "GET"
    request.timeoutInterval = 15

    let (data, response) = try await session.data(for: request)
    let http = try #require(response as? HTTPURLResponse)
    #expect((200...499).contains(http.statusCode))
    #expect(!data.isEmpty)
  }

  @Test(
    "Native email sign-in and session/workspace fetch against self-host backend",
    .enabled(if: hasSelfhostCredentials, "Skipped: set LODY_SELFHOST_URL, LODY_SELFHOST_EMAIL, and LODY_SELFHOST_PASSWORD to run Tier 1 auth check")
  )
  func selfhostEmailSignInRoundtrip() async throws {
    let env = ProcessInfo.processInfo.environment
    let base = try #require(Self.selfhostURLString)
    let baseURL = try #require(URL(string: base))
    let email = try #require(env["LODY_SELFHOST_EMAIL"])
    let password = try #require(env["LODY_SELFHOST_PASSWORD"])

    let session = try Self.makePinnedOrSystemSession()
    defer { session.invalidateAndCancel() }

    var signIn = URLRequest(url: baseURL.appendingPathComponent("api/auth/sign-in/email"))
    signIn.httpMethod = "POST"
    signIn.setValue("application/json", forHTTPHeaderField: "Content-Type")
    signIn.httpBody = try JSONSerialization.data(withJSONObject: [
      "email": email,
      "password": password,
      "callbackURL": baseURL.absoluteString + "/api/auth/mobile/email-verified",
    ])
    let (signInData, signInResponse) = try await session.data(for: signIn)
    let signInHTTP = try #require(signInResponse as? HTTPURLResponse)
    #expect((200..<300).contains(signInHTTP.statusCode))

    let signInJSON = try #require(try JSONSerialization.jsonObject(with: signInData) as? [String: Any])
    let token = try #require(signInJSON["token"] as? String)
    #expect(!token.isEmpty)

    var getSession = URLRequest(url: baseURL.appendingPathComponent("api/auth/get-session"))
    getSession.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let (sessionData, sessionResponse) = try await session.data(for: getSession)
    let sessionHTTP = try #require(sessionResponse as? HTTPURLResponse)
    #expect(sessionHTTP.statusCode == 200)
    let sessionJSON = try #require(try JSONSerialization.jsonObject(with: sessionData) as? [String: Any])
    let user = try #require(sessionJSON["user"] as? [String: Any])
    #expect((user["email"] as? String)?.lowercased() == email.lowercased())

    var listOrgs = URLRequest(url: baseURL.appendingPathComponent("api/auth/organization/list"))
    listOrgs.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let (orgData, orgResponse) = try await session.data(for: listOrgs)
    let orgHTTP = try #require(orgResponse as? HTTPURLResponse)
    #expect(orgHTTP.statusCode == 200)
    let orgs = try JSONSerialization.jsonObject(with: orgData) as? [Any]
    #expect(orgs != nil)
  }

  private static func makePinnedOrSystemSession() throws -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.urlCache = nil
    guard let caPath = ProcessInfo.processInfo.environment["LODY_SELFHOST_CA_PEM"]?
      .trimmingCharacters(in: .whitespacesAndNewlines),
      !caPath.isEmpty else {
      return URLSession(configuration: config)
    }
    let pem = try String(contentsOfFile: caPath, encoding: .utf8)
    let certs = try parsePEMCertificates(pem)
    let delegate = CustomAnchorDelegate(anchors: certs)
    return URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
  }

  private static func parsePEMCertificates(_ pem: String) throws -> [SecCertificate] {
    let beginMarker = "-----BEGIN CERTIFICATE-----"
    let endMarker = "-----END CERTIFICATE-----"
    var certs: [SecCertificate] = []
    var cursor = pem.startIndex
    while let beginRange = pem.range(of: beginMarker, range: cursor..<pem.endIndex),
          let endRange = pem.range(of: endMarker, range: beginRange.upperBound..<pem.endIndex) {
      let base64 = pem[beginRange.upperBound..<endRange.lowerBound]
        .components(separatedBy: .whitespacesAndNewlines)
        .joined()
      if let data = Data(base64Encoded: base64),
         let cert = SecCertificateCreateWithData(nil, data as CFData) {
        certs.append(cert)
      }
      cursor = endRange.upperBound
    }
    guard !certs.isEmpty else {
      throw NSError(domain: "Lody.SelfhostTests", code: 1, userInfo: [
        NSLocalizedDescriptionKey: "No valid X.509 certificates found in LODY_SELFHOST_CA_PEM"
      ])
    }
    return certs
  }
}

private final class CustomAnchorDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
  private let anchors: [SecCertificate]

  init(anchors: [SecCertificate]) {
    self.anchors = anchors
  }

  func urlSession(
    _ session: URLSession,
    didReceive challenge: URLAuthenticationChallenge,
    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
          let trust = challenge.protectionSpace.serverTrust else {
      completionHandler(.performDefaultHandling, nil)
      return
    }
    SecTrustSetAnchorCertificates(trust, anchors as CFArray)
    SecTrustSetAnchorCertificatesOnly(trust, false)
    var trustError: CFError?
    if SecTrustEvaluateWithError(trust, &trustError) {
      completionHandler(.useCredential, URLCredential(trust: trust))
    } else {
      completionHandler(.cancelAuthenticationChallenge, nil)
    }
  }
}

private final class InMemoryCustodyBackend: KeychainKekCustody.Backend, @unchecked Sendable {
  private let lock = NSLock()
  private var items: [String: KeychainKekCustody.StoredItem] = [:]

  func read(service: String, account: String) throws -> KeychainKekCustody.StoredItem? {
    lock.withLock { items["\(service)|\(account)"] }
  }

  func write(service: String, account: String, item: KeychainKekCustody.StoredItem) throws {
    lock.withLock { items["\(service)|\(account)"] = item }
  }

  func delete(service: String, account: String) throws {
    lock.withLock { _ = items.removeValue(forKey: "\(service)|\(account)") }
  }

  func deleteScopedItems(service: String, accountPrefix: String) throws {
    lock.withLock {
      let prefix = "\(service)|\(accountPrefix)"
      for key in items.keys where key.hasPrefix(prefix) && key.split(separator: ":").count == 3 {
        items.removeValue(forKey: key)
      }
    }
  }
}

private final class FailingMobileLodyClient: MobileLodyClientProtocol, @unchecked Sendable {
  func e2eeAttachmentToken(workspaceId: String) throws -> String { throw WorkspaceContentError.blocked }
  func exportNotificationKeys(workspaceId: String, count: UInt32?) throws -> [(epoch: UInt32, key: Data)] {
    throw WorkspaceContentError.blocked
  }
  func start(
    authBridge: any MobileAuthBridge,
    kekCustody: (any MobileKekCustodyBridge)?,
    passkeyBridge: (any MobilePasskeyBridge)?,
    eventListener: any MobileEventListener
  ) throws {
    _ = (authBridge, kekCustody, passkeyBridge)
    eventListener.onClientEvent(event: MobileClientEvent(
      seq: 1,
      timestampMs: 0,
      kind: .status(status: .ready(activeWorkspace: "ws-err"))
    ))
  }

  func setActive(active: Bool) throws { _ = active }
  func suspend(drainTimeoutMs: UInt64) throws { _ = drainTimeoutMs }
  func resume() throws {
    throw MobileClientError.failed(code: "resume_failed", message: "injected resume error")
  }
  func trimMemory() throws {}
  func stop() throws {}
  func runtimeCall(method: String, paramsJson: String) throws -> String {
    if method == "openSession" {
      throw MobileClientError.failed(code: "session_open_failed", message: "injected open error")
    }
    throw MobileClientError.failed(code: "unsupported_method", message: method)
  }
  func executeJson(commandJson: String) throws -> String {
    return "{}"
  }
  func openExternalDoc(workspaceId: String, docId: String) throws -> MobileOpenedDoc {
    MobileOpenedDoc(handleId: "h", workspaceId: workspaceId, docId: docId, snapshotBytes: Data())
  }
  func applyExternalDocUpdate(handleId: String, updateBytes: Data) throws { _ = (handleId, updateBytes) }
  func closeExternalDoc(handleId: String) throws { _ = handleId }
  func status() -> MobileClientStatus { .ready(activeWorkspace: "ws-err") }
  func isActive() -> Bool { true }
  func serverId() -> String { "lody-cloud" }
  func officialCloudServerId() -> String { "lody-cloud" }
  func baseDataDir() -> String { "/tmp" }
  func verifyPlaintextWorkspace(workspaceId: String) throws { _ = workspaceId }
  func setTodayEventListener(listener: (any MobileTodayEventListener)?) { _ = listener }
  func todayListDates(workspaceId: String, userId: String) throws -> MobileTodayListDatesResult {
    MobileTodayListDatesResult(workspaceId: workspaceId, userId: userId, dates: [])
  }
  func todayOpenPage(workspaceId: String, userId: String, date: String, cachedSnapshotBase64: String?) throws -> MobileTodayPageSnapshotPayload {
    _ = cachedSnapshotBase64
    return MobileTodayPageSnapshotPayload(
      workspaceId: workspaceId, userId: userId, date: date, visible: [], isEmpty: true,
      canUndo: false, canRedo: false, syncState: .idle, revision: 0, focusIntent: nil, snapshotBase64: nil
    )
  }
  func todayClosePage(workspaceId: String, userId: String, date: String) throws { _ = (workspaceId, userId, date) }
  func todayCloseAll() throws {}
  func todayGetSubtree(workspaceId: String, userId: String, date: String, rootId: String) throws -> MobileTodaySubtreePayload {
    MobileTodaySubtreePayload(
      workspaceId: workspaceId, userId: userId, date: date, rootId: rootId, exists: false, root: nil,
      breadcrumbs: [], visible: [], isEmpty: true, canUndo: false, canRedo: false, syncState: .idle, revision: 0
    )
  }
  func todayCommand(workspaceId: String, userId: String, date: String, command: MobileTodayCommand) throws -> MobileTodayCommandResult {
    _ = command
    return MobileTodayCommandResult(
      changed: false,
      page: MobileTodayPageSnapshotPayload(
        workspaceId: workspaceId, userId: userId, date: date, visible: [], isEmpty: true,
        canUndo: false, canRedo: false, syncState: .idle, revision: 0, focusIntent: nil, snapshotBase64: nil
      ),
      otherPage: nil
    )
  }
  func todayExtract(workspaceId: String, userId: String, date: String, ids: [String], includeAncestors: Bool) throws -> MobileTodayExtractResult {
    _ = (workspaceId, userId, date, ids, includeAncestors)
    return MobileTodayExtractResult(fragmentsJson: "[]", markdown: "", markdownWithAncestors: nil)
  }
  func todayAppendSession(workspaceId: String, userId: String, date: String, sessionId: String, cachedSnapshotBase64: String?) throws -> MobileTodayAppendSessionResult {
    _ = (workspaceId, userId, date, sessionId, cachedSnapshotBase64)
    return MobileTodayAppendSessionResult(nodeId: "n", snapshotBase64: nil)
  }
}
