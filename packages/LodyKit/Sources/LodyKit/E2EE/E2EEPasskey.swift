import AuthenticationServices
import CryptoKit
import Foundation
import LodyCore
import Security
import UIKit

struct PasskeyRegistration: Sendable {
  let id: Data
  let userVerified: Bool
  let prfEnabled: Bool
  let attestation: Data?
  let clientData: Data
}

struct PasskeyAssertion: Sendable {
  let id: Data
  let userHandle: Data
  let userVerified: Bool
  let prfOutput: Data?
  let authenticatorData: Data
  let clientData: Data
  let signature: Data
}

@MainActor
public final class E2EEPasskey {
  public static let shared = E2EEPasskey()
  public nonisolated static let allowedRpId = "lody.ai"
  nonisolated static let minimumSupportedPRFVersion = OperatingSystemVersion(
    majorVersion: 18,
    minorVersion: 4,
    patchVersion: 0
  )

  private let prfSupportedOverride: (@Sendable () -> Bool)?
  private var activeCoordinator: PasskeyCoordinator?

  init(prfSupportedOverride: (@Sendable () -> Bool)? = nil) {
    self.prfSupportedOverride = prfSupportedOverride
  }

  nonisolated static func supportsPRF(osVersion: OperatingSystemVersion) -> Bool {
    if osVersion.majorVersion != minimumSupportedPRFVersion.majorVersion {
      return osVersion.majorVersion > minimumSupportedPRFVersion.majorVersion
    }
    return osVersion.minorVersion >= minimumSupportedPRFVersion.minorVersion
  }

  private var isPRFAvailableOnCurrentOS: Bool {
    if let prfSupportedOverride {
      return prfSupportedOverride()
    }
    if #available(iOS 18.4, *) {
      return true
    } else {
      return false
    }
  }

  public func execute(_ params: RuntimeContract.E2eePasskeyParams) async -> RuntimeContract.E2eePasskeyResult {
    do { return try await perform(params) }
    catch MobileClientError.failed(_, let code) { return .init(ok: false, errorCode: code) }
    catch { return .init(ok: false, errorCode: "e2ee_passkey_failed") }
  }

  private func perform(_ params: RuntimeContract.E2eePasskeyParams) async throws -> RuntimeContract.E2eePasskeyResult {
    switch params {
    case .available:
      if #available(iOS 18.4, *), isPRFAvailableOnCurrentOS {
        return .init(ok: true, available: true)
      } else {
        return .init(ok: true, available: false)
      }

    case .register(let p):
      guard p.rpId == Self.allowedRpId else {
        return .init(ok: false, errorCode: "e2ee_passkey_invalid_rp")
      }
      // iOS 18.0-18.3 has a cross-device WebAuthn PRF bug; require 18.4+.
      guard #available(iOS 18.4, *), isPRFAvailableOnCurrentOS else {
        return .init(ok: false, errorCode: "e2ee_recovery_prf-unavailable")
      }
      guard let userHandle = Data(base64Encoded: p.userHandleBase64), !userHandle.isEmpty,
            Self.prfInput(base64: p.prfInputBase64) != nil else {
        return .init(ok: false, errorCode: "e2ee_passkey_invalid_args")
      }
      guard let challenge = Self.randomChallenge() else {
        return .init(ok: false, errorCode: "e2ee_passkey_failed")
      }
      let result = try await performRegister(
        rpId: p.rpId,
        challenge: challenge,
        userName: p.userName,
        userHandle: userHandle,
        excludeCredentialIds: p.excludeCredentialIds
      )
      guard result.prfEnabled else {
        return .init(ok: false, errorCode: "e2ee_recovery_prf-unavailable")
      }
      return .init(ok: true, credentialId: Self.base64URLEncode(result.id), prfEnabled: result.prfEnabled)

    case .authenticate(let p):
      guard p.rpId == Self.allowedRpId else {
        return .init(ok: false, errorCode: "e2ee_passkey_invalid_rp")
      }
      guard #available(iOS 18.4, *), isPRFAvailableOnCurrentOS else {
        return .init(ok: false, errorCode: "e2ee_recovery_prf-unavailable")
      }
      guard let prfInput = Self.prfInput(base64: p.prfInputBase64) else {
        return .init(ok: false, errorCode: "e2ee_passkey_invalid_args")
      }
      guard let challenge = Self.randomChallenge() else {
        return .init(ok: false, errorCode: "e2ee_passkey_failed")
      }
      let result = try await performAuthenticate(
        rpId: p.rpId,
        challenge: challenge,
        prfInput: prfInput,
        allowCredentialIds: p.allowCredentialIds.compactMap(Self.base64URLDecode)
      )
      guard result.userVerified, let prfOutput = result.prfOutput, prfOutput.count == 32 else {
        return .init(ok: false, errorCode: "e2ee_recovery_prf-unavailable")
      }
      return .init(
        ok: true, credentialId: Self.base64URLEncode(result.id),
        userHandleBase64: result.userHandle.isEmpty ? nil : result.userHandle.base64EncodedString(),
        userVerified: result.userVerified, prfFirstBase64: prfOutput.base64EncodedString()
      )
    }
  }

  func registerCredentialForBridge(challenge: Data, rpId: String, userId: String) async throws -> PasskeyRegistration {
    guard rpId == Self.allowedRpId else {
      throw MobileClientError.failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp")
    }
    guard #available(iOS 18.4, *), isPRFAvailableOnCurrentOS else {
      throw MobileClientError.failed(code: "capability_unavailable", message: "e2ee_recovery_prf-unavailable")
    }
    let userHandle = Data(userId.utf8)
    return try await performRegister(
      rpId: rpId,
      challenge: challenge,
      userName: userId,
      userHandle: userHandle,
      excludeCredentialIds: []
    )
  }

  func getAssertionForBridge(challenge: Data, rpId: String, allowCredentialIds: [Data]) async throws -> PasskeyAssertion {
    guard rpId == Self.allowedRpId else {
      throw MobileClientError.failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp")
    }
    guard #available(iOS 18.4, *), isPRFAvailableOnCurrentOS else {
      throw MobileClientError.failed(code: "capability_unavailable", message: "e2ee_recovery_prf-unavailable")
    }
    return try await performAuthenticate(
      rpId: rpId,
      challenge: challenge,
      // The challenge changes on every ceremony. The vault salt must stay stable.
      prfInput: Data("lody-e2ee/vault-v1/prf-input\0".utf8),
      allowCredentialIds: allowCredentialIds
    )
  }

  /// The WebAuthn PRF input, unchanged. It may be any length (the vault constant is 29 bytes):
  /// Safari hands a page's `prf.eval.first` to the same `saltInput1`, and the system derives
  /// the 32-byte salt from it. Hashing or padding here would give a different key than web.
  nonisolated static func prfInput(base64: String) -> Data? {
    guard let data = Data(base64Encoded: base64), !data.isEmpty else { return nil }
    return data
  }

  /// Parses the WebAuthn User Verified (UV) flag (bit 2, mask 0x04) from byte 32 of `rawAuthenticatorData`.
  public nonisolated static func parseUserVerified(authenticatorData: Data?) -> Bool {
    guard let data = authenticatorData, data.count > 32 else { return false }
    return (data[32] & 0x04) != 0
  }

  /// Registration exposes the UV bit inside the CBOR attestation object. Accept only
  /// the definite-length, "none" format requested for platform passkeys. A missing
  /// or malformed response cannot prove user verification.
  nonisolated static func registrationUserVerified(_ object: Data?) -> Bool {
    guard let object, object.first == 0xa3 else { return false }
    var bytes = object.dropFirst()
    func read(_ major: UInt8) -> Data? {
      guard let header = bytes.popFirst(), header >> 5 == major else { return nil }
      let length: Int
      switch header & 31 {
      case 0...23: length = Int(header & 31)
      case 24:
        guard let n = bytes.popFirst() else { return nil }
        length = Int(n)
      case 25:
        guard let hi = bytes.popFirst(), let lo = bytes.popFirst() else { return nil }
        length = Int(hi) * 256 + Int(lo)
      default: return nil
      }
      guard length <= bytes.count else { return nil }
      defer { bytes = bytes.dropFirst(length) }
      return Data(bytes.prefix(length))
    }
    var keys: Set<String> = []
    var authData: Data?
    for _ in 0..<3 {
      guard let raw = read(3), let key = String(data: raw, encoding: .utf8), keys.insert(key).inserted else {
        return false
      }
      switch key {
      case "fmt": guard read(3) == Data("none".utf8) else { return false }
      case "attStmt": guard bytes.popFirst() == 0xa0 else { return false }
      case "authData": authData = read(2)
      default: return false
      }
    }
    return bytes.isEmpty && parseUserVerified(authenticatorData: authData)
  }

  public static func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
  }

  public static func base64URLDecode(_ value: String) -> Data? {
    var s = value
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let remainder = s.count % 4
    if remainder > 0 {
      s.append(String(repeating: "=", count: 4 - remainder))
    }
    return Data(base64Encoded: s)
  }

  nonisolated static func errorCode(for error: any Error) -> String {
    guard let code = (error as? ASAuthorizationError)?.code else { return "e2ee_passkey_failed" }
    if code == .canceled { return "e2ee_passkey_cancelled" }
    if #available(iOS 18.0, *), code == .matchedExcludedCredential { return "e2ee_passkey_exists" }
    return "e2ee_passkey_failed"
  }

  private static func randomChallenge() -> Data? {
    var bytes = [UInt8](repeating: 0, count: 32)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    guard status == errSecSuccess else { return nil }
    return Data(bytes)
  }

  @available(iOS 18.4, *)
  private func performRegister(
    rpId: String,
    challenge: Data,
    userName: String,
    userHandle: Data,
    excludeCredentialIds: [String]
  ) async throws -> PasskeyRegistration {
    let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
    let request = provider.createCredentialRegistrationRequest(
      challenge: challenge,
      name: userName,
      userID: userHandle
    )
    request.userVerificationPreference = .required
    // As on web (`prf: {}`): registration only asks for support, the assertion evaluates.
    request.prf = .checkForSupport
    let excluded = excludeCredentialIds.compactMap { id -> ASAuthorizationPlatformPublicKeyCredentialDescriptor? in
      guard let data = Self.base64URLDecode(id), !data.isEmpty else { return nil }
      return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: data)
    }
    if !excluded.isEmpty {
      request.excludedCredentials = excluded
    }

    switch await runAuthorization(requests: [request]) {
    case .success(let authorization):
      guard let registration = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialRegistration else {
        throw MobileClientError.failed(code: "command_failed", message: "e2ee_passkey_failed")
      }
      // Registration checks PRF support only. The assertion evaluates the salt.
      return PasskeyRegistration(
        id: registration.credentialID,
        userVerified: Self.registrationUserVerified(registration.rawAttestationObject),
        prfEnabled: registration.prf?.isSupported ?? false,
        attestation: registration.rawAttestationObject, clientData: registration.rawClientDataJSON
      )
    case .failure(let code):
      throw MobileClientError.failed(code: "command_failed", message: code)
    }
  }

  @available(iOS 18.4, *)
  private func performAuthenticate(
    rpId: String,
    challenge: Data,
    prfInput: Data,
    allowCredentialIds: [Data]
  ) async throws -> PasskeyAssertion {
    let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
    let request = provider.createCredentialAssertionRequest(challenge: challenge)
    request.userVerificationPreference = .required
    request.prf = .inputValues(.init(saltInput1: prfInput))
    let allowed = allowCredentialIds.filter { !$0.isEmpty }.map {
      ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: $0)
    }
    if !allowed.isEmpty {
      request.allowedCredentials = allowed
    }

    switch await runAuthorization(requests: [request]) {
    case .success(let authorization):
      guard let assertion = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
        throw MobileClientError.failed(code: "command_failed", message: "e2ee_passkey_failed")
      }
      let key = assertion.prf?.first
      let output = key.flatMap { $0.bitCount == 256 ? $0.withUnsafeBytes { Data($0) } : nil }
      return PasskeyAssertion(
        id: assertion.credentialID, userHandle: assertion.userID,
        userVerified: Self.parseUserVerified(authenticatorData: assertion.rawAuthenticatorData),
        prfOutput: output, authenticatorData: assertion.rawAuthenticatorData,
        clientData: assertion.rawClientDataJSON, signature: assertion.signature
      )
    case .failure(let code):
      throw MobileClientError.failed(code: "command_failed", message: code)
    }
  }

  private enum AuthorizationOutcome {
    case success(ASAuthorization)
    case failure(String)
  }

  private func runAuthorization(requests: [ASAuthorizationRequest]) async -> AuthorizationOutcome {
    guard activeCoordinator == nil else {
      return .failure("e2ee_passkey_busy")
    }
    return await withCheckedContinuation { continuation in
      let coordinator = PasskeyCoordinator { [weak self] outcome in
        self?.activeCoordinator = nil
        continuation.resume(returning: outcome)
      }
      self.activeCoordinator = coordinator
      let controller = ASAuthorizationController(authorizationRequests: requests)
      controller.delegate = coordinator
      controller.presentationContextProvider = coordinator
      controller.performRequests()
    }
  }

  @MainActor
  private final class PasskeyCoordinator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
    private var completion: ((AuthorizationOutcome) -> Void)?

    init(completion: @escaping (AuthorizationOutcome) -> Void) {
      self.completion = completion
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
      let window = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows)
        .first(where: \.isKeyWindow)
      return window ?? ASPresentationAnchor()
    }

    func authorizationController(
      controller: ASAuthorizationController,
      didCompleteWithAuthorization authorization: ASAuthorization
    ) {
      finish(.success(authorization))
    }

    func authorizationController(
      controller: ASAuthorizationController,
      didCompleteWithError error: any Error
    ) {
      finish(.failure(E2EEPasskey.errorCode(for: error)))
    }

    private func finish(_ outcome: AuthorizationOutcome) {
      guard let completion else { return }
      self.completion = nil
      completion(outcome)
    }
  }
}
