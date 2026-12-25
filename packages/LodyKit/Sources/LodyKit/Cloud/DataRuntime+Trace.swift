import Foundation
import LodyCore

extension DataRuntime {
  func recordSessionTrace(_ value: RuntimeContract.SessionTraceEvent) {
    var fields = ["session": DiagnosticsStore.correlation(value.sessionId)]
    if let stage = value.stage { fields["readStage"] = stage.rawValue }
    if let status = value.status { fields["syncStatus"] = status }
    if let code = value.code { fields["syncCode"] = code }
    if let age = Self.whole(value.ageMs) { fields["ageMs"] = age }
    if let attempts = Self.whole(value.attempts) { fields["attempts"] = attempts }
    Self.appendErrorFields(
      to: &fields,
      failureKind: value.failureKind,
      errorSource: value.errorSource,
      errorStage: value.errorStage,
      errorOp: value.errorOp,
      originalCode: value.originalCode,
      httpStatus: value.httpStatus,
      retryable: value.retryable,
      errorName: value.errorName,
      errorDetail: value.errorDetail
    )
    let store = DiagnosticsStore.shared
    switch value.event {
    case .retry: store.record("session-sync", "read_retry", fields: fields)
    case .slow: store.record("session-sync", "read_slow", fields: fields)
    case .stalled: store.record("session-sync", "read_stalled", fields: fields)
    case .status: store.record("session-sync", "session_status", fields: fields)
    case .resume: store.record("session-sync", "session_resume", fields: fields)
    }
  }

  func recordRuntime(_ event: StaticString, phase: String, reason: String, extra: [String: String] = [:]) {
    let fields = extra.merging(["runtimePhase": phase, "runtimeReason": reason, "generation": String(generation)]) { _, new in new }
    DiagnosticsStore.shared.record("session-sync", event, fields: fields)
  }

  func recordRuntimeDiagnostic(_ value: RuntimeContract.DiagnosticEvent) {
    if value.stage == "streams_quality" {
      DiagnosticsStore.shared.recordStreamsQuality(route: value.stream, code: value.code)
      return
    }
    if value.stage == "e2ee_open" {
      guard let code = value.code, code.hasPrefix("ms_") else { return }
      DiagnosticsStore.shared.record("e2ee", "workspace_open", fields: [
        "openStage": value.stream, "elapsedMs": String(code.dropFirst(3)),
      ])
      return
    }
    let tracked: Set<String> = [
      "repo_storage_backend",
      "repo_storage_fallback",
      "repo_storage_error",
      "repo_room_error",
      "repo_room_persistence_error",
      "repo_room_disconnected",
      "repo_room_recovered",
      "repo_open_failed",
      "network_ingress",
      "e2ee_rpc_prepare",
      "e2ee_rpc_grant",
      "e2ee_rpc_channel",
      "e2ee_rpc_send",
      "e2ee_rpc_reply",
    ]
    guard tracked.contains(value.stage) else { return }
    let streamKind: String
    switch value.stream {
    case "meta", "workspace", "session", "repo", "roost", "other":
      streamKind = value.stream
    default:
      streamKind = "machine"
    }
    var fields: [String: String] = [
      "diagnosticStage": value.stage,
      "streamKind": streamKind,
      "generation": String(generation),
    ]
    if value.stage == "network_ingress", let code = value.code, code.hasPrefix("kb_"),
       let kb = Int(code.dropFirst(3)), kb > 0 {
      fields["responseBytes"] = String(kb * 1024)
    } else if value.stage.hasPrefix("e2ee_rpc_"), let code = value.code, code.hasPrefix("ms_"),
              let elapsed = Int(code.dropFirst(3)), elapsed >= 0 {
      fields["elapsedMs"] = String(elapsed)
    } else if let code = value.code, DiagnosticsStore.syncCode(code) == code {
      fields["syncCode"] = code
    }
    Self.appendErrorFields(
      to: &fields,
      failureKind: value.failureKind,
      errorSource: value.errorSource,
      errorStage: value.errorStage,
      errorOp: value.errorOp,
      originalCode: value.originalCode,
      httpStatus: value.httpStatus,
      retryable: value.retryable,
      errorName: value.errorName,
      errorDetail: value.errorDetail
    )
    DiagnosticsStore.shared.record("runtime", "runtime_diagnostic", fields: fields)
  }

  private static func appendErrorFields(
    to fields: inout [String: String],
    failureKind: String?,
    errorSource: String?,
    errorStage: String?,
    errorOp: String?,
    originalCode: String?,
    httpStatus: Int?,
    retryable: Bool?,
    errorName: String?,
    errorDetail: String?
  ) {
    if let failureKind { fields["failureKind"] = failureKind }
    if let errorSource { fields["errorSource"] = errorSource }
    if let errorStage { fields["errorStage"] = errorStage }
    if let errorOp { fields["errorOp"] = errorOp }
    if let originalCode { fields["originalCode"] = originalCode }
    if let httpStatus { fields["httpStatus"] = String(httpStatus) }
    if let retryable { fields["retryable"] = retryable ? "true" : "false" }
    if let errorName { fields["errorName"] = errorName }
    if let errorDetail { fields["errorDetail"] = errorDetail }
  }

  private static func whole(_ value: Double?) -> String? {
    guard let value, value.isFinite, abs(value) < 1e12 else { return nil }
    return String(Int(value))
  }
}
