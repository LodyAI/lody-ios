import ChatKit
import LodyCore
import UIKit

struct ChatMentionItem: Decodable, Equatable {
  let path: String
  let name: String
  let kind: String
  let subtitle: String
  var insertText: String?
  /// The Role's own name without a multi-machine suffix (`agent-roles.ts`).
  var roleName: String? = nil
  /// A Role's emoji: it leads the row instead of a symbol (as the run-config Role row).
  var emoji: String?
  /// A prompt shortcut's listed revision; a body read ahead belongs to exactly this revision.
  var revision: String?

  /// Display label (if distinct from token), wire token, and portable copy text matching `mentionPrompt`.
  var resolvedReference: (label: String?, token: String, copyText: String?) {
    let token = insertText ?? ("@" + path)
    switch kind {
    case "skill":
      guard !path.isEmpty else { return (nil, token, insertText) }
      let skillToken: String
      if let insertText, insertText.hasPrefix("$") {
        skillToken = String(insertText.dropFirst())
      } else {
        skillToken = name
          .trimmingCharacters(in: .whitespacesAndNewlines)
          .replacingOccurrences(of: #"\s+"#, with: "-", options: .regularExpression)
      }
      return (nil, token, ChatReferenceCopy.skillPrompt(token: skillToken, path: path))
    case "session":
      let copy = path.isEmpty ? insertText : ChatReferenceCopy.sessionPrompt(title: name, sessionId: path)
      return ("@" + name, token, copy)
    case "role":
      let label = ChatRoleLabel(emoji: emoji ?? "🪼", name: name, roleName: roleName).text
      let copy = path.isEmpty ? insertText : ChatReferenceCopy.rolePrompt(name: roleName ?? name, target: path)
      return (label, token, copy)
    default:
      return (nil, token, insertText)
    }
  }

  /// Folders browse with the files; prompt shortcuts (the runtime lists them with the agent's
  /// commands, inserting `/shortcut:<slug>`) are their own category, as web's mention menu.
  var category: String {
    if kind == "directory" { return "file" }
    if kind == "cmd", (insertText ?? "").hasPrefix("/shortcut:") { return "shortcut" }
    return kind
  }
  /// Whether a trigger's scope includes this item: `/` offers shortcuts and commands (web).
  func inScope(_ scoped: String?) -> Bool {
    guard let scoped else { return true }
    return category == scoped || (scoped == "cmd" && category == "shortcut")
  }
  /// Root order: Agent Roles and prompt shortcuts lead, then the rest (agent commands last).
  static let categories = ["role", "shortcut", "file", "skill", "session", "issue", "pr", "cmd"]
  static let labels = ["file": "files", "skill": "skills", "session": "sessions", "role": "roles", "issue": "issues", "pr": "prs", "shortcut": "shortcuts", "cmd": "commands"]
  static let glyphs = ["file": "doc.text", "directory": "folder", "skill": "sparkles", "session": "bubble.left.and.bubble.right", "role": "person.crop.rectangle", "issue": "exclamationmark.circle", "pr": "arrow.triangle.branch", "shortcut": "bolt", "cmd": "command"]

  /// An emoji as a list image (drawn in its own colours, never tinted).
  static func emojiImage(_ emoji: String, size: CGFloat) -> UIImage {
    let font = UIFont.systemFont(ofSize: size * 0.85)
    let image = UIGraphicsImageRenderer(size: CGSize(width: size, height: size)).image { _ in
      let text = emoji as NSString
      let bounds = text.size(withAttributes: [.font: font])
      text.draw(at: CGPoint(x: (size - bounds.width) / 2, y: (size - bounds.height) / 2), withAttributes: [.font: font])
    }
    return image.withRenderingMode(.alwaysOriginal)
  }

  func matches(_ query: String) -> Bool {
    !Self.ranked([self], query: query).isEmpty
  }

  /// Filters and ranks items for a non-empty query, preserving input order when the query is empty
  /// or when two items tie on match relevance.
  static func ranked(_ items: [ChatMentionItem], query: String) -> [ChatMentionItem] {
    ChatMentionMatcher.rank(items, query: query) { $0.searchFields }
  }

  private var searchFields: [ChatMentionMatcher.Field] {
    var fields: [ChatMentionMatcher.Field] = []
    var seen: Set<String> = []

    // Inserted strictly in priority order (primary -> alias -> path -> subtitle -> fallback),
    // so cross-tier dedup never drops a higher-priority match for an identical string.
    func add(_ value: String?, as make: (String) -> ChatMentionMatcher.Field) {
      guard let value, !value.isEmpty, seen.insert(value).inserted else { return }
      fields.append(make(value))
    }

    switch category {
    case "shortcut":
      let token = insertText ?? name
      if token.hasPrefix("/shortcut:") {
        add(String(token.dropFirst("/shortcut:".count)), as: ChatMentionMatcher.Field.primary)
      }
      if name.hasPrefix("/") {
        add(String(name.dropFirst()), as: ChatMentionMatcher.Field.primary)
      }
      add(name, as: ChatMentionMatcher.Field.primary)
      add(insertText, as: ChatMentionMatcher.Field.primary)
      // A prompt shortcut's subtitle holds its human display name (`entry.name`), not long prose.
      add(subtitle, as: ChatMentionMatcher.Field.alias)
      add(path, as: ChatMentionMatcher.Field.fallback)
    case "file":
      add((path as NSString).lastPathComponent, as: ChatMentionMatcher.Field.primary)
      add(name, as: ChatMentionMatcher.Field.primary)
      add(path, as: ChatMentionMatcher.Field.path)
      add(subtitle, as: ChatMentionMatcher.Field.subtitle)
    case "skill", "cmd":
      add(name, as: ChatMentionMatcher.Field.primary)
      if let token = insertText {
        add(String(token.drop(while: { $0 == "$" || $0 == "/" || $0 == "@" })), as: ChatMentionMatcher.Field.alias)
        add(token, as: ChatMentionMatcher.Field.alias)
      }
      add(subtitle, as: ChatMentionMatcher.Field.subtitle)
      add(path, as: ChatMentionMatcher.Field.fallback)
    case "issue", "pr":
      add(name, as: ChatMentionMatcher.Field.primary)
      if let token = insertText {
        add(token, as: ChatMentionMatcher.Field.alias)
        if token.hasPrefix("#") {
          add(String(token.dropFirst()), as: ChatMentionMatcher.Field.alias)
        }
      }
      add(subtitle, as: ChatMentionMatcher.Field.subtitle)
      add(path, as: ChatMentionMatcher.Field.fallback)
    default:
      add(name, as: ChatMentionMatcher.Field.primary)
      add(subtitle, as: ChatMentionMatcher.Field.subtitle)
      add(path, as: ChatMentionMatcher.Field.fallback)
    }

    return fields
  }

  /// The row's SF Symbol: a category's own, a prompt shortcut's, or its kind's.
  var glyph: String {
    let key: String
    if kind == "category" {
      key = path
    } else if category == "shortcut" {
      key = "shortcut"
    } else {
      key = kind
    }
    return Self.glyphs[key] ?? "doc.text"
  }

  /// A listed row's title: a file's name, a skill's or command's token, otherwise its name.
  var listTitle: String {
    if kind == "file" || kind == "directory" { return (path as NSString).lastPathComponent }
    if kind == "skill" || kind == "cmd" { return insertText ?? name }
    return name
  }

  var content: UIListContentConfiguration {
    var content = UIListContentConfiguration.subtitleCell()
    content.text = name
    content.secondaryText = subtitle
    content.textProperties.font = .dynamic(of: 16, weight: .medium)
    content.secondaryTextProperties.font = .dynamic(of: 13)
    content.secondaryTextProperties.color = .secondaryLabel
    content.secondaryTextProperties.numberOfLines = 1
    content.image = UIImage(systemName: glyph, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .regular))
    if kind == "role" {
      content.image = Self.emojiImage(emoji?.isEmpty == false ? emoji! : "🪼", size: 20)
    }
    content.imageProperties.tintColor = .secondaryLabel
    content.imageProperties.maximumSize = CGSize(width: 20, height: 20)
    content.imageProperties.reservedLayoutSize = CGSize(width: 32, height: 32)
    content.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 9, leading: 14, bottom: 9, trailing: 14)
    return content
  }
}

/// One level of the mention panel: the categories (or typed matches), one category, or a folder.
enum ChatMentionLevel: Hashable {
  case root
  case category(String)
  case directory(String)
}

/// The @ panel: the composer's surface grows upward from the prompt into a list of references
/// in the composer `+` overlay's row style. The prompt stays below it and keeps focus (typing
/// after the trigger filters the visible level); choosing a category or folder slides its level
/// in under a back row.
final class ChatMentionPanel: UIView {
  /// The least the composer shrinks it to when the conversation runs out of room; the list scrolls.
  static let minimumDockHeight: CGFloat = 120
  /// Rows the panel shows before its list scrolls.
  private static var visibleRows: CGFloat { UIDevice.current.userInterfaceIdiom == .phone ? 4.5 : 5.5 }
  private static let topInset: CGFloat = 6
  private static let bottomInset: CGFloat = 4
  private static var hairline: CGFloat { 1 / UIScreen.main.scale }
  private let metrics = ChatMentionRowMetrics.panel
  /// The root, then each opened category or folder; covered levels stay alive (hidden), so
  /// going back finds one where it was left.
  private var stack: [ChatMentionLevelView] = []
  private var current: ChatMentionLevelView { stack[stack.count - 1] }
  private var level: ChatMentionLevel { current.level }
  /// A level going back off the stack while it slides away.
  private var leaving: ChatMentionLevelView?
  /// Counts slides, so one cut short does not finish over the next.
  private var slideGeneration = 0
  /// Set when the panel hides: the next showing starts at the root (the rows stay as they were
  /// while the panel slides away).
  private var returnsToRoot = false
  private let separator = UIView()
  private var catalog: [ChatMentionItem] = []
  private(set) var activeMention: ActiveMention?
  var query: String { activeMention?.query ?? "" }
  var scoped: String? { activeMention?.scope }
  private var range: NSRange? { activeMention?.range }
  private var applyingEdit = false
  private var dismissedText: String?
  private var browserDraft: (text: String, range: NSRange)?
  private weak var input: UITextView?
  private(set) var showing = false
  private var lastOpenedFileScope = false
  var onChange: (() -> Void)?
  /// Fired when the panel opens in an `@` (unscoped or file) context so the host can lazy-load `@file`.
  var onOpen: (() -> Void)?
  /// Kept for hosts that still route a category to a page; the panel never asks.
  var onBrowse: (([String: String]) -> Void)?
  /// Reads a prompt shortcut's body by id, so choosing one writes the body (web); without it, or
  /// when the read fails, the `/shortcut:<slug>` token goes in and the runtime expands it at send.
  var loadShortcut: ((String) async throws -> RuntimeContract.PromptShortcut)?
  /// Bodies of the shortcuts this showing of the panel lists, read ahead so choosing one writes
  /// its body at once; keyed by id and listed revision, and dropped when the panel hides.
  private var shortcutBodies: [String: RuntimeContract.PromptShortcut] = [:]
  private var shortcutWarmup: Task<Void, Never>?
  /// The height the panel asks for: `visibleRows` rows whatever it lists, or 0 while hidden.
  /// The composer may give it less when the conversation runs out of room.
  private(set) var panelHeight: CGFloat = 0

  override init(frame: CGRect) {
    super.init(frame: frame)
    accessibilityIdentifier = "mention-panel"
    isHidden = true
    alpha = 0
    clipsToBounds = true
    separator.backgroundColor = .separator.withAlphaComponent(0.35)
    separator.isUserInteractionEnabled = false
    addSubview(separator)
    stack = [makeLevel(.root, title: nil)]
  }

  private func makeLevel(_ level: ChatMentionLevel, title: String?) -> ChatMentionLevelView {
    let view = ChatMentionLevelView(level: level, title: title, metrics: metrics)
    view.onBack = { [weak self] in self?.back() }
    view.onChoose = { [weak self] in self?.choose($0) }
    view.onChooseDirectory = { [weak self] in self?.chooseDirectory($0) }
    insertSubview(view, belowSubview: separator)
    return view
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil { reset(animated: false) }
  }

  /// The rows keep their place while the composer's top edge moves: they are laid out at the
  /// panel's settled height and ride its top edge, revealed by its clip. Hiding keeps the last
  /// layout, so the rows slide away behind the prompt rather than collapsing.
  override func layoutSubviews() {
    super.layoutSubviews()
    separator.frame = CGRect(x: 0, y: bounds.height - Self.hairline, width: bounds.width, height: Self.hairline)
    guard showing, bounds.height > 0 else { return }
    UIView.performWithoutAnimation {
      let height = max(0, bounds.height - Self.topInset - Self.bottomInset - Self.hairline)
      // Bounds and centre, not frame: a level change slides the levels by their transforms.
      for view in stack + [leaving].compactMap({ $0 }) {
        view.bounds = CGRect(x: 0, y: 0, width: bounds.width, height: height)
        view.center = CGPoint(x: bounds.width / 2, y: Self.topInset + height / 2)
        view.layoutIfNeeded()
      }
    }
  }

  enum MentionTrigger: Equatable {
    case at
    case skill
    case slash

    init?(character: Character) {
      switch character {
      case "@": self = .at
      case "$", "￥", "¥": self = .skill
      case "/": self = .slash
      default: return nil
      }
    }
  }

  struct ActiveMention: Equatable {
    let range: NSRange
    let trigger: MentionTrigger
    let scope: String?
    let query: String
  }

  private struct PrefixSlice {
    let text: String
    let endOffset: Int
    private let mapOffset: (Int) -> Int?

    init(text: String, endOffset: Int, mapOffset: @escaping (Int) -> Int?) {
      self.text = text
      self.endOffset = endOffset
      self.mapOffset = mapOffset
    }

    func originalOffset(forNormalizedUTF16Offset offset: Int) -> Int? {
      mapOffset(offset)
    }
  }

  private static let triggerCharacters = "@$￥¥/"
  private static let triggerPattern = "(?:^|\\s)[@$￥¥][^\\s@$￥¥]*$|^/[^\\s/]*$"

  private static func markedRange(in input: UITextView) -> NSRange? {
    guard let marked = input.markedTextRange else { return nil }
    let location = input.offset(from: input.beginningOfDocument, to: marked.start)
    let length = input.offset(from: marked.start, to: marked.end)
    guard location != NSNotFound, length != NSNotFound, location >= 0, length > 0 else { return nil }
    return NSRange(location: location, length: length)
  }

  static func activeMention(in input: UITextView) -> ActiveMention? {
    activeMention(text: input.text ?? "", selection: input.selectedRange, markedRange: markedRange(in: input))
  }

  // NSString ranges match UITextView selections, including emoji before the trigger.
  static func activeRange(text: String, selection: NSRange) -> NSRange? {
    activeMention(text: text, selection: selection)?.range
  }

  static func activeMention(text: String, selection: NSRange, markedRange: NSRange? = nil) -> ActiveMention? {
    guard let slice = prefixSlice(text: text as NSString, selection: selection, markedRange: markedRange),
          let token = slice.text.range(of: triggerPattern, options: .regularExpression),
          let at = slice.text[token].firstIndex(where: { triggerCharacters.contains($0) }),
          let trigger = MentionTrigger(character: slice.text[at]) else { return nil }
    let normalizedStart = NSRange(at..<slice.text.endIndex, in: slice.text).location
    guard let originalStart = slice.originalOffset(forNormalizedUTF16Offset: normalizedStart) else { return nil }
    var query = String(slice.text[slice.text.index(after: at)...])
    var scope: String?
    switch trigger {
    case .skill:
      scope = "skill"
    case .slash:
      scope = "cmd"
    case .at:
      if let colon = query.firstIndex(of: ":") {
        let namespace = String(query[..<colon])
        if ChatMentionItem.categories.contains(namespace) {
          scope = namespace
          query = String(query[query.index(after: colon)...])
        }
      }
    }
    return ActiveMention(
      range: NSRange(location: originalStart, length: slice.endOffset - originalStart),
      trigger: trigger,
      scope: scope,
      query: query
    )
  }

  private static func prefixSlice(text: NSString, selection: NSRange, markedRange: NSRange?) -> PrefixSlice? {
    if let markedRange, markedRange.length > 0 {
      let markedEnd = NSMaxRange(markedRange)
      guard markedRange.location >= 0, markedEnd <= text.length,
            selection.location >= markedRange.location, NSMaxRange(selection) <= markedEnd else { return nil }
      let committedPrefix = text.substring(to: markedRange.location)
      let markedText = text.substring(with: markedRange)
      let (normalizedMarked, markedOffsets) = normalizeMarkedText(markedText, startOffset: markedRange.location)
      return PrefixSlice(text: committedPrefix + normalizedMarked, endOffset: markedEnd) { offset in
        if offset < markedRange.location { return offset }
        let markedIndex = offset - markedRange.location
        guard markedIndex >= 0, markedIndex < markedOffsets.count else { return nil }
        return markedOffsets[markedIndex]
      }
    }
    guard selection.length == 0, selection.location > 0, selection.location <= text.length else { return nil }
    return PrefixSlice(text: text.substring(to: selection.location), endOffset: selection.location) { $0 }
  }

  /// Strips Chinese IME Pinyin syllable separators inside marked text (such as iOS Pinyin's
  /// U+2006 six-per-em space, spaces between syllables, and WeType apostrophes) while mapping
  /// each kept UTF-16 code unit back to its original UTF-16 offset in the composer text.
  private static func normalizeMarkedText(_ markedText: String, startOffset: Int) -> (String, [Int]) {
    let scalars = Array(markedText.unicodeScalars)
    var normalized = String()
    normalized.reserveCapacity(markedText.count)
    var offsets: [Int] = []
    offsets.reserveCapacity((markedText as NSString).length)
    var utf16Offset = startOffset
    var inMarkedWord = false

    for index in scalars.indices {
      let scalar = scalars[index]
      let utf16Length = scalar.utf16.count
      let skip: Bool
      if !inMarkedWord {
        skip = false
      } else if scalar.value == 0x2006 || scalar.value == 0x200B || scalar.value == 0x0027 || scalar.value == 0x2019 {
        skip = true
      } else if scalar.value == 0x0020 || scalar.value == 0x00A0 {
        skip = scalars[(index + 1)...].contains { !CharacterSet.whitespacesAndNewlines.contains($0) }
      } else {
        skip = false
      }
      if !skip {
        normalized.unicodeScalars.append(scalar)
        for delta in 0..<utf16Length {
          offsets.append(utf16Offset + delta)
        }
        let isBreak = CharacterSet.whitespacesAndNewlines.contains(scalar) || triggerCharacters.unicodeScalars.contains(scalar)
        inMarkedWord = !isBreak
      }
      utf16Offset += utf16Length
    }
    return (normalized, offsets)
  }

  func update(input: UITextView, items: [ChatMentionItem], enabled: Bool = true) {
    guard !applyingEdit else { return }
    self.input = input
    catalog = items
    let detected = Self.activeMention(in: input)
    let correction: UITextAutocorrectionType = detected != nil && enabled ? .no : .default
    // Invariant: Never call reloadInputViews() while IME marked text is active — toggling input
    // views mid-composition resets the keyboard session and drops Pinyin preedit / candidates.
    if input.markedTextRange == nil, input.autocorrectionType != correction {
      input.autocorrectionType = correction
      input.reloadInputViews()
    }
    guard input.isFirstResponder, browserDraft == nil,
          enabled, let detected, dismissedText != input.text else {
      reset(animated: true)
      return
    }
    activeMention = detected
    if returnsToRoot { popToRoot() }
    // At the root nothing to offer closes the panel; a pushed level shows its own empty state.
    if stack.count == 1 && rows(for: .root).isEmpty {
      reset(animated: true)
      return
    }
    reload()
    setShowing(true)
    warmShortcuts()
  }

  /// Lists the visible level for the current query.
  private func reload() {
    current.show(rows(for: level), query: query)
    if showing { panelHeight = fittedHeight }
  }

  /// One height for every level and query: filtering and moving between levels never move
  /// the composer's edge or the prompt (a level's back row takes room from its list).
  private var fittedHeight: CGFloat {
    ceil(Self.topInset + Self.visibleRows * metrics.rowHeight + Self.bottomInset + Self.hairline)
  }

  /// The rows one level shows for the current query.
  func rows(for level: ChatMentionLevel) -> [ChatMentionItem] {
    Self.rows(for: level, catalog: catalog, query: query, scoped: scoped)
  }

  /// Pure projection of visible rows for one mention level.
  /// `/` (`scoped == "cmd"`) always partitions prompt shortcuts ahead of agent commands and ranks
  /// within each partition independently.
  nonisolated static func rows(
    for level: ChatMentionLevel,
    catalog: [ChatMentionItem],
    query: String,
    scoped: String?
  ) -> [ChatMentionItem] {
    let items = catalog.filter { $0.kind != "category" }
    switch level {
    case .root:
      guard query.isEmpty && scoped == nil else {
        let candidates = items.filter { $0.inScope(scoped) }
        // `/` leads with prompt shortcuts, then the agent's commands (web's category order).
        guard scoped == "cmd" else { return ChatMentionItem.ranked(candidates, query: query) }
        let shortcuts = ChatMentionItem.ranked(candidates.filter { $0.category == "shortcut" }, query: query)
        let commands = ChatMentionItem.ranked(candidates.filter { $0.category != "shortcut" }, query: query)
        return shortcuts + commands
      }
      let provided = catalog.filter { $0.kind == "category" }
      if !provided.isEmpty { return provided }
      return ChatMentionItem.categories.filter { category in
        category == "file" || category == "skill" || items.contains { $0.category == category }
      }.map { category in
        ChatMentionItem(path: category, name: Self.title(category), kind: "category", subtitle: "")
      }
    case .category(let category):
      let scopedItems = items.filter { $0.category == category }
      if category == "file" && query.isEmpty { return scopedItems.filter { Self.parent($0.path).isEmpty } }
      return ChatMentionItem.ranked(scopedItems, query: query)
    case .directory(let path):
      let files = items.filter { $0.category == "file" }
      if query.isEmpty { return files.filter { Self.parent($0.path) == path } }
      return ChatMentionItem.ranked(files.filter { $0.path.hasPrefix(path + "/") }, query: query)
    }
  }

  nonisolated static func title(_ category: String) -> String {
    String(localized: String.LocalizationValue("native.chat.mention." + (ChatMentionItem.labels[category] ?? category)), bundle: .lody)
  }

  private nonisolated static func parent(_ path: String) -> String { (path as NSString).deletingLastPathComponent }

  /// A row was chosen: categories and folders open their level; anything else is inserted.
  func choose(_ item: ChatMentionItem) {
    if item.kind == "category" {
      push(.category(item.path), title: item.name)
    } else if item.kind == "directory" {
      push(.directory(item.path), title: (item.path as NSString).lastPathComponent)
    } else if item.category == "shortcut", loadShortcut != nil {
      insertShortcut(item)
    } else {
      insert(item)
    }
  }

  /// A Role's chip: its emoji and name, as the catalog lists it (web).
  private func roleLabel(_ id: String) -> ChatRoleLabel? {
    guard let role = catalog.first(where: { $0.kind == "role" && ($0.path == id || $0.path.hasPrefix(id + "@")) }) else { return nil }
    let emoji = role.emoji.flatMap { $0.isEmpty ? nil : $0 } ?? "🪼"
    return ChatRoleLabel(emoji: emoji, name: role.name, roleName: role.roleName)
  }

  /// Writes the shortcut's body over the trigger at once when it was read ahead. Otherwise the
  /// trigger becomes a chip named for the shortcut that sends `/shortcut:<slug>` (the runtime
  /// expands it at send), and the body replaces that chip alone when it arrives, never the text
  /// typed meanwhile.
  private func insertShortcut(_ item: ChatMentionItem) {
    guard let input, let range else { return }
    insertShortcut(item, into: input, range: range)
  }

  private func insertShortcut(_ item: ChatMentionItem, into input: UITextView, range: NSRange, prefix: String = "") {
    guard let load = loadShortcut, let composer = input as? ChatComposerInput,
          let token = item.insertText else { return insert(item, into: input, range: range, prefix: prefix) }
    let length = ((input.text ?? "") as NSString).length
    guard NSMaxRange(range) <= length else { return }
    let lead: [ChatComposerSegment] = prefix.isEmpty ? [] : [.plain(prefix)]
    let leadLength = (prefix as NSString).length
    if let body = shortcutBodies[Self.bodyKey(item)] {
      let segments = lead + self.segments(body)
      guard length - range.length + segments.reduce(1, { $0 + ($1.text as NSString).length }) <= 32000 else { return }
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      edit { _ = composer.insertSegments(segments, replacing: range) }
      return
    }
    let label = item.subtitle.isEmpty ? token : item.subtitle
    guard length - range.length + leadLength + (label as NSString).length + 1 <= 32000 else { return }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    var chip: String?
    edit { chip = composer.insertSegments(lead + [.reference(display: label, wire: token)], replacing: range).first }
    guard let chip else { return }
    Task { @MainActor [weak self, weak composer] in
      guard let body = try? await load(item.path), let self, let composer else { return }
      let segments = self.segments(body)
      let current = ((composer.text ?? "") as NSString).length
      guard current - (label as NSString).length + segments.reduce(0, { $0 + ($1.text as NSString).length }) <= 32000 else { return }
      self.edit { composer.replaceReference(chip, token: token, with: segments) }
    }
  }

  private static func bodyKey(_ item: ChatMentionItem) -> String { item.path + "\n" + (item.revision ?? "") }

  private func segments(_ body: RuntimeContract.PromptShortcut) -> [ChatComposerSegment] {
    ChatShortcutInsertion.segments(prompt: body.prompt, mentions: body.mentions) { self.roleLabel($0) }
  }

  private func edit(_ change: () -> Void) {
    applyingEdit = true
    change()
    applyingEdit = false
    onChange?()
  }

  /// Reads the bodies of the shortcuts the visible level lists, one at a time, while it shows.
  private func warmShortcuts() {
    guard shortcutWarmup == nil, let load = loadShortcut else { return }
    shortcutWarmup = Task { @MainActor [weak self] in
      var tried: Set<String> = []
      while let self, self.showing, !Task.isCancelled {
        guard let next = self.rows(for: self.level).first(where: {
          $0.category == "shortcut" && self.shortcutBodies[Self.bodyKey($0)] == nil && !tried.contains(Self.bodyKey($0))
        }) else { break }
        tried.insert(Self.bodyKey(next))
        let body = try? await load(next.path)
        guard !Task.isCancelled else { return }
        if let body, body.revision == next.revision ?? body.revision { self.shortcutBodies[Self.bodyKey(next)] = body }
      }
      if !Task.isCancelled { self?.shortcutWarmup = nil }
    }
  }

  /// A folder level's own row: reference the folder itself.
  func chooseDirectory(_ path: String) {
    let item = catalog.first { $0.path == path && $0.kind == "directory" }
      ?? ChatMentionItem(path: path, name: (path as NSString).lastPathComponent, kind: "directory", subtitle: "")
    insert(item)
  }

  private func push(_ level: ChatMentionLevel, title: String) {
    UISelectionFeedbackGenerator().selectionChanged()
    let from = current
    stack.append(makeLevel(level, title: title))
    slide(from: from, to: current, forward: true)
  }

  private func back() {
    guard stack.count > 1 else { return }
    let from = stack.removeLast()
    slide(from: from, to: current, forward: false)
  }

  /// The next level slides in from the trailing edge over the one it covers (a navigation push
  /// inside the panel's clip) and going back reverses it; both levels are live views, the panel
  /// keeps its height and the prompt keeps the keyboard. Reduce Motion swaps in place.
  private func slide(from: ChatMentionLevelView, to: ChatMentionLevelView, forward: Bool) {
    settleSlide()
    if !forward { leaving = from }
    // Both levels show for the slide; the covered one hides once it is over.
    from.isHidden = false
    to.isHidden = false
    reload()
    setNeedsLayout()
    layoutIfNeeded()
    onChange?()
    let finish = {
      if forward {
        if from !== self.current { from.isHidden = true }
      } else {
        from.removeFromSuperview()
        if self.leaving === from { self.leaving = nil }
      }
    }
    guard window != nil && showing && !UIAccessibility.isReduceMotionEnabled else { return finish() }
    slideGeneration += 1
    let generation = slideGeneration
    let width = bounds.width
    let direction: CGFloat = traitCollection.layoutDirection == .rightToLeft ? -1 : 1
    // The level on top moves the full width (the new one going forward, the old one going
    // back); the one beneath it shifts a little and fades.
    let top = forward ? to : from
    let beneath = forward ? from : to
    bringSubviewToFront(top)
    bringSubviewToFront(separator)
    let covered = CGAffineTransform(translationX: -width * 0.3 * direction, y: 0)
    let offscreen = CGAffineTransform(translationX: width * direction, y: 0)
    if forward {
      to.transform = offscreen
    } else {
      to.transform = covered
      to.alpha = 0
    }
    UIView.lodySpring(duration: 0.35, bounce: 0, options: [.allowUserInteraction]) {
      top.transform = forward ? .identity : offscreen
      beneath.transform = forward ? covered : .identity
      beneath.alpha = forward ? 0 : 1
    } completion: { _ in
      // A slide cut short was already settled by the next one.
      guard generation == self.slideGeneration else { return }
      finish()
      from.transform = .identity
      from.alpha = 1
    }
  }

  /// Ends a slide still running, leaving each level where it lands.
  private func settleSlide() {
    slideGeneration += 1
    for view in stack + [leaving].compactMap({ $0 }) {
      view.layer.removeAllAnimations()
      view.transform = .identity
      view.alpha = 1
      view.isHidden = view !== current
    }
    leaving?.removeFromSuperview()
    leaving = nil
  }

  /// Back to the root without motion (the panel is hidden or about to show).
  private func popToRoot() {
    returnsToRoot = false
    leaving?.removeFromSuperview()
    leaving = nil
    for view in stack.dropFirst() { view.removeFromSuperview() }
    stack.removeLast(stack.count - 1)
    settleSlide()
    current.scrollToTop()
  }

  private func insert(_ item: ChatMentionItem) {
    guard let input, let range else { return }
    insert(item, into: input, range: range)
  }

  private func setShowing(_ value: Bool, animated: Bool = true) {
    let isFileScope = value && (scoped == nil || scoped == "file")
    let enteredFileScope = isFileScope && !lastOpenedFileScope
    lastOpenedFileScope = isFileScope
    let height = value ? fittedHeight : 0
    let changed = showing != value || panelHeight != height
    showing = value
    panelHeight = height
    if value {
      isHidden = false
      setNeedsLayout()
    }
    if enteredFileScope { onOpen?() }
    guard changed else { return }
    let apply = { self.alpha = value ? 1 : 0 }
    if animated && window != nil && !UIAccessibility.isReduceMotionEnabled {
      UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState, .curveEaseOut], animations: apply) { _ in
        if !self.showing { self.isHidden = true }
      }
    } else {
      apply()
      isHidden = !value
    }
  }

  /// Hide and return to the categories, so the next trigger starts at the top.
  private func reset(animated: Bool) {
    activeMention = nil
    shortcutWarmup?.cancel()
    shortcutWarmup = nil
    shortcutBodies = [:]
    setShowing(false, animated: animated)
    returnsToRoot = true
  }

  /// Balanced marked-text teardown for plain `UITextView` hosts (Lexical `ChatComposerInput`
  /// handles this internally via `TextView.performProgrammaticUpdate(replacing:_:)`).
  private static func performReplacingMarkedTextIfNeeded(in input: UITextView, _ change: () -> Void) {
    let hadMarkedText = input.markedTextRange != nil
    if hadMarkedText {
      input.inputDelegate?.textWillChange(input)
      input.inputDelegate?.selectionWillChange(input)
    }
    defer {
      if hadMarkedText {
        input.inputDelegate?.textDidChange(input)
        input.inputDelegate?.selectionDidChange(input)
      }
    }
    if hadMarkedText { input.unmarkText() }
    change()
  }

  func open(input: UITextView) {
    dismissedText = nil
    input.becomeFirstResponder()
    if Self.activeMention(in: input) == nil {
      Self.performReplacingMarkedTextIfNeeded(in: input) {
        let text = (input.text ?? "") as NSString
        let caret = input.selectedRange.location
        var prefix = ""
        if caret > 0 && text.substring(to: caret).last?.isWhitespace == false { prefix = " " }
        input.insertText(prefix + "@")
      }
    }
    onChange?()
  }

  func finishBrowse(path: String?, selectedItem: ChatMentionItem? = nil) {
    guard let input, let draft = browserDraft else { return }
    browserDraft = nil
    guard input.text == draft.text else { return }
    if let path, let item = selectedItem ?? catalog.first(where: { $0.path == path }), item.path == path {
      insert(item, into: input, range: draft.range)
    } else {
      dismissedText = input.text
      onChange?()
    }
  }

  private func insert(_ item: ChatMentionItem, into input: UITextView, range: NSRange, prefix: String = "") {
    let text = prefix + (item.insertText ?? ("@" + item.path)) + " "
    let currentLength = ((input.text ?? "") as NSString).length
    guard NSMaxRange(range) <= currentLength, currentLength - range.length + (text as NSString).length <= 32000 else { return }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    if let composer = input as? ChatComposerInput {
      let resolved = item.resolvedReference
      let lead: [ChatComposerSegment] = prefix.isEmpty ? [] : [.plain(prefix)]
      edit {
        _ = composer.insertSegments(lead + [.reference(display: resolved.label ?? resolved.token, wire: resolved.token, copy: resolved.copyText)],
                                replacing: range)
      }
      return
    }
    let prefixLength = (prefix as NSString).length
    edit {
      Self.performReplacingMarkedTextIfNeeded(in: input) {
        input.selectedRange = range
        input.insertText(text)
      }
      input.textStorage.addAttribute(.foregroundColor, value: UIColor.lodyAccent,
        range: NSRange(location: range.location + prefixLength, length: (text as NSString).length - 1 - prefixLength))
      input.typingAttributes[.foregroundColor] = UIColor.label
    }
  }

  /// Inserts a row chosen outside the panel (the composer `+` overlay's reference pages) at the
  /// caret, as the same chip a trigger would produce; a space separates it from a preceding word,
  /// as a trigger always follows one. `items` is the composer's catalog, for Role labels.
  func insertAtCaret(_ item: ChatMentionItem, in input: UITextView, items: [ChatMentionItem]) {
    guard !applyingEdit, input.markedTextRange == nil else { return }
    catalog = items
    let text = (input.text ?? "") as NSString
    let location = min(max(0, input.selectedRange.location), text.length)
    let range = NSRange(location: location, length: min(input.selectedRange.length, text.length - location))
    let prefix = location > 0 && text.substring(to: location).last?.isWhitespace == false ? " " : ""
    if item.category == "shortcut", loadShortcut != nil {
      insertShortcut(item, into: input, range: range, prefix: prefix)
    } else {
      insert(item, into: input, range: range, prefix: prefix)
    }
  }
}

/// One level of the @ panel: a back row (below the root) over its list. Each opened level is its
/// own live view, so moving between levels slides real rows rather than snapshots, which come
/// out blank inside the composer's glass.
private final class ChatMentionLevelView: UIView, UICollectionViewDelegate {
  let level: ChatMentionLevel
  var onBack: (() -> Void)?
  var onChoose: ((ChatMentionItem) -> Void)?
  var onChooseDirectory: ((String) -> Void)?
  private static let headerHeight: CGFloat = 44
  private static let emptyHeight: CGFloat = 56
  private static let folderRow = "\u{0}folder"
  private let metrics: ChatMentionRowMetrics
  private let backButton = UIButton(type: .custom)
  private let headerLine = UIView()
  private let empty = UILabel()
  private var list: UICollectionView!
  private var data: UICollectionViewDiffableDataSource<Int, String>!
  private var listed: [String: ChatMentionItem] = [:]
  private var listedIDs: [String]?

  init(level: ChatMentionLevel, title: String?, metrics: ChatMentionRowMetrics) {
    self.level = level
    self.metrics = metrics
    super.init(frame: .zero)
    let size = NSCollectionLayoutSize(widthDimension: .fractionalWidth(1), heightDimension: .absolute(metrics.rowHeight))
    let group = NSCollectionLayoutGroup.vertical(layoutSize: size, subitems: [NSCollectionLayoutItem(layoutSize: size)])
    list = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewCompositionalLayout(section: NSCollectionLayoutSection(group: group)))
    list.backgroundColor = .clear
    list.keyboardDismissMode = .none
    list.contentInsetAdjustmentBehavior = .never
    list.alwaysBounceVertical = false
    list.delegate = self
    list.accessibilityIdentifier = "mention-list"
    let registration = UICollectionView.CellRegistration<ChatMentionRowCell, String> { [weak self] cell, _, id in
      guard let self else { return }
      if id == Self.folderRow, case .directory(let path) = self.level {
        cell.configureFolder((path as NSString).lastPathComponent, metrics: self.metrics)
      } else if let item = self.listed[id] {
        cell.configure(item, metrics: self.metrics, identifier: "mention-item:" + item.path)
      }
    }
    data = UICollectionViewDiffableDataSource(collectionView: list) { collection, indexPath, id in
      collection.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
    }
    empty.text = String(localized: "native.chat.mention.empty", bundle: .lody)
    empty.font = .preferredFont(forTextStyle: .subheadline)
    empty.adjustsFontForContentSizeCategory = true
    empty.textColor = .secondaryLabel
    empty.textAlignment = .center
    empty.isHidden = true
    headerLine.backgroundColor = .separator.withAlphaComponent(0.35)
    headerLine.isUserInteractionEnabled = false
    let hasHeader = level != .root
    backButton.isHidden = !hasHeader
    headerLine.isHidden = !hasHeader
    if hasHeader { configureBackButton(title: title ?? "") }
    for view in [backButton, headerLine, list!, empty] { addSubview(view) }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    let header: CGFloat = level == .root ? 0 : Self.headerHeight
    let line: CGFloat = level == .root ? 0 : 1 / UIScreen.main.scale
    backButton.frame = CGRect(x: 0, y: 0, width: bounds.width, height: header)
    headerLine.frame = CGRect(x: 0, y: header, width: bounds.width, height: line)
    let top = header + line
    list.frame = CGRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
    // Rows in place before a slide's first frame.
    list.layoutIfNeeded()
    empty.frame = CGRect(x: metrics.sideInset, y: top, width: max(0, bounds.width - 2 * metrics.sideInset), height: Self.emptyHeight)
  }

  /// The chevron sits in the rows' icon column, the title on their text.
  private func configureBackButton(title: String) {
    backButton.accessibilityLabel = String(localized: "native.chat.mention.back", bundle: .lody)
    backButton.accessibilityValue = title
    backButton.accessibilityIdentifier = "mention-back"
    backButton.configurationUpdateHandler = { button in button.alpha = button.isHighlighted ? 0.55 : 1 }
    backButton.addAction(UIAction { [weak self] _ in self?.onBack?() }, for: .touchUpInside)
    let chevron = UIImageView(image: UIImage(systemName: "chevron.left"))
    chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    chevron.tintColor = .secondaryLabel
    chevron.contentMode = .center
    let label = UILabel()
    label.text = title
    label.font = .systemFont(ofSize: UIFont.preferredFont(forTextStyle: .body).pointSize, weight: .medium)
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .label
    label.lineBreakMode = .byTruncatingMiddle
    for view in [chevron, label] {
      view.translatesAutoresizingMaskIntoConstraints = false
      view.isUserInteractionEnabled = false
      backButton.addSubview(view)
    }
    NSLayoutConstraint.activate([
      chevron.centerXAnchor.constraint(equalTo: backButton.leadingAnchor, constant: metrics.sideInset + metrics.diameter / 2),
      chevron.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
      label.leadingAnchor.constraint(equalTo: backButton.leadingAnchor, constant: metrics.sideInset + metrics.diameter + metrics.labelGap),
      label.trailingAnchor.constraint(lessThanOrEqualTo: backButton.trailingAnchor, constant: -metrics.sideInset),
      label.centerYAnchor.constraint(equalTo: backButton.centerYAnchor),
    ])
  }

  /// Lists `items` (a folder level leads with its own row while unfiltered); unchanged rows are
  /// left alone, since the composer updates on every keystroke.
  func show(_ items: [ChatMentionItem], query: String) {
    var seen = Set<String>()
    // Diffable identifiers must be unique; the catalog can repeat a path.
    var ids = items.map(Self.id).filter { seen.insert($0).inserted }
    if case .directory = level, query.isEmpty { ids.insert(Self.folderRow, at: 0) }
    let next = Dictionary(items.map { (Self.id($0), $0) }, uniquingKeysWith: { first, _ in first })
    guard ids != listedIDs || next != listed else { return }
    listed = next
    listedIDs = ids
    var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
    snapshot.appendSections([0])
    snapshot.appendItems(ids)
    snapshot.reconfigureItems(ids)
    data.apply(snapshot, animatingDifferences: false)
    empty.isHidden = !ids.isEmpty
  }

  func scrollToTop() {
    list.setContentOffset(.zero, animated: false)
  }

  private static func id(_ item: ChatMentionItem) -> String { item.path + "\n" + item.kind }

  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    collectionView.deselectItem(at: indexPath, animated: false)
    guard let id = data.itemIdentifier(for: indexPath) else { return }
    if id == Self.folderRow, case .directory(let path) = level {
      onChooseDirectory?(path)
    } else if let item = listed[id] {
      onChoose?(item)
    }
  }
}

/// Row proportions shared by the @ panel and the composer `+` overlay's reference pages, so
/// both list references alike. Kit-free: the Share Extension compiles the panel without the
/// overlay kit.
struct ChatMentionRowMetrics {
  var diameter: CGFloat
  var rowHeight: CGFloat
  var symbolSize: CGFloat
  var symbolBox: CGFloat = 20
  var labelGap: CGFloat
  var sideInset: CGFloat
  /// The overlay's menus sit the icon on a tinted disc; the @ panel draws it bare.
  var filledDisc = true
  /// Least room above and below a row's text.
  var textInset: CGFloat = 8

  var symbolConfiguration: UIImage.SymbolConfiguration {
    UIImage.SymbolConfiguration(pointSize: symbolSize, weight: .medium, scale: .medium)
  }

  /// Compact rows with bare icons, so the panel leaves the conversation in view; the icon
  /// column is centred on the composer's `+` button (8 pt in, 44 pt wide), lining the panel
  /// up with the prompt below.
  static var panel: Self {
    Self(diameter: 28, rowHeight: 52, symbolSize: 16, labelGap: 12, sideInset: 30 - 14,
         filledDisc: false, textInset: 6)
  }
}

/// One reference row in the overlay kit's menu style: an icon disc (a Role's emoji, otherwise
/// the kind's symbol), the row's title over one secondary line, and a chevron on rows that open
/// a level.
final class ChatMentionRowCell: UICollectionViewCell {
  private let disc = UIView()
  private let icon = UIImageView()
  private let title = UILabel()
  private let detail = UILabel()
  private let text = UIStackView()
  private let chevron = UIImageView(image: UIImage(systemName: "chevron.right"))
  private var laidOut: ChatMentionRowMetrics?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isAccessibilityElement = true
    accessibilityTraits = .button
    disc.backgroundColor = .label.withAlphaComponent(0.08)
    disc.isUserInteractionEnabled = false
    icon.tintColor = .label
    icon.contentMode = .center
    title.font = .preferredFont(forTextStyle: .body)
    title.adjustsFontForContentSizeCategory = true
    title.lineBreakMode = .byTruncatingMiddle
    detail.font = .preferredFont(forTextStyle: .footnote)
    detail.adjustsFontForContentSizeCategory = true
    detail.textColor = .secondaryLabel
    detail.lineBreakMode = .byTruncatingTail
    text.axis = .vertical
    text.spacing = 2
    text.addArrangedSubview(title)
    text.addArrangedSubview(detail)
    text.isUserInteractionEnabled = false
    chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    chevron.tintColor = .tertiaryLabel
    chevron.contentMode = .center
    chevron.setContentHuggingPriority(.required, for: .horizontal)
    for view in [disc, icon, text, chevron] {
      view.translatesAutoresizingMaskIntoConstraints = false
      contentView.addSubview(view)
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override var isHighlighted: Bool {
    didSet { contentView.alpha = isHighlighted ? 0.55 : enabledAlpha }
  }
  private var enabledAlpha: CGFloat = 1

  private func layout(_ metrics: ChatMentionRowMetrics) {
    guard laidOut == nil else { return }
    laidOut = metrics
    disc.layer.cornerRadius = metrics.diameter / 2
    disc.backgroundColor = metrics.filledDisc ? .label.withAlphaComponent(0.08) : .clear
    icon.preferredSymbolConfiguration = metrics.symbolConfiguration
    // The overlay's pages size rows by estimate; the panel's are absolute.
    let height = contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: metrics.rowHeight)
    height.priority = .required - 1
    NSLayoutConstraint.activate([
      height,
      disc.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: metrics.sideInset),
      disc.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      disc.widthAnchor.constraint(equalToConstant: metrics.diameter),
      disc.heightAnchor.constraint(equalToConstant: metrics.diameter),
      icon.centerXAnchor.constraint(equalTo: disc.centerXAnchor),
      icon.centerYAnchor.constraint(equalTo: disc.centerYAnchor),
      icon.widthAnchor.constraint(equalToConstant: metrics.symbolBox),
      icon.heightAnchor.constraint(equalToConstant: metrics.symbolBox),
      text.leadingAnchor.constraint(equalTo: disc.trailingAnchor, constant: metrics.labelGap),
      text.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -8),
      text.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      text.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: metrics.textInset),
      text.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -metrics.textInset),
      chevron.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -max(16, metrics.sideInset)),
      chevron.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
    ])
  }

  func configure(_ item: ChatMentionItem, metrics: ChatMentionRowMetrics, enabled: Bool = true, identifier: String) {
    layout(metrics)
    if item.kind == "role" {
      icon.image = ChatMentionItem.emojiImage(item.emoji.flatMap { $0.isEmpty ? nil : $0 } ?? "🪼", size: metrics.symbolBox)
    } else {
      icon.image = UIImage(systemName: item.glyph)
    }
    icon.tintColor = metrics.filledDisc ? .label : .secondaryLabel
    title.text = item.listTitle
    title.textColor = .label
    detail.text = item.subtitle
    detail.isHidden = item.subtitle.isEmpty
    let opens = item.kind == "category" || item.kind == "directory"
    chevron.isHidden = !opens
    enabledAlpha = enabled ? 1 : 0.55
    contentView.alpha = enabledAlpha
    accessibilityLabel = item.listTitle
    accessibilityValue = item.subtitle.isEmpty ? nil : item.subtitle
    accessibilityIdentifier = identifier
    if enabled {
      accessibilityTraits.remove(.notEnabled)
    } else {
      accessibilityTraits.insert(.notEnabled)
    }
  }

  /// A folder level's own row: reference the folder itself.
  func configureFolder(_ name: String, metrics: ChatMentionRowMetrics) {
    layout(metrics)
    icon.image = UIImage(systemName: "folder.badge.plus")
    icon.tintColor = .lodyAccent
    title.text = String.localizedStringWithFormat(String(localized: "native.chat.mention.directory", bundle: .lody), name)
    title.textColor = .lodyAccent
    detail.text = nil
    detail.isHidden = true
    chevron.isHidden = true
    enabledAlpha = 1
    contentView.alpha = 1
    accessibilityLabel = title.text
    accessibilityValue = nil
    accessibilityIdentifier = "mention-use-directory"
    accessibilityTraits.remove(.notEnabled)
  }
}

/// Exercise the production SessionScreen/CreateSessionScreen wiring without a cloud account.
@MainActor enum MentionFixture {
  private static var creationSequence = 0
  static func response(_ payload: String, options: Bool = false) -> String? {
    guard LodyUIVerify.mentions,
          let data = payload.data(using: .utf8),
          let args = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          args["workspaceId"] as? String == "ui-home" else { return nil }
    if options {
      creationSequence += 1
      let sessionId = "ui-new-\(creationSequence)"
      if (args["projectId"] as? String)?.hasPrefix("github:") == true {
        return ##"{"sessionId":"\##(sessionId)","agents":[{"id":"fixture","name":"Fixture Agent","machineId":"ui","machineName":"Fixture Mac","cliType":"builtin","agentType":"codex"},{"id":"shared-agent","name":"Teammate Agent","machineId":"shared","machineName":"Teammate Mac","cliType":"builtin","agentType":"codex"}],"capabilities":[]}"##
      }
      return ##"{"sessionId":"\##(sessionId)","agents":[{"id":"fixture","name":"Fixture Agent","machineId":"ui","machineName":"Fixture Mac","cliType":"builtin","agentType":"codex"}],"capabilities":[]}"##
    }
    switch args["category"] as? String {
    case "skill":
      return ##"{"items":[{"path":"/fixture/skills/auth/SKILL.md","name":"auth-review","kind":"skill","subtitle":"Review authentication","insertText":"$auth-review"}],"truncated":false,"incomplete":false}"##
    case "session":
      return ##"{"items":[{"path":"ui-review","name":"Review authentication","kind":"session","subtitle":"Lody iOS","insertText":"@session:ui-review"},{"path":"ui-followup","name":"Follow up","kind":"session","subtitle":"Lody iOS","insertText":"@session:ui-followup"}],"truncated":false,"incomplete":false}"##
    case "role":
      return ##"{"items":[{"path":"role-reviewer","name":"Reviewer","kind":"role","subtitle":"Review changes and report regressions","insertText":"@role:role-reviewer"}],"truncated":false,"incomplete":false}"##
    case "issue":
      return ##"{"items":[{"path":"issue:11","name":"Mentions alignment","kind":"issue","subtitle":"LodyAI/Lody #11","insertText":"#11"}],"truncated":false,"incomplete":false}"##
    case "pr":
      return ##"{"items":[{"path":"pr:12","name":"Review implementation","kind":"pr","subtitle":"LodyAI/Lody #12","insertText":"#12"}],"truncated":false,"incomplete":false}"##
    case "cmd":
      return ##"{"items":[{"path":"ui-review-shortcut","name":"/shortcut:review","kind":"cmd","subtitle":"Review","insertText":"/shortcut:review","revision":"r1"},{"path":"compact","name":"compact","kind":"cmd","subtitle":"Compact this conversation","insertText":"/compact"}],"truncated":false,"incomplete":false}"##
    case "file":
      return ##"{"items":[{"path":"src","name":"src","kind":"directory","subtitle":""},{"path":"src/session.ts","name":"session.ts","kind":"file","subtitle":"src","insertText":"@src/session.ts"}],"truncated":true,"incomplete":false}"##
    default:
      return ##"{"items":[],"truncated":false,"incomplete":false}"##
    }
  }

  /// The listed fixture shortcut's body, so choosing it runs the production insertion offline.
  static func shortcut(_ id: String) -> RuntimeContract.PromptShortcut? {
    guard LodyUIVerify.mentions, id == "ui-review-shortcut" else { return nil }
    return try? JSONDecoder().decode(RuntimeContract.PromptShortcut.self, from: Data(##"""
    {"v":1,"id":"ui-review-shortcut","workspaceId":"ui-home","ownerUserId":"ui","name":"Review","slug":"review","scope":{},"revision":"r1","createdAt":1,"updatedAt":1,"prompt":"Review the diff","mentions":[]}
    """##.utf8))
  }
}
