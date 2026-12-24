import LodyCore
import UIKit

@MainActor
class PermissionController: UIViewController {
  private let sessionId: String
  private let service: PermissionService
  private let source: PermissionSource?
  private var unobserve: (() -> Void)?
  private var ready = false
  private let list = LodyGroupedList(frame: .zero)
  private var target: SessionPermission?
  private var questions: PermissionQuestionView?
  private var options: [SessionPermission.Option] = []
  private var command = ""
  private var error = ""
  private var detailFailed = false
  private var revision = 0
  private var detailTask: Task<Void, Never>?
  private enum Phase { case open, closing, closed }
  private var phase = Phase.open
  private var outcome: (answer: String?, cancelled: Bool) = (nil, true)
  var onClose: ((String?, Bool) -> Void)?
  /// Asks to open the request again after its answer did not arrive, with what was typed.
  var onUnsent: ((SessionPermission, [PermissionQuestionView.Draft]?) -> Void)?
  /// Answers typed earlier for the request this sheet opens on.
  var restoredDrafts: [PermissionQuestionView.Draft]?

  init(sessionId: String, service: PermissionService = .live, source: PermissionSource? = nil) {
    self.sessionId = sessionId
    self.service = service
    self.source = source
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit { unobserve?(); detailTask?.cancel() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGroupedBackground
    list.frame = view.bounds
    list.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(list)
    list.forwarded = { [weak self] event, body in
      guard event == "rowPress", let id = body["id"] as? String else { return }
      guard let self else { return }
      if id == "permission-retry", let target { loadDetail(target) }
      else { answer(id) }
    }
    render()
    unobserve = source?.observe { [weak self] state in
      switch state {
      case .waiting: self?.update(nil, ready: false)
      case .ready(let target): self?.update(target, ready: true)
      case .invalid(let message): self?.showInvalidRequest(message)
      }
    }
    if phase != .open { stopObserving() }
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    let close = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
      self?.navigationController?.dismiss(animated: true)
    })
    close.accessibilityLabel = String.localizedStringWithFormat(String(localized: "accessibility.closeSheet", bundle: .lody), String(describing: String(localized: "permission.title", bundle: .lody)))
    parent?.navigationItem.rightBarButtonItem = close
    render()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if phase == .closing { dismissSheet() }
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if phase == .open, SettingsPage.leaving(self) {
      phase = .closing
      stopObserving()
      detailTask?.cancel()
    }
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    guard phase != .closed, SettingsPage.leaving(self) else { return }
    phase = .closed
    stopObserving()
    detailTask?.cancel()
    onClose?(outcome.answer, outcome.cancelled)
  }

  func update(_ next: SessionPermission?, ready: Bool) {
    guard phase == .open else { return }
    let resumed = !self.ready && ready
    if self.ready != ready {
      self.ready = ready
      if !ready {
        revision += 1
        detailTask?.cancel()
      }
      render()
    }
    guard ready else { return }
    guard let next else { close(); return }
    if next == target {
      if resumed, next.questionMeta == nil { loadDetail(next) }
      return
    }
    resetTarget()
    target = next
    options = next.options ?? []
    loadViewIfNeeded()
    if let meta = next.questionMeta {
      let questionView = PermissionQuestionView(meta: meta, drafts: restoredDrafts)
      restoredDrafts = nil
      questions = questionView
      questionView.frame = view.bounds
      questionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      questionView.prompt = { [weak self] alert in self?.present(alert, animated: true) }
      questionView.onSubmit = { [weak self] answers in
        guard let self else { return }
        guard let option = options.first(where: { $0.kind?.hasPrefix("allow") == true }) else {
          error = String(localized: "permission.error.options", bundle: .lody)
          render()
          return
        }
        answer(option.optionId, answers: answers)
      }
      view.addSubview(questionView)
    } else if next.kind == "ask_user_question" {
      options = []
      error = String(localized: "permission.error.options", bundle: .lody)
    } else {
      loadDetail(next)
    }
    render()
  }

  /// Closes without an answer and without counting as the reader's dismissal.
  func withdraw() { close() }

  func showInvalidRequest(_ message: String) {
    guard phase == .open else { return }
    resetTarget()
    ready = false
    error = message
    loadViewIfNeeded()
    render()
  }

  private func resetTarget() {
    revision += 1
    detailTask?.cancel()
    target = nil
    error = ""
    command = ""
    detailFailed = false
    options = []
    questions?.removeFromSuperview()
    questions = nil
  }

  private func loadDetail(_ target: SessionPermission) {
    detailFailed = false
    error = ""
    render()
    let requestRevision = revision
    detailTask = Task { [weak self, service, sessionId] in
      do {
        let detail = try await service.detail(sessionId, target)
        guard let self, !Task.isCancelled, phase == .open, self.revision == requestRevision else { return }
        if target.options == nil {
          options = (detail.options ?? []).map { .init(optionId: $0.optionId, name: $0.name, kind: $0.kind) }
        }
        for block in detail.blocks {
          guard case .object(let fields) = block, fields["type"] == .string("terminal_command") else { continue }
          let value = try JSONDecoder().decode(PermissionCommand.self, from: JSONEncoder().encode(block))
          command = "$ " + ([value.command] + (value.args ?? [])).joined(separator: " ")
          if let cwd = value.cwd { command += "\n" + cwd }
          break
        }
        render()
      } catch {
        guard let self, !Task.isCancelled, phase == .open, self.revision == requestRevision else { return }
        detailFailed = true
        DiagnosticsStore.shared.record("permission", "detail_failed", fields: ["code": String((error as NSError).code)])
        self.error = String(localized: "permission.error.options", bundle: .lody)
        render()
      }
    }
  }

  private func answer(_ optionId: String, answers: [String: RuntimeContract.JSONValue]? = nil) {
    guard ready, phase == .open, let target else { return }
    precondition(options.contains { $0.optionId == optionId }, "Unknown permission option")
    let params = RuntimeContract.RespondPermissionParams(
      sessionId: sessionId, entryId: target.entryId, itemId: target.itemId,
      requestId: target.requestId, optionId: optionId, answers: answers
    )
    let unsent = onUnsent, drafts = questions?.drafts
    // The answer closes the sheet; the request keeps running without it.
    close(answer: target.requestId)
    Task { @MainActor [service] in
      do {
        let key: String
        switch try await service.respond(params) {
        case .accepted: return
        case .stale: key = "permission.error.stale"
        case .conflict: key = "permission.error.answered"
        }
        LodyToastOverlay.shared.show(message: String(localized: String.LocalizationValue(key), bundle: .lody), kind: .warning)
      } catch {
        DiagnosticsStore.shared.record("permission", "respond_failed", fields: ["code": String((error as NSError).code)])
        let key = error.localizedDescription.contains("invalid_option") ? "permission.error.invalidOption" : "permission.error.send"
        LodyToastOverlay.shared.show(
          message: String(localized: String.LocalizationValue(key), bundle: .lody), kind: .error,
          actionTitle: String(localized: "common.retry", bundle: .lody)
        ) { unsent?(target, drafts) }
      }
    }
  }

  private func close(answer: String? = nil) {
    guard phase == .open else { return }
    phase = .closing
    stopObserving()
    detailTask?.cancel()
    outcome = (answer, false)
    dismissSheet()
  }

  private func dismissSheet() {
    // Remote resolution can arrive while the shell is still presenting this page.
    guard let sheet = navigationController, !sheet.isBeingPresented else { return }
    LodyShell.shared.finish(from: self, value: outcome.answer.map { ["requestId": $0] })
    sheet.presentingViewController?.dismiss(animated: true)
  }

  private func stopObserving() {
    unobserve?()
    unobserve = nil
  }

  private func render() {
    guard isViewLoaded else { return }
    list.isHidden = questions != nil
    questions?.update(busy: !ready, error: error)
    let title = String(localized: String.LocalizationValue(questions == nil ? "permission.title" : "question.title"), bundle: .lody)
    parent?.navigationItem.title = title
    guard questions == nil else { return }
    var section = LodyListSection()
    section.id = "permission"
    section.header = target?.title ?? String(localized: String.LocalizationValue(error.isEmpty ? "permission.waiting" : "permission.title"), bundle: .lody)
    section.headerProminent = true
    section.footer = error
    if !command.isEmpty || target?.path != nil {
      var row = LodyListRow()
      row.id = "permission-command"
      row.subtitle = command.isEmpty ? target?.path ?? "" : command
      row.subtitleMono = true
      row.wrapSubtitle = true
      section.rows.append(row)
    }
    section.rows += options.map { option in
      var row = LodyListRow()
      row.id = option.optionId
      row.title = option.name
      row.action = ready
      row.destructive = option.kind?.hasPrefix("reject") == true
      return row
    }
    if detailFailed {
      var retry = LodyListRow()
      retry.id = "permission-retry"
      retry.title = String(localized: "common.retry", bundle: .lody)
      retry.action = ready
      section.rows.append(retry)
    }
    list.setSections([section], animated: false)
  }
}

private struct PermissionCommand: Decodable {
  let command: String
  let args: [String]?
  let cwd: String?
}
