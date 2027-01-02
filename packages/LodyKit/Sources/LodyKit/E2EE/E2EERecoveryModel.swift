import Foundation
import LodyCore
import UIKit

extension DataRuntimeBackendKind {
  var canManageRecoveryVault: Bool {
    switch self {
    case .webview, .rust: true
    }
  }
}

extension DataRuntime {
  /// Recovery work gets its full contract deadline. Passkey work adds up to three system
  /// prompts (unlock, register, prove), each of which waits for a person for up to 120 s, and a
  /// new recovery file adds the time to save it.
  func performRecovery(
    _ params: RuntimeContract.E2eeRecoveryParams,
    saveRecoveryFile: @MainActor (RuntimeContract.E2eeSaveFileParams) async -> RuntimeContract.E2eeSaveFileResult = {
      await E2EERecoveryFileSaver.shared.execute($0)
    }
  ) async throws -> RuntimeContract.E2eeRecoveryResult {
    typealias Call = RuntimeContract.Calls.E2eeRecovery
    let usesPasskey = params.method == .passkey || params.operation == .vaultAddPasskey
    let prompts = usesPasskey ? 3 * RuntimeContract.HostCalls.E2eePasskey.timeout : 0
    let createsBackup = params.operation == .vaultSetup || params.operation == .vaultReplace
    let makesFile = params.operation == .vaultSaveFile || (createsBackup && params.method == .file && params.fileBase64 == nil)
    let saving = makesFile ? RuntimeContract.HostCalls.E2eeSaveFile.timeout : 0
    // Other workspaces come back with the same backup, one after another.
    let encrypted = AuthSession.shared.snapshot.account?.workspaces.filter { $0.resolvedMode == .e2ee }.count ?? 0
    let others = params.includeOthers == true ? max(0, encrypted - 1) : 0
    let result = try await performE2EE(Call.self, params, timeout: Call.timeout + prompts + saving + 30 * Double(others))
    if result.ok, let dataBase64 = result.recoveryFileB64, !dataBase64.isEmpty {
      let fileName = result.fileName.flatMap { $0.isEmpty ? nil : $0 } ?? "lody-recovery.lodyrecovery"
      let saved = await saveRecoveryFile(.init(fileName: fileName, dataBase64: dataBase64))
      if !saved.ok {
        return RuntimeContract.E2eeRecoveryResult(
          ok: false,
          workspaceId: result.workspaceId,
          genesisHash: result.genesisHash,
          vaultId: result.vaultId,
          recoveryFileB64: dataBase64,
          fileName: fileName,
          errorCode: saved.errorCode ?? "e2ee_recovery_file_failed",
          vaultPlan: result.vaultPlan,
          restoredWorkspaceIds: result.restoredWorkspaceIds,
          backedUpWorkspaceIds: result.backedUpWorkspaceIds
        )
      }
    }
    return result
  }
}

/// What the recovery page shows: this workspace, the ways to open the backup they share, and the
/// account's other encrypted workspaces.
@MainActor
final class E2EERecoveryModel: ObservableObject {
  typealias Perform = @MainActor (RuntimeContract.E2eeRecoveryParams) async throws -> RuntimeContract.E2eeRecoveryResult

  struct Notice: Equatable {
    enum Style { case success, warning, error }
    var text: String
    var style: Style = .success
  }

  @Published private(set) var plan: RuntimeContract.E2eeRecoveryVaultPlan?
  @Published private(set) var events: [RuntimeContract.E2eeSecurityEventSummary] = []
  @Published private(set) var canOpenWorkspace: Bool
  @Published private(set) var isAbandoning = false
  @Published private(set) var loadError: String?
  @Published private(set) var notice: Notice?

  let workspaceId: String?
  private let backend: @MainActor () -> DataRuntimeBackendKind
  var canManageVault: Bool { backend().canManageRecoveryVault }
  /// The Rust runtime only makes a first backup.
  var canAddToBackup: Bool { backend() == .webview }
  private let perform: Perform
  private let canOpen: @MainActor () -> Bool
  /// Setup and Home consume the plan alone; only the full Recovery page reads security events.
  var onPlanRead: (@MainActor () -> Void)?
  private var needsReload = false
  private var reading: Task<Void, Never>?

  init(
    workspaceId: String?, backend: @escaping @MainActor () -> DataRuntimeBackendKind = { .webview },
    canOpen: @escaping @MainActor () -> Bool, perform: @escaping Perform
  ) {
    self.backend = backend
    self.workspaceId = workspaceId
    self.canOpen = canOpen
    self.perform = perform
    canOpenWorkspace = canOpen()
  }

  static func live(workspaceId: String?, forSetup: Bool = false) -> E2EERecoveryModel {
    let userId = AuthSession.shared.snapshot.account?.user.id
    let generation = LocalStore.shared.generation
    @MainActor func current() -> Bool {
      guard let userId, AuthSession.shared.snapshot.account?.user.id == userId,
            LocalStore.shared.generation == generation else { return false }
      guard forSetup else { return true }
      let state = SessionSource.live.state
      return state.userId == userId && state.workspaceId == workspaceId && state.workspace?.resolvedMode == .e2ee
        && E2EESessionStore.shared.isUnlocked(state.workspaceId)
    }
    return E2EERecoveryModel(
      workspaceId: workspaceId,
      backend: { DataRuntime.current?.backendKind ?? DataRuntime.resolvedDefaultBackendKind() },
      canOpen: {
        guard let workspaceId, current() else { return false }
        return E2EESessionStore.shared.isUnlocked(workspaceId)
      },
      perform: { params in
        guard current() else { throw DataRuntime.notReady }
        let runtime = try DataRuntime.requireCurrent(workspace: forSetup ? workspaceId : nil, user: userId)
        let revision = runtime.generation
        @MainActor func stillCurrent() -> Bool {
          current() && runtime === DataRuntime.current && revision == runtime.generation
            && (!forSetup || runtime.workspace == workspaceId)
        }
        let result = try await runtime.performRecovery(params) { file in
          guard stillCurrent() else { return .init(ok: false, errorCode: "e2ee_workspace_locked") }
          return await E2EERecoveryFileSaver.shared.execute(file)
        }
        guard stillCurrent() else { throw DataRuntime.notReady }
        return result
      }
    )
  }

  var status: E2EEBackupStatus? {
    plan.map { plan in
      E2EEBackupStatus(plan.workspaces.first { $0.workspaceId == workspaceId }, in: plan)
    }
  }

  var otherWorkspaces: [(workspace: RuntimeContract.E2eeRecoveryVaultWorkspaceStatus, status: E2EEBackupStatus)] {
    guard let plan else { return [] }
    return plan.workspaces.filter { $0.workspaceId != workspaceId }.map { ($0, E2EEBackupStatus($0, in: plan)) }
  }

  /// `nil` when this device cannot tell whether the backup has the method.
  func isSet(_ method: RecoveryAuthMethod) -> Bool? {
    guard let plan, plan.hasVault else { return false }
    switch method {
    case .passkey:
      if plan.passkeyCount > 0 { return true }
      return plan.passkeyUnconfirmed == true ? nil : false
    case .password: return plan.hasPassword
    case .file: return plan.hasFile
    }
  }

  /// Methods change only while this phone can open the workspace and nothing is being replaced.
  var canChangeMethods: Bool {
    canManageVault && canOpenWorkspace && loadError == nil && plan?.hasVault == true && plan?.replacing == false
  }

  /// Returns once the page shows a read that started after this call.
  func load() async {
    needsReload = true
    let current = reading ?? Task { await self.readUntilCurrent() }
    reading = current
    await current.value
  }

  private func readUntilCurrent() async {
    while needsReload {
      needsReload = false
      do {
        let result = try await perform(.init(operation: .vaultPlan, workspaceId: workspaceId))
        if !result.ok {
          loadError = E2EERecoveryMessage.text(code: result.errorCode)
        } else if let plan = result.vaultPlan {
          self.plan = plan
          loadError = nil
        } else {
          loadError = E2EERecoveryMessage.text(code: "e2ee_recovery_storage")
        }
      } catch {
        loadError = E2EERecoveryMessage.text(for: error)
      }
      canOpenWorkspace = canOpen()
      if let onPlanRead {
        if !needsReload { onPlanRead() }
      } else if loadError == nil, let recent = try? await perform(.init(operation: .vaultSecurityEvents)).securityEvents {
        events = recent
      }
    }
    reading = nil
  }

  func refreshAccess() async {
    let opened = canOpen()
    guard opened != canOpenWorkspace else { return }
    canOpenWorkspace = opened
    await load()
  }

  func makeAction(_ action: E2EERecoveryDraft.Action) -> E2EERecoveryActionModel {
    notice = nil
    return E2EERecoveryActionModel(
      draft: E2EERecoveryDraft(action: action, plan: plan, deviceName: UIDevice.current.name),
      workspaceId: workspaceId,
      perform: perform,
      saveFile: { [canOpen] file in
        guard canOpen() else { return .init(ok: false, errorCode: "e2ee_workspace_locked") }
        return await E2EERecoveryFileSaver.shared.execute(file)
      },
      finished: { [weak self] notice in
        guard let self else { return }
        self.notice = notice
        self.canOpenWorkspace = self.canOpen()
        Task { await self.load() }
      }
    )
  }

  func abandonReplacement() async {
    guard canManageVault, !isAbandoning else { return }
    isAbandoning = true
    notice = nil
    defer { isAbandoning = false }
    var failure: String?
    var stopped = false
    let before = plan
    do {
      let result = try await perform(.init(operation: .vaultAbandonReplacement, workspaceId: workspaceId))
      stopped = result.ok
      failure = result.ok ? nil : E2EERecoveryMessage.text(result: result)
    } catch {
      failure = E2EERecoveryMessage.text(for: error)
    }
    await load()
    notice = stopped ? abandonedNotice(before: before) : failure.map { Notice(text: $0, style: .error) }
  }

  /// The old backup may have been turned off before the replacement stopped, so only the plan read
  /// afterwards tells which workspaces need a new one. A workspace is named only when the plan
  /// read before showed it backed up; one that never had a backup did not lose it.
  private func abandonedNotice(before: RuntimeContract.E2eeRecoveryVaultPlan?) -> Notice {
    let hadBackup = Set(before?.workspaces.filter(\.backedUp).map(\.workspaceId) ?? [])
    let lost = plan.map { plan in
      plan.workspaces.filter { hadBackup.contains($0.workspaceId) && E2EEBackupStatus($0, in: plan) == .notBackedUp }
        .map(\.name)
    } ?? []
    guard loadError == nil, !lost.isEmpty else {
      return Notice(text: String(localized: "e2ee.recovery.replaceAbandoned", bundle: .lody))
    }
    let text = String(localized: "e2ee.recovery.replaceAbandonedLost", bundle: .lody)
    return Notice(text: String(format: text, ListFormatter.localizedString(byJoining: lost)), style: .warning)
  }
}
