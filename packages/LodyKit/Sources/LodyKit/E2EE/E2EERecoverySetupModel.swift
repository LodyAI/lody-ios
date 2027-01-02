import Combine
import LodyCore
import UIKit

/// Recovery right after an encrypted workspace is created. A later workspace joins the account's
/// existing backup.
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
  /// Settings has to finish replacing the account's backup first.
  var isReplacing: Bool { recovery.plan?.replacing == true }
  /// Nothing this phone can use opens the account's backup.
  var hasNoMethod: Bool { action.map { $0.draft.opensBackup && $0.draft.openMethods.isEmpty } ?? false }

  /// This phone's runtime makes a backup but cannot add to one.
  var cannotAdd: Bool { recovery.usesRust && action?.draft.opensBackup == true }

  func load() async {
    guard !isLoading else { return }
    isLoading = true
    await prepare?()
    await recovery.load()
    isLoading = false
  }

  var methods: [RecoveryAuthMethod] {
    guard let draft = action?.draft else { return [] }
    if draft.opensBackup { return draft.openMethods }
    // A failure after the upload would leave a backup whose file nobody has.
    return recovery.usesRust ? draft.newMethods.filter { $0 != .file } : draft.newMethods
  }

  var method: RecoveryAuthMethod? {
    guard let draft = action?.draft else { return nil }
    return draft.opensBackup ? draft.openMethod : draft.newMethod
  }

  /// Starts from an empty form, so nothing typed for one way is used by another.
  func pick(_ method: RecoveryAuthMethod) {
    guard action?.isBusy == false, methods.contains(method) else { return }
    start(with: method)
  }

  /// A failed attempt may still have created the backup, and then the next one has to use it.
  private func followPlan() {
    guard action?.isBusy != true else { return }
    guard let plan = recovery.plan, recovery.loadError == nil else { action = nil; return }
    if !plan.replacing, recovery.status == .backedUp { return finish(.backedUp) }
    if plan.replacing { action = nil; return }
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
    next.chooseFile = { [weak self, weak next] chosen in
      guard let self, let presenter else { return }
      picker?.choose(from: presenter, completion: { [weak self, weak next] file in
        guard let next, self?.action === next else { return }
        chosen(file)
        guard next.canSubmit else {
          return next.setError(String(localized: "e2ee.recovery.error.invalidInput", bundle: .lody))
        }
        Task { await next.submit() }
      }, onError: { [weak next] in next?.setError($0) })
    }
    next.close = { [weak self, weak next] in
      guard let self, let next, action === next, let notice = recovery.notice else { return }
      guard notice.style == .success else { return next.setError(notice.text) }
      finish(.backedUp)
    }
    if let error = action?.error, method == self.method { next.setError(error) }
    action = next
  }

  func skip() {
    guard action?.isBusy != true else { return }
    finish(.skipped)
  }

  private func finish(_ outcome: Outcome) {
    let completion = onFinish
    onFinish = nil
    completion?(outcome)
  }
}
