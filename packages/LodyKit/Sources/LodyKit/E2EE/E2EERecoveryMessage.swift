import Foundation
import LodyCore

/// Turns recovery and passkey error codes into text that says what to do next.
enum E2EERecoveryMessage {
  /// `nil` when there is nothing to explain: the user closed the system passkey or save sheet.
  static func text(for error: Error) -> String? {
    text(code: (error as NSError).userInfo[DataRuntime.failureCodeKey] as? String)
  }

  /// Names the workspaces that stopped a replacement.
  static func text(result: RuntimeContract.E2eeRecoveryResult) -> String? {
    guard let names = result.missingWorkspaceNames, !names.isEmpty else { return text(code: result.errorCode) }
    return String(
      format: String(localized: "e2ee.recovery.error.workspacesMissing", bundle: .lody),
      ListFormatter.localizedString(byJoining: names)
    )
  }

  static func text(code: String?) -> String? {
    switch code {
    case "e2ee_passkey_cancelled", "e2ee_recovery_file_cancelled":
      return nil
    case "e2ee_recovery_manage_elsewhere":
      return String(localized: "e2ee.recovery.manageElsewhere", bundle: .lody)
    case "e2ee_recovery_file_unreadable":
      return String(localized: "e2ee.recovery.error.fileUnreadable", bundle: .lody)
    case "e2ee_recovery_file_failed":
      return String(localized: "e2ee.recovery.error.fileNotSaved", bundle: .lody)
    case "e2ee_passkey_busy":
      return String(localized: "e2ee.recovery.error.passkeyBusy", bundle: .lody)
    case "e2ee_passkey_exists":
      return String(localized: "e2ee.recovery.error.passkeyExists", bundle: .lody)
    case "e2ee_passkey_invalid_args", "e2ee_passkey_invalid_rp":
      return String(localized: "e2ee.recovery.error.passkeyUnsupported", bundle: .lody)
    case "e2ee_passkey_failed":
      return String(localized: "e2ee.recovery.error.passkeyFailed", bundle: .lody)
    case "e2ee_recovery_prf-unavailable":
      return String(localized: "e2ee.recovery.error.passkeyCannotUnlock", bundle: .lody)
    case "e2ee_recovery_missing":
      return String(localized: "e2ee.recovery.error.methodMissing", bundle: .lody)
    case "e2ee_recovery_workspace_not_backed_up":
      return String(localized: "e2ee.recovery.error.workspaceNotInVault", bundle: .lody)
    case "e2ee_recovery_authentication", "e2ee_recovery_decrypt_failed":
      return String(localized: "e2ee.recovery.error.cannotOpen", bundle: .lody)
    case "e2ee_recovery_invalid_input", "e2ee_recovery_password_required", "e2ee_recovery_bundle_required",
         "e2ee_recovery_bundle_invalid":
      return String(localized: "e2ee.recovery.error.invalidInput", bundle: .lody)
    case "e2ee_recovery_workspace_mismatch", "e2ee_recovery_binding_mismatch":
      return String(localized: "e2ee.recovery.error.otherWorkspace", bundle: .lody)
    case "e2ee_recovery_pending":
      return String(localized: "e2ee.recovery.error.pending", bundle: .lody)
    case "e2ee_recovery_replacing":
      return String(localized: "e2ee.recovery.error.replacing", bundle: .lody)
    case "e2ee_recovery_file_exists":
      return String(localized: "e2ee.recovery.error.fileExists", bundle: .lody)
    case "e2ee_recovery_file_unproven":
      return String(localized: "e2ee.recovery.error.fileUnproven", bundle: .lody)
    case "e2ee_recovery_last_method":
      return String(localized: "e2ee.recovery.error.lastMethod", bundle: .lody)
    case "e2ee_recovery_conflict":
      return String(localized: "e2ee.recovery.error.conflict", bundle: .lody)
    case "e2ee_recovery_rollback":
      return String(localized: "e2ee.recovery.error.rollback", bundle: .lody)
    case "e2ee_workspace_locked", "e2ee_device_not_admitted", "e2ee_device_revoked", "e2ee_recovery_unauthorized",
         "e2ee_workspace_required", "e2ee_recovery_workspace_missing":
      return String(localized: "e2ee.recovery.error.workspaceLocked", bundle: .lody)
    case "timeout":
      return String(localized: "e2ee.recovery.error.timeout", bundle: .lody)
    case "e2ee_recovery_storage", "e2ee_cloud_failed", "e2ee_cloud_unavailable", "e2ee_cloud_busy", "convex_unavailable", "not_ready",
         "runtime_replaced":
      return String(localized: "e2ee.recovery.error.connection", bundle: .lody)
    case let code?:
      return String(format: String(localized: "e2ee.recovery.error.unknown", bundle: .lody), code)
    case nil:
      return String(localized: "e2ee.recovery.error.connection", bundle: .lody)
    }
  }
}
