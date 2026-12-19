import LodyCore
import UIKit

/// Hands a new recovery file to the user while the runtime waits. The runtime uploads the entry
/// this file opens only after `ok`, so `ok` means: saved by the user, read back and identical.
@MainActor
final class E2EERecoveryFileSaver: NSObject, UIDocumentPickerDelegate {
  static let shared = E2EERecoveryFileSaver()

  /// The recovery page that started the action. Without one on screen nothing is saved.
  weak var presenter: UIViewController?

  private weak var picker: UIDocumentPickerViewController?
  private var waiting: CheckedContinuation<URL?, Never>?

  func execute(
    _ params: RuntimeContract.E2eeSaveFileParams,
    from explicitPresenter: UIViewController? = nil
  ) async -> RuntimeContract.E2eeSaveFileResult {
    if waiting != nil {
      guard picker?.viewIfLoaded?.window == nil else { return .init(ok: false, errorCode: "e2ee_recovery_file_failed") }
      // The page under an earlier sheet was closed, which calls no delegate method.
      finish(nil)
    }
    let activePresenter = explicitPresenter ?? presenter
    guard let data = Data(base64Encoded: params.dataBase64), !data.isEmpty,
          let activePresenter, activePresenter.viewIfLoaded?.window != nil, activePresenter.presentedViewController == nil else {
      return .init(ok: false, errorCode: "e2ee_recovery_file_failed")
    }
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("lody-e2ee-recovery-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = directory.appendingPathComponent((params.fileName as NSString).lastPathComponent)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: source, options: [.atomic, .completeFileProtection])
    } catch {
      return .init(ok: false, errorCode: "e2ee_recovery_file_failed")
    }
    let saved = await withCheckedContinuation { (continuation: CheckedContinuation<URL?, Never>) in
      waiting = continuation
      let picker = UIDocumentPickerViewController(forExporting: [source], asCopy: true)
      picker.delegate = self
      self.picker = picker
      activePresenter.present(picker, animated: true)
    }
    guard let saved else { return .init(ok: false, errorCode: "e2ee_recovery_file_cancelled") }
    let identical = await Task.detached { E2EERecoveryFileSaver.holds(data, at: saved) }.value
    return identical ? .init(ok: true) : .init(ok: false, errorCode: "e2ee_recovery_file_unreadable")
  }

  nonisolated static func holds(_ data: Data, at url: URL) -> Bool {
    let scoped = url.startAccessingSecurityScopedResource()
    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
    var failure: NSError?
    var identical = false
    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &failure) { location in
      identical = (try? Data(contentsOf: location)) == data
    }
    return failure == nil && identical
  }

  nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    Task { @MainActor [weak self] in self?.finish(urls.first) }
  }

  nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    Task { @MainActor [weak self] in self?.finish(nil) }
  }

  private func finish(_ url: URL?) {
    let continuation = waiting
    waiting = nil
    picker = nil
    continuation?.resume(returning: url)
  }
}
