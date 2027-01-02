import LodyCore
import SwiftUI
import UIKit

enum WorkspaceCreationKind: String, CaseIterable, Sendable {
  case standard
  case encrypted
}

/// What the form asks about a handle. Pages without the field leave it out.
struct WorkspaceHandleService {
  let accountId: String
  /// Nil when it could not be checked; creating then decides.
  let isAvailable: @MainActor (String) async -> Bool?
  /// Whether this phone still holds an unfinished request for this name and handle.
  var hasPending: @MainActor (_ name: String, _ handle: String?) async -> Bool = { _, _ in false }
}

/// The host decides which creation options the current runtime supports.
@MainActor
final class CreateWorkspaceModel: ObservableObject {
  enum Step: Equatable {
    case form
    case recovery
  }

  /// What the handle follows from. An answer to an earlier one is not shown.
  struct HandleInput: Equatable {
    var name: String
    var typed: String?
    var encrypted: Bool
  }

  enum HandleState: Equatable {
    case checking
    case free
    /// Creating decides.
    case unknown
    /// An earlier request for it was interrupted, and creating goes on with that one.
    case pending
    case refused(WorkspaceHandle.Problem)
  }

  private struct HandleAnswer {
    var input: HandleInput
    var handle: String
    /// What the request names. Older versions of the app left it out.
    var requested: String?
    var state: HandleState
  }

  let allowEncrypted: Bool
  @Published var kind: WorkspaceCreationKind {
    didSet {
      if !allowEncrypted && kind != .standard {
        kind = .standard
      }
    }
  }
  @Published var workspaceName = ""
  /// Nil while the handle follows the name.
  @Published var typedHandle: String?
  @Published var availability: WorkspaceCreationAvailability?
  @Published var isCheckingAvailability = false
  @Published var isSubmitting = false {
    didSet {
      if isSubmitting != oldValue {
        onSubmittingChanged?(isSubmitting)
      }
    }
  }
  @Published var errorMessage: String?
  @Published private(set) var step: Step = .form
  /// Set once an encrypted workspace exists.
  private(set) var recovery: E2EERecoverySetupModel?

  var onStepChanged: (@MainActor (Step) -> Void)?
  var onSubmittingChanged: (@MainActor (Bool) -> Void)?
  var onStandardFailed: (@MainActor (String) -> Void)?

  @Published private var answer: HandleAnswer?
  /// What creating found taken, whatever the check says.
  private var refusedHandles: Set<String> = []
  private let handles: WorkspaceHandleService?
  private let checkAvailability: @MainActor () async -> WorkspaceCreationAvailability?
  private let createStandardAction: @MainActor (String, String?) async throws -> AuthWorkspace
  private let createEncryptedAction: @MainActor (RuntimeContract.E2eeCreateWorkspaceParams) async throws -> RuntimeContract.E2eeCreateWorkspaceResult
  private let makeRecovery: @MainActor (_ workspaceId: String, _ name: String) -> E2EERecoverySetupModel?
  let onStandardComplete: @MainActor (AuthWorkspace) -> Void
  let onEncryptedComplete: @MainActor (String, E2EERecoverySetupModel.Outcome) -> Void

  init(
    initialKind: WorkspaceCreationKind = .standard,
    allowEncrypted: Bool = false,
    initialAvailability: WorkspaceCreationAvailability? = nil,
    checkAvailability: @escaping @MainActor () async -> WorkspaceCreationAvailability? = { nil },
    handles: WorkspaceHandleService? = nil,
    createStandardAction: @escaping @MainActor (String, String?) async throws -> AuthWorkspace,
    createEncryptedAction: @escaping @MainActor (RuntimeContract.E2eeCreateWorkspaceParams) async throws -> RuntimeContract.E2eeCreateWorkspaceResult = { _ in throw CancellationError() },
    makeRecovery: @escaping @MainActor (_ workspaceId: String, _ name: String) -> E2EERecoverySetupModel? = { _, _ in nil },
    onStandardComplete: @escaping @MainActor (AuthWorkspace) -> Void,
    onEncryptedComplete: @escaping @MainActor (String, E2EERecoverySetupModel.Outcome) -> Void = { _, _ in }
  ) {
    self.allowEncrypted = allowEncrypted
    self.kind = allowEncrypted ? initialKind : .standard
    self.availability = initialAvailability
    self.checkAvailability = checkAvailability
    self.handles = handles
    self.createStandardAction = createStandardAction
    self.createEncryptedAction = createEncryptedAction
    self.makeRecovery = makeRecovery
    self.onStandardComplete = onStandardComplete
    self.onEncryptedComplete = onEncryptedComplete
  }

  private var trimmedName: String { workspaceName.trimmingCharacters(in: .whitespacesAndNewlines) }

  var handleInput: HandleInput {
    HandleInput(name: trimmedName, typed: typedHandle, encrypted: kind == .encrypted)
  }

  private var currentAnswer: HandleAnswer? { answer?.input == handleInput ? answer : nil }

  /// Nil while there is nothing to say about it.
  var handleState: HandleState? {
    guard let handles, !shownHandle(handles).isEmpty else { return nil }
    return currentAnswer?.state ?? .checking
  }

  var handle: String { handles.map(shownHandle) ?? "" }

  private func shownHandle(_ handles: WorkspaceHandleService) -> String {
    typedHandle ?? currentAnswer?.handle
      ?? WorkspaceHandle.suggestions(name: trimmedName, accountId: handles.accountId).first ?? ""
  }

  /// Finds a handle for what was typed. A suggestion that is taken gives way to the next one; a
  /// handle someone typed stays and says what is wrong with it.
  func resolveHandle() async {
    guard let handles else { return }
    let input = handleInput
    let candidates = input.typed.map { [$0] } ?? WorkspaceHandle.suggestions(name: input.name, accountId: handles.accountId)
    guard let first = candidates.first, !first.isEmpty else {
      answer = nil
      return
    }
    func settle(_ handle: String, requested: String?, _ state: HandleState) {
      answer = HandleAnswer(input: input, handle: handle, requested: requested, state: state)
    }
    // An interrupted request goes on first. Its own finished workspace makes a handle look taken.
    if input.encrypted {
      let known: [String?] = (input.typed == nil ? [nil] : []) + candidates.filter { !refusedHandles.contains($0) }
      for requested in known where await handles.hasPending(input.name, requested) {
        if !Task.isCancelled, input == handleInput { settle(requested ?? first, requested: requested, .pending) }
        return
      }
    }
    var refusal = WorkspaceHandle.Problem.unavailable
    for candidate in candidates {
      if let problem = WorkspaceHandle.problem(candidate) {
        refusal = problem
        continue
      }
      let free = refusedHandles.contains(candidate) ? false : await handles.isAvailable(candidate)
      guard !Task.isCancelled, input == handleInput else { return }
      if free != false { return settle(candidate, requested: candidate, free == nil ? .unknown : .free) }
      refusal = .unavailable
    }
    settle(first, requested: first, .refused(refusal))
  }

  var canResume: Bool { currentAnswer?.state == .pending }

  /// Only an interrupted request may go on past the limit; the billing reply never says which.
  var isBlockedByLimit: Bool {
    availability?.canCreateFree == false && !canResume
  }

  var canSubmit: Bool {
    !trimmedName.isEmpty && !isSubmitting && !isBlockedByLimit && isHandleUsable
  }

  private var isHandleUsable: Bool {
    guard handles != nil else { return true }
    switch handleState {
    case .free, .unknown, .pending: return true
    case .checking, .refused, nil: return false
    }
  }

  func loadAvailability() async {
    guard !isCheckingAvailability else { return }
    isCheckingAvailability = true
    defer { isCheckingAvailability = false }
    if let next = await checkAvailability() {
      availability = next
    }
  }

  func submit() {
    guard canSubmit else { return }
    let name = trimmedName
    let requested = currentAnswer?.requested
    isSubmitting = true
    errorMessage = nil

    if !allowEncrypted || kind == .standard {
      Task { @MainActor in
        defer { isSubmitting = false }
        do {
          let created = try await createStandardAction(name, requested)
          onStandardComplete(created)
        } catch {
          if let failure = error as? AuthFailure,
             let code = failure.code?.lowercased(),
             code.contains("limit") {
            errorMessage = String(localized: "workspace.create.freeLimitGeneric", bundle: .lody)
          } else {
            errorMessage = String(localized: "workspace.create.failed", bundle: .lody)
          }
          if let errorMessage { onStandardFailed?(errorMessage) }
          // Someone else may have taken the handle meanwhile.
          await resolveHandle()
        }
      }
      return
    }

    Task { @MainActor in
      defer { isSubmitting = false }
      while await createEncrypted(name: name) {}
    }
  }

  /// True when the handle was refused and another suggestion is ready. Nobody chose the refused
  /// one, so the next is tried at once.
  private func createEncrypted(name: String) async -> Bool {
    let requested = currentAnswer?.requested
    do {
      let result = try await createEncryptedAction(.init(
        name: name, slug: requested, resumeOnly: availability?.canCreateFree == false ? true : nil
      ))
      guard let recovery = makeRecovery(result.workspaceId, name) else {
        onEncryptedComplete(result.workspaceId, .skipped)
        return false
      }
      recovery.onFinish = { [weak self] outcome in self?.onEncryptedComplete(result.workspaceId, outcome) }
      self.recovery = recovery
      step = .recovery
      onStepChanged?(.recovery)
    } catch {
      let code = (error as NSError).userInfo[DataRuntime.failureCodeKey] as? String
      if let requested, WorkspaceHandle.isRefusal(code) {
        refusedHandles.insert(requested)
        await resolveHandle()
        return typedHandle == nil && !isBlockedByLimit && isHandleUsable
      }
      if code == "free_workspace_limit_reached" {
        answer?.state = .unknown
        errorMessage = isBlockedByLimit ? nil : String(localized: "workspace.create.freeLimitGeneric", bundle: .lody)
      } else {
        // The request is saved before it is sent, so the next try goes on with it.
        await resolveHandle()
        if !isBlockedByLimit {
          errorMessage = E2EERecoveryMessage.text(for: error) ?? String(localized: "workspace.create.failed", bundle: .lody)
        }
      }
    }
    return false
  }
}

struct CreateWorkspaceView: View {
  @ObservedObject var model: CreateWorkspaceModel
  @State private var showsAbout = false
  @FocusState private var editsHandle: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// For blocks that push the ones below them down, so Reduce Motion changes them at once.
  private var pushing: Animation? { reduceMotion ? nil : .smooth(duration: 0.3) }

  private var trimmedName: String {
    model.workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private var monogram: String {
    guard let first = trimmedName.first else { return "" }
    return String(first).uppercased()
  }

  private var submitTitle: String {
    if model.canResume { return String(localized: "common.retry", bundle: .lody) }
    if model.isSubmitting { return E2EEGuide.text("workspace.create.submitting", trimmedName) }
    if trimmedName.isEmpty { return String(localized: "workspace.create.submitButton", bundle: .lody) }
    return E2EEGuide.text("workspace.create.submitNamed", trimmedName)
  }

  var body: some View {
    ZStack {
      switch model.step {
      case .form:
        formView.transition(.e2eeSwap)
      case .recovery:
        if let recovery = model.recovery {
          E2EERecoverySetupView(model: recovery).modifier(E2EEStateTransition())
        }
      }
    }
    .animation(.smooth(duration: 0.3), value: model.step)
    .background(Color(uiColor: .lodyGround).ignoresSafeArea())
  }

  private var formView: some View {
    ScrollView {
      VStack(spacing: 20) {
        // Live workspace monogram preview
        ZStack {
          RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(Color(uiColor: .lodyAccent))
            .frame(width: 64, height: 64)
          if monogram.isEmpty {
            Image(systemName: "building.2.fill")
              .font(.system(size: 26, weight: .semibold))
              .foregroundStyle(Color(uiColor: .systemBackground))
          } else {
            Text(monogram)
              .font(.system(size: 28, weight: .bold, design: .rounded))
              .foregroundStyle(Color(uiColor: .systemBackground))
          }
        }
        .padding(.top, 12)
        .accessibilityHidden(true)

        // Name input card
        VStack(alignment: .leading, spacing: 8) {
          Text(String(localized: "workspace.create.nameSection", bundle: .lody))
            .font(.footnote.weight(.medium))
            .foregroundStyle(Color(uiColor: .lodySecondary))
            .padding(.leading, 2)

          HStack(spacing: 8) {
            TextField(
              "",
              text: $model.workspaceName,
              prompt: Text(String(localized: "workspace.create.namePlaceholder", bundle: .lody))
                .foregroundColor(Color(uiColor: .placeholderText))
            )
            .font(.callout)
            .foregroundStyle(Color(uiColor: .lodyInk))
            .tint(Color(uiColor: .lodyAccent))
            .textInputAutocapitalization(.words)
            .autocorrectionDisabled()
            .submitLabel(.done)
            .disabled(model.isSubmitting)
            .onSubmit {
              if model.canSubmit { model.submit() }
            }
            .accessibilityIdentifier("workspace-create-name-field")

            if !model.workspaceName.isEmpty && !model.isSubmitting {
              Button {
                model.workspaceName = ""
              } label: {
                Image(systemName: "xmark.circle.fill")
                  .font(.callout)
                  .foregroundStyle(Color(uiColor: .tertiaryLabel))
              }
              .buttonStyle(.plain)
            }
          }
          .padding(.horizontal, 14)
          .frame(minHeight: 48)
          .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(Color(uiColor: .tertiarySystemFill))
          )
          .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .strokeBorder(Color(uiColor: .separator), lineWidth: 0.5)
          )
        }

        handleSection

        if model.allowEncrypted {
          accessSection
        }

        if model.isBlockedByLimit, let availability = model.availability {
          HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundStyle(Color.orange)
              .accessibilityHidden(true)
            Text(
              String.localizedStringWithFormat(
                String(localized: "workspace.create.freeLimitReached", bundle: .lody),
                availability.current,
                availability.limit
              )
            )
            .font(.footnote)
            .foregroundStyle(Color(uiColor: .lodyInk))
          }
          .padding(14)
          .frame(maxWidth: .infinity, alignment: .leading)
          .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(Color.orange.opacity(0.14))
          )
          .accessibilityIdentifier("workspace-create-limit-notice")
          .transition(.opacity)
        }

        if let error = model.errorMessage {
          Text(error)
            .font(.footnote)
            .foregroundStyle(Color.red)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("workspace-create-error")
            .transition(.opacity)
        }

        Button(action: model.submit) {
          E2EEBusyLabel(title: submitTitle, busy: model.isSubmitting)
            .font(.callout.weight(.semibold))
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 12)
            .foregroundStyle(model.canSubmit ? Color(uiColor: .systemBackground) : Color(uiColor: .secondaryLabel))
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(
              RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(model.canSubmit ? Color(uiColor: .lodyAccent) : Color(uiColor: .tertiarySystemFill))
            )
        }
        .buttonStyle(.plain)
        .disabled(!model.canSubmit)
        .animation(.smooth(duration: 0.3), value: model.isSubmitting)
        .accessibilityIdentifier("workspace-create-submit-button")
      }
      .padding(.horizontal, 20)
      .padding(.bottom, 28)
      .animation(pushing, value: model.kind)
      .animation(pushing, value: model.isBlockedByLimit)
      .animation(pushing, value: model.errorMessage)
    }
    .onChange(of: model.kind) { _ in UISelectionFeedbackGenerator().selectionChanged() }
    .scrollDismissesKeyboard(.interactively)
    .task(id: model.handleInput) {
      // Typing pauses before it is checked.
      try? await Task.sleep(nanoseconds: 350_000_000)
      if !Task.isCancelled { await model.resolveHandle() }
    }
  }

  private var handleProblem: WorkspaceHandle.Problem? {
    if case .refused(let problem) = model.handleState { return problem }
    return nil
  }

  private var handleSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 6) {
        Text(String(localized: "workspace.create.handle.label", bundle: .lody))
        Spacer(minLength: 12)
        ZStack(alignment: .trailing) {
          switch model.handleState {
          case .checking: ProgressView().controlSize(.mini).transition(.opacity)
          case .free:
            Label(String(localized: "workspace.create.handle.available", bundle: .lody), systemImage: "checkmark.circle")
              .foregroundStyle(Color.green)
              .transition(.opacity)
          case .refused(let problem):
            Text(problem.text).foregroundStyle(Color.red).transition(.opacity)
              .accessibilityIdentifier("workspace-create-handle-problem")
          case .unknown, .pending, nil: EmptyView()
          }
        }
        .frame(minHeight: 16)
        .animation(.smooth(duration: 0.2), value: model.handleState)
      }
      .font(.footnote.weight(.medium))
      .foregroundStyle(Color(uiColor: .lodySecondary))
      .padding(.horizontal, 2)

      TextField(
        "",
        text: Binding(
          get: { model.handle },
          // Focus alone writes the same text back, which is not typing.
          set: { if $0 != model.handle { model.typedHandle = WorkspaceHandle.typed($0) } }
        ),
        prompt: Text(verbatim: "my-workspace").foregroundColor(Color(uiColor: .placeholderText))
      )
      .font(.system(.callout, design: .monospaced))
      .foregroundStyle(Color(uiColor: .lodyInk))
      .tint(Color(uiColor: .lodyAccent))
      .textInputAutocapitalization(.never)
      .autocorrectionDisabled()
      .keyboardType(.asciiCapable)
      .submitLabel(.done)
      .disabled(model.isSubmitting)
      .focused($editsHandle)
      .onChange(of: editsHandle) { editing in
        // Left empty, it follows the name again.
        if !editing, model.typedHandle?.isEmpty == true { model.typedHandle = nil }
      }
      .e2eeField()
      .overlay(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .strokeBorder(handleProblem == nil ? Color(uiColor: .separator) : Color.red, lineWidth: 0.5)
      )
      .accessibilityLabel(String(localized: "workspace.create.handle.label", bundle: .lody))
      .accessibilityIdentifier("workspace-create-handle-field")
    }
  }

  private var accessSection: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack(spacing: 6) {
        Text(String(localized: "workspace.create.typeSection", bundle: .lody))
          .font(.footnote.weight(.medium))
        Button { showsAbout = true } label: {
          Image(systemName: "info.circle")
            .font(.footnote)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(-12)
        .accessibilityLabel(String(localized: "workspace.create.aboutLabel", bundle: .lody))
        .accessibilityIdentifier("workspace-create-about")
        .popover(isPresented: $showsAbout) {
          Text(String(localized: "workspace.create.about", bundle: .lody))
            .font(.subheadline)
            .fixedSize(horizontal: false, vertical: true)
            .padding(16)
            .frame(width: 280)
            .presentationCompactAdaptation(.popover)
        }
        Spacer(minLength: 12)
        Text(String(localized: "workspace.create.permanent", bundle: .lody))
          .font(.footnote)
      }
      .foregroundStyle(Color(uiColor: .lodySecondary))
      .padding(.leading, 2)

      VStack(spacing: 0) {
        kindRow(.standard, symbol: "cloud")
        kindRow(.encrypted, symbol: "lock")
      }
      .background(
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(Color(uiColor: .tertiarySystemFill))
      )
      .accessibilityElement(children: .contain)
      .accessibilityLabel(String(localized: "workspace.create.typeSection", bundle: .lody))
      .accessibilityIdentifier("workspace-create-mode-picker")
    }
  }

  private func kindRow(_ kind: WorkspaceCreationKind, symbol: String) -> some View {
    let selected = model.kind == kind
    let title = kind == .encrypted
      ? String(localized: "workspace.create.typeEncrypted", bundle: .lody)
      : String(localized: "workspace.create.typeStandard", bundle: .lody)
    let detail = kind == .encrypted
      ? String(localized: "workspace.create.encryptedDescription", bundle: .lody)
      : String(localized: "workspace.create.standardDescription", bundle: .lody)
    return Button { model.kind = kind } label: {
      HStack(spacing: 12) {
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 8) {
            Image(systemName: symbol).frame(width: 20).accessibilityHidden(true)
            Text(title)
          }
          .font(.body.weight(.medium))
          .foregroundStyle(Color(uiColor: .lodyInk))
          VStack(alignment: .leading, spacing: 2) {
            Text(detail).foregroundStyle(Color(uiColor: .lodySecondary))
            if kind == .encrypted {
              Text(String(localized: "workspace.create.noRecovery", bundle: .lody))
                .foregroundStyle(Color(uiColor: .lodyInk))
            }
          }
          .font(.subheadline)
          .multilineTextAlignment(.leading)
          .padding(.leading, 28)
        }
        Spacer(minLength: 0)
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
          .font(.title2)
          .foregroundStyle(selected ? Color(uiColor: .lodyAccent) : Color(uiColor: .tertiaryLabel))
          .modifier(E2EESymbolReplace())
          .animation(.smooth(duration: 0.3), value: selected)
          .accessibilityHidden(true)
      }
      .padding(14)
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .disabled(model.isSubmitting)
    .accessibilityAddTraits(selected ? .isSelected : [])
    .accessibilityIdentifier("workspace-create-kind-\(kind.rawValue)")
  }

}

/// Sheet controller presenting workspace creation on an opaque `.lodyGround` surface.
@MainActor
final class CreateWorkspaceController: UIViewController {
  static var encryptionAvailable: Bool {
    guard let runtime = DataRuntime.current, !NativeHomeFixture.active else { return false }
    return runtime.activeBackend.callsReady
  }

  static func present(initialKind: WorkspaceCreationKind = .standard, allowEncrypted: Bool = encryptionAvailable) {
    let detent: Double = allowEncrypted ? 0.9 : 0.55
    LodyShell.shared.presentNative(
      CreateWorkspaceController(initialKind: initialKind, allowEncrypted: allowEncrypted),
      title: String(localized: "workspace.create.title", bundle: .lody),
      detents: [detent],
      grabber: true
    )
  }

  private let initialKind: WorkspaceCreationKind
  private let allowEncrypted: Bool
  private let previewMode: Bool
  private let previewAvailability: WorkspaceCreationAvailability?
  private let previewBackup: E2EERecoveryPreview.Scenario
  private var model: CreateWorkspaceModel!
  private var hostingController: UIHostingController<CreateWorkspaceView>?
  private var initialAccountId: String?
  private var authObserver: NSObjectProtocol?
  private lazy var cancelItem = LodyFormController.barButton(
    symbol: "xmark",
    label: String(localized: "common.cancel", bundle: .lody)
  ) { [weak self] in
    self?.close()
  }

  init(
    initialKind: WorkspaceCreationKind = .standard,
    allowEncrypted: Bool = CreateWorkspaceController.encryptionAvailable,
    previewMode: Bool = false,
    previewAvailability: WorkspaceCreationAvailability? = nil,
    previewBackup: E2EERecoveryPreview.Scenario = .empty
  ) {
    self.initialKind = allowEncrypted ? initialKind : .standard
    self.allowEncrypted = allowEncrypted
    self.previewMode = previewMode
    self.previewAvailability = previewAvailability
    self.previewBackup = previewBackup
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "workspace.create.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let authObserver { NotificationCenter.default.removeObserver(authObserver) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    // Keep the sheet surface fully opaque so Liquid Glass translucency never washes out form text.
    view.backgroundColor = .lodyGround

    let isPreview = previewMode
    let isHomeFixture = !isPreview && NativeHomeFixture.active
    initialAccountId = AuthSession.shared.snapshot.account?.user.id
    let generation = LocalStore.shared.generation
    let resolvedPreviewAvailability = previewAvailability
      ?? WorkspaceCreationAvailability(canCreateFree: true, current: 1, limit: 2, hasPendingWorkspace: false)

    model = CreateWorkspaceModel(
      initialKind: initialKind,
      allowEncrypted: allowEncrypted,
      initialAvailability: (isPreview || isHomeFixture) ? resolvedPreviewAvailability : nil,
      checkAvailability: {
        if isPreview || isHomeFixture {
          return resolvedPreviewAvailability
        }
        return await WorkspaceBilling.workspaceCreationAvailability()
      },
      handles: .init(
        accountId: initialAccountId ?? "",
        isAvailable: { handle in
          if isPreview || isHomeFixture { return handle != "workspace" }
          return await WorkspaceBilling.isHandleAvailable(handle)
        },
        hasPending: { [weak self] name, handle in
          guard !isPreview, !isHomeFixture, let account = self?.initialAccountId,
                let runtime = try? DataRuntime.requireCurrent(user: account),
                runtime.backendKind == .webview else { return false }
          let slot = E2EEKeychain.pendingCreationSlot(name: name, handle: handle)
          return await Task.detached {
            (try? E2EEKeychain.shared.readSlot(accountId: account, workspaceId: nil, slot: slot)) != nil
          }.value
        }
      ),
      createStandardAction: { name, handle in
        if isPreview {
          return AuthWorkspace(
            id: "ws-standard-preview",
            name: name,
            slug: handle,
            image: nil,
            contentMode: .plaintext
          )
        }
        if isHomeFixture {
          let createdId = "ws-fixture-\(UUID().uuidString.prefix(8).lowercased())"
          try await NativeHomeFixture.request("createWorkspace", ["workspaceId": createdId, "name": name])
          return AuthWorkspace(
            id: createdId,
            name: name,
            slug: handle,
            image: nil,
            contentMode: .plaintext
          )
        }
        let known = Set(AuthSession.shared.snapshot.account?.workspaces.map(\.id) ?? [])
        do {
          return try await AuthSession.shared.createWorkspace(name: name, handle: handle)
        } catch {
          // Without an answer it may have been made, and a retry would then make another one.
          guard (error as? AuthFailure)?.code == nil, !(error is CancellationError), let handle else { throw error }
          await AuthSession.shared.restore()
          let made = AuthSession.shared.snapshot.account?.workspaces.first { $0.slug == handle && !known.contains($0.id) }
          guard let made else { throw error }
          return made
        }
      },
      createEncryptedAction: { [weak self] params in
        if isPreview || isHomeFixture {
          let previewWorkspaceId = E2EERecoveryPreview.workspaceId
          return RuntimeContract.E2eeCreateWorkspaceResult(
            workspaceId: previewWorkspaceId,
            genesisHash: String(repeating: "a1b2c3d4", count: 8),
            deviceId: String(repeating: "e5f60718", count: 8),
            safetyNumber: "48291 03745 91824 65012 37489 10293"
          )
        }
        guard let account = self?.initialAccountId, AuthSession.shared.snapshot.account?.user.id == account,
              generation == LocalStore.shared.generation else { throw DataRuntime.notReady }
        let runtime = try DataRuntime.requireCurrent(user: account)
        if params.resumeOnly == true, runtime.backendKind != .webview { throw DataRuntime.notReady }
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeCreateWorkspace.self, params, timeout: RuntimeContract.Calls.E2eeCreateWorkspace.timeout
        )
        guard AuthSession.shared.snapshot.account?.user.id == account,
              generation == LocalStore.shared.generation else { throw DataRuntime.notReady }
        return result
      },
      makeRecovery: { [weak self] workspaceId, name in
        self?.recoverySetup(workspaceId: workspaceId, name: name, fixture: isPreview || isHomeFixture)
      },
      onStandardComplete: { [weak self] created in
        // Closed while it was being created: the workspace is listed, but the user has moved on.
        guard self?.viewIfLoaded?.window != nil else { return }
        if !isPreview && !isHomeFixture {
          if let initial = self?.initialAccountId,
             AuthSession.shared.snapshot.account?.user.id == initial {
            CatalogSession.shared.selectWorkspace(created.id)
          }
        }
        self?.close()
      },
      onEncryptedComplete: { [weak self] id, outcome in
        guard let self else { return }
        if !isPreview, !isHomeFixture, let account = initialAccountId,
           AuthSession.shared.snapshot.account?.user.id == account, generation == LocalStore.shared.generation {
          HomeRecovery.created(userId: account, workspaceId: id, outcome: outcome)
        }
        close()
      }
    )
    model.onStepChanged = { [weak self] _ in
      self?.syncNavigationChrome()
    }
    model.onStandardFailed = { [weak self] message in
      guard self?.viewIfLoaded?.window == nil else { return }
      LodyToastOverlay.shared.show(message: message, kind: .error)
    }
    model.onSubmittingChanged = { [weak self] _ in
      self?.syncNavigationChrome()
    }

    if !isPreview && !isHomeFixture {
      authObserver = NotificationCenter.default.addObserver(forName: .lodyAuthDidChange, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, let initial = self.initialAccountId else { return }
          if AuthSession.shared.snapshot.account?.user.id != initial {
            self.close()
          }
        }
      }
    }

    if previewMode {
      model.workspaceName = (allowEncrypted && initialKind == .encrypted) ? "Acme" : "Design Studio"
    }

    let hosting = UIHostingController(rootView: CreateWorkspaceView(model: model))
    hosting.view.backgroundColor = .lodyGround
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
    hostingController = hosting
    syncNavigationChrome()

    if !previewMode && !isHomeFixture {
      Task { @MainActor [weak self] in
        await self?.model.loadAvailability()
      }
    }
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    syncNavigationChrome()
  }

  private func syncNavigationChrome() {
    let lockedInRecovery: Bool
    if case .recovery = model?.step {
      lockedInRecovery = true
    } else {
      lockedInRecovery = false
    }
    // Recovery is left by its own buttons, so putting it off is a choice.
    let creatingEncrypted = model?.isSubmitting == true && model?.kind == .encrypted
    let locked = lockedInRecovery || creatingEncrypted
    isModalInPresentation = locked
    parent?.isModalInPresentation = locked
    navigationController?.isModalInPresentation = locked
    navigationController?.parent?.isModalInPresentation = locked
    let items: [UIBarButtonItem] = locked ? [] : [cancelItem]
    if let parent {
      parent.navigationItem.leftBarButtonItems = items
    } else {
      navigationItem.leftBarButtonItems = items
    }
  }

  private func close() {
    view.endEditing(true)
    if parent is LodyPageController {
      LodyShell.shared.close(from: self)
    } else {
      dismiss(animated: true)
    }
  }

  /// The new workspace opens behind the sheet, and its session makes the backup.
  private func recoverySetup(workspaceId: String, name: String, fixture: Bool) -> E2EERecoverySetupModel {
    let recovery = E2EERecoverySetupModel(
      workspaceName: name,
      recovery: fixture ? E2EERecoveryPreview(previewBackup).makeModel() : .live(workspaceId: workspaceId, forSetup: true)
    )
    recovery.presentFiles(from: self, preview: fixture)
    let account = initialAccountId
    let generation = LocalStore.shared.generation
    if !fixture {
      recovery.prepare = {
        guard let account, let runtime = try? DataRuntime.requireCurrent(workspace: workspaceId, user: account),
              await runtime.becomesReady(workspaceId) else { return }
        // The backup is made from the open workspace.
        for _ in 0..<100 where !E2EESessionStore.shared.isUnlocked(workspaceId) {
          guard runtime.workspace == workspaceId, runtime.userId == account, generation == LocalStore.shared.generation else { return }
          try? await Task.sleep(nanoseconds: 100_000_000)
        }
      }
    }
    Task { @MainActor in
      if !fixture {
        await AuthSession.shared.restore()
        guard let account, AuthSession.shared.snapshot.account?.user.id == account,
              generation == LocalStore.shared.generation else { return }
        CatalogSession.shared.selectWorkspace(workspaceId)
      }
      await recovery.load()
    }
    return recovery
  }
}
