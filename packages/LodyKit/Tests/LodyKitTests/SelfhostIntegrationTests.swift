import Foundation
import LodyCore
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

    let failingClient = RuntimeClientProbe()
    failingClient.resumeError = .failed(code: "resume_failed", message: "injected resume error")
    failingClient.callError = .failed(code: "session_open_failed", message: "injected open error")
    var states: [(String, String)] = []
    let backend = RustRuntimeBackend(
      rustRepoURL: tempDir.appendingPathComponent("rust-repo", isDirectory: true),
      kekCustody: KeychainKekCustody(
        service: "ai.lody.test.selfhost-err",
        installationIdURL: tempDir.appendingPathComponent("installation_id"),
        backend: MemoryKekBackend()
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

/// Record the bridge boundary only. Live flows run against the signed app and daemon.
final class RuntimeClientProbe: MobileLodyClientProtocol, @unchecked Sendable {
  private let lock = NSLock()
  private var commands: [String] = []
  private var calls: [(method: String, params: String)] = []
  private var exports: UInt32 = 0
  var providesKeys = false
  var eventListener: (any MobileEventListener)?
  var resumeError: MobileClientError?
  var callError: MobileClientError?
  private var replies: [String: String] = [:]
  // The test changes SDK capabilities while the runtime is already polling.
  var runtimeReplies: [String: String] {
    get { lock.withLock { replies } }
    set { lock.withLock { replies = newValue } }
  }
  var runtimeCallHandler: (@Sendable (String, String) throws -> String)?
  var jsonReplyProvider: ((String) throws -> String)?
  var started = false
  var suspendDrainTimeouts: [UInt64] = []
  var resumeCount = 0
  var trimMemoryCount = 0
  var verifiedPlaintextWorkspaces: [String] = []
  var readOnlyFlags: [Bool] = []
  var markedLegacyWorkspaces: [String] = []
  private var attachmentTokenCalls: [(workspaceId: String, forceRefresh: Bool)] = []
  var refreshAttachmentTokenCalls: [(workspaceId: String, forceRefresh: Bool)] {
    lock.withLock { attachmentTokenCalls }
  }
  var exportNotificationKeysHandler: (() throws -> [(epoch: UInt32, key: Data)])?
  var runtimeCalls: [(method: String, params: String)] { lock.withLock { calls } }
  var executedCommands: [String] { lock.withLock { commands } }
  var commandActions: [String] {
    executedCommands.compactMap {
      let root = try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]
      return (root?["command"] as? [String: Any])?["action"] as? String
    }
  }

  func start(authBridge: any MobileAuthBridge, kekCustody: (any MobileKekCustodyBridge)?,
             passkeyBridge: (any MobilePasskeyBridge)?, eventListener: any MobileEventListener) {
    self.eventListener = eventListener
    started = true
  }
  func executeJson(commandJson: String) throws -> String {
    let reply = lock.withLock {
      commands.append(commandJson)
      return jsonReplyProvider
    }
    return try reply?(commandJson) ?? "{}"
  }
  func runtimeCall(method: String, paramsJson: String) throws -> String {
    let handler = lock.withLock {
      calls.append((method, paramsJson))
      return runtimeCallHandler
    }
    if let handler {
      return try handler(method, paramsJson)
    }
    return try lock.withLock {
      if let callError { throw callError }
      return replies[method] ?? "{}"
    }
  }
  func exportNotificationKeys(workspaceId: String, count: UInt32?) throws -> [(epoch: UInt32, key: Data)] {
    if let handler = lock.withLock({ exportNotificationKeysHandler }) {
      return try handler()
    }
    guard providesKeys else { return [] }
    guard count == 3 else { throw WorkspaceContentError.blocked }
    return lock.withLock {
      exports += 1
      return [(exports, Data(repeating: 42, count: 32))]
    }
  }
  func e2eeAttachmentToken(workspaceId: String) -> String { "grant-" + workspaceId }
  func refreshE2eeAttachmentToken(workspaceId: String, forceRefresh: Bool) -> String {
    lock.withLock { attachmentTokenCalls.append((workspaceId, forceRefresh)) }
    return "grant-" + workspaceId
  }
  func verifyPlaintextWorkspace(workspaceId: String) { verifiedPlaintextWorkspaces.append(workspaceId) }
  func stop() { started = false }
  func status() -> MobileClientStatus { started ? .starting : .stopped }
  func isActive() -> Bool { started }
  func setActive(active: Bool) {}
  func setWorkspaceReadOnly(_ readOnly: Bool) {
    lock.withLock { readOnlyFlags.append(readOnly) }
  }
  func markLegacyTsE2eeWorkspace(workspaceId: String) {
    lock.withLock { markedLegacyWorkspaces.append(workspaceId) }
  }
  func suspend(drainTimeoutMs: UInt64) { suspendDrainTimeouts.append(drainTimeoutMs) }
  func resume() throws {
    if let resumeError { throw resumeError }
    resumeCount += 1
  }
  func trimMemory(maxRooms: UInt32, maxBytes: UInt64) -> UInt64 {
    trimMemoryCount += 1
    return 0
  }
  func setTodayEventListener(listener: TodayEventHandler?) {}
  func todayListDates(_ params: RuntimeContract.TodayListDatesParams) throws -> RuntimeContract.TodayListDatesResult {
    throw WorkspaceContentError.blocked
  }
  func todayOpenPage(_ params: RuntimeContract.TodayOpenPageParams) throws -> RuntimeContract.TodayPageSnapshotPayload {
    throw WorkspaceContentError.blocked
  }
  func todayClosePage(_ params: RuntimeContract.TodayClosePageParams) throws {
    throw WorkspaceContentError.blocked
  }
  func todayCloseAll() throws {
    throw WorkspaceContentError.blocked
  }
  func todayGetSubtree(_ params: RuntimeContract.TodayGetSubtreeParams) throws -> RuntimeContract.TodaySubtreePayload {
    throw WorkspaceContentError.blocked
  }
  func todayCommand(_ params: RuntimeContract.TodayCommandParams) throws -> RuntimeContract.TodayCommandResult {
    throw WorkspaceContentError.blocked
  }
  func todayExtract(_ params: RuntimeContract.TodayExtractParams) throws -> RuntimeContract.TodayExtractResult {
    throw WorkspaceContentError.blocked
  }
  func todayAppendSession(_ params: RuntimeContract.TodayAppendSessionParams) throws -> RuntimeContract.TodayAppendSessionResult {
    throw WorkspaceContentError.blocked
  }
}
