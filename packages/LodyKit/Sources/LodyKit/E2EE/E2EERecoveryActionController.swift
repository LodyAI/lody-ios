import Combine
import LodyCore
import SwiftUI
import UIKit

/// One recovery action from asking to its result. A recovery file it produces stays here until it
/// is saved, because the file cannot be produced a second time.
@MainActor
final class E2EERecoveryActionModel: ObservableObject {
  @Published var draft: E2EERecoveryDraft
  @Published private(set) var isBusy = false
  @Published private(set) var error: String?
  @Published private(set) var passkeys: [RuntimeContract.E2eeRecoveryPasskeySummary]?
  @Published private(set) var unsavedFile: E2EERecoveryDraft.File?

  var chooseFile: (@MainActor (@escaping @MainActor (E2EERecoveryDraft.File) -> Void) -> Void)?
  var saveFile: (@MainActor (E2EERecoveryDraft.File, @escaping @MainActor (Bool) -> Void) -> Void)?
  var close: (@MainActor () -> Void)?

  private let workspaceId: String?
  private let perform: E2EERecoveryModel.Perform
  private let finished: @MainActor (E2EERecoveryModel.Notice?) -> Void
  /// What to report once the file is saved.
  private var outcome: E2EERecoveryModel.Notice?

  init(
    draft: E2EERecoveryDraft,
    workspaceId: String?,
    perform: @escaping E2EERecoveryModel.Perform,
    finished: @escaping @MainActor (E2EERecoveryModel.Notice?) -> Void
  ) {
    self.draft = draft
    self.workspaceId = workspaceId
    self.perform = perform
    self.finished = finished
  }

  /// Closing now would lose a recovery file that is being made or is not saved yet.
  var holdsFile: Bool {
    unsavedFile != nil || (isBusy && (draft.action == .saveFile || draft.settingUp == .file))
  }

  func pickFile() {
    chooseFile?({ [weak self] file in
      self?.draft.openFile = file
      self?.error = nil
    })
  }

  func submit() async {
    guard draft.canSubmit else { return }
    await run(draft.request(workspaceId: workspaceId)) { [self] result in
      if draft.action == .managePasskeys, result.ok {
        passkeys = result.passkeys ?? []
        return
      }
      let failure = result.ok ? nil : E2EERecoveryMessage.text(code: result.errorCode)
      if let base64 = result.fileBase64, let data = Data(base64Encoded: base64) {
        unsavedFile = E2EERecoveryDraft.File(name: result.fileName ?? "lody-recovery.lody-recovery", data: data)
        outcome = result.ok
          ? E2EERecoveryModel.Notice(text: draft.action.success)
          : failure.map { E2EERecoveryModel.Notice(text: $0, isError: true) }
      } else if result.ok {
        finish(E2EERecoveryModel.Notice(text: draft.action.success))
      } else {
        error = failure
      }
    }
  }

  /// Uses the method just given on this page to open the list.
  func remove(_ passkey: RuntimeContract.E2eeRecoveryPasskeySummary) async {
    var params = draft.request(workspaceId: workspaceId)
    params.operation = .vaultRemovePasskey
    params.entryId = passkey.entryId
    await run(params) { [self] result in
      if result.ok {
        finish(E2EERecoveryModel.Notice(text: String(localized: "e2ee.recovery.passkeyRemoved", bundle: .lody)))
      } else {
        error = E2EERecoveryMessage.text(code: result.errorCode)
      }
    }
  }

  func saveUnsavedFile() {
    guard let unsavedFile else { return }
    saveFile?(unsavedFile) { [weak self] saved in
      guard saved, let self else { return }
      self.unsavedFile = nil
      self.finish(self.outcome)
    }
  }

  private func run(
    _ params: RuntimeContract.E2eeRecoveryParams,
    then: @MainActor (RuntimeContract.E2eeRecoveryResult) -> Void
  ) async {
    guard !isBusy else { return }
    isBusy = true
    error = nil
    defer { isBusy = false }
    do {
      then(try await perform(params))
    } catch {
      self.error = E2EERecoveryMessage.text(for: error)
    }
  }

  private func finish(_ notice: E2EERecoveryModel.Notice?) {
    finished(notice)
    close?()
  }
}

extension E2EERecoveryDraft.Action {
  var title: String {
    switch self {
    case .backUp: return String(localized: "e2ee.recovery.backUpTitle", bundle: .lody)
    case .restore: return String(localized: "e2ee.recovery.restoreTitle", bundle: .lody)
    case .addPasskey: return String(localized: "e2ee.recovery.addPasskeyButton", bundle: .lody)
    case .managePasskeys: return String(localized: "e2ee.recovery.removePasskeyTitle", bundle: .lody)
    case .setPassword: return String(localized: "e2ee.recovery.setPasswordTitle", bundle: .lody)
    case .removePassword: return String(localized: "e2ee.recovery.removePasswordTitle", bundle: .lody)
    case .saveFile: return String(localized: "e2ee.recovery.createFileTitle", bundle: .lody)
    case .replace: return String(localized: "e2ee.recovery.replaceButton", bundle: .lody)
    case .continueReplacement: return String(localized: "e2ee.recovery.continueReplaceButton", bundle: .lody)
    }
  }

  var submitTitle: String {
    switch self {
    case .backUp: return String(localized: "e2ee.recovery.backUpButton", bundle: .lody)
    case .restore: return String(localized: "e2ee.recovery.restoreButton", bundle: .lody)
    case .managePasskeys: return String(localized: "e2ee.recovery.continueButton", bundle: .lody)
    case .addPasskey, .setPassword, .removePassword, .saveFile, .replace, .continueReplacement: return title
    }
  }

  var explanation: String? {
    switch self {
    case .backUp, .restore, .managePasskeys: return nil
    case .addPasskey, .setPassword: return String(localized: "e2ee.recovery.addMethodBody", bundle: .lody)
    case .removePassword: return String(localized: "e2ee.recovery.removePasswordBody", bundle: .lody)
    case .saveFile: return String(localized: "e2ee.recovery.fileBody", bundle: .lody)
    case .replace, .continueReplacement: return String(localized: "e2ee.recovery.replaceFooter", bundle: .lody)
    }
  }

  var success: String {
    switch self {
    case .backUp: return String(localized: "e2ee.recovery.vaultSetupSuccess", bundle: .lody)
    case .restore: return String(localized: "e2ee.recovery.restoreSuccess", bundle: .lody)
    case .addPasskey, .managePasskeys: return String(localized: "e2ee.recovery.passkeyAdded", bundle: .lody)
    case .setPassword: return String(localized: "e2ee.recovery.passwordSaved", bundle: .lody)
    case .removePassword: return String(localized: "e2ee.recovery.passwordRemoved", bundle: .lody)
    case .saveFile: return String(localized: "e2ee.recovery.fileSaved", bundle: .lody)
    case .replace, .continueReplacement: return String(localized: "e2ee.recovery.replaceSuccess", bundle: .lody)
    }
  }
}

private struct E2EERecoveryActionView: View {
  @ObservedObject var model: E2EERecoveryActionModel
  @State private var removing: RuntimeContract.E2eeRecoveryPasskeySummary?

  var body: some View {
    Form {
      if let file = model.unsavedFile {
        unsaved(file)
      } else if let passkeys = model.passkeys {
        list(passkeys)
      } else {
        fields
      }
    }
    .disabled(model.isBusy)
    .alert(
      String(localized: "e2ee.recovery.removePasskeyTitle", bundle: .lody),
      isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
      presenting: removing
    ) { passkey in
      Button(String(localized: "common.cancel", bundle: .lody), role: .cancel) {}
      Button(String(localized: "e2ee.recovery.removePasskeyButton", bundle: .lody), role: .destructive) {
        Task { await model.remove(passkey) }
      }
    } message: { passkey in
      Text(String.localizedStringWithFormat(String(localized: "e2ee.recovery.removePasskeyBody", bundle: .lody), passkey.label))
    }
  }

  private func unsaved(_ file: E2EERecoveryDraft.File) -> some View {
    Section {
      Label(file.name, systemImage: RecoveryAuthMethod.file.symbol)
        .accessibilityIdentifier("e2ee-recovery-unsaved-file")
      primaryButton(String(localized: "e2ee.recovery.saveFileButton", bundle: .lody), id: "e2ee-recovery-save-file-button", enabled: true) {
        model.saveUnsavedFile()
      }
    } footer: {
      Text(String(localized: "e2ee.recovery.fileBody", bundle: .lody))
    }
  }

  @ViewBuilder
  private func list(_ passkeys: [RuntimeContract.E2eeRecoveryPasskeySummary]) -> some View {
    Section {
      if passkeys.isEmpty {
        Text(String(localized: "e2ee.recovery.methodNotSet", bundle: .lody)).foregroundColor(.secondary)
      }
      ForEach(passkeys, id: \.entryId) { passkey in
        HStack {
          Text(passkey.label)
          Spacer()
          Button(String(localized: "e2ee.recovery.removePasskeyButton", bundle: .lody), role: .destructive) { removing = passkey }
            .frame(minWidth: 44, minHeight: 44)
            .buttonStyle(.borderless)
        }
      }
    }
    errorSection
  }

  @ViewBuilder
  private var fields: some View {
    if let explanation = model.draft.action.explanation {
      Section { Text(explanation).font(.subheadline) }
    }
    if model.draft.opensBackup { openSection }
    if model.draft.settingUp != nil { setUpSection }
    if model.draft.action == .replace || model.draft.action == .continueReplacement {
      Section {
        Toggle(String(localized: "e2ee.recovery.replaceCompromisedToggle", bundle: .lody), isOn: $model.draft.compromised)
      } footer: {
        Text(String(localized: "e2ee.recovery.replaceCompromisedFooter", bundle: .lody))
      }
    }
    errorSection
    Section {
      primaryButton(model.draft.action.submitTitle, id: "e2ee-recovery-submit-button", enabled: model.draft.canSubmit) {
        Task { await model.submit() }
      }
    }
  }

  private var openSection: some View {
    Section {
      if model.draft.openMethods.isEmpty {
        Text(String(localized: "e2ee.recovery.noUsableMethod", bundle: .lody)).foregroundColor(.secondary)
      }
      ForEach(model.draft.openMethods) { method in
        choice(method, selected: model.draft.openMethod == method, id: "e2ee-recovery-open-\(method.rawValue)") {
          model.draft.openMethod = method
        }
      }
      if model.draft.openMethod == .file {
        Button { model.pickFile() } label: {
          Text(model.draft.openFile?.name ?? String(localized: "e2ee.recovery.pickFileButton", bundle: .lody))
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .accessibilityIdentifier("e2ee-recovery-pick-button")
      }
      if model.draft.asksForPassword {
        SecureField(
          model.draft.action == .setPassword
            ? String(localized: "e2ee.recovery.currentPassword", bundle: .lody)
            : String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
          text: $model.draft.openPassword
        )
        .textContentType(.password)
        .frame(minHeight: 44)
        .accessibilityIdentifier("e2ee-recovery-open-password")
      }
    } header: {
      Text(String(localized: "e2ee.recovery.openHeader", bundle: .lody))
    }
  }

  private var setUpSection: some View {
    Section {
      if model.draft.action == .backUp || model.draft.action == .replace {
        ForEach(model.draft.newMethods) { method in
          choice(method, selected: model.draft.newMethod == method, id: "e2ee-recovery-new-\(method.rawValue)") {
            model.draft.newMethod = method
          }
        }
      }
      if model.draft.settingUp == .passkey {
        TextField(String(localized: "e2ee.recovery.passkeyLabelPlaceholder", bundle: .lody), text: $model.draft.passkeyLabel)
          .frame(minHeight: 44)
          .accessibilityIdentifier("e2ee-recovery-passkey-label")
      }
      if model.draft.settingUp == .password {
        SecureField(String(localized: "e2ee.recovery.newPassword", bundle: .lody), text: $model.draft.newPassword)
          .textContentType(.newPassword)
          .frame(minHeight: 44)
          .accessibilityIdentifier("e2ee-recovery-new-password-field")
        SecureField(String(localized: "e2ee.create.confirmPasswordPlaceholder", bundle: .lody), text: $model.draft.confirmPassword)
          .textContentType(.newPassword)
          .frame(minHeight: 44)
          .accessibilityIdentifier("e2ee-recovery-confirm-password-field")
      }
    } header: {
      Text(String(localized: "e2ee.recovery.setUpHeader", bundle: .lody))
    } footer: {
      if model.draft.passwordMismatch {
        Text(String(localized: "e2ee.create.passwordMismatch", bundle: .lody)).foregroundColor(.red)
      } else if model.draft.settingUp == .password {
        Text(String(localized: "e2ee.recovery.passwordHint", bundle: .lody))
      } else if model.draft.settingUp == .file {
        Text(String(localized: "e2ee.recovery.fileBody", bundle: .lody))
      }
    }
  }

  @ViewBuilder
  private var errorSection: some View {
    if let error = model.error {
      Section {
        Text(error).font(.footnote).foregroundColor(.red).accessibilityIdentifier("e2ee-recovery-action-error")
      }
    }
  }

  private func choice(_ method: RecoveryAuthMethod, selected: Bool, id: String, select: @escaping () -> Void) -> some View {
    Button(action: select) {
      HStack {
        Label(method.title, systemImage: method.symbol).foregroundColor(.primary)
        Spacer()
        if selected { Image(systemName: "checkmark").foregroundColor(.accentColor) }
      }
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier(id)
  }

  private func primaryButton(_ title: String, id: String, enabled: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 8) {
        if model.isBusy { ProgressView() }
        Text(title).fontWeight(.semibold)
      }
      .frame(maxWidth: .infinity)
    }
    .buttonStyle(LodyProminentButtonStyle())
    .disabled(!enabled || model.isBusy)
    .listRowInsets(EdgeInsets())
    .listRowBackground(Color.clear)
    .accessibilityIdentifier(id)
  }
}

@MainActor
final class E2EERecoveryActionController: UIViewController {
  private let model: E2EERecoveryActionModel
  private let files: E2EERecoveryFiles
  private var changes: AnyCancellable?
  private var closeItems: [UIBarButtonItem]?

  init(model: E2EERecoveryActionModel, previewMode: Bool) {
    self.model = model
    files = E2EERecoveryFiles(previewMode: previewMode)
    super.init(nibName: nil, bundle: nil)
    title = model.draft.action.title
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    lodyEmbed(UIHostingController(rootView: E2EERecoveryActionView(model: model)))
    model.chooseFile = { [weak self] completion in
      guard let self else { return }
      self.files.choose(from: self, completion: completion)
    }
    model.saveFile = { [weak self] file, completion in
      guard let self else { return }
      self.files.save(file, from: self, completion: completion)
    }
    model.close = { [weak self] in LodyShell.shared.close(from: self) }
    changes = model.objectWillChange.receive(on: RunLoop.main).sink { [weak self] _ in
      MainActor.assumeIsolated { self?.updateClosing() }
    }
  }

  private func updateClosing() {
    let held = model.holdsFile
    navigationController?.isModalInPresentation = held
    guard let page = parent?.navigationItem else { return }
    if held, closeItems == nil {
      closeItems = page.rightBarButtonItems ?? []
      page.rightBarButtonItems = []
    } else if !held, let items = closeItems {
      closeItems = nil
      page.rightBarButtonItems = items
    }
  }
}
