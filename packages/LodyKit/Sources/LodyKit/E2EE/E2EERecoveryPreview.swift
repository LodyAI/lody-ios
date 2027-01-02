import Foundation
import LodyCore

/// A scripted recovery backup for Debug and UI verification. Every action changes it the way the
/// runtime would, without keys, network or a system prompt.
@MainActor
final class E2EERecoveryPreview {
  enum Scenario: String {
    /// A backup made elsewhere: it opens with a password, and this workspace is unconfirmed.
    case existing
    case empty
    case locked
    /// A replacement that stopped after the old backup was turned off for two workspaces.
    case replacing
  }

  static let workspaceId = "ws-e2ee-preview"
  private var plan: RuntimeContract.E2eeRecoveryVaultPlan
  private var opened: Bool

  init(_ scenario: Scenario) {
    let hasVault = scenario != .empty
    opened = scenario != .locked
    plan = RuntimeContract.E2eeRecoveryVaultPlan(
      hasVault: hasVault,
      replacing: scenario == .replacing,
      hasPassword: hasVault,
      hasFile: false,
      passkeyCount: scenario == .locked ? 1 : 0,
      passkeyUnconfirmed: false,
      passkeySupported: true,
      workspaces: [
        .init(workspaceId: Self.workspaceId, name: "Design Team", covered: opened, backedUp: false),
        .init(workspaceId: "ws-research", name: "Research", covered: false, backedUp: hasVault),
        .init(workspaceId: "ws-family", name: "Family", covered: false, backedUp: hasVault),
        .init(workspaceId: "ws-side", name: "Side Project", covered: false, backedUp: false),
      ]
    )
    if scenario == .replacing { plan.workspaces[0].backupMissing = true }
  }

  func makeModel(backend: DataRuntimeBackendKind = .webview) -> E2EERecoveryModel {
    E2EERecoveryModel(workspaceId: Self.workspaceId, backend: { backend }, canOpen: { self.opened }, perform: { try await self.perform($0) })
  }

  func perform(_ params: RuntimeContract.E2eeRecoveryParams) async throws -> RuntimeContract.E2eeRecoveryResult {
    var result = RuntimeContract.E2eeRecoveryResult(ok: true)
    switch params.operation {
    case .vaultPlan:
      result.vaultPlan = plan
    case .vaultSetup, .vaultReplace, .vaultContinueReplacement:
      if !plan.hasVault || params.operation != .vaultSetup {
        plan.hasVault = true
        plan.replacing = false
        plan.hasPassword = params.method == .password
        plan.passkeyCount = params.method == .passkey ? 1 : 0
        plan.hasFile = params.method == .file
      }
      plan.workspaces[0].backedUp = true
      plan.workspaces[0].backupMissing = nil
    case .vaultAbandonReplacement:
      plan.replacing = false
      // Side Project never had a backup, so the notice does not name it.
      for index in [0, 1, 3] {
        plan.workspaces[index].backedUp = false
        plan.workspaces[index].backupMissing = true
      }
    case .vaultRestore:
      opened = true
    case .vaultAddPasskey:
      plan.passkeyCount += 1
    case .vaultSetPassword:
      plan.hasPassword = true
    case .vaultRemovePassword:
      guard plan.passkeyCount > 0 || params.method == .file else {
        return .init(ok: false, errorCode: plan.hasFile ? "e2ee_recovery_file_unproven" : "e2ee_recovery_last_method")
      }
      plan.hasPassword = false
    case .vaultSaveFile:
      plan.hasFile = true
    case .vaultListPasskeys:
      result.passkeys = (0 ..< plan.passkeyCount).map {
        RuntimeContract.E2eeRecoveryPasskeySummary(entryId: "passkey-\($0)", label: "iPhone \($0 + 1)")
      }
    case .vaultRemovePasskey:
      plan.passkeyCount -= 1
    default:
      break
    }
    return result
  }
}
