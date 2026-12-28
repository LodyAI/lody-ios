import LodyCore
import UIKit

@MainActor
struct FilesService {
  var list: @MainActor (RuntimeContract.ListDirParams) async throws -> RuntimeContract.DirectoryListing
  var open: @MainActor (String, String, UIViewController) async -> Void
  static let live = FilesService(list: { params in
    let runtime = try DataRuntime.requireCurrent(workspace: params.workspaceId, user: params.userId)
    return try await runtime.perform(RuntimeContract.Calls.ListDir.self, params)
  }, open: { sessionId, path, controller in
    await FileContentController.open(sessionId: sessionId, path: path, feedback: .live(sessionId: sessionId), from: controller)
  })
}

@MainActor
class FilesController: UIViewController {
  private static let defaultPageLimit = 64
  private static let loadMoreRowId = "action:loadMore"
  private static let reloadRowId = "action:reload"

  private let params: RuntimeContract.ListDirParams
  private let service: FilesService
  private let list = LodyGroupedList(frame: .zero)
  private let loader = AutoRefreshLoader(policy: .transientRead)
  private var entries: [RuntimeContract.DirectoryListingEntriesItem] = []
  private var seenNames = Set<String>()
  private var nextCursor: String?
  private var coverage: RuntimeContract.PageCoverage?
  private var truncated = false
  private var loadedOnce = false
  private var loadingMore = false
  private var stalePagination = false
  private var generation = 0
  private var seenCursors = Set<String>()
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
    generation += 1
    let gen = generation
    loadingMore = false
    stalePagination = false
    seenCursors.removeAll()
    var request = params
    request.cursor = nil
    request.limit = params.limit ?? Self.defaultPageLimit
    let service = service
    loader.load(
      run: {
        .complete(try await service.list(request))
      },
      onLoading: { [weak self] in
        guard let self, gen == self.generation else { return }
        self.error = ""
        self.render()
      },
      onComplete: { [weak self] result, _ in
        guard let self, gen == self.generation else { return }
        switch result {
        case .success(let next):
          self.entries = []
          self.seenNames.removeAll()
          self.appendEntries(next.entries)
          self.nextCursor = next.nextCursor
          self.coverage = next.coverage
          self.truncated = next.truncated
          self.loadedOnce = true
        case .failure(let error):
          let failure = Self.classifyError(error)
          if failure.clearEntries {
            self.entries = []
            self.seenNames.removeAll()
            self.nextCursor = nil
            self.coverage = nil
            self.truncated = false
            self.loadedOnce = false
          }
          self.error = String(localized: String.LocalizationValue(failure.key), bundle: .lody)
        }
        self.render()
      }
    )
  }

  private func loadMore() {
    guard !loadingMore, let cursor = nextCursor else { return }
    guard seenCursors.insert(cursor).inserted else { return }
    let gen = generation
    loadingMore = true
    error = ""
    render()
    var request = params
    request.cursor = cursor
    request.limit = params.limit ?? Self.defaultPageLimit
    Task { [weak self, service] in
      guard let self else { return }
      do {
        let next = try await service.list(request)
        guard gen == self.generation else { return }
        self.appendEntries(next.entries)
        self.nextCursor = next.nextCursor
        if self.coverage == .limited || next.coverage == .limited {
          self.coverage = .limited
        } else {
          self.coverage = next.coverage
        }
        if let coverage = self.coverage {
          self.truncated = coverage == .limited || (coverage == .partial && next.nextCursor != nil)
        } else {
          self.truncated = self.truncated || next.truncated
        }
        self.loadingMore = false
        self.render()
      } catch {
        guard gen == self.generation else { return }
        self.loadingMore = false
        self.seenCursors.remove(cursor)
        let failure = Self.classifyLoadMoreError(error)
        if failure.clearEntries {
          self.entries = []
          self.seenNames.removeAll()
          self.nextCursor = nil
          self.coverage = nil
          self.truncated = false
          self.loadedOnce = false
          self.stalePagination = false
        } else if failure.staleCursor {
          self.nextCursor = nil
          self.stalePagination = true
        }
        self.error = String(localized: String.LocalizationValue(failure.key), bundle: .lody)
        self.render()
      }
    }
  }

  static func classifyError(_ error: Error) -> (key: String, clearEntries: Bool) {
    if let access = FileReadErrorMapper.remoteAccessError(for: error) {
      return (access.localizationKey, true)
    }
    return ("files.error.directory", false)
  }

  static func classifyLoadMoreError(_ error: Error) -> (key: String, clearEntries: Bool, staleCursor: Bool) {
    if let access = FileReadErrorMapper.remoteAccessError(for: error) {
      return (access.localizationKey, true, false)
    }
    if FileReadErrorMapper.isStalePaginationError(error) {
      return ("native.file.error.stale", false, true)
    }
    return ("files.error.directory", false, false)
  }

  private func appendEntries(_ incoming: [RuntimeContract.DirectoryListingEntriesItem]) {
    for entry in incoming {
      if seenNames.insert(entry.name).inserted {
        entries.append(entry)
      }
    }
  }

  private func render() {
    var section = LodyListSection(); section.id = "entries"
    if !loadedOnce {
      section.footer = ""
    } else if !error.isEmpty {
      section.footer = error
    } else if coverage == .limited {
      section.footer = String(localized: "files.limited", bundle: .lody)
    } else if coverage == .partial || nextCursor != nil {
      section.footer = String(localized: "files.partial", bundle: .lody)
    } else if coverage == .complete {
      section.footer = ""
    } else if truncated {
      section.footer = String(localized: "files.truncated", bundle: .lody)
    } else {
      section.footer = ""
    }
    var rows = entries.map { entry in
      var row = LodyListRow(); row.id = "entry:" + entry.name; row.title = entry.name
      row.image = entry.type == .directory ? "folder" : ""
      row.filePath = entry.type == .file ? join(entry.name) : ""
      row.imageTint = entry.type == .file ? "secondary" : ""
      row.action = true; row.navigates = true; row.disclosure = entry.type == .directory
      return row
    }
    if nextCursor != nil {
      var more = LodyListRow()
      more.id = Self.loadMoreRowId
      more.title = loadingMore
        ? String(localized: "common.reading", bundle: .lody)
        : String(localized: "files.loadMore", bundle: .lody)
      more.action = !loadingMore
      rows.append(more)
    } else if stalePagination {
      var refresh = LodyListRow()
      refresh.id = Self.reloadRowId
      refresh.title = String(localized: "session.preview.reload", bundle: .lody)
      refresh.action = true
      rows.append(refresh)
    }
    section.rows = rows
    let placeholder: String
    if !loadedOnce {
      placeholder = error.isEmpty ? String(localized: "common.reading", bundle: .lody) : error
    } else {
      placeholder = String(localized: "files.emptyFolder", bundle: .lody)
    }
    list.setPlaceholder(placeholder)
    list.setSections(section.rows.isEmpty && section.footer.isEmpty ? [] : [section])
  }

  private func join(_ name: String) -> String { params.relativePath.isEmpty ? name : params.relativePath + "/" + name }

  private func press(_ id: String) {
    if id == Self.loadMoreRowId {
      loadMore()
      return
    }
    if id == Self.reloadRowId {
      reload()
      return
    }
    guard let entry = entries.first(where: { "entry:" + $0.name == id }) else { return }
    let path = join(entry.name)
    if entry.type == .directory {
      var next = params
      next.relativePath = path
      next.cursor = nil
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
