import Combine
import LodyCore
import UIKit

/// Recovery right after an encrypted workspace was created: choose a way, save it, test it, or put
/// it off. The account's first backup is made here; a later workspace joins the one it has.
@MainActor
final class E2EERecoverySetupModel: ObservableObject {
  let workspaceName: String
  /// The way the person chose, until they try it. Nil until the backup was read.
  @Published private(set) var action: E2EERecoveryActionModel?

  /// The workspace is backed up and the backup was tested.
  var onDone: (@MainActor () -> Void)?
  var chooseFile: (@MainActor (E2EERecoveryActionModel) -> Void)?
  /// Runs before the backup is read: the new workspace has to open first.
  var prepare: (@MainActor () async -> Void)?
  @Published private var isLoading = false

  private let recovery: E2EERecoveryModel
  private var changes: Set<AnyCancellable> = []

  init(workspaceName: String, recovery: E2EERecoveryModel) {
    self.workspaceName = workspaceName
    self.recovery = recovery
    recovery.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &changes)
    recovery.$plan.receive(on: RunLoop.main).sink { [weak self] _ in
      MainActor.assumeIsolated { self?.followPlan() }
    }.store(in: &changes)
  }

  var loadError: String? { recovery.plan == nil && !isLoading ? recovery.loadError : nil }
  /// Another replacement has to finish in Settings first.
  var isReplacing: Bool { recovery.plan?.replacing == true }
  /// Nothing this phone can use opens the account's backup.
  var hasNoMethod: Bool { action.map { $0.draft.opensBackup && $0.draft.openMethods.isEmpty } ?? false }

  /// This phone's runtime makes a backup but cannot add to one.
  var cannotAdd: Bool {
    recovery.plan?.hasVault == true && !recovery.canAddToBackup && action?.hasPendingSaveFile != true
  }

  func load() async {
    guard !isLoading else { return }
    isLoading = true
    await prepare?()
    await recovery.load()
    isLoading = false
  }

  var methods: [RecoveryAuthMethod] {
    guard let draft = action?.draft else { return [] }
    return draft.opensBackup ? draft.openMethods : draft.newMethods
  }

  var method: RecoveryAuthMethod? {
    guard let draft = action?.draft else { return nil }
    return draft.opensBackup ? draft.openMethod : draft.newMethod
  }

  /// Starts from an empty form, so nothing typed for one way is used by another.
  func pick(_ method: RecoveryAuthMethod) {
    guard action?.isBusy != true else { return }
    start(with: method)
  }

  /// A failed attempt may still have created the backup, and then the next one has to use it.
  private func followPlan() {
    guard let plan = recovery.plan, !plan.replacing, action?.isBusy != true else { return }
    // The backup may exist already, but without its file nothing opens it.
    if action?.hasPendingSaveFile == true { return }
    if recovery.status == .backedUp, action != nil { return finish() }
    if action?.draft.opensBackup != plan.hasVault { start(with: method) }
  }

  private func start(with method: RecoveryAuthMethod?) {
    let next = recovery.makeAction(.backUp)
    if let method {
      if next.draft.opensBackup {
        if next.draft.openMethods.contains(method) { next.draft.openMethod = method }
      } else if next.draft.newMethods.contains(method) {
        next.draft.newMethod = method
      }
    }
    next.chooseFile = { [weak self, weak next] _ in
      if let next { self?.chooseFile?(next) }
    }
    next.close = { [weak self, weak next] in
      guard let self else { return }
      if let notice = recovery.notice, notice.style != .success { next?.setError(notice.text) } else { finish() }
    }
    if let error = action?.error, method == self.method { next.setError(error) }
    action = next
  }

  private func finish() {
    onDone?()
    onDone = nil
  }
}
