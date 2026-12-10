import UIKit
import UniformTypeIdentifiers

/// Saves and opens recovery files through the system file picker. The temporary copy used for
/// saving is protected and removed as soon as the picker closes.
@MainActor
final class E2EERecoveryFiles: NSObject, UIDocumentPickerDelegate {
  private let previewMode: Bool
  private var temporary: URL?
  private var saved: (@MainActor (Bool) -> Void)?
  private var chosen: (@MainActor (E2EERecoveryDraft.File) -> Void)?

  init(previewMode: Bool) {
    self.previewMode = previewMode
  }

  isolated deinit { removeTemporary() }

  func save(_ file: E2EERecoveryDraft.File, from presenter: UIViewController, completion: @escaping @MainActor (Bool) -> Void) {
    guard !previewMode else { return completion(true) }
    removeTemporary()
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("lody-e2ee-recovery-\(UUID().uuidString)", isDirectory: true)
    let url = directory.appendingPathComponent(file.name)
    do {
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      temporary = directory
      try file.data.write(to: url, options: [.atomic, .completeFileProtection])
    } catch {
      removeTemporary()
      return completion(false)
    }
    saved = completion
    chosen = nil
    present(UIDocumentPickerViewController(forExporting: [url], asCopy: true), from: presenter)
  }

  func choose(from presenter: UIViewController, completion: @escaping @MainActor (E2EERecoveryDraft.File) -> Void) {
    guard !previewMode else {
      return completion(.init(name: "lody-recovery-preview.lody-recovery", data: Data("preview".utf8)))
    }
    chosen = completion
    saved = nil
    present(UIDocumentPickerViewController(forOpeningContentTypes: [.data, .item, .json], asCopy: true), from: presenter)
  }

  private func present(_ picker: UIDocumentPickerViewController, from presenter: UIViewController) {
    picker.delegate = self
    presenter.present(picker, animated: true)
  }

  nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
    Task { @MainActor [weak self] in self?.finish(urls.first) }
  }

  nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
    Task { @MainActor [weak self] in self?.finish(nil) }
  }

  private func finish(_ url: URL?) {
    let saved = saved, chosen = chosen
    self.saved = nil
    self.chosen = nil
    removeTemporary()
    saved?(url != nil)
    if let chosen, let url, let data = try? Data(contentsOf: url) {
      chosen(.init(name: url.lastPathComponent, data: data))
    }
  }

  private func removeTemporary() {
    guard let temporary else { return }
    self.temporary = nil
    try? FileManager.default.removeItem(at: temporary)
  }
}
