import UIKit

enum SubagentTaskFormatting {
  static func parse(_ item: [String: Any]) -> TasksController.Task? {
    guard item["type"] as? String == "subagent_task", item["skipTranscript"] as? Bool != true,
          let itemId = item["itemId"] as? String else { return nil }
    let run = item["run"] as? [String: Any]
    let steps = run?["items"] as? [[String: Any]] ?? []
    var latest = ""
    for step in steps.reversed() {
      if let described = describeStep(step), !described.isEmpty {
        latest = described
        break
      }
    }
    if latest.isEmpty, let progressSummary = (item["progressSummary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !progressSummary.isEmpty {
      latest = progressSummary
    }
    if latest.isEmpty, let toolName = (item["lastToolName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !toolName.isEmpty {
      latest = String.localizedStringWithFormat(
        String(localized: "native.chat.subagent.runningTool", bundle: .lody),
        toolName
      )
    }
    let rawState = (run?["state"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (item["status"] as? String ?? "pending")
    let state = rawState == "in_progress" ? "running" : rawState
    let rawActor = (item["actor"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let actor: String
    if rawActor == "local_bash" {
      actor = "Bash"
    } else if !rawActor.isEmpty {
      actor = rawActor
    } else {
      actor = String(localized: "native.chat.transcript.subtask", bundle: .lody)
    }
    let startedAt = (item["startedAtEpochSeconds"] as? NSNumber)?.doubleValue
    let endedAt = (item["endedAtEpochSeconds"] as? NSNumber)?.doubleValue
    let modelId = (item["modelId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let reasoningEffort = (item["reasoningEffort"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
    let totalTokens = (item["totalTokens"] as? NSNumber)?.intValue
    let toolCallCount = (item["toolCallCount"] as? NSNumber)?.intValue
    return TasksController.Task(
      itemId: itemId,
      actor: actor,
      description: item["description"] as? String ?? "",
      state: state,
      latest: latest.trimmingCharacters(in: .whitespacesAndNewlines),
      result: ((item["error"] as? String) ?? (item["summary"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
      group: TasksController.Group(rawValue: item["group"] as? String ?? "") ?? .subagents,
      isBackgrounded: item["isBackgrounded"] as? Bool == true,
      startedAtEpochSeconds: startedAt.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
      endedAtEpochSeconds: endedAt.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil },
      modelId: modelId.flatMap { $0.isEmpty ? nil : $0 },
      reasoningEffort: reasoningEffort.flatMap { $0.isEmpty ? nil : $0 },
      totalTokens: totalTokens.flatMap { $0 >= 0 ? $0 : nil },
      toolCallCount: toolCallCount.flatMap { $0 >= 0 ? $0 : nil }
    )
  }

  private static func describeStep(_ step: [String: Any]) -> String? {
    let type = step["type"] as? String ?? ""
    switch type {
    case "tool_call":
      let title = ((step["title"] as? String) ?? "")
        .replacingOccurrences(of: "`", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return title.isEmpty ? nil : title
    case "text":
      let lines = ((step["text"] as? String) ?? "").split(separator: "\n", omittingEmptySubsequences: false)
      for line in lines.reversed() {
        let cleaned = String(line).replacingOccurrences(of: #"^[\s#>*\-+]+"#, with: "", options: .regularExpression)
          .trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleaned.isEmpty { return cleaned }
      }
      return nil
    case "thought":
      return String(localized: "native.chat.transcript.activity.thinking", bundle: .lody)
    default:
      return nil
    }
  }

  static func elapsedMilliseconds(
    startedAtEpochSeconds: Double?,
    endedAtEpochSeconds: Double?,
    running: Bool,
    nowEpochSeconds: Double
  ) -> Int? {
    guard let start = startedAtEpochSeconds, start.isFinite, start >= 0 else { return nil }
    if running {
      guard nowEpochSeconds.isFinite else { return nil }
      let ms = max(0, (nowEpochSeconds - start) * 1000)
      return ms <= Double(Int.max) ? Int(ms) : nil
    }
    guard let end = endedAtEpochSeconds, end.isFinite, end >= 0 else { return nil }
    let ms = max(0, (end - start) * 1000)
    return ms <= Double(Int.max) ? Int(ms) : nil
  }

  static func stateLabel(_ state: String) -> String {
    let keys: [String: String] = [
      "pending": "native.chat.subagent.pending",
      "running": "native.chat.subagent.running",
      "in_progress": "native.chat.subagent.running",
      "completed": "native.chat.subagent.completed",
      "failed": "native.chat.subagent.failed",
      "cancelled": "native.chat.subagent.cancelled",
      "unknown": "native.chat.subagent.unknown",
    ]
    guard let key = keys[state] else { return "" }
    return String(localized: String.LocalizationValue(key), bundle: .lody)
  }

  static func configurationLabel(modelId: String?, reasoningEffort: String?) -> String {
    var parts: [String] = []
    if let model = modelId?.trimmingCharacters(in: .whitespacesAndNewlines), !model.isEmpty {
      parts.append(String.localizedStringWithFormat(
        String(localized: "native.chat.subagent.model", bundle: .lody),
        model
      ))
    }
    if let effort = reasoningEffort?.trimmingCharacters(in: .whitespacesAndNewlines), !effort.isEmpty {
      parts.append(String.localizedStringWithFormat(
        String(localized: "native.chat.subagent.reasoningEffort", bundle: .lody),
        RunConfigLabels.effortLabel(id: effort)
      ))
    }
    return parts.joined(separator: " · ")
  }

  static func compactNumber(_ value: Int) -> String {
    if value >= 1_000_000 {
      return String(format: "%.1fM", Double(value) / 1_000_000)
    }
    if value >= 1_000 {
      return String(format: "%.1fK", Double(value) / 1_000)
    }
    return String(value)
  }

  static func usageLabel(totalTokens: Int?, toolCallCount: Int?) -> String {
    var parts: [String] = []
    if let tokens = totalTokens, tokens >= 0 {
      parts.append(String.localizedStringWithFormat(
        String(localized: "native.chat.subagent.tokens", bundle: .lody),
        compactNumber(tokens)
      ))
    }
    if let tools = toolCallCount, tools >= 0 {
      parts.append(String.localizedStringWithFormat(
        String(localized: "native.chat.subagent.toolCalls", bundle: .lody),
        Int64(tools)
      ))
    }
    return parts.joined(separator: " · ")
  }

  static func rowTrailingMeta(
    task: TasksController.Task,
    nowEpochSeconds: Double
  ) -> (text: String, danger: Bool)? {
    if task.running {
      guard let ms = elapsedMilliseconds(
        startedAtEpochSeconds: task.startedAtEpochSeconds,
        endedAtEpochSeconds: nil,
        running: true,
        nowEpochSeconds: nowEpochSeconds
      ) else { return nil }
      return (ChatWorkDuration.label(ms), false)
    }
    if task.state == "failed" {
      return (stateLabel("failed"), true)
    }
    if task.state == "cancelled" || task.state == "unknown" {
      return (stateLabel(task.state), false)
    }
    guard let ms = elapsedMilliseconds(
      startedAtEpochSeconds: task.startedAtEpochSeconds,
      endedAtEpochSeconds: task.endedAtEpochSeconds,
      running: false,
      nowEpochSeconds: nowEpochSeconds
    ) else { return nil }
    return (ChatWorkDuration.label(ms), false)
  }

  static func detailSubtitle(
    task: TasksController.Task,
    nowEpochSeconds: Double
  ) -> String {
    var parts: [String] = []
    let state = stateLabel(task.state)
    if !state.isEmpty { parts.append(state) }
    if task.isBackgrounded {
      parts.append(String(localized: "native.chat.subagent.background", bundle: .lody))
    }
    if let ms = elapsedMilliseconds(
      startedAtEpochSeconds: task.startedAtEpochSeconds,
      endedAtEpochSeconds: task.endedAtEpochSeconds,
      running: task.running,
      nowEpochSeconds: nowEpochSeconds
    ) {
      parts.append(ChatWorkDuration.label(ms))
    }
    let usage = usageLabel(totalTokens: task.totalTokens, toolCallCount: task.toolCallCount)
    if !usage.isEmpty { parts.append(usage) }
    let config = configurationLabel(modelId: task.modelId, reasoningEffort: task.reasoningEffort)
    if !config.isEmpty { parts.append(config) }
    return parts.joined(separator: " · ")
  }
}

/// A turn's background tasks and sub-agents in a near full-screen sheet (web's task panel, split
/// like its tabs): a segmented control between Subagents and Tasks when the turn has both, then
/// an inset-grouped list, one row per task (state glyph or live spinner, actor · description,
/// elapsed/duration, model/effort configuration, and the latest step while it runs or how it
/// ended). Rows come from the live feed and change through a diffable snapshot, so tasks arriving,
/// settling or switching segment animate natively; a row pushes the task's run inside the sheet.
@MainActor
final class TasksController: UIViewController, UICollectionViewDelegate {
  enum Group: String { case subagents, tasks }

  struct Task: Hashable {
    let itemId: String
    let actor: String
    let description: String
    let state: String
    let latest: String
    let result: String
    let group: Group
    let isBackgrounded: Bool
    let startedAtEpochSeconds: Double?
    let endedAtEpochSeconds: Double?
    let modelId: String?
    let reasoningEffort: String?
    let totalTokens: Int?
    let toolCallCount: Int?
    var running: Bool { state == "pending" || state == "in_progress" || state == "running" }
    var needsLiveTimer: Bool { running && startedAtEpochSeconds != nil }
  }

  let entryId: String
  var onOpen: ((String) -> Void)?
  private var tasks: [Task] = []
  private var group = Group.subagents
  private let segments = UISegmentedControl()
  private lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: Self.layout())
  // Identity is the task id: a task that changes state reconfigures in place instead of
  // leaving and re-entering the list.
  private var dataSource: UICollectionViewDiffableDataSource<Int, String>!
  private var byId: [String: Task] = [:]
  private var elapsedTimer: Timer?

  init(entryId: String) {
    self.entryId = entryId
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    elapsedTimer?.invalidate()
    NotificationCenter.default.removeObserver(self)
  }

  private static func layout() -> UICollectionViewLayout {
    var configuration = UICollectionLayoutListConfiguration(appearance: .insetGrouped)
    configuration.backgroundColor = .lodyGroupedBackground
    return UICollectionViewCompositionalLayout.list(using: configuration)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGroupedBackground
    segments.insertSegment(withTitle: String(localized: "native.chat.tasks.subagents", bundle: .lody), at: 0, animated: false)
    segments.insertSegment(withTitle: String(localized: "native.chat.tasks.others", bundle: .lody), at: 1, animated: false)
    segments.selectedSegmentIndex = 0
    segments.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.group = self.segments.selectedSegmentIndex == 0 ? .subagents : .tasks
      UISelectionFeedbackGenerator().selectionChanged()
      self.apply(animated: true)
    }, for: .valueChanged)
    segments.translatesAutoresizingMaskIntoConstraints = false
    collection.translatesAutoresizingMaskIntoConstraints = false
    collection.delegate = self
    view.addSubview(collection)
    view.addSubview(segments)
    NSLayoutConstraint.activate([
      segments.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
      segments.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
      segments.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
      collection.topAnchor.constraint(equalTo: view.topAnchor),
      collection.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      collection.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      collection.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    let registration = UICollectionView.CellRegistration<UICollectionViewListCell, Task> { cell, _, task in
      let now = Date().timeIntervalSince1970
      var content = UIListContentConfiguration.subtitleCell()
      let title = NSMutableAttributedString(string: task.actor, attributes: [.foregroundColor: UIColor.label])
      if !task.description.isEmpty, task.description != task.actor {
        title.append(NSAttributedString(string: " · " + task.description, attributes: [.foregroundColor: UIColor.secondaryLabel]))
      }
      content.attributedText = title
      content.textProperties.font = .preferredFont(forTextStyle: .subheadline)
      content.textProperties.numberOfLines = 2
      let symbols = ["completed": "checkmark", "failed": "xmark", "cancelled": "slash.circle", "unknown": "questionmark.circle"]
      if !task.running {
        content.image = UIImage(systemName: symbols[task.state] ?? "circle")
        content.imageProperties.tintColor = task.state == "failed" ? .systemRed : .secondaryLabel
        content.imageProperties.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .subheadline, scale: .small)
      }
      let configuration = SubagentTaskFormatting.configurationLabel(
        modelId: task.modelId,
        reasoningEffort: task.reasoningEffort
      )
      let detail: String
      if task.running {
        detail = task.latest
      } else if task.state == "failed" {
        detail = task.result
      } else {
        detail = ""
      }
      let secondary = NSMutableAttributedString()
      let footnote = UIFont.preferredFont(forTextStyle: .footnote)
      if !configuration.isEmpty {
        secondary.append(NSAttributedString(string: configuration, attributes: [
          .font: footnote,
          .foregroundColor: UIColor.secondaryLabel,
        ]))
      }
      if !detail.isEmpty {
        if secondary.length > 0 {
          secondary.append(NSAttributedString(string: "\n", attributes: [.font: footnote]))
        }
        secondary.append(NSAttributedString(string: detail, attributes: [
          .font: footnote,
          .foregroundColor: task.state == "failed" ? UIColor.systemRed : UIColor.tertiaryLabel,
        ]))
      }
      if secondary.length > 0 {
        content.secondaryAttributedText = secondary
        content.secondaryTextProperties.numberOfLines = 3
      }
      cell.contentConfiguration = content
      var accessories: [UICellAccessory] = []
      if let meta = SubagentTaskFormatting.rowTrailingMeta(task: task, nowEpochSeconds: now) {
        let metaLabel = UILabel()
        metaLabel.text = meta.text
        metaLabel.font = UIFont.monospacedDigitSystemFont(ofSize: footnote.pointSize, weight: .regular)
        metaLabel.textColor = meta.danger ? .systemRed : .tertiaryLabel
        metaLabel.adjustsFontForContentSizeCategory = true
        accessories.append(.customView(configuration: .init(customView: metaLabel, placement: .trailing())))
      }
      accessories.append(.disclosureIndicator())
      if task.running {
        let spinner = UIActivityIndicatorView(style: .medium)
        spinner.startAnimating()
        accessories.append(.customView(configuration: .init(customView: spinner, placement: .leading())))
      }
      cell.accessories = accessories
      let metaText = SubagentTaskFormatting.rowTrailingMeta(task: task, nowEpochSeconds: now)?.text ?? ""
      cell.accessibilityLabel = [task.actor, task.description, metaText, configuration, detail]
        .filter { !$0.isEmpty }
        .joined(separator: ", ")
    }
    dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { [weak self] collection, index, id in
      guard let task = self?.byId[id] else { return nil }
      return collection.dequeueConfiguredReusableCell(using: registration, for: index, item: task)
    }
    NotificationCenter.default.addObserver(
      self, selector: #selector(pauseTimerForBackground),
      name: UIApplication.willResignActiveNotification, object: nil
    )
    NotificationCenter.default.addObserver(
      self, selector: #selector(resumeTimerIfNeeded),
      name: UIApplication.didBecomeActiveNotification, object: nil
    )
    apply(animated: false)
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

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    // The list scrolls under the segmented control, which floats on the sheet's top edge.
    let top = segments.isHidden ? 0 : segments.frame.maxY + 8 - view.safeAreaInsets.top
    if collection.contentInset.top != top {
      collection.contentInset.top = top
      collection.verticalScrollIndicatorInsets.top = top
    }
  }

  /// The feed's entries JSON; only this entry's tasks are read.
  func update(_ entriesJSON: String) {
    let entries = (try? JSONSerialization.jsonObject(with: Data(entriesJSON.utf8))) as? [[String: Any]] ?? []
    let items = entries.first { $0["id"] as? String == entryId }?["items"] as? [[String: Any]] ?? []
    tasks = items.compactMap(SubagentTaskFormatting.parse)
    if isViewLoaded {
      apply(animated: true)
      updateElapsedTimer()
    }
  }

  private func updateElapsedTimer() {
    let needsTimer = isViewLoaded
      && view.window != nil
      && UIApplication.shared.applicationState == .active
      && tasks.contains(where: \.needsLiveTimer)
    if needsTimer {
      guard elapsedTimer == nil else { return }
      let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.tickElapsed() }
      }
      RunLoop.main.add(timer, forMode: .common)
      elapsedTimer = timer
    } else {
      elapsedTimer?.invalidate()
      elapsedTimer = nil
    }
  }

  private func tickElapsed() {
    guard isViewLoaded, view.window != nil else {
      elapsedTimer?.invalidate()
      elapsedTimer = nil
      return
    }
    let visibleRunning = collection.indexPathsForVisibleItems.compactMap { indexPath -> String? in
      guard let id = dataSource.itemIdentifier(for: indexPath), byId[id]?.needsLiveTimer == true else { return nil }
      return id
    }
    guard !visibleRunning.isEmpty else { return }
    var snapshot = dataSource.snapshot()
    snapshot.reconfigureItems(visibleRunning)
    dataSource.apply(snapshot, animatingDifferences: false)
  }

  @objc private func pauseTimerForBackground() {
    elapsedTimer?.invalidate()
    elapsedTimer = nil
  }

  @objc private func resumeTimerIfNeeded() {
    tickElapsed()
    updateElapsedTimer()
  }

  private func apply(animated: Bool) {
    let both = tasks.contains { $0.group == .subagents } && tasks.contains { $0.group == .tasks }
    if !both, let only = tasks.first?.group { group = only }
    segments.selectedSegmentIndex = group == .subagents ? 0 : 1
    if segments.isHidden == both {
      UIView.animate(withDuration: animated ? 0.25 : 0) {
        self.segments.isHidden = !both
        self.segments.alpha = both ? 1 : 0
        self.view.setNeedsLayout()
        self.view.layoutIfNeeded()
      }
    }
    let previous = byId
    byId = Dictionary(tasks.map { ($0.itemId, $0) }, uniquingKeysWith: { _, last in last })
    var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
    snapshot.appendSections([0])
    let ids = tasks.filter { $0.group == group }.map(\.itemId)
    snapshot.appendItems(ids)
    snapshot.reconfigureItems(ids.filter { previous[$0] != nil && previous[$0] != byId[$0] })
    dataSource.apply(snapshot, animatingDifferences: animated && view.window != nil)
  }

  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    collectionView.deselectItem(at: indexPath, animated: true)
    guard let id = dataSource.itemIdentifier(for: indexPath) else { return }
    onOpen?(id)
  }
}
