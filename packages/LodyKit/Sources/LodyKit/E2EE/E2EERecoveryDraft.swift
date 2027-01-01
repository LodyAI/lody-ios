import Foundation
import LodyCore

/// A way to open the recovery backup, in the order the app offers them.
enum RecoveryAuthMethod: String, CaseIterable, Identifiable {
  case passkey
  case password
  case file

  var id: String { rawValue }

  var title: String {
    switch self {
    case .passkey: return String(localized: "e2ee.recovery.methodPasskey", bundle: .lody)
    case .password: return String(localized: "e2ee.recovery.methodPassword", bundle: .lody)
    case .file: return String(localized: "e2ee.recovery.methodFile", bundle: .lody)
    }
  }

  var symbol: String {
    switch self {
    case .passkey: return "person.badge.key"
    case .password: return "ellipsis.rectangle"
    case .file: return "doc"
    }
  }

  var contract: RuntimeContract.E2eeRecoveryParamsMethod {
    switch self {
    case .passkey: return .passkey
    case .password: return .password
    case .file: return .file
    }
  }
}

/// Whether a workspace can be recovered, as far as this device knows.
enum E2EEBackupStatus: CaseIterable {
  case backedUp
  case unconfirmed
  case notBackedUp

  /// The plan calls a workspace backed up only when this device tested its backup and the
  /// workspace's ledger still accepts it. Otherwise another device may have backed it up, unless
  /// the ledger shows that nothing can restore it.
  init(_ workspace: RuntimeContract.E2eeRecoveryVaultWorkspaceStatus?, in plan: RuntimeContract.E2eeRecoveryVaultPlan) {
    if !plan.hasVault || workspace?.backupMissing == true {
      self = .notBackedUp
    } else if workspace?.backedUp == true {
      self = .backedUp
    } else {
      self = .unconfirmed
    }
  }

  var title: String {
    switch self {
    case .backedUp: return String(localized: "e2ee.recovery.workspaceBackedUp", bundle: .lody)
    case .unconfirmed: return String(localized: "e2ee.recovery.workspaceUnverified", bundle: .lody)
    case .notBackedUp: return String(localized: "e2ee.recovery.workspaceNotBackedUp", bundle: .lody)
    }
  }

  /// "2 backed up · 1 not confirmed on this device", leaving out statuses nothing has.
  static func summary(_ statuses: [E2EEBackupStatus]) -> String {
    allCases.compactMap { status in
      let count = statuses.filter { $0 == status }.count
      return count == 0 ? nil : String.localizedStringWithFormat(status.countFormat, count)
    }
    .joined(separator: " · ")
  }

  private var countFormat: String {
    switch self {
    case .backedUp: return String(localized: "e2ee.recovery.countBackedUp", bundle: .lody)
    case .unconfirmed: return String(localized: "e2ee.recovery.countUnconfirmed", bundle: .lody)
    case .notBackedUp: return String(localized: "e2ee.recovery.countNotBackedUp", bundle: .lody)
    }
  }
}

/// Everything one recovery action asks for. Each action has its own draft, so nothing typed for
/// one is ever used by another.
struct E2EERecoveryDraft {
  enum Action: String, Identifiable {
    case backUp
    case restore
    case addPasskey
    case managePasskeys
    case setPassword
    case removePassword
    case saveFile
    case replace
    case continueReplacement

    var id: String { rawValue }
  }

  struct File: Equatable {
    var name: String
    var data: Data
  }

  static let passwordLength = 12

  let action: Action
  /// The ways this device can open the existing backup.
  let openMethods: [RecoveryAuthMethod]
  /// The ways this device can set up for a new backup.
  let newMethods: [RecoveryAuthMethod]
  /// The action opens the existing backup, rather than creating one.
  let opensBackup: Bool
  var openMethod: RecoveryAuthMethod?
  var openPassword = ""
  var openFile: File?
  var newMethod: RecoveryAuthMethod
  var newPassword = ""
  var confirmPassword = ""
  var passkeyLabel: String
  var compromised = false

  init(action: Action, plan: RuntimeContract.E2eeRecoveryVaultPlan?, deviceName: String) {
    self.action = action
    passkeyLabel = deviceName
    opensBackup = action != .replace && !(action == .backUp && plan?.hasVault != true)
    let passkeySupported = plan?.passkeySupported == true
    newMethods = RecoveryAuthMethod.allCases.filter { $0 != .passkey || passkeySupported }
    newMethod = newMethods[0]
    openMethods = RecoveryAuthMethod.allCases.filter { method in
      // The plan lists the current backup's methods. A replacement under way has its own.
      if action == .continueReplacement { return method != .passkey || passkeySupported }
      switch method {
      case .passkey: return passkeySupported && plan.map { $0.passkeyCount > 0 || $0.passkeyUnconfirmed == true } == true
      case .password: return plan.map(\.hasPassword) ?? true
      // A file saved when the workspace was created works without the account's backup.
      case .file: return action == .restore || plan?.hasFile == true
      }
    }
    openMethod = openMethods.first
  }

  /// The method this action sets up, when it needs something from the user.
  var settingUp: RecoveryAuthMethod? {
    switch action {
    case .addPasskey: return .passkey
    case .setPassword: return .password
    case .replace: return newMethod
    case .backUp: return opensBackup ? nil : newMethod
    case .restore, .managePasskeys, .removePassword, .saveFile, .continueReplacement: return nil
    }
  }

  /// How many system passkey sheets the action shows, so the user can expect them. Setting up a
  /// passkey creates it and then proves it opens the backup; opening the backup with a passkey
  /// first adds one more.
  var passkeyConfirmations: Int? {
    guard settingUp == .passkey else { return nil }
    return opensBackup && openMethod == .passkey ? 3 : 2
  }

  /// A `.lodykey.json` file, which earlier versions wrote when a workspace was created, is locked
  /// with a password.
  var fileNeedsPassword: Bool {
    guard openMethod == .file, let openFile,
          let bundle = try? JSONSerialization.jsonObject(with: openFile.data) as? [String: Any] else { return false }
    return (bundle["v"] as? Int) == 2 && (bundle["kind"] as? String) == "lody-e2ee-recovery-bundle"
  }

  var asksForPassword: Bool { openMethod == .password || fileNeedsPassword }

  var passwordMismatch: Bool {
    settingUp == .password && !confirmPassword.isEmpty && newPassword != confirmPassword
  }

  var canSubmit: Bool {
    (!opensBackup || canOpen) && canSetUp
  }

  private var canOpen: Bool {
    guard let openMethod else { return false }
    if openMethod == .file, openFile == nil { return false }
    return !asksForPassword || !openPassword.isEmpty
  }

  private var canSetUp: Bool {
    switch settingUp {
    case .passkey:
      return !passkeyLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .password:
      // Counted the way the backup counts it.
      return newPassword.precomposedStringWithCanonicalMapping.unicodeScalars.count >= Self.passwordLength
        && newPassword == confirmPassword
    case .file, nil:
      return true
    }
  }

  func request(workspaceId: String?) -> RuntimeContract.E2eeRecoveryParams {
    var params = RuntimeContract.E2eeRecoveryParams(operation: operation, workspaceId: workspaceId)
    if opensBackup {
      params.method = openMethod?.contract
      if openMethod == .file { params.fileBase64 = openFile?.data.base64EncodedString() }
      if asksForPassword { params.password = openPassword }
    } else {
      params.method = newMethod.contract
    }
    if settingUp == .passkey { params.passkeyLabel = passkeyLabel }
    if settingUp == .password {
      if opensBackup {
        params.newPassword = newPassword
      } else {
        params.password = newPassword
      }
    }
    if action == .replace || action == .continueReplacement { params.compromised = compromised }
    return params
  }

  private var operation: RuntimeContract.E2eeRecoveryParamsOperation {
    switch action {
    case .backUp: return .vaultSetup
    case .restore: return .vaultRestore
    case .addPasskey: return .vaultAddPasskey
    case .managePasskeys: return .vaultListPasskeys
    case .setPassword: return .vaultSetPassword
    case .removePassword: return .vaultRemovePassword
    case .saveFile: return .vaultSaveFile
    case .replace: return .vaultReplace
    case .continueReplacement: return .vaultContinueReplacement
    }
  }
}
