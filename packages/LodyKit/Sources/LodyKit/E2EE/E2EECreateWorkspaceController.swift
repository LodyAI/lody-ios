import LodyCore
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Native wizard for creating a post-quantum E2EE 0.21 workspace and enforcing
/// encrypted recovery bundle export (temporary export file deleted immediately after use).
@MainActor
final class E2EECreateWorkspaceController: UIViewController, UIDocumentPickerDelegate {
  private let previewMode: Bool
  private var model: E2EECreateWorkspaceModel!
  private var hostingController: UIHostingController<E2EECreateWorkspaceView>?
  private var tempExportURL: URL?
  private var exportCompletion: (@MainActor (Bool) -> Void)?

  init(previewMode: Bool = false) {
    self.previewMode = previewMode
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.create.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    cleanupTempExportFile()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .systemGroupedBackground

    let isPreview = previewMode
    model = E2EECreateWorkspaceModel(
      requiresRecoveryPassword: isPreview || DataRuntime.current?.backendKind == .rust,
      createAction: { name, password in
        if isPreview {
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
      onComplete: { [weak self] result in
        self?.cleanupTempExportFile()
        if !isPreview {
          let createdWorkspaceId = result.workspaceId
          Task { @MainActor in
            await AuthSession.shared.restore()
            CatalogSession.shared.selectWorkspace(createdWorkspaceId)
          }
        }
        self?.dismiss(animated: true)
      }
    )

    if previewMode {
      model.workspaceName = "Quantum Team"
      model.recoveryPassword = "preview-password"
      model.confirmPassword = model.recoveryPassword
    }

    let hosting = UIHostingController(rootView: E2EECreateWorkspaceView(model: model))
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
