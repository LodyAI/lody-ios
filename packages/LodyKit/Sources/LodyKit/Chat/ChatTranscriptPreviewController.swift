import LodyDesignSystem
import UIKit

@MainActor
final class ChatTranscriptPreviewController: UIViewController {
  private let sessionId: String
  private let sessionTitle: String
  private let sessionSubtitle: String
  private let userId: String
  private let workspaceId: String
  private let fixtureJSON: String?
  private let previewWidth: CGFloat

  private let headerContainer = UIView()
  private let titleLabel = UILabel()
  private let subtitleLabel = UILabel()
  private let headerSeparator = UIView()
  private let scroll = UIScrollView()
  private let stack = UIStackView()
  private let empty = UILabel()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let topFadeLayer = CAGradientLayer()

  private var cancelPeek: (@MainActor () -> Void)?
  private var hasContent = false
  private var cacheChecked = false
  private var liveReceived = false

  private static let minHeight: CGFloat = 160
  private static let maxHeight: CGFloat = 268
  private static let topFadeHeight: CGFloat = 28

  init(
    sessionId: String,
    title: String,
    subtitle: String = "",
    userId: String,
    workspaceId: String,
    fixtureJSON: String? = nil,
    width: CGFloat = ChatTranscriptPreviewMetrics.width
  ) {
    self.sessionId = sessionId
    self.sessionTitle = title
    self.sessionSubtitle = subtitle
    self.userId = userId
    self.workspaceId = workspaceId
    self.fixtureJSON = fixtureJSON
    self.previewWidth = min(max(width, 300), 360)
    super.init(nibName: nil, bundle: nil)
    preferredContentSize = CGSize(width: previewWidth, height: 210)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { nil }

  isolated deinit {
    cancelPeek?()
  }

  override func loadView() {
    let root = UIView(frame: CGRect(origin: .zero, size: preferredContentSize))
    root.backgroundColor = LodyUIColor.bgBase
    root.accessibilityIdentifier = "session-preview"
    root.accessibilityLabel = sessionTitle
    view = root
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    setupHeader()
    setupTranscript()
    setupTraits()
    loadInitialAndLive()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    layoutTopFade()
    scrollToTail()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    stopPeek()
  }

  private func setupHeader() {
    headerContainer.translatesAutoresizingMaskIntoConstraints = false
    headerContainer.backgroundColor = LodyUIColor.bgBase
    view.addSubview(headerContainer)

    titleLabel.text = sessionTitle
    titleLabel.font = LodyTextStyle.subhead.uiFont
    titleLabel.textColor = LodyUIColor.textPrimary
    titleLabel.numberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    subtitleLabel.text = sessionSubtitle
    subtitleLabel.font = LodyTextStyle.caption.uiFont
    subtitleLabel.textColor = LodyUIColor.textSecondary
    subtitleLabel.numberOfLines = 1
    subtitleLabel.lineBreakMode = .byTruncatingTail
    subtitleLabel.adjustsFontForContentSizeCategory = true
    subtitleLabel.isHidden = sessionSubtitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = false

    let headerStack = UIStackView(arrangedSubviews: [titleLabel, subtitleLabel])
    headerStack.axis = .vertical
    headerStack.spacing = 2
    headerStack.translatesAutoresizingMaskIntoConstraints = false
    headerContainer.addSubview(headerStack)

    headerSeparator.backgroundColor = LodyUIColor.borderSubtle
    headerSeparator.translatesAutoresizingMaskIntoConstraints = false
    headerContainer.addSubview(headerSeparator)

    let inset = ChatTranscriptPreviewMetrics.sectionInset
    NSLayoutConstraint.activate([
      headerContainer.topAnchor.constraint(equalTo: view.topAnchor),
      headerContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      headerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      headerStack.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: 12),
      headerStack.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: inset),
      headerStack.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -inset),
      headerStack.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -10),
      headerSeparator.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor),
      headerSeparator.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor),
      headerSeparator.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor),
      headerSeparator.heightAnchor.constraint(equalToConstant: 1.0 / max(1, traitCollection.displayScale)),
    ])
  }

  private func setupTranscript() {
    scroll.alwaysBounceVertical = true
    scroll.showsVerticalScrollIndicator = false
    scroll.translatesAutoresizingMaskIntoConstraints = false

    stack.axis = .vertical
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false

    empty.numberOfLines = 0
    empty.textAlignment = .center
    empty.font = LodyTextStyle.footnote.uiFont
    empty.textColor = LodyUIColor.textSecondary
    empty.adjustsFontForContentSizeCategory = true
    empty.isHidden = true
    empty.translatesAutoresizingMaskIntoConstraints = false

    spinner.color = LodyUIColor.iconSecondary
    spinner.hidesWhenStopped = true
    spinner.translatesAutoresizingMaskIntoConstraints = false

    view.addSubview(scroll)
    view.addSubview(empty)
    view.addSubview(spinner)
    scroll.addSubview(stack)
    topFadeLayer.isHidden = true
    topFadeLayer.locations = [0, 1]
    view.layer.addSublayer(topFadeLayer)

    let inset = ChatTranscriptPreviewMetrics.sectionInset
    let itemWidth = ChatTranscriptPreviewMetrics.itemWidth(collectionWidth: previewWidth)
    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: headerContainer.bottomAnchor),
      scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 10),
      stack.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: inset),
      stack.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -inset),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -12),
      stack.widthAnchor.constraint(equalToConstant: itemWidth),
      empty.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: inset),
      empty.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -inset),
      empty.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
      spinner.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
      spinner.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
    ])
  }

  private func setupTraits() {
    updateTopFadeColors()
    lodyObserveTraitChanges([.userInterfaceStyle]) { (controller: ChatTranscriptPreviewController, _: UITraitCollection) in
      controller.updateTopFadeColors()
    }
  }

  private func updateTopFadeColors() {
    let resolved = LodyUIColor.bgBase.resolvedColor(with: traitCollection)
    topFadeLayer.colors = [resolved.cgColor, resolved.withAlphaComponent(0).cgColor]
  }

  private func loadInitialAndLive() {
    if let fixtureJSON {
      cacheChecked = true
      liveReceived = true
      apply(ChatTranscript.previewTailRows(from: fixtureJSON))
      return
    }
    if let memory = DataRuntime.current?.cachedPreviewJSON(userId: userId, workspaceId: workspaceId, sessionId: sessionId) {
      let rows = ChatTranscript.previewTailRows(from: memory)
      if !rows.isEmpty {
        cacheChecked = true
        apply(rows)
      }
    }
    if !hasContent {
      spinner.startAnimating()
    }
    loadDiskCache()
    startLivePeek()
  }

  private func loadDiskCache() {
    let userId = userId
    let workspaceId = workspaceId
    let sessionId = sessionId
    LocalStore.queue.async { [weak self] in
      var cache = ""
      if let data = try? JSONSerialization.data(
        withJSONObject: [userId, workspaceId, sessionId],
        options: [.withoutEscapingSlashes]
      ), let suffix = String(data: data, encoding: .utf8) {
        cache = (try? LocalStore.shared.read("session:" + suffix)) ?? ""
      }
      let rows = ChatTranscript.previewTailRows(from: cache)
      DispatchQueue.main.async {
        MainActor.assumeIsolated {
          guard let self else { return }
          self.cacheChecked = true
          if !self.liveReceived {
            if !rows.isEmpty {
              self.apply(rows)
            } else if DataRuntime.current == nil || DataRuntime.current?.workspace != workspaceId {
              self.apply([])
            }
          }
        }
      }
    }
  }

  private func startLivePeek() {
    guard let runtime = DataRuntime.current, runtime.workspace == workspaceId, runtime.userId == userId else { return }
    cancelPeek = runtime.peekSession(sessionId) { [weak self] json in
      guard let self else { return }
      let envelope = SessionEnvelope.prepare(json)
      let ready = envelope?.status == "live" || envelope?.controlReady == true
      let rows = ChatTranscript.previewTailRows(from: json)
      if !rows.isEmpty || ready {
        self.liveReceived = true
        self.apply(rows)
      }
    }
  }

  private func stopPeek() {
    cancelPeek?()
    cancelPeek = nil
  }

  private func apply(_ rows: [ChatRow]) {
    hasContent = !rows.isEmpty
    spinner.stopAnimating()
    stack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    if rows.isEmpty {
      empty.text = String(localized: "native.chat.preview.empty", bundle: .lody)
      empty.isHidden = false
    } else {
      empty.isHidden = true
      let itemWidth = ChatTranscriptPreviewMetrics.itemWidth(collectionWidth: previewWidth)
      for row in rows {
        stack.addArrangedSubview(Self.rowView(row, itemWidth: itemWidth))
      }
    }
    view.bounds = CGRect(origin: .zero, size: CGSize(width: previewWidth, height: Self.maxHeight))
    view.setNeedsLayout()
    view.layoutIfNeeded()
    let headerHeight = headerContainer.frame.height
    let contentHeight = rows.isEmpty ? 120 : scroll.contentSize.height
    let targetHeight = min(Self.maxHeight, max(Self.minHeight, ceil(headerHeight + contentHeight)))
    let size = CGSize(width: previewWidth, height: targetHeight)
    preferredContentSize = size
    view.bounds = CGRect(origin: .zero, size: size)
    view.layoutIfNeeded()
    scrollToTail()
    layoutTopFade()
  }

  private func scrollToTail() {
    let maxOffsetY = max(0, scroll.contentSize.height - scroll.bounds.height)
    if abs(scroll.contentOffset.y - maxOffsetY) > 0.5 {
      scroll.setContentOffset(CGPoint(x: 0, y: maxOffsetY), animated: false)
    }
  }

  private func layoutTopFade() {
    let overflows = hasContent && scroll.contentSize.height > scroll.bounds.height + 2
    topFadeLayer.isHidden = !overflows
    if overflows {
      topFadeLayer.frame = CGRect(
        x: 0,
        y: headerContainer.frame.maxY,
        width: view.bounds.width,
        height: min(Self.topFadeHeight, scroll.bounds.height)
      )
    }
  }

  private static func rowView(_ row: ChatRow, itemWidth: CGFloat) -> UIView {
    if row.kind == "user" {
      return userBubbleView(row, itemWidth: itemWidth)
    }
    if row.kind == "text" || row.kind == "proposed_plan" || row.kind == "thought" {
      return assistantTextView(row, itemWidth: itemWidth)
    }
    return compactActivityView(row, itemWidth: itemWidth)
  }

  private static func userBubbleView(_ row: ChatRow, itemWidth: CGFloat) -> UIView {
    let container = UIView()
    let bubble = UIView()
    bubble.backgroundColor = LodyUIColor.fillSecondary
    bubble.layer.cornerRadius = LodyRadius.md
    bubble.layer.cornerCurve = .continuous
    bubble.translatesAutoresizingMaskIntoConstraints = false

    let label = UILabel()
    label.text = row.text.trimmingCharacters(in: .whitespacesAndNewlines)
    label.font = LodyTextStyle.bodySmall.uiFont
    label.textColor = LodyUIColor.textPrimary
    label.numberOfLines = 4
    label.lineBreakMode = .byTruncatingTail
    label.adjustsFontForContentSizeCategory = true
    label.preferredMaxLayoutWidth = max(1, itemWidth * 0.84 - 22)
    label.accessibilityIdentifier = row.id
    label.translatesAutoresizingMaskIntoConstraints = false

    bubble.addSubview(label)
    container.addSubview(bubble)

    NSLayoutConstraint.activate([
      label.topAnchor.constraint(equalTo: bubble.topAnchor, constant: 7),
      label.bottomAnchor.constraint(equalTo: bubble.bottomAnchor, constant: -7),
      label.leadingAnchor.constraint(equalTo: bubble.leadingAnchor, constant: 11),
      label.trailingAnchor.constraint(equalTo: bubble.trailingAnchor, constant: -11),
      bubble.topAnchor.constraint(equalTo: container.topAnchor),
      bubble.bottomAnchor.constraint(equalTo: container.bottomAnchor),
      bubble.trailingAnchor.constraint(equalTo: container.trailingAnchor),
      bubble.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: itemWidth * 0.16),
    ])
    return container
  }

  private static func assistantTextView(_ row: ChatRow, itemWidth: CGFloat) -> UIView {
    let secondary = row.kind == "thought"
    let label = UILabel()
    let raw = [row.text, row.detail].filter { !$0.isEmpty }.joined(separator: " · ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let font = secondary ? LodyTextStyle.footnote.uiFont : LodyTextStyle.bodySmall.uiFont
    let color = secondary ? LodyUIColor.textSecondary : LodyUIColor.textPrimary
    label.attributedText = formattedInlineText(raw, font: font, color: color)
    label.numberOfLines = secondary ? 3 : 8
    label.lineBreakMode = .byTruncatingTail
    label.adjustsFontForContentSizeCategory = true
    label.preferredMaxLayoutWidth = itemWidth
    label.accessibilityIdentifier = row.id
    return label
  }

  private static func compactActivityView(_ row: ChatRow, itemWidth: CGFloat) -> UIView {
    let symbolName = resolvedSymbol(for: row)
    let icon = UIImageView(image: UIImage(systemName: symbolName))
    icon.tintColor = row.attention ? LodyUIColor.dangerDefault : LodyUIColor.iconSecondary
    icon.contentMode = .scaleAspectFit
    icon.translatesAutoresizingMaskIntoConstraints = false

    let label = UILabel()
    label.text = resolvedActivityText(for: row)
    label.font = LodyTextStyle.footnote.uiFont.withTabularNumbers()
    label.textColor = row.attention ? LodyUIColor.dangerDefault : LodyUIColor.textSecondary
    label.numberOfLines = 1
    label.lineBreakMode = .byTruncatingTail
    label.adjustsFontForContentSizeCategory = true
    label.preferredMaxLayoutWidth = ChatTranscriptPreviewMetrics.textWidth(itemWidth: itemWidth, hasSymbol: true)
    label.accessibilityIdentifier = row.id

    let rowStack = UIStackView(arrangedSubviews: [icon, label])
    rowStack.axis = .horizontal
    rowStack.alignment = .center
    rowStack.spacing = 6
    rowStack.translatesAutoresizingMaskIntoConstraints = false

    let box = UIView()
    box.addSubview(rowStack)
    NSLayoutConstraint.activate([
      icon.widthAnchor.constraint(equalToConstant: 14),
      icon.heightAnchor.constraint(equalToConstant: 14),
      rowStack.topAnchor.constraint(equalTo: box.topAnchor, constant: 2),
      rowStack.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -2),
      rowStack.leadingAnchor.constraint(equalTo: box.leadingAnchor),
      rowStack.trailingAnchor.constraint(equalTo: box.trailingAnchor),
    ])
    return box
  }

  private static func resolvedSymbol(for row: ChatRow) -> String {
    if !row.symbol.isEmpty { return row.symbol }
    switch row.kind {
    case "image", "imageStack": return "photo"
    case "file", "attachments": return "paperclip"
    case "duration": return "clock"
    default: return "ellipsis.circle"
    }
  }

  private static func resolvedActivityText(for row: ChatRow) -> String {
    let combined = [row.text, row.detail].filter { !$0.isEmpty }.joined(separator: " · ")
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !combined.isEmpty { return combined }
    switch row.kind {
    case "image":
      return row.image?.fileName ?? "Image"
    case "imageStack":
      return row.stack.count > 1 ? "\(row.stack.count) images" : "Image"
    case "file":
      return row.file?.fileName ?? "File"
    case "attachments":
      let names = row.attachments.map(\.fileName).filter { !$0.isEmpty }
      return names.isEmpty ? "Attachment" : names.joined(separator: ", ")
    default:
      return row.kind
    }
  }

  private static func formattedInlineText(_ raw: String, font: UIFont, color: UIColor) -> NSAttributedString {
    if let parsed = try? AttributedString(
      markdown: raw,
      options: AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
    ) {
      let mutable = NSMutableAttributedString(parsed)
      let fullRange = NSRange(location: 0, length: mutable.length)
      mutable.addAttribute(.foregroundColor, value: color, range: fullRange)
      mutable.enumerateAttribute(.font, in: fullRange) { value, range, _ in
        if let existing = value as? UIFont {
          let traits = existing.fontDescriptor.symbolicTraits
          let descriptor = font.fontDescriptor.withSymbolicTraits(traits) ?? font.fontDescriptor
          mutable.addAttribute(.font, value: UIFont(descriptor: descriptor, size: font.pointSize), range: range)
        } else {
          mutable.addAttribute(.font, value: font, range: range)
        }
      }
      return mutable
    }
    return NSAttributedString(string: raw, attributes: [.font: font, .foregroundColor: color])
  }
}
