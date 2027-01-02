import Combine
import LodyCore
import SwiftUI
import UIKit

/// The sheet of a phone that cannot open a workspace and has no other device to let it in.
@MainActor
final class E2EELostAccessController: UIViewController, LodyPageCloseInterceptor {
  let model: E2EELostAccessModel
  private let picker: E2EERecoveryFilePicker
  private let previewMode: Bool
  private var changes: AnyCancellable?
  private lazy var backItem = LodyFormController.barButton(
    symbol: "chevron.backward", label: String(localized: "common.back", bundle: .lody)
  ) { [weak self] in self?.model.back() }

  init(workspaceId: String) {
    model = E2EELostAccessModel(workspaceId: workspaceId, workspace: E2EEGuide.workspace(workspaceId), service: .live)
    picker = E2EERecoveryFilePicker(previewMode: false)
    previewMode = false
    super.init(nibName: nil, bundle: nil)
  }

  init(preview: E2EELostAccessModel) {
    model = preview
    picker = E2EERecoveryFilePicker(previewMode: true)
    previewMode = true
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// `previous` is the page it takes the place of, in the same sheet.
  static func present(workspaceId: String, replacing previous: UIViewController? = nil) {
    LodyShell.shared.presentNative(
      E2EELostAccessController(workspaceId: workspaceId),
      title: String(localized: "e2ee.recovery.title", bundle: .lody),
      replacing: previous?.parent as? LodyPageController
    )
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGround
    lodyEmbed(UIHostingController(rootView: E2EELostAccessView(model: model, actions: .init(
      useDevice: { [weak self] in
        guard let self else { return }
        let id = model.workspaceId
        leave { E2EEPairingController.presentJoin(workspaceId: id) }
      },
      open: { [weak self] id in
        if self?.previewMode == false { CatalogSession.shared.selectWorkspace(id) }
        self?.leave()
      },
      removeLostDevice: { [weak self] in
        guard let self else { return }
        let id = model.workspaceId, preview = previewMode
        leave {
          LodyShell.shared.presentNative(
            E2EESecuritySettingsController(workspaceId: id, previewMode: preview),
            title: String(localized: "e2ee.security.title", bundle: .lody)
          )
        }
      },
      createWorkspace: { [weak self] in self?.leave { CreateWorkspaceController.present() } },
      deleteWorkspace: { [weak self] in self?.deleteWorkspace() },
      close: { [weak self] in self?.leave() }
    ))))
    model.chooseFile = { [weak self] completion in
      guard let self else { return }
      picker.choose(from: self, completion: completion, onError: { [weak self] in self?.model.setError($0) })
    }
    changes = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
      MainActor.assumeIsolated { self?.syncChrome() }
    }
    Task { [model] in await model.load() }
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    syncChrome()
  }

  func lodyPageShouldDismiss() -> Bool { model.opening == nil }

  private func syncChrome() {
    let page = parent ?? self
    let items = model.canGoBack ? [backItem] : []
    if page.navigationItem.leftBarButtonItems ?? [] != items {
      page.navigationItem.setLeftBarButtonItems(items, animated: true)
    }
    // A restore goes on without the page, which would then never say what it came to.
    let locked = model.opening != nil
    isModalInPresentation = locked
    parent?.isModalInPresentation = locked
    navigationController?.isModalInPresentation = locked
  }

  private func leave(then next: (@MainActor () -> Void)? = nil) {
    view.endEditing(true)
    let sheet = navigationController ?? self
    sheet.presentingViewController?.dismiss(animated: true) { next?() }
  }

  private func deleteWorkspace() {
    let id = model.workspaceId, service = WorkspaceEditorService.live
    guard !previewMode, !model.isCheckingDeletion else { return }
    model.isCheckingDeletion = true
    Task { @MainActor [weak self, model] in
      let access = await service.loadAccess(id)
      model.isCheckingDeletion = false
      guard let self, viewIfLoaded?.window != nil else { return }
      guard let access else { return model.setError(E2EEGuide.text("e2ee.away.unknownRole.text", model.workspace)) }
      guard access.canShowDelete else {
        model.setError(E2EEGuide.text("e2ee.away.locked.ownerOnly", model.workspace))
        return await model.readTeam()
      }
      DeleteWorkspaceConfirmController.present(
        target: .init(workspaceId: id, name: model.workspace, encrypted: true),
        policy: access.deletePolicy, service: service, from: self,
        onConfirmed: { [weak self] in self?.leave() }
      )
    }
  }
}

/// The same page without an account. `scenario` is the person's place in the workspace, or what a
/// restore comes to.
@MainActor
enum E2EELostAccessPreview {
  static func make(scenario: String) -> UIViewController {
    let recovery = E2EERecoveryPreview(.locked)
    let people = [
      WorkspaceTeamMember(
        id: "m-me", userId: "me", name: "Lin", email: "lin@example.test", image: nil,
        role: scenario == "member" ? "member" : "owner"
      ),
      WorkspaceTeamMember(id: "m-ada", userId: "ada", name: "Ada", email: "ada@example.test", image: nil, role: "owner"),
      WorkspaceTeamMember(id: "m-sam", userId: "sam", name: "Sam", email: "sam@example.test", image: nil, role: "admin"),
    ]
    let alone = scenario != "member" && scenario != "owner"
    let outcome: RuntimeContract.E2eeRecoveryRestoredWorkspaceOutcome = switch scenario {
    case "waiting": .awaitingKeys
    case "missing": .notBackedUp
    case "failed": .failed
    default: .restored
    }
    let model = E2EELostAccessModel(
      workspaceId: E2EERecoveryPreview.workspaceId, workspace: "Acme",
      service: .init(
        perform: { params in
          guard params.operation == .vaultRestore else { return try await recovery.perform(params) }
          try await Task.sleep(nanoseconds: 900_000_000)
          if params.method == .password, params.password?.hasPrefix("wrong") == true {
            return .init(ok: false, errorCode: "e2ee_recovery_authentication")
          }
          return .init(ok: outcome == .restored, restoreOutcomes: [
            .init(workspaceId: E2EERecoveryPreview.workspaceId, name: "Acme", outcome: outcome),
            .init(workspaceId: "ws-research", name: "Research", outcome: outcome == .failed ? .failed : .restored),
            .init(workspaceId: "ws-side", name: "Side Project", outcome: .notBackedUp),
          ])
        },
        team: { _ in WorkspaceTeam(members: alone ? [people[0]] : people, invitations: []) },
        userId: { "me" },
        isUnlocked: { _ in false },
        isAwaitingKeys: { _ in false },
        requestUnlock: { _ in },
        isChecking: { _ in false }
      )
    )
    return E2EELostAccessController(preview: model)
  }
}
