import LodyCore
import UIKit

@MainActor
struct FilesService {
  var list: @MainActor (RuntimeContract.ListDirParams) async throws -> RuntimeContract.DirectoryListing
  var open: @MainActor (String, String, UIViewController) async -> Void
  static let live = FilesService(list: { params in
    guard let runtime = DataRuntime.current, runtime.workspace == params.workspaceId, runtime.userId == params.userId else {
      throw DataRuntime.failure("not_ready", String(localized: "native.runtime.sessionNotSynced", bundle: .lody))
    }
    return try await runtime.perform(RuntimeContract.Calls.ListDir.self, params)
  }, open: { sessionId, path, controller in
    await FileContentController.open(sessionId: sessionId, path: path, feedback: .live(sessionId: sessionId), from: controller)
  })
}

@MainActor
class FilesController: UIViewController {
  private let params: RuntimeContract.ListDirParams
  private let service: FilesService
  private let list = LodyGroupedList(frame: .zero)
  private let loader = AutoRefreshLoader(policy: .transientRead)
  private var listing: RuntimeContract.DirectoryListing?
  private var error = ""
  private var opening = false

  init(params: RuntimeContract.ListDirParams, service: FilesService = .live) {
    self.params = params; self.service = service
    super.init(nibName: nil, bundle: nil)
  }
  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    SettingsPage.host(list, in: self) { [weak self] name, body in
      if name == "rowPress", let id = body["id"] as? String { self?.press(id) }
    }
    reload()
  }

  private func reload() {
    let params = params
    let service = service
    loader.load(
      run: {
        .complete(try await service.list(params))
      },
      onLoading: { [weak self] in
        guard let self else { return }
        self.error = ""
        self.render()
      },
      onComplete: { [weak self] result, _ in
        guard let self else { return }
        switch result {
        case .success(let next):
          self.listing = next
        case .failure(let error):
          let archived = AutoRefreshClassifier.containsToken("permission_denied", in: "\(error.localizedDescription) \(String(describing: error))".lowercased())
          let key = archived ? "files.error.archived" : "files.error.directory"
          self.error = String(localized: String.LocalizationValue(key), bundle: .lody)
        }
        self.render()
      }
    )
  }

  private func render() {
    var section = LodyListSection(); section.id = "entries"
    if listing == nil {
      section.footer = ""
    } else if error.isEmpty && listing?.truncated == true {
      section.footer = String(localized: "files.truncated", bundle: .lody)
    } else {
      section.footer = error
    }
    section.rows = (listing?.entries ?? []).map { entry in
      var row = LodyListRow(); row.id = "entry:" + entry.name; row.title = entry.name
      row.image = entry.type == .directory ? "folder" : ""
      row.filePath = entry.type == .file ? join(entry.name) : ""
      row.imageTint = entry.type == .file ? "secondary" : ""
      row.action = true; row.navigates = true; row.disclosure = entry.type == .directory
      return row
    }
    let placeholder: String
    if listing == nil {
      placeholder = error.isEmpty ? String(localized: "common.reading", bundle: .lody) : error
    } else {
      placeholder = String(localized: "files.emptyFolder", bundle: .lody)
    }
    list.setPlaceholder(placeholder)
    list.setSections(section.rows.isEmpty && section.footer.isEmpty ? [] : [section])
  }

  private func join(_ name: String) -> String { params.relativePath.isEmpty ? name : params.relativePath + "/" + name }

  private func press(_ id: String) {
    guard let entry = listing?.entries.first(where: { "entry:" + $0.name == id }) else { return }
    let path = join(entry.name)
    if entry.type == .directory {
      var next = params; next.relativePath = path
      LodyShell.shared.pushNative(FilesController(params: next, service: service), title: entry.name, from: self)
      return
    }
    guard !opening else { return }
    opening = true
    Task { [weak self, service, params] in
      guard let self else { return }
      await service.open(params.sessionId, path, self)
      opening = false
    }
  }
}
