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
  }

  static let workspaceId = "ws-e2ee-preview"
  private var plan: RuntimeContract.E2eeRecoveryVaultPlan
  private var opened: Bool

  init(_ scenario: Scenario) {
    let hasVault = scenario != .empty
    opened = scenario != .locked
    plan = RuntimeContract.E2eeRecoveryVaultPlan(
      hasVault: hasVault,
      replacing: false,
      hasPassword: hasVault,
      hasFile: false,
      passkeyCount: 0,
      passkeyUnconfirmed: false,
      passkeySupported: true,
      workspaces: [
        .init(workspaceId: Self.workspaceId, name: "Design Team", covered: opened, backedUp: false),
        .init(workspaceId: "ws-research", name: "Research", covered: false, backedUp: hasVault),
        .init(workspaceId: "ws-family", name: "Family", covered: false, backedUp: hasVault),
        .init(workspaceId: "ws-side", name: "Side Project", covered: false, backedUp: false),
      ]
    )
  }

  func makeModel() -> E2EERecoveryModel {
    E2EERecoveryModel(workspaceId: Self.workspaceId, canOpen: { self.opened }, perform: { try await self.perform($0) })
  }

  private func perform(_ params: RuntimeContract.E2eeRecoveryParams) async throws -> RuntimeContract.E2eeRecoveryResult {
    var result = RuntimeContract.E2eeRecoveryResult(ok: true)
    switch params.operation {
    case .vaultPlan:
      result.vaultPlan = plan
    case .vaultSetup:
      if !plan.hasVault {
        plan.hasVault = true
        plan.hasPassword = params.method == .password
        plan.passkeyCount = params.method == .passkey ? 1 : 0
        if params.method == .file { addFile(to: &result) }
      }
      plan.workspaces[0].backedUp = true
    case .vaultRestore:
      opened = true
    case .vaultAddPasskey:
      plan.passkeyCount += 1
    case .vaultSetPassword:
      plan.hasPassword = true
    case .vaultRemovePassword:
      guard plan.hasFile || plan.passkeyCount > 0 else { return .init(ok: false, errorCode: "e2ee_recovery_last_method") }
      plan.hasPassword = false
    case .vaultSaveFile:
      addFile(to: &result)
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

  private func addFile(to result: inout RuntimeContract.E2eeRecoveryResult) {
    plan.hasFile = true
    result.fileBase64 = Data("preview".utf8).base64EncodedString()
    result.fileName = "lody-recovery-preview.lody-recovery"
  }
}
