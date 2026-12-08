import LodyCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum RecoveryAuthMethod: String, CaseIterable, Identifiable {
  case password
  case file
  var id: String { rawValue }
}

@MainActor
final class E2EERecoveryModel: ObservableObject {
  @Published var vaultPlan: RuntimeContract.E2eeRecoveryVaultPlan?
  @Published var isLoadingPlan = false
  @Published var setupMethod: RecoveryAuthMethod = .password
  @Published var setupPassword = ""
  @Published var setupFileBase64 = ""
  @Published var setupFileName: String?
  @Published var restoreMethod: RecoveryAuthMethod = .password
  @Published var restorePassword = ""
  @Published var restoreFileBase64 = ""
  @Published var restoreFileName: String?
  @Published var isBusy = false
  @Published var statusMessage: String?
  @Published var errorMessage: String?

  private let workspaceId: String?
  private let previewMode: Bool
  let onExportData: @MainActor @Sendable (Data, String, @escaping @MainActor @Sendable (Bool) -> Void) -> Void
  let onPickImportFile: @MainActor @Sendable (@escaping @MainActor @Sendable (String, Data) -> Void) -> Void

  init(
    workspaceId: String?,
    previewMode: Bool = false,
    onExportData: @escaping @MainActor @Sendable (Data, String, @escaping @MainActor @Sendable (Bool) -> Void) -> Void,
    onPickImportFile: @escaping @MainActor @Sendable (@escaping @MainActor @Sendable (String, Data) -> Void) -> Void
  ) {
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    self.onExportData = onExportData
    self.onPickImportFile = onPickImportFile
    if previewMode {
      self.vaultPlan = RuntimeContract.E2eeRecoveryVaultPlan(
        hasVault: true,
        replacing: false,
        hasPassword: true,
        hasFile: false,
        passkeyCount: 0,
        vaultId: "preview-vault",
        workspaces: [
          RuntimeContract.E2eeRecoveryVaultWorkspaceStatus(
            workspaceId: workspaceId ?? "ws-preview",
            name: "Preview Workspace",
            genesisHash: String(repeating: "a", count: 64),
            covered: true,
            backedUp: true
          ),
        ]
      )
    }
  }

  var isCurrentWorkspaceBackedUp: Bool {
    guard let plan = vaultPlan else { return false }
    if let workspaceId {
      return plan.workspaces.first(where: { $0.workspaceId == workspaceId })?.backedUp == true
    }
    return plan.workspaces.contains(where: { $0.backedUp })
  }

  var needsLegacyFilePassword: Bool {
    guard restoreMethod == .file, !restoreFileBase64.isEmpty,
          let data = Data(base64Encoded: restoreFileBase64),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let version = obj["v"] as? Int,
          let kind = obj["kind"] as? String else {
      return false
    }
    return version == 2 && kind == "lody-e2ee-recovery-bundle"
  }

  func loadPlan() {
    guard !previewMode, !isLoadingPlan else { return }
    isLoadingPlan = true
    Task { @MainActor in
      defer { isLoadingPlan = false }
      guard let runtime = DataRuntime.current else { return }
      do {
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeRecovery.self,
          RuntimeContract.E2eeRecoveryParams(
            operation: .vaultPlan,
            workspaceId: workspaceId
          )
        )
        if result.ok, let plan = result.vaultPlan {
          vaultPlan = plan
        }
      } catch {
        // Non-fatal: keep setup/restore usable even if plan query fails.
      }
    }
  }

  func pickFileForSetup() {
    onPickImportFile { [weak self] name, data in
      self?.setupFileName = name
      self?.setupFileBase64 = data.base64EncodedString()
      self?.errorMessage = nil
    }
  }

  func pickFileForRestore() {
    onPickImportFile { [weak self] name, data in
      self?.restoreFileName = name
      self?.restoreFileBase64 = data.base64EncodedString()
      self?.errorMessage = nil
    }
  }

  var canSubmitSetup: Bool {
    guard !isBusy else { return false }
    switch setupMethod {
    case .password:
      return !setupPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .file:
      if vaultPlan?.hasVault == true {
        return !setupFileBase64.isEmpty
      }
      return true
    }
  }

  func setupCloudVault() {
    guard canSubmitSetup else { return }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    let method = setupMethod
    let password = setupPassword
    let existingFileBase64 = setupFileBase64
    Task { @MainActor in
      defer {
        isBusy = false
        setupPassword = ""
        setupFileBase64 = ""
      }
      if previewMode {
        if method == .file {
          onExportData(Data("preview-recovery-file".utf8), "lody-recovery-preview.lody-recovery") { [weak self = self] saved in
            if saved {
              self?.statusMessage = String(localized: "e2ee.recovery.vaultSetupSuccess", bundle: .lody)
            }
          }
        } else {
          statusMessage = String(localized: "e2ee.recovery.vaultSetupSuccess", bundle: .lody)
        }
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeRecovery.self,
          RuntimeContract.E2eeRecoveryParams(
            operation: .vaultSetup,
            workspaceId: workspaceId,
            fileBase64: method == .file && !existingFileBase64.isEmpty ? existingFileBase64 : nil,
            password: method == .password ? password : nil,
            method: method == .file ? .file : .password
          )
        )
        guard result.ok else {
          errorMessage = result.errorCode ?? String(localized: "e2ee.recovery.exportFailed", bundle: .lody)
          return
        }
        if let fileBase64 = result.fileBase64, let data = Data(base64Encoded: fileBase64) {
          let fileName = result.fileName ?? "lody-recovery.lody-recovery"
          onExportData(data, fileName) { [weak self = self] saved in
            if saved {
              self?.statusMessage = String(localized: "e2ee.recovery.vaultSetupSuccess", bundle: .lody)
              self?.loadPlan()
            }
          }
        } else {
          statusMessage = result.summary ?? String(localized: "e2ee.recovery.vaultSetupSuccess", bundle: .lody)
          loadPlan()
        }
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  var canSubmitRestore: Bool {
    guard !isBusy else { return false }
    switch restoreMethod {
    case .password:
      return !restorePassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    case .file:
      if restoreFileBase64.isEmpty { return false }
      if needsLegacyFilePassword {
        return !restorePassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }
      return true
    }
  }

  func restoreFromCloudVault() {
    guard canSubmitRestore else { return }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    let method = restoreMethod
    let password = restorePassword
    let fileBase64 = restoreFileBase64
    Task { @MainActor in
      defer {
        isBusy = false
        restorePassword = ""
      }
      if previewMode {
        statusMessage = String(localized: "e2ee.recovery.restoreSuccess", bundle: .lody)
        return
      }
      do {
        guard let runtime = DataRuntime.current else {
          throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
        }
        let result = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeRecovery.self,
          RuntimeContract.E2eeRecoveryParams(
            operation: .vaultRestore,
            workspaceId: workspaceId,
            fileBase64: method == .file ? fileBase64 : nil,
            password: !password.isEmpty ? password : nil,
            method: method == .file ? .file : .password
          )
        )
        if result.ok {
          restoreFileBase64 = ""
          statusMessage = result.summary ?? String(localized: "e2ee.recovery.restoreSuccess", bundle: .lody)
          loadPlan()
        } else {
          errorMessage = result.errorCode ?? String(localized: "e2ee.recovery.restoreFailed", bundle: .lody)
        }
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }
}

private struct E2EERecoveryView: View {
  @ObservedObject var model: E2EERecoveryModel

  var body: some View {
    Form {
      if let status = model.statusMessage {
        Section {
          Label(status, systemImage: "checkmark.circle.fill")
            .foregroundColor(.green)
            .font(.footnote)
            .accessibilityIdentifier("e2ee-recovery-status-banner")
        }
      }
      if let error = model.errorMessage {
        Section {
          Text(error)
            .foregroundColor(.red)
            .font(.footnote)
        }
      }

      Section(header: Text(String(localized: "e2ee.recovery.vaultStatusHeader", bundle: .lody))) {
        if model.isLoadingPlan && model.vaultPlan == nil {
          HStack {
            Spacer()
            ProgressView()
            Spacer()
          }
        } else if let plan = model.vaultPlan {
          HStack {
            Text(String(localized: "e2ee.recovery.vaultStateLabel", bundle: .lody))
            Spacer()
            Text(
              plan.hasVault
                ? String(localized: "e2ee.recovery.vaultStateConfigured", bundle: .lody)
                : String(localized: "e2ee.recovery.vaultStateNotConfigured", bundle: .lody)
            )
            .foregroundColor(plan.hasVault ? .green : .secondary)
          }
          if plan.hasVault {
            HStack {
              Text(String(localized: "e2ee.recovery.vaultMethodsLabel", bundle: .lody))
              Spacer()
              Text(methodsDescription(plan))
                .foregroundColor(.secondary)
            }
            HStack {
              Text(String(localized: "e2ee.recovery.workspaceBackupLabel", bundle: .lody))
              Spacer()
              Text(
                model.isCurrentWorkspaceBackedUp
                  ? String(localized: "e2ee.recovery.workspaceBackedUp", bundle: .lody)
                  : String(localized: "e2ee.recovery.workspaceNotBackedUp", bundle: .lody)
              )
              .foregroundColor(model.isCurrentWorkspaceBackedUp ? .green : .orange)
            }
          }
        }
      }

      Section(
        header: Text(String(localized: "e2ee.recovery.exportHeader", bundle: .lody)),
        footer: Text(String(localized: "e2ee.recovery.exportFooter", bundle: .lody))
      ) {
        Picker(
          String(localized: "e2ee.recovery.methodLabel", bundle: .lody),
          selection: $model.setupMethod
        ) {
          Text(String(localized: "e2ee.recovery.methodPassword", bundle: .lody))
            .tag(RecoveryAuthMethod.password)
          Text(String(localized: "e2ee.recovery.methodFile", bundle: .lody))
            .tag(RecoveryAuthMethod.file)
        }
        .pickerStyle(.segmented)

        if model.setupMethod == .password {
          SecureField(
            String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
            text: $model.setupPassword
          )
          .accessibilityIdentifier("e2ee-recovery-export-password")
        } else if model.vaultPlan?.hasVault == true {
          Button(action: model.pickFileForSetup) {
            HStack {
              Label(
                model.setupFileName ?? String(localized: "e2ee.recovery.pickFileButton", bundle: .lody),
                systemImage: "doc.badge.plus"
              )
              Spacer()
            }
            .frame(minHeight: 44)
          }
        }

        Button(action: model.setupCloudVault) {
          Label(
            String(localized: "e2ee.recovery.exportButton", bundle: .lody),
            systemImage: "icloud.and.arrow.up"
          )
          .frame(minHeight: 44)
        }
        .disabled(!model.canSubmitSetup)
        .accessibilityIdentifier("e2ee-recovery-export-button")
      }

      Section(
        header: Text(String(localized: "e2ee.recovery.importHeader", bundle: .lody)),
        footer: Text(String(localized: "e2ee.recovery.importFooter", bundle: .lody))
      ) {
        Picker(
          String(localized: "e2ee.recovery.methodLabel", bundle: .lody),
          selection: $model.restoreMethod
        ) {
          Text(String(localized: "e2ee.recovery.methodPassword", bundle: .lody))
            .tag(RecoveryAuthMethod.password)
          Text(String(localized: "e2ee.recovery.methodFile", bundle: .lody))
            .tag(RecoveryAuthMethod.file)
        }
        .pickerStyle(.segmented)

        if model.restoreMethod == .file {
          Button(action: model.pickFileForRestore) {
            HStack {
              Label(
                model.restoreFileName ?? String(localized: "e2ee.recovery.pickFileButton", bundle: .lody),
                systemImage: "doc.badge.plus"
              )
              Spacer()
            }
            .frame(minHeight: 44)
          }
          .accessibilityIdentifier("e2ee-recovery-pick-button")
        }

        if model.restoreMethod == .password || model.needsLegacyFilePassword {
          SecureField(
            String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
            text: $model.restorePassword
          )
          .accessibilityIdentifier("e2ee-recovery-import-password")
        }

        Button(action: model.restoreFromCloudVault) {
          HStack {
            Spacer()
            if model.isBusy { ProgressView().padding(.trailing, 6) }
            Text(String(localized: "e2ee.recovery.restoreButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(!model.canSubmitRestore)
        .accessibilityIdentifier("e2ee-recovery-restore-button")
      }
    }
  }

  private func methodsDescription(_ plan: RuntimeContract.E2eeRecoveryVaultPlan) -> String {
    var parts: [String] = []
    if plan.hasPassword {
      parts.append(String(localized: "e2ee.recovery.methodPassword", bundle: .lody))
    }
    if plan.hasFile {
      parts.append(String(localized: "e2ee.recovery.methodFile", bundle: .lody))
    }
    if plan.passkeyCount > 0 {
      parts.append(String(localized: "e2ee.recovery.methodPasskey", bundle: .lody))
    }
    return parts.isEmpty ? "—" : parts.joined(separator: " · ")
  }
}

/// Native iOS 16.4+ Cloud Recovery Vault screen supporting upstream Argon2id
/// Recovery Password, binary `vault-v1` Recovery File, and legacy `.lodykey.json`
/// bundles via `UIDocumentPickerViewController` (temporary export files use
/// `.completeFileProtection` and are deleted immediately).
@MainActor
final class E2EERecoveryController: UIViewController, UIDocumentPickerDelegate {
  private let workspaceId: String?
  private let previewMode: Bool
  private var model: E2EERecoveryModel!
  private var hostingController: UIHostingController<E2EERecoveryView>?
  private var tempExportURL: URL?
  private var exportCompletion: (@MainActor @Sendable (Bool) -> Void)?
  private var importCompletion: (@MainActor @Sendable (String, Data) -> Void)?

  init(workspaceId: String? = nil, previewMode: Bool = false) {
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.recovery.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    cleanupTempExportFile()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground
    model = E2EERecoveryModel(
      workspaceId: workspaceId,
      previewMode: previewMode,
      onExportData: { [weak self] data, fileName, completion in
        self?.presentExport(data: data, fileName: fileName, completion: completion)
      },
      onPickImportFile: { [weak self] completion in
        self?.presentImport(completion: completion)
      }
    )
    let hosting = UIHostingController(rootView: E2EERecoveryView(model: model))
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
    model.loadPlan()
  }

  private func presentExport(
    data: Data,
    fileName: String,
    completion: @escaping @MainActor @Sendable (Bool) -> Void
  ) {
    if previewMode {
      completion(true)
      return
    }
    cleanupTempExportFile()
    let dir = FileManager.default.temporaryDirectory
      .appendingPathComponent("lody-e2ee-recovery-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let url = dir.appendingPathComponent(fileName)
      try data.write(to: url, options: [.atomic, .completeFileProtection])
      tempExportURL = url
      exportCompletion = completion
      importCompletion = nil
      let picker = UIDocumentPickerViewController(forExporting: [url], asCopy: true)
      picker.delegate = self
      present(picker, animated: true)
    } catch {
      cleanupTempExportFile()
      completion(false)
    }
  }

  private func presentImport(completion: @escaping @MainActor @Sendable (String, Data) -> Void) {
    if previewMode {
      completion("lody-recovery-preview.lody-recovery", Data("preview-recovery-file".utf8))
      return
    }
    importCompletion = completion
    exportCompletion = nil
    let picker = UIDocumentPickerViewController(
      forOpeningContentTypes: [.data, .item, .json],
      asCopy: true
    )
    picker.delegate = self
    present(picker, animated: true)
  }

  nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      if let done = self.exportCompletion {
        self.exportCompletion = nil
        self.cleanupTempExportFile()
        done(!urls.isEmpty)
        return
      }
      if let done = self.importCompletion, let url = urls.first {
        self.importCompletion = nil
        if let data = try? Data(contentsOf: url) {
          done(url.lastPathComponent, data)
        }
      }
    }
  }

  nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    Task { @MainActor [weak self] in
      guard let self else { return }
      self.cleanupTempExportFile()
      let done = self.exportCompletion
      self.exportCompletion = nil
      self.importCompletion = nil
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
