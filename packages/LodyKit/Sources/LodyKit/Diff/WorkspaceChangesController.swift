import LodyCore
import UIKit

@MainActor
class WorkspaceChangesController: UIViewController {
  private static let defaultPageLimit = 64
  private static let loadMoreRowId = "action:loadMore"
  private static let reloadRowId = "action:reload"

  let sessionId: String
  let feedback: PreviewFeedback?
  let service: FileDiffService
  private let list = LodyGroupedList(frame: .zero)
  private let loader = AutoRefreshLoader(policy: .transientRead)
  private var result: RuntimeContract.WorkspaceChangesOk?
  private var seenPaths = Set<String>()
  private var seenCursors = Set<String>()
  private var loadingMore = false
  private var stalePagination = false
  private var generation = 0
  private var error = ""
  private var loading = true

  init(sessionId: String, feedback: PreviewFeedback? = nil, service: FileDiffService = .live) {
    self.sessionId = sessionId
    self.feedback = feedback
    self.service = service
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "workspaceChanges.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    list.forwarded = { [weak self] name, body in self?.event(name, body) }
    view.addSubview(list)
    refresh()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    renderHeader()
  }

  private func refresh() {
    generation += 1
    let gen = generation
    loadingMore = false
    stalePagination = false
    seenCursors.removeAll()
    let sessionId = sessionId
    let service = service
    loader.load(
      run: {
        try await service.changes(sessionId, nil, Self.defaultPageLimit).autoRefreshOutcome
      },
      onLoading: { [weak self] in
        guard let self, gen == self.generation else { return }
        self.loading = true
        self.error = ""
        self.result = nil
        self.seenPaths.removeAll()
        self.render()
      },
      onComplete: { [weak self] next, _ in
        guard let self, gen == self.generation else { return }
        switch next {
        case .success(.ok(let value)):
          self.seenPaths.removeAll()
          var deduped: [RuntimeContract.WorkspaceChangesOkFilesItem] = []
          for file in value.files where self.seenPaths.insert(file.path).inserted {
            deduped.append(file)
          }
          self.result = RuntimeContract.WorkspaceChangesOk(
            base: value.base,
            files: deduped,
            nextCursor: value.nextCursor,
            coverage: value.coverage
          )
        case .success(.unavailable(let value)):
          let failure = Self.classifyUnavailable(reason: value.reason)
          self.error = String(localized: String.LocalizationValue(failure.key), bundle: .lody)
        case .failure(let error):
          let failure = Self.classifyError(error)
          self.error = String(localized: String.LocalizationValue(failure.key), bundle: .lody)
        }
        self.loading = false
        self.render()
      }
    )
  }

  private func loadMore() {
    guard !loading, !loadingMore, let current = result, let cursor = current.nextCursor else { return }
    guard seenCursors.insert(cursor).inserted else { return }
    let gen = generation
    loadingMore = true
    error = ""
    render()
    let sessionId = sessionId
    let service = service
    Task { [weak self] in
      guard let self else { return }
      do {
        let next = try await service.changes(sessionId, cursor, Self.defaultPageLimit)
        guard gen == self.generation else { return }
        switch next {
        case .ok(let page):
          var files = current.files
          for file in page.files where self.seenPaths.insert(file.path).inserted {
            files.append(file)
          }
          let mergedCoverage: RuntimeContract.PageCoverage?
          if current.coverage == .limited || page.coverage == .limited {
            mergedCoverage = .limited
          } else {
            mergedCoverage = page.coverage
          }
          self.result = RuntimeContract.WorkspaceChangesOk(
            base: page.base,
            files: files,
            nextCursor: page.nextCursor,
            coverage: mergedCoverage
          )
        case .unavailable(let value):
          self.seenCursors.remove(cursor)
          let failure = Self.classifyLoadMoreUnavailable(reason: value.reason)
          if failure.clearResults {
            self.result = nil
            self.seenPaths.removeAll()
            self.stalePagination = false
          } else if failure.staleCursor {
            self.result = RuntimeContract.WorkspaceChangesOk(
              base: current.base,
              files: current.files,
              nextCursor: nil,
              coverage: current.coverage
            )
            self.stalePagination = true
          }
          self.error = String(localized: String.LocalizationValue(failure.key), bundle: .lody)
        }
        self.loadingMore = false
        self.render()
      } catch {
        guard gen == self.generation else { return }
        self.loadingMore = false
        self.seenCursors.remove(cursor)
        let failure = Self.classifyLoadMoreError(error)
        if failure.clearResults {
          self.result = nil
          self.seenPaths.removeAll()
          self.stalePagination = false
        } else if failure.staleCursor {
          self.result = RuntimeContract.WorkspaceChangesOk(
            base: current.base,
            files: current.files,
            nextCursor: nil,
            coverage: current.coverage
          )
          self.stalePagination = true
        }
        self.error = String(localized: String.LocalizationValue(failure.key), bundle: .lody)
        self.render()
      }
    }
  }

  static func classifyUnavailable(reason: String) -> (key: String, clearResults: Bool) {
    if let access = FileReadErrorMapper.remoteAccessError(forReason: reason) {
      return (access.localizationKey, true)
    }
    if reason == "base_unavailable" {
      return ("diff.reason.baseUnavailable", false)
    }
    return ("workspaceChanges.error", false)
  }

  static func classifyError(_ error: Error) -> (key: String, clearResults: Bool) {
    if let access = FileReadErrorMapper.remoteAccessError(for: error) {
      return (access.localizationKey, true)
    }
    return ("workspaceChanges.error", false)
  }

  static func classifyLoadMoreUnavailable(reason: String) -> (key: String, clearResults: Bool, staleCursor: Bool) {
    let base = classifyUnavailable(reason: reason)
    if base.clearResults { return (base.key, true, false) }
    if FileReadErrorMapper.isStalePaginationReason(reason) {
      return ("native.file.error.stale", false, true)
    }
    return (base.key, false, false)
  }

  static func classifyLoadMoreError(_ error: Error) -> (key: String, clearResults: Bool, staleCursor: Bool) {
    let base = classifyError(error)
    if base.clearResults { return (base.key, true, false) }
    if FileReadErrorMapper.isStalePaginationError(error) {
      return ("native.file.error.stale", false, true)
    }
    return (base.key, false, false)
  }

  private func render() {
    var sections: [LodyListSection] = []
    if let result {
      sections.append(Self.section(result, loadingMore: loadingMore, stalePagination: stalePagination, errorFooter: error))
    }
    var placeholder = String(localized: "workspaceChanges.empty", bundle: .lody)
    if loading {
      placeholder = String(localized: "common.reading", bundle: .lody)
    } else if !error.isEmpty {
      placeholder = error
    }
    list.setPlaceholder(placeholder)
    list.setRefreshing(loading)
    list.setSections(sections)
    renderHeader()
  }

  static func section(
    _ result: RuntimeContract.WorkspaceChangesOk,
    loadingMore: Bool = false,
    stalePagination: Bool = false,
    errorFooter: String = ""
  ) -> LodyListSection {
    let files = result.files
    let base = result.base == "diff-store" ? String(localized: "workspaceChanges.localBase", bundle: .lody) : result.base
    var section = LodyListSection()
    section.id = "changes"
    section.header = String.localizedStringWithFormat(String(localized: "changes.fileCount", bundle: .lody), files.count)
    if !files.isEmpty, files.allSatisfy({ $0.add != nil && $0.del != nil }) {
      section.headerValue = "+\(files.reduce(0) { $0 + ($1.add ?? 0) }) −\(files.reduce(0) { $0 + ($1.del ?? 0) })"
    }
    let baseFooter = String.localizedStringWithFormat(String(localized: "workspaceChanges.base", bundle: .lody), String(describing: base))
    var footerParts = [baseFooter]
    if result.coverage == .limited {
      footerParts.append(String(localized: "workspaceChanges.limited", bundle: .lody))
    }
    if !errorFooter.isEmpty {
      footerParts.append(errorFooter)
    }
    section.footer = footerParts.joined(separator: "\n")
    var rows = files.map { file in
      var row = LodyListRow()
      row.id = "file:\(file.path)"
      row.title = FilePathText.basename(file.path)
      row.subtitle = FilePathText.dirname(file.path)
      row.subtitleMono = true
      row.filePath = file.path
      row.badge = file.kind.map { String(localized: String.LocalizationValue("workspaceChanges." + $0.rawValue), bundle: .lody) } ?? ""
      if let add = file.add, let del = file.del {
        var added = LodyListValueSegment()
        added.text = "+\(add)"
        added.tint = "green"
        var deleted = LodyListValueSegment()
        deleted.text = " −\(del)"
        deleted.tint = "danger"
        row.valueSegments = [added, deleted]
        row.accessibilityValue = added.text + deleted.text
      }
      row.action = true
      row.navigates = true
      row.disclosure = true
      return row
    }
    if result.nextCursor != nil {
      var more = LodyListRow()
      more.id = Self.loadMoreRowId
      more.title = loadingMore
        ? String(localized: "common.reading", bundle: .lody)
        : String(localized: "workspaceChanges.loadMore", bundle: .lody)
      more.action = !loadingMore
      rows.append(more)
    } else if stalePagination {
      var refreshRow = LodyListRow()
      refreshRow.id = Self.reloadRowId
      refreshRow.title = String(localized: "session.preview.reload", bundle: .lody)
      refreshRow.action = true
      rows.append(refreshRow)
    }
    section.rows = rows
    return section
  }

  private func renderHeader() {
    guard let host = parent?.navigationItem else { return }
    let item = UIBarButtonItem(primaryAction: UIAction(image: UIImage(systemName: "arrow.clockwise")) { [weak self] _ in self?.refresh() })
    item.accessibilityLabel = String(localized: "workspaceChanges.refresh", bundle: .lody)
    item.isEnabled = !loading && !loadingMore
    host.rightBarButtonItems = [item]
  }

  private func event(_ name: String, _ body: [String: Any]) {
    switch name {
    case "refresh":
      refresh()
    case "rowPress":
      guard let id = body["id"] as? String else { return }
      if id == Self.loadMoreRowId {
        loadMore()
        return
      }
      if id == Self.reloadRowId {
        refresh()
        return
      }
      guard let file = result?.files.first(where: { "file:\($0.path)" == id }) else { return }
      openDiff(file.path)
    default:
      break
    }
  }

  func openDiff(_ path: String) {
    let diff = FileDiffController(request: FileDiffRequest(sessionId: sessionId, path: path), feedback: feedback, service: service)
    LodyShell.shared.pushNative(diff, title: FilePathText.basename(path), from: self)
  }
}
