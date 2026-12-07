import LodyCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
final class E2EERecoveryModel: ObservableObject {
  @Published var exportPassword = ""
  @Published var importBundleJson = ""
  @Published var importPassword = ""
  @Published var importedFileName: String?
  @Published var isBusy = false
  @Published var statusMessage: String?
  @Published var errorMessage: String?

  private let workspaceId: String?
  private let previewMode: Bool
  let onExportFile: @MainActor (String, String, @escaping @MainActor (Bool) -> Void) -> Void
  let onPickImportFile: @MainActor (@escaping @MainActor (String, String) -> Void) -> Void

  init(
    workspaceId: String?,
    previewMode: Bool = false,
    onExportFile: @escaping @MainActor (String, String, @escaping @MainActor (Bool) -> Void) -> Void,
    onPickImportFile: @escaping @MainActor (@escaping @MainActor (String, String) -> Void) -> Void
  ) {
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    self.onExportFile = onExportFile
    self.onPickImportFile = onPickImportFile
    if previewMode {
      self.importBundleJson = "{\"v\":2,\"kind\":\"lody-e2ee-recovery-bundle\"}"
      self.importedFileName = "lody-recovery-preview.lodykey.json"
    }
  }

  func exportRecovery() {
    guard !isBusy, !exportPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    let password = exportPassword
    Task { @MainActor in
      defer {
        isBusy = false
        exportPassword = ""
      }
      if previewMode {
        onExportFile("{\"v\":2,\"kind\":\"lody-e2ee-recovery-bundle\"}", "lody-recovery-preview.lodykey.json") { [weak self] saved in
          if saved {
            self?.statusMessage = String(localized: "e2ee.recovery.exportSuccess", bundle: .lody)
          }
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
            operation: .export,
            workspaceId: workspaceId,
            password: password
          )
        )
        guard result.ok, let json = result.bundleJson else {
          errorMessage = result.errorCode ?? String(localized: "e2ee.recovery.exportFailed", bundle: .lody)
          return
        }
        let fileName = result.fileName ?? "lody-recovery.lodykey.json"
        onExportFile(json, fileName) { [weak self] saved in
          if saved {
            self?.statusMessage = String(localized: "e2ee.recovery.exportSuccess", bundle: .lody)
          }
        }
      } catch {
        errorMessage = error.localizedDescription
      }
    }
  }

  func pickFileForImport() {
    onPickImportFile { [weak self] name, json in
      self?.importedFileName = name
      self?.importBundleJson = json
      self?.errorMessage = nil
    }
  }

  func restoreFromRecovery() {
    guard !isBusy,
          !importBundleJson.isEmpty,
          !importPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
    isBusy = true
    errorMessage = nil
    statusMessage = nil
    let json = importBundleJson
    let password = importPassword
    Task { @MainActor in
      defer {
        isBusy = false
        importPassword = ""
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
            operation: .restore,
            workspaceId: workspaceId,
            bundleJson: json,
            password: password
          )
        )
        if result.ok {
          importBundleJson = ""
          statusMessage = result.summary ?? String(localized: "e2ee.recovery.restoreSuccess", bundle: .lody)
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

      Section(
        header: Text(String(localized: "e2ee.recovery.exportHeader", bundle: .lody)),
        footer: Text(String(localized: "e2ee.recovery.exportFooter", bundle: .lody))
      ) {
        SecureField(
          String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
          text: $model.exportPassword
        )
        .accessibilityIdentifier("e2ee-recovery-export-password")

        Button(action: model.exportRecovery) {
          Label(
            String(localized: "e2ee.recovery.exportButton", bundle: .lody),
            systemImage: "square.and.arrow.up"
          )
          .frame(minHeight: 44)
        }
        .disabled(model.isBusy || model.exportPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .accessibilityIdentifier("e2ee-recovery-export-button")
      }

      Section(
        header: Text(String(localized: "e2ee.recovery.importHeader", bundle: .lody)),
        footer: Text(String(localized: "e2ee.recovery.importFooter", bundle: .lody))
      ) {
        Button(action: model.pickFileForImport) {
          HStack {
            Label(
              model.importedFileName ?? String(localized: "e2ee.recovery.pickFileButton", bundle: .lody),
              systemImage: "doc.badge.plus"
            )
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .accessibilityIdentifier("e2ee-recovery-pick-button")

        SecureField(
          String(localized: "e2ee.create.passwordPlaceholder", bundle: .lody),
          text: $model.importPassword
        )
        .accessibilityIdentifier("e2ee-recovery-import-password")

        Button(action: model.restoreFromRecovery) {
          HStack {
            Spacer()
            if model.isBusy { ProgressView().padding(.trailing, 6) }
            Text(String(localized: "e2ee.recovery.restoreButton", bundle: .lody))
              .fontWeight(.semibold)
            Spacer()
          }
          .frame(minHeight: 44)
        }
        .disabled(
          model.isBusy ||
          model.importBundleJson.isEmpty ||
          model.importPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
        .accessibilityIdentifier("e2ee-recovery-restore-button")
      }
    }
  }
}

/// Native iOS 16.4+ recovery bundle export and import/restore screen using
/// `UIDocumentPickerViewController` (temporary export files deleted immediately).
@MainActor
final class E2EERecoveryController: UIViewController, UIDocumentPickerDelegate {
  private let workspaceId: String?
  private let previewMode: Bool
  private var model: E2EERecoveryModel!
  private var hostingController: UIHostingController<E2EERecoveryView>?
  private var tempExportURL: URL?
  private var exportCompletion: (@MainActor (Bool) -> Void)?
  private var importCompletion: (@MainActor (String, String) -> Void)?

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
      onExportFile: { [weak self] json, fileName, completion in
        self?.presentExport(json: json, fileName: fileName, completion: completion)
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
  }

  private func presentExport(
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
      .appendingPathComponent("lody-e2ee-recovery-\(UUID().uuidString)", isDirectory: true)
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      let url = dir.appendingPathComponent(fileName)
      try Data(json.utf8).write(to: url, options: [.atomic, .completeFileProtection])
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

  private func presentImport(completion: @escaping @MainActor (String, String) -> Void) {
    if previewMode {
      completion("lody-recovery-preview.lodykey.json", "{\"v\":2,\"kind\":\"lody-e2ee-recovery-bundle\"}")
      return
    }
    importCompletion = completion
    exportCompletion = nil
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.json], asCopy: true)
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
        if let data = try? Data(contentsOf: url), let text = String(data: data, encoding: .utf8) {
          done(url.lastPathComponent, text)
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
