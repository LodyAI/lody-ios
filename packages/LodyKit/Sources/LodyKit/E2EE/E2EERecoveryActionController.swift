import Combine
import LodyCore
import SwiftUI
import UIKit

/// One recovery action from asking to its result. A recovery file it makes is saved by
/// `E2EERecoveryFileSaver` while the runtime waits, so it never passes through here.
@MainActor
final class E2EERecoveryActionModel: ObservableObject {
  @Published var draft: E2EERecoveryDraft
  @Published private(set) var isBusy = false
  @Published private(set) var error: String?
  /// Counts passwords, files and passkeys that did not open the backup, so the page gives feedback
  /// once for each.
  @Published private(set) var refusals = 0
  @Published private(set) var passkeys: [RuntimeContract.E2eeRecoveryPasskeySummary]?

  var chooseFile: (@MainActor (@escaping @MainActor (E2EERecoveryDraft.File) -> Void) -> Void)?
  var close: (@MainActor () -> Void)?

  private let workspaceId: String?
  private let perform: E2EERecoveryModel.Perform
  private let saveFile: @MainActor (RuntimeContract.E2eeSaveFileParams) async -> RuntimeContract.E2eeSaveFileResult
  private let finished: @MainActor (E2EERecoveryModel.Notice?) -> Void
  @Published private var pendingSaveFile: RuntimeContract.E2eeSaveFileParams?

  var hasPendingSaveFile: Bool { pendingSaveFile != nil }
  var canSubmit: Bool { hasPendingSaveFile || draft.canSubmit }

  func discardPendingSaveFile() {
    pendingSaveFile = nil
  }

  init(
    draft: E2EERecoveryDraft,
    workspaceId: String?,
    perform: @escaping E2EERecoveryModel.Perform,
    saveFile: @escaping @MainActor (RuntimeContract.E2eeSaveFileParams) async -> RuntimeContract.E2eeSaveFileResult = {
      await E2EERecoveryFileSaver.shared.execute($0)
    },
    finished: @escaping @MainActor (E2EERecoveryModel.Notice?) -> Void
  ) {
    self.draft = draft
    self.workspaceId = workspaceId
    self.perform = perform
    self.saveFile = saveFile
    self.finished = finished
  }

  func setError(_ message: String) {
    error = message
  }

  func pickFile() {
    chooseFile?({ [weak self] file in
      self?.draft.openFile = file
      self?.error = nil
    })
  }

  func submit() async {
    if let pendingSaveFile {
      guard !isBusy else { return }
      isBusy = true
      error = nil
      defer { isBusy = false }
      let saved = await saveFile(pendingSaveFile)
      if saved.ok {
        self.pendingSaveFile = nil
        finish(E2EERecoveryModel.Notice(text: draft.action.success))
      } else {
        let code = saved.errorCode ?? "e2ee_recovery_file_failed"
        fail(code: code, message: E2EERecoveryMessage.text(code: code))
      }
      return
    }
    guard draft.canSubmit else { return }
    await run(draft.request(workspaceId: workspaceId)) { [self] result in
      if draft.action == .managePasskeys, result.ok {
        passkeys = result.passkeys ?? []
      } else if result.ok {
        pendingSaveFile = nil
        finish(E2EERecoveryModel.Notice(text: draft.action.success))
      } else {
        if let dataBase64 = result.recoveryFileB64, !dataBase64.isEmpty,
           result.errorCode?.hasPrefix("e2ee_recovery_file_") == true {
          let fileName = result.fileName.flatMap { $0.isEmpty ? nil : $0 } ?? "lody-recovery.lodyrecovery"
          pendingSaveFile = .init(fileName: fileName, dataBase64: dataBase64)
        }
        fail(code: result.errorCode, message: E2EERecoveryMessage.text(result: result))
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
        fail(code: result.errorCode, message: E2EERecoveryMessage.text(result: result))
      }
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
      fail(code: (error as NSError).userInfo[DataRuntime.failureCodeKey] as? String, message: E2EERecoveryMessage.text(for: error))
    }
  }

  /// A lost reply can hide a change that went through, so the page behind reads the backup again.
  /// Once the file of a new backup is saved, that backup may exist, and only the page behind can
  /// offer to open it with the file.
  private func fail(code: String?, message: String?) {
    if code == "e2ee_recovery_authentication" || code == "e2ee_recovery_decrypt_failed" { refusals += 1 }
    if draft.settingUp == .file, code?.hasPrefix("e2ee_recovery_file_") != true {
      finish(message.map { E2EERecoveryModel.Notice(text: $0, style: .error) })
    } else {
      error = message
      finished(nil)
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

struct E2EERecoveryActionView: View {
  @ObservedObject var model: E2EERecoveryActionModel
  let back: (() -> Void)?
  @State private var confirmsReplacement = false
  @State private var removing: RuntimeContract.E2eeRecoveryPasskeySummary?
  /// The choices whose rows are on screen. They follow the draft once the old rows have faded,
  /// because a list fades leaving and arriving rows over each other.
  @State private var shown: Choices
  @State private var footerChoices: Choices
  @State private var detailsVisible = true
  @FocusState private var confirmingPassword: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  init(model: E2EERecoveryActionModel, back: (() -> Void)? = nil) {
    self.model = model
    self.back = back
    _shown = State(initialValue: Choices(model.draft))
    _footerChoices = State(initialValue: Choices(model.draft))
  }

  private struct Choices: Equatable {
    var open: RecoveryAuthMethod?
    var new: RecoveryAuthMethod

    init(_ draft: E2EERecoveryDraft) {
      open = draft.openMethod
      new = draft.newMethod
    }
  }

  /// The draft with the choices on screen, which decides the rows below them.
  private var shownDraft: E2EERecoveryDraft { draft(with: shown) }

  private func draft(with choices: Choices) -> E2EERecoveryDraft {
    var draft = model.draft
    draft.openMethod = choices.open
    draft.newMethod = choices.new
    return draft
  }

  /// Everything that adds or removes a row. Typed text is not part of it, so typing never animates.
  private struct Rows: Equatable {
    var listsPasskeys: Bool
    var openMethod: RecoveryAuthMethod?
    var newMethod: RecoveryAuthMethod
    var shown: Choices
    var footerChoices: Choices
    var asksForPassword: Bool
    var savesFile: Bool
    var error: String?
  }

  private var rows: Rows {
    Rows(
      listsPasskeys: model.passkeys != nil,
      openMethod: model.draft.openMethod,
      newMethod: model.draft.newMethod,
      shown: shown,
      footerChoices: footerChoices,
      asksForPassword: shownDraft.asksForPassword,
      savesFile: model.hasPendingSaveFile,
      error: model.error
    )
  }

  var body: some View {
    ScrollViewReader { proxy in
      form
        .onChange(of: confirmingPassword) { _ in showConfirmation(proxy) }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardDidShowNotification)) { _ in
          showConfirmation(proxy)
        }
    }
  }

  /// Brings the mismatch error and the button below the field out from under the keyboard.
  private func showConfirmation(_ proxy: ScrollViewProxy) {
    guard confirmingPassword else { return }
    withAnimation(reduceMotion ? nil : .smooth(duration: 0.3)) {
      proxy.scrollTo("confirm-password", anchor: .center)
    }
  }

  private var form: some View {
    Form {
      if let passkeys = model.passkeys {
        list(passkeys)
      } else {
        fields
      }
    }
    // A list moves its other rows to make room, so Reduce Motion changes them at once.
    .animation(reduceMotion ? nil : .smooth(duration: 0.3), value: rows)
    .task(id: Choices(model.draft)) { await showChoices() }
    .onChange(of: model.refusals) { _ in
      UINotificationFeedbackGenerator().notificationOccurred(.error)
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

  private func showChoices() async {
    let choices = Choices(model.draft)
    if shown != choices {
      withAnimation(.easeOut(duration: 0.1)) { detailsVisible = false }
      try? await Task.sleep(nanoseconds: 100_000_000)
      if Task.isCancelled { return }
      // A list holds back a new footer while its rows move, so the footer changes a moment earlier.
      footerChoices = choices
      try? await Task.sleep(nanoseconds: 30_000_000)
      if Task.isCancelled { return }
      shown = choices
      try? await Task.sleep(nanoseconds: 200_000_000)
      if Task.isCancelled { return }
    }
    // An earlier change may have been undone before its rows moved.
    footerChoices = choices
    withAnimation(.easeOut(duration: 0.2)) { detailsVisible = true }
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
      primaryButton(
        model.hasPendingSaveFile
          ? String(localized: "e2ee.recovery.saveFileButton", bundle: .lody)
          : model.draft.action.submitTitle,
        id: "e2ee-recovery-submit-button",
        enabled: model.canSubmit
      ) {
        // An error takes the button's place and moves it down, where the keyboard would hide both.
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        if back != nil, !model.hasPendingSaveFile {
          confirmsReplacement = true
        } else {
          Task { await model.submit() }
        }
      }
      .alert(model.draft.action.title, isPresented: $confirmsReplacement) {
        Button(String(localized: "common.cancel", bundle: .lody), role: .cancel) {}
        Button(model.draft.action.submitTitle, role: .destructive) { Task { await model.submit() } }
      } message: {
        let scope = String(localized: "e2ee.recovery.replaceFooter", bundle: .lody)
        let warning = String(localized: "e2ee.recovery.replaceCompromisedFooter", bundle: .lody)
        Text(model.draft.compromised ? "\(scope)\n\n\(warning)" : scope)
      }
      if let back {
        Button(action: back) {
          Text(String(localized: "common.back", bundle: .lody)).frame(maxWidth: .infinity, minHeight: 44)
        }
        .listRowBackground(Color.clear)
        .accessibilityIdentifier("e2ee-recovery-back")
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
      if shown.open == .file {
        Button { model.pickFile() } label: {
          Text(model.draft.openFile?.name ?? String(localized: "e2ee.recovery.pickFileButton", bundle: .lody))
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .opacity(detailsVisible ? 1 : 0)
        .accessibilityIdentifier("e2ee-recovery-pick-button")
      }
      if shownDraft.asksForPassword {
        SecureField(
          model.draft.action == .setPassword
            ? String(localized: "e2ee.recovery.currentPassword", bundle: .lody)
            : String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
          text: $model.draft.openPassword
        )
        .textContentType(.password)
        .frame(minHeight: 44)
        .opacity(detailsVisible ? 1 : 0)
        .accessibilityIdentifier("e2ee-recovery-open-password-field")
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
      if shownDraft.settingUp == .passkey {
        TextField(String(localized: "e2ee.recovery.passkeyLabelPlaceholder", bundle: .lody), text: $model.draft.passkeyLabel)
          .frame(minHeight: 44)
          .opacity(detailsVisible ? 1 : 0)
          .accessibilityIdentifier("e2ee-recovery-passkey-label")
      }
      if shownDraft.settingUp == .password {
        SecureField(String(localized: "e2ee.recovery.newPassword", bundle: .lody), text: $model.draft.newPassword)
          .textContentType(.newPassword)
          .frame(minHeight: 44)
          .opacity(detailsVisible ? 1 : 0)
          .accessibilityIdentifier("e2ee-recovery-new-password-field")
        SecureField(String(localized: "e2ee.create.confirmPasswordPlaceholder", bundle: .lody), text: $model.draft.confirmPassword)
          .textContentType(.newPassword)
          .frame(minHeight: 44)
          .opacity(detailsVisible ? 1 : 0)
          .focused($confirmingPassword)
          .accessibilityIdentifier("e2ee-recovery-confirm-password-field")
          .id("confirm-password")
      }
    } header: {
      Text(String(localized: "e2ee.recovery.setUpHeader", bundle: .lody))
    } footer: {
      setUpFooter.opacity(detailsVisible ? 1 : 0)
    }
  }

  @ViewBuilder
  private var setUpFooter: some View {
    let draft = draft(with: footerChoices)
    if draft.settingUp == .password {
      let hint = Text(String(localized: "e2ee.recovery.passwordHint", bundle: .lody))
      ZStack(alignment: .topLeading) {
        // Keeps the hint's height, so the button stays still when the shorter error replaces it.
        hint.hidden()
        if model.draft.passwordMismatch {
          Text(String(localized: "e2ee.create.passwordMismatch", bundle: .lody)).foregroundColor(.red).transition(.e2eeSwap)
        } else {
          hint.transition(.e2eeSwap)
        }
      }
      .animation(.smooth(duration: 0.3), value: model.draft.passwordMismatch)
    } else if draft.settingUp == .file {
      Text(String(localized: "e2ee.recovery.fileBody", bundle: .lody))
    } else if let count = draft.passkeyConfirmations {
      Text(
        count == 3
          ? String(localized: "e2ee.recovery.passkeyConfirmThrice", bundle: .lody)
          : String(localized: "e2ee.recovery.passkeyConfirmTwice", bundle: .lody)
      )
      .accessibilityIdentifier("e2ee-recovery-passkey-confirmations")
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
        if selected { Image(systemName: "checkmark").foregroundColor(.accentColor).transition(.e2eeSwap) }
      }
      .frame(minHeight: 44)
      .contentShape(Rectangle())
    }
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier(id)
  }

  private func primaryButton(_ title: String, id: String, enabled: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      E2EEBusyLabel(title: title, busy: model.isBusy)
        .fontWeight(.semibold)
        .frame(maxWidth: .infinity)
    }
    .buttonStyle(LodyProminentButtonStyle())
    .disabled(!enabled || model.isBusy)
    .animation(.smooth(duration: 0.3), value: model.isBusy)
    .listRowInsets(EdgeInsets())
    .listRowBackground(Color.clear)
    .accessibilityIdentifier(id)
  }
}

@MainActor
final class E2EERecoveryActionController: UIViewController, UIAdaptivePresentationControllerDelegate, LodyPageCloseInterceptor {
  private let model: E2EERecoveryActionModel
  private let picker: E2EERecoveryFilePicker
  private let previewMode: Bool
  private var modalCancellable: AnyCancellable?

  init(model: E2EERecoveryActionModel, previewMode: Bool) {
    self.model = model
    self.previewMode = previewMode
    picker = E2EERecoveryFilePicker(previewMode: previewMode)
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
      self.picker.choose(
        from: self,
        completion: completion,
        onError: { [weak self] message in
          self?.model.setError(message)
        }
      )
    }
    model.close = { [weak self] in LodyShell.shared.close(from: self) }
    modalCancellable = model.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
      MainActor.assumeIsolated { self?.updatePresentationLock() }
    }
    updatePresentationLock()
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    attachPresentationDelegate()
    updatePresentationLock()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    attachPresentationDelegate()
    updatePresentationLock()
    if !previewMode { E2EERecoveryFileSaver.shared.presenter = self }
  }

  private func attachPresentationDelegate() {
    presentationController?.delegate = self
    navigationController?.presentationController?.delegate = self
  }

  private func updatePresentationLock() {
    let locked = model.isBusy || model.hasPendingSaveFile
    isModalInPresentation = locked
    parent?.isModalInPresentation = locked
    navigationController?.isModalInPresentation = locked
  }

  func lodyPageShouldDismiss() -> Bool {
    if model.isBusy { return false }
    if model.hasPendingSaveFile {
      confirmPendingSaveFileDismissal()
      return false
    }
    return true
  }

  func presentationControllerDidAttemptToDismiss(_ presentationController: UIPresentationController) {
    guard !model.isBusy, model.hasPendingSaveFile else { return }
    confirmPendingSaveFileDismissal()
  }

  private func confirmPendingSaveFileDismissal() {
    let alert = UIAlertController(
      title: String(localized: "e2ee.recovery.unsavedFileTitle", bundle: .lody),
      message: String(localized: "e2ee.recovery.unsavedFileBody", bundle: .lody),
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "e2ee.recovery.saveFileButton", bundle: .lody), style: .default) { [weak self] _ in
      guard let self else { return }
      Task { @MainActor in await self.model.submit() }
    })
    alert.addAction(UIAlertAction(title: String(localized: "e2ee.recovery.discardFileButton", bundle: .lody), style: .destructive) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.model.discardPendingSaveFile()
        self.updatePresentationLock()
        LodyShell.shared.close(from: self)
      }
    })
    present(alert, animated: true)
  }
}
