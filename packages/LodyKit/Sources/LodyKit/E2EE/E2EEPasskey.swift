import AuthenticationServices
import CryptoKit
import Foundation
import LodyCore
import Security
import UIKit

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
      return await performRegister(
        rpId: p.rpId,
        challenge: challenge,
        userName: p.userName,
        userHandle: userHandle,
        excludeCredentialIds: p.excludeCredentialIds
      )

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
      return await performAuthenticate(
        rpId: p.rpId,
        challenge: challenge,
        prfInput: prfInput,
        allowCredentialIds: p.allowCredentialIds
      )
    }
  }

  func registerCredentialForBridge(challenge: Data, rpId: String, userId: String) async throws -> Data {
    guard rpId == Self.allowedRpId else {
      throw MobileClientError.failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp")
    }
    guard #available(iOS 18.4, *), isPRFAvailableOnCurrentOS else {
      throw MobileClientError.failed(code: "capability_unavailable", message: "e2ee_recovery_prf-unavailable")
    }
    let userHandle = Data(userId.utf8)
    let result = await performRegister(
      rpId: rpId,
      challenge: challenge,
      userName: userId,
      userHandle: userHandle,
      excludeCredentialIds: []
    )
    guard result.ok, let encoded = try? JSONEncoder().encode(result) else {
      throw MobileClientError.failed(code: "command_failed", message: result.errorCode ?? "e2ee_passkey_failed")
    }
    return encoded
  }

  func getAssertionForBridge(challenge: Data, rpId: String, allowCredentialIds: [Data]) async throws -> Data {
    guard rpId == Self.allowedRpId else {
      throw MobileClientError.failed(code: "invalid_input", message: "e2ee_passkey_invalid_rp")
    }
    guard #available(iOS 18.4, *), isPRFAvailableOnCurrentOS else {
      throw MobileClientError.failed(code: "capability_unavailable", message: "e2ee_recovery_prf-unavailable")
    }
    let encodedAllowIds = allowCredentialIds.map(Self.base64URLEncode)
    let result = await performAuthenticate(
      rpId: rpId,
      challenge: challenge,
      prfInput: challenge.isEmpty ? Data([0]) : challenge,
      allowCredentialIds: encodedAllowIds
    )
    guard result.ok, let encoded = try? JSONEncoder().encode(result) else {
      throw MobileClientError.failed(code: "command_failed", message: result.errorCode ?? "e2ee_passkey_failed")
    }
    return encoded
  }

  /// The WebAuthn PRF input, unchanged. It may be any length (the vault constant is 29 bytes):
  /// Safari hands a page's `prf.eval.first` to the same `saltInput1`, and the system derives
  /// the 32-byte salt from it. Hashing or padding here would give a different key than web.
  nonisolated static func prfInput(base64: String) -> Data? {
    guard let data = Data(base64Encoded: base64), !data.isEmpty else { return nil }
    return data
  }

  /// Parses the WebAuthn User Verified (UV) flag (bit 2, mask 0x04) from byte 32 of `rawAuthenticatorData`.
  public static func parseUserVerified(authenticatorData: Data?) -> Bool {
    guard let data = authenticatorData, data.count > 32 else { return false }
    return (data[32] & 0x04) != 0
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
  ) async -> RuntimeContract.E2eePasskeyResult {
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
        return .init(ok: false, errorCode: "e2ee_passkey_failed")
      }
      let credentialId = Self.base64URLEncode(registration.credentialID)
      let prfEnabled = registration.prf?.isSupported ?? false
      return .init(
        ok: true,
        credentialId: credentialId,
        prfEnabled: prfEnabled
      )
    case .failure(let code):
      return .init(ok: false, errorCode: code)
    }
  }

  @available(iOS 18.4, *)
  private func performAuthenticate(
    rpId: String,
    challenge: Data,
    prfInput: Data,
    allowCredentialIds: [String]
  ) async -> RuntimeContract.E2eePasskeyResult {
    let provider = ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: rpId)
    let request = provider.createCredentialAssertionRequest(challenge: challenge)
    request.userVerificationPreference = .required
    request.prf = .inputValues(.init(saltInput1: prfInput))
    let allowed = allowCredentialIds.compactMap { id -> ASAuthorizationPlatformPublicKeyCredentialDescriptor? in
      guard let data = Self.base64URLDecode(id), !data.isEmpty else { return nil }
      return ASAuthorizationPlatformPublicKeyCredentialDescriptor(credentialID: data)
    }
    if !allowed.isEmpty {
      request.allowedCredentials = allowed
    }

    switch await runAuthorization(requests: [request]) {
    case .success(let authorization):
      guard let assertion = authorization.credential as? ASAuthorizationPlatformPublicKeyCredentialAssertion else {
        return .init(ok: false, errorCode: "e2ee_passkey_failed")
      }
      let credentialId = Self.base64URLEncode(assertion.credentialID)
      let userHandleBase64: String? = assertion.userID.isEmpty ? nil : assertion.userID.base64EncodedString()
      let userVerified = Self.parseUserVerified(authenticatorData: assertion.rawAuthenticatorData)

      var prfFirstBase64: String? = nil
      if let symmetricKey = assertion.prf?.first {
        var bytes = symmetricKey.withUnsafeBytes { Array($0) }
        defer {
          for idx in bytes.indices {
            bytes[idx] = 0
          }
        }
        if bytes.count == 32 {
          prfFirstBase64 = Data(bytes).base64EncodedString()
        }
      }

      return .init(
        ok: true,
        credentialId: credentialId,
        userHandleBase64: userHandleBase64,
        userVerified: userVerified,
        prfFirstBase64: prfFirstBase64
      )
    case .failure(let code):
      return .init(ok: false, errorCode: code)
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
