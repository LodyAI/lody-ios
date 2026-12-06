import UIKit

@MainActor
final class SubagentTaskController: UIViewController {
  let entryId: String
  let itemId: String
  private var item: [String: Any]
  private var parsedTask: TasksController.Task?
  private let header = UIView()
  private let headerActor = UILabel()
  private let headerMeta = UILabel()
  private let headerRule = UIView()
  private let chat = LodyChatView(frame: .zero)
  private let list = LodyGroupedList(frame: .zero)
  private var elapsedTimer: Timer?
  var onActivity: ((String, String) -> Void)?
  var onFile: ((String, Int) -> Void)?

  init(entryId: String, item: [String: Any]) {
    self.entryId = entryId
    self.item = item
    itemId = item["itemId"] as! String
    parsedTask = SubagentTaskFormatting.parse(item)
    super.init(nibName: nil, bundle: nil)
    chat.setProcessEntryID(entryId)
    chat.setProcessStartID("__subagent__")
    chat.setComposerState("{}")
    chat.setEmptyText(String(localized: "process.empty", bundle: .lody))
    chat.onActivityPress = { [weak self] body in
      guard let entry = body["entryId"] as? String, let item = body["itemId"] as? String else { return }
      self?.onActivity?(entry, item)
    }
    chat.onFilePress = { [weak self] body in
      guard let path = body["path"] as? String else { return }
      self?.onFile?(path, body["line"] as? Int ?? 0)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    elapsedTimer?.invalidate()
    NotificationCenter.default.removeObserver(self)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyBackground
    header.translatesAutoresizingMaskIntoConstraints = false
    header.backgroundColor = .lodyBackground
    headerActor.translatesAutoresizingMaskIntoConstraints = false
    headerActor.font = .preferredFont(forTextStyle: .headline)
    headerActor.textColor = .label
    headerActor.adjustsFontForContentSizeCategory = true
    headerActor.numberOfLines = 1
    headerMeta.translatesAutoresizingMaskIntoConstraints = false
    let footnote = UIFont.preferredFont(forTextStyle: .footnote)
    headerMeta.font = UIFont.monospacedDigitSystemFont(ofSize: footnote.pointSize, weight: .regular)
    headerMeta.textColor = .secondaryLabel
    headerMeta.adjustsFontForContentSizeCategory = true
    headerMeta.numberOfLines = 0
    headerRule.translatesAutoresizingMaskIntoConstraints = false
    headerRule.backgroundColor = .separator

    let stack = UIStackView(arrangedSubviews: [headerActor, headerMeta])
    stack.axis = .vertical
    stack.spacing = 4
    stack.translatesAutoresizingMaskIntoConstraints = false
    header.addSubview(stack)
    header.addSubview(headerRule)

    for child in [chat, list] as [UIView] {
      child.translatesAutoresizingMaskIntoConstraints = false
      view.addSubview(child)
    }
    view.addSubview(header)

    let hairline = 1 / max(1, (UIApplication.shared.connectedScenes.first as? UIWindowScene)?.screen.scale ?? 2)
    NSLayoutConstraint.activate([
      header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      stack.topAnchor.constraint(equalTo: header.topAnchor, constant: 8),
      stack.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 16),
      stack.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -16),
      stack.bottomAnchor.constraint(equalTo: headerRule.topAnchor, constant: -10),
      headerRule.leadingAnchor.constraint(equalTo: header.leadingAnchor),
      headerRule.trailingAnchor.constraint(equalTo: header.trailingAnchor),
      headerRule.bottomAnchor.constraint(equalTo: header.bottomAnchor),
      headerRule.heightAnchor.constraint(equalToConstant: hairline),
      chat.topAnchor.constraint(equalTo: header.bottomAnchor),
      chat.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      chat.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      chat.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      list.topAnchor.constraint(equalTo: view.topAnchor),
      list.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      list.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      list.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    list.forwarded = { [weak self] name, body in
      guard name == "rowPress", body["id"] as? String == "subagent-detail-copy", let self else { return }
      UIPasteboard.general.string = result
      LodyToastOverlay.shared.show(message: String(localized: "subagent.detail.copied", bundle: .lody), kind: .neutral)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(pauseTimerForBackground),
      name: UIApplication.willResignActiveNotification, object: nil
    )
    NotificationCenter.default.addObserver(
      self, selector: #selector(resumeTimerIfNeeded),
      name: UIApplication.didBecomeActiveNotification, object: nil
    )
    render()
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    updateElapsedTimer()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    elapsedTimer?.invalidate()
    elapsedTimer = nil
  }

  func update(_ json: String) {
    if let next = SessionController.item(in: json, entryId: entryId, itemId: itemId) {
      item = next
      parsedTask = SubagentTaskFormatting.parse(next)
    }
    if isViewLoaded {
      render()
      updateElapsedTimer()
    }
  }

  private var result: String {
    let key = item["status"] as? String == "failed" ? "error" : "summary"
    return (item[key] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private func headerSubtitle(nowEpochSeconds: Double) -> String {
    if let parsedTask {
      return SubagentTaskFormatting.detailSubtitle(task: parsedTask, nowEpochSeconds: nowEpochSeconds)
    }
    let actor = (item["actor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      ?? String(localized: "native.chat.transcript.subtask", bundle: .lody)
    let status = SubagentTaskFormatting.stateLabel(item["status"] as? String ?? "")
    var labels = [actor]
    if !status.isEmpty { labels.append(status) }
    if item["isBackgrounded"] as? Bool == true {
      labels.append(String(localized: "native.chat.subagent.background", bundle: .lody))
    }
    return labels.joined(separator: " · ")
  }

  private func updateElapsedHeader() {
    let now = Date().timeIntervalSince1970
    let subtitle = headerSubtitle(nowEpochSeconds: now)
    headerMeta.text = subtitle
    headerMeta.isHidden = subtitle.isEmpty
    if !list.isHidden {
      renderLegacyList(subtitle: subtitle)
    }
  }

  private func updateElapsedTimer() {
    let needsTimer = isViewLoaded
      && view.window != nil
      && UIApplication.shared.applicationState == .active
      && parsedTask?.needsLiveTimer == true
    if needsTimer {
      guard elapsedTimer == nil else { return }
      let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.updateElapsedHeader() }
      }
      RunLoop.main.add(timer, forMode: .common)
      elapsedTimer = timer
    } else {
      elapsedTimer?.invalidate()
      elapsedTimer = nil
    }
  }

  @objc private func pauseTimerForBackground() {
    elapsedTimer?.invalidate()
    elapsedTimer = nil
  }

  @objc private func resumeTimerIfNeeded() {
    updateElapsedHeader()
    updateElapsedTimer()
  }

  private func render() {
    let now = Date().timeIntervalSince1970
    let actor = parsedTask?.actor
      ?? (item["actor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      ?? String(localized: "native.chat.transcript.subtask", bundle: .lody)
    let description = (item["description"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? ""
    let subtitle = headerSubtitle(nowEpochSeconds: now)
    headerActor.text = actor
    headerMeta.text = subtitle
    headerMeta.isHidden = subtitle.isEmpty
    if let run = item["run"] as? [String: Any] {
      var items = run["items"] as? [[String: Any]] ?? []
      if !result.isEmpty, !items.contains(where: { $0["type"] as? String == "text" && ($0["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) == result }) {
        items.append(["itemId": itemId + ":result", "type": "text", "text": result])
      }
      if !description.isEmpty {
        items.insert(["itemId": itemId + ":header", "type": "text", "text": description], at: 0)
      }
      let state = run["state"] as? String ?? ""
      let entry: [String: Any] = ["id": entryId, "role": "assistant", "status": state,
        "finished": !["pending", "running", "in_progress"].contains(state), "items": items]
      let data = try! JSONSerialization.data(withJSONObject: [entry])
      chat.setEntries(String(decoding: data, as: UTF8.self))
      chat.scheduleUpdate()
      header.isHidden = false
      list.isHidden = true
      chat.isHidden = false
      return
    }
    header.isHidden = true
    chat.isHidden = true
    list.isHidden = false
    renderLegacyList(subtitle: subtitle)
  }

  private func renderLegacyList(subtitle: String) {
    let actor = parsedTask?.actor
      ?? (item["actor"] as? String).flatMap { $0.isEmpty ? nil : $0 }
      ?? String(localized: "native.chat.transcript.subtask", bundle: .lody)
    let description = (item["description"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? actor
    var section = LodyListSection()
    section.id = "task"
    var row = LodyListRow()
    row.id = "subagent-header"
    row.title = description
    row.subtitle = subtitle
    section.rows = [row]
    if !result.isEmpty {
      var body = LodyListRow()
      body.id = "subagent-detail-result"
      body.title = result
      var copy = LodyListRow()
      copy.id = "subagent-detail-copy"
      copy.title = String(localized: "subagent.detail.copy", bundle: .lody)
      copy.action = true
      section.rows += [body, copy]
    }
    if let name = item["lastToolName"] as? String, !name.isEmpty {
      var tool = LodyListRow()
      tool.id = "subagent-last-tool"
      tool.title = String(localized: "subagent.detail.lastTool", bundle: .lody)
      tool.value = name
      section.rows.append(tool)
    }
    list.setSections([section])
  }
}
