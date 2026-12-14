import ChatKit
import UIKit

let toolParagraph = NSMutableParagraphStyle()
toolParagraph.lineBreakMode = .byTruncatingTail
toolParagraph.minimumLineHeight = 18
toolParagraph.maximumLineHeight = 18
let toolText = CKTextView(frame: CGRect(x: 0, y: 0, width: 180, height: 30))
toolText.setText(NSAttributedString(string: String(repeating: "cat packages/components/source.ts; ", count: 30), attributes: [.font: UIFont.systemFont(ofSize: 15), .paragraphStyle: toolParagraph]))
precondition(toolText.sizeThatFits(CGSize(width: 180, height: 10000)).height <= 20, "Long tool commands truncate to one line")
print("Tool command single-line rendering passed")

let mentionText = "#30 @src/app.ts @\"folder/my file.swift\" use /review [Skill Path](/skills/review/SKILL.md)"
let mentionSource = NSAttributedString(string: mentionText, attributes: [.font: UIFont.systemFont(ofSize: 17)])
let richMentions = ChatUserMentions.decorate(mentionSource, repository: "Innei/lody-ios", traits: .current)
precondition(mentionSource.string == mentionText, "Decorating must not change the stored or copied prompt")
precondition(richMentions.string.contains("$review") && !richMentions.string.contains("[Skill Path]"))
let mentionView = CKTextView(frame: CGRect(x: 0, y: 0, width: 180, height: 400))
mentionView.setText(richMentions)
var mentionOpened = ""
mentionView.onLink = { mentionOpened = $0 }
precondition(mentionView.link(at: CGPoint(x: 5, y: 12)) == "https://github.com/Innei/lody-ios/issues/30")
precondition(mentionView.linkActions.map(\.name) == ["#30", "@src/app.ts", "@folder/my file.swift", "$review"])
precondition(mentionView.linkActions.last!.actionHandler!(mentionView.linkActions.last!))
precondition(mentionOpened == "/skills/review/SKILL.md", "The skill must open its file, not execute an instruction")
mentionView.linkHitHeight = 0
precondition(mentionView.link(at: CGPoint(x: 5, y: 12)) == nil, "Faded or collapsed text must not intercept touches")
let literal = "`#30 @src/app.ts` `` @src/app.ts #30 `` ```\n@src/app.ts\n#30\n``` https://example.org/#30 someone@example.org \\#30 \\@src/app.ts @session:id @role:id"
let unchanged = ChatUserMentions.decorate(NSAttributedString(string: literal), repository: "Innei/lody-ios", traits: .current)
precondition(unchanged.string == literal, "Code, URLs, emails, escaped text and other mention types stay literal")
let localNumber = ChatUserMentions.decorate(NSAttributedString(string: "#30"), repository: "", traits: .current)
precondition(localNumber.string == "#30", "A number cannot link to a repository outside this session")
let punctuation = ChatUserMentions.decorate(NSAttributedString(string: "@file.swift, then @Dockerfile."), repository: "", traits: .current)
precondition(punctuation.string.replacingOccurrences(of: "\u{FFFC}\u{00a0}", with: "") == "@file.swift, then @Dockerfile.", "Reference styling preserves adjacent punctuation")
let longPath = "@src/" + String(repeating: "long-segment/", count: 12) + "View.swift"
mentionView.setText(ChatUserMentions.decorate(NSAttributedString(string: longPath, attributes: [.font: UIFont.systemFont(ofSize: 17)]), repository: "", traits: .current))
let mentionSize = mentionView.sizeThatFits(CGSize(width: 180, height: 1000))
precondition(mentionSize.width <= 181 && mentionSize.height > 44, "Long file references wrap within the message width")
print("User mentions: rich labels, file and GitHub targets, VoiceOver actions, wrapping and literal-text boundaries passed")
let quoted = "Intro\n\nfirst passage\n\nfirst comment\n\nsecond passage\n\nthird passage\n\nlast comment"
func quoteReference(_ passage: String) -> ChatTextReference {
  let range = (quoted as NSString).range(of: passage)
  return ChatTextReference(start: range.location, end: NSMaxRange(range), kind: "message_quote", target: nil, quote: passage)
}
let quoteBlocks = ChatUserMentions.decorate(NSAttributedString(string: quoted),
  references: ["first passage", "second passage", "third passage"].map(quoteReference), repository: "", traits: .current)
precondition(quoteBlocks.string == "Intro\n\nfirst passage\nfirst comment\n\nsecond passage\n\nthird passage\nlast comment",
  "A comment sits directly under its quote; separate blocks keep the blank line between them")
print("Message quotes: comments attach to their quote, blocks stay separated passed")
func quoteViewerLayout(_ snapshot: String) -> (block: CGRect, text: CGRect, sheet: CGRect) {
  let viewer = ChatQuoteViewerController(snapshot: snapshot)
  viewer.view.frame = CGRect(x: 0, y: 0, width: 390, height: 700)
  viewer.view.layoutIfNeeded()
  func find(_ view: UIView) -> UITextView? {
    if let text = view as? UITextView, text.accessibilityIdentifier == "quote-snapshot" { return text }
    return view.subviews.lazy.compactMap(find).first
  }
  let text = find(viewer.view)!
  return (text.superview!.convert(text.superview!.bounds, to: viewer.view), text.convert(text.bounds, to: viewer.view), viewer.view.bounds)
}
let shortQuote = quoteViewerLayout("A short quoted passage")
precondition(shortQuote.block.height == shortQuote.text.height && shortQuote.block.height < 100,
  "The viewer's quote bar spans only the quoted text, not the sheet")
let longQuote = quoteViewerLayout(Array(repeating: "A long quoted line", count: 200).joined(separator: "\n"))
precondition(longQuote.block.height > longQuote.sheet.height, "A long quote keeps its full height and scrolls inside the viewer")
print("Quote viewer: the bar fits the quoted text and long quotes scroll passed")

struct LodyListRow {
  var parent = false
  var imageTint = ""
  var unread = false
}

// A partially offscreen text view must retain every line when scrolling exposes it.
let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
let view = CKTextView(frame: CGRect(x: 0, y: 350, width: 350, height: 600))
window.addSubview(view)
view.setText(NSAttributedString(string: (1...20).map { "Line \($0): scrolling keeps this content" }.joined(separator: "\n"), attributes: [.font: UIFont.systemFont(ofSize: 17), .foregroundColor: UIColor.black]))
@MainActor func draw() -> Data {
  UIGraphicsImageRenderer(size: view.bounds.size).image { context in
    UIColor.white.setFill()
    context.fill(view.bounds)
    view.draw(view.bounds)
  }.pngData()!
}
let initiallyClipped = draw()
view.frame.origin.y = 0
let exposedByScrolling = draw()
precondition(initiallyClipped == exposedByScrolling, "Text drawing must not depend on the current scroll position")
print("Chat render: offscreen lines remain drawn across scrolling")

let shineView = CKTextView(frame: CGRect(x: 0, y: 0, width: 200, height: 20))
window.addSubview(shineView)
shineView.setText(NSAttributedString(string: "正在处理", attributes: [
  .font: UIFont.systemFont(ofSize: 13),
  .foregroundColor: UIColor.systemBlue,
]))
@MainActor func shineSnapshot() -> Data {
  UIGraphicsImageRenderer(size: shineView.bounds.size).image { context in
    UIColor.white.setFill()
    context.fill(shineView.bounds)
    shineView.draw(shineView.bounds)
  }.pngData()!
}
shineView.setShine(false)
let rest = shineSnapshot()
shineView.setShine(true)
// Sample a full cycle: its offscreen phase can legitimately match resting text.
let frames = (0..<10).map { _ in
  Thread.sleep(forTimeInterval: 0.16)
  return shineSnapshot()
}
if !UIAccessibility.isReduceMotionEnabled {
  precondition(frames.contains { $0 != rest }, "Shine must change glyph brightness")
  precondition(Set(frames).count > 1, "Shine must travel across glyphs")
}
shineView.setShine(false)
let still = shineSnapshot()
Thread.sleep(forTimeInterval: 0.4)
precondition(still == shineSnapshot(), "Completed process text must stay still")
print("Chat render: process shine travels across running glyphs")

let durationRow = ChatRow(
  id: "turn:duration",
  entryID: "reply",
  kind: "duration",
  text: "Processing for " + ChatWorkDuration.label(3_000),
  running: true,
  workDurationMs: 3_000
)
precondition(!durationRow.shines, "The duration label must stay static")
precondition(ChatReadingColumn.cellMargin == 16, "Chat rows must use the 16 pt reading margin")

let railTraits = window.traitCollection
let processRow = ChatRow(
  id: "done:duration",
  entryID: "done",
  kind: "duration",
  text: "Processed for " + ChatWorkDuration.label(64_000),
  actionable: true,
  workDurationMs: 64_000,
  detail: "Ran 2 commands · Read 3 files",
  treeDown: true
)
let processHeight = ChatCell.processHeight(for: processRow, width: 358, traits: railTraits)
precondition(processHeight >= LodyDesign.Rail.primaryHeight, "A two-line process row must be at least 52 pt, got \(processHeight)")
let processCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 358, height: processHeight))
window.addSubview(processCell)
processCell.configure(processRow, text: NSAttributedString(string: processRow.text))
processCell.layoutIfNeeded()
let railCenter = LodyDesign.Rail.center - ChatReadingColumn.cellMargin
let railText = LodyDesign.Rail.text - ChatReadingColumn.cellMargin
precondition(processCell.processGlyph.isHidden, "A finished process must hide the done glyph")
precondition(processCell.processTitle.frame.minX == 0, "A completed process without a glyph starts at the text edge")
precondition(processCell.label.isHidden && processCell.numericText.isHidden, "The rail row replaces the plain duration label")
precondition(processCell.processDetail.text == processRow.detail && processCell.processDetail.numberOfLines == 1,
  "Line two must show the process summary on one line")
precondition(processCell.processDetail.frame.minY >= processCell.processTitle.frame.maxY - 0.5,
  "Line two must sit below line one")
precondition(processCell.processDetail.frame.minX == processCell.processTitle.frame.minX, "Both lines share the text column")
let titleText = processCell.processTitle.attributedText!
let titleFont = titleText.attribute(.font, at: 0, effectiveRange: nil) as! UIFont
let titleWeight = (titleFont.fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any])?[.weight] as? CGFloat ?? 0
let titleSize = LodyDesign.mono(12, compatibleWith: processCell.traitCollection).pointSize
precondition(abs(titleFont.pointSize - titleSize) < 0.1 && abs(titleWeight) < 0.01
  && titleFont.fontDescriptor.symbolicTraits.contains(.traitMonoSpace),
  "The whole process title uses regular 12 pt mono")
let durationLabel = ChatWorkDuration.label(64_000)
let durationRange = (titleText.string as NSString).range(of: durationLabel, options: .backwards)
precondition(durationRange.location != NSNotFound, "Line one must carry the duration")
let durationRunFont = titleText.attribute(.font, at: durationRange.location, effectiveRange: nil) as! UIFont
precondition(durationRunFont.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) && abs(durationRunFont.pointSize - LodyDesign.mono(12, compatibleWith: processCell.traitCollection).pointSize) < 0.1,
  "The duration uses 12 pt mono")
precondition(!processCell.processChevron.isHidden && processCell.processChevron.frame.maxX <= 358,
  "An actionable process row shows a trailing chevron")
let titleWidth = ceil(titleText.boundingRect(with: CGSize(width: processCell.processTitle.bounds.width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).width)
precondition(abs(processCell.processChevron.frame.minX - min(342, processCell.processTitle.frame.minX + titleWidth + 2)) < 1,
  "The chevron follows the title rather than the row edge: \(processCell.processChevron.frame) title \(processCell.processTitle.frame), measured \(titleWidth)")
let separatorColor = UIColor.separator.resolvedColor(with: processCell.traitCollection).cgColor
precondition(!processCell.contentView.subviews.contains {
  !$0.isHidden && $0.backgroundColor?.resolvedColor(with: processCell.traitCollection).cgColor == separatorColor
}, "The process row draws no hairline")
precondition(processCell.processTree.path == nil, "A completed process without a glyph has no rail trunk")
precondition(processCell.accessibilityLabel == processRow.text + ", " + processRow.detail,
  "VoiceOver reads both process lines")

let liveHeight = ChatCell.processHeight(for: durationRow, width: 358, traits: railTraits)
precondition(liveHeight >= 44 && liveHeight < processHeight, "A one-line process row stays one line tall")
let liveCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 358, height: liveHeight))
window.addSubview(liveCell)
liveCell.configure(durationRow, text: NSAttributedString(string: durationRow.text))
liveCell.layoutIfNeeded()
precondition(liveCell.processGlyph.isHidden, "A running duration has no loading glyph")
precondition(liveCell.processTitle.frame.minX == 0, "Running duration aligns with message text")
precondition(liveCell.processChevron.isHidden, "A process row that cannot open hides the chevron")
precondition(liveCell.processDetail.isHidden, "A process row without a summary hides line two")
precondition(liveCell.processTree.path == nil, "A process row without sub-agents draws no trunk")
precondition(abs(liveCell.processTitle.frame.maxY - (liveHeight - ChatRowPadding.durationTextBottom)) < 1,
  "Process text sits low: clear of the message above, close to the reply below")
var waitingRow = processRow
waitingRow.attention = true
liveCell.configure(waitingRow, text: NSAttributedString(string: waitingRow.text))
precondition(liveCell.processGlyph.kind == .attention, "A process that needs attention draws the attention glyph")
for style in [UIUserInterfaceStyle.light, .dark] {
  for category in [UIContentSizeCategory.large, .accessibilityLarge] {
    let traits = UITraitCollection(traitsFrom: [UITraitCollection(userInterfaceStyle: style), UITraitCollection(preferredContentSizeCategory: category)])
    for row in [processRow, durationRow, waitingRow] {
      let title = ChatCell.processTitle(row, traits: traits)
      title.enumerateAttributes(in: NSRange(location: 0, length: title.length)) { attributes, _, _ in
        let font = attributes[.font] as! UIFont
        precondition(font == LodyDesign.mono(12, compatibleWith: traits), "Every status and duration run uses the same regular mono face")
        let color = attributes[.foregroundColor] as! UIColor
        precondition(color.resolvedColor(with: traits) == UIColor.lodySecondary.resolvedColor(with: traits))
      }
      let cell = ChatCell(frame: CGRect(x: 0, y: 0, width: 358, height: ChatCell.processHeight(for: row, width: 358, traits: traits)))
      window.addSubview(cell)
      if #available(iOS 17.0, *) { cell.traitOverrides.preferredContentSizeCategory = category }
      cell.overrideUserInterfaceStyle = style
      cell.configure(row, text: title)
      cell.setNeedsLayout()
      cell.layoutIfNeeded()
      precondition(cell.processTitle.frame.height == ceil(LodyDesign.mono(12, compatibleWith: cell.traitCollection).lineHeight),
        "Process layout measures the same font it renders")
    }
  }
}
print("Chat render: process rows draw the rail glyph, two lines, chevron and sub-agent trunk")

let answerRow = ChatRow(id: "reply:answer", entryID: "reply", kind: "text", text: "计时完成。")
precondition(
  ChatRowPadding.top(kind: "text", previousKind: "duration") == ChatRowPadding.textBelowDuration,
  "Body copy right under the process row keeps the ordinary inset"
)
precondition(
  ChatCell.rowExtra(for: answerRow, previousKind: "duration")
    == ChatRowPadding.textBelowDuration + ChatRowPadding.content,
  "A text row after duration must grow by that inset, not the 44 pt button floor"
)
precondition(
  ChatCell.rowExtra(for: answerRow, previousKind: "summary") == ChatRowPadding.content * 2,
  "Ordinary body copy keeps the compact text padding"
)
print("Chat render: text below the duration rule uses a paragraph inset")

func resolved(_ color: UIColor?, traits: UITraitCollection) -> CGColor? {
  color?.resolvedColor(with: traits).cgColor
}

let thoughtRow = ChatRow(
  id: "reply:thought",
  entryID: "reply",
  kind: "thought",
  text: "思考过程",
  symbol: "brain"
)
let thoughtCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
window.addSubview(thoughtCell)
thoughtCell.configure(thoughtRow, text: NSAttributedString(string: thoughtRow.text, attributes: [
  .font: UIFont.systemFont(ofSize: 15),
]))
thoughtCell.layoutIfNeeded()
precondition(thoughtCell.icon.frame.minX >= 2, "Thought icon must inset from the clipped leading edge")
precondition(thoughtCell.icon.frame.width >= 20, "Thought icon slot must fit the brain symbol")
precondition(thoughtCell.icon.frame.maxX <= ChatCell.leading(thoughtRow),
  "Thought icon must stay inside the reserved leading gutter")
precondition((thoughtCell.icon.image?.size.width ?? .greatestFiniteMagnitude) <= thoughtCell.icon.bounds.width,
  "Thought icon must not overflow its slot")
let toolRow = ChatRow(
  id: "reply:read",
  entryID: "reply",
  kind: "tool_call",
  text: "读取文件",
  symbol: "doc.text.magnifyingglass"
)
let toolCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
window.addSubview(toolCell)
toolCell.configure(toolRow, text: NSAttributedString(string: toolRow.text, attributes: [
  .font: UIFont.systemFont(ofSize: 13),
]))
toolCell.layoutIfNeeded()
let thoughtWidth = thoughtCell.icon.image?.size.width ?? .greatestFiniteMagnitude
let toolWidth = toolCell.icon.image?.size.width ?? 0
precondition(abs(thoughtWidth - toolWidth) <= 2,
  "Thought and tool icons must share the same optical size, thought=\(thoughtWidth) tool=\(toolWidth)")
print("Chat render: thought icon stays inside the leading gutter")

let runningToolRow = ChatRow(
  id: "reply:running-read",
  entryID: "reply",
  kind: "tool_call",
  text: "正在读取文件",
  symbol: "doc.text.magnifyingglass",
  running: true
)
let runningToolCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
window.addSubview(runningToolCell)
runningToolCell.configure(runningToolRow, text: NSAttributedString(string: runningToolRow.text, attributes: [
  .font: UIFont.systemFont(ofSize: 13),
  .foregroundColor: UIColor.secondaryLabel,
]))
runningToolCell.layoutIfNeeded()
precondition(runningToolRow.shines, "A running process detail must shine")
precondition(
  !runningToolCell.contentView.subviews.contains { $0 is UIActivityIndicatorView },
  "A running process detail must not retain the old spinner"
)
precondition(
  ChatCell.textWidth(runningToolRow, width: 320) == 320 - ChatCell.leading(runningToolRow),
  "Process text must reclaim the trailing spinner slot"
)
print("Chat render: process details replace spinners with traveling text shine")

func summaryRow(running: Bool, attention: Bool) -> ChatRow {
  ChatRow(
    id: "reply:process",
    entryID: "reply",
    kind: "summary",
    text: "执行过程",
    symbol: ChatProcessSummary.mark(attention: attention),
    actionable: true,
    running: running,
    attention: attention
  )
}

func summaryCell(for row: ChatRow) -> ChatCell {
  let cell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
  window.addSubview(cell)
  cell.configure(row, text: NSAttributedString(string: row.text, attributes: [
    .font: UIFont.systemFont(ofSize: 13),
  ]))
  cell.layoutIfNeeded()
  return cell
}

let runningSummary = summaryCell(for: summaryRow(running: true, attention: false))
let doneSummary = summaryCell(for: summaryRow(running: false, attention: false))
let failedSummary = summaryCell(for: summaryRow(running: false, attention: true))
let failedLiveSummary = summaryCell(for: summaryRow(running: true, attention: true))
let traits = runningSummary.traitCollection
precondition(runningSummary.icon.image == nil && doneSummary.icon.image == nil, "A healthy process shows no pip")
precondition(ChatCell.leading(doneSummary.row!) == 0, "Without a pip the summary starts at the text edge")
precondition(resolved(failedSummary.icon.tintColor, traits: traits) == resolved(.secondaryLabel, traits: traits),
  "A process waiting on permission has a neutral mark (no orange in a conversation)")
precondition(runningSummary.row!.shines, "A live process pip must shine")
precondition(!doneSummary.row!.shines, "A finished process must not shine")
precondition(failedLiveSummary.row!.shines, "A live process with a failed tool must keep the shine")
precondition(failedLiveSummary.row!.symbol == "exclamationmark.triangle.fill",
  "A live process with a failed tool must use a warning mark")
precondition(failedSummary.row!.symbol == "exclamationmark.triangle.fill",
  "A failed process must use a warning mark")
precondition(runningSummary.row!.symbol.isEmpty, "A healthy live process carries no pip")
let warnMark = UIImage(
  systemName: "exclamationmark.triangle.fill",
  withConfiguration: ChatCell.iconSymbolConfiguration(for: failedLiveSummary.row!)
)
precondition(
  failedLiveSummary.icon.image?.pngData() == warnMark?.pngData(),
  "The leading mark must draw the warning symbol, not the pip"
)
precondition(resolved(failedLiveSummary.icon.tintColor, traits: traits) == resolved(.secondaryLabel, traits: traits),
  "The warning mark stays neutral")

precondition((failedLiveSummary.icon.image?.size.width ?? .greatestFiniteMagnitude) < (thoughtCell.icon.image?.size.width ?? 0),
  "The warning mark must stay in the process pip scale")
precondition(ChatCell.leading(failedSummary.row!) == railText, "A summary with a mark starts at the rail text column")
precondition(abs(failedSummary.icon.frame.midX - railCenter) < 0.5, "The summary mark must sit on the rail center")
precondition(failedSummary.icon.frame.width == 8, "The process mark slot stays 8 points")
precondition(abs(doneSummary.icon.frame.midY - doneSummary.label.frame.midY) <= 0.5,
  "The process pip must sit on the text baseline")
precondition(doneSummary.label.frame.minX == 0, "A summary without a mark starts at the text edge")
precondition(!doneSummary.processChevron.isHidden && doneSummary.processChevron.frame.minX > doneSummary.label.frame.minX,
  "Summary rows open the activity through a trailing chevron")
precondition(ChatCell.messageFont(for: doneSummary.row!, compatibleWith: traits).pointSize == 12.5 * UIFont.dynamicScale(compatibleWith: traits),
  "Summary rows use 12.5 pt text")

let wrappedSummary = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 80))
window.addSubview(wrappedSummary)
wrappedSummary.configure(
  summaryRow(running: false, attention: false),
  text: NSAttributedString(
    string: "思考过程 · 调用了 2 个命令 · 阅读了 2 个文件 · 编辑了 2 个文件 · 进行了 1 次搜索",
    attributes: [.font: UIFont.systemFont(ofSize: 13)]
  )
)
wrappedSummary.layoutIfNeeded()
let wrappedLines = wrappedSummary.label.lineAdvances(width: wrappedSummary.label.bounds.width)
precondition(wrappedLines.count > 1, "The wrapped process title fixture must occupy more than one line")
let firstLineCenter = wrappedSummary.label.frame.minY + wrappedLines[0] / 2
precondition(
  abs(wrappedSummary.icon.frame.midY - firstLineCenter) <= 0.5,
  "The process pip must sit on the first line of wrapped text"
)
precondition(
  abs(wrappedSummary.icon.frame.midY - wrappedSummary.label.frame.midY) > 0.5,
  "The process pip must not center on the whole wrapped block"
)

precondition(
  !runningSummary.icon.lastReplaceAnimated && !failedLiveSummary.icon.lastReplaceAnimated,
  "The first process mark must appear without a replace transition"
)
let markSwap = summaryCell(for: summaryRow(running: true, attention: false))
precondition(!markSwap.icon.lastReplaceAnimated, "A newly bound process pip must not animate in")
let warningSwap = summaryRow(running: true, attention: true)
let warningSwapText = NSAttributedString(string: warningSwap.text, attributes: [
  .font: UIFont.systemFont(ofSize: 13),
])
markSwap.configure(warningSwap, text: warningSwapText)
markSwap.layoutIfNeeded()
// A healthy summary has no image to replace; adding attention must show the mark.
markSwap.configure(warningSwap, text: warningSwapText)
precondition(
  markSwap.icon.image?.pngData() == warnMark?.pngData(),
  "The leading mark must finish on the warning symbol"
)
precondition(
  resolved(markSwap.icon.tintColor, traits: traits) == resolved(.secondaryLabel, traits: traits),
  "The animated warning mark stays neutral"
)
let reusedMark = summaryCell(for: summaryRow(running: true, attention: false))
reusedMark.prepareForReuse()
reusedMark.configure(warningSwap, text: warningSwapText)
reusedMark.layoutIfNeeded()
precondition(!reusedMark.icon.lastReplaceAnimated, "Reuse must not play the pip-to-warning transition")
precondition(
  reusedMark.icon.image?.pngData() == warnMark?.pngData(),
  "Reuse must still draw the warning symbol"
)
print("Chat render: process status pip uses running, done and attention colors")

func glyphWidth(_ font: UIFont, _ text: String) -> CGFloat {
  (text as NSString).size(withAttributes: [.font: font]).width
}

let durationFont = ChatCell.messageFont(for: durationRow, compatibleWith: traits)
let summaryFont = ChatCell.messageFont(for: doneSummary.row!, compatibleWith: traits)
let userFont = ChatCell.messageFont(
  for: ChatRow(id: "user", entryID: "user", kind: "user", text: "hi"),
  compatibleWith: traits
)
precondition(glyphWidth(durationFont, "1") == glyphWidth(durationFont, "8"),
  "Duration digits must keep a fixed width")
precondition(glyphWidth(durationFont, "0") == glyphWidth(durationFont, "8"),
  "Duration digits must keep a fixed width")
precondition(glyphWidth(summaryFont, "1") == glyphWidth(summaryFont, "8"),
  "Process-count digits must keep a fixed width")
precondition(glyphWidth(userFont, "1") < glyphWidth(userFont, "8"),
  "User messages keep proportional digits")
print("Chat render: duration and process counts use tabular digits")

// A long message shows six measured lines without discarding text.
let longBody = (1...18).map { "Line \($0): a complete message remains available after sending." }.joined(separator: "\n")
let longRow = ChatRow(id: "long:user", entryID: "long", kind: "user", text: longBody)
let longCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 350, height: 164))
window.addSubview(longCell)
longCell.configure(longRow, text: NSAttributedString(string: longBody, attributes: [.font: UIFont.systemFont(ofSize: 17)]))
longCell.layoutIfNeeded()
let sixLineHeight = ceil(longCell.label.lineAdvances(width: longCell.label.bounds.width).prefix(6).reduce(0, +))
precondition(abs(longCell.label.bounds.height - sixLineHeight) < 1,
  "Collapsed messages show exactly six measured lines above the disclosure")
precondition(longCell.label.attributedTextValue.string == longBody && longCell.expandable,
  "Folding must preserve all text for expansion and copying")
longCell.expanded = true
longCell.setNeedsLayout()
longCell.layoutIfNeeded()
precondition(longCell.messageContent.bounds.height > 140 && longCell.label.layer.mask == nil,
  "Expanding must expose the complete message")
precondition(longCell.messageContent.disclosure.bounds.height >= 44,
  "Expanded messages must keep an accessible collapse target")
longCell.expanded = false
let narrowBody = Array(repeating: "x", count: 20).joined(separator: "\n")
longCell.configure(ChatRow(id: "narrow:user", entryID: "narrow", kind: "user", text: narrowBody),
  text: NSAttributedString(string: narrowBody, attributes: [.font: UIFont.systemFont(ofSize: 17)]))
longCell.layoutIfNeeded()
precondition(longCell.messageContent.disclosure.bounds.width >= longCell.messageContent.disclosure.intrinsicContentSize.width,
  "A narrow multiline message must still have room for its expansion affordance")
longCell.configure(ChatRow(id: "short:user", entryID: "short", kind: "user", text: "hello"),
  text: NSAttributedString(string: "hello", attributes: [.font: UIFont.systemFont(ofSize: 17)]))
longCell.layoutIfNeeded()
precondition(longCell.messageContent.bounds.height < 68 && !longCell.expandable && longCell.label.layer.mask == nil,
  "Reusing a folded cell for a short message must restore its natural height and clear the mask")
// The boundary follows laid-out lines even at larger accessibility sizes.
for pointSize: CGFloat in [17, 28] {
  for count in [6, 7] {
    let body = Array(repeating: "Line", count: count).joined(separator: "\n")
    longCell.configure(ChatRow(id: "boundary:user", entryID: "boundary", kind: "user", text: body),
      text: NSAttributedString(string: body, attributes: [.font: UIFont.systemFont(ofSize: pointSize)]))
    longCell.layoutIfNeeded()
    precondition(longCell.expandable == (count > 6), "Only messages exceeding six lines fold")
    let expected = ceil(longCell.label.lineAdvances(width: longCell.label.bounds.width).prefix(6).reduce(0, +))
    precondition(abs(longCell.label.bounds.height - expected) < 1, "Six lines remain visible at larger font sizes")
  }
}
print("Chat send: six-line boundary, complete expansion, accessible collapse and short-message reuse passed")

let retryCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
retryCell.configure(ChatRow(id: "failed:pending", entryID: "failed", kind: "pending", text: "Retry", actionable: true), text: NSAttributedString(string: "Retry"))
retryCell.layoutIfNeeded()
var activatedRetry = false
retryCell.onActivate = { activatedRetry = true }
precondition(retryCell.accessibilityActivate() && activatedRetry, "Accessible status rows must invoke their retry/reconnect action")
print("Chat render: accessible status actions remain available with expandable messages")

let metaFont = UIFont.preferredFont(forTextStyle: .footnote)
let providerMark = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in
  UIColor.black.setFill()
  UIRectFill(CGRect(x: 0, y: 0, width: 24, height: 24))
}.withRenderingMode(.alwaysTemplate)
let marked = ChatMetaCell.attributedText("GPT-5.6 Sol · High", image: providerMark, font: metaFont)
var metaAttachment: NSTextAttachment?
marked.enumerateAttribute(.attachment, in: NSRange(location: 0, length: marked.length)) { value, _, _ in
  if let attachment = value as? NSTextAttachment { metaAttachment = attachment }
}
precondition(metaAttachment != nil, "A known provider mark sits on the model line")
let markSize = metaFont.pointSize - 2
precondition(abs((metaAttachment?.bounds.height ?? 0) - markSize) < 0.01, "The mark is 2 pt smaller than the meta type")
precondition(
  abs((metaAttachment?.bounds.minY ?? 0) - (metaFont.capHeight - markSize) / 2) < 0.01,
  "The mark centers on the cap height so it does not sit flush with the type"
)
precondition(
  marked.string.replacingOccurrences(of: "\u{FFFC}", with: "").trimmingCharacters(in: .whitespaces) == "GPT-5.6 Sol · High"
)
let unmarked = ChatMetaCell.attributedText("id-only", image: nil, font: metaFont)
var unmarkedAttachment = false
unmarked.enumerateAttribute(.attachment, in: NSRange(location: 0, length: unmarked.length)) { value, _, _ in
  if value is NSTextAttachment { unmarkedAttachment = true }
}
precondition(unmarked.string == "id-only" && !unmarkedAttachment, "Unknown models stay text-only")
var metaRow = ChatRow(id: "reply:meta", entryID: "reply", kind: "meta", text: "GPT-5.6 Sol · High")
metaRow.imageAsset = "lody-agent-openai"
let metaCell = ChatMetaCell(frame: CGRect(x: 0, y: 0, width: 320, height: 32))
metaCell.detailsButton.isHidden = true
window.addSubview(metaCell)
metaCell.configure(metaRow)
func modelLabel(_ root: UIView) -> UILabel? {
  if let label = root as? UILabel, label.accessibilityIdentifier == "reply:meta:model" { return label }
  return root.subviews.compactMap(modelLabel).first
}
precondition(modelLabel(metaCell)?.accessibilityLabel == "GPT-5.6 Sol · High", "VoiceOver reads the model line without the mark")

func lowestInkRow(_ image: UIImage) -> Int {
  guard let cgImage = image.cgImage else { return -1 }
  let width = cgImage.width
  let height = cgImage.height
  var pixels = [UInt8](repeating: 0, count: width * height * 4)
  guard let ctx = CGContext(
    data: &pixels,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: width * 4,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  ) else { return -1 }
  ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
  var last = -1
  for row in 0..<height {
    for column in 0..<width {
      let i = (row * width + column) * 4
      if Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2]) < 720 { last = row }
    }
  }
  return last
}

func snapshotCell(_ cell: ChatMetaCell, text: String) -> UIImage {
  let row = ChatRow(id: "reply:meta", entryID: "reply", kind: "meta", text: text)
  cell.detailsButton.isHidden = true
  cell.frame.size.height = ChatMetaCell.height(for: row, width: cell.bounds.width, traits: .current, detailsEnabled: false)
  cell.configure(row)
  cell.backgroundColor = .white
  cell.contentView.backgroundColor = .white
  cell.layoutIfNeeded()
  return UIGraphicsImageRenderer(size: cell.bounds.size).image { context in
    UIColor.white.setFill()
    context.fill(CGRect(origin: .zero, size: cell.bounds.size))
    cell.layer.render(in: context.cgContext)
  }
}

let metaY = snapshotCell(metaCell, text: "Gy")
let metaX = snapshotCell(metaCell, text: "Gx")
precondition(
  lowestInkRow(metaY) >= lowestInkRow(metaX) + Int(metaY.scale * 2),
  "The descender of y on the model line must not be clipped"
)
print("Chat render: meta bar provider marks sit on the model line")

func pixelBuffer(_ image: UIImage) -> (pixels: [UInt8], width: Int, height: Int)? {
  guard let cgImage = image.cgImage else { return nil }
  let width = cgImage.width
  let height = cgImage.height
  var pixels = [UInt8](repeating: 0, count: width * height * 4)
  guard let ctx = CGContext(
    data: &pixels,
    width: width,
    height: height,
    bitsPerComponent: 8,
    bytesPerRow: width * 4,
    space: CGColorSpaceCreateDeviceRGB(),
    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
  ) else { return nil }
  ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
  return (pixels, width, height)
}

struct ActionInk {
  var minX = Int.max
  var maxX = -1
  var minY = Int.max
  var maxY = -1
  var red = 0
  var green = 0
  var blue = 0
}

func actionInk(_ image: UIImage) -> ActionInk {
  guard let buffer = pixelBuffer(image) else { return ActionInk() }
  var ink = ActionInk()
  var darkest = 765
  for row in 0..<buffer.height {
    for column in 0..<buffer.width {
      let i = (row * buffer.width + column) * 4
      let red = Int(buffer.pixels[i])
      let green = Int(buffer.pixels[i + 1])
      let blue = Int(buffer.pixels[i + 2])
      let sum = red + green + blue
      if sum >= 720 { continue }
      ink.minX = min(ink.minX, column)
      ink.maxX = max(ink.maxX, column)
      ink.minY = min(ink.minY, row)
      ink.maxY = max(ink.maxY, row)
      if sum < darkest {
        darkest = sum
        ink.red = red
        ink.green = green
        ink.blue = blue
      }
    }
  }
  return ink
}

metaCell.frame.size.height = ChatMetaCell.height(for: metaRow, width: 320, traits: .current, detailsEnabled: false)
metaCell.configure(metaRow)
metaCell.layoutIfNeeded()
let actions = metaCell.actionButton
precondition(actions.bounds.width >= 44 && actions.bounds.height >= 44, "Message actions keep a 44 pt target")
let actionShot = UIGraphicsImageRenderer(size: actions.bounds.size).image { context in
  UIColor.white.setFill()
  context.fill(CGRect(origin: .zero, size: actions.bounds.size))
  actions.layer.render(in: context.cgContext)
}
let ink = actionInk(actionShot)
precondition(ink.maxX >= 0, "Message actions draw an ellipsis")
let actionScale = max(1, actionShot.scale)
let glyphWidth = CGFloat(ink.maxX - ink.minX + 1) / actionScale
let trailingPad = actions.bounds.width - CGFloat(ink.maxX + 1) / actionScale
precondition(
  glyphWidth <= metaFont.pointSize + 4,
  "The action glyph is no larger than the model type"
)
precondition(
  trailingPad <= 1,
  "The action glyph sits on the trailing edge so button padding does not inset it from the type"
)
precondition(
  ink.blue <= ink.red + 24 && ink.blue <= ink.green + 24,
  "Message actions use the same color as the model line"
)
print("Chat render: meta bar actions match the model line and sit on the trailing edge")

final class FoldSizes: NSObject, UICollectionViewDelegateFlowLayout {
  var source: UICollectionViewDiffableDataSource<String, String>?
  func collectionView(_ collectionView: UICollectionView, layout: UICollectionViewLayout, sizeForItemAt indexPath: IndexPath) -> CGSize {
    CGSize(width: 320, height: source?.itemIdentifier(for: indexPath) == "answer" ? 200 : 44)
  }
}
let foldCollection = UICollectionView(frame: window.bounds, collectionViewLayout: ChatCollectionLayout())
let foldSizes = FoldSizes()
foldCollection.delegate = foldSizes
foldCollection.register(ChatMetaCell.self, forCellWithReuseIdentifier: "meta")
foldCollection.register(UICollectionViewCell.self, forCellWithReuseIdentifier: "row")
let foldSource = UICollectionViewDiffableDataSource<String, String>(collectionView: foldCollection) { collection, index, id in
  guard id == metaRow.id else { return collection.dequeueReusableCell(withReuseIdentifier: "row", for: index) }
  let cell = collection.dequeueReusableCell(withReuseIdentifier: "meta", for: index) as! ChatMetaCell
  cell.configure(metaRow)
  return cell
}
foldSizes.source = foldSource
window.addSubview(foldCollection)
window.isHidden = false
var liveReply = NSDiffableDataSourceSnapshot<String, String>()
liveReply.appendSections(["reply"])
liveReply.appendItems(["duration", "tool-1", "tool-2", "answer"])
foldSource.apply(liveReply, animatingDifferences: false)
foldCollection.layoutIfNeeded()
CATransaction.flush()
var foldedReply = NSDiffableDataSourceSnapshot<String, String>()
foldedReply.appendSections(["reply"])
foldedReply.appendItems(["duration", "answer", metaRow.id])
UIView.animate(withDuration: 0.22) {
  foldSource.apply(foldedReply, animatingDifferences: true)
  foldCollection.collectionViewLayout.invalidateLayout()
  foldCollection.layoutIfNeeded()
}
@MainActor func travel(_ id: String) -> CGFloat {
  let cell = foldCollection.cellForItem(at: foldSource.indexPath(for: id)!)!
  let animation = cell.layer.animation(forKey: "position") as? CABasicAnimation
  return (animation?.fromValue as? CGPoint)?.y ?? 0
}
precondition(travel("answer") > 0, "The regression check must fold process rows above the answer")
precondition(travel(metaRow.id) == travel("answer"),
  "New metadata must travel with the answer above it, not slide over it during reply completion")
foldCollection.removeFromSuperview()
print("Chat render: metadata inserted by completion folding travels with its answer")

func processAttributed(_ string: String, row: ChatRow, traits: UITraitCollection) -> NSAttributedString {
  let font = ChatCell.messageFont(for: row, compatibleWith: traits)
  let lineHeight = 18 * UIFont.dynamicScale(compatibleWith: traits)
  let paragraph = NSMutableParagraphStyle()
  if row.kind == "delivery" { paragraph.alignment = .right }
  paragraph.minimumLineHeight = lineHeight
  paragraph.maximumLineHeight = lineHeight
  return NSAttributedString(string: string, attributes: [
    .font: font,
    .foregroundColor: UIColor.secondaryLabel,
    .paragraphStyle: paragraph,
    .baselineOffset: (lineHeight - font.lineHeight) / 2,
  ])
}

let deliveryRow = ChatRow(
  id: "local-send:delivery",
  entryID: "local-send",
  kind: "delivery",
  text: String(localized: "send.status.awaitingConnection", bundle: .lody)
)
let deliveryText = processAttributed(deliveryRow.text, row: deliveryRow, traits: traits)
let deliveryWidth = ChatCell.textWidth(deliveryRow, width: 320)
let deliveryMeasure = CKTextView()
deliveryMeasure.setText(deliveryText)
let deliveryHeight = deliveryMeasure.sizeThatFits(CGSize(width: deliveryWidth, height: .greatestFiniteMagnitude)).height
precondition(
  !deliveryRow.text.isEmpty && deliveryHeight >= 18 * UIFont.dynamicScale(compatibleWith: traits) - 0.5,
  "Offline delivery status must measure a visible line, height=\(deliveryHeight) text=\(deliveryRow.text)"
)
let deliveryCellHeight = deliveryHeight + ChatCell.rowExtra(for: deliveryRow)
precondition(
  deliveryCellHeight > 0,
  "Delivery rows must occupy layout space so VoiceOver can find them"
)
let deliveryCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: deliveryCellHeight))
window.addSubview(deliveryCell)
deliveryCell.configure(deliveryRow, text: deliveryText)
deliveryCell.layoutIfNeeded()
precondition(deliveryCell.accessibilityIdentifier == deliveryRow.id)
precondition(deliveryCell.accessibilityLabel == deliveryRow.text)
let uploadedPending = try! JSONDecoder().decode(
  ChatPendingSend.self,
  from: Data(#"{"id":"uploaded-send","text":"hello","attachments":[],"status":"等待回复…","phase":"uploaded"}"#.utf8)
)
let uploadedDelivery = uploadedPending.rows(entries: []).last
precondition(
  uploadedDelivery?.kind == "delivery" && uploadedDelivery?.text == uploadedPending.status,
  "Uploaded delivery status must not append a tap-for-options hint"
)

let firstMessage = ChatRow(id: "local-send:user", entryID: "local-send", kind: "user",
  text: "This first message takes more than one line so its delivery status needs room below the whole bubble.",
  author: ChatAuthors.unknownSender)
let firstMessageText = NSAttributedString(string: firstMessage.text, attributes: [.font: UIFont.systemFont(ofSize: 17)])
let firstMessageCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 1))
window.addSubview(firstMessageCell)
firstMessageCell.configure(firstMessage, text: firstMessageText)
let firstMessageWidth = ChatCell.textWidth(firstMessage, width: 320)
let firstMessageHeight = firstMessageCell.label.sizeThatFits(CGSize(width: firstMessageWidth, height: .greatestFiniteMagnitude)).height
let firstMessageLimit = ChatMessageContent.collapsedHeight(label: firstMessageCell.label, width: firstMessageWidth)
firstMessageCell.frame.size.height = ChatMessageContent.height(textHeight: firstMessageHeight, limit: firstMessageLimit, expanded: false)
  + ChatCell.rowExtra(for: firstMessage)
firstMessageCell.layoutIfNeeded()
let bubbleFrame = firstMessageCell.bubble.convert(firstMessageCell.bubble.bounds, to: window)
deliveryCell.frame.origin.y = firstMessageCell.frame.maxY
for key in ["send.status.creating", "send.status.sending"] {
  var status = deliveryRow
  status.text = String(localized: String.LocalizationValue(key), bundle: .lody)
  deliveryCell.configure(status, text: processAttributed(status.text, row: status, traits: traits))
  deliveryCell.layoutIfNeeded()
  let statusFrame = deliveryCell.label.convert(deliveryCell.label.bounds, to: window)
  precondition(abs(statusFrame.maxX - bubbleFrame.maxX) < 0.5,
    "Delivery text must end at its bubble, leaving the avatar column free")
  precondition(abs(statusFrame.minY - bubbleFrame.maxY - 12) < 0.5,
    "A first message with a sender header must leave 12 pt between its bubble and delivery text")
}

let reusedMeasure = CKTextView()
reusedMeasure.setText(processAttributed("Offline send", row: ChatRow(id: "local-send:user", entryID: "local-send", kind: "user", text: "Offline send"), traits: traits))
_ = reusedMeasure.sizeThatFits(CGSize(width: deliveryWidth, height: .greatestFiniteMagnitude))
reusedMeasure.setText(deliveryText)
let reusedHeight = reusedMeasure.sizeThatFits(CGSize(width: deliveryWidth, height: .greatestFiniteMagnitude)).height
precondition(
  reusedHeight >= 18 * UIFont.dynamicScale(compatibleWith: traits) - 0.5,
  "A reused measuring view must still size right-aligned delivery, height=\(reusedHeight)"
)
print("Chat render: right-aligned delivery status measures a visible line")

let countRow = ChatRow(
  id: "reply:process",
  entryID: "reply",
  kind: "summary",
  text: "思考过程 · 调用了 2 个工具 · 编辑了 2 个文件",
  symbol: "",
  actionable: true,
  running: true
)
let countText = processAttributed(countRow.text, row: countRow, traits: traits)
let countWidth = ChatCell.textWidth(countRow, width: 320)
let measureKit = CKTextView()
measureKit.setText(countText)
let textKitHeight = measureKit.sizeThatFits(CGSize(width: countWidth, height: .greatestFiniteMagnitude)).height
let numericHost = ChatNumericTextHost(frame: CGRect(x: 0, y: 0, width: countWidth, height: 8))
window.addSubview(numericHost)
numericHost.apply(text: countText, animated: false, shines: false)
let hostHeight = numericHost.sizeThatFits(CGSize(width: countWidth, height: .greatestFiniteMagnitude)).height
precondition(
  hostHeight <= textKitHeight + 0.5,
  "SwiftUI process text must not measure taller than TextKit, host=\(hostHeight) text=\(textKitHeight)"
)

let shortText = processAttributed("思考过程", row: countRow, traits: traits)
let shortWidth = ceil(shortText.boundingRect(
  with: CGSize(width: countWidth, height: .greatestFiniteMagnitude),
  options: [.usesLineFragmentOrigin, .usesFontLeading],
  context: nil
).width)
let shortHost = ChatNumericTextHost(frame: CGRect(x: 0, y: 0, width: countWidth, height: textKitHeight))
window.addSubview(shortHost)
shortHost.apply(text: shortText, animated: false, shines: false)
shortHost.layoutIfNeeded()
let countTextWidth = ceil(countText.boundingRect(
  with: CGSize(width: countWidth, height: .greatestFiniteMagnitude),
  options: [.usesLineFragmentOrigin, .usesFontLeading],
  context: nil
).width)
let suffixWidth = min(80, countTextWidth)
numericHost.frame.size.height = textKitHeight
numericHost.layoutIfNeeded()
@MainActor func processSnapshot(_ host: ChatNumericTextHost, x: CGFloat, width: CGFloat) -> Data {
  let size = CGSize(width: width, height: host.bounds.height)
  return UIGraphicsImageRenderer(size: size).image { context in
    UIColor.white.setFill()
    context.fill(CGRect(origin: .zero, size: size))
    context.cgContext.translateBy(x: -x, y: 0)
    host.layer.render(in: context.cgContext)
  }.pngData()!
}
let shortRest = processSnapshot(shortHost, x: 0, width: shortWidth)
let blankX = shortWidth + 4
let blankRest = processSnapshot(shortHost, x: blankX, width: countWidth - blankX)
let suffixRest = processSnapshot(numericHost, x: countTextWidth - suffixWidth, width: suffixWidth)
shortHost.apply(text: shortText, animated: false, shines: true)
numericHost.apply(text: countText, animated: false, shines: true)
var shortFrames: [Data] = []
var suffixFrames: [Data] = []
for _ in 0..<10 {
  RunLoop.main.run(until: Date().addingTimeInterval(0.16))
  shortFrames.append(processSnapshot(shortHost, x: 0, width: shortWidth))
  precondition(
    processSnapshot(shortHost, x: blankX, width: countWidth - blankX) == blankRest,
    "Shine must not draw a shifted copy of the text in the trailing blank area"
  )
  suffixFrames.append(processSnapshot(numericHost, x: countTextWidth - suffixWidth, width: suffixWidth))
}
func sameProcessPixels(_ image: Data, _ reference: Data) -> Bool {
  let pixels = UIImage(data: image)!.cgImage!.dataProvider!.data! as Data
  let expected = UIImage(data: reference)!.cgImage!.dataProvider!.data! as Data
  // Gradient interpolation can round an unchanged channel by one 8-bit step.
  return pixels.count == expected.count && zip(pixels, expected).allSatisfy { abs(Int($0) - Int($1)) <= 1 }
}
if !UIAccessibility.isReduceMotionEnabled {
  precondition(shortFrames.contains { $0 != shortRest }, "Shine must cross the visible short process title")
  precondition(Set(shortFrames).count > 1, "Shine must travel across the short process title")
  precondition(shortFrames.contains { sameProcessPixels($0, shortRest) }, "Text outside the pale shine keeps its normal color")
  precondition(suffixFrames.contains { $0 != suffixRest }, "Shine must cross the full process row suffix")
  precondition(Set(suffixFrames).count > 1, "Shine must travel through the full process row suffix")
  precondition(suffixFrames.contains { sameProcessPixels($0, suffixRest) }, "The full-row suffix keeps its normal color outside the shine")
}
shortHost.apply(text: shortText, animated: false, shines: false)
numericHost.apply(text: countText, animated: false, shines: false)
let shortStill = processSnapshot(shortHost, x: 0, width: shortWidth)
RunLoop.main.run(until: Date().addingTimeInterval(0.4))
precondition(shortStill == processSnapshot(shortHost, x: 0, width: shortWidth), "Completed SwiftUI process text must stay still")
print("Chat render: SwiftUI shine travels across the full process row")

let attentionText = NSAttributedString(string: "思考过程", attributes: [
  .font: UIFont.systemFont(ofSize: 13),
  .foregroundColor: UIColor.systemOrange,
])
let attentionHost = ChatNumericTextHost(frame: CGRect(x: 0, y: 0, width: countWidth, height: textKitHeight))
window.addSubview(attentionHost)
attentionHost.apply(text: attentionText, animated: false, shines: false)
attentionHost.layoutIfNeeded()
let attentionWidth = ceil(attentionText.boundingRect(
  with: CGSize(width: countWidth, height: .greatestFiniteMagnitude),
  options: [.usesLineFragmentOrigin, .usesFontLeading],
  context: nil
).width)
let attentionRest = processSnapshot(attentionHost, x: 0, width: attentionWidth)
attentionHost.apply(text: attentionText, animated: false, shines: true)
var attentionFrames: [Data] = []
for _ in 0..<10 {
  RunLoop.main.run(until: Date().addingTimeInterval(0.16))
  attentionFrames.append(processSnapshot(attentionHost, x: 0, width: attentionWidth))
}
if !UIAccessibility.isReduceMotionEnabled {
  precondition(attentionFrames.contains { $0 != attentionRest }, "Shine must still travel across yellow failed-tool process text")
  precondition(Set(attentionFrames).count > 1, "Shine must keep moving on yellow failed-tool process text")
  precondition(attentionFrames.contains { sameProcessPixels($0, attentionRest) }, "Yellow process text outside the shine must keep its color")
}
print("Chat render: failed-tool process text stays yellow and keeps the shine")

let countCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
window.addSubview(countCell)
countCell.configure(countRow, text: countText)
countCell.layoutIfNeeded()
precondition(countCell.bounds.height == 44, "A one-line process row stays on the 44-point floor")
precondition(!countCell.numericText.isHidden, "Process rows render through the numeric-text host")
precondition(countCell.label.isHidden, "TextKit process text must not draw under the SwiftUI host")
precondition(
  abs(countCell.numericText.frame.height - countCell.label.frame.height) < 0.5,
  "The numeric-text host must occupy the TextKit label frame"
)
precondition(
  countCell.numericText.frame.maxY <= countCell.bounds.maxY + 0.5,
  "The numeric-text host must not extend the process cell"
)

var nextCount = countRow
nextCount.text = "思考过程 · 调用了 3 个工具 · 编辑了 3 个文件"
countCell.configure(nextCount, text: processAttributed(nextCount.text, row: nextCount, traits: traits))
countCell.layoutIfNeeded()
precondition(countCell.bounds.height == 44, "Incrementing tabular counts must not grow the process cell")
precondition(
  abs(countCell.numericText.frame.height - countCell.label.frame.height) < 0.5,
  "Count updates must keep the host inside the TextKit frame"
)
print("Chat render: process numeric-text host does not raise the row")

func userBubbleCell(_ text: String) -> ChatCell {
  let font = UIFont.systemFont(ofSize: 17)
  let cell = ChatCell(frame: CGRect(x: 0, y: 0, width: 350, height: 80))
  window.addSubview(cell)
  cell.configure(
    ChatRow(id: "bubble:\(text)", entryID: "bubble", kind: "user", text: text),
    text: NSAttributedString(string: text, attributes: [.font: font])
  )
  cell.layoutIfNeeded()
  return cell
}

let glyphBubble = userBubbleCell("1").messageContent.bubble
let glyphMinSide = min(glyphBubble.bounds.width, glyphBubble.bounds.height)
precondition(glyphMinSide > 0 && glyphMinSide < ChatMessageContent.bubbleRadius * 2,
  "A one-glyph bubble must be smaller than two full corners")
precondition(glyphBubble.layer.cornerCurve == .circular,
  "A short user bubble must stay round, not pointed")
precondition(glyphBubble.layer.cornerRadius <= glyphMinSide / 2 + 0.01,
  "A short user bubble's radius must fit inside its bounds")

let wideBubble = userBubbleCell("看看 ci 的 tf 过了嘛").messageContent.bubble
precondition(wideBubble.layer.cornerCurve == .circular,
  "User bubbles use circular corners at every width")
precondition(abs(wideBubble.layer.cornerRadius - ChatMessageContent.bubbleRadius) < 0.01,
  "A wide user bubble keeps the full corner radius")
print("Chat render: short user bubbles stay circular capsules")

func rgba(_ color: UIColor, style: UIUserInterfaceStyle) -> (CGFloat, CGFloat, CGFloat, CGFloat) {
  var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
  color.resolvedColor(with: UITraitCollection(userInterfaceStyle: style)).getRed(&r, green: &g, blue: &b, alpha: &a)
  return (r, g, b, a)
}

func sameRGB(_ lhs: (CGFloat, CGFloat, CGFloat, CGFloat), _ rhs: (CGFloat, CGFloat, CGFloat, CGFloat)) -> Bool {
  abs(lhs.0 - rhs.0) < 0.001 && abs(lhs.1 - rhs.1) < 0.001 && abs(lhs.2 - rhs.2) < 0.001
}

for style in [UIUserInterfaceStyle.light, .dark] {
  let bubble = rgba(.lodyUserBubble, style: style)
  precondition(sameRGB(bubble, rgba(.lodyInset, style: style)) && bubble.3 == 1, "User bubbles share the inset fill: \(style.rawValue)")
}
let glyphFill = glyphBubble.backgroundColor!.resolvedColor(with: glyphBubble.traitCollection)
precondition(glyphFill == UIColor.lodyInset.resolvedColor(with: glyphBubble.traitCollection), "The on-screen user bubble paints the inset fill")
print("Chat render: user bubbles use the neutral inset fill")

// A member arriving after the message changes the visible identity without changing its text.
var memberRow = ChatRow(id: "member-refresh", entryID: "member-refresh", kind: "user", text: "Existing message")
memberRow.author = "other-user"
memberRow.authorTime = "18:36"
memberRow.readState = "sent"
let memberCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 358, height: 100))
memberCell.configure(memberRow, text: NSAttributedString(string: memberRow.text))
let unresolvedIdentity = memberCell.accessibilityValue
memberRow.authorName = "Alice"
memberCell.configure(memberRow, text: NSAttributedString(string: memberRow.text))
precondition(memberCell.accessibilityValue?.contains("Alice") == true && memberCell.accessibilityValue != unresolvedIdentity)
precondition(memberCell.row?.text == "Existing message")
print("PASS: an existing user message reconfigures with the resolved member identity")

// User actions remain accessible without an inline footer, and stale Edit actions cannot edit.
var editableUserMessage = true
var editedUserMessage = ""
memberCell.canEdit = { editableUserMessage }
memberCell.onEdit = { editedUserMessage = memberRow.entryID }
memberCell.updateEditAccessibility()
let copyUserAction = memberCell.accessibilityCustomActions!.first { $0.name == String(localized: "native.chat.copy", bundle: .lody) }!
precondition(copyUserAction.actionHandler != nil, "User Copy remains accessible without a footer")
let editUserAction = memberCell.accessibilityCustomActions!.first { $0.name == String(localized: "native.chat.editAction", bundle: .lody) }!
precondition(editUserAction.actionHandler!(editUserAction))
precondition(editedUserMessage == memberRow.entryID)
editableUserMessage = false
editedUserMessage = ""
precondition(!editUserAction.actionHandler!(editUserAction))
precondition(editedUserMessage.isEmpty)
memberCell.updateEditAccessibility()
precondition(memberCell.accessibilityCustomActions!.count == 1)
longCell.configure(longRow, text: NSAttributedString(string: longBody, attributes: [.font: userFont]))
longCell.layoutIfNeeded()
precondition(longCell.messageContent.frame.minX >= 0)
precondition(longCell.messageContent.frame.width > longCell.bounds.width * 0.8)
precondition(longCell.messageContent.frame.maxX <= longCell.bounds.width - ChatCell.avatarSlot)
print("PASS: user copy/edit eligibility and wider bubbles preserve the avatar column")

let userMessages = try JSONDecoder().decode([ChatEntry].self, from: Data(#"[{"id":"user-menu","role":"user","status":"completed","finished":true,"items":[{"itemId":"prompt","type":"text","text":"Synthetic prompt"}]}]"#.utf8))
let userRows = ChatTranscript(entries: userMessages).rows()
precondition(userRows.map(\.kind) == ["user"], "User messages expose actions through long press, not an extra footer")
precondition(userRows.first?.text == "Synthetic prompt")

print("PASS: user messages retain text without an inline footer")

let footer = ChatMessageActionsCell(frame: CGRect(x: 0, y: 0, width: 350, height: 44))
window.addSubview(footer)
footer.configure(ChatRow(id: "footer:meta", entryID: "footer", kind: "meta", text: "12:00"), copyable: true)
let footerButtons = [footer.copyButton, footer.detailsButton, footer.forkButton]
// The standalone renderer can resolve asset glyphs as empty images. Supply a
// visible 16 pt fixture so this checks UIKit image geometry, not an empty frame.
let footerGlyphImage = UIGraphicsImageRenderer(size: CGSize(width: 16, height: 16)).image { context in
  UIColor.label.setFill()
  context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
}
for button in footerButtons { button.setImage(footerGlyphImage, for: .normal) }
footer.layoutIfNeeded()
for (index, button) in footerButtons.enumerated() {
  button.layoutIfNeeded()
  let glyph = button.imageView!.convert(button.imageView!.bounds, to: footer)
  precondition(glyph.width == 16 && abs(glyph.minX - CGFloat(index) * 32) < 1, "Footer glyphs start at the prose edge with 32 pt spacing")
  precondition(button.bounds.width == 44 && button.bounds.height == 44, "Footer alignment preserves button targets")
}
let footerStack = footer.copyButton.superview as! UIStackView
precondition(footerStack.arrangedSubviews.count == 3, "Agent footer exposes only Copy, Info and Fork")
let footerTime = footer.contentView.subviews.compactMap { $0 as? UILabel }.first!
let forkGlyph = footer.forkButton.imageView!.convert(footer.forkButton.imageView!.bounds, to: footer)
precondition(footerTime.text == "12:00" && abs(footerTime.frame.minX - forkGlyph.maxX - 12) < 1,
  "Timestamp follows Fork by 12 pt: time=\(footerTime.frame), glyph=\(forkGlyph)")
footer.detailsButton.isHidden = true
footer.setNeedsLayout()
footer.layoutIfNeeded()
footerStack.layoutIfNeeded()
footer.forkButton.layoutIfNeeded()
let compactForkGlyph = footer.forkButton.imageView!.convert(footer.forkButton.imageView!.bounds, to: footer)
precondition(abs(compactForkGlyph.minX - 32) < 1 && abs(footerTime.frame.minX - compactForkGlyph.maxX - 12) < 1,
  "Hiding Info closes its slot and keeps time 12 pt after Fork")
print("Chat footer: Copy/Info/Fork targets, 32 pt glyph spacing and 12 pt timestamp gap passed")


let operationCard = ChatOperationCard(id: "reply", kind: "reply", sessionId: "child", label: nil, status: "succeeded", detail: nil, reply: "Saved reply")
var operationRow = ChatRow(id: "op", entryID: "op", kind: "operationCard", text: "Child conversation", actionable: true, operation: operationCard, detail: operationCard.opening)
let operationCell = ChatOperationCell(frame: CGRect(x: 0, y: 0, width: 350, height: ChatOperationCell.height(operationRow, traits: .current)))
operationCell.configure(operationRow)
operationCell.layoutIfNeeded()
precondition(operationCell.conversation.agentView.frame.maxX < operationCell.titleLabel.frame.minX)
precondition(operationCell.titleLabel.frame.maxX <= operationCell.statusLabel.frame.minX)
precondition(operationCell.statusLabel.frame.maxX <= operationCell.conversation.glyph.frame.minX)
precondition(operationCell.detailLabel.frame.minX == operationCell.titleLabel.frame.minX)
precondition(operationCell.detailLabel.frame.maxY <= operationCell.bounds.height)
precondition(operationCell.contentView.backgroundColor == .clear, "Receipts use the conversation rail, without a filled box")
precondition(operationCell.openButton.frame.width >= 44 && operationCell.openButton.frame.height >= 44)
precondition(operationCell.bodyButton.frame.maxX <= operationCell.openButton.frame.minX)
var operationDestination = ""
operationCell.onReply = { operationDestination = "reply" }
operationCell.onOpen = { operationDestination = "child" }
operationCell.bodyButton.sendActions(for: .touchUpInside)
precondition(operationDestination == "reply")
operationCell.openButton.sendActions(for: .touchUpInside)
precondition(operationDestination == "child")
operationRow.actionable = false
operationCell.configure(operationRow)
precondition(!operationCell.openButton.isEnabled && operationCell.bodyButton.isEnabled, "Deleted targets still retain their saved reply")
var liveOperation = operationRow
liveOperation.operation = ChatOperationCard(id: "running", kind: "created", sessionId: "child", label: nil, status: "running", detail: nil, reply: nil)
liveOperation.operationCLIType = "custom"
liveOperation.detail = ""
operationCell.configure(liveOperation)
operationCell.layoutIfNeeded()
precondition(operationCell.openButton.isHidden && operationCell.bodyButton.frame.width == operationCell.bounds.width,
  "Created receipts open from the body, without a trailing arrow")
precondition(operationCell.conversation.glyph.kind == .live && operationCell.conversation.glyph.isHidden, "Running rows show the Home working grid")
precondition(operationCell.conversation.agentView.image != nil, "Custom agents keep their terminal mark")
operationCell.configure(operationRow)
operationCell.layoutIfNeeded()
precondition(operationCell.conversation.glyph.kind == .done && !operationCell.conversation.glyph.isHidden, "Replacing a live row clears its running presentation")
operationCell.prepareForReuse()
operationCell.bodyButton.sendActions(for: .touchUpInside)
precondition(operationDestination == "child", "Reused rows release their old navigation")
print("Operation cards: separate reply/navigation targets, deleted-target reply access and reuse passed")

// Contained Tabs keep one horizontal lane and exact-target actions; only root rows branch.
let relationStrip = ConversationTabStrip(frame: CGRect(x: 0, y: 0, width: 300, height: 64))
relationStrip.configure([
  .init(id: "root", title: "Root", cliType: "custom"),
  .init(id: "tab-one", title: "First Tab", status: "Running", glyph: .live),
  .init(id: "tab-two", title: "Second Tab", current: true),
])
relationStrip.layoutIfNeeded()
precondition(relationStrip.buttons.count == 3 && relationStrip.buttons.allSatisfy { $0.frame.minY == 0 && $0.frame.height == 64 })
precondition(relationStrip.buttons[1].frame.minX >= relationStrip.buttons[0].frame.maxX)
precondition(relationStrip.scroll.contentSize.width > relationStrip.bounds.width && relationStrip.scroll.contentSize.height == 64)
precondition(!relationStrip.scroll.showsHorizontalScrollIndicator && !relationStrip.scroll.showsVerticalScrollIndicator)
precondition(!relationStrip.fadesLeading && relationStrip.fadesTrailing)
relationStrip.scroll.contentOffset.x = 80
relationStrip.scrollViewDidScroll(relationStrip.scroll)
precondition(relationStrip.fadesLeading && relationStrip.fadesTrailing)
relationStrip.scroll.contentOffset.x = relationStrip.scroll.contentSize.width - relationStrip.bounds.width
relationStrip.scrollViewDidScroll(relationStrip.scroll)
precondition(relationStrip.fadesLeading && !relationStrip.fadesTrailing)
var relationTarget = ""
relationStrip.onSelect = { relationTarget = $0 }
relationStrip.buttons[2].sendActions(for: .touchUpInside)
precondition(relationTarget == "tab-two", "Horizontal Tabs open their exact target")
precondition(relationStrip.buttons[2].accessibilityTraits.contains(.selected))
precondition(relationStrip.contents[2].isCurrent && !relationStrip.contents[2].selectionBackground.isHidden)
precondition(relationStrip.contents.prefix(2).allSatisfy { !$0.isCurrent && $0.selectionBackground.isHidden }, "Selection belongs only to the exact current Tab")
precondition(relationStrip.contents[1].statusLabel.text == "" && relationStrip.buttons[1].accessibilityLabel?.contains("Running") == true, "Icons replace visible status words, preserving accessible status")
relationStrip.configure([.init(id: "replacement", title: "Replacement")])
relationStrip.layoutIfNeeded()
precondition(!relationStrip.fadesLeading && !relationStrip.fadesTrailing && relationStrip.scroll.contentOffset.x == 0)

var rootReceipt = operationRow
rootReceipt.actionable = true
rootReceipt.operation = ChatOperationCard(id: "root-reply", kind: "reply", sessionId: "root", label: nil, status: "succeeded", detail: nil, reply: "Root saved reply")
var tabReceipt = ChatRow(id: "tab-receipt", entryID: operationRow.entryID, kind: "operationCard", text: "Tab reply")
tabReceipt.operation = ChatOperationCard(id: "tab-reply", kind: "reply", sessionId: "tab-one", label: nil, status: "succeeded", detail: nil, reply: "Tab saved reply")
tabReceipt.actionable = false
tabReceipt.operationCurrent = true
var childReceipt = ChatRow(id: "child-receipt", entryID: operationRow.entryID, kind: "operationCard", text: "Child reply")
childReceipt.operation = ChatOperationCard(id: "child-reply", kind: "reply", sessionId: "opened-child", label: nil, status: "succeeded", detail: nil, reply: "Child saved reply")
let groupedReceipts = ChatOperationGrouping.rows([rootReceipt, tabReceipt, childReceipt], roots: ["root": "root", "tab-one": "root", "opened-child": "opened-child"], opened: ["opened-child"])
precondition(groupedReceipts.count == 2 && groupedReceipts[0].operationPeers.count == 2)
precondition(!groupedReceipts[0].treeChild && groupedReceipts[1].treeChild, "Only opened-by conversations get child rails")
operationCell.configure(groupedReceipts[0])
operationCell.layoutIfNeeded()
precondition(operationCell.tabStrip.contents[1].isCurrent && !operationCell.tabStrip.contents[0].isCurrent)
precondition(operationCell.tabStrip.buttons.count == 2 && operationCell.tabStrip.buttons[0].frame.minY == operationCell.tabStrip.buttons[1].frame.minY)
var peerReply = ""
operationCell.onPeerReply = { peerReply = $0.card.reply ?? "" }
operationCell.tabStrip.buttons[1].sendActions(for: .touchUpInside)
precondition(peerReply == "Tab saved reply" && !operationCell.tabStrip.openButtons[1].isEnabled, "Deleted Tab keeps its full saved reply without a stale navigation action")
operationCell.prepareForReuse()
precondition(operationCell.tabStrip.buttons.isEmpty)
print("Conversation Tabs: same-row grouping, horizontal overflow, edge fades, exact targets and saved replies passed")

var selectedReceipt = operationRow
selectedReceipt.operationCurrent = true
operationCell.configure(selectedReceipt)
operationCell.layoutIfNeeded()
precondition(!operationCell.conversation.selectionBackground.isHidden && operationCell.bodyButton.accessibilityTraits.contains(.selected))
precondition(operationCell.statusLabel.text?.isEmpty != false && operationCell.detailLabel.text == selectedReceipt.detail, "Receipt status chrome is hidden without removing reply excerpts")
operationCell.configure(liveOperation)
operationCell.layoutIfNeeded()
precondition(operationCell.conversation.selectionBackground.isHidden && !operationCell.bodyButton.accessibilityTraits.contains(.selected), "Reconfiguration clears the old current target")
precondition(operationCell.conversation.glyph.kind == .live && operationCell.statusLabel.text?.isEmpty != false)
print("Relation chrome: exact-target background, accessible selection/status, preserved reply text and reuse passed")

relationStrip.configure([.init(id: "failed", title: "Failed target", detail: "Saved error detail", status: "Failed", glyph: .failed)])
relationStrip.layoutIfNeeded()
precondition(relationStrip.contents[0].glyph.kind == .failed && relationStrip.contents[0].statusLabel.text == "")
precondition(relationStrip.contents[0].detailLabel.text == "Saved error detail" && relationStrip.buttons[0].accessibilityLabel?.contains("Failed") == true)

let delegatedJSON = """
[{"id":"delegated-turn","role":"user","status":"seen","finished":true,"timestamp":"2026-10-05T12:04:00Z","userId":"user-human-principal",
"author":{"kind":"agent","sessionId":"source-session","turnId":"source-turn","cliType":"builtin","agentType":"claude","name":"Claude Code",
"role":{"id":"planner","revision":2,"name":"G3 Planner","emoji":""},
"model":{"id":"claude-opus-4-6","displayName":"Claude Opus 4.6","source":"runtime"},
"reasoningEffort":"high","fastMode":true,"planMode":false},
"items":[{"itemId":"body","type":"text","text":"Stage 2 planner report."}]}]
"""
let delegatedEntries = try JSONDecoder().decode([ChatEntry].self, from: Data(delegatedJSON.utf8))
let delegatedRows = ChatTranscript(entries: delegatedEntries).rows()
precondition(delegatedRows.count == 1)
var delegatedRow = delegatedRows[0]
precondition(delegatedRow.agentAuthor?.displayName == "G3 Planner" && delegatedRow.authorName == "G3 Planner", "Role name takes precedence over Agent Config name")
precondition(delegatedRow.agentAuthor?.resolvedEmoji == "\u{1FABC}", "Role without custom emoji uses default Role emoji")
delegatedRow.authorSourceNavigable = true
delegatedRow.authorSourceTitle = "Coordinate PR #789 fix"

let authorHost = UIView(frame: CGRect(x: 0, y: 0, width: 358, height: 120))
window.addSubview(authorHost)
let authorHeader = ChatAuthorHeader()
authorHeader.install(in: authorHost)
let spokenDelegated = authorHeader.apply(delegatedRow)
authorHeader.layout(width: 358, top: 6)
precondition(spokenDelegated?.contains("G3 Planner") == true && spokenDelegated?.contains("user-human-principal") == false)
precondition(authorHeader.avatar.isHidden && !authorHeader.agentAvatarButton.isHidden, "Delegated turn uses Agent/Role avatar button, not human photo")
precondition(authorHeader.currentAgentVisual == .emoji("\u{1FABC}") && authorHeader.agentGlyphLabel.text == "\u{1FABC}")
precondition(!authorHeader.sourceButton.isHidden && authorHeader.sourceButton.accessibilityLabel?.contains("Coordinate PR #789 fix") == true)
precondition(authorHeader.mark.frame.maxX <= authorHeader.timeLabel.frame.minX && authorHeader.timeLabel.frame.maxX <= authorHeader.sourceButton.frame.minX)
precondition(authorHeader.sourceButton.frame.maxX <= authorHeader.separatorLabel.frame.minX && authorHeader.separatorLabel.frame.maxX <= authorHeader.label.frame.minX)
precondition(authorHeader.label.frame.maxX <= authorHeader.agentAvatarButton.frame.minX)

var inspectedAuthor: ChatMessageAuthor?
var openedSourceSession = ""
authorHeader.onInspectAuthor = { author, _ in inspectedAuthor = author }
authorHeader.onOpenSourceSession = { id in openedSourceSession = id }
let avatarEdgePoint = authorHeader.agentAvatarButton.convert(CGPoint(x: authorHeader.agentAvatarButton.frame.midX, y: authorHeader.agentAvatarButton.frame.minY - 3), from: authorHost)
precondition(authorHeader.agentAvatarButton.point(inside: avatarEdgePoint, with: nil), "36pt Agent avatar expands to a 44pt touch target")
authorHeader.agentAvatarButton.sendActions(for: .touchUpInside)
authorHeader.sourceButton.sendActions(for: .touchUpInside)
precondition(inspectedAuthor?.sessionId == "source-session" && openedSourceSession == "source-session")

let brandAuthor = ChatMessageAuthor(kind: "agent", sessionId: "s", turnId: "t", cliType: "builtin", agentType: "claude", brandId: "deepseek", name: "DeepSeek Claude")
precondition(ChatAuthorVisual.resolve(for: brandAuthor) == .asset("lody-agent-deepseek", fallbackInitial: "D"))
let customAuthor = ChatMessageAuthor(kind: "agent", sessionId: "s", turnId: "t", cliType: "custom", agentType: "custom-1", name: "My Runner")
precondition(ChatAuthorVisual.resolve(for: customAuthor) == .terminal)
let unknownProviderAuthor = ChatMessageAuthor(kind: "agent", sessionId: "s", turnId: "t", name: "Planner Bot", model: .init(id: "claude-opus-4-6", name: nil, displayName: "claude-opus-4-6", source: "configured"))
precondition(ChatAuthorVisual.resolve(for: unknownProviderAuthor) == .initial("P"), "Missing provider metadata falls back to Agent initial without guessing from model")

var popoverOpenedSource = ""
let popover = ChatMessageAuthorPopoverController(author: delegatedRow.agentAuthor!, canOpenSource: true) { id in popoverOpenedSource = id }
popover.loadViewIfNeeded()
popover.view.frame = CGRect(x: 0, y: 0, width: 260, height: 260)
popover.view.layoutIfNeeded()
@MainActor func allSubviews(_ root: UIView) -> [UIView] { [root] + root.subviews.flatMap(allSubviews) }
let popoverLabels = allSubviews(popover.view).compactMap { $0 as? UILabel }
precondition(popoverLabels.contains { $0.accessibilityIdentifier == "message-author-title" && $0.text == "G3 Planner" })
precondition(popoverLabels.contains { $0.accessibilityIdentifier == "message-author-agent-name" && $0.text == "Claude Code" })
precondition(popoverLabels.contains { $0.accessibilityIdentifier == "message-author-model" && $0.text?.contains("Claude Opus 4.6") == true })
precondition(popoverLabels.contains { $0.accessibilityIdentifier == "message-author-reasoning" && $0.text?.contains("high") == true })
let sourcePopoverButton = allSubviews(popover.view).compactMap { $0 as? UIButton }.first { $0.accessibilityIdentifier == "message-author-open-source" }
precondition(sourcePopoverButton != nil)
sourcePopoverButton?.sendActions(for: .touchUpInside)
precondition(popoverOpenedSource == "source-session")
print("Agent message author: Role/Config header, 44pt avatar & source link targets, fallback initial and sender popover passed")

// Linked quote blocks suppress TextKit's tight default underline and draw an offset underline
// below CJK glyphs and Latin descenders without bleeding into blank lines or collapsed controls.
@MainActor func quoteBlueBands(in view: UIView, size: CGSize) -> (minY: CGFloat?, maxY: CGFloat?, minX: CGFloat?, maxX: CGFloat?, rows: [CGFloat]) {
  let format = UIGraphicsImageRendererFormat()
  format.scale = 3
  let image = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
    UIColor.white.setFill()
    ctx.fill(CGRect(origin: .zero, size: size))
    view.layer.render(in: ctx.cgContext)
  }
  guard let buffer = pixelBuffer(image) else { return (nil, nil, nil, nil, []) }
  let scale = max(1, image.scale)
  var minY: CGFloat?
  var maxY: CGFloat?
  var minX: CGFloat?
  var maxX: CGFloat?
  var rows: [CGFloat] = []
  for row in 0..<buffer.height {
    var rowHasBlue = false
    for column in 0..<buffer.width {
      let i = (row * buffer.width + column) * 4
      let red = Int(buffer.pixels[i])
      let green = Int(buffer.pixels[i + 1])
      let blue = Int(buffer.pixels[i + 2])
      if blue > red + 40 && blue > green + 20 {
        rowHasBlue = true
        let x = CGFloat(column) / scale
        let y = CGFloat(row) / scale
        minX = min(minX ?? x, x)
        maxX = max(maxX ?? x, x)
        minY = min(minY ?? y, y)
        maxY = max(maxY ?? y, y)
      }
    }
    if rowHasBlue { rows.append(CGFloat(row) / scale) }
  }
  return (minY, maxY, minX, maxX, rows)
}

@MainActor func userQuoteAttributed(_ body: String, quote: String, expandQuotes: Bool = false) -> NSAttributedString {
  let font = ChatCell.messageFont(for: ChatRow(id: "q:user", entryID: "q", kind: "user", text: body), compatibleWith: window.traitCollection)
  let lineHeight: CGFloat = 25 * UIFont.dynamicScale(compatibleWith: window.traitCollection)
  let paragraph = NSMutableParagraphStyle()
  paragraph.minimumLineHeight = lineHeight
  paragraph.maximumLineHeight = lineHeight
  let base = NSAttributedString(string: body, attributes: [
    .font: font,
    .foregroundColor: UIColor.label,
    .paragraphStyle: paragraph,
    .baselineOffset: (lineHeight - font.lineHeight) / 2,
  ])
  let range = (body as NSString).range(of: quote)
  let reference = ChatTextReference(start: range.location, end: NSMaxRange(range), kind: "message_quote", target: nil, quote: quote)
  return ChatUserMentions.decorate(base, references: [reference], repository: "", traits: window.traitCollection, expandQuotes: expandQuotes)
}

let cjkQuote = "- 第 3 条：空列表提示现在和「Branch name」标题、搜索行、分支选项都对齐到同一条竖线，字号也从 16sp 改成列表的 15sp。"
let linkedQuoteText = userQuoteAttributed(cjkQuote, quote: cjkQuote, expandQuotes: false)
precondition(linkedQuoteText.attribute(.link, at: 0, effectiveRange: nil) as? String == ChatQuoteLink.prefix + cjkQuote)
precondition((linkedQuoteText.attribute(.underlineColor, at: 0, effectiveRange: nil) as? UIColor) == UIColor.clear,
  "Linked bubble quotes suppress TextKit's tight default underline")
precondition((linkedQuoteText.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor) == UIColor.link)

let quoteContent = ChatMessageContent(frame: CGRect(x: 0, y: 0, width: 306, height: 140))
quoteContent.overrideUserInterfaceStyle = .light
quoteContent.label.setText(linkedQuoteText)
let quoteFitted = quoteContent.label.sizeThatFits(CGSize(width: CGFloat(280), height: CGFloat.greatestFiniteMagnitude))
quoteContent.frame.size.height = quoteFitted.height + 20
window.addSubview(quoteContent)
quoteContent.setNeedsLayout()
quoteContent.layoutIfNeeded()
precondition(quoteContent.label.link(at: CGPoint(x: 24, y: 12)) == ChatQuoteLink.prefix + cjkQuote,
  "Suppressing TextKit's default underline must preserve quote tap hit-testing")
precondition(quoteContent.label.linkActions.count == 1, "Linked quote retains its VoiceOver custom action")

let quoteChipsView = quoteContent.subviews.first { $0 is ChatReferenceChipsView } as! ChatReferenceChipsView
let firstLineLabel = quoteBlueBands(in: quoteContent.label, size: CGSize(width: quoteContent.label.bounds.width, height: 25))
let firstLineChips = quoteBlueBands(in: quoteChipsView, size: CGSize(width: quoteChipsView.bounds.width, height: quoteContent.label.frame.minY + 25))
let glyphBottomInLabel = firstLineLabel.maxY ?? 0
let underlineTopInLabel = (firstLineChips.minY ?? 0) - quoteContent.label.frame.minY
let underlineBottomInLabel = (firstLineChips.maxY ?? 0) - quoteContent.label.frame.minY
precondition(glyphBottomInLabel > 15 && underlineTopInLabel > glyphBottomInLabel + 1.5,
  "Quote underline must clear CJK glyphs (glyphBottom=\(glyphBottomInLabel), underlineTop=\(underlineTopInLabel))")
precondition(underlineBottomInLabel <= 25.1,
  "Quote underline must remain inside its line box (underlineBottom=\(underlineBottomInLabel))")

// Hard newlines stop each underline at the line's glyphs, and blank lines get no underline.
let multilineQuote = "短第一行\n\n第三行后面"
let multilineText = userQuoteAttributed(multilineQuote, quote: multilineQuote, expandQuotes: false)
quoteContent.label.setText(multilineText)
quoteContent.frame.size.height = quoteContent.label.sizeThatFits(CGSize(width: CGFloat(280), height: CGFloat.greatestFiniteMagnitude)).height + 20
quoteContent.setNeedsLayout()
quoteContent.layoutIfNeeded()
let multilineChips = quoteBlueBands(in: quoteChipsView, size: quoteChipsView.bounds.size)
let line1Right = quoteBlueBands(in: quoteChipsView, size: CGSize(width: quoteChipsView.bounds.width, height: quoteContent.label.frame.minY + 25)).maxX ?? 0
precondition(line1Right < quoteContent.label.frame.minX + 120,
  "Short quote lines stop their underline at the line's text rather than stretching across the bubble (right=\(line1Right))")
let blankLineBlue = multilineChips.rows.filter { y in
  let inLabel = y - quoteContent.label.frame.minY
  return inLabel >= 26 && inLabel <= 49
}
precondition(blankLineBlue.isEmpty, "Blank lines inside a quote must not draw an underline")

// Collapsed 6-line bubbles clip quote underlines to the visible text height above Expand.
let longQuoteParagraph = String(repeating: "验证引用文字在折叠六行气泡中的下划线排版表现。", count: 8)
let collapsedText = userQuoteAttributed(longQuoteParagraph, quote: longQuoteParagraph, expandQuotes: false)
quoteContent.label.setText(collapsedText)
quoteContent.expandable = true
quoteContent.expanded = false
let collapsedLimit = ChatMessageContent.collapsedHeight(label: quoteContent.label, width: 280)
quoteContent.frame.size.height = collapsedLimit + 44
quoteContent.setNeedsLayout()
quoteContent.layoutIfNeeded()
let collapsedChips = quoteBlueBands(in: quoteChipsView, size: quoteChipsView.bounds.size)
precondition((collapsedChips.maxY ?? 0) <= quoteContent.label.frame.maxY + 1,
  "Collapsed quote underlines must stay above the Expand disclosure (maxY=\(collapsedChips.maxY ?? 0), labelMaxY=\(quoteContent.label.frame.maxY))")

// Expanded share-card quotes keep secondary ink and draw only the leading bar, never a link underline.
let expandedShareQuote = userQuoteAttributed(cjkQuote, quote: cjkQuote, expandQuotes: true)
precondition(expandedShareQuote.attribute(.link, at: 0, effectiveRange: nil) == nil)
precondition(expandedShareQuote.attribute(.underlineColor, at: 0, effectiveRange: nil) == nil)
quoteContent.expandable = false
quoteContent.label.setText(expandedShareQuote)
quoteContent.frame.size.height = quoteContent.label.sizeThatFits(CGSize(width: CGFloat(280), height: CGFloat.greatestFiniteMagnitude)).height + 20
quoteContent.setNeedsLayout()
quoteContent.layoutIfNeeded()
let shareCardChips = quoteBlueBands(in: quoteChipsView, size: quoteChipsView.bounds.size)
precondition(shareCardChips.rows.isEmpty, "Non-linked expanded quotes (share cards) must not draw a blue link underline")
quoteContent.removeFromSuperview()
print("Message quotes: offset underline clears CJK glyphs, respects hard newlines/blank lines, clips when collapsed, and stays off share cards passed")

// Inline expanded thought rows align flush with their disclosure label; sheet thought rows keep the brain gutter.
let inlineThoughtRow = ChatRow(
  id: "reply:inline-thought",
  entryID: "reply",
  kind: "thought",
  text: "Inline reasoning body",
  symbol: ""
)
precondition(ChatCell.leading(inlineThoughtRow) == 0, "Inline thought prose must align flush with its disclosure label")
precondition(ChatCell.leading(thoughtRow) == 24, "Process-sheet thought rows with brain icon keep their 24 pt leading gutter")

// Thought summary disclosure rotates its chevron down when disclosed and resets when collapsed.
var thoughtDisclosureRow = ChatRow(
  id: "reply:process",
  entryID: "reply",
  kind: "summary",
  text: "Thought",
  processStartID: "__thought__",
  actionable: true
)
let thoughtSummaryCell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 32))
window.addSubview(thoughtSummaryCell)
thoughtSummaryCell.configure(thoughtDisclosureRow, text: NSAttributedString(string: thoughtDisclosureRow.text, attributes: [
  .font: UIFont.systemFont(ofSize: 12.5),
  .foregroundColor: UIColor.secondaryLabel,
]))
thoughtSummaryCell.layoutIfNeeded()
precondition(!thoughtSummaryCell.processChevron.isHidden, "Thought summary must show a disclosure chevron")
precondition(thoughtSummaryCell.processChevron.transform == .identity, "Collapsed thought disclosure must keep an unrotated chevron")
thoughtDisclosureRow.disclosed = true
thoughtSummaryCell.configure(thoughtDisclosureRow, text: NSAttributedString(string: thoughtDisclosureRow.text, attributes: [
  .font: UIFont.systemFont(ofSize: 12.5),
  .foregroundColor: UIColor.secondaryLabel,
]))
thoughtSummaryCell.layoutIfNeeded()
let expectedTurn = CGAffineTransform(rotationAngle: .pi / 2)
precondition(
  abs(thoughtSummaryCell.processChevron.transform.a - expectedTurn.a) < 0.01
    && abs(thoughtSummaryCell.processChevron.transform.b - expectedTurn.b) < 0.01,
  "Expanded thought disclosure must rotate its chevron down"
)
precondition(
  abs(thoughtSummaryCell.processChevron.bounds.width - 16) < 0.1
    && abs(thoughtSummaryCell.processChevron.bounds.height - 16) < 0.1,
  "Rotated chevron must keep intact 16x16 bounds"
)
thoughtSummaryCell.removeFromSuperview()

// Semantic secondary ink used for expanded thoughts remains visibly lower-emphasis than primary ink in both light and dark modes.
for style in [UIUserInterfaceStyle.light, .dark] {
  let traits = UITraitCollection(userInterfaceStyle: style)
  precondition(
    resolved(UIColor.secondaryLabel, traits: traits) != resolved(UIColor.label, traits: traits),
    "Thought secondary ink must be visibly distinct from primary answer ink in \(style == .dark ? "dark" : "light") mode"
  )
}
print("Chat render: inline thought flush alignment, summary chevron rotation, and light/dark secondary ink passed")

// Issue #391: Synced and pending user bubbles preserve expanded Skill paths, session links,
// Role + machine IDs, and quote wire format on both long-press Copy and accessibility Copy,
// while still rendering collapsed chips in the bubble.
do {
  let rawExpanded =
    "Check use /auth [Skill Path](/home/My Skills/auth\\)/SKILL.md) "
    + "[@Same title](lody://session/s1) "
    + "[@Same title](lody://session/s2) "
    + "[Agent Role: Reviewer (agentRoleId: role-multi, agentRoleMachineId: m2)]"
  let displayed = "Check $auth @Same title @Same title 🧪 Reviewer · Mac mini"
  let syncedEntryJSON = """
  [{
    "id": "u-sync",
    "role": "user",
    "status": "completed",
    "finished": true,
    "items": [{
      "itemId": "i-1",
      "type": "text",
      "text": \(String(decoding: try JSONEncoder().encode(displayed), as: UTF8.self)),
      "copyText": \(String(decoding: try JSONEncoder().encode(rawExpanded), as: UTF8.self)),
      "references": [
        {"start": 6, "end": 11, "kind": "skill", "target": "/home/My Skills/auth)/SKILL.md"},
        {"start": 12, "end": 23, "kind": "session", "target": "s1"},
        {"start": 24, "end": 35, "kind": "session", "target": "s2"},
        {"start": 36, "end": 58, "kind": "agent_role", "target": "role-multi@m2"}
      ]
    }]
  }]
  """
  let syncedEntries = try JSONDecoder().decode([ChatEntry].self, from: Data(syncedEntryJSON.utf8))
  let syncedRows = ChatTranscript(entries: syncedEntries).rows()
  guard let syncedRow = syncedRows.first(where: { $0.kind == "user" }) else {
    fatalError("Synced user row missing")
  }
  precondition(syncedRow.text == displayed, "Synced bubble must keep short display labels: \(syncedRow.text)")
  precondition(syncedRow.copiedText == rawExpanded, "Synced row must preserve expanded copyText: \(syncedRow.copiedText)")

  func verifyCellCopy(_ row: ChatRow, expected: String, label contextName: String) {
    let cell = ChatCell(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
    let board = UIPasteboard.withUniqueName()
    cell.copyPasteboard = board
    window.addSubview(cell)
    let attributed = ChatUserMentions.decorate(
      NSAttributedString(string: row.text, attributes: [.font: UIFont.systemFont(ofSize: 17)]),
      references: row.references,
      repository: "",
      traits: cell.traitCollection
    )
    cell.configure(row, text: attributed)
    cell.layoutIfNeeded()
    precondition(!cell.accessibilityLabel!.contains("[Skill Path]"), "\(contextName) display AXLabel must stay collapsed")

    // Accessibility Copy action
    board.string = ""
    let copyAction = cell.accessibilityCustomActions?.first {
      $0.name == String(localized: "native.chat.copy", bundle: .lody)
    }
    precondition(copyAction != nil, "\(contextName) missing accessibility Copy action")
    let handled = copyAction?.actionHandler?(copyAction!) ?? false
    precondition(handled, "\(contextName) accessibility Copy action returned false")
    precondition(board.string == expected, "\(contextName) accessibility Copy wrote wrong text: \(board.string ?? "nil")")

    // Long-press UIContextMenuInteraction Copy action
    board.string = ""
    let interaction = cell.contentView.interactions.compactMap { $0 as? UIContextMenuInteraction }.first!
    let location = CGPoint(x: cell.messageContent.frame.midX, y: cell.messageContent.frame.midY)
    let config = cell.contextMenuInteraction(interaction, configurationForMenuAtLocation: location)
    precondition(config != nil, "\(contextName) long-press context menu missing")
    let menu = cell.contextMenu(for: row)
    let menuCopy = menu.children.compactMap { $0 as? UIAction }.first {
      $0.title == String(localized: "native.chat.copy", bundle: .lody)
    }
    precondition(menuCopy != nil, "\(contextName) context menu Copy action missing")
    menuCopy?.performWithSender(nil, target: nil)
    precondition(board.string == expected, "\(contextName) long-press Copy wrote wrong text: \(board.string ?? "nil")")
    cell.removeFromSuperview()
  }

  verifyCellCopy(syncedRow, expected: rawExpanded, label: "Synced user bubble")

  // Pending user bubble (with Skill path, same-named sessions, multi-machine Role, and quote card)
  let pending = ChatPendingSend(
    id: "p-1",
    text: "Check $auth @session:s1 @session:s2 @role:role-multi@m2",
    attachments: [],
    status: "Sending",
    displayText: displayed,
    copyText: rawExpanded,
    references: [
      ChatTextReference(start: 6, end: 11, kind: "mention", target: nil),
      ChatTextReference(start: 12, end: 23, kind: "mention", target: nil),
      ChatTextReference(start: 24, end: 35, kind: "mention", target: nil),
      ChatTextReference(start: 36, end: 58, kind: "mention", target: nil),
    ],
    quotes: [ChatMessageQuote(id: "q1", text: "Quoted snippet", comment: "My note")]
  )
  let pendingRows = pending.rows(entries: [])
  guard let pendingRow = pendingRows.first(where: { $0.kind == "user" }) else {
    fatalError("Pending user row missing")
  }
  let expectedPendingCopy = rawExpanded + "\n\n" + ChatMessageQuote.wireFormat("Quoted snippet") + "\n\nMy note"
  precondition(pendingRow.copiedText == expectedPendingCopy, "Pending row copyText mismatch: \(pendingRow.copiedText)")
  verifyCellCopy(pendingRow, expected: expectedPendingCopy, label: "Pending user bubble")

  // Fallback reconstruction when an older cached ChatItem carries references without copyText
  let legacyCachedJSON = """
  [{
    "id": "u-legacy-cache",
    "role": "user",
    "status": "completed",
    "finished": true,
    "items": [{
      "itemId": "i-1",
      "type": "text",
      "text": "Use $auth and @Same title with 🧪 Reviewer",
      "references": [
        {"start": 4, "end": 9, "kind": "skill", "target": "/skills/auth/SKILL.md"},
        {"start": 14, "end": 25, "kind": "session", "target": "s1"},
        {"start": 31, "end": 42, "kind": "agent_role", "target": "role-multi@m2"}
      ]
    }]
  }]
  """
  let legacyEntries = try JSONDecoder().decode([ChatEntry].self, from: Data(legacyCachedJSON.utf8))
  let legacyRow = ChatTranscript(entries: legacyEntries).rows().first { $0.kind == "user" }!
  precondition(
    legacyRow.copiedText == "Use use /auth [Skill Path](/skills/auth/SKILL.md) and [@Same title](lody://session/s1) with [Agent Role: Reviewer (agentRoleId: role-multi, agentRoleMachineId: m2)]",
    "Fallback reference reconstruction mismatch: \(legacyRow.copiedText)"
  )
  print("Chat render: synced, pending, and legacy-cached user bubbles preserve reference targets on long-press and accessibility Copy")
}
