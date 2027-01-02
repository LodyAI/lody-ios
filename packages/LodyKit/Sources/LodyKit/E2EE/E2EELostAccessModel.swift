import LodyCore
import UIKit

/// This phone cannot open a workspace and no other device is at hand. One question finds what still
/// helps: a way to recover, then the people who can help. Only an owner whom nobody can help is
/// offered to delete the workspace. Going back changes nothing.
@MainActor
final class E2EELostAccessModel: ObservableObject {
  typealias Outcome = RuntimeContract.E2eeRecoveryRestoredWorkspace

  struct Service {
    var perform: E2EERecoveryModel.Perform
    var team: @MainActor (String) async throws -> WorkspaceTeam
    var userId: @MainActor () -> String?
    var isUnlocked: @MainActor (String) -> Bool
    var isAwaitingKeys: @MainActor (String) -> Bool
    var requestUnlock: @MainActor (String) -> Void
    var isChecking: @MainActor (String) -> Bool

    static var live: Service {
      Service(
        perform: { try await DataRuntime.requireCurrent().performRecovery($0) },
        team: { id in try await AuthSession.shared.team { try await $0.team(token: $1, workspaceId: id) } },
        userId: { AuthSession.shared.snapshot.account?.user.id },
        isUnlocked: { E2EESessionStore.shared.isUnlocked($0) },
        isAwaitingKeys: { E2EESessionStore.shared.state(for: $0)?.kind == .awaitingKeys },
        requestUnlock: { E2EESessionStore.shared.requestUnlock(workspaceId: $0) },
        isChecking: { E2EESessionStore.shared.refreshingWorkspaceIds.contains($0) }
      )
    }
  }

  enum Step: Equatable { case ask, password, restored, help, locked }

  /// Where the restore of this workspace stands.
  enum Standing { case opened, waiting, notIncluded, failed }

  let workspaceId: String
  let workspace: String
  @Published private(set) var trail: [Step] = [.ask]
  /// The ways to recover show at once, so none of them moves under a finger.
  @Published private(set) var isReady = false
  @Published private(set) var loadError: String?
  @Published private(set) var opening: RecoveryAuthMethod?
  @Published private(set) var error: String?
  @Published private(set) var outcomes: [Outcome] = []
  @Published private(set) var standing: Standing?
  @Published private(set) var isReadingTeam = false
  /// Whether the person may delete the workspace is being read again.
  @Published var isCheckingDeletion = false
  @Published var password = "" {
    didSet { if password != oldValue { error = nil } }
  }

  var chooseFile: (@MainActor (@escaping @MainActor (E2EERecoveryDraft.File) -> Void) -> Void)?

  private let service: Service
  private var plan: RuntimeContract.E2eeRecoveryVaultPlan?
  private var team: WorkspaceTeam?
  /// A file that its own password locks. Nil while the password is the recovery password.
  private var file: E2EERecoveryDraft.File?

  init(workspaceId: String, workspace: String, service: Service) {
    self.workspaceId = workspaceId
    self.workspace = workspace
    self.service = service
  }

  var step: Step { trail.last ?? .ask }
  /// Once this workspace opens here, there is nothing to go back to.
  var canGoBack: Bool { trail.count > 1 && opening == nil && standing != .opened }
  var isChecking: Bool { service.isChecking(workspaceId) }

  // MARK: What is left

  func load() async {
    isReady = false
    loadError = nil
    async let members: Void = readTeam()
    do {
      let result = try await service.perform(.init(operation: .vaultPlan, workspaceId: workspaceId))
      plan = result.vaultPlan
      if plan == nil { loadError = E2EERecoveryMessage.text(code: result.errorCode ?? "e2ee_recovery_storage") }
    } catch {
      loadError = E2EERecoveryMessage.text(for: error) ?? E2EERecoveryMessage.text(code: nil)
    }
    isReady = true
    await members
  }

  /// A file saved when a workspace was created works without the account's backup, so a file is
  /// always offered.
  var methods: [RecoveryAuthMethod] { draft(nil).openMethods }

  var needsPasskeyElsewhere: Bool {
    guard let plan, plan.hasVault, plan.passkeySupported != true else { return false }
    return !plan.hasPassword && !plan.hasFile
  }

  // MARK: Restoring

  func choose(_ method: RecoveryAuthMethod) {
    guard opening == nil else { return }
    error = nil
    file = nil
    switch method {
    case .passkey: Task { await restore(.passkey) }
    case .password: go(.password)
    case .file:
      chooseFile? { [weak self] picked in
        guard let self else { return }
        file = picked
        if draft(.file).fileNeedsPassword { go(.password) } else { Task { await self.restore(.file) } }
      }
    }
  }

  func submitPassword() async {
    guard step == .password, opening == nil, !password.isEmpty else { return }
    let length = password.precomposedStringWithCanonicalMapping.unicodeScalars.count
    if file == nil, length < E2EERecoveryDraft.passwordLength {
      error = E2EEGuide.text("e2ee.away.typed.invalid")
      return
    }
    await restore(file == nil ? .password : .file)
  }

  func setError(_ message: String) { error = message }

  private func draft(_ method: RecoveryAuthMethod?) -> E2EERecoveryDraft {
    var draft = E2EERecoveryDraft(action: .restore, plan: plan, deviceName: "")
    draft.openMethod = method
    draft.openFile = file
    draft.openPassword = password
    return draft
  }

  private func restore(_ method: RecoveryAuthMethod) async {
    guard opening == nil else { return }
    opening = method
    error = nil
    defer {
      opening = nil
      // The workspace may have opened during the attempt, however the attempt itself ended.
      sync()
    }
    var params = draft(method).request(workspaceId: workspaceId)
    params.includeOthers = true
    do {
      let result = try await service.perform(params)
      if let outcomes = result.restoreOutcomes, !outcomes.isEmpty {
        show(outcomes)
      } else if result.ok {
        // The Rust runtime reports no outcomes; only the workspace's state says that a key is missing.
        show([own(service.isAwaitingKeys(workspaceId) ? .awaitingKeys : .restored)])
      } else if result.errorCode == "e2ee_recovery_workspace_not_backed_up" {
        show([own(.notBackedUp)])
      } else {
        fail(result.errorCode, E2EERecoveryMessage.text(result: result))
      }
    } catch {
      fail((error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, E2EERecoveryMessage.text(for: error))
    }
  }

  /// `message` is nil when the person closed the system prompt, which is a choice.
  private func fail(_ code: String?, _ message: String?) {
    let refused = code == "e2ee_recovery_authentication" || code == "e2ee_recovery_decrypt_failed"
    error = refused && step == .password ? E2EEGuide.text("e2ee.away.typed.wrong") : message
    if step != .password { file = nil }
  }

  private func own(_ outcome: RuntimeContract.E2eeRecoveryRestoredWorkspaceOutcome) -> Outcome {
    .init(workspaceId: workspaceId, name: workspace, outcome: outcome)
  }

  /// Attempts add up: a retry leaves out what already opened, and a backup that lacks a workspace
  /// says nothing about one that has it. So each workspace keeps the furthest it got.
  private func add(_ results: [Outcome]) {
    let order: [RuntimeContract.E2eeRecoveryRestoredWorkspaceOutcome] = [.notBackedUp, .failed, .awaitingKeys, .restored]
    func progress(_ item: Outcome) -> Int { order.firstIndex(of: item.outcome) ?? 0 }
    for result in results {
      if let index = outcomes.firstIndex(where: { $0.workspaceId == result.workspaceId }) {
        if progress(result) >= progress(outcomes[index]) { outcomes[index] = result }
      } else {
        outcomes.append(result)
      }
    }
  }

  private func show(_ results: [Outcome]) {
    add(results)
    password = ""
    file = nil
    switch outcomes.first(where: { $0.workspaceId == workspaceId })?.outcome {
    case .restored: standing = .opened
    case .awaitingKeys: standing = service.isUnlocked(workspaceId) ? .opened : .waiting
    case .notBackedUp: standing = .notIncluded
    case .failed, nil: standing = .failed
    }
    trail = [.ask, .restored]
  }

  /// The workspace may open meanwhile: its key arrives, or another device lets this phone in.
  func sync() {
    guard opening == nil, standing != .opened, service.isUnlocked(workspaceId) else { return }
    error = nil
    password = ""
    file = nil
    outcomes = [own(.restored)] + outcomes.filter { $0.workspaceId != workspaceId }
    standing = .opened
    trail = [.restored]
  }

  func checkAgain() { service.requestUnlock(workspaceId) }

  /// Going back from the other ways shows again what came back so far.
  func tryAgain() { trail = [.restored, .ask] }

  // MARK: People

  var me: WorkspaceTeamMember? { service.userId().flatMap { team?.me($0) } }
  var others: [WorkspaceTeamMember] { team?.members.filter { $0.userId != service.userId() } ?? [] }
  /// Nobody can invite an owner who is alone.
  var helpStep: Step { me?.isOwner == true && others.isEmpty ? .locked : .help }

  func readTeam() async {
    guard !isReadingTeam else { return }
    isReadingTeam = true
    if let next = try? await service.team(workspaceId) { team = next }
    isReadingTeam = false
  }

  // MARK: Steps

  func showHelp() { go(helpStep) }

  func go(_ step: Step) {
    error = nil
    guard self.step != step else { return }
    trail.append(step)
  }

  func back() {
    guard canGoBack else { return }
    error = nil
    password = ""
    file = nil
    trail.removeLast()
  }
}
