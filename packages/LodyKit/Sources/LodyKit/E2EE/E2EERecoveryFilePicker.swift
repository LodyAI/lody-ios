import UIKit
import UniformTypeIdentifiers

/// Opens a recovery file the user already has. `E2EERecoveryFileSaver` saves new ones.
@MainActor
final class E2EERecoveryFilePicker: NSObject, UIDocumentPickerDelegate {
  nonisolated static let maxFileBytes = 1024 * 1024

  enum ReadError: Error, Equatable {
    case tooLarge
    case unreadable
  }

  private let previewMode: Bool
  private var chosen: (@MainActor (E2EERecoveryDraft.File) -> Void)?
  private var failed: (@MainActor (String) -> Void)?

  init(previewMode: Bool) {
    self.previewMode = previewMode
  }

  func choose(
    from presenter: UIViewController,
    completion: @escaping @MainActor (E2EERecoveryDraft.File) -> Void,
    onError: (@MainActor (String) -> Void)? = nil
  ) {
    guard !previewMode else {
      return completion(.init(name: "lody-recovery-preview.lody-recovery", data: Data("preview".utf8)))
    }
    chosen = completion
    failed = onError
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

  nonisolated static func readCapped(url: URL, maxBytes: Int = maxFileBytes) throws -> Data {
    let scoped = url.startAccessingSecurityScopedResource()
    defer {
      if scoped { url.stopAccessingSecurityScopedResource() }
      removeTemporaryCopy(at: url)
    }
    if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) {
      if values.isRegularFile == false {
        throw ReadError.unreadable
      }
      if let size = values.fileSize, size > maxBytes {
        throw ReadError.tooLarge
      }
    }
    let handle: FileHandle
    do {
      handle = try FileHandle(forReadingFrom: url)
    } catch {
      throw ReadError.unreadable
    }
    defer { try? handle.close() }
    let data: Data
    do {
      data = try handle.read(upToCount: maxBytes + 1) ?? Data()
    } catch {
      throw ReadError.unreadable
    }
    if data.count > maxBytes {
      throw ReadError.tooLarge
    }
    return data
  }

  nonisolated static func removeTemporaryCopy(at url: URL) {
    let resolvedFile = url.resolvingSymlinksInPath().standardizedFileURL.path
    let resolvedTemp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL.path
    let tempPrefix = resolvedTemp.hasSuffix("/") ? resolvedTemp : resolvedTemp + "/"
    if resolvedFile.hasPrefix(tempPrefix) || resolvedFile.contains("-Inbox/") {
      try? FileManager.default.removeItem(at: url)
    }
  }

  private func finish(_ url: URL?) {
    let chosen = chosen
    let failed = failed
    self.chosen = nil
    self.failed = nil
    guard let chosen, let url else { return }
    let fileName = url.lastPathComponent
    Task.detached(priority: .userInitiated) {
      do {
        let data = try Self.readCapped(url: url, maxBytes: Self.maxFileBytes)
        await MainActor.run {
          chosen(.init(name: fileName, data: data))
        }
      } catch ReadError.tooLarge {
        await MainActor.run {
          failed?(String(localized: "e2ee.recovery.fileTooLarge", bundle: .lody))
        }
      } catch {
        await MainActor.run {
          failed?(
            E2EERecoveryMessage.text(code: "e2ee_recovery_file_unreadable")
              ?? String(localized: "e2ee.recovery.error.fileUnreadable", bundle: .lody)
          )
        }
      }
    }
  }
}
