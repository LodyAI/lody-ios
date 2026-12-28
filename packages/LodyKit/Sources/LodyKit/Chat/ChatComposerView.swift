#if !LODY_SHARE_EXTENSION
import AnchoredOverlayKit
import AVFoundation
import Photos
#endif
import ChatKit
import EditorHistoryPlugin
import Lexical
import LexicalHTML
import LexicalLinkPlugin
import LexicalListPlugin
import LexicalMarkdown
import LodyDesignSystem
import UIKit
import UniformTypeIdentifiers

private struct ChatComposerState: Decodable {
  var mentionItems: [ChatMentionItem]?
  var actionBar: ChatActionBarState?
#if !LODY_SHARE_EXTENSION
  var usage: ChatSessionUsage?
#endif
  var editable = true
  var canSend = false
  var canMutateQueue: Bool?
  var sending = false
  var running: Bool?
  var canSteer: Bool?
  var canStop: Bool?
  var stopping: Bool?
  var controlling: Bool?
  var steerID: String?
  var interruptTurnID: String?
  var queuedMessageBehavior: String?
  var notice = ""
  var connection: String?
  var placeholder = String(localized: "native.chat.composer.placeholder", bundle: .lody)
  var promptSuggestion: String?
}

/// Secondary capsule pill for accepting a prompt suggestion. Expands its vertical
/// touch target to meet the 44 pt HIG minimum without stealing taps from the
/// suggestion text to its trailing side.
private final class PromptSuggestionApplyButton: UIButton {
  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    guard isEnabled, !isHidden, alpha > 0.01 else { return false }
    let verticalExtra = max(0, (44 - bounds.height) / 2)
    let hitBounds = bounds.inset(by: UIEdgeInsets(top: -verticalExtra, left: -6, bottom: -verticalExtra, right: -4))
    return hitBounds.contains(point)
  }
}

/// Pass-through overlay matching web `pointer-events: none` except on the Apply pill.
private final class PromptSuggestionOverlayView: UIView {
  weak var applyButton: UIButton?

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard !isHidden, alpha > 0.01, let applyButton, !applyButton.isHidden else { return nil }
    let converted = convert(point, to: applyButton)
    return applyButton.point(inside: converted, with: event) ? applyButton : nil
  }
}

struct ComposerPaste {
  let trial: RichPaste.Trial
  let plainText: String?

  var fileName: String { trial.source == .plain ? ChatAttachment.pastedTextName : "Text.md" }
  var fileText: String { trial.source == .plain ? plainText ?? trial.markdown : trial.markdown }
}

// The editor is only touched on the main actor; the trial runs on a headless peer.
private final class ComposerPasteJob: @unchecked Sendable {
  let editor: Editor
  let providers: [NSItemProvider]

  init(editor: Editor, providers: [NSItemProvider]) {
    self.editor = editor
    self.providers = providers
  }
}

final class ChatComposerInput: TextView {
  var onPasteItems: (([NSItemProvider]) -> Bool)?
  var onPasteLongText: ((ComposerPaste) -> Bool)?
  /// Return on a hardware keyboard sends, as on web; Shift-Return keeps inserting a line break.
  /// Software keyboards never deliver key commands, so their Return still types a newline.
  var onHardwareReturn: (() -> Void)?

  private lazy var hardwareReturnCommand: UIKeyCommand = {
    let command = UIKeyCommand(input: "\r", modifierFlags: [], action: #selector(hardwareReturn(_:)))
    command.wantsPriorityOverSystemBehavior = true
    return command
  }()

  override var keyCommands: [UIKeyCommand]? {
    (super.keyCommands ?? []) + [hardwareReturnCommand]
  }

  @objc private func hardwareReturn(_ sender: Any?) {
    onHardwareReturn?()
  }

  static func makeEditorView() -> LexicalView {
    let theme = Theme()
    theme.indentSize = 22.0
    theme.root = [.font: UIFont.dynamic(of: 17), .foregroundColor: UIColor.label]
    theme.code = [
      .paddingHead: 8.0, .paddingTail: -8.0,
      .codeBlockCustomDrawing: CodeBlockCustomDrawingAttributes(background: .secondarySystemFill, border: .separator, borderWidth: 0.5),
    ]
    theme.quote = [
      .paddingHead: 12.0,
      .quoteCustomDrawing: QuoteCustomDrawingAttributes(barColor: .separator, barWidth: 3, rounded: true, barInsets: .zero),
    ]
    setContentFonts(of: theme, body: UIFont.dynamic(of: 17))
    let history = EditorHistoryPlugin()
    let config = EditorConfig(theme: theme, plugins: [ListPlugin(), LinkPlugin(), MarkdownShortcutPlugin(), history])
    // Let Lexical suppress the keyboard's own expected caret moves during typing.
    // It still reports unexpected selections, e.g. after a Markdown shortcut.
    let flags = FeatureFlags(proxyTextViewInputDelegate: true)
    let view = LexicalView(editorConfig: config, featureFlags: flags, textViewType: ChatComposerInput.self)
    try? view.editor.registerNode(nodeType: .lodyReference, class: ChatReferenceNode.self)
    ChatReferenceNode.registerChipDrawing(in: view.editor)
    if let input = view.textView as? ChatComposerInput {
      input.history = history
      input.installCopyCutCommands()
    }
    return view
  }

  // Matches ChatMarkdownTheme's title font, which the transcript uses for every heading level.
  private static func setContentFonts(of theme: Theme, body: UIFont) {
    let code = UIFont.monospacedSystemFont(ofSize: body.pointSize, weight: .regular)
    theme.setValue(.text, forSubtype: TextNodeThemeSubtype.code, value: [.font: code, .backgroundColor: UIColor.tertiarySystemFill])
    theme.code?[.font] = code
    let font = UIFont.systemFont(ofSize: body.pointSize * 20 / 17, weight: .semibold)
    for tag in ["h1", "h2", "h3", "h4", "h5", "h6"] {
      theme.setValue(.heading, forSubtype: tag, value: [.font: font])
    }
  }

  private var history: EditorHistoryPlugin? {
    didSet {
      guard let undoManager = history?.undoManager else { return }
      for name in [Notification.Name.NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange] {
        NotificationCenter.default.addObserver(self, selector: #selector(historyDidChange), name: name, object: undoManager)
      }
    }
  }

  override var undoManager: UndoManager? {
    history?.undoManager ?? super.undoManager
  }

  @objc private func historyDidChange() {
    delegate?.textViewDidChange?(self)
  }

  override var font: UIFont? {
    didSet {
      guard let font, (editor.getTheme().root?[.font] as? UIFont) != font else { return }
      editor.getTheme().root?[.font] = font
      Self.setContentFonts(of: editor.getTheme(), body: font)
      try? editor.update { editor.dirtyType = .fullReconcile }
    }
  }

  /// A reference chip's label to the token the agent receives, for chips that show something
  /// friendlier than their token (an Agent Role reads "🧪 Reviewer" but sends `@role:<id>`).
  private(set) var labelledReferences: [String: String] = [:]

  /// The text sent: each labelled chip's wire token restored in place, chip by chip in order.
  var markdown: String {
    let legacy = labelledReferences
    let exporter = MarkdownExporter(transformers: [.textMatch { node, _, _ in
      guard let reference = node as? ChatReferenceNode else { return nil }
      return reference.resolvedWireToken(legacy: legacy)
    }] + MarkdownExporter.gfm.transformers, escapesText: false, preservesNewlines: true)
    return (try? exporter.export(editor)) ?? (text ?? "")
  }

  /// Portable expanded copy text: each chip rendered with its Skill path, session link or Role ID.
  var copyMarkdown: String {
    (try? copyMarkdownExporter(legacy: labelledReferences).export(editor)) ?? (text ?? "")
  }

  private func copyMarkdownExporter(legacy: [String: String]) -> MarkdownExporter {
    MarkdownExporter(transformers: [.textMatch { node, _, _ in
      guard let reference = node as? ChatReferenceNode else { return nil }
      return reference.resolvedCopyText(legacy: legacy)
    }] + MarkdownExporter.gfm.transformers, escapesText: false, preservesNewlines: true)
  }

  private func installCopyCutCommands() {
    _ = editor.registerCommand(type: .copy, listener: { [weak self] payload in
      guard let self, let pasteboard = payload as? UIPasteboard else { return false }
      _ = self.copySelectionToPasteboard(pasteboard)
      return true
    }, priority: .High, shouldWrapInUpdateBlock: false)
    _ = editor.registerCommand(type: .cut, listener: { [weak self] payload in
      guard let self, let pasteboard = payload as? UIPasteboard else { return false }
      guard self.copySelectionToPasteboard(pasteboard) else { return true }
      try? self.editor.update {
        if let selection = try? getSelection() as? RangeSelection, !selection.isCollapsed() {
          try selection.insertText("")
        }
      }
      return true
    }, priority: .High, shouldWrapInUpdateBlock: false)
  }

  private func copySelectionToPasteboard(_ pasteboard: UIPasteboard) -> Bool {
    guard selectedRange.length > 0 else { return false }
    let rangeToCopy = selectedRange
    var encodedNodes: Data?
    try? editor.update {
      guard let selection = try? getSelection() else { return }
      if let range = selection as? RangeSelection {
        try? range.applyNativeSelection(NativeSelection(range: rangeToCopy, affinity: .forward))
        if range.isCollapsed() { return }
      }
      if let data = try? encodeSelectedNodes(editor: editor, selection: selection), !data.isEmpty {
        encodedNodes = data
      }
    }
    guard let encodedNodes else { return false }
    let copyText = composerRichPaste.export(encodedNodes, registrations: editor.registeredNodeTypes) ?? ""
    pasteboard.items = [[
      UTType.utf8PlainText.identifier: copyText,
      PasteboardReader.markdownType: Data(copyText.utf8),
      LexicalConstants.pasteboardIdentifier: encodedNodes,
    ]]
    return true
  }

  /// The chips' UTF-16 ranges in `text`, so the sent bubble draws the same chips over the
  /// shown text before the runtime's own reference spans arrive.
  var chipReferences: [[String: Any]] {
    var result: [[String: Any]] = []
    textStorage.enumerateAttribute(.lodyReferenceChip, in: NSRange(location: 0, length: textStorage.length)) { value, range, _ in
      guard value != nil, range.length > 0 else { return }
      result.append(["start": range.location, "end": NSMaxRange(range), "kind": "mention"])
    }
    return result
  }

  /// The labels of the chips in the editor, in document order.
  private var referenceLabels: [String] {
    var labels: [String] = []
    try? editor.read {
      func collect(_ node: Node) {
        if let reference = node as? ChatReferenceNode { labels.append(reference.getTextContent()) }
        (node as? ElementNode)?.getChildren().forEach(collect)
      }
      getRoot().map(collect)
    }
    return labels
  }

  /// Cached role key (`id@machineId` / `id`) -> emoji from the latest catalog hydration.
  private var knownRoleEmojis: [String: String] = [:]

  private func roleEmoji(id: String, machineId: String?) -> String? {
    if let machineId, !machineId.isEmpty,
       let scoped = knownRoleEmojis[ChatExpandedReferenceParser.roleKey(id: id, machineId: machineId)] {
      return scoped
    }
    return knownRoleEmojis[id]
  }

  func hydrateReferences(_ items: [ChatMentionItem]) {
    var roleEmojis = knownRoleEmojis
    var ambiguousBareRoleIds: Set<String> = []
    var seenBareRoleIds: [String: String] = [:]
    var labels: [String: String] = [:]
    var copyTexts: [String: String] = [:]
    var skillCopyTexts: [String: String] = [:]
    var ambiguousSkills: Set<String> = []
    for item in items {
      let resolved = item.resolvedReference
      if item.kind == "role", let emoji = item.emoji, !emoji.isEmpty {
        let raw = item.insertText ?? ("@" + item.path)
        let target = raw.hasPrefix("@role:") ? String(raw.dropFirst("@role:".count)) : item.path
        let parts = target.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
        let roleId = String(parts[0])
        let machineId = parts.count > 1 ? String(parts[1]) : nil
        if !roleId.isEmpty {
          roleEmojis[ChatExpandedReferenceParser.roleKey(id: roleId, machineId: machineId)] = emoji
          if let existing = seenBareRoleIds[roleId], existing != emoji {
            ambiguousBareRoleIds.insert(roleId)
          } else {
            seenBareRoleIds[roleId] = emoji
          }
        }
      }
      if let label = resolved.label, (item.kind == "session" || item.kind == "role") {
        if labels[resolved.token] == nil { labels[resolved.token] = label }
      }
      guard let copy = resolved.copyText, !copy.isEmpty else { continue }
      if item.kind == "session" || item.kind == "role" {
        if copyTexts[resolved.token] == nil { copyTexts[resolved.token] = copy }
      } else if item.kind == "skill" {
        if skillCopyTexts[resolved.token] != nil {
          ambiguousSkills.insert(resolved.token)
        } else {
          skillCopyTexts[resolved.token] = copy
        }
      }
    }
    for (roleId, emoji) in seenBareRoleIds where !ambiguousBareRoleIds.contains(roleId) {
      roleEmojis[roleId] = emoji
    }
    for token in ambiguousSkills { skillCopyTexts.removeValue(forKey: token) }
    knownRoleEmojis = roleEmojis

    let legacy = labelledReferences
    var updates: [(key: NodeKey, wire: String, label: String?, copy: String?)] = []
    try? editor.read {
      func collect(_ node: Node) {
        if let reference = node as? ChatReferenceNode {
          let token = reference.resolvedWireToken(legacy: legacy)
          let nextLabel: String?
          if let direct = labels[token] {
            nextLabel = direct
          } else if let info = ChatExpandedReferenceParser.roleInfo(from: token),
                    let emoji = roleEmoji(id: info.id, machineId: info.machineId), !emoji.isEmpty {
            nextLabel = "\(emoji) \(info.name)"
          } else {
            nextLabel = nil
          }
          let nextCopy = copyTexts[token] ?? (reference.copyText == nil ? skillCopyTexts[token] : nil)
          let labelChanged = nextLabel != nil && nextLabel != reference.getTextContent()
          let copyChanged = nextCopy != nil && nextCopy != reference.copyText
          if labelChanged || copyChanged {
            updates.append((
              key: reference.key,
              wire: token,
              label: labelChanged ? nextLabel : nil,
              copy: copyChanged ? nextCopy : nil
            ))
          }
        }
        (node as? ElementNode)?.getChildren().forEach(collect)
      }
      getRoot().map(collect)
    }
    guard !updates.isEmpty else { return }
    try? editor.update {
      for item in updates {
        guard let reference: ChatReferenceNode = getNodeByKey(key: item.key) else { continue }
        let writable: ChatReferenceNode = try reference.getWritable()
        writable.referenceToken = item.wire
        if let copy = item.copy { writable.copyText = copy }
        if let label = item.label { try writable.setText(label) }
      }
    }
  }

  var serializedState: String? {
    text.isEmpty ? nil : try? editor.getEditorState().toJSON()
  }

  // Drafts persist the editor state; anything else is plain text from an older build.
  var draftEnvelope: String {
    guard let state = serializedState, let json = try? JSONSerialization.jsonObject(with: Data(state.utf8)) else { return text ?? "" }
    let envelope: [String: Any] = ["v": 1, "lexical": json]
    guard let data = try? JSONSerialization.data(withJSONObject: envelope), let value = String(data: data, encoding: .utf8) else { return text ?? "" }
    return value
  }

  func restoreDraft(_ stored: String) {
    if let data = stored.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      object["v"] as? Int == 1, let lexical = object["lexical"], let state = try? JSONSerialization.data(withJSONObject: lexical),
      let json = String(data: state, encoding: .utf8), restore(state: json) {
      labelledReferences = (object["references"] as? [String: String]) ?? [:]
      return
    }
    labelledReferences = [:]
    text = stored
  }

  @discardableResult
  func restore(state json: String) -> Bool {
    guard let state = try? EditorState.fromJSON(json: json, editor: editor), (try? editor.setEditorState(state)) != nil else { return false }
    try? editor.update { _ = try getRoot()?.selectEnd() }
    return true
  }

  func appendParagraphs(_ value: String) {
    guard !text.isEmpty else {
      text = value
      return
    }
    try? editor.update {
      guard let root = getRoot() else { return }
      var last: ParagraphNode?
      for line in [""] + value.components(separatedBy: "\n") {
        let paragraph = createParagraphNode()
        if !line.isEmpty { try paragraph.append([createTextNode(text: line)]) }
        try root.append([paragraph])
        last = paragraph
      }
      _ = try last?.selectEnd()
    }
  }

  /// Inserts a reference chip over `range`. With a `label` the chip shows it and sends `token`.
  @discardableResult
  func insertReference(_ token: String, label: String? = nil, copyText: String? = nil, replacing range: NSRange) -> NodeKey? {
    insertSegments([.reference(display: label ?? token, wire: token, copy: copyText)], replacing: range).first
  }

  /// Inserts text and reference chips over `range` (a prompt shortcut's body, with its references
  /// as chips), then a space. Returns the inserted chips' node keys.
  @discardableResult
  func insertSegments(_ segments: [ChatComposerSegment], replacing range: NSRange) -> [NodeKey] {
    var keys: [NodeKey] = []
    performProgrammaticUpdate(replacing: range) { selection in
      let nodes = Self.makeNodes(segments) + [createTextNode(text: " ")]
      _ = try selection.insertNodes(nodes: nodes, selectStart: false)
      keys = nodes.compactMap { ($0 as? ChatReferenceNode)?.key }
    }
    return keys
  }

  /// Replaces one chip (still sending `token`) with `segments`, leaving the rest of the prompt
  /// and the caret where they are. False when the chip is gone (deleted, sent or replaced).
  @discardableResult
  func replaceReference(_ key: NodeKey, token: String, with segments: [ChatComposerSegment]) -> Bool {
    var replaced = false
    try? editor.update {
      guard let chip: ChatReferenceNode = getNodeByKey(key: key), chip.referenceToken == token,
            chip.getParent() != nil else { return }
      let selection = try getSelection() as? RangeSelection
      let caretOnChip = selection.map { $0.anchor.key == key || $0.focus.key == key } ?? false
      let nodes = Self.makeNodes(segments)
      guard let first = nodes.first else { return }
      var last = try chip.replace(replaceWith: first)
      for node in nodes.dropFirst() { last = try last.insertAfter(nodeToInsert: node) }
      if caretOnChip { _ = try last.selectNext(anchorOffset: 0, focusOffset: 0) }
      replaced = true
    }
    if replaced { delegate?.textViewDidChange?(self) }
    return replaced
  }

  nonisolated private static func referenceNode(display: String, wire: String, copy: String?) -> ChatReferenceNode {
    let node = ChatReferenceNode(text: display, key: nil)
    node.referenceToken = wire
    node.copyText = copy
    return node
  }

  nonisolated private static func makeNodes(_ segments: [ChatComposerSegment]) -> [Node] {
    var nodes: [Node] = []
    for segment in segments {
      switch segment {
      case .reference(let display, let wire, let copy):
        guard !display.isEmpty else { continue }
        nodes.append(referenceNode(display: display, wire: wire, copy: copy))
      case .plain(let content):
        guard !content.isEmpty else { continue }
        // A body's newlines become line breaks.
        let lines = content.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
          if index > 0 { nodes.append(createLineBreakNode()) }
          if !line.isEmpty { nodes.append(createTextNode(text: line)) }
        }
      }
    }
    return nodes
  }

  private nonisolated static let sessionLinkRegex = try? NSRegularExpression(
    pattern: "^\(ChatReferenceCopy.sessionWirePattern)$",
    options: []
  )

  /// Normalizes a pasted expanded session link (`[@Title](lody://session/<id>)`) back to its
  /// canonical `@session:<id>` wire token so duplicate-drop checks catch pasted chips too.
  nonisolated static func canonicalSessionToken(from wire: String) -> String? {
    guard wire.contains("](lody://session/"), let regex = sessionLinkRegex else { return nil }
    let ns = wire as NSString
    guard let match = regex.firstMatch(in: wire, range: NSRange(location: 0, length: ns.length)),
          match.range(at: 2).location != NSNotFound else { return nil }
    let sessionId = ns.substring(with: match.range(at: 2))
    return sessionId.isEmpty ? nil : "@session:" + sessionId
  }

  /// What the prompt's chips send (`@session:<id>`, `@role:<id>`, `@path`…).
  var referenceWireTokens: Set<String> {
    let legacy = labelledReferences
    var tokens: Set<String> = []
    try? editor.read {
      func collect(_ node: Node) {
        if let reference = node as? ChatReferenceNode {
          let token = reference.resolvedWireToken(legacy: legacy)
          tokens.insert(token)
          if let canonical = Self.canonicalSessionToken(from: token) { tokens.insert(canonical) }
        }
        (node as? ElementNode)?.getChildren().forEach(collect)
      }
      getRoot().map(collect)
    }
    return tokens
  }

  var referenceTokens: [String] {
    var tokens: [String] = []
    try? editor.read {
      func collect(_ node: Node) {
        if let reference = node as? ChatReferenceNode { tokens.append(reference.getTextContent()) }
        (node as? ElementNode)?.getChildren().forEach(collect)
      }
      getRoot().map(collect)
    }
    return tokens
  }

  override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
    // While an input method is composing (pinyin, kana…), Return commits the candidate.
    if action == #selector(hardwareReturn(_:)) { return isEditable && markedTextRange == nil && onHardwareReturn != nil }
    if action == #selector(pastePlainText(_:)) { return isEditable && UIPasteboard.general.hasStrings }
    if action == #selector(paste(_:)), isEditable, UIPasteboard.general.numberOfItems > 0 { return true }
    return super.canPerformAction(action, withSender: sender)
  }

  /// A conversation dragged to be referenced (`SessionReferenceDrag`). The page's drop target
  /// inserts it as a chip; the prompt's own drop and paste never take it as text or a file.
  nonisolated static let droppedReferenceType = "ai.lody.session-reference"

  nonisolated static func isDroppedReference(_ provider: NSItemProvider) -> Bool {
    provider.hasItemConformingToTypeIdentifier(droppedReferenceType)
  }

  override func canPaste(_ itemProviders: [NSItemProvider]) -> Bool {
    if itemProviders.contains(where: Self.isDroppedReference) { return false }
    return ChatAttachment.canPaste(itemProviders) || super.canPaste(itemProviders)
  }

  override func paste(itemProviders: [NSItemProvider]) {
    let providers = itemProviders.filter { !Self.isDroppedReference($0) }
    guard !providers.isEmpty else { return }
    pasteContent(providers, plainTextOnly: false)
  }

  override func paste(_ sender: Any?) {
    pasteContent(UIPasteboard.general.itemProviders, plainTextOnly: false)
  }

  @objc func pastePlainText(_ sender: Any?) {
    pastePlainText(from: UIPasteboard.general.itemProviders)
  }

  func pastePlainText(from providers: [NSItemProvider]) {
    pasteContent(providers, plainTextOnly: true)
  }

  private var composerRichPaste: RichPaste {
    RichPaste(html: .gfm, markdown: .gfm, exporter: copyMarkdownExporter(legacy: labelledReferences))
  }

  nonisolated private static func pasteNodes(from segments: [ChatComposerSegment]) throws -> [Node] {
    var lines: [[Node]] = [[]]
    for segment in segments {
      switch segment {
      case .reference(let display, let wire, let copy):
        guard !display.isEmpty else { continue }
        lines[lines.count - 1].append(referenceNode(display: display, wire: wire, copy: copy))
      case .plain(let content):
        let parts = content.components(separatedBy: "\n")
        for (index, part) in parts.enumerated() {
          if index > 0 { lines.append([]) }
          if !part.isEmpty { lines[lines.count - 1].append(createTextNode(text: part)) }
        }
      }
    }
    if lines.count == 1 { return lines[0] }
    return try lines.map { children in
      let paragraph = createParagraphNode()
      if !children.isEmpty { try paragraph.append(children) }
      return paragraph
    }
  }

  private func pasteContent(_ providers: [NSItemProvider], plainTextOnly: Bool) {
    guard isEditable else { return }
    if !plainTextOnly, onPasteItems?(providers) == true { return }
    unmarkText()
    let job = ComposerPasteJob(editor: editor, providers: providers)
    let richPaste = composerRichPaste
    let roleEmojis = knownRoleEmojis
    let plain = plainTextOnly || ((try? richPaste.prefersPlainText(in: editor)) ?? false)
    Task { @MainActor [weak self] in
      let rawSources = await PasteboardReader.sources(job.providers, plainTextOnly: plain)
      let hasLexical = rawSources.contains { $0.kind == .lexical }
      let parsedSegments: [ChatComposerSegment]?
      if !plain && !hasLexical,
         let candidate = rawSources.first(where: { $0.kind == .plain }) ?? rawSources.first(where: { $0.kind == .markdown }) {
        parsedSegments = ChatExpandedReferenceParser.parse(candidate.text) { id, machineId in
          if let machineId, !machineId.isEmpty,
             let scoped = roleEmojis[ChatExpandedReferenceParser.roleKey(id: id, machineId: machineId)] {
            return scoped
          }
          return roleEmojis[id]
        }
      } else {
        parsedSegments = nil
      }
      let sources = hasLexical ? rawSources : rawSources.filter { source in
        !(source.kind == .markdown && (source.text.contains("<message-quote>") || source.text.contains("@\"")))
      }
      let trial = await Task.detached {
        if let parsedSegments {
          return try? richPaste.trial(for: job.editor) {
            try Self.pasteNodes(from: parsedSegments)
          }
        }
        return try? richPaste.trial(sources, for: job.editor)
      }.value
      guard let self, self.isEditable else { return }
      guard let trial else {
        if !plainTextOnly && sources.isEmpty { self.pasteProviders(providers) }
        return
      }
      let paste = ComposerPaste(trial: trial, plainText: sources.first { $0.kind == .plain }?.text)
      if !plainTextOnly, ChatAttachment.shouldPromotePastedText(trial.markdown), self.onPasteLongText?(paste) == true { return }
      self.insertPaste(paste)
    }
  }

  @discardableResult
  func insertPaste(_ paste: ComposerPaste, at location: Int? = nil) -> Bool {
    if let location { selectedRange = NSRange(location: min(location, (text as NSString).length), length: 0) }
    guard delegate?.textView?(self, shouldChangeTextIn: selectedRange, replacementText: paste.trial.markdown) != false,
      (try? RichPaste.gfm.insert(paste.trial, into: editor)) != nil
    else { return false }
    delegate?.textViewDidChange?(self)
    return true
  }

  private func pasteProviders(_ providers: [NSItemProvider]) {
    super.paste(itemProviders: providers)
  }
}

private final class ChatComposerProgressView: UIView {
  private static let rotationKey = "composer.loading.rotation"
  private static let spinnerFrameRate = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
  private let arc = CAShapeLayer()
  private var animating = false
  private var appActive = ChatComposerProgressView.isApplicationActive

  private static var isApplicationActive: Bool {
    #if LODY_SHARE_EXTENSION
    return true
    #else
    return UIApplication.shared.applicationState == .active
    #endif
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    accessibilityIdentifier = "session-action-progress"
    isUserInteractionEnabled = false
    arc.fillColor = UIColor.clear.cgColor
    arc.strokeColor = UIColor.white.cgColor
    arc.lineCap = .round
    arc.lineWidth = 2.25
    layer.addSublayer(arc)
    let center = NotificationCenter.default
    center.addObserver(
      self,
      selector: #selector(refreshAnimation),
      name: UIAccessibility.reduceMotionStatusDidChangeNotification,
      object: nil
    )
    #if LODY_SHARE_EXTENSION
    let resignName = Notification.Name.NSExtensionHostWillResignActive
    let activeName = Notification.Name.NSExtensionHostDidBecomeActive
    #else
    let resignName = UIApplication.willResignActiveNotification
    let activeName = UIApplication.didBecomeActiveNotification
    #endif
    center.addObserver(self, selector: #selector(appWillResignActive), name: resignName, object: nil)
    center.addObserver(self, selector: #selector(appDidBecomeActive), name: activeName, object: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    appActive = Self.isApplicationActive
    refreshAnimation()
  }

  @objc private func appWillResignActive() {
    appActive = false
    refreshAnimation()
  }

  @objc private func appDidBecomeActive() {
    appActive = Self.isApplicationActive
    refreshAnimation()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    arc.frame = bounds
    let inset = arc.lineWidth / 2
    arc.path = UIBezierPath(
      arcCenter: CGPoint(x: bounds.midX, y: bounds.midY),
      radius: max(0, min(bounds.width, bounds.height) / 2 - inset),
      startAngle: -.pi / 2,
      endAngle: .pi,
      clockwise: true
    ).cgPath
  }

  func startAnimating() {
    animating = true
    isHidden = false
    refreshAnimation()
  }

  func stopAnimating() {
    animating = false
    isHidden = true
    refreshAnimation()
  }

  @objc private func refreshAnimation() {
    let shouldAnimate = animating && !isHidden && window != nil && appActive && !UIAccessibility.isReduceMotionEnabled
    guard shouldAnimate else {
      layer.removeAnimation(forKey: Self.rotationKey)
      return
    }
    guard layer.animation(forKey: Self.rotationKey) == nil else { return }
    let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
    rotation.fromValue = 0
    rotation.toValue = CGFloat.pi * 2
    rotation.duration = 0.8
    rotation.repeatCount = .infinity
    rotation.timingFunction = CAMediaTimingFunction(name: .linear)
    rotation.preferredFrameRateRange = Self.spinnerFrameRate
    layer.add(rotation, forKey: Self.rotationKey)
  }
}

private enum ChatComposerActionMode {
  case send
  case save
  case loading
  case stop
  case dictate

  var color: UIColor {
    switch self {
    case .send, .save: LodyAccent.color
    case .loading: .systemGray
    case .stop: LodyAccent.color
    case .dictate: .clear
    }
  }

  var symbolTint: UIColor {
    switch self {
    case .send, .save, .stop: LodyAccent.foregroundColor
    case .dictate: .label
    case .loading: .white
    }
  }

  var symbolName: String {
    switch self {
    case .send, .loading: "arrow.up"
    case .save: "checkmark"
    case .stop: "stop.fill"
    case .dictate: "mic"
    }
  }

  var symbolConfiguration: UIImage.SymbolConfiguration {
    if self == .dictate { return UIImage.SymbolConfiguration(pointSize: 17, weight: .regular) }
    return UIImage.SymbolConfiguration(pointSize: 14, weight: .bold, scale: .medium)
  }
}

private final class ChatComposerActionVisual: UIView {
  private let content = UIView()
  private let symbol = UIImageView()
  private let progress = ChatComposerProgressView()
  private var mode: ChatComposerActionMode?

  override init(frame: CGRect) {
    super.init(frame: frame)
    accessibilityIdentifier = "session-action-visual"
    isUserInteractionEnabled = false
    layer.cornerCurve = .continuous
    content.accessibilityIdentifier = "session-action-content"
    content.isUserInteractionEnabled = false
    symbol.contentMode = .center
    symbol.tintColor = .white
    addSubview(content)
    content.addSubview(symbol)
    content.addSubview(progress)
    content.translatesAutoresizingMaskIntoConstraints = false
    symbol.translatesAutoresizingMaskIntoConstraints = false
    progress.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      content.topAnchor.constraint(equalTo: topAnchor),
      content.bottomAnchor.constraint(equalTo: bottomAnchor),
      content.leadingAnchor.constraint(equalTo: leadingAnchor),
      content.trailingAnchor.constraint(equalTo: trailingAnchor),
      symbol.topAnchor.constraint(equalTo: content.topAnchor),
      symbol.bottomAnchor.constraint(equalTo: content.bottomAnchor),
      symbol.leadingAnchor.constraint(equalTo: content.leadingAnchor),
      symbol.trailingAnchor.constraint(equalTo: content.trailingAnchor),
      progress.centerXAnchor.constraint(equalTo: content.centerXAnchor),
      progress.centerYAnchor.constraint(equalTo: content.centerYAnchor),
      progress.widthAnchor.constraint(equalToConstant: 15),
      progress.heightAnchor.constraint(equalToConstant: 15),
    ])
    render(.send)
    NotificationCenter.default.addObserver(self, selector: #selector(refreshAccent), name: .lodyAppearanceDidChange, object: nil)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    layer.cornerRadius = bounds.width / 2
  }

  @objc private func refreshAccent() {
    backgroundColor = mode?.color
    symbol.tintColor = mode?.symbolTint
  }

  func render(_ nextMode: ChatComposerActionMode) {
    guard mode != nextMode else { return }
    let shouldAnimate = mode != nil && window != nil
    mode = nextMode
    symbol.tintColor = nextMode.symbolTint
    guard shouldAnimate else {
      backgroundColor = nextMode.color
      applyContent(nextMode)
      return
    }

    let duration = UIAccessibility.isReduceMotionEnabled ? 0.18 : 0.2
    UIView.transition(
      with: content,
      duration: duration,
      options: [.transitionCrossDissolve, .beginFromCurrentState, .allowAnimatedContent]
    ) {
      self.applyContent(nextMode)
    }
    UIView.animate(
      withDuration: duration,
      delay: 0,
      options: [.beginFromCurrentState, .curveEaseInOut]
    ) {
      self.backgroundColor = nextMode.color
    }
    guard !UIAccessibility.isReduceMotionEnabled else { return }
    UIView.animateKeyframes(
      withDuration: duration,
      delay: 0,
      options: [.beginFromCurrentState, .calculationModeCubic]
    ) {
      UIView.addKeyframe(withRelativeStartTime: 0, relativeDuration: 0.45) {
        self.content.transform = CGAffineTransform(scaleX: 0.72, y: 0.72)
      }
      UIView.addKeyframe(withRelativeStartTime: 0.45, relativeDuration: 0.55) {
        self.content.transform = .identity
      }
    }
  }

  private func applyContent(_ mode: ChatComposerActionMode) {
    symbol.image = UIImage(systemName: mode.symbolName, withConfiguration: mode.symbolConfiguration)
    symbol.isHidden = mode == .loading
    if mode == .loading { progress.startAnimating() } else { progress.stopAnimating() }
  }
}

final class ChatComposerView: UIView, UITextViewDelegate {
  private let composer = UIVisualEffectView(effect: nil)
  private let inputSurface = UIVisualEffectView(effect: nil)
  private let editorView = ChatComposerInput.makeEditorView()
  lazy var input = editorView.textView as! ChatComposerInput
  private let hint = UILabel()
  private let notice = UIButton(type: .system)
  private let send = UIButton(type: .system)
  private let sendVisual = ChatComposerActionVisual()
  private lazy var dictator = ComposerDictator(input: input) { [weak self] in
    self?.updateComposer()
    self?.scheduleDraftSave()
  }
  var dictation: ComposerDictating? {
    get { dictator.engine }
    set {
      dictator.cancel()
      dictator.engine = newValue
      updateComposer()
    }
  }
  private var offersDictation = false
  private let sendFeedback = UIImpactFeedbackGenerator(style: .medium)
  #if !LODY_SHARE_EXTENSION
  private let attachmentOverlay = AnchoredOverlayController()
  /// A plain crossfade on the panel's spring: `.blurredCrossfade` lays a tinted system blur over
  /// both pages mid-exchange, which reads as a flash when the panel barely changes size.
  private lazy var attachmentPages = OverlayPages(controller: attachmentOverlay, transitionStyle: .crossfade)
  private weak var attachmentMenuView: ChatAttachmentMenuView?
  private weak var mcpSelectionView: ChatMcpSelectionView?
  /// The `+` overlay's retained @ category pages, kept current with the mention catalog.
  private let mentionOverlayLists = NSHashTable<ChatMentionOverlayList>.weakObjects()
  /// The prompt's selection when an @ category page's search took the keyboard from it; a
  /// reference chosen from the results goes in there.
  private var overlaySearchCaret: NSRange?
  /// Whether the prompt was focused when search first took the keyboard; set while the composer
  /// holds its shape and place for the overlay (until it closes or a reference goes in).
  private var overlayHeldFocus: Bool?
  #endif
  /// Per-turn MCP selection exposed in the `+` menu when the workspace has servers.
  var mcpState: ChatComposerMcpState? {
    didSet {
      guard mcpState != oldValue else { return }
      #if !LODY_SHARE_EXTENSION
      attachmentMenuView?.updateMcp(mcpState)
      if let mcpState, mcpState.hasServers {
        mcpSelectionView?.update(mcpState)
      } else if attachmentPages.pageID == "mcp" {
        attachmentPages.back()
      }
      #endif
    }
  }
  var onMcpSelectionChange: (([String]) -> Void)?
  private enum AttachmentPage { case photos, camera }
  private let attach = UIButton(type: .system)
  private var attachLeading: NSLayoutConstraint!
  private let sheetContent = UILayoutGuide()
  private var sheetContentBottom: NSLayoutConstraint!
  private let accessoryBar = UIView()
  private let modelButton = UIButton(type: .system)
  /// The collapsed one-line composer's run-config affordance: the agent mark beside
  /// Send. Tapping it opens the composer and then its model panel.
  private let collapsedMark = UIButton(type: .system)
  private let switchWarning = UIButton(type: .system)
  private var warningWidth: NSLayoutConstraint!
  var onSwitchWarning: (() -> Void)?

  func showSwitchWarning(_ visible: Bool) {
    guard switchWarning.isHidden == visible else { return }
    switchWarning.isHidden = !visible
    warningWidth.constant = visible ? 44 : 0
    updateComposer()
  }

  private let usageButton = UIButton(type: .system)
  private var usageWidth: NSLayoutConstraint!
#if !LODY_SHARE_EXTENSION
  private weak var usagePanel: ChatUsagePanel?
  var usageNow: () -> Date = Date.init
#endif
  private var movingAgentMark: UIImageView?
  private weak var optionsPopover: ChatComposerModelPanel?
  private let attachmentBar = ChatAttachmentBar()
  private let attachmentStack = ChatComposerAttachmentStack()
  private var attachments: [ChatAttachment] = []
  /// Quote cards (web message quotes), in insertion order after the attachments.
  private var quotes: [ChatMessageQuote] = []
  /// Whether the conversation's computer delivers quotes (`protocolCapabilities.messageQuotes`).
  /// Unset means no: a card is never created or sent, so a quote is never sent as plain text.
  var quotesSupported: (() -> Bool)?
  private let filePicker = ChatAttachmentPicker()
  private let libraryPicker = ChatPhotoLibraryPicker()
  private var inputHeight: NSLayoutConstraint!
  private var accessoryHeight: NSLayoutConstraint!
  private var hintLeading: NSLayoutConstraint!
  private var hintTop: NSLayoutConstraint!
  private let suggestionOverlay = PromptSuggestionOverlayView()
  private let suggestionApplyButton = PromptSuggestionApplyButton(type: .system)
  private let suggestionLabel = UILabel()
  private var suggestionLeading: NSLayoutConstraint!
  private var suggestionTrailing: NSLayoutConstraint!
  private var suggestionTop: NSLayoutConstraint!
  private var suggestionApplyCenterY: NSLayoutConstraint!
  private var currentVisiblePromptSuggestion: String?
  private var hadMarkedTextForSuggestion = false
  private var noticeHeight: NSLayoutConstraint!
  private var attachmentHeight: NSLayoutConstraint!
  private var attachmentTop: NSLayoutConstraint!
  /// Docked between the prompt and the keyboard (Notion-style); the prompt rises above it.
  private let mentionPanel = ChatMentionPanel(frame: .zero)
  private var separateMentionItems: [ChatMentionItem]?
  private var usesSeparateMentionItems = false
  private var activeMentionItems: [ChatMentionItem]? { usesSeparateMentionItems ? separateMentionItems : state.mentionItems }
  func setMentionItems(_ json: String) {
    usesSeparateMentionItems = true
    separateMentionItems = try? JSONDecoder().decode([ChatMentionItem].self, from: Data(json.utf8))
    needsMentionHydration = true
    updateComposer()
  }
  private var needsMentionHydration = true
  private let mentionButton = UIButton(type: .system)
  private let permissionButton = UIButton(type: .system)
  /// Web's mobile composer order after +: @, the run-config chip (assistant mark, model ·
  /// effort, fast), the permission shield. A stack, so hidden controls close their gap.
  private let controls = UIStackView()
  private var mentionHeight: NSLayoutConstraint!
  private let queueView = ChatQueueView()
  private var queueHeight: NSLayoutConstraint!
  private var queueGap: NSLayoutConstraint!
  private let queueEditBanner = ChatQueueEditBannerView()
  private var queueEditBannerHeight: NSLayoutConstraint!
  private var queueEdit: ChatComposerQueueEdit?
  private var queueEditSaving = false
  private var queueEditStash: (text: String, attachments: [ChatAttachment], state: String?, quotes: [ChatMessageQuote])?
  var editingQueueCid: String? { queueEdit?.cid }
  var isEditingQueuedMessage: Bool { queueEdit != nil }
  private let actionBar = ChatActionBarView(frame: .zero)
  var primaryActionAnchor: (view: UIView, rect: CGRect) {
    (actionBar, actionBar.primaryFrame.isEmpty ? CGRect(x: actionBar.bounds.maxX - ChatActionBarView.rowHeight, y: 0, width: ChatActionBarView.rowHeight, height: ChatActionBarView.rowHeight) : actionBar.primaryFrame)
  }
  private var actionBarHeight: NSLayoutConstraint!
  private var queuedDrafts: [ChatQueuedDraft] = []
  private var suppressedQueueHandoffIDs = Set<String>()
  var retiringQueueHeight: CGFloat { queuedDrafts.isEmpty ? queueView.panelHeight + queueGap.constant : 0 }
  private var state = ChatComposerState()
  private var composerOptions = ChatComposerOptions()
  private var composerExpanded = false
  var allowsFullScreen = false { didSet { updateComposer() } }
  /// Container whose bounds bound full-screen expansion, grabber drag, and dimming.
  /// Nil defaults to `superview` (when the composer sits directly inside the page view).
  weak var fullScreenContainer: UIView?
  /// Host chrome below the safe area (a page-owned header) that full screen must stay under.
  var fullScreenTopInset: CGFloat = 0 { didSet { if fullScreen { updateComposer() } } }
  /// Vertical room reserved above the composer while auto-growing inline (such as the new-chat
  /// context rows). When set, typing grows the input until the reserved content reaches the header
  /// instead of stopping at `maximumCollapsedHeight`; dragging the grabber still covers that room.
  var inlineTopReservedHeight: CGFloat? {
    didSet {
      guard oldValue != inlineTopReservedHeight else { return }
      updateComposer()
    }
  }
  /// Inline height (before full-screen drag/expansion) so hosts can anchor content above the
  /// composer at its inline top while full-screen expansion glides over it.
  private(set) var inlineTotalHeight: CGFloat = 64
  var isFullScreenActive: Bool { fullScreen || dragProgress != nil }
  var onBeginEditing: (() -> Void)?
  /// The host pins (true) or releases (false) the composer's position; see `LodyChatView.holdComposer`.
  var onHoldPosition: ((Bool) -> Void)?
  private var fullScreen = false
  private var fittedRoom: CGFloat?
  private var fittingRoom = false
  private let grabber = ChatComposerGrabber(frame: .zero)
  private var grabberHeight: NSLayoutConstraint!
  private var dragProgress: CGFloat?
  private var dragStart: CGFloat = 0
  private var dragDistance: CGFloat = 1
  private let fullScreenDim = UIView()
  private var pendingDraft: (text: String, attachments: [ChatAttachment], state: String?, quotes: [ChatMessageQuote])?
  private var sentStates: [String: String] = [:]
  var sendHandoff = true
  /// A pushed creation host keeps its keyboard edge until the destination replaces it.
  var dismissesKeyboardOnSend = true
  var autoFocus = false
  private var lastRestoreToken = 0
  private var hasInitialDraft = false
  private var hasInitialAttachments = false
  private var lastClearToken = 0
  var onSend: (([String: Any]) -> Void)?
  var prepareSend: (([String: Any]) -> Bool)?
  var relaying = false
  var previewBeforeSubmit: (() -> Bool)?
  var onStop: (() -> Void)?
  var onSteer: ((String) -> Void)?
  var onQueueAction: ((ChatQueueAction) -> Void)?
  var onQueueEditSave: (([String: Any]) -> Void)?
  var onQueueEditCancel: ((String) -> Void)?
  var guidesSubmission: Bool {
    state.queuedMessageBehavior == "guide" && state.canSteer == true
  }
  var queuesSubmission: Bool {
    !guidesSubmission && (state.running == true || !queuedDrafts.isEmpty)
  }
  var onPreview: ((String) -> Void)?
  var onMentionBrowse: (([String: String]) -> Void)?
  #if !LODY_SHARE_EXTENSION
  weak var mentionStore: MentionCatalogStore?
  #endif
  private var mentionResultID = ""
  private var mentionNeedsFocus = false
  var onComposerOptionChange: (([String: Any]) -> Void)?
  var onDraftChange: ((String) -> Void)?
  var onHeightChange: ((CGFloat) -> Void)?
  private var lastReportedHeight: CGFloat?
  private struct AgentMarkKey: Hashable {
    let asset: String
    let sideTenths: Int
    let style: UIUserInterfaceStyle
    let contrast: UIAccessibilityContrast
  }
  /// Render-key memos for composer buttons. Invariant: every input that affects button content,
  /// truncation/role-face width, or accessibility labels MUST be part of the corresponding key.
  private struct ComposerMemoState {
    struct CollapsedMarkKey: Equatable {
      let asset: String
      let style: UIUserInterfaceStyle
      let contrast: UIAccessibilityContrast
      let enabled: Bool
      let label: String?
    }
    struct OptionsKey: Equatable {
      let options: ChatComposerOptions
      let cardStyle: Bool
      let enabled: Bool
      let hasRunConfig: Bool
      let style: UIUserInterfaceStyle
      let contrast: UIAccessibilityContrast
      let contentSize: UIContentSizeCategory
      let inputWidth: Int
      let usageWidth: Int
      let warningWidth: Int
    }
#if !LODY_SHARE_EXTENSION
    struct UsageKey: Equatable {
      let usage: ChatSessionUsage?
      let style: UIUserInterfaceStyle
      let contrast: UIAccessibilityContrast
    }
    var usage = RenderMemo<UsageKey>()
#endif
    var collapsedMark = RenderMemo<CollapsedMarkKey>()
    var options = RenderMemo<OptionsKey>()
  }
  private var memo = ComposerMemoState()
  var displayError: String? { didSet { updateComposer() } }
  private var measuredWidth: CGFloat = 0
  /// Web's mobile composer card instead of the glass pill / keyboard sheet: always shows its
  /// controls row (+, the run-config chip, Send) and has no @ button. Set by the new-session page
  /// and the conversation.
  /// Card style: the run-config chip opens the host's sheet instead of the model popover.
  var onRunConfig: (() -> Void)?
  private var cardFocused = false
  var cardStyle = false {
    didSet {
      guard cardStyle != oldValue else { return }
      (surfaceLayout as? ChatComposerLiquidGlassSurfaceLayout)?.setCard(cardStyle)
      applyLaneInset()
      updateComposer()
    }
  }
  /// The conversation's card rests as one line — +, the prompt, the agent mark ⌄ and Send — and
  /// opens into the card (prompt over +, the run-config chip and Send) while editing.
  var restsCollapsed = false {
    didSet { if restsCollapsed != oldValue { updateComposer() } }
  }
  /// The card is open: always on the new-chat page; in a conversation while editing, and at
  /// rest while a typed draft remains, so the prompt keeps showing its lines.
  private var cardOpen: Bool { cardStyle && (!restsCollapsed || promptFocused || hasDraftText || queueEdit != nil) }
  /// While the `+` overlay's search has taken the keyboard, the composer keeps the shape it had
  /// (focused or not) rather than following focus, so nothing behind the overlay changes.
  private var promptFocused: Bool {
    #if !LODY_SHARE_EXTENSION
    if let held = overlayHeldFocus { return held }
    #endif
    return input.isFirstResponder
  }
  private var hasDraftText: Bool { !input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  /// The action bar and queue line up with the resting surface's edges.
  private var laneInset: CGFloat { ChatComposerLiquidGlassSurfaceLayout.restInset(card: cardStyle) }
  private lazy var laneConstraints: [NSLayoutConstraint] = [
    queueView.leadingAnchor.constraint(equalTo: composer.leadingAnchor),
    queueView.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
    actionBar.leadingAnchor.constraint(equalTo: composer.leadingAnchor),
    actionBar.trailingAnchor.constraint(equalTo: composer.trailingAnchor),
  ]
  private func applyLaneInset() {
    for constraint in laneConstraints { constraint.constant = constraint.firstAttribute == .leading ? laneInset : -laneInset }
  }
  private lazy var surfaceLayout: any ChatComposerSurfaceLayout = ChatComposerLiquidGlassSurfaceLayout(
    container: composer,
    inputSurface: inputSurface
  )

  func setInputIdentifier(_ id: String) { input.accessibilityIdentifier = id }

  func adoptConfiguration(from other: ChatComposerView) {
    state = other.state
    composerOptions = other.composerOptions
    separateMentionItems = other.separateMentionItems
    usesSeparateMentionItems = other.usesSeparateMentionItems
    queuedDrafts = other.queuedDrafts
    lastRestoreToken = other.lastRestoreToken
    lastClearToken = other.lastClearToken
    hasInitialDraft = true
    hasInitialAttachments = true
    updateComposerOptions()
    updateComposer()
  }

  var relayInputState: [String: Any] {
    ["focused": input.isFirstResponder, "selection": [input.selectedRange.location, input.selectedRange.length],
     "appearance": traitCollection.userInterfaceStyle.rawValue]
  }

  func attachScrollEdge(to scrollView: UIScrollView?) {
    if let scrollView { LodyScrollEdges.floatingControls(scrollView) }
    LodyScrollEdges.shape(self, around: scrollView, edge: .bottom)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    if abs(input.bounds.width - measuredWidth) > 0.5 {
      measuredWidth = input.bounds.width
      updateComposer()
    }
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    // The agent mark in the model chip is drawn in resolved ink.
    if traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection), composerOptions.agentAsset != nil {
      updateComposerOptions()
    }
    guard previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory else { return }
    input.font = .dynamic(of: 17, compatibleWith: traitCollection)
    hint.font = input.font
    suggestionLabel.font = input.font
    applyPromptSuggestionButtonStyle(compatibleWith: traitCollection)
    notice.titleLabel?.font = .dynamic(of: 13, compatibleWith: traitCollection)
    updateComposer()
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    composer.backgroundColor = .clear
    input.backgroundColor = .clear
    input.font = .dynamic(of: 17)
    input.textColor = .label
    input.textContainerInset = UIEdgeInsets(top: 13, left: 16, bottom: 13, right: 46)
    input.delegate = self
    input.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: [UTType.item.identifier])
    input.onPasteItems = { [weak self] providers in
      guard let self, self.state.editable else { return false }
      return ChatAttachment.paste(providers) { [weak self] in self?.addAttachments($0) }
    }
    input.onPasteLongText = { [weak self] paste in
      self?.pasteLongText(paste) ?? false
    }
    input.onHardwareReturn = { [weak self] in self?.submitFromKeyboard() }
    input.accessibilityIdentifier = "session-input"
    input.accessibilityLabel = String(localized: "native.chat.composer.input", bundle: .lody)
    hint.text = state.placeholder
    hint.font = input.font
    hint.textColor = .placeholderText
    hint.isUserInteractionEnabled = false
    hint.isAccessibilityElement = false
    hint.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    suggestionOverlay.isHidden = true
    suggestionOverlay.accessibilityIdentifier = "composer-prompt-suggestion"
    suggestionOverlay.applyButton = suggestionApplyButton
    applyPromptSuggestionButtonStyle()
    suggestionApplyButton.accessibilityLabel = String(localized: "native.chat.composer.promptSuggestion.applyAria", bundle: .lody)
    suggestionApplyButton.accessibilityIdentifier = "composer-prompt-suggestion-apply"
    suggestionApplyButton.setContentHuggingPriority(.required, for: .horizontal)
    suggestionApplyButton.setContentCompressionResistancePriority(.required, for: .horizontal)
    suggestionApplyButton.addTarget(self, action: #selector(applyPromptSuggestion), for: .touchUpInside)
    suggestionLabel.font = input.font
    suggestionLabel.textColor = .secondaryLabel
    suggestionLabel.lineBreakMode = .byTruncatingTail
    suggestionLabel.numberOfLines = 1
    suggestionLabel.isUserInteractionEnabled = false
    suggestionLabel.accessibilityIdentifier = "composer-prompt-suggestion-text"
    suggestionOverlay.addSubview(suggestionApplyButton)
    suggestionOverlay.addSubview(suggestionLabel)
    suggestionApplyButton.translatesAutoresizingMaskIntoConstraints = false
    suggestionLabel.translatesAutoresizingMaskIntoConstraints = false
    suggestionApplyCenterY = suggestionApplyButton.centerYAnchor.constraint(equalTo: suggestionOverlay.topAnchor, constant: 11)
    NSLayoutConstraint.activate([
      suggestionApplyButton.leadingAnchor.constraint(equalTo: suggestionOverlay.leadingAnchor),
      suggestionApplyCenterY,
      suggestionLabel.leadingAnchor.constraint(equalTo: suggestionApplyButton.trailingAnchor, constant: 8),
      suggestionLabel.topAnchor.constraint(equalTo: suggestionOverlay.topAnchor),
      suggestionLabel.trailingAnchor.constraint(lessThanOrEqualTo: suggestionOverlay.trailingAnchor),
      suggestionLabel.bottomAnchor.constraint(equalTo: suggestionOverlay.bottomAnchor),
      suggestionOverlay.bottomAnchor.constraint(greaterThanOrEqualTo: suggestionApplyButton.bottomAnchor),
    ])
    send.tintColor = .lodyAccent
    sendVisual.translatesAutoresizingMaskIntoConstraints = false
    send.addSubview(sendVisual)
    NSLayoutConstraint.activate([
      sendVisual.centerXAnchor.constraint(equalTo: send.centerXAnchor),
      sendVisual.centerYAnchor.constraint(equalTo: send.centerYAnchor),
      sendVisual.widthAnchor.constraint(equalToConstant: 30),
      sendVisual.heightAnchor.constraint(equalToConstant: 30),
    ])
    send.accessibilityLabel = String(localized: "native.chat.composer.send", bundle: .lody)
    send.accessibilityIdentifier = "session-send"
    send.addTarget(self, action: #selector(submit), for: .touchUpInside)
    NotificationCenter.default.addObserver(self, selector: #selector(appDidEnterBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
    attach.setImage(UIImage(systemName: "plus", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)), for: .normal)
    attach.configuration = .plain()
    attach.configuration?.cornerStyle = .capsule
    attach.tintColor = .label
    attach.accessibilityLabel = String(localized: "native.chat.composer.attach", bundle: .lody)
    attach.accessibilityIdentifier = "session-attach"
#if LODY_SHARE_EXTENSION
    attach.showsMenuAsPrimaryAction = true
    attach.menu = UIMenu(children: [
      UIAction(title: String(localized: "native.chat.composer.recentPhotos", bundle: .lody), image: UIImage(systemName: "photo")) { [weak self] _ in self?.presentRecentPhotos() },
      UIAction(title: String(localized: "native.chat.composer.takePhoto", bundle: .lody), image: UIImage(systemName: "camera")) { [weak self] _ in
        self?.presentAttachmentCamera()
      },
      UIAction(title: String(localized: "native.chat.composer.photoLibrary", bundle: .lody), image: UIImage(systemName: "photo.on.rectangle.angled")) { [weak self] _ in
        guard let self, let controller = self.presenter() else { return }
        self.libraryPicker.present(from: controller)
      },
      UIAction(title: String(localized: "native.chat.composer.files", bundle: .lody), image: UIImage(systemName: "folder")) { [weak self] _ in
        guard let self, let controller = self.presenter() else { return }
        self.filePicker.files(from: controller)
      },
    ])
#else
    attachmentOverlay.anchorTransition = .fade
    attachmentOverlay.onDismiss = { [weak self] in self?.releaseOverlayHold() }
    // Quicker with a slight overshoot on iPhone, as the system's context menus.
    if ChatAttachmentMenu.isPhone { attachmentOverlay.spring = .snappy }
    attach.addTarget(self, action: #selector(presentAttachments), for: .touchUpInside)
#endif
    modelButton.accessibilityIdentifier = "session-model"
    modelButton.addTarget(self, action: #selector(presentComposerOptions), for: .touchUpInside)
    collapsedMark.accessibilityIdentifier = "session-model-collapsed"
    collapsedMark.addTarget(self, action: #selector(openFromCollapsedMark), for: .touchUpInside)
    collapsedMark.setContentHuggingPriority(.required, for: .horizontal)
    collapsedMark.setContentCompressionResistancePriority(.required, for: .horizontal)
    modelButton.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    filePicker.onPick = { [weak self] picked in self?.addAttachments(picked) }
    libraryPicker.onPick = { [weak self] picked in self?.addAttachments(picked) }
    attachmentBar.onPreview = { [weak self] id in
      if let quote = self?.quotes.first(where: { ChatAttachmentBar.quoteID($0) == id }) {
        self?.presentQuoteSheet(quote, editing: true)
        return
      }
      guard let self, let index = self.attachments.firstIndex(where: { $0.id == id }), let controller = self.presenter() else { return }
      controller.present(ChatAttachmentPreview(self.attachments, index: index), animated: true)
    }
    attachmentBar.onRemove = { [weak self] id in
      guard let self else { return }
      self.attachments.removeAll { $0.id == id }
      let removedQuote = self.quotes.contains { ChatAttachmentBar.quoteID($0) == id }
      self.quotes.removeAll { ChatAttachmentBar.quoteID($0) == id }
      self.attachmentBar.render(self.attachments, quotes: self.quotes, animatedRemoval: true)
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
      self.updateComposer()
      if removedQuote { self.saveDraft() }
    }
    notice.titleLabel?.font = .dynamic(of: 13)
    notice.titleLabel?.numberOfLines = 0
    notice.addTarget(self, action: #selector(restoreFailedDraft), for: .touchUpInside)
    mentionButton.setImage(UIImage(systemName: "at", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)), for: .normal)
    mentionButton.tintColor = .label
    mentionButton.accessibilityLabel = String(localized: "native.chat.mention.open", bundle: .lody)
    mentionButton.accessibilityIdentifier = "session-mention"
    mentionButton.addTarget(self, action: #selector(openMentions), for: .touchUpInside)
    permissionButton.setImage(UIImage(systemName: "shield.lefthalf.filled", withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .regular)), for: .normal)
    permissionButton.tintColor = .label
    permissionButton.accessibilityLabel = String(localized: "model.tab.permission", bundle: .lody)
    permissionButton.accessibilityIdentifier = "session-permission"
    permissionButton.showsMenuAsPrimaryAction = true
    grabber.onToggle = { [weak self] in self?.toggleFullScreen() }
    grabber.onPan = { [weak self] in self?.dragGrabber($0) }
    fullScreenDim.backgroundColor = UIColor.black.withAlphaComponent(0.22)
    fullScreenDim.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    fullScreenDim.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(toggleFullScreen)))
    mentionPanel.onChange = { [weak self] in self?.updateComposer() }
    attachmentBar.onHeightChange = { [weak self] in self?.updateComposer() }
    queueView.onHeightChange = { [weak self] in self?.updateComposer() }
    mentionPanel.onBrowse = { [weak self] in self?.onMentionBrowse?($0) }
    #if !LODY_SHARE_EXTENSION
    mentionPanel.onOpen = { [weak self] in self?.mentionStore?.ensureFileCatalogLoaded() }
    // Choosing a prompt shortcut writes its body (web); the Share Extension has no runtime.
    mentionPanel.loadShortcut = { id in try await PromptShortcutsController.body(id: id) }
    #endif
    addSubview(composer)
    composer.contentView.addSubview(queueView)
    queueView.onSteer = { [weak self] in self?.onSteer?($0) }
    queueView.onAction = { [weak self] in self?.onQueueAction?($0) }
    queueEditBanner.isHidden = true
    queueEditBanner.deleteButton.addAction(UIAction { [weak self] _ in
      guard let self, let edit = self.queueEdit, self.canDeleteQueueEdit else { return }
      self.onQueueAction?(.deleteEdit(edit.original))
    }, for: .touchUpInside)
    queueEditBanner.onCancel = { [weak self] in self?.cancelQueueEditFromUI() }
    queueEditBanner.onRemoveKept = { [weak self] in self?.removeKeptAttachment($0) }
    // Its own glass panel: it must not also contribute to the composer's merged glass.
    addSubview(actionBar)
    actionBar.onAction = { [weak self] in self?.onPreview?("bar:" + $0) }
    composer.contentView.addSubview(notice)
    composer.contentView.addSubview(inputSurface)
    inputSurface.contentView.addLayoutGuide(sheetContent)
    sheetContentBottom = sheetContent.bottomAnchor.constraint(equalTo: inputSurface.contentView.bottomAnchor)
    NSLayoutConstraint.activate([
      sheetContent.topAnchor.constraint(equalTo: inputSurface.contentView.topAnchor),
      sheetContent.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      sheetContent.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor),
      sheetContentBottom,
    ])
    controls.axis = .horizontal
    controls.alignment = .center
    controls.spacing = 0
    for view in [mentionButton, modelButton, permissionButton] { controls.addArrangedSubview(view) }
    // The @ panel is the surface's top: the composer grows upward into it, over the prompt.
    inputSurface.contentView.addSubview(mentionPanel)
    for view in [queueEditBanner, attachmentBar, editorView, hint, suggestionOverlay, accessoryBar, attach, attachmentStack, controls, collapsedMark, switchWarning, usageButton, send, grabber] {
      inputSurface.contentView.addSubview(view)
    }
    for view in [composer, mentionPanel, mentionButton, permissionButton, queueView, queueEditBanner, actionBar, inputSurface, attachmentStack, notice, attachmentBar, editorView, hint, suggestionOverlay, accessoryBar, send, attach, modelButton, controls, collapsedMark, switchWarning, usageButton, grabber] {
      view.translatesAutoresizingMaskIntoConstraints = false
    }
    switchWarning.setImage(UIImage(systemName: "exclamationmark.triangle.fill"), for: .normal)
    switchWarning.tintColor = .systemYellow
    switchWarning.accessibilityLabel = String(localized: "session.switch.warning", bundle: .lody)
    switchWarning.accessibilityIdentifier = "session-switch-warning"
    switchWarning.addAction(UIAction { [weak self] _ in self?.onSwitchWarning?() }, for: .touchUpInside)
    switchWarning.isHidden = true
    warningWidth = switchWarning.widthAnchor.constraint(equalToConstant: 0)
    warningWidth.isActive = true
    usageWidth = usageButton.widthAnchor.constraint(equalToConstant: 0)
    usageWidth.isActive = true
    usageButton.isHidden = true
    usageButton.accessibilityIdentifier = "session-usage"
#if !LODY_SHARE_EXTENSION
    usageButton.addTarget(self, action: #selector(presentUsage), for: .touchUpInside)
#endif
    inputHeight = editorView.heightAnchor.constraint(equalToConstant: 48)
    accessoryHeight = accessoryBar.heightAnchor.constraint(equalToConstant: 0)
    hintLeading = hint.leadingAnchor.constraint(equalTo: editorView.leadingAnchor, constant: 21)
    hintTop = hint.topAnchor.constraint(equalTo: editorView.topAnchor, constant: 13)
    suggestionLeading = suggestionOverlay.leadingAnchor.constraint(equalTo: editorView.leadingAnchor, constant: 21)
    suggestionTrailing = suggestionOverlay.trailingAnchor.constraint(equalTo: editorView.trailingAnchor, constant: -16)
    suggestionTop = suggestionOverlay.topAnchor.constraint(equalTo: editorView.topAnchor, constant: 13)
    noticeHeight = notice.heightAnchor.constraint(equalToConstant: 0)
    queueEditBannerHeight = queueEditBanner.heightAnchor.constraint(equalToConstant: 0)
    attachmentHeight = attachmentBar.heightAnchor.constraint(equalToConstant: 0)
    grabberHeight = grabber.heightAnchor.constraint(equalToConstant: 0)
    attachmentTop = attachmentBar.topAnchor.constraint(equalTo: queueEditBanner.bottomAnchor)
    queueHeight = queueView.heightAnchor.constraint(equalToConstant: 0)
    queueGap = queueView.topAnchor.constraint(equalTo: actionBar.bottomAnchor)
    actionBarHeight = actionBar.heightAnchor.constraint(equalToConstant: 0)
    mentionHeight = mentionPanel.heightAnchor.constraint(equalToConstant: 0)
    surfaceLayout.activate()
    applyLaneInset()
    NSLayoutConstraint.activate(laneConstraints)
    NSLayoutConstraint.activate([
      composer.topAnchor.constraint(equalTo: topAnchor),
      composer.leadingAnchor.constraint(equalTo: leadingAnchor),
      composer.trailingAnchor.constraint(equalTo: trailingAnchor),
      composer.bottomAnchor.constraint(equalTo: bottomAnchor),
      mentionPanel.topAnchor.constraint(equalTo: inputSurface.contentView.topAnchor),
      mentionPanel.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      mentionPanel.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor), mentionHeight,
      grabber.topAnchor.constraint(equalTo: mentionPanel.bottomAnchor),
      grabber.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      grabber.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor), grabberHeight,
      queueEditBanner.topAnchor.constraint(equalTo: grabber.bottomAnchor),
      queueEditBanner.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      queueEditBanner.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor), queueEditBannerHeight,
      queueHeight, queueGap,
      actionBar.topAnchor.constraint(equalTo: notice.bottomAnchor), actionBarHeight,
      notice.topAnchor.constraint(equalTo: composer.topAnchor), notice.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 20),
      notice.trailingAnchor.constraint(equalTo: composer.trailingAnchor, constant: -20), noticeHeight,
      attachmentTop,
      attachmentBar.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor, constant: 16),
      attachmentBar.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor, constant: -16), attachmentHeight,
      inputSurface.topAnchor.constraint(equalTo: queueView.bottomAnchor, constant: 8),
      attach.bottomAnchor.constraint(equalTo: sheetContent.bottomAnchor, constant: -2),
      attach.widthAnchor.constraint(equalToConstant: 44), attach.heightAnchor.constraint(equalToConstant: 44),
      attachmentStack.leadingAnchor.constraint(equalTo: attach.trailingAnchor),
      attachmentStack.centerYAnchor.constraint(equalTo: attach.centerYAnchor),
      editorView.topAnchor.constraint(equalTo: attachmentBar.bottomAnchor),
      editorView.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      editorView.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor), inputHeight,
      accessoryBar.topAnchor.constraint(equalTo: editorView.bottomAnchor),
      accessoryBar.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor),
      accessoryBar.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor),
      accessoryBar.bottomAnchor.constraint(equalTo: sheetContent.bottomAnchor), accessoryHeight,
      hintLeading, hintTop,
      hint.trailingAnchor.constraint(lessThanOrEqualTo: collapsedMark.leadingAnchor),
      suggestionLeading, suggestionTrailing, suggestionTop,
      send.trailingAnchor.constraint(equalTo: inputSurface.contentView.trailingAnchor, constant: -2),
      send.bottomAnchor.constraint(equalTo: sheetContent.bottomAnchor, constant: -2),
      send.widthAnchor.constraint(equalToConstant: 44), send.heightAnchor.constraint(equalToConstant: 44),
      controls.leadingAnchor.constraint(equalTo: attach.trailingAnchor),
      controls.centerYAnchor.constraint(equalTo: send.centerYAnchor),
      controls.trailingAnchor.constraint(lessThanOrEqualTo: switchWarning.leadingAnchor, constant: -2),
      mentionButton.widthAnchor.constraint(equalToConstant: 44), mentionButton.heightAnchor.constraint(equalToConstant: 44),
      permissionButton.widthAnchor.constraint(equalToConstant: 44), permissionButton.heightAnchor.constraint(equalToConstant: 44),
      modelButton.heightAnchor.constraint(equalToConstant: 44),
      collapsedMark.trailingAnchor.constraint(equalTo: switchWarning.leadingAnchor),
      switchWarning.trailingAnchor.constraint(equalTo: usageButton.leadingAnchor),
      switchWarning.centerYAnchor.constraint(equalTo: send.centerYAnchor),
      switchWarning.heightAnchor.constraint(equalToConstant: 44),
      usageButton.trailingAnchor.constraint(equalTo: send.leadingAnchor),
      usageButton.centerYAnchor.constraint(equalTo: send.centerYAnchor),
      usageButton.heightAnchor.constraint(equalToConstant: 44),
      collapsedMark.centerYAnchor.constraint(equalTo: send.centerYAnchor),
      collapsedMark.heightAnchor.constraint(equalToConstant: 44),
    ])
    attachLeading = attach.leadingAnchor.constraint(equalTo: inputSurface.contentView.leadingAnchor, constant: 2)
    attachLeading.isActive = true
    updateComposer()
  }

  func setInitialDraft(_ text: String) {
    guard !hasInitialDraft else { return }
    hasInitialDraft = true
    guard pendingDraft == nil else { return }
    input.text = text
    updateComposer()
  }
  /// The editor's plain text, so a host can tell whether its seeded draft is still unedited.
  var draftText: String { input.text }
  /// Swaps a seeded draft the user has not edited (Today's include-parent switch).
  func replaceSeededDraft(_ text: String) {
    input.text = text
    updateComposer()
  }
  private var lastAppendedDraftID = ""
  func appendDraft(_ json: String) {
    guard let data = json.data(using: .utf8), let value = try? JSONSerialization.jsonObject(with: data) as? [String: String],
          let id = value["id"], !id.isEmpty, id != lastAppendedDraftID,
          let text = value["text"], !text.isEmpty else { return }
    lastAppendedDraftID = id
    // Keep the user's existing text AND attachments. Sending remains explicit.
    input.appendParagraphs(text)
    updateComposer()
    saveDraft()
  }
  /// Whether a dragged reference may be dropped into the prompt.
  var acceptsDroppedReferences: Bool { state.editable && input.isEditable }
  /// Inserts dropped references as chips (web `insertSessionMention`): at `point` (in the input's
  /// coordinates) when the drop lands on the prompt, else at the caret while editing, else after
  /// the prompt. Never raises the keyboard; the draft saves as after any edit.
  @discardableResult
  func insertDroppedReferences(_ references: [ChatComposerSegment], at point: CGPoint?) -> Bool {
    guard acceptsDroppedReferences, !references.isEmpty else { return false }
    let text = input.text as NSString
    var location = text.length
    if let point, input.bounds.contains(point), let position = input.closestPosition(to: point) {
      location = input.offset(from: input.beginningOfDocument, to: position)
    } else if input.isFirstResponder {
      location = NSMaxRange(input.selectedRange)
    }
    location = min(max(0, location), text.length)
    if location > 0, location < text.length {
      let composed = text.rangeOfComposedCharacterSequence(at: location)
      if composed.location < location { location = NSMaxRange(composed) }
      var chipRange = NSRange()
      if location < input.textStorage.length,
         input.textStorage.attribute(.lodyReferenceChip, at: location, effectiveRange: &chipRange) != nil,
         location > chipRange.location, location < NSMaxRange(chipRange) {
        location = (location - chipRange.location) < (NSMaxRange(chipRange) - location)
          ? chipRange.location
          : NSMaxRange(chipRange)
      }
    }
    var segments: [ChatComposerSegment] = []
    if location > 0 {
      let previous = text.character(at: location - 1)
      let isWhitespace = Unicode.Scalar(previous).map(CharacterSet.whitespacesAndNewlines.contains) ?? false
      if !isWhitespace { segments.append(.plain(" ")) }
    }
    for (index, reference) in references.enumerated() {
      if index > 0 { segments.append(.plain(" ")) }
      segments.append(reference)
    }
    let added = segments.reduce(1) { $0 + ($1.text as NSString).length }
    guard text.length + added <= 32000 else { return false }
    // The programmatic update reports `textViewDidChange`, which lays the card out and saves the draft.
    input.insertSegments(segments, replacing: NSRange(location: location, length: 0))
    return true
  }
  func focusDraft() {
    guard state.editable else { return }
    if !input.isFirstResponder { input.becomeFirstResponder() }
    updateComposer()
  }
  func setStoredDraft(_ text: String) {
    guard !text.isEmpty, input.text.isEmpty, quotes.isEmpty else { return }
    showStoredDraft(text)
  }
  /// Puts a draft that could not be read earlier before what was typed meanwhile.
  func prependStoredDraft(_ stored: String) {
    guard pendingDraft == nil, queueEdit == nil else { return }
    let draft = ChatDraftEnvelope.joined([stored, draftValue])
    guard !draft.isEmpty else { return }
    // One replacement, never an empty composer in between that a save could store over the draft.
    showStoredDraft(draft)
  }
  /// Replaces the editor and quote cards with a stored draft.
  private func showStoredDraft(_ text: String) {
    // Quote cards ride the draft envelope beside the editor state (`draftValue`).
    if let data = text.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       object["v"] as? Int == 1, object["quotes"] != nil {
      quotes = ChatMessageQuote.decode(object["quotes"])
      if object["lexical"] != nil { input.restoreDraft(text) }
      else { input.text = object["text"] as? String ?? "" }
    } else {
      quotes = []
      input.restoreDraft(text)
    }
    needsMentionHydration = true
    updateComposer()
  }
  /// Restores an edited message's quotes as cards (the edit page).
  func setInitialQuotes(_ restored: [ChatMessageQuote]) {
    guard quotes.isEmpty, pendingDraft == nil else { return }
    quotes = restored
    updateComposer()
  }
  private var draftValue: String {
    let base = input.draftEnvelope
    guard !quotes.isEmpty else { return base }
    var envelope: [String: Any] = ["v": 1]
    if let data = base.data(using: .utf8), let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       object["v"] as? Int == 1 {
      envelope = object
    } else if !base.isEmpty {
      envelope["text"] = base
    }
    envelope["quotes"] = quotes.map(\.json)
    guard let data = try? JSONSerialization.data(withJSONObject: envelope), let value = String(data: data, encoding: .utf8) else { return base }
    return value
  }
  private func saveDraft() {
    guard queueEdit == nil else { return }
    draftSave?.cancel()
    draftSave = nil
    onDraftChange?(draftValue)
  }
  /// Typing persists shortly after it pauses, so a draft survives the app being killed
  /// while the page is open, not only leaving the page or the app.
  private var draftSave: DispatchWorkItem?
  private func scheduleDraftSave() {
    guard queueEdit == nil, onDraftChange != nil else { return }
    draftSave?.cancel()
    let work = DispatchWorkItem { [weak self] in self?.saveDraft() }
    draftSave = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
  }
  @objc private func appDidEnterBackground() {
    saveDraft()
  }
  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      dictator.cancel()
      saveDraft()
      #if !LODY_SHARE_EXTENSION
      attachmentOverlay.cancel()
      #endif
      optionsPopover?.dismiss(animated: false)
    }
    else if mentionNeedsFocus || autoFocus {
      if autoFocus { input.selectedRange = NSRange(location: (input.text as NSString).length, length: 0) }
      autoFocus = false
      focusAfterMentionPicker()
    }
  }
  func setInitialAttachments(_ json: String) {
    guard !hasInitialAttachments else { return }
    struct DraftAttachment: Decodable {
      let id: String
      let name: String
      let uri: URL
      let kind: String
    }
    guard let drafts = try? JSONDecoder().decode([DraftAttachment].self, from: Data(json.utf8)),
      drafts.allSatisfy({ $0.uri.isFileURL && ($0.kind == "image" || $0.kind == "file") }) else { return }
    hasInitialAttachments = true
    guard pendingDraft == nil else { return }
    attachments = drafts.map { ChatAttachment(id: $0.id, name: $0.name, url: $0.uri, isImage: $0.kind == "image") }
    updateComposer()
  }

  private var serializedAttachments: [[String: Any]] {
    attachments.map {
      ["id": $0.id, "name": $0.name, "uri": $0.url.absoluteString, "kind": $0.isImage ? "image" : "file"]
    }
  }

  private func messageDraftPayload() -> [String: Any] {
    let body = input.markdown
    let copyBody = input.copyMarkdown
    let shown = input.text ?? body
    var payload: [String: Any] = [
      "text": body,
      "displayText": shown,
      "references": input.text == nil ? [] : input.chipReferences,
      "attachments": serializedAttachments,
    ]
    if copyBody != shown { payload["copyText"] = copyBody }
    if !quotes.isEmpty { payload["quotes"] = quotes.map(\.json) }
    return payload
  }

  /// Non-destructive snapshot of the current draft text and attachments (for Share "Edit in App").
  func draftSnapshot() -> [String: Any] {
    messageDraftPayload()
  }
  func clearDraft(token: Int) {
    guard token > lastClearToken else { return }
    lastClearToken = token
    guard pendingDraft != nil else { return }
    acknowledgedSendID = pendingSendID
    pendingSendID.map { sentStates[$0] = nil }
    pendingDraft = nil
    pendingSendID = nil
    updateComposer()
    saveDraft()
  }
  func clearPendingSend(id: String) {
    acknowledgedSendID = id
    guard pendingSendID == id else { return }
    sentStates[id] = nil
    pendingDraft = nil
    pendingSendID = nil
    updateComposer()
    saveDraft()
  }
  func restoreDraft(token: Int) {
    guard token > lastRestoreToken else { return }
    lastRestoreToken = token
    let id = pendingSendID ?? UUID().uuidString.lowercased()
    ChatSendHandoff.cancel(id: id)
    pendingSendID = nil
    if let draft = pendingDraft {
      if !sendHandoff || ((input.text ?? "").isEmpty && attachments.isEmpty && quotes.isEmpty) {
        if draft.state.map({ input.restore(state: $0) }) != true { input.text = draft.text }
        attachments = draft.attachments
        // A rejected send keeps its cards exactly as they were.
        quotes = draft.quotes
      } else {
        failedDraft = ChatPendingSend(id: id, text: draft.text, attachments: draft.attachments.map { item in
          ChatPendingSend.Attachment(id: item.id, name: item.name, uri: item.url.absoluteString, kind: item.isImage ? "image" : "file")
        }, status: "", failed: true, quotes: draft.quotes)
      }
      pendingDraft = nil
    }
    needsMentionHydration = true
    updateComposer()
  }
  private var pendingSendID: String?
  private var acknowledgedSendID: String?
  private var restoredSendID: String?
  private var failedDraft: ChatPendingSend?

  func setPendingSend(_ pending: ChatPendingSend) {
    if pending.releasesComposer {
      // A handed-off send (accepted, queued, or guide-uploaded) already released the composer draft;
      // reopening a conversation with that Outbox record must never relock the composer in `.loading`.
      clearPendingSend(id: pending.id)
      return
    }
    guard pending.id != restoredSendID, pending.id != acknowledgedSendID else { return }
    if pending.failed == true {
      pendingDraft = nil
      pendingSendID = nil
      updateComposer()
      return
    }
    guard pendingSendID != pending.id else { return }
    pendingSendID = pending.id
    pendingDraft = (pending.text, pending.attachments.compactMap { item in
      guard let url = URL(string: item.uri), url.isFileURL else { return nil }
      return ChatAttachment(id: item.id, name: item.name, url: url, isImage: item.kind == "image")
    }, sentStates[pending.id], pending.quotes ?? [])
    updateComposer()
  }

  private func takeDraft() {
    dictator.cancel()
    guard pendingDraft == nil else { return }
    pendingDraft = (input.markdown, attachments, input.serializedState, quotes)
    // Cross-container creation keeps its draft visible while its host dismisses.
    guard sendHandoff else { return }
    input.text = ""
    attachments = []
    quotes = []
  }
  #if LODY_SHARE_EXTENSION
  private func presentAttachmentCamera() {
    guard let controller = presenter() else { return }
    let camera = ChatAttachmentSheet(cameraOnly: true)
    camera.onPick = { [weak self] picked in self?.addAttachments(picked) }
    controller.present(camera, animated: true)
  }
  private func presentRecentPhotos() {
    guard let controller = presenter() else { return }
    let sheet = ChatAttachmentSheet()
    sheet.onPick = { [weak self] picked in self?.addAttachments(picked) }
    controller.present(sheet, animated: true)
  }
  #else
  @objc private func presentAttachments() {
    guard attach.isEnabled else { return }
    if attachmentOverlay.isPresented { attachmentOverlay.dismiss(); return }
    overlaySearchCaret = nil
    let page = OverlayPage(id: "attachments", layout: attachmentMenuLayout(width: 280, maxHeight: 600),
      appearance: attachmentMenuAppearance, contentScaling: .fit) { [weak self] in
      let menu = ChatAttachmentMenuView(
        mcp: self?.mcpState,
        references: ChatAttachmentMenu.references(in: self?.activeMentionItems),
        referencesEnabled: self?.attach.isEnabled ?? false
      ) { [weak self] action in
        guard let self else { return }
        switch action {
        case .recentPhotos: self.presentRecentPhotos()
        case .takePhoto: self.openCamera()
        case .files:
          self.finishAttachmentOverlay { owner, controller in owner.filePicker.files(from: controller) }
        case .mcp: self.presentMcpSelection()
        }
      } onReference: { [weak self] category in
        self?.presentMentionCategory(category)
      }
      self?.attachmentMenuView = menu
      return menu
    }
    if attachmentPages.present(page, anchoredTo: attach, dismissLabel: String(localized: "native.close", bundle: .lody)) == .presented {
      UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
  }

  /// The menu and its list pages share one glass shell with the kit's menu radius.
  private var attachmentMenuAppearance: OverlayAppearance {
    OverlayAppearance(corners: .fixed(ChatAttachmentMenu.menuRadius))
  }

  /// On iPhone the menu grows from the composer's leading edge (the `+` sits inside it), as
  /// a system menu from its control; iPad keeps it on the button.
  private func attachmentMenuLayout(width: CGFloat, maxHeight: CGFloat) -> OverlayLayout {
    var position = OverlayLayout.Position.anchored
    if ChatAttachmentMenu.isPhone, attach.window != nil, inputSurface.window != nil {
      let surface = inputSurface.convert(inputSurface.bounds, to: nil)
      let anchor = attach.convert(attach.bounds, to: nil)
      position = .anchoredLeading(offset: min(0, surface.minX - anchor.minX))
    }
    return OverlayLayout(width: .fixed(width), height: .content(max: maxHeight), position: position)
  }

  private func presentMcpSelection() {
    guard let initial = mcpState, initial.hasServers else { return }
    // Pushed pages keep their point size: the panel morphs around them and reveals them by
    // clipping. Only the root menu scales with the panel (`.fit`), as the kit's menus do.
    let page = OverlayPage(id: "mcp", layout: attachmentMenuLayout(width: 320, maxHeight: 420),
      appearance: attachmentMenuAppearance) { [weak self] in
      let current = self?.mcpState ?? initial
      let view = ChatMcpSelectionView(state: current, metrics: ChatAttachmentMenu.metrics)
      view.onBack = { [weak self] in self?.attachmentPages.back() }
      view.onToggle = { [weak self] serverId in
        guard let self, let active = self.mcpState else { return }
        let next = SessionMcpLogic.toggled(selectedIds: active.selectedIds, serverId: serverId)
        self.onMcpSelectionChange?(next)
      }
      self?.mcpSelectionView = view
      return view
    }
    attachmentPages.push(page)
  }

  /// One @ category (Agent Roles, prompt shortcuts, skills, conversations) as a pushed page of
  /// the `+` overlay, listing what the @ panel lists for it.
  private func presentMentionCategory(_ category: String) {
    let page = OverlayPage(id: "reference:" + category, layout: attachmentMenuLayout(width: 320, maxHeight: 480),
      appearance: attachmentMenuAppearance) { [weak self] in
      let list = ChatMentionOverlayList(category: category)
      list.update(catalog: self?.activeMentionItems ?? [], enabled: self?.attach.isEnabled ?? false)
      list.onBack = { [weak self] in self?.attachmentPages.back() }
      list.onChoose = { [weak self] item in self?.chooseOverlayReference(item) }
      list.onBeginSearch = { [weak self] field in self?.beginOverlaySearch(field) }
      list.onEndSearch = { [weak self] in self?.attachmentPages.endEditing() }
      list.onContentSizeChange = { [weak self] in self?.attachmentOverlay.invalidateContentSize() }
      self?.mentionOverlayLists.add(list)
      return list
    }
    UISelectionFeedbackGenerator().selectionChanged()
    attachmentPages.push(page)
  }

  /// Search docks the page on the keyboard, as wide as the prompt and sized to its matches (up to
  /// `searchMaxHeight`), and focuses its field. The prompt gets the keyboard back when search
  /// ends, the page changes or the overlay closes.
  private func beginOverlaySearch(_ field: UITextField) {
    let editing = input.isFirstResponder
    overlaySearchCaret = editing ? input.selectedRange : nil
    if overlayHeldFocus == nil {
      overlayHeldFocus = editing
      onHoldPosition?(true)
    }
    var width: CGFloat = 360
    if ChatAttachmentMenu.isPhone, inputSurface.window != nil {
      width = max(320, inputSurface.convert(inputSurface.bounds, to: nil).width)
    }
    attachmentPages.beginEditing(field, width: .fixed(width), maxHeight: ChatAttachmentMenu.searchMaxHeight,
                                 returningFocusTo: editing ? input : nil)
  }

  /// The composer follows focus and the keyboard again.
  private func releaseOverlayHold() {
    guard overlayHeldFocus != nil else { return }
    overlayHeldFocus = nil
    onHoldPosition?(false)
    updateComposer()
  }

  /// A reference chosen in the `+` overlay goes in at the caret (the end when the prompt was not
  /// being edited) as the chip the @ panel would insert, and the overlay closes into the `+`.
  private func chooseOverlayReference(_ item: ChatMentionItem) {
    guard attach.isEnabled, input.isEditable, let items = activeMentionItems else { return }
    let length = ((input.text ?? "") as NSString).length
    let saved = overlaySearchCaret.flatMap { NSMaxRange($0) <= length ? $0 : nil }
    overlaySearchCaret = nil
    // Focus the prompt before closing: it takes the keyboard straight from a search field.
    if !input.isFirstResponder {
      let caret = saved ?? NSRange(location: length, length: 0)
      input.selectedRange = caret
      input.becomeFirstResponder()
      if input.selectedRange != caret { input.selectedRange = caret }
    }
    // The prompt now has the keyboard: rejoin it as the overlay closes.
    releaseOverlayHold()
    attachmentOverlay.dismiss()
    mentionPanel.insertAtCaret(item, in: input, items: items)
  }

  /// Keeps the open `+` overlay's @ categories and their pages in step with the catalog.
  private func updateAttachmentReferences() {
    guard attachmentOverlay.isPresented else { return }
    let items = activeMentionItems
    var resized = attachmentMenuView?.updateReferences(ChatAttachmentMenu.references(in: items), enabled: attach.isEnabled) ?? false
    for list in mentionOverlayLists.allObjects {
      if list.update(catalog: items ?? [], enabled: attach.isEnabled) { resized = true }
    }
    if resized { attachmentOverlay.invalidateContentSize() }
  }

  private func finishAttachmentOverlay(onCancel: (() -> Void)? = nil, _ action: @escaping (ChatComposerView, UIViewController) -> Void) {
    attachmentOverlay.dismissWithResult { [weak self] result in
      guard result == .dismissed, let self, self.window != nil,
            self.attach.isEnabled, let controller = self.presenter() else { onCancel?(); return }
      action(self, controller)
    }
  }

  private var attachmentMediaLayout: OverlayLayout {
    .bottomEdge(inset: 12, height: .viewportFraction(0.60))
  }

  private func attachmentMediaAppearance(_ appearance: OverlayAppearance) -> OverlayAppearance {
    var appearance = appearance
    // The screen (keyboard included) dims behind the media pages on iPhone.
    if ChatAttachmentMenu.isPhone { appearance.dim = .lodyOverlayDim }
    return appearance
  }

  private func presentRecentPhotos() {
    attachmentPages.push(OverlayPage(id: "recent-photos", layout: attachmentMediaLayout,
      appearance: attachmentMediaAppearance(ChatRecentPhotosView.initialAppearance)) { [weak self] in
      let photos = ChatRecentPhotosView()
      photos.onBack = { [weak self] in self?.attachmentPages.back() }
      photos.onLibrary = { [weak self] in
        self?.finishAttachmentOverlay { owner, controller in owner.libraryPicker.present(from: controller) }
      }
      photos.onRequestAccess = { [weak self] in self?.requestPhotoAccess() }
      photos.onManageLimited = { [weak self] in
        self?.performMediaAccess { controller, complete in
          PHPhotoLibrary.shared().presentLimitedLibraryPicker(from: controller) { _ in
            Task { @MainActor in complete(true) }
          }
        }
      }
      photos.onPick = { [weak self] picked in
        guard let self else { ChatAttachment.discardImports(picked); return }
        self.acceptOverlayAttachments(picked)
      }
      return photos
    })
  }
  private func openCamera() {
    if !ChatCameraCapture.fixture && AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
      requestCameraAccess()
    } else { presentCamera() }
  }

  private func presentCamera() {
    attachmentPages.push(OverlayPage(id: "camera", layout: attachmentMediaLayout,
      appearance: attachmentMediaAppearance(OverlayAppearance(corners: .bottomConcentric(top: 40))), contentLayout: .stable) { [weak self] in
      let camera = ChatCameraPage()
      camera.onBack = { [weak self] in self?.attachmentPages.back() }
      camera.onRequestAccess = { [weak self] in self?.requestCameraAccess() }
      camera.onPick = { [weak self] photo in
        guard let self else { try? FileManager.default.removeItem(at: photo.url); return }
        self.acceptOverlayAttachments([photo])
      }
      return camera
    })
  }

  /// The draft owns imports before the visual handoff; animation cancellation
  /// must never discard an accepted attachment.
  private func acceptOverlayAttachments(_ picked: [ChatAttachment]) {
    guard window != nil, attach.isEnabled, attachmentOverlay.isPresented else {
      ChatAttachment.discardImports(picked.filter { item in !attachments.contains { $0.url == item.url } })
      return
    }
    let accepted = picked.filter { item in !attachments.contains { $0.id == item.id } }
    ChatAttachment.discardImports(picked.filter { item in
      attachments.contains { $0.id == item.id } && !attachments.contains { $0.url == item.url }
    })
    guard let first = accepted.first else { attachmentOverlay.dismiss(); return }
    if !input.isFirstResponder { input.becomeFirstResponder() }
    addAttachments(accepted)
    window?.layoutIfNeeded()
    // The photo lands in the new pill's own thumbnail, which stays hidden until
    // the panel arrives so the swap is invisible.
    guard let image = ChatAttachment.thumbnail(first.url) else { attachmentOverlay.dismiss(); return }
    let representation = UIImageView(image: image)
    representation.contentMode = .scaleAspectFill
    representation.clipsToBounds = true
    attachmentOverlay.dismiss(to: attachmentBar.handoffDestination(id: first.id), representation: representation,
      cornerRadius: ChatAttachmentBar.thumbnailRadius, destinationVisibility: .hideDuringTransition) { _ in }
  }

  private func requestCameraAccess() {
    let needsPrompt = AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined
    performMediaAccess(page: .camera, waitForActivation: !needsPrompt) { _, complete in
      if needsPrompt {
        AVCaptureDevice.requestAccess(for: .video) { _ in
          Task { @MainActor in complete(true) }
        }
      } else if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url) { opened in
          Task { @MainActor in complete(opened) }
        }
      }
    }
  }

  private func requestPhotoAccess() {
    let needsPrompt = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined
    performMediaAccess(waitForActivation: !needsPrompt) { _, complete in
      if needsPrompt {
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { _ in
          Task { @MainActor in complete(true) }
        }
      } else if let url = URL(string: UIApplication.openSettingsURLString) {
        UIApplication.shared.open(url) { opened in
          Task { @MainActor in complete(opened) }
        }
      }
    }
  }

  private func performMediaAccess(page: AttachmentPage = .photos, waitForActivation: Bool = false,
      _ action: @escaping (UIViewController, @escaping @MainActor (Bool) -> Void) -> Void) {
    guard let controller = presenter() else { return }
    attachmentOverlay.performExternalInteraction(from: controller,
      interaction: waitForActivation ? .leavingApp : .inApp,
      isValid: { [weak self, weak controller] in
        guard let self, let controller else { return false }
        return self.attach.isEnabled && self.presenter() === controller
      }, operation: action, resume: { [weak self] in
        guard let self else { return }
        self.presentAttachments()
        switch page {
        case .photos: self.presentRecentPhotos()
        case .camera: self.presentCamera()
        }
      })
  }

  #endif

  private func addAttachments(_ picked: [ChatAttachment]) {
    attachments += picked.filter { new in !attachments.contains { $0.id == new.id } }
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    updateComposer()
  }

  private func pasteLongText(_ paste: ComposerPaste) -> Bool {
    guard state.editable, let file = ChatAttachment.makePastedTextFile(paste.fileText, name: paste.fileName) else { return false }
    let location = input.selectedRange.location
    addAttachments([file])
    LodyToastOverlay.shared.show(
      message: String.localizedStringWithFormat(String(localized: "native.chat.composer.pasteAsFile", bundle: .lody), String(describing: file.name)),
      kind: .neutral,
      actionTitle: String(localized: "native.chat.composer.pasteUndo", bundle: .lody)
    ) { [weak self] in
      self?.undoPastedTextFile(id: file.id, paste: paste, location: location)
    }
    return true
  }

  private func undoPastedTextFile(id: String, paste: ComposerPaste, location: Int) {
    guard pendingDraft == nil, let index = attachments.firstIndex(where: { $0.id == id }), input.insertPaste(paste, at: location) else { return }
    attachments.remove(at: index)
    updateComposer()
    saveDraft()
  }
  /// Whether this composer takes quote cards: the conversation composer while editable.
  var canQuote: Bool { quotesSupported != nil && state.editable }

  /// Quotes a selected passage (the transcript's Quote action): checks the limits and the
  /// computer's support, then opens the comment sheet; Add puts the card in the strip.
  func beginQuote(_ selection: String) {
    guard state.editable, !state.sending, pendingDraft == nil else { return }
    let snapshot: String
    switch ChatMessageQuote.snapshot(of: selection) {
    case .success(let value): snapshot = value
    case .failure(.empty): return
    case .failure(.tooLong):
      LodyToastOverlay.shared.show(message: ChatMessageQuote.tooLongMessage, kind: .warning)
      return
    }
    guard quotesSupported?() == true else {
      LodyToastOverlay.shared.show(message: ChatMessageQuote.upgradeMessage, kind: .warning)
      return
    }
    presentQuoteSheet(ChatMessageQuote(text: snapshot), editing: false)
  }

  private func presentQuoteSheet(_ quote: ChatMessageQuote, editing: Bool) {
    guard let controller = presenter(), controller.presentedViewController == nil else { return }
    let sheet = ChatQuoteSheetController(quote: quote, editing: editing, onCommit: { [weak self] next in
      guard let self, self.pendingDraft == nil else { return }
      if let index = self.quotes.firstIndex(where: { $0.id == next.id }) { self.quotes[index] = next }
      else if !editing { self.quotes.append(next) }
      self.updateComposer()
      self.saveDraft()
    }, onRemove: { [weak self] in
      guard let self, self.pendingDraft == nil else { return }
      self.quotes.removeAll { $0.id == quote.id }
      self.updateComposer()
      self.saveDraft()
    })
    controller.present(sheet, animated: true)
  }

  private func presenter() -> UIViewController? {
    owningController().map { $0.presentedViewController ?? $0 } ?? window?.rootViewController
  }
  private func owningController() -> UIViewController? {
    var responder: UIResponder? = next
    while let current = responder {
      if let controller = current as? UIViewController { return controller }
      responder = current.next
    }
    return nil
  }
  private var roomContainer: UIView? { fullScreenContainer ?? superview }

  /// Direct subview of `container` holding the composer (`self` in `LodyChatView`, `host` in `CreateSessionController`).
  private func containerAnchor(in container: UIView) -> UIView? {
    var current: UIView? = self
    while let view = current {
      if view.superview === container { return view }
      current = view.superview
    }
    return nil
  }

  /// The highest edge the composer may reach, in `container`: under the safe area and the page's header.
  private func pageTop(in container: UIView) -> CGFloat? {
    guard let host = owningController()?.view else { return nil }
    // Touches outside `container` never reach the composer, so the controller's safe area alone is not enough.
    return max(host.convert(CGPoint(x: 0, y: host.safeAreaInsets.top), to: container).y, container.safeAreaInsets.top) + fullScreenTopInset + 8
  }
  private var layoutRoot: UIView { owningController()?.view ?? superview ?? self }
  private func fullScreenInputHeight(chrome: CGFloat, minimum: CGFloat) -> CGFloat {
    guard let room = pageRoom else { return max(ChatMessageContent.maximumCollapsedHeight, minimum) }
    return max(minimum, room - chrome)
  }
  /// Room above the keyboard in hosts that let the composer grow up to their header.
  private var pageRoom: CGFloat? {
    guard allowsFullScreen, let container = roomContainer, let anchor = containerAnchor(in: container),
          let top = pageTop(in: container), anchor.frame.maxY > 0
    else { return nil }
    return anchor.frame.maxY - top
  }
  /// The keyboard or the header moved: fit the @ panel and the input to the new room.
  func fitPageRoom() {
    guard let room = pageRoom, abs(room - (fittedRoom ?? 0)) > 0.5 else { return }
    // Called from the host's layout pass, which already carries any keyboard animation.
    fittingRoom = true
    updateComposer()
    fittingRoom = false
  }
  private func attachFullScreenDim(in container: UIView, behind anchor: UIView) {
    fullScreenDim.frame = container.bounds
    if fullScreenDim.superview !== container {
      fullScreenDim.alpha = 0
      container.addSubview(fullScreenDim)
    }
    container.bringSubviewToFront(anchor)
  }
  @objc private func toggleFullScreen() {
    setFullScreen(!fullScreen)
  }
  private func setFullScreen(_ value: Bool, animated: Bool = true) {
    guard fullScreen != value, let container = roomContainer, let anchor = containerAnchor(in: container) else { return }
    layoutRoot.layoutIfNeeded()
    fullScreen = value
    if value { attachFullScreenDim(in: container, behind: anchor) }
    updateComposer()
    let changes = {
      self.fullScreenDim.alpha = value ? 1 : 0
      self.layoutRoot.layoutIfNeeded()
      self.input.scrollRangeToVisible(self.input.selectedRange)
    }
    let finish = { (_: Bool) in
      if !self.fullScreen { self.fullScreenDim.removeFromSuperview() }
    }
    guard animated, window != nil, !UIAccessibility.isReduceMotionEnabled else {
      changes()
      finish(true)
      return
    }
    UIView.lodySpring(duration: 0.42, bounce: 0, options: [.beginFromCurrentState], animations: changes, completion: finish)
  }
  enum GrabberRelease { case close, sheet, fullScreen }
  static func grabberRelease(fromFullScreen: Bool, progress: CGFloat, translation: CGFloat, velocity: CGFloat) -> GrabberRelease {
    if !fromFullScreen && translation > 0 && (translation > 60 || velocity > 600) && velocity >= 0 { return .close }
    if abs(velocity) > 600 { return velocity < 0 ? .fullScreen : .sheet }
    return progress > 0.5 ? .fullScreen : .sheet
  }
  private func dragGrabber(_ pan: UIPanGestureRecognizer) {
    guard let container = roomContainer, let anchor = containerAnchor(in: container),
          allowsFullScreen, input.isFirstResponder
    else { return }
    let translation = pan.translation(in: container).y
    switch pan.state {
    case .began:
      dragStart = fullScreen ? 1 : 0
      if fullScreenDim.superview !== container {
        attachFullScreenDim(in: container, behind: anchor)
      }
      dragProgress = dragStart
    case .changed:
      let progress = min(1, max(0, dragStart - translation / dragDistance))
      dragProgress = progress
      fullScreenDim.alpha = progress
      updateComposer()
      layoutRoot.layoutIfNeeded()
    default:
      let velocity = pan.velocity(in: container).y
      let progress = dragProgress ?? dragStart
      dragProgress = nil
      let release = Self.grabberRelease(fromFullScreen: dragStart == 1, progress: progress, translation: translation, velocity: velocity)
      if release == .close {
        fullScreenDim.removeFromSuperview()
        input.resignFirstResponder()
        return
      }
      let target = release == .fullScreen
      fullScreen = target
      updateComposer()
      let settle = {
        self.fullScreenDim.alpha = target ? 1 : 0
        self.layoutRoot.layoutIfNeeded()
        self.input.scrollRangeToVisible(self.input.selectedRange)
      }
      let finish = { (_: Bool) in
        if !self.fullScreen { self.fullScreenDim.removeFromSuperview() }
      }
      guard window != nil, !UIAccessibility.isReduceMotionEnabled else {
        settle()
        finish(true)
        return
      }
      UIView.lodySpring(duration: 0.42, bounce: 0, options: [.beginFromCurrentState], animations: settle, completion: finish)
    }
  }
  var connection: String { state.connection ?? "" }

  private(set) var suppressesComposer = false

  func setComposerState(_ json: String) {
    guard let value = try? JSONDecoder().decode(ChatComposerState.self, from: Data(json.utf8)) else { return }
    // Draft capture belongs solely to `commitSend`; external `sending` flips (historical retries,
    // Share Extension/background sends) must never steal the user's current composer draft.
    if value.mentionItems != state.mentionItems { needsMentionHydration = true }
    state = value
    updateComposer()
  }
  func setComposerOptions(_ json: String) {
    guard let value = try? JSONDecoder().decode(ChatComposerOptions.self, from: Data(json.utf8)) else { return }
    // A mark arriving or leaving changes the collapsed line's insets, so lay the composer out again.
    let markChanged = composerOptions.agentAsset != value.agentAsset
    composerOptions = value
    if markChanged { updateComposer() } else { updateComposerOptions() }
  }
  func setQueue(_ drafts: [ChatQueuedDraft], suppressedHandoffIDs: Set<String> = []) {
    suppressedQueueHandoffIDs.formUnion(suppressedHandoffIDs)
    guard queuedDrafts != drafts else { return }
    queuedDrafts = drafts
    if let edit = queueEdit,
       let idx = drafts.firstIndex(where: { $0.cid == edit.cid || $0.id == edit.id }),
       edit.position != idx + 1 {
      queueEdit = ChatComposerQueueEdit(
        cid: edit.cid,
        id: edit.id,
        position: idx + 1,
        keptAttachments: edit.keptAttachments,
        original: edit.original
      )
    }
    updateComposer()
  }

  func beginQueueEdit(_ item: ChatQueuedDraft, position: Int) {
    dictator.cancel()
    if queueEditStash == nil {
      queueEditStash = (input.markdown, attachments, input.serializedState, quotes)
    }
    queueEditSaving = false
    queueEdit = ChatComposerQueueEdit(
      cid: item.cid,
      id: item.id,
      position: position,
      keptAttachments: item.keptAttachments,
      original: item
    )
    attachments = []
    quotes = item.quotes.map { ChatMessageQuote(id: $0.id, text: $0.text, comment: $0.comment ?? "") }
    input.text = item.editText
    updateComposer()
    input.becomeFirstResponder()
    let end = (input.text as NSString).length
    input.selectedRange = NSRange(location: end, length: 0)
  }

  func setQueueEditSaving(_ saving: Bool) {
    guard queueEditSaving != saving else { return }
    queueEditSaving = saving
    updateComposer()
  }

  func finishQueueEdit(restore: Bool) {
    guard queueEdit != nil else { return }
    queueEdit = nil
    queueEditSaving = false
    let stash = queueEditStash
    queueEditStash = nil
    if restore, let stash {
      if stash.state.map({ input.restore(state: $0) }) != true {
        input.text = stash.text
      }
      attachments = stash.attachments
      quotes = stash.quotes
    }
    if restore && dismissesKeyboardOnSend && input.isFirstResponder {
      input.resignFirstResponder()
    }
    updateComposer()
    saveDraft()
  }

  func focusComposer() {
    input.becomeFirstResponder()
    updateComposer()
  }

  var canDeleteQueueEdit: Bool {
    guard let edit = queueEdit, state.editable, state.canMutateQueue == true,
          !state.sending, pendingDraft == nil, !queueEditSaving, state.controlling != true else { return false }
    return queuedDrafts.contains { $0.cid == edit.cid && $0.id == edit.id && !$0.steering && !$0.isPendingLocal }
  }

  private func cancelQueueEditFromUI() {
    guard let cid = queueEdit?.cid, !queueEditSaving else { return }
    finishQueueEdit(restore: true)
    onQueueEditCancel?(cid)
  }

  private func removeKeptAttachment(_ editId: String) {
    guard var edit = queueEdit, !queueEditSaving else { return }
    edit.keptAttachments.removeAll { $0.editId == editId }
    queueEdit = edit
    updateComposer()
  }
  private func updateComposer() {
    if dictator.isActive && !state.editable {
      dictator.cancel()
      return
    }
    if needsMentionHydration {
      needsMentionHydration = false
      input.hydrateReferences(activeMentionItems ?? [])
    }
    if activeMentionItems != nil || mentionPanel.panelHeight > 0 {
      mentionPanel.update(input: input, items: activeMentionItems ?? [], enabled: activeMentionItems != nil)
    }
    // Card style (new session) has no @ button, like web: typing @ still opens mentions.
    mentionButton.isHidden = cardStyle || activeMentionItems == nil || !promptFocused
    mentionButton.isEnabled = state.editable && !state.sending && pendingDraft == nil
    let sending = state.sending || pendingDraft != nil || queueEditSaving
    if !state.editable && input.isFirstResponder { input.resignFirstResponder() }
    if queueEdit != nil || queueEditBanner.bannerHeight > 0 {
      queueEditBanner.deleteButton.isEnabled = canDeleteQueueEdit
      queueEditBanner.closeButton.isEnabled = !queueEditSaving
      queueEditBanner.render(queueEdit)
    }
    if queueEditBannerHeight.constant != queueEditBanner.bannerHeight {
      queueEditBannerHeight.constant = queueEditBanner.bannerHeight
    }
    let expanded = promptFocused || cardOpen
    // The card always shows its controls; editing is what gives the bar's row to the editor.
    let editing = promptFocused
    let expansionChanged = composerExpanded != expanded
    // The bottom anchor belongs to the host; animate its layout with the contents.
    let layoutRoot = superview ?? self
    if expansionChanged && window != nil && bounds.isEmpty { self.layoutIfNeeded() }
    // Keep one visible mark while its two button layouts exchange places.
    var movingMark: UIImageView?
    if expansionChanged && restsCollapsed && window != nil && !UIAccessibility.isReduceMotionEnabled,
       composerOptions.roleEmoji?.isEmpty != false {
      let source = movingAgentMark ?? (composerExpanded ? modelButton.imageView : collapsedMark.imageView)
      if let source, let image = source.image, !source.bounds.isEmpty {
        let mark = UIImageView(image: image)
        mark.contentMode = .scaleAspectFit
        if source === movingAgentMark {
          mark.frame = source.layer.presentation()?.frame ?? source.frame
        } else {
          mark.frame = source.convert(source.bounds, to: inputSurface.contentView)
        }
        movingAgentMark?.removeFromSuperview()
        inputSurface.contentView.addSubview(mark)
        movingAgentMark = mark
        movingMark = mark
      }
    }
    composerExpanded = expanded
    let nextEditable = state.editable && (sendHandoff || !sending)
    if input.isEditable != nextEditable { input.isEditable = nextEditable }
    attach.isEnabled = state.editable && !sending
    #if !LODY_SHARE_EXTENSION
    if !attach.isEnabled { attachmentOverlay.cancel() }
    if !attachmentOverlay.isPresented { attach.alpha = attach.isEnabled ? 1 : 0.5 }
    updateAttachmentReferences()
    #else
    attach.alpha = attach.isEnabled ? 1 : 0.5
    #endif
    attachmentBar.isUserInteractionEnabled = state.editable && !sending
    if !attachments.isEmpty || !quotes.isEmpty || attachmentBar.hasVisiblePills {
      attachmentBar.render(attachments, quotes: quotes)
    }
    attachmentBar.isHidden = !expanded
    let showsAttachmentRow = expanded && attachmentBar.hasVisiblePills
    let nextAttachHeight: CGFloat = showsAttachmentRow ? attachmentBar.rowHeight : 0
    if attachmentHeight.constant != nextAttachHeight { attachmentHeight.constant = nextAttachHeight }
    let nextAttachTop: CGFloat = showsAttachmentRow ? 8 : 0
    if attachmentTop.constant != nextAttachTop { attachmentTop.constant = nextAttachTop }
    if !attachments.isEmpty || !quotes.isEmpty || attachmentStack.stackWidth > 0 {
      attachmentStack.render(attachments, quotes: quotes)
    }
    attachmentStack.isHidden = expanded || (attachments.isEmpty && quotes.isEmpty)
    let nextHint = attachments.isEmpty && quotes.isEmpty ? state.placeholder : String(localized: "native.chat.composer.addMessage", bundle: .lody)
    if hint.text != nextHint { hint.text = nextHint }
    let isQueueEdit = queueEdit != nil
    let hasMarkedText = input.markedTextRange != nil
    hadMarkedTextForSuggestion = hasMarkedText
    let visibleSuggestion: String?
    if state.editable, !sending, !isQueueEdit, !dictator.isActive,
       input.text.isEmpty, !hasMarkedText,
       let rawSuggestion = state.promptSuggestion,
       !rawSuggestion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      visibleSuggestion = rawSuggestion
    } else {
      visibleSuggestion = nil
    }
    currentVisiblePromptSuggestion = visibleSuggestion
    suggestionOverlay.isHidden = visibleSuggestion == nil
    if let visibleSuggestion {
      if suggestionLabel.text != visibleSuggestion { suggestionLabel.text = visibleSuggestion }
      let nextLines = expanded ? 3 : 1
      if suggestionLabel.numberOfLines != nextLines { suggestionLabel.numberOfLines = nextLines }
    }
    hint.isHidden = !input.text.isEmpty || visibleSuggestion != nil
    // A quote card alone is a message: Send is enabled without main text.
    let keptCount = queueEdit?.keptAttachments.count ?? 0
    let hasContent = !input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !attachments.isEmpty || !quotes.isEmpty || keptCount > 0
    let stop = !isQueueEdit && !hasContent && state.canStop == true
    let loading = sending || state.stopping == true
    let blocked = failedDraft != nil || displayError != nil || !state.editable || state.controlling == true
    offersDictation = !isQueueEdit && dictator.isAvailable && !dictator.isActive && !hasContent && !stop && !loading && !blocked
    var label = "native.chat.composer.send"
    if isQueueEdit { label = "native.chat.queue.saveEdit" }
    if stop { label = "native.chat.composer.stop" }
    if sending { label = isQueueEdit ? "native.chat.queue.savingEdit" : "native.chat.composer.sending" }
    if state.stopping == true { label = "native.chat.composer.stopping" }
    let actionable: Bool
    if isQueueEdit {
      actionable = state.editable && hasContent
    } else if stop {
      actionable = state.canStop == true
    } else {
      actionable = state.canSend && hasContent
    }
    var actionMode: ChatComposerActionMode = .send
    if isQueueEdit { actionMode = .save }
    if stop { actionMode = .stop }
    if loading { actionMode = .loading }
    let wasSendEnabled = send.isEnabled
    send.isEnabled = !blocked && actionable && !loading
    switch dictator.state {
    case .listening:
      actionMode = .stop
      label = "native.chat.composer.stopDictation"
      send.isEnabled = true
    case .preparing, .finishing:
      actionMode = .loading
      label = "native.chat.composer.stopDictation"
      send.isEnabled = dictator.state == .preparing
    case .idle where offersDictation:
      actionMode = .dictate
      label = "native.chat.composer.dictate"
      send.isEnabled = true
    case .idle:
      break
    }
    if !wasSendEnabled && send.isEnabled && (actionMode == .send || actionMode == .save) { sendFeedback.prepare() }
    let nextSendLabel = String(localized: String.LocalizationValue(label), bundle: .lody)
    if send.accessibilityLabel != nextSendLabel { send.accessibilityLabel = nextSendLabel }
    let nextSendId: String
    if isQueueEdit {
      nextSendId = "composer-queue-edit-save"
    } else if stop && !dictator.isActive {
      nextSendId = "session-stop"
    } else {
      nextSendId = "session-send"
    }
    if send.accessibilityIdentifier != nextSendId { send.accessibilityIdentifier = nextSendId }
    sendVisual.render(actionMode)
    sendVisual.isHidden = false
    let nextSendAlpha: CGFloat = (send.isEnabled || actionMode == .loading) ? 1 : 0.35
    if sendVisual.alpha != nextSendAlpha { sendVisual.alpha = nextSendAlpha }
    // The one-line composer keeps Send in place (dimmed until there is something to send).
    send.isHidden = false
    let canMutate = state.editable && !sending && state.controlling != true && (state.canMutateQueue ?? (state.canSend || state.canStop == true))
    let suppressedHandoff = suppressedQueueHandoffIDs
    suppressedQueueHandoffIDs.removeAll()
    if !queuedDrafts.isEmpty || queueView.panelHeight > 0 || !suppressedHandoff.isEmpty || queueEdit != nil {
      queueView.render(
        queuedDrafts,
        canMutate: canMutate,
        running: state.running == true,
        canSteerNow: state.canSteer == true && !sending && state.controlling != true,
        steeringID: state.steerID ?? "",
        interruptTurnID: !sending && state.controlling != true ? state.interruptTurnID : nil,
        editingCid: queueEdit?.cid,
        suppressedHandoffIDs: suppressedHandoff
      )
    }
    if queueHeight.constant != queueView.panelHeight { queueHeight.constant = queueView.panelHeight }
    // The action bar stays while typing; expanded editing gives its row to the editor.
    let showsBar = !editing && ChatActionBarView.shows(state.actionBar)
    actionBar.render(state.actionBar, visible: showsBar, animated: true)
    // One row of capsules; the stacked fallback at very large text is taller.
    actionBarHeight.constant = showsBar ? actionBar.fittingHeight(width: max(0, bounds.width - 2 * laneInset)) : 0
    queueGap.constant = showsBar && queueHeight.constant > 0 ? 8 : 0
    let noticeText = failedDraft == nil ? (displayError ?? state.notice) : String(localized: "native.chat.composer.failedDraft", bundle: .lody)
    let canRestoreDraft = failedDraft != nil
    if notice.title(for: .normal) != noticeText {
      notice.setTitle(noticeText, for: .normal)
    }
    notice.isHidden = noticeText.isEmpty
    notice.setTitleColor(canRestoreDraft ? .lodyAccent : .secondaryLabel, for: .normal)
    notice.isUserInteractionEnabled = canRestoreDraft
    notice.accessibilityTraits = canRestoreDraft ? .button : .staticText
    if noticeText.isEmpty {
      noticeHeight.constant = 0
    } else {
      let noticeSize = notice.sizeThatFits(CGSize(width: max(1, bounds.width - 40), height: .greatestFiniteMagnitude))
      noticeHeight.constant = max(44, noticeSize.height + 12)
    }
    if (fullScreen || dragProgress != nil) && (!allowsFullScreen || !editing || !state.editable) {
      fullScreen = false
      dragProgress = nil
      fullScreenDim.removeFromSuperview()
    }
    // The panel takes the surface's top edge, and full screen waits for it to close.
    let showsGrabber = editing && allowsFullScreen && mentionPanel.panelHeight == 0
    if grabber.isHidden != !showsGrabber { grabber.isHidden = !showsGrabber }
    let nextGrabberHeight: CGFloat = showsGrabber ? ChatComposerGrabber.height : 0
    if grabberHeight.constant != nextGrabberHeight { grabberHeight.constant = nextGrabberHeight }
    let nextGrabberLabel = fullScreen ? Self.collapseGrabberLabel : Self.expandGrabberLabel
    if grabber.accessibilityLabel != nextGrabberLabel { grabber.accessibilityLabel = nextGrabberLabel }
    var fullProgress = dragProgress ?? (fullScreen ? 1 : 0)
    let nextAccessoryHeight: CGFloat = expanded ? 48 : 0
    if accessoryHeight.constant != nextAccessoryHeight { accessoryHeight.constant = nextAccessoryHeight }
    let nextAttachLeading: CGFloat = expanded ? 8 : 2
    if attachLeading.constant != nextAttachLeading { attachLeading.constant = nextAttachLeading }
    let nextSheetBottom: CGFloat = expanded && !cardStyle ? -ChatComposerLiquidGlassSurfaceLayout.sheetBleed : 0
    if sheetContentBottom.constant != nextSheetBottom { sheetContentBottom.constant = nextSheetBottom }
    var verticalInset = max(0, (48 - input.font!.lineHeight) / 2)
    if expanded { verticalInset = cardStyle ? 10 : 14 }
    var topInset = showsGrabber ? 4 : verticalInset
    if showsAttachmentRow { topInset = 8 }
    // UITextView adds line-fragment padding inside its text-container inset.
    // Align the visible text and placeholder with the attachment row's 16 pt edge.
    let expandedInset = 16 - input.textContainer.lineFragmentPadding
    var leadingInset: CGFloat = expandedInset
    if !expanded {
      leadingInset = attachmentStack.isHidden ? 46 : 46 + attachmentStack.stackWidth + 8
    }
    let nextMaxLines = expanded ? 0 : 1
    if input.textContainer.maximumNumberOfLines != nextMaxLines {
      input.textContainer.maximumNumberOfLines = nextMaxLines
    }
    let nextBreakMode: NSLineBreakMode = expanded ? .byWordWrapping : .byTruncatingTail
    if input.textContainer.lineBreakMode != nextBreakMode {
      input.textContainer.lineBreakMode = nextBreakMode
    }
#if !LODY_SHARE_EXTENSION
    renderUsage()
#endif
    updateComposerOptions()
    let showsMark = showsCollapsedMark(expanded: expanded)
    var trailingInset: CGFloat = 46 + usageWidth.constant + warningWidth.constant
    if showsMark { trailingInset += collapsedMarkWidth }
    if expanded { trailingInset = expandedInset }
    let nextTextInset = UIEdgeInsets(top: topInset, left: leadingInset, bottom: verticalInset, right: trailingInset)
    if input.textContainerInset != nextTextInset {
      input.textContainerInset = nextTextInset
    }
    let nextHintLeading = leadingInset + input.textContainer.lineFragmentPadding
    if hintLeading.constant != nextHintLeading { hintLeading.constant = nextHintLeading }
    if hintTop.constant != topInset { hintTop.constant = topInset }
    let caretRoom: CGFloat = promptFocused ? 4 : 0
    let nextSuggestionLeading = nextHintLeading + caretRoom
    if suggestionLeading.constant != nextSuggestionLeading { suggestionLeading.constant = nextSuggestionLeading }
    let nextSuggestionTrailing = -(trailingInset + input.textContainer.lineFragmentPadding)
    if suggestionTrailing.constant != nextSuggestionTrailing { suggestionTrailing.constant = nextSuggestionTrailing }
    if suggestionTop.constant != topInset { suggestionTop.constant = topInset }
    let nextApplyCenterY = input.font!.lineHeight / 2
    if suggestionApplyCenterY.constant != nextApplyCenterY { suggestionApplyCenterY.constant = nextApplyCenterY }
    let height = input.sizeThatFits(CGSize(width: max(1, input.bounds.width), height: .greatestFiniteMagnitude)).height
    let others = queueHeight.constant + queueGap.constant + actionBarHeight.constant + noticeHeight.constant + queueEditBannerHeight.constant + attachmentTop.constant + attachmentHeight.constant + accessoryHeight.constant + grabberHeight.constant + (expanded ? 8 : 16)
    // Attached media takes the third line's room so larger previews grow upward
    // without adding an empty writing line. Typed text can still grow naturally.
    var minimumHeight: CGFloat = 132
    if cardStyle {
      var lines: CGFloat = 1
      if promptFocused { lines = showsAttachmentRow ? 2 : 3 }
      minimumHeight = topInset + verticalInset + lines * input.font!.lineHeight
    }
    if expanded, visibleSuggestion != nil {
      let applyWidth = suggestionApplyButton.intrinsicContentSize.width
      let textWidth = max(1, input.bounds.width - suggestionLeading.constant + suggestionTrailing.constant - applyWidth - 8)
      let suggestionSize = suggestionLabel.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude))
      let clampedHeight = min(suggestionSize.height, 3 * input.font!.lineHeight)
      minimumHeight = max(minimumHeight, topInset + verticalInset + clampedHeight)
    }
    // Below the page header: the @ panel gives up rows first (its list scrolls), then the
    // input stops growing and scrolls, down to one line.
    var dock = mentionPanel.panelHeight
    fittedRoom = pageRoom
    var inlineCap = ChatMessageContent.maximumCollapsedHeight
    if let reserved = inlineTopReservedHeight, let room = fittedRoom {
      inlineCap = max(minimumHeight, room - reserved - others - dock)
    }
    var inlineHeight = expanded ? min(inlineCap, max(minimumHeight, height)) : 48
    if let room = fittedRoom, expanded {
      // A full-screen input yields down to its smallest editing height; an inline one keeps its own.
      let inputFloor = fullScreen ? min(inlineHeight, minimumHeight) : inlineHeight
      if dock > 0 { dock = min(dock, max(ChatMentionPanel.minimumDockHeight, room - others - inputFloor)) }
      inlineHeight = min(inlineHeight, max(topInset + verticalInset + input.font!.lineHeight, room - others - dock))
    }
    let dockChanged = mentionHeight.constant != dock
    if dockChanged { mentionHeight.constant = dock }
    let chrome = others + dock
    // A full-screen input keeps the composer's top at the header: the panel comes in under it
    // and the input gives up the panel's height, taking it back when the panel closes. An
    // inline one keeps its height. Either way nothing is dragged while the panel shows.
    if dock > 0 { fullProgress = fullScreen ? 1 : 0 }
    // A conversation's card opens with focus (the expansion's own animation carries it).
    // A conversation's card can also stay open across a focus change when a draft keeps it open.
    let cardFocusChanged = cardStyle && !expansionChanged && cardFocused != promptFocused
    cardFocused = promptFocused
    let fullHeight = fullScreenInputHeight(chrome: chrome, minimum: inlineHeight)
    dragDistance = max(1, fullHeight - inlineHeight)
    let nextInputHeight = fullProgress > 0
      ? inlineHeight + (fullHeight - inlineHeight) * fullProgress
      : inlineHeight
    if inputHeight.constant != nextInputHeight { inputHeight.constant = nextInputHeight }
    let wasScrollEnabled = input.isScrollEnabled
    input.isScrollEnabled = expanded && (fullProgress > 0 || height > inputHeight.constant + 0.5)
    if !wasScrollEnabled && input.isScrollEnabled && input.isFirstResponder {
      DispatchQueue.main.async { [weak self] in
        guard let self, self.input.isFirstResponder, self.input.isScrollEnabled else { return }
        self.input.scrollRangeToVisible(self.input.selectedRange)
      }
    }
    if !expanded { input.contentOffset = .zero }
    inlineTotalHeight = chrome + inlineHeight
    let totalHeight = chrome + inputHeight.constant
    if lastReportedHeight != totalHeight {
      lastReportedHeight = totalHeight
      onHeightChange?(totalHeight)
      setNeedsLayout()
    } else if expansionChanged || cardFocusChanged || dockChanged {
      setNeedsLayout()
    }
    // The card is always "expanded", so its focus change grows the input here: ride along with
    // the keyboard on the same spring rather than jumping.
    // A shorter input (the panel took its room) keeps the caret in view.
    let keepsCaret = dockChanged && input.isFirstResponder && input.isScrollEnabled
    if (cardFocusChanged || dockChanged) && !fittingRoom && window != nil && !UIAccessibility.isReduceMotionEnabled {
      UIView.lodySpring(duration: 0.35, bounce: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
        (self.window ?? self.superview ?? self).layoutIfNeeded()
        if keepsCaret { self.input.scrollRangeToVisible(self.input.selectedRange) }
      }
    } else if keepsCaret {
      DispatchQueue.main.async { [weak self] in
        guard let self, self.input.isFirstResponder, self.input.isScrollEnabled else { return }
        self.input.scrollRangeToVisible(self.input.selectedRange)
      }
    }
    // Carry the mark between buttons while the controls fade on the expansion's own curve.
    let markAlpha: CGFloat = showsMark ? 1 : 0
    let controlsAlpha: CGFloat = expanded ? 1 : 0
    if expansionChanged {
      if window != nil && !UIAccessibility.isReduceMotionEnabled {
        UIView.animate(withDuration: 0.24, delay: 0, options: [.beginFromCurrentState, .curveEaseOut]) {
          self.surfaceLayout.update(isFocused: expanded)
          self.collapsedMark.alpha = markAlpha
          self.controls.alpha = controlsAlpha
          layoutRoot.layoutIfNeeded()
          if let movingMark,
             let destination = expanded ? self.modelButton.imageView : self.collapsedMark.imageView {
            movingMark.frame = destination.convert(destination.bounds, to: self.inputSurface.contentView)
          }
        } completion: { finished in
          if let movingMark, self.movingAgentMark === movingMark {
            movingMark.removeFromSuperview()
            self.movingAgentMark = nil
            self.modelButton.imageView?.alpha = 1
            self.collapsedMark.imageView?.alpha = 1
          }
          if finished && self.composerExpanded == expanded { self.surfaceLayout.completeTransition() }
        }
      } else {
        surfaceLayout.update(isFocused: expanded)
        collapsedMark.alpha = markAlpha
        controls.alpha = controlsAlpha
        layoutRoot.layoutIfNeeded()
        surfaceLayout.completeTransition()
      }
    } else {
      collapsedMark.alpha = markAlpha
      controls.alpha = cardOpen ? 1 : controlsAlpha
    }
    collapsedMark.isUserInteractionEnabled = showsMark
    collapsedMark.accessibilityElementsHidden = !showsMark
    collapsedMark.isAccessibilityElement = showsMark
  }

  /// Width the collapsed mark takes beside Send (mark, chevron and their padding).
  private var collapsedMarkWidth: CGFloat { collapsedMark.intrinsicContentSize.width }

  private func showsCollapsedMark(expanded: Bool) -> Bool {
    !expanded && composerOptions.agentAsset != nil
  }

  private static var agentMarkCache = BoundedCache<AgentMarkKey, UIImage>(limit: 64)

  private static func cachedAgentMark(asset: String, side: CGFloat, traits: UITraitCollection) -> UIImage? {
    let key = AgentMarkKey(
      asset: asset,
      sideTenths: Int((side * 10).rounded()),
      style: traits.userInterfaceStyle,
      contrast: traits.accessibilityContrast
    )
    if let cached = agentMarkCache[key] { return cached }
    guard let mark = UIImage(named: asset, in: .main, compatibleWith: traits) else { return nil }
    let rendered = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { _ in
      mark.withTintColor(.label.resolvedColor(with: traits)).draw(in: CGRect(x: 0, y: 0, width: side, height: side))
    }.withRenderingMode(.alwaysOriginal)
    agentMarkCache[key] = rendered
    return rendered
  }

  /// The collapsed face of the run-config chip: the agent mark alone, tinted like text.
  private func renderCollapsedMark() {
    guard let asset = composerOptions.agentAsset else {
      memo.collapsedMark.reset()
      if collapsedMark.configuration != nil { collapsedMark.configuration = nil }
      return
    }
    let key = ComposerMemoState.CollapsedMarkKey(
      asset: asset,
      style: traitCollection.userInterfaceStyle,
      contrast: traitCollection.accessibilityContrast,
      enabled: modelButton.isEnabled,
      label: modelButton.accessibilityLabel
    )
    if memo.collapsedMark.shouldUpdate(key) {
      guard let mark = Self.cachedAgentMark(asset: asset, side: 20, traits: traitCollection) else {
        memo.collapsedMark.reset()
        return
      }
      var configuration = UIButton.Configuration.plain()
      configuration.image = mark
      // The 44 pt target keeps its width but leans its padding leading, so the mark sits close
      // to the context ring and Send.
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 6)
      collapsedMark.configuration = configuration
      collapsedMark.isEnabled = modelButton.isEnabled
      collapsedMark.accessibilityLabel = modelButton.accessibilityLabel
    }
    collapsedMark.imageView?.alpha = movingAgentMark == nil ? 1 : 0
  }

  @objc private func openFromCollapsedMark() {
    // The card's run config is a sheet: open it straight from the mark, no keyboard first.
    if cardStyle, let onRunConfig {
      guard state.editable, modelButton.isEnabled || composerOptions.agentAsset != nil else { return }
      return onRunConfig()
    }
    guard state.editable, input.becomeFirstResponder() else { return }
    // Opening runs on the expansion's curve; the panel follows once the chip has landed.
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.28) { [weak self] in
      guard let self, self.composerExpanded, !self.composerOptions.models.isEmpty else { return }
      self.presentComposerOptions()
    }
  }
  private func updateComposerOptions() {
    let enabled = state.editable && !state.sending && pendingDraft == nil
    let permissions = composerOptions.permissions ?? []
    let hasRunConfig = cardStyle && onRunConfig != nil
      && (composerOptions.agentName?.isEmpty == false || composerOptions.agentAsset != nil)
    // Visibility flips on expand/collapse without rebuilding AttributedString or UIButton.Configuration.
    permissionButton.isHidden = !composerExpanded || permissions.isEmpty || cardStyle
    permissionButton.isEnabled = enabled
    modelButton.isHidden = !composerExpanded || (composerOptions.models.isEmpty && !hasRunConfig)
    modelButton.isEnabled = enabled
    let optionsKey = ComposerMemoState.OptionsKey(
      options: composerOptions,
      cardStyle: cardStyle,
      enabled: enabled,
      hasRunConfig: hasRunConfig,
      style: traitCollection.userInterfaceStyle,
      contrast: traitCollection.accessibilityContrast,
      contentSize: traitCollection.preferredContentSizeCategory,
      inputWidth: Int(input.bounds.width.rounded()),
      usageWidth: Int(usageWidth.constant.rounded()),
      warningWidth: Int(warningWidth.constant.rounded())
    )
    if memo.options.shouldUpdate(optionsKey) {
      if !cardStyle && !permissions.isEmpty {
        permissionButton.accessibilityValue = permissions.first { $0.id == composerOptions.permissionId }?.title
          ?? String(localized: "create.runConfig.notSet", bundle: .lody)
        permissionButton.menu = UIMenu(title: String(localized: "model.tab.permission", bundle: .lody), children: permissions.map { option in
          UIAction(title: option.title, subtitle: option.description, state: option.id == composerOptions.permissionId ? .on : .off) { [weak self] _ in
            guard let self, self.permissionButton.isEnabled,
              self.composerOptions.permissions?.contains(where: { $0.id == option.id }) == true else { return }
            self.composerOptions.permissionId = option.id
            self.updateComposerOptions()
            // Emit only the changed field so inherited model/effort are never overwritten or cleared.
            self.onComposerOptionChange?(["permissionId": option.id])
          }
        })
      } else if permissionButton.menu != nil {
        permissionButton.menu = nil
      }
      // Web's run-config chip: assistant mark, model · effort, and a fast bolt, in one line.
      let font = LodyTextStyle.subhead.uiFont
      let dot = NSAttributedString(string: "  ·  ", attributes: [.foregroundColor: UIColor.tertiaryLabel])
      let title = NSMutableAttributedString(string: composerOptions.modelTitle, attributes: [.foregroundColor: UIColor.label])
      if let effortLabel = composerOptions.chipEffortTitle {
        title.append(dot)
        title.append(NSAttributedString(string: effortLabel, attributes: [.foregroundColor: UIColor.label]))
      }
      var summary = title.string
      if cardStyle, let mode = composerOptions.permissions?.first(where: { $0.id == composerOptions.permissionId }) {
        summary += " · " + mode.title
        let icon: LodyIcon?
        var tint = LodyUIColor.textSecondary
        switch mode.id {
        case "agent", "default": icon = .permissionDefault
        case "read-only": icon = .eye
        case "acceptEdits": icon = .edit
        case "plan": icon = .permissionPlan
        case "agent-full-access", "danger-full-access", "dontAsk", "bypassPermissions", "yolo", "always-approve":
          icon = .permissionWarning
          tint = LodyUIColor.warningDefault
        case "auto", "agent-auto-review":
          icon = nil
          title.append(dot)
          title.append(NSAttributedString(
            string: String(localized: "runConfig.permissionMode.auto.label", bundle: .lody),
            attributes: [.foregroundColor: tint]))
        default: icon = nil
        }
        if let icon {
          let mark = NSTextAttachment()
          mark.image = icon.uiImage?.withTintColor(tint, renderingMode: .alwaysOriginal)
          mark.bounds = CGRect(x: 0, y: font.descender, width: font.lineHeight, height: font.lineHeight)
          title.append(dot)
          title.append(NSAttributedString(attachment: mark))
        }
      }
      if composerOptions.fast == true {
        let symbol = NSTextAttachment()
        symbol.image = UIImage(systemName: "bolt", withConfiguration: UIImage.SymbolConfiguration(pointSize: font.pointSize, weight: .medium))?
          .withTintColor(.lodyAccent, renderingMode: .alwaysOriginal)
        title.append(dot)
        title.append(NSAttributedString(attachment: symbol))
      }
      var agentImage: UIImage?
      if let emoji = composerOptions.roleEmoji, !emoji.isEmpty {
        // An Agent Role leads with its emoji instead of the assistant's mark (web's Role face).
        title.addAttribute(.font, value: font, range: NSRange(location: 0, length: title.length))
        title.setAttributedString(roleFace(emoji: emoji, name: composerOptions.roleName ?? "", rest: title, font: font))
        summary = [composerOptions.roleName ?? "", summary].filter { !$0.isEmpty }.joined(separator: " · ")
      } else if let asset = composerOptions.agentAsset {
        agentImage = Self.cachedAgentMark(asset: asset, side: font.lineHeight, traits: traitCollection)
      }
      title.addAttribute(.font, value: font, range: NSRange(location: 0, length: title.length))
      var configuration = UIButton.Configuration.plain()
      configuration.attributedTitle = AttributedString(title)
      configuration.image = agentImage
      configuration.imagePadding = 8
      configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
      configuration.baseForegroundColor = .label
      configuration.titleLineBreakMode = .byTruncatingTail
      modelButton.configuration = configuration
      modelButton.accessibilityLabel = String.localizedStringWithFormat(String(localized: "native.chat.composer.modelButton", bundle: .lody), String(describing: summary))
      modelButton.accessibilityValue = composerOptions.fast == true ? String(localized: "native.chat.composer.fast", bundle: .lody) + ": " + String(localized: "native.chat.composer.fastOn", bundle: .lody) : nil
    }
    modelButton.imageView?.alpha = movingAgentMark == nil ? 1 : 0
    optionsPopover?.render(composerOptions)
    if !modelButton.isEnabled { optionsPopover?.dismiss(animated: true) }
    renderCollapsedMark()
  }
  /// The chip with an Agent Role: emoji, the Role's name, then model · effort · mode in secondary
  /// ink — or, when that does not fit the chip's room, the emoji right before the model.
  private func roleFace(emoji: String, name: String, rest: NSAttributedString, font: UIFont) -> NSAttributedString {
    let glyph = NSAttributedString(string: emoji + "  ", attributes: [.font: font])
    let compact = NSMutableAttributedString(attributedString: glyph)
    compact.append(rest)
    guard !name.isEmpty else { return compact }
    let named = NSMutableAttributedString(attributedString: glyph)
    named.append(NSAttributedString(string: name, attributes: [.font: font, .foregroundColor: UIColor.label]))
    named.append(NSAttributedString(string: "   ", attributes: [.font: font]))
    let quiet = NSMutableAttributedString(attributedString: rest)
    quiet.enumerateAttribute(.foregroundColor, in: NSRange(location: 0, length: quiet.length)) { value, range, _ in
      // Model and effort recede; status colour (a warning mode) and the dots keep theirs.
      if (value as? UIColor) == UIColor.label { quiet.addAttribute(.foregroundColor, value: UIColor.secondaryLabel, range: range) }
    }
    named.append(quiet)
    // The chip shares the bottom row with +, the usage ring and Send (44 pt each) and its own insets.
    let room = input.bounds.width - 44 * 2 - 24 - usageWidth.constant - warningWidth.constant
    return room > 0 && named.size().width <= room ? named : compact
  }

#if !LODY_SHARE_EXTENSION
  private func renderUsage() {
    let usage = state.usage
    if let panel = usagePanel, panel.usage != usage { panel.dismiss(animated: false) }
    let key = ComposerMemoState.UsageKey(
      usage: usage,
      style: traitCollection.userInterfaceStyle,
      contrast: traitCollection.accessibilityContrast
    )
    guard memo.usage.shouldUpdate(key) else { return }
    let visible = usage?.visible == true
    usageButton.isHidden = !visible
    usageWidth.constant = 0
    guard let usage, visible else {
      usagePanel?.dismiss(animated: false)
      return
    }
    // Sized to its content (ring, gap, percentage, 2 pt each side) so the agent mark, the ring
    // and Send sit close together.
    let font = UIFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
    let title = "\(Int((usage.percentage ?? 0).rounded()))%"
    var config = UIButton.Configuration.plain()
    config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 2, bottom: 0, trailing: 2)
    config.imagePadding = 4
    config.baseForegroundColor = .secondaryLabel
    config.title = title
    config.image = ChatUsageRing.image(usage.percentage ?? 0)
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var result = incoming
      result.font = font
      return result
    }
    let titleWidth = (title as NSString).size(withAttributes: [.font: font]).width
    usageWidth.constant = ceil(ChatUsageRing.side + 4 + titleWidth + 4)
    if usage.isContextCompacting == true {
      config.title = nil
      config.image = nil
      config.showsActivityIndicator = true
    }
    usageButton.configuration = config
    usageButton.accessibilityLabel = usage.isContextCompacting == true ? ChatSessionUsage.text("compacting") : ChatSessionUsage.text("title")
    usageButton.accessibilityValue = ChatSessionUsage.used(usage.percentage ?? 0)
  }

  @objc func presentUsage() {
    guard let usage = state.usage, usage.visible, let controller = presenter(), usagePanel == nil else { return }
    let panel = ChatUsagePanel(usage: usage, now: usageNow)
    panel.modalPresentationStyle = .popover
    if let popover = panel.popoverPresentationController {
      popover.sourceView = usageButton
      popover.sourceRect = usageButton.bounds
      popover.permittedArrowDirections = .down
      popover.delegate = panel
    }
    usagePanel = panel
    controller.present(panel, animated: true)
  }
#endif

  @objc private func presentComposerOptions() {
    if cardStyle, let onRunConfig {
      guard modelButton.isEnabled else { return }
      return onRunConfig()
    }
    guard modelButton.isEnabled, let controller = presenter(), optionsPopover == nil else { return }
    let panel = ChatComposerModelPanel()
    panel.onModel = { [weak self] in self?.selectModel($0) }
    panel.onEffort = { [weak self] in self?.selectEffort($0) }
    panel.onFast = { [weak self] enabled in
      guard let self else { return }
      self.composerOptions.fast = enabled
      self.updateComposerOptions()
      // Emit only the changed field so inherited model/effort are never overwritten or cleared.
      self.onComposerOptionChange?(["fast": enabled])
    }
    panel.loadViewIfNeeded()
    panel.render(composerOptions)
    panel.modalPresentationStyle = .popover
    if let popover = panel.popoverPresentationController {
      popover.sourceView = modelButton
      popover.sourceRect = modelButton.bounds
      popover.permittedArrowDirections = .down
      popover.delegate = panel
    }
    optionsPopover = panel
    controller.present(panel, animated: true)
  }
  private func selectModel(_ id: String) {
    guard composerOptions.activeModelId != id else { return }
    composerOptions.displayModelId = nil
    composerOptions.displayEffort = nil
    composerOptions.modelId = id
    updateComposerOptions()
    onComposerOptionChange?(["modelId": id])
  }
  private func selectEffort(_ id: String) {
    guard composerOptions.activeEffort != id else { return }
    composerOptions.displayEffort = nil
    composerOptions.effort = id
    updateComposerOptions()
    onComposerOptionChange?(["effort": id])
  }
  func setMentionResult(_ json: String) {
    struct Result: Decodable { let id: String; var path: String?; var item: ChatMentionItem? }
    guard let data = json.data(using: .utf8), let result = try? JSONDecoder().decode(Result.self, from: data), result.id != mentionResultID else { return }
    mentionResultID = result.id
    mentionNeedsFocus = true
    mentionPanel.finishBrowse(path: result.path, selectedItem: result.item)
    focusAfterMentionPicker()
  }
  private func focusAfterMentionPicker() {
    let focus = { [weak self] in
      guard let self, self.window != nil else { return }
      self.mentionNeedsFocus = false
      self.input.becomeFirstResponder()
      self.updateComposer()
    }
    if let transition = presenter()?.transitionCoordinator {
      transition.animate(alongsideTransition: nil) { _ in focus() }
    } else { focus() }
  }
  @objc private func openMentions() { mentionPanel.open(input: input) }
  private static let collapseGrabberLabel = String(localized: "native.chat.composer.collapse", bundle: .lody)
  private static let expandGrabberLabel = String(localized: "native.chat.composer.expand", bundle: .lody)

  private func applyPromptSuggestionButtonStyle(compatibleWith traits: UITraitCollection? = nil) {
    var config = UIButton.Configuration.filled()
    config.cornerStyle = .capsule
    config.baseBackgroundColor = .secondarySystemFill
    config.baseForegroundColor = .label
    config.contentInsets = NSDirectionalEdgeInsets(top: 3, leading: 9, bottom: 3, trailing: 9)
    let font = UIFont.dynamic(of: 12, weight: .medium, compatibleWith: traits)
    var title = AttributedString(String(localized: "native.chat.composer.promptSuggestion.apply", bundle: .lody))
    title.font = font
    config.attributedTitle = title
    suggestionApplyButton.configuration = config
  }
  @objc func applyPromptSuggestion() {
    guard let suggestion = currentVisiblePromptSuggestion, state.editable else { return }
    input.text = suggestion
    try? input.editor.update { _ = try getRoot()?.selectEnd() }
    input.selectedRange = NSRange(location: (suggestion as NSString).length, length: 0)
    _ = input.becomeFirstResponder()
    UIImpactFeedbackGenerator(style: .light).impactOccurred()
    updateComposer()
    saveDraft()
  }
  func textViewDidChangeSelection(_ textView: UITextView) {
    let markedNow = textView.markedTextRange != nil
    guard activeMentionItems != nil || markedNow != hadMarkedTextForSuggestion else { return }
    updateComposer()
  }
  func textViewDidChange(_ textView: UITextView) {
    dictator.cancel()
    updateComposer()
    scheduleDraftSave()
  }
  func textViewDidBeginEditing(_ textView: UITextView) {
    onBeginEditing?()
    updateComposer()
  }
  func textViewDidEndEditing(_ textView: UITextView) {
    setFullScreen(false)
    updateComposer()
    saveDraft()
  }
  func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
    let action = #selector(ChatComposerInput.pastePlainText(_:))
    guard textView.canPerformAction(action, withSender: nil) else {
      return UIMenu(children: suggestedActions)
    }
    let plainText = UIAction(title: String(localized: "native.chat.composer.pastePlainText", bundle: .lody)) { [weak textView] _ in
      (textView as? ChatComposerInput)?.pastePlainText(nil)
    }
    return UIMenu(children: [plainText] + suggestedActions)
  }
  func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
    !relaying && (textView.text as NSString).length - range.length + (text as NSString).length <= 32000
  }
  /// Return never stops a running turn: with nothing to send, Send is Stop, and only a tap means it.
  private func submitFromKeyboard() {
    guard hasDraftText || !attachments.isEmpty || !quotes.isEmpty || (queueEdit?.keptAttachments.isEmpty == false) else { return }
    submit()
  }

  @objc private func submit() {
    guard send.isEnabled else { return }
    switch dictator.state {
    case .preparing, .listening:
      dictator.stop()
      return
    case .finishing:
      return
    case .idle where offersDictation:
      dictator.start()
      return
    case .idle:
      break
    }
    if let edit = queueEdit {
      if !quotes.isEmpty && quotesSupported?() != true {
        LodyToastOverlay.shared.show(message: ChatMessageQuote.upgradeMessage, kind: .warning)
        return
      }
      sendFeedback.impactOccurred(intensity: 0.85)
      if fullScreen { UIView.performWithoutAnimation { setFullScreen(false, animated: false) } }
      var payload: [String: Any] = [
        "cid": edit.cid,
        "id": edit.id,
        "text": input.markdown,
        "retainedIds": edit.keptAttachments.map(\.editId),
        "attachments": serializedAttachments,
      ]
      if !quotes.isEmpty { payload["quotes"] = quotes.map(\.json) }
      onQueueEditSave?(payload)
      return
    }
    if previewBeforeSubmit?() == true { return }
    if state.canStop == true && input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty && quotes.isEmpty {
      onStop?()
      return
    }
    // Never send quotes as plain text to a computer that cannot read them; keep the draft.
    if !quotes.isEmpty && quotesSupported?() != true {
      LodyToastOverlay.shared.show(message: ChatMessageQuote.upgradeMessage, kind: .warning)
      return
    }
    sendFeedback.impactOccurred(intensity: 0.85)
    if fullScreen { UIView.performWithoutAnimation { setFullScreen(false, animated: false) } }
    let id = UUID().uuidString.lowercased()
    var payload = messageDraftPayload()
    payload["id"] = id
    payload["queue"] = queuesSubmission
    payload["guide"] = guidesSubmission
    payload["startedAt"] = Date().timeIntervalSince1970 * 1000
    if relaying || prepareSend?(payload) == true { return }
    commitSend(payload)
    onSend?(payload)
  }

  /// The creation host publishes once; the adopted composer starts the visual send later.
  func commitSend(_ payload: [String: Any]) {
    guard let id = payload["id"] as? String else { return }
    let queued = payload["queue"] as? Bool == true
    let guiding = payload["guide"] as? Bool == true
    let body = input.text ?? ""
    relaying = false
    if !queued && sendHandoff {
      if !body.isEmpty { ChatSendHandoff.begin(id: id, source: input, straight: guiding) }
      ChatSendHandoff.beginAttachments(id: id, attachments: attachments, source: attachmentBar)
    }
    LodyToastOverlay.shared.dismiss()
    input.serializedState.map { sentStates[id] = $0 }
    takeDraft()
    saveDraft()
    pendingSendID = id
    // A pushed creation page disappears with its keyboard. Ending editing earlier
    // lowers the form before its destination can receive the flying message.
    if dismissesKeyboardOnSend && input.isFirstResponder { input.resignFirstResponder() }
    updateComposer()
  }
  @objc private func restoreFailedDraft() {
    guard let failed = failedDraft else { return }
    let restored = input.text.isEmpty && sentStates[failed.id].map { input.restore(state: $0) } == true
    if !restored { input.appendParagraphs(failed.text) }
    for item in failed.attachments where !attachments.contains(where: { $0.id == item.id }) {
      guard let url = URL(string: item.uri), url.isFileURL else { continue }
      attachments.append(ChatAttachment(id: item.id, name: item.name, url: url, isImage: item.kind == "image"))
    }
    for quote in failed.quotes ?? [] where !quotes.contains(where: { $0.id == quote.id }) { quotes.append(quote) }
    restoredSendID = failed.id
    failedDraft = nil
    updateComposer()
    saveDraft()
  }
}

/// The stored form of a composer draft: `{v, lexical, references, quotes}`, or plain text.
enum ChatDraftEnvelope {
  static func joined(_ drafts: [String]) -> String {
    let drafts = drafts.filter { !$0.isEmpty }
    guard drafts.count > 1 else { return drafts.first ?? "" }
    var root: [String: Any] = ["type": "root", "version": 1, "direction": NSNull(), "format": "", "indent": 0]
    var children: [Any] = [], references: [String: Any] = [:], quotes: [Any] = []
    for draft in drafts {
      let object = (try? JSONSerialization.jsonObject(with: Data(draft.utf8))) as? [String: Any]
      let envelope = object?["v"] as? Int == 1 ? object : nil
      let saved = (envelope?["lexical"] as? [String: Any])?["root"] as? [String: Any]
      let plain = envelope == nil ? draft : envelope?["text"] as? String ?? ""
      let added: [Any] = saved?["children"] as? [Any]
        ?? (plain.isEmpty ? [] : plain.components(separatedBy: "\n").map { paragraph($0) as Any })
      if let saved { root.merge(saved) { _, new in new } }
      if !children.isEmpty, !added.isEmpty { children += [paragraph("")] }
      children += added
      references.merge(envelope?["references"] as? [String: Any] ?? [:]) { _, new in new }
      quotes += envelope?["quotes"] as? [Any] ?? []
    }
    var result: [String: Any] = ["v": 1]
    if !children.isEmpty {
      root["children"] = children
      result["lexical"] = ["root": root]
    }
    if !references.isEmpty { result["references"] = references }
    if !quotes.isEmpty { result["quotes"] = quotes }
    guard let data = try? JSONSerialization.data(withJSONObject: result) else { return drafts.joined(separator: "\n\n") }
    return String(decoding: data, as: UTF8.self)
  }

  private static func paragraph(_ line: String) -> [String: Any] {
    let text: [String: Any] = [
      "type": "text", "version": 1, "text": line, "mode": "normal", "format": 0, "detail": 0, "style": "",
    ]
    let children: [[String: Any]] = line.isEmpty ? [] : [text]
    return ["type": "paragraph", "version": 1, "direction": NSNull(), "format": "", "indent": 0, "children": children]
  }
}
