import Foundation

enum FileReadFailureStage: String, Sendable {
  case contentRpc = "file_content_rpc"
  case contentResponse = "file_content_response"
  case contentStore = "file_content_store"
  case contentDecode = "file_content_decode"
  case quickLookRpc = "quicklook_rpc"
  case quickLookParse = "quicklook_parse"
  case quickLookResponse = "quicklook_response"
  case quickLookPrepare = "quicklook_prepare"
}

enum FileReadErrorMapper {
  struct Classification: Equatable, Sendable {
    let code: String
    let localizationKey: String
    let isRetryable: Bool
  }

  /// Access rejections for directory listing and diff surfaces.
  /// Never map `permission_denied` / `forbidden` to `files.error.archived`.
  enum RemoteAccessError: Equatable, Sendable {
    case sessionArchived
    case permissionDenied

    var localizationKey: String {
      switch self {
      case .sessionArchived: return "files.error.archived"
      case .permissionDenied: return "files.error.permissionDenied"
      }
    }
  }

  static func remoteAccessError(forReason reason: String) -> RemoteAccessError? {
    let normalized = reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if normalized == "session_archived" { return .sessionArchived }
    if normalized == "permission_denied" || normalized == "forbidden" { return .permissionDenied }
    return nil
  }

  static func remoteAccessError(for error: Error) -> RemoteAccessError? {
    let text = "\(error.localizedDescription) \(String(describing: error))".lowercased()
    if AutoRefreshClassifier.containsToken("session_archived", in: text) {
      return .sessionArchived
    }
    if AutoRefreshClassifier.containsToken("permission_denied", in: text)
      || AutoRefreshClassifier.containsToken("forbidden", in: text) {
      return .permissionDenied
    }
    return nil
  }

  private static let stalePaginationCodes: [String] = [
    "stale",
    "handle_expired",
    "context_mismatch",
    "invalid_cursor",
    "cursor_expired",
  ]

  static func isStalePaginationReason(_ reason: String) -> Bool {
    let normalized = reason.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return stalePaginationCodes.contains(normalized)
  }

  static func isStalePaginationError(_ error: Error) -> Bool {
    let text = "\(error.localizedDescription) \(String(describing: error))".lowercased()
    return stalePaginationCodes.contains { AutoRefreshClassifier.containsToken($0, in: text) }
  }

  /// All `FilePreviewV3ErrorCode` values returned by the machine's `file/preview` v3 RPC.
  static let previewErrorKeys: [String: String] = [
    "too_large": "native.file.error.tooLarge",
    "file_not_found": "native.file.error.notFound",
    "permission_denied": "native.file.error.permissionDenied",
    "forbidden": "native.file.error.permissionDenied",
    "session_archived": "files.error.archived",
    "path_not_allowed": "native.file.error.pathNotAllowed",
    "decode_error": "native.file.error.decode",
    "machine_offline": "native.file.error.offline",
    "workspace_root_unavailable": "native.file.error.workspaceRootUnavailable",
    "session_not_found": "native.file.error.sessionNotFound",
    "not_a_file": "native.file.error.notAFile",
    "invalid_path": "native.file.error.invalidPath",
    "unsupported_protocol": "native.file.error.unsupportedProtocol",
    "transient_io": "native.file.error.transientIo",
    "paid_plan_required": "native.file.error.paidPlanRequired",
    "file_changed": "native.file.error.fileChanged",
  ]

  /// Preview error codes that represent terminal domain failures and must not auto-retry.
  static let nonRetryablePreviewCodes: Set<String> = [
    "too_large",
    "file_not_found",
    "permission_denied",
    "forbidden",
    "session_archived",
    "path_not_allowed",
    "decode_error",
    "session_not_found",
    "not_a_file",
    "invalid_path",
    "unsupported_protocol",
    "paid_plan_required",
    "file_changed",
  ]

  /// Runtime and transport error codes that can surface when invoking `file/preview`.
  static let transportErrorKeys: [String: String] = [
    "machine_unavailable": "native.file.error.offline",
    "offline": "native.file.error.offline",
    "disconnected": "native.file.error.offline",
    "not_connected": "native.file.error.offline",
    "send_timeout": "native.file.error.timeout",
    "timeout": "native.file.error.timeout",
    "metadata_not_ready": "native.file.error.notReady",
    "not_ready": "native.file.error.notReady",
  ]

  static let fallbackKey = "native.file.error.read"

  /// Ordered from most specific to least specific so compound codes match before shorter tokens.
  private static let orderedErrorMatchers: [(token: String, code: String, key: String)] = [
    ("workspace_root_unavailable", "workspace_root_unavailable", "native.file.error.workspaceRootUnavailable"),
    ("unsupported_protocol", "unsupported_protocol", "native.file.error.unsupportedProtocol"),
    ("paid_plan_required", "paid_plan_required", "native.file.error.paidPlanRequired"),
    ("permission_denied", "permission_denied", "native.file.error.permissionDenied"),
    ("session_archived", "session_archived", "files.error.archived"),
    ("forbidden", "forbidden", "native.file.error.permissionDenied"),
    ("session_not_found", "session_not_found", "native.file.error.sessionNotFound"),
    ("path_not_allowed", "path_not_allowed", "native.file.error.pathNotAllowed"),
    ("machine_offline", "machine_offline", "native.file.error.offline"),
    ("file_not_found", "file_not_found", "native.file.error.notFound"),
    ("file_changed", "file_changed", "native.file.error.fileChanged"),
    ("decode_error", "decode_error", "native.file.error.decode"),
    ("invalid_path", "invalid_path", "native.file.error.invalidPath"),
    ("transient_io", "transient_io", "native.file.error.transientIo"),
    ("not_a_file", "not_a_file", "native.file.error.notAFile"),
    ("too_large", "too_large", "native.file.error.tooLarge"),
    ("machine_unavailable", "machine_unavailable", "native.file.error.offline"),
    ("not_connected", "not_connected", "native.file.error.offline"),
    ("disconnected", "disconnected", "native.file.error.offline"),
    ("offline", "offline", "native.file.error.offline"),
    ("metadata_not_ready", "metadata_not_ready", "native.file.error.notReady"),
    ("not_ready", "not_ready", "native.file.error.notReady"),
    ("send_timeout", "send_timeout", "native.file.error.timeout"),
    ("timeouterror", "timeout", "native.file.error.timeout"),
    ("timeout", "timeout", "native.file.error.timeout"),
    ("timed out", "timeout", "native.file.error.timeout"),
  ]

  static func classify(code rawCode: String) -> Classification {
    let normalized = rawCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if let key = previewErrorKeys[normalized] {
      return Classification(
        code: normalized,
        localizationKey: key,
        isRetryable: !nonRetryablePreviewCodes.contains(normalized)
      )
    }
    if let key = transportErrorKeys[normalized] {
      return Classification(code: normalized, localizationKey: key, isRetryable: true)
    }
    let diagnosticCode = DiagnosticsStore.syncCode(normalized) ?? "unknown"
    return Classification(code: diagnosticCode, localizationKey: fallbackKey, isRetryable: true)
  }

  static func classify(error: Error) -> Classification {
    let nsError = error as NSError
    if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut {
      return Classification(code: "timeout", localizationKey: "native.file.error.timeout", isRetryable: true)
    }
    let haystack = "\(error.localizedDescription) \(String(describing: error))".lowercased()
    for matcher in orderedErrorMatchers where AutoRefreshClassifier.containsToken(matcher.token, in: haystack) {
      return Classification(
        code: matcher.code,
        localizationKey: matcher.key,
        isRetryable: !nonRetryablePreviewCodes.contains(matcher.code)
      )
    }
    return Classification(
      code: "unknown",
      localizationKey: fallbackKey,
      isRetryable: AutoRefreshClassifier.isRetryable(error)
    )
  }

  static func message(for classification: Classification, bundle: Bundle = .lody) -> String {
    String(localized: String.LocalizationValue(classification.localizationKey), bundle: bundle)
  }

  static func message(forCode code: String, bundle: Bundle = .lody) -> String {
    message(for: classify(code: code), bundle: bundle)
  }

  static func message(forError error: Error, bundle: Bundle = .lody) -> String {
    message(for: classify(error: error), bundle: bundle)
  }

  /// Records structured file-preview failure metadata without logging file paths or contents.
  static func recordFailure(
    sessionId: String,
    stage: FileReadFailureStage,
    code: String,
    store: DiagnosticsStore = .shared
  ) {
    var fields: [String: String] = [
      "stage": stage.rawValue,
      "fileErrorCode": DiagnosticsStore.syncCode(code) ?? "unknown",
    ]
    if !sessionId.isEmpty {
      fields["session"] = DiagnosticsStore.correlation(sessionId)
    }
    store.record("file-preview", "read_failed", fields: fields)
  }
}
