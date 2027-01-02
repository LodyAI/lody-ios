import LodyCore
import SwiftUI
import UIKit

private struct E2EERecoveryView: View {
  @ObservedObject var model: E2EERecoveryModel
  let open: (E2EERecoveryDraft.Action) -> Void
  @State private var showsMore = false
  @State private var showsOthers = false

  var body: some View {
    Form {
      if let notice = model.notice {
        Section {
          Label(notice.text, systemImage: notice.style == .success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundColor(notice.style == .success ? .green : notice.style == .warning ? .orange : .red)
            .font(.footnote)
            .accessibilityIdentifier("e2ee-recovery-status-banner")
        }
      }
      if !model.canManageVault {
        Section {
          Text(String(localized: "e2ee.recovery.manageElsewhere", bundle: .lody))
            .accessibilityIdentifier("e2ee-recovery-manage-elsewhere")
        }
      }
      if model.canOpenWorkspace { workspaceSection } else { restoreSection }
      if let error = model.loadError {
        Section {
          Text(error).font(.footnote).foregroundColor(.red)
            .accessibilityIdentifier("e2ee-recovery-load-error")
          button(String(localized: "common.retry", bundle: .lody), id: "e2ee-recovery-retry-button") { Task { await model.load() } }
        }
      }
      if let plan = model.plan {
        if model.canManageVault && plan.replacing {
          replacingSection.disabled(model.loadError != nil)
        }
        methodsSection(plan).disabled(model.loadError != nil)
        othersSection
      } else if model.loadError == nil {
        Section { ProgressView().frame(maxWidth: .infinity, minHeight: 44) }
      }
    }
    .onReceive(NotificationCenter.default.publisher(for: .lodyE2EESessionStoreDidChange).receive(on: RunLoop.main)) { _ in
      Task { await model.refreshAccess() }
    }
  }

  private var workspaceSection: some View {
    Section {
      if let status = model.status {
        statusLabel(status)
          .frame(minHeight: 44)
          .accessibilityElement(children: .combine)
          .accessibilityIdentifier("e2ee-recovery-workspace-status")
        if model.canManageVault, status != .backedUp, model.plan?.replacing == false {
          Button { open(.backUp) } label: {
            Text(String(localized: "e2ee.recovery.backUpButton", bundle: .lody)).fontWeight(.semibold).frame(maxWidth: .infinity)
          }
          .buttonStyle(LodyProminentButtonStyle())
          .disabled(model.loadError != nil)
          .accessibilityIdentifier("e2ee-recovery-back-up-button")
        }
      }
    } header: {
      Text(String(localized: "e2ee.recovery.workspaceHeader", bundle: .lody))
    } footer: {
      Text(String(localized: "e2ee.recovery.workspaceFooter", bundle: .lody))
    }
  }

  private var restoreSection: some View {
    Section {
      Label(String(localized: "e2ee.recovery.cannotOpenWorkspace", bundle: .lody), systemImage: "lock.fill")
        .frame(minHeight: 44)
        .accessibilityIdentifier("e2ee-recovery-locked")
      Button { open(.restore) } label: {
        Text(String(localized: "e2ee.recovery.restoreTitle", bundle: .lody)).fontWeight(.semibold).frame(maxWidth: .infinity)
      }
      .buttonStyle(LodyProminentButtonStyle())
      .accessibilityIdentifier("e2ee-recovery-restore-button")
    } header: {
      Text(String(localized: "e2ee.recovery.workspaceHeader", bundle: .lody))
    } footer: {
      Text(String(localized: "e2ee.recovery.importFooter", bundle: .lody))
    }
  }

  private var replacingSection: some View {
    Section {
      button(E2EERecoveryDraft.Action.continueReplacement.title, id: "e2ee-recovery-continue-replace-button") { open(.continueReplacement) }
      button(String(localized: "e2ee.recovery.abandonReplaceButton", bundle: .lody), id: "e2ee-recovery-abandon-replace-button", role: .destructive) {
        Task { await model.abandonReplacement() }
      }
      .disabled(model.isAbandoning)
    } footer: {
      Text(String(localized: "e2ee.recovery.replacingFooter", bundle: .lody))
    }
    .disabled(!model.canOpenWorkspace)
  }

  private func methodsSection(_ plan: RuntimeContract.E2eeRecoveryVaultPlan) -> some View {
    Section {
      ForEach(RecoveryAuthMethod.allCases) { method in methodRow(method, plan: plan) }
      if model.canChangeMethods || !model.events.isEmpty {
        DisclosureGroup(isExpanded: $showsMore) {
          if model.canChangeMethods { moreActions(plan) }
          if !model.events.isEmpty { recentEvents }
        } label: {
          Text(String(localized: "e2ee.recovery.moreLabel", bundle: .lody))
            .frame(minHeight: 44)
            .accessibilityIdentifier("e2ee-recovery-more")
        }
      }
    } header: {
      Text(String(localized: "e2ee.recovery.methodsHeader", bundle: .lody))
    } footer: {
      Text(String(localized: "e2ee.recovery.methodsFooter", bundle: .lody))
    }
  }

  private func methodRow(_ method: RecoveryAuthMethod, plan: RuntimeContract.E2eeRecoveryVaultPlan) -> some View {
    let unsupported = method == .passkey && plan.passkeySupported != true
    return HStack {
      Label(method.title, systemImage: method.symbol)
      Spacer()
      if model.isSet(method) == false, model.canChangeMethods, !unsupported {
        Button(String(localized: "e2ee.recovery.addMethodButton", bundle: .lody)) { open(method.addAction) }
          .buttonStyle(.borderless)
          .frame(minWidth: 44, minHeight: 44)
          .accessibilityLabel("\(String(localized: "e2ee.recovery.addMethodButton", bundle: .lody)), \(method.title)")
          .accessibilityIdentifier("e2ee-recovery-add-\(method.rawValue)")
      } else {
        Text(methodValue(method, unsupported: unsupported))
          .foregroundColor(.secondary)
          .accessibilityIdentifier("e2ee-recovery-method-\(method.rawValue)")
      }
    }
    .frame(minHeight: 44)
  }

  private func methodValue(_ method: RecoveryAuthMethod, unsupported: Bool) -> String {
    switch model.isSet(method) {
    case true?: return String(localized: "e2ee.recovery.methodSet", bundle: .lody)
    case nil: return E2EEBackupStatus.unconfirmed.title
    case false? where unsupported: return String(localized: "e2ee.recovery.methodUnsupported", bundle: .lody)
    case false?: return String(localized: "e2ee.recovery.methodNotSet", bundle: .lody)
    }
  }

  @ViewBuilder
  private func moreActions(_ plan: RuntimeContract.E2eeRecoveryVaultPlan) -> some View {
    if plan.passkeySupported == true, model.isSet(.passkey) != false {
      button(String(localized: "e2ee.recovery.addAnotherPasskey", bundle: .lody), id: "e2ee-recovery-more-add-passkey") { open(.addPasskey) }
    }
    if model.isSet(.passkey) != false {
      button(E2EERecoveryDraft.Action.managePasskeys.title, id: "e2ee-recovery-more-remove-passkey") { open(.managePasskeys) }
    }
    if plan.hasPassword {
      button(String(localized: "e2ee.recovery.changePassword", bundle: .lody), id: "e2ee-recovery-more-change-password") { open(.setPassword) }
      button(E2EERecoveryDraft.Action.removePassword.title, id: "e2ee-recovery-more-remove-password") { open(.removePassword) }
    }
    button(E2EERecoveryDraft.Action.replace.title, id: "e2ee-recovery-more-replace") { open(.replace) }
  }

  @ViewBuilder
  private var recentEvents: some View {
    Text(String(localized: "e2ee.recovery.securityEventsHeader", bundle: .lody)).font(.footnote).foregroundColor(.secondary)
    ForEach(Array(model.events.enumerated()), id: \.offset) { _, event in
      HStack {
        Text(title(of: event.kind))
        Spacer()
        Text(Date(timeIntervalSince1970: Double(event.occurredAt) / 1000), style: .relative).foregroundColor(.secondary)
      }
      .font(.footnote)
    }
  }

  @ViewBuilder
  private var othersSection: some View {
    let others = model.otherWorkspaces
    if !others.isEmpty {
      Section {
        DisclosureGroup(isExpanded: $showsOthers) {
          ForEach(others, id: \.workspace.workspaceId) { other in
            VStack(alignment: .leading, spacing: 2) {
              Text(other.workspace.name)
              statusLabel(other.status).font(.footnote)
            }
            .frame(minHeight: 44)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("e2ee-recovery-other-\(other.workspace.workspaceId)")
          }
        } label: {
          Text(E2EEBackupStatus.summary(others.map(\.status)))
            .frame(minHeight: 44)
            .accessibilityIdentifier("e2ee-recovery-others-summary")
        }
      } header: {
        Text(String(localized: "e2ee.recovery.othersHeader", bundle: .lody))
      } footer: {
        if others.contains(where: { $0.status != .backedUp }) {
          Text(String(localized: "e2ee.recovery.othersFooter", bundle: .lody))
        }
      }
    }
  }

  @ViewBuilder
  private func statusLabel(_ status: E2EEBackupStatus) -> some View {
    switch status {
    case .backedUp: Label(status.title, systemImage: "checkmark.circle.fill").foregroundColor(.green)
    case .unconfirmed: Label(status.title, systemImage: "questionmark.circle").foregroundColor(.secondary)
    case .notBackedUp: Label(status.title, systemImage: "exclamationmark.circle").foregroundColor(.orange)
    }
  }

  private func button(_ title: String, id: String, role: ButtonRole? = nil, action: @escaping () -> Void) -> some View {
    Button(role: role, action: action) {
      Text(title).frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
    .accessibilityIdentifier(id)
  }

  private func title(of kind: RuntimeContract.E2eeSecurityEventSummaryKind) -> String {
    switch kind {
    case .personalDeviceRecovered: return String(localized: "e2ee.recovery.eventRecovered", bundle: .lody)
    case .vaultReplacementReserved: return String(localized: "e2ee.recovery.eventReplaceReserved", bundle: .lody)
    case .vaultReplacementFinished: return String(localized: "e2ee.recovery.eventReplaceFinished", bundle: .lody)
    }
  }
}

private extension RecoveryAuthMethod {
  var addAction: E2EERecoveryDraft.Action {
    switch self {
    case .passkey: return .addPasskey
    case .password: return .setPassword
    case .file: return .saveFile
    }
  }
}

/// The user's personal recovery backup. It opens with a passkey, a recovery password or a recovery
/// file; restoring also reads the `.lodykey.json` files earlier versions wrote at creation.
@MainActor
final class E2EERecoveryController: UIViewController {
  private let model: E2EERecoveryModel
  private let previewMode: Bool

  init(workspaceId: String? = nil, preview: E2EERecoveryPreview.Scenario? = nil, previewBackend: DataRuntimeBackendKind = .webview) {
    previewMode = preview != nil
    if let preview {
      model = E2EERecoveryPreview(preview).makeModel(backend: previewBackend)
    } else {
      model = E2EERecoveryModel.live(workspaceId: workspaceId)
    }
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.recovery.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    lodyEmbed(UIHostingController(rootView: E2EERecoveryView(model: model, open: { [weak self] in self?.open($0) })))
    Task { [model] in await model.load() }
  }

  private func open(_ action: E2EERecoveryDraft.Action) {
    guard model.canManageVault else { return }
    if action == .restore, !previewMode, let workspaceId = model.workspaceId {
      return E2EELostAccessController.present(workspaceId: workspaceId)
    }
    LodyShell.shared.presentNative(
      E2EERecoveryActionController(model: model.makeAction(action), previewMode: previewMode),
      title: action.title
    )
  }
}

extension UIViewController {
  /// Fills this controller with a SwiftUI page that draws on its background.
  func lodyEmbed<Content: View>(_ hosting: UIHostingController<Content>) {
    hosting.view.backgroundColor = .clear
    hosting.view.translatesAutoresizingMaskIntoConstraints = false
    addChild(hosting)
    view.addSubview(hosting.view)
    NSLayoutConstraint.activate([
      hosting.view.topAnchor.constraint(equalTo: view.topAnchor),
      hosting.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      hosting.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      hosting.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    hosting.didMove(toParent: self)
  }
}
