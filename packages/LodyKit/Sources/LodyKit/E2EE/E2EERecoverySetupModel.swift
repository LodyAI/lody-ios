import Combine
import LodyCore
import UIKit

/// Creation and Home use the same setup. A later workspace joins the account's existing backup.
@MainActor
final class E2EERecoverySetupModel: ObservableObject {
  enum Outcome: Equatable, Sendable { case backedUp, skipped }

  let workspaceName: String
  /// The way the person chose, until they try it. Nil until the backup was read.
  @Published private(set) var action: E2EERecoveryActionModel?

  var onFinish: (@MainActor (Outcome) -> Void)?
  /// Runs before the backup is read: the new workspace has to open first.
  var prepare: (@MainActor () async -> Void)?
  @Published private var isLoading = false
  @Published private var checkingReplacement = false

  private let recovery: E2EERecoveryModel
  private var changes: AnyCancellable?
  private weak var presenter: UIViewController?
  private var picker: E2EERecoveryFilePicker?

  init(workspaceName: String, recovery: E2EERecoveryModel) {
    self.workspaceName = workspaceName
    self.recovery = recovery
    changes = recovery.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
    recovery.onPlanRead = { [weak self] in self?.followPlan() }
  }

  func presentFiles(from presenter: UIViewController, preview: Bool) {
    self.presenter = presenter
    picker = E2EERecoveryFilePicker(previewMode: preview)
    if !preview { E2EERecoveryFileSaver.shared.presenter = presenter }
  }

  var loadError: String? { isLoading ? nil : recovery.loadError }
  var isReplacing: Bool { !checkingReplacement && recovery.plan?.replacing == true && action?.hasPendingSaveFile != true }
  /// Nothing this phone can use opens the account's backup.
  var hasNoMethod: Bool { action.map { $0.draft.opensBackup && $0.draft.openMethods.isEmpty } ?? false }

  var replacement: E2EERecoveryDraft.Action? {
    guard !checkingReplacement, recovery.canOpenWorkspace, recovery.canManageVault, recovery.loadError == nil,
          action?.hasPendingSaveFile != true else { return nil }
    if isReplacing { return .continueReplacement }
    return recovery.canChangeMethods ? .replace : nil
  }

  func openReplacement() {
    guard let replacement, action?.isBusy != true else { return }
    start(replacement, with: nil)
  }

  func back() {
    guard action?.isBusy != true, action?.hasPendingSaveFile != true else { return }
    action = nil
    followPlan()
  }

  /// This phone's runtime makes a backup but cannot add to one.
  var cannotAdd: Bool {
    action?.draft.opensBackup == true && !recovery.canAddToBackup && action?.hasPendingSaveFile != true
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
    guard let action, action.draft.action == .backUp, !action.isBusy, !action.hasPendingSaveFile,
          methods.contains(method) else { return }
    start(.backUp, with: method)
  }

  /// A failed attempt may still have created the backup, and then the next one has to use it.
  private func followPlan() {
    checkingReplacement = false
    // The backup may exist already, but without its file nothing opens it.
    guard action?.isBusy != true, action?.hasPendingSaveFile != true else { return }
    guard let plan = recovery.plan, recovery.loadError == nil else { action = nil; return }
    if !plan.replacing, recovery.status == .backedUp { return finish(.backedUp) }
    if let action, action.draft.action == replacement { return }
    if plan.replacing { action = nil; return }
    if action?.draft.action != .backUp || action?.draft.opensBackup != plan.hasVault {
      start(.backUp, with: method)
    }
  }

  private func start(_ kind: E2EERecoveryDraft.Action, with method: RecoveryAuthMethod?) {
    let next = recovery.makeAction(kind)
    if let method {
      if next.draft.opensBackup {
        if next.draft.openMethods.contains(method) { next.draft.openMethod = method }
      } else if next.draft.newMethods.contains(method) {
        next.draft.newMethod = method
      }
    }
    next.chooseFile = { [weak self, weak next] chosen in
      guard let self, let presenter else { return }
      picker?.choose(from: presenter, completion: { [weak self, weak next] file in
        guard let next, self?.action === next else { return }
        chosen(file)
        guard kind == .backUp else { return }
        guard next.canSubmit else {
          return next.setError(String(localized: "e2ee.recovery.error.invalidInput", bundle: .lody))
        }
        Task { await next.submit() }
      }, onError: { [weak next] in next?.setError($0) })
    }
    next.close = { [weak self, weak next] in
      guard let self, let next, action === next, let notice = recovery.notice else { return }
      guard notice.style == .success else { return next.setError(notice.text) }
      if kind == .backUp { return finish(.backedUp) }
      // A replacement is account-wide. Only the refreshed plan confirms this workspace.
      checkingReplacement = true
      action = nil
    }
    if let error = action?.error, action?.draft.action == kind, method == self.method { next.setError(error) }
    action = next
  }

  func skip() {
    guard action?.isBusy != true else { return }
    action?.discardPendingSaveFile()
    finish(.skipped)
  }

  private func finish(_ outcome: Outcome) {
    let completion = onFinish
    onFinish = nil
    completion?(outcome)
  }
}
