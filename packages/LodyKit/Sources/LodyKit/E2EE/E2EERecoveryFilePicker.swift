import UIKit
import UniformTypeIdentifiers

/// Opens a recovery file the user already has. `E2EERecoveryFileSaver` saves new ones.
@MainActor
final class E2EERecoveryFilePicker: NSObject, UIDocumentPickerDelegate {
  private let previewMode: Bool
  private var chosen: (@MainActor (E2EERecoveryDraft.File) -> Void)?

  init(previewMode: Bool) {
    self.previewMode = previewMode
  }

  func choose(from presenter: UIViewController, completion: @escaping @MainActor (E2EERecoveryDraft.File) -> Void) {
    guard !previewMode else {
      return completion(.init(name: "lody-recovery-preview.lody-recovery", data: Data("preview".utf8)))
    }
    chosen = completion
    let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .item, .json], asCopy: true)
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
    let chosen = chosen
    self.chosen = nil
    if let chosen, let url, let data = try? Data(contentsOf: url) {
      chosen(.init(name: url.lastPathComponent, data: data))
    }
  }
}
