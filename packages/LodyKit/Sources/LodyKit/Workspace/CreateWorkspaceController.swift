import LodyCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum WorkspaceCreationKind: String, CaseIterable, Sendable {
  case standard
  case encrypted
}

/// Unified creation model supporting both standard (Better Auth organization)
/// and post-quantum E2EE 0.21 workspaces.
@MainActor
final class CreateWorkspaceModel: ObservableObject {
  enum Step: Equatable {
    case form
    case recovery(RuntimeContract.E2eeCreateWorkspaceResult)
  }

  @Published var kind: WorkspaceCreationKind
  @Published var workspaceName = ""
  @Published var recoveryPassword = ""
  @Published var confirmPassword = ""
  @Published var availability: WorkspaceCreationAvailability?
  @Published var isCheckingAvailability = false
  @Published var isSubmitting = false
  @Published var errorMessage: String?
  @Published var step: Step = .form
  @Published var recoverySaved = false

  var onStepChanged: (@MainActor (Step) -> Void)?

  private let checkAvailability: @MainActor () async -> WorkspaceCreationAvailability?
  private let createStandardAction: @MainActor (String) async throws -> AuthWorkspace
  private let createEncryptedAction: @MainActor (String, String?) async throws -> RuntimeContract.E2eeCreateWorkspaceResult
  let onExportRecovery: @MainActor (String, String, @escaping @MainActor (Bool) -> Void) -> Void
  let onStandardComplete: @MainActor (AuthWorkspace) -> Void
  let onEncryptedComplete: @MainActor (RuntimeContract.E2eeCreateWorkspaceResult) -> Void

  init(
    initialKind: WorkspaceCreationKind = .standard,
    initialAvailability: WorkspaceCreationAvailability? = nil,
    checkAvailability: @escaping @MainActor () async -> WorkspaceCreationAvailability? = { nil },
    createStandardAction: @escaping @MainActor (String) async throws -> AuthWorkspace,
    createEncryptedAction: @escaping @MainActor (String, String?) async throws -> RuntimeContract.E2eeCreateWorkspaceResult,
    onExportRecovery: @escaping @MainActor (String, String, @escaping @MainActor (Bool) -> Void) -> Void,
    onStandardComplete: @escaping @MainActor (AuthWorkspace) -> Void,
    onEncryptedComplete: @escaping @MainActor (RuntimeContract.E2eeCreateWorkspaceResult) -> Void
  ) {
    self.kind = initialKind
    self.availability = initialAvailability
    self.checkAvailability = checkAvailability
    self.createStandardAction = createStandardAction
    self.createEncryptedAction = createEncryptedAction
    self.onExportRecovery = onExportRecovery
    self.onStandardComplete = onStandardComplete
    self.onEncryptedComplete = onEncryptedComplete
  }

  var isStandardBlockedByLimit: Bool {
    kind == .standard && availability?.canCreateFree == false
  }

  var passwordMismatch: Bool {
    kind == .encrypted
      && !recoveryPassword.isEmpty
      && !confirmPassword.isEmpty
      && recoveryPassword != confirmPassword
  }

  var canSubmit: Bool {
    let trimmed = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !isSubmitting else { return false }
    switch kind {
    case .standard:
      return availability?.canCreateFree != false
    case .encrypted:
      return recoveryPassword.isEmpty || recoveryPassword == confirmPassword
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
    let name = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
    isSubmitting = true
    errorMessage = nil

    switch kind {
    case .standard:
      Task { @MainActor in
        defer { isSubmitting = false }
        do {
          let created = try await createStandardAction(name)
          onStandardComplete(created)
        } catch {
          if let failure = error as? AuthFailure,
             let code = failure.code?.lowercased(),
             code.contains("limit") {
            errorMessage = String(localized: "workspace.create.freeLimitGeneric", bundle: .lody)
          } else {
            errorMessage = error.localizedDescription
          }
        }
      }

    case .encrypted:
      let password = recoveryPassword.isEmpty ? nil : recoveryPassword
      Task { @MainActor in
        defer { isSubmitting = false }
        do {
          let result = try await createEncryptedAction(name, password)
          recoveryPassword = ""
          confirmPassword = ""
          step = .recovery(result)
          onStepChanged?(.recovery(result))
        } catch {
          errorMessage = error.localizedDescription
        }
      }
    }
  }

  func exportRecoveryFile() {
    guard case .recovery(let result) = step,
          let json = result.recoveryBundleJson else { return }
    let fileName = result.recoveryFileName ?? "lody-recovery-\(result.workspaceId).lodykey.json"
    onExportRecovery(json, fileName) { [weak self] saved in
      if saved {
        self?.recoverySaved = true
      }
    }
  }

  func finish() {
    guard case .recovery(let result) = step, recoverySaved else { return }
    onEncryptedComplete(result)
  }
}

struct CreateWorkspaceView: View {
  @ObservedObject var model: CreateWorkspaceModel

  var body: some View {
    Group {
      switch model.step {
      case .form:
        formView
      case .recovery(let result):
        recoveryView(result)
      }
    }
  }

  private var submitTitle: String {
    switch model.kind {
    case .standard:
      return String(localized: "workspace.create.submitButton", bundle: .lody)
    case .encrypted:
      return String(localized: "e2ee.create.submitButton", bundle: .lody)
    }
  }

  private var recoverySaveButtonTitle: String {
    if model.recoverySaved {
      return String(localized: "e2ee.create.recoverySavedButton", bundle: .lody)
    }
    return String(localized: "e2ee.create.saveRecoveryButton", bundle: .lody)
  }

  private var formView: some View {
    Form {
      Section(header: Text(String(localized: "workspace.create.nameSection", bundle: .lody))) {
        TextField(
          String(localized: "workspace.create.namePlaceholder", bundle: .lody),
          text: $model.workspaceName
        )
        .textInputAutocapitalization(.words)
        .autocorrectionDisabled()
        .accessibilityIdentifier("workspace-create-name-field")
      }

      Section(
        header: Text(String(localized: "workspace.create.typeSection", bundle: .lody)),
        footer: model.kind == .standard
          ? Text(String(localized: "workspace.create.standardDescription", bundle: .lody))
          : nil
      ) {
        Picker(
          String(localized: "workspace.create.typeLabel", bundle: .lody),
          selection: $model.kind
        ) {
          Text(String(localized: "workspace.create.typeStandard", bundle: .lody))
            .tag(WorkspaceCreationKind.standard)
          Text(String(localized: "workspace.create.typeEncrypted", bundle: .lody))
            .tag(WorkspaceCreationKind.encrypted)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("workspace-create-mode-picker")

        if model.kind == .encrypted {
          HStack(spacing: 12) {
            Image(systemName: "lock.shield.fill")
              .font(.title2)
              .foregroundColor(.accentColor)
              .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
              Text(String(localized: "e2ee.create.bannerTitle", bundle: .lody))
                .font(.headline)
              Text(String(localized: "e2ee.create.bannerBody", bundle: .lody))
                .font(.footnote)
                .foregroundColor(.secondary)
            }
          }
          .padding(.vertical, 4)
        }
      }

      if model.isStandardBlockedByLimit, let availability = model.availability {
        Section {
          HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
              .foregroundColor(.orange)
              .accessibilityHidden(true)
            Text(
              String.localizedStringWithFormat(
                String(localized: "workspace.create.freeLimitReached", bundle: .lody),
                availability.current,
                availability.limit
              )
            )
            .font(.footnote)
            .foregroundColor(.secondary)
          }
          .padding(.vertical, 4)
          .accessibilityIdentifier("workspace-create-limit-notice")
        }
      }

      if model.kind == .encrypted {
        Section(
          header: Text(String(localized: "e2ee.create.recoverySection", bundle: .lody)),
          footer: Text(String(localized: "e2ee.create.recoveryFooter", bundle: .lody))
        ) {
          SecureField(
            String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
            text: $model.recoveryPassword
          )
          .accessibilityIdentifier("workspace-create-password-field")
          SecureField(
            String(localized: "e2ee.create.confirmPasswordPlaceholder", bundle: .lody),
            text: $model.confirmPassword
          )
          .accessibilityIdentifier("workspace-create-confirm-field")
          if model.passwordMismatch {
            Text(String(localized: "e2ee.create.passwordMismatch", bundle: .lody))
              .font(.footnote)
              .foregroundColor(.red)
          }
        }
      }

      if let error = model.errorMessage {
        Section {
          Text(error)
            .font(.footnote)
            .foregroundColor(.red)
            .accessibilityIdentifier("workspace-create-error")
        }
      }

      Section {
        Button(action: model.submit) {
          HStack {
            Spacer()
            if model.isSubmitting {
              ProgressView()
                .padding(.trailing, 6)
            }
            Text(submitTitle)
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(!model.canSubmit)
        .accessibilityIdentifier("workspace-create-submit-button")
      }
    }
  }

  private func recoveryView(_ result: RuntimeContract.E2eeCreateWorkspaceResult) -> some View {
    Form {
      Section {
        VStack(alignment: .leading, spacing: 8) {
          Label(
            String(localized: "e2ee.create.recoveryRequiredTitle", bundle: .lody),
            systemImage: "key.fill"
          )
          .font(.headline)
          Text(String(localized: "e2ee.create.recoveryRequiredBody", bundle: .lody))
            .font(.footnote)
            .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
      }

      Section(header: Text(String(localized: "e2ee.create.identitySection", bundle: .lody))) {
        VStack(alignment: .leading, spacing: 4) {
          Text(String(localized: "e2ee.create.safetyNumberLabel", bundle: .lody))
            .font(.caption)
            .foregroundColor(.secondary)
          Text(result.safetyNumber)
            .font(.system(.callout, design: .monospaced))
            .accessibilityIdentifier("workspace-create-safety-number")
        }
        VStack(alignment: .leading, spacing: 4) {
          Text(String(localized: "e2ee.create.genesisLabel", bundle: .lody))
            .font(.caption)
            .foregroundColor(.secondary)
          Text(String(result.genesisHash.prefix(24)) + "…")
            .font(.system(.caption, design: .monospaced))
            .foregroundColor(.secondary)
        }
      }

      Section {
        Button(action: model.exportRecoveryFile) {
          HStack {
            Image(systemName: model.recoverySaved ? "checkmark.circle.fill" : "square.and.arrow.up")
              .foregroundColor(model.recoverySaved ? .green : .accentColor)
            Text(recoverySaveButtonTitle)
              .fontWeight(.semibold)
          }
          .frame(minHeight: 44)
        }
        .accessibilityIdentifier("workspace-create-save-recovery-button")
      }

      Section {
        Button(action: model.finish) {
          HStack {
            Spacer()
            Text(String(localized: "e2ee.create.doneButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(!model.recoverySaved)
        .accessibilityIdentifier("workspace-create-done-button")
      }
    }
  }
}

/// Sheet controller presenting unified workspace creation (standard or encrypted).
@MainActor
final class CreateWorkspaceController: UIViewController, UIDocumentPickerDelegate {
  static func present(initialKind: WorkspaceCreationKind = .standard) {
    LodyShell.shared.presentNative(
      CreateWorkspaceController(initialKind: initialKind),
      title: String(localized: "workspace.create.title", bundle: .lody),
      detents: [0.9],
      grabber: true
    )
  }

  private let initialKind: WorkspaceCreationKind
  private let previewMode: Bool
  private let previewAvailability: WorkspaceCreationAvailability?
  private var model: CreateWorkspaceModel!
  private var hostingController: UIHostingController<CreateWorkspaceView>?
  private var tempExportURL: URL?
  private var exportCompletion: (@MainActor (Bool) -> Void)?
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
    previewMode: Bool = false,
    previewAvailability: WorkspaceCreationAvailability? = nil
  ) {
    self.initialKind = initialKind
    self.previewMode = previewMode
    self.previewAvailability = previewAvailability
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "workspace.create.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    if let authObserver { NotificationCenter.default.removeObserver(authObserver) }
    cleanupTempExportFile()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground

    let isPreview = previewMode
    let isHomeFixture = !isPreview && NativeHomeFixture.active
    initialAccountId = AuthSession.shared.snapshot.account?.user.id
    let resolvedPreviewAvailability = previewAvailability
      ?? WorkspaceCreationAvailability(canCreateFree: true, current: 1, limit: 2, hasPendingWorkspace: false)

    model = CreateWorkspaceModel(
      initialKind: initialKind,
      initialAvailability: (isPreview || isHomeFixture) ? resolvedPreviewAvailability : nil,
      checkAvailability: {
        if isPreview || isHomeFixture {
          return resolvedPreviewAvailability
        }
        return await WorkspaceBilling.workspaceCreationAvailability()
      },
      createStandardAction: { name in
        if isPreview {
          return AuthWorkspace(
            id: "ws-standard-preview",
            name: name,
            slug: AuthAPI.makeWorkspaceSlug(name: name, randomSuffix: { "preview" }),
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
            slug: AuthAPI.makeWorkspaceSlug(name: name, randomSuffix: { "fixture" }),
            image: nil,
            contentMode: .plaintext
          )
        }
        return try await AuthSession.shared.createWorkspace(name: name)
      },
      createEncryptedAction: { name, password in
        if isPreview || isHomeFixture {
          return RuntimeContract.E2eeCreateWorkspaceResult(
            workspaceId: "ws-e2ee-preview",
            genesisHash: String(repeating: "a1b2c3d4", count: 8),
            deviceId: String(repeating: "e5f60718", count: 8),
            safetyNumber: "48291 03745 91824 65012 37489 10293",
            recoveryBundleJson: "{\"v\":2,\"kind\":\"lody-e2ee-recovery-bundle\",\"cipher\":{\"alg\":\"AES-256-GCM\"}}",
            recoveryFileName: "lody-recovery-\(name.lowercased().replacingOccurrences(of: " ", with: "-")).lodykey.json"
          )
        }
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        return try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeCreateWorkspace.self,
          RuntimeContract.E2eeCreateWorkspaceParams(name: name, recoveryPassword: password)
        )
      },
      onExportRecovery: { [weak self] json, fileName, completion in
        self?.presentRecoveryExport(json: json, fileName: fileName, completion: completion)
      },
      onStandardComplete: { [weak self] created in
        if !isPreview && !isHomeFixture {
          if let initial = self?.initialAccountId,
             AuthSession.shared.snapshot.account?.user.id == initial {
            CatalogSession.shared.selectWorkspace(created.id)
          }
        }
        self?.close()
      },
      onEncryptedComplete: { [weak self] result in
        self?.cleanupTempExportFile()
        if !isPreview && !isHomeFixture {
          let createdWorkspaceId = result.workspaceId
          let initial = self?.initialAccountId
          Task { @MainActor in
            await AuthSession.shared.restore()
            if let initial, AuthSession.shared.snapshot.account?.user.id == initial {
              CatalogSession.shared.selectWorkspace(createdWorkspaceId)
            }
          }
        }
        self?.close()
      }
    )
    model.onStepChanged = { [weak self] _ in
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
      model.workspaceName = initialKind == .encrypted ? "Quantum Team" : "Design Studio"
    }

    let hosting = UIHostingController(rootView: CreateWorkspaceView(model: model))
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
    isModalInPresentation = lockedInRecovery
    parent?.isModalInPresentation = lockedInRecovery
    navigationController?.isModalInPresentation = lockedInRecovery
    navigationController?.parent?.isModalInPresentation = lockedInRecovery
    let items: [UIBarButtonItem] = lockedInRecovery ? [] : [cancelItem]
    if let parent {
      parent.navigationItem.leftBarButtonItems = items
    } else {
      navigationItem.leftBarButtonItems = items
    }
  }

  private func close() {
    view.endEditing(true)
    cleanupTempExportFile()
    if parent is LodyPageController {
      LodyShell.shared.close(from: self)
    } else {
      dismiss(animated: true)
    }
  }

  private func presentRecoveryExport(
    json: String,
    fileName: String,
    completion: @escaping @MainActor (Bool) -> Void
  ) {
    if previewMode {
      completion(true)
      return
    }
    cleanupTempExportFile()
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("lody-e2ee-export-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let fileURL = dir.appendingPathComponent(fileName)
      try Data(json.utf8).write(to: fileURL, options: [.atomic, .completeFileProtection])
      tempExportURL = fileURL
      exportCompletion = completion
      let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
      picker.delegate = self
      present(picker, animated: true)
    } catch {
      cleanupTempExportFile()
      completion(false)
    }
  }

  nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.cleanupTempExportFile()
      let done = self.exportCompletion
      self.exportCompletion = nil
      done?(!urls.isEmpty)
    }
  }

  nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.cleanupTempExportFile()
      let done = self.exportCompletion
      self.exportCompletion = nil
      done?(false)
    }
  }

  private func cleanupTempExportFile() {
    guard let url = tempExportURL else { return }
    tempExportURL = nil
    try? FileManager.default.removeItem(at: url)
    try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
  }
}
