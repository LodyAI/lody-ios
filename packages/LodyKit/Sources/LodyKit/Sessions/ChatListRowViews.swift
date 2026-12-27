import LodyDesignSystem
import UIKit

/// Cached typography, symbols, and localized accessibility strings shared across all
/// `ChatListView` cells and section headers so scrolling allocates zero fonts or localized lookups.
@MainActor
enum ChatListStyleCache {
  private static var cachedCategory: UIContentSizeCategory?
  private(set) static var bodyFont: UIFont = LodyTextStyle.body.uiFont
  private(set) static var bodyEmphasisFont: UIFont = LodyTextStyle.bodyEmphasis.uiFont
  private(set) static var calloutFont: UIFont = LodyTextStyle.callout.uiFont
  private(set) static var calloutSemiboldFont: UIFont = .systemFont(ofSize: LodyTextStyle.callout.size, weight: .semibold)
  private(set) static var footnoteFont: UIFont = LodyTextStyle.footnote.uiFont
  private(set) static var footnoteMonoFont: UIFont = .monospacedDigitSystemFont(ofSize: LodyTextStyle.footnote.size, weight: .regular)
  private(set) static var groupLabelFont: UIFont = LodyTextStyle.groupLabel.uiFont
  private(set) static var captionFont: UIFont = LodyTextStyle.caption.uiFont

  private(set) static var bodyLineHeight: CGFloat = LodyTextStyle.body.lineHeight
  private(set) static var calloutLineHeight: CGFloat = LodyTextStyle.callout.lineHeight
  private(set) static var footnoteLineHeight: CGFloat = LodyTextStyle.footnote.lineHeight
  private(set) static var groupLabelLineHeight: CGFloat = LodyTextStyle.groupLabel.lineHeight

  private static var footnoteWidthCache = BoundedCache<String, CGFloat>(limit: 512)
  private static var footnoteMonoWidthCache = BoundedCache<String, CGFloat>(limit: 512)

  static func measureFootnoteWidth(_ text: String, monospacedDigits: Bool) -> CGFloat {
    if monospacedDigits {
      return footnoteMonoWidthCache.getOrInsert(text) {
        ceil((text as NSString).size(withAttributes: [.font: footnoteMonoFont]).width)
      }
    }
    return footnoteWidthCache.getOrInsert(text) {
      ceil((text as NSString).size(withAttributes: [.font: footnoteFont]).width)
    }
  }

  static func refreshFontsIfNeeded(for traits: UITraitCollection) {
    let category = traits.preferredContentSizeCategory
    guard cachedCategory != category else { return }
    cachedCategory = category
    footnoteWidthCache.removeAll()
    footnoteMonoWidthCache.removeAll()
    func scaled(_ style: LodyTextStyle) -> (size: CGFloat, lineHeight: CGFloat) {
      let metrics = UIFontMetrics(forTextStyle: style.dynamicType.uiTextStyle)
      return (metrics.scaledValue(for: style.size, compatibleWith: traits), ceil(metrics.scaledValue(for: style.lineHeight, compatibleWith: traits)))
    }
    let body = scaled(.body)
    let callout = scaled(.callout)
    let footnote = scaled(.footnote)
    let group = scaled(.groupLabel)
    let caption = scaled(.caption)

    bodyFont = .systemFont(ofSize: body.size, weight: .regular)
    bodyEmphasisFont = .systemFont(ofSize: body.size, weight: .medium)
    calloutFont = .systemFont(ofSize: callout.size, weight: .regular)
    calloutSemiboldFont = .systemFont(ofSize: callout.size, weight: .semibold)
    footnoteFont = .systemFont(ofSize: footnote.size, weight: .regular)
    footnoteMonoFont = .monospacedDigitSystemFont(ofSize: footnote.size, weight: .regular)
    groupLabelFont = .systemFont(ofSize: group.size, weight: .medium)
    captionFont = .systemFont(ofSize: caption.size, weight: .medium)

    bodyLineHeight = max(ceil(bodyFont.lineHeight), body.lineHeight)
    calloutLineHeight = max(ceil(calloutFont.lineHeight), callout.lineHeight)
    footnoteLineHeight = max(ceil(footnoteFont.lineHeight), footnote.lineHeight)
    groupLabelLineHeight = max(ceil(groupLabelFont.lineHeight), group.lineHeight)
  }

  // Template icons cached once.
  static let alertIcon: UIImage? = LodyIcon.alert.uiImage?.withRenderingMode(.alwaysTemplate)
  static let handIcon: UIImage? = LodyIcon.hand.uiImage?.withRenderingMode(.alwaysTemplate)
  static let sessionIcon: UIImage? = LodyIcon.session.uiImage?.withRenderingMode(.alwaysTemplate)
  static let folderIcon: UIImage? = LodyIcon.folder.uiImage?.withRenderingMode(.alwaysTemplate)
  static let branchIcon: UIImage? = LodyIcon.branch.uiImage?.withRenderingMode(.alwaysTemplate)
  static let githubIcon: UIImage? = LodyIcon.github.uiImage?.withRenderingMode(.alwaysTemplate)
  static let pinIcon: UIImage? = LodyIcon.pin.uiImage?.withRenderingMode(.alwaysTemplate)
  static let composeIcon: UIImage? = LodyIcon.compose.uiImage?.withRenderingMode(.alwaysTemplate)

  static let rowChevronImage: UIImage? = UIImage(
    systemName: "chevron.right",
    withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
  )
  static let sectionChevronImage: UIImage? = UIImage(
    systemName: "chevron.right",
    withConfiguration: UIImage.SymbolConfiguration(pointSize: 10, weight: .semibold)
  )
  static let valueSymbolConfig = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
  private static var valueSymbolCache: [String: UIImage] = [:]

  static func valueSymbol(_ name: String) -> UIImage? {
    guard !name.isEmpty else { return nil }
    if let cached = valueSymbolCache[name] { return cached }
    guard let image = UIImage(systemName: name, withConfiguration: valueSymbolConfig) else { return nil }
    valueSymbolCache[name] = image
    return image
  }

  // Localized static strings cached once.
  static let listExpanded = String(localized: "native.list.expanded", bundle: .lody)
  static let listCollapsed = String(localized: "native.list.collapsed", bundle: .lody)
  static let treeExpand = String(localized: "home.tree.expand", bundle: .lody)
  static let treeCollapse = String(localized: "home.tree.collapse", bundle: .lody)
  static let treeExpanded = String(localized: "home.tree.expanded", bundle: .lody)
  static let treeCollapsed = String(localized: "home.tree.collapsed", bundle: .lody)
  static let treeCountFormat = String(localized: "home.tree.count", bundle: .lody)
  static let statusMoveUp = String(localized: "home.status.moveUp", bundle: .lody)
  static let statusMoveDown = String(localized: "home.status.moveDown", bundle: .lody)

  private static let prStatusLabels: [String: String] = [
    "open": String(localized: "home.pr.open", bundle: .lody),
    "merged": String(localized: "home.pr.merged", bundle: .lody),
    "closed": String(localized: "home.pr.closed", bundle: .lody),
    "draft": String(localized: "home.pr.draft", bundle: .lody),
    "queued": String(localized: "home.pr.queued", bundle: .lody),
  ]

  private static let ciVerdictLabels: [String: String] = [
    "pass": String(localized: "home.ci.pass", bundle: .lody),
    "fail": String(localized: "home.ci.fail", bundle: .lody),
    "pending": String(localized: "home.ci.pending", bundle: .lody),
    "expected": String(localized: "home.ci.expected", bundle: .lody),
  ]

  static func pullRequestLabel(status: String, ci: String) -> String? {
    guard let pr = prStatusLabels[status] else { return nil }
    if let verdict = PullRequestCI(rawValue: ci), let ciLabel = ciVerdictLabels[verdict.rawValue] {
      return pr + ", " + ciLabel
    }
    return pr
  }

  nonisolated static func isValidPRStatus(_ status: String) -> Bool {
    switch status {
    case "open", "draft", "merged", "closed", "queued": true
    default: false
    }
  }
}

/// Reusable UIKit owner avatar matching `ChatOwnerAvatar` without SwiftUI `@State`/`.task`.
@MainActor
private final class ChatOwnerAvatarUIView: UIView {
  private let imageView = UIImageView()
  private let initialLabel = UILabel()
  private var boundImageString: String?
  private var boundURL: URL?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    clipsToBounds = true
    backgroundColor = LodyUIColor.fillSecondary

    imageView.contentMode = .scaleAspectFill
    imageView.isHidden = true
    addSubview(imageView)

    initialLabel.textAlignment = .center
    initialLabel.textColor = LodyUIColor.textSecondary
    addSubview(initialLabel)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(_ member: WorkspaceMember?, traits: UITraitCollection) {
    guard let member else {
      if !isHidden { isHidden = true }
      boundImageString = nil
      boundURL = nil
      if imageView.image != nil { imageView.image = nil }
      return
    }
    if isHidden { isHidden = false }

    if let imageString = member.image, !imageString.isEmpty {
      if imageString == boundImageString && !imageView.isHidden && imageView.image != nil {
        return
      }
      boundImageString = imageString
      let nextURL = LodyListPhoto.url(imageString)
      boundURL = nextURL
      if let url = nextURL {
        if let immediate = LodyListPhoto.image(for: url, shape: .original, ready: { [weak self] image in
          guard let self, self.boundURL == url else { return }
          self.imageView.image = image
          self.imageView.isHidden = false
          self.initialLabel.isHidden = true
        }) {
          imageView.image = immediate
          if imageView.isHidden { imageView.isHidden = false }
          if !initialLabel.isHidden { initialLabel.isHidden = true }
          return
        }
      }
    } else {
      boundImageString = nil
      boundURL = nil
    }
    imageView.image = nil
    imageView.isHidden = true
    initialLabel.isHidden = false
    updateInitial(member.name, traits: traits)
  }

  private func updateInitial(_ name: String, traits: UITraitCollection) {
    ChatListStyleCache.refreshFontsIfNeeded(for: traits)
    initialLabel.font = ChatListStyleCache.captionFont
    let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
    let first = trimmed.first.map { String($0).uppercased() } ?? "?"
    if initialLabel.text != first { initialLabel.text = first }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    layer.cornerRadius = bounds.height / 2
    imageView.frame = bounds
    initialLabel.frame = bounds
  }
}

/// Reusable UIKit attention glyph (`.failed`, `.waiting`, `.working`, `.unread`) without SwiftUI.
@MainActor
private final class ChatAttentionUIView: UIView {
  private var iconView: UIImageView?
  private var workingGrid: LodyWorkingGridView?
  private var dotView: UIView?
  private var current: Attention?

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    isHidden = true
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func ensureIconView() -> UIImageView {
    if let iconView { return iconView }
    let view = UIImageView()
    view.contentMode = .scaleAspectFit
    addSubview(view)
    iconView = view
    setNeedsLayout()
    return view
  }

  private func ensureDotView() -> UIView {
    if let dotView { return dotView }
    let view = UIView()
    view.backgroundColor = LodyUIColor.accentDefault
    view.layer.cornerRadius = LodySize.dot / 2
    addSubview(view)
    dotView = view
    setNeedsLayout()
    return view
  }

  func apply(_ attention: Attention?) {
    guard attention != current else { return }
    current = attention
    guard let attention else {
      isHidden = true
      iconView?.isHidden = true
      workingGrid?.isHidden = true
      dotView?.isHidden = true
      return
    }
    isHidden = false
    switch attention {
    case .failed:
      let icon = ensureIconView()
      icon.image = ChatListStyleCache.alertIcon
      icon.tintColor = LodyUIColor.dangerDefault
      icon.isHidden = false
      workingGrid?.isHidden = true
      dotView?.isHidden = true
    case .waiting:
      let icon = ensureIconView()
      icon.image = ChatListStyleCache.handIcon
      icon.tintColor = LodyUIColor.accentDefault
      icon.isHidden = false
      workingGrid?.isHidden = true
      dotView?.isHidden = true
    case .working:
      iconView?.isHidden = true
      let grid: LodyWorkingGridView
      if let existing = workingGrid {
        grid = existing
      } else {
        grid = LodyWorkingGridView()
        grid.update(color: LodyUIColor.accentDefault)
        addSubview(grid)
        workingGrid = grid
        setNeedsLayout()
      }
      grid.isHidden = false
      dotView?.isHidden = true
    case .unread:
      iconView?.isHidden = true
      workingGrid?.isHidden = true
      ensureDotView().isHidden = false
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let markSize = Attention.size
    let markFrame = CGRect(
      x: (bounds.width - markSize) / 2,
      y: (bounds.height - markSize) / 2,
      width: markSize,
      height: markSize
    )
    iconView?.frame = markFrame
    workingGrid?.frame = markFrame
    let dot = LodySize.dot
    dotView?.frame = CGRect(
      x: (bounds.width - dot) / 2,
      y: (bounds.height - dot) / 2,
      width: dot,
      height: dot
    )
  }
}

/// Accessible row surface hosting the row's single VoiceOver element while allowing child buttons
/// (folded family toggle / first-child collapse gutter) to receive direct touch hits.
/// Accessibility label/value are computed lazily on demand so scrolling performs zero formatting work.
@MainActor
private final class ChatListAccessibleSurface: UIView {
  var labelProvider: (() -> String?)?
  var valueProvider: (() -> String?)?
  var onActivateAction: (() -> Void)?
  var onExpandOrCollapse: (() -> Void)?
  var expandCollapseTitle: String?
  var onMoveUp: (() -> Void)?
  var onMoveDown: (() -> Void)?

  override var accessibilityLabel: String? {
    get { labelProvider?() ?? super.accessibilityLabel }
    set { super.accessibilityLabel = newValue }
  }

  override var accessibilityValue: String? {
    get { valueProvider?() ?? super.accessibilityValue }
    set { super.accessibilityValue = newValue }
  }

  override var accessibilityCustomActions: [UIAccessibilityCustomAction]? {
    get {
      var actions: [UIAccessibilityCustomAction] = []
      if let title = expandCollapseTitle, let action = onExpandOrCollapse {
        actions.append(UIAccessibilityCustomAction(name: title) { _ in action(); return true })
      }
      if let moveUp = onMoveUp {
        actions.append(UIAccessibilityCustomAction(name: ChatListStyleCache.statusMoveUp) { _ in moveUp(); return true })
      }
      if let moveDown = onMoveDown {
        actions.append(UIAccessibilityCustomAction(name: ChatListStyleCache.statusMoveDown) { _ in moveDown(); return true })
      }
      return actions.isEmpty ? nil : actions
    }
    set {}
  }

  override func accessibilityActivate() -> Bool {
    guard let onActivateAction else { return super.accessibilityActivate() }
    onActivateAction()
    return true
  }
}

/// Shared pure-UIKit base cell eliminating `UICollectionViewListCell`'s automatic content and
/// background configuration churn on every dequeue and state transition.
@MainActor
class ChatListBaseCell: UICollectionViewListCell {
  private static let clearBackground: UIBackgroundConfiguration = .clear()
  private var lastAppliedBgColor: UIColor = .clear
  /// Monotonic per-item render version set by `ChatListView` so `willDisplay` detects stale
  /// prefetched cells in O(1) without re-running diffable snapshots.
  var boundItemVersion: Int = -1

  override init(frame: CGRect) {
    super.init(frame: frame)
    isAccessibilityElement = false
    automaticallyUpdatesContentConfiguration = false
    automaticallyUpdatesBackgroundConfiguration = false
    backgroundConfiguration = Self.clearBackground
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func applyBackgroundColor(_ targetColor: UIColor) {
    guard lastAppliedBgColor !== targetColor else { return }
    lastAppliedBgColor = targetColor
    if targetColor === UIColor.clear {
      backgroundConfiguration = Self.clearBackground
    } else {
      var background = Self.clearBackground
      background.backgroundColor = targetColor
      backgroundConfiguration = background
    }
  }

  func resolvedFittingWidth(_ proposed: CGFloat) -> CGFloat {
    proposed > 0 ? proposed : max(bounds.width, 320)
  }
}

/// Pure UIKit conversation list row cell. Reuses subviews in-place with O(1) height calculation,
/// zero SwiftUI hosting, zero `GeometryReader`, zero live `.saturation()` shaders, and cached PR bitmaps.
@MainActor
final class ChatListSessionCell: ChatListBaseCell {
  static let chevronSize = LodyIconSize.xs
  static let railWidth = LodySpacing.xxs / 2
  static let railX = LodyLayout.listEdgeX + chevronSize / 2
  static let childLevel = LodyLayout.childIndent - LodyLayout.screenPaddingX
  static let childIndent = LodyLayout.listEdgeX + childLevel

  /// Single source of truth for session row presentation and geometry, shared by
  /// `LayoutSignature`, `configure`, and `measureRow(for:)` so height/visibility never drift.
  struct SessionRowPresentation: Equatable {
    let nested: Bool
    let lastChild: Bool
    let project: String
    let branch: String
    let hasPR: Bool
    let snippet: String?
    let hasDetailLine: Bool
    let attention: Attention?
    let showInlinePR: Bool
    let showDetailPR: Bool
    let showsFamilyToggle: Bool
    let isPlaceholder: Bool

    init(row: LodyListRow, details: ChatRowDetails, expanded: Bool?) {
      let nested = !row.parentId.isEmpty
      let isPlaceholder = !row.placeholderTargetId.isEmpty
      let project = !isPlaceholder && details.contains(.project) ? row.place : ""
      let branch = !isPlaceholder && details.contains(.branch) ? row.branch : ""
      let hasPR = !isPlaceholder && details.contains(.pullRequest) && ChatListStyleCache.isValidPRStatus(row.prStatus)
      let snippet: String? = (!isPlaceholder && row.wrapSubtitle && !row.subtitle.isEmpty) ? row.subtitle : nil
      let hasDetailLine = snippet == nil && (!project.isEmpty || !branch.isEmpty)
      let attention = isPlaceholder ? nil : Attention(tint: row.imageTint, unread: row.unread)
      self.nested = nested
      self.lastChild = nested && row.lastChild
      self.project = project
      self.branch = branch
      self.hasPR = hasPR
      self.snippet = snippet
      self.hasDetailLine = hasDetailLine
      self.attention = attention
      self.showInlinePR = hasPR && attention == nil && (snippet != nil || !hasDetailLine)
      self.showDetailPR = hasPR && hasDetailLine
      self.showsFamilyToggle = expanded == false
      self.isPlaceholder = isPlaceholder
    }
  }

  /// Exact set of inputs that determine a session cell's height. Used by `ChatListView`'s
  /// O(visible) in-place reconfigure fast path so height-changing updates never clip or overlap.
  struct LayoutSignature: Equatable {
    let nested: Bool
    let lastChild: Bool
    let showsFamilyToggle: Bool
    let snippet: String?
    let hasDetailLine: Bool
    let hasDetailPR: Bool
    let isPlaceholder: Bool

    init(row: LodyListRow, details: ChatRowDetails, expanded: Bool?) {
      let p = SessionRowPresentation(row: row, details: details, expanded: expanded)
      self.nested = p.nested
      self.lastChild = p.lastChild
      self.showsFamilyToggle = p.showsFamilyToggle
      self.snippet = p.snippet
      self.hasDetailLine = p.hasDetailLine
      self.hasDetailPR = p.showDetailPR
      self.isPlaceholder = p.isPlaceholder
    }
  }

  private struct RowMetrics {
    let nested: Bool
    let titleHeight: CGFloat
    let secondHeight: CGFloat
    let stackHeight: CGFloat
    let openerHeight: CGFloat
    let familyHeight: CGFloat
    let bottomMargin: CGFloat
    var totalHeight: CGFloat { openerHeight + familyHeight + bottomMargin }
  }

  private struct RailSignature: Equatable {
    let bounds: CGRect
    let turn: CGFloat
    let lastChild: Bool
    let hasCollapse: Bool
  }

  private let surface = ChatListAccessibleSurface()
  let titleLabel = UILabel()
  private var attentionView: ChatAttentionUIView?
  private(set) var inlinePRView: UIImageView?
  private var valueSymbolView: UIImageView?
  private let valueLabel = UILabel()
  private var ownerAvatar: ChatOwnerAvatarUIView?

  private var snippetLabel: UILabel?
  private let placeIconView = UIImageView()
  private let projectLabel = UILabel()
  private var branchIconView: UIImageView?
  private var branchLabel: UILabel?
  private(set) var detailPRView: UIImageView?

  private var railLayer: CAShapeLayer?
  private var lastRailSignature: RailSignature?
  private var collapseGutterButton: UIButton?
  private var collapseChevronView: UIImageView?

  private var familyToggleButton: UIButton?
  private var familyChevronView: UIImageView?
  private var familyCountLabel: UILabel?
  private var familyAttentionView: ChatAttentionUIView?

  private var row = LodyListRow()
  private var details = ChatRowDetails.defaults
  private var presentation = SessionRowPresentation(row: LodyListRow(), details: .defaults, expanded: nil)
  private var owner: WorkspaceMember?
  private var muted = false
  private var expanded: Bool?
  private var hasCollapseFamily = false
  private var boundRepoString = ""
  private var boundRepoIconURL: URL?
  private var onToggle: (() -> Void)?
  private var onCollapseFamily: (() -> Void)?
  private var currentHighlightColor: UIColor = LodyUIColor.fillPressed
  private var isCurrentSelected = false
  /// Set once per cell by `ChatListView` to avoid per-dequeue closure allocations.
  var onActivateRow: ((String) -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)

    surface.isAccessibilityElement = true
    surface.accessibilityTraits = .button
    contentView.addSubview(surface)

    titleLabel.numberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.isUserInteractionEnabled = false
    surface.addSubview(titleLabel)

    valueLabel.numberOfLines = 1
    valueLabel.textColor = LodyUIColor.textTertiary
    valueLabel.isUserInteractionEnabled = false
    valueLabel.isHidden = true
    surface.addSubview(valueLabel)

    placeIconView.contentMode = .scaleAspectFill
    placeIconView.clipsToBounds = true
    placeIconView.isUserInteractionEnabled = false
    placeIconView.isHidden = true
    surface.addSubview(placeIconView)

    projectLabel.numberOfLines = 1
    projectLabel.lineBreakMode = .byTruncatingTail
    projectLabel.textColor = LodyUIColor.textSecondary
    projectLabel.isUserInteractionEnabled = false
    projectLabel.isHidden = true
    surface.addSubview(projectLabel)

    // Wire lazy accessibility closures once per cell (zero closure allocations per dequeue).
    surface.onActivateAction = { [weak self] in
      guard let self else { return }
      self.onActivateRow?(self.row.id)
    }
    surface.labelProvider = { [weak self] in
      guard let self else { return nil }
      if !self.row.placeholderTargetId.isEmpty {
        return "\(self.row.title), \(String(localized: "home.status.placeholderParent", bundle: .lody))"
      }
      if let ownerName = self.owner?.name, !ownerName.isEmpty {
        return ownerName + ", " + self.row.title
      }
      return self.row.title
    }
    surface.valueProvider = { [weak self] in
      guard let self else { return nil }
      let p = self.details.contains(.project) ? self.row.place : ""
      let b = self.details.contains(.branch) ? self.row.branch : ""
      let pr = self.details.contains(.pullRequest) ? ChatListStyleCache.pullRequestLabel(status: self.row.prStatus, ci: self.row.prCI) : nil
      var valueParts: [String] = []
      if !self.row.badge.isEmpty { valueParts.append(self.row.badge) }
      if !p.isEmpty { valueParts.append(p) }
      if !b.isEmpty { valueParts.append(b) }
      if let pr { valueParts.append(pr) }
      if let exp = self.expanded {
        let count = String.localizedStringWithFormat(ChatListStyleCache.treeCountFormat, self.row.childCount)
        let state = exp ? ChatListStyleCache.treeExpanded : ChatListStyleCache.treeCollapsed
        let summary = exp ? "" : self.row.collapsedSummary
        let familyText = [count, state, summary].filter { !$0.isEmpty }.joined(separator: ", ")
        if !familyText.isEmpty { valueParts.append(familyText) }
      }
      if !self.row.accessibilityValue.isEmpty { valueParts.append(self.row.accessibilityValue) }
      return valueParts.isEmpty ? nil : valueParts.joined(separator: ", ")
    }

    lodyObserveTraitChanges([.userInterfaceStyle, .preferredContentSizeCategory]) { (cell: ChatListSessionCell, _) in
      cell.refreshAppearanceForTraits()
    }
  }

  private func ensureAttentionView() -> ChatAttentionUIView {
    if let existing = attentionView { return existing }
    let view = ChatAttentionUIView()
    surface.addSubview(view)
    attentionView = view
    return view
  }

  private func ensureInlinePRView() -> UIImageView {
    if let existing = inlinePRView { return existing }
    let view = UIImageView()
    view.contentMode = .topLeft
    view.isUserInteractionEnabled = false
    surface.addSubview(view)
    inlinePRView = view
    return view
  }

  private func ensureDetailPRView() -> UIImageView {
    if let existing = detailPRView { return existing }
    let view = UIImageView()
    view.contentMode = .topLeft
    view.isUserInteractionEnabled = false
    surface.addSubview(view)
    detailPRView = view
    return view
  }

  private func ensureValueSymbolView() -> UIImageView {
    if let existing = valueSymbolView { return existing }
    let view = UIImageView()
    view.contentMode = .scaleAspectFit
    view.tintColor = LodyUIColor.textTertiary
    view.isUserInteractionEnabled = false
    surface.addSubview(view)
    valueSymbolView = view
    return view
  }

  private func ensureOwnerAvatar() -> ChatOwnerAvatarUIView {
    if let existing = ownerAvatar { return existing }
    let view = ChatOwnerAvatarUIView()
    surface.addSubview(view)
    ownerAvatar = view
    return view
  }

  private func ensureBranchViews() -> (icon: UIImageView, label: UILabel) {
    if let icon = branchIconView, let label = branchLabel { return (icon, label) }
    let icon = UIImageView(image: ChatListStyleCache.branchIcon)
    icon.tintColor = LodyUIColor.iconTertiary
    icon.contentMode = .scaleAspectFit
    icon.isUserInteractionEnabled = false
    surface.addSubview(icon)

    let label = UILabel()
    label.numberOfLines = 1
    label.lineBreakMode = .byTruncatingMiddle
    label.textColor = LodyUIColor.textTertiary
    label.isUserInteractionEnabled = false
    surface.addSubview(label)

    branchIconView = icon
    branchLabel = label
    return (icon, label)
  }

  private func ensureSnippetLabel() -> UILabel {
    if let existing = snippetLabel { return existing }
    let label = UILabel()
    label.numberOfLines = 2
    label.lineBreakMode = .byTruncatingTail
    label.textColor = LodyUIColor.textSecondary
    label.isUserInteractionEnabled = false
    surface.addSubview(label)
    snippetLabel = label
    return label
  }

  private func ensureRailLayer() -> CAShapeLayer {
    if let existing = railLayer { return existing }
    let shape = CAShapeLayer()
    shape.fillColor = nil
    shape.lineWidth = Self.railWidth
    shape.lineCap = .round
    shape.lineJoin = .round
    surface.layer.insertSublayer(shape, at: 0)
    railLayer = shape
    return shape
  }

  private func ensureCollapseGutter() -> (button: UIButton, chevron: UIImageView) {
    if let button = collapseGutterButton, let chevron = collapseChevronView {
      return (button, chevron)
    }
    let button = UIButton(type: .custom)
    let chevron = UIImageView(image: ChatListStyleCache.rowChevronImage)
    chevron.tintColor = LodyUIColor.iconSecondary
    chevron.contentMode = .scaleAspectFit
    chevron.transform = CGAffineTransform(rotationAngle: .pi / 2)
    chevron.isUserInteractionEnabled = false
    button.addSubview(chevron)
    button.isAccessibilityElement = false
    button.addAction(UIAction { [weak self] _ in self?.onCollapseFamily?() }, for: .touchUpInside)
    surface.addSubview(button)
    collapseGutterButton = button
    collapseChevronView = chevron
    return (button, chevron)
  }

  private func ensureFamilyToggle() -> (button: UIButton, chevron: UIImageView, count: UILabel, attention: ChatAttentionUIView) {
    if let button = familyToggleButton,
       let chevron = familyChevronView,
       let count = familyCountLabel,
       let attention = familyAttentionView {
      return (button, chevron, count, attention)
    }
    let button = UIButton(type: .custom)
    let chevron = UIImageView(image: ChatListStyleCache.rowChevronImage)
    chevron.tintColor = LodyUIColor.iconSecondary
    chevron.contentMode = .scaleAspectFit
    chevron.isUserInteractionEnabled = false
    button.addSubview(chevron)

    let count = UILabel()
    count.numberOfLines = 1
    count.textColor = LodyUIColor.textSecondary
    count.isUserInteractionEnabled = false
    button.addSubview(count)

    let attention = ChatAttentionUIView()
    button.addSubview(attention)

    button.isAccessibilityElement = false
    button.addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .touchUpInside)
    surface.addSubview(button)
    familyToggleButton = button
    familyChevronView = chevron
    familyCountLabel = count
    familyAttentionView = attention
    return (button, chevron, count, attention)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func prepareForReuse() {
    super.prepareForReuse()
    boundRepoString = ""
    boundRepoIconURL = nil
    onToggle = nil
    onCollapseFamily = nil
    surface.onExpandOrCollapse = nil
    surface.onMoveUp = nil
    surface.onMoveDown = nil
  }

  func configure(
    row: LodyListRow,
    details: ChatRowDetails,
    owner: WorkspaceMember?,
    muted: Bool,
    current: Bool,
    pressedColor: UIColor,
    expanded: Bool?,
    onToggle: (() -> Void)?,
    collapseFamily: (() -> Void)?,
    moveUp: (() -> Void)?,
    moveDown: (() -> Void)?
  ) {
    self.row = row
    self.details = details
    self.owner = owner
    self.muted = muted
    self.expanded = expanded
    self.hasCollapseFamily = collapseFamily != nil
    self.onToggle = onToggle
    self.onCollapseFamily = collapseFamily
    self.currentHighlightColor = pressedColor
    self.isCurrentSelected = current

    ChatListStyleCache.refreshFontsIfNeeded(for: traitCollection)
    let presentation = SessionRowPresentation(row: row, details: details, expanded: expanded)
    self.presentation = presentation
    let nested = presentation.nested
    let project = presentation.project
    let branch = presentation.branch
    let snippet = presentation.snippet
    let hasDetailLine = presentation.hasDetailLine
    let attention = presentation.attention
    let showInlinePR = presentation.showInlinePR
    let showDetailPR = presentation.showDetailPR

    applyFonts()
    let isPlaceholder = presentation.isPlaceholder
    titleLabel.textColor = (muted || isPlaceholder) ? LodyUIColor.textTertiary : LodyUIColor.textPrimary
    if titleLabel.text != row.title { titleLabel.text = row.title }

    if let attention {
      ensureAttentionView().apply(attention)
    } else {
      attentionView?.apply(nil)
    }

    applyPRIcon()

    let showTrailingMeta = !isPlaceholder && attention == nil && (showInlinePR || !row.value.isEmpty)
    if showTrailingMeta && !row.valueSymbol.isEmpty, let symbol = ChatListStyleCache.valueSymbol(row.valueSymbol) {
      let view = ensureValueSymbolView()
      view.image = symbol
      view.tintColor = row.valueSymbolTint == "warning" ? LodyUIColor.warningDefault : LodyUIColor.iconTertiary
      view.isHidden = false
    } else {
      valueSymbolView?.isHidden = true
    }
    if showTrailingMeta && !row.value.isEmpty {
      valueLabel.font = ChatListStyleCache.footnoteMonoFont
      if valueLabel.text != row.value { valueLabel.text = row.value }
      valueLabel.isHidden = false
    } else {
      valueLabel.isHidden = true
    }

    if let owner, !isPlaceholder {
      ensureOwnerAvatar().configure(owner, traits: traitCollection)
    } else {
      ownerAvatar?.configure(nil, traits: traitCollection)
    }

    if let snippet {
      let label = ensureSnippetLabel()
      label.font = ChatListStyleCache.footnoteFont
      if label.text != snippet { label.text = snippet }
      label.isHidden = false
      placeIconView.isHidden = true
      projectLabel.isHidden = true
      branchIconView?.isHidden = true
      branchLabel?.isHidden = true
    } else if hasDetailLine {
      snippetLabel?.isHidden = true
      if !project.isEmpty {
        projectLabel.font = ChatListStyleCache.footnoteFont
        if projectLabel.text != project { projectLabel.text = project }
        projectLabel.isHidden = false
        placeIconView.isHidden = false
        configurePlaceIcon(row: row)
      } else {
        placeIconView.isHidden = true
        projectLabel.isHidden = true
        boundRepoIconURL = nil
      }
      if !branch.isEmpty {
        let branchViews = ensureBranchViews()
        branchViews.label.font = ChatListStyleCache.footnoteFont
        if branchViews.label.text != branch { branchViews.label.text = branch }
        branchViews.icon.isHidden = false
        branchViews.label.isHidden = false
      } else {
        branchIconView?.isHidden = true
        branchLabel?.isHidden = true
      }
    } else {
      snippetLabel?.isHidden = true
      placeIconView.isHidden = true
      projectLabel.isHidden = true
      branchIconView?.isHidden = true
      branchLabel?.isHidden = true
      boundRepoIconURL = nil
    }

    if nested && hasCollapseFamily {
      let gutter = ensureCollapseGutter()
      gutter.button.isHidden = false
    } else {
      collapseGutterButton?.isHidden = true
    }

    let showFamilyToggle = expanded == false
    if showFamilyToggle {
      let family = ensureFamilyToggle()
      family.button.isHidden = false
      family.count.font = ChatListStyleCache.footnoteMonoFont
      family.count.text = String.localizedStringWithFormat(ChatListStyleCache.treeCountFormat, row.childCount)
      family.attention.apply(Attention(tint: row.collapsedImageTint, unread: row.collapsedUnread))
    } else {
      familyToggleButton?.isHidden = true
      familyAttentionView?.apply(nil)
    }

    if surface.accessibilityIdentifier != row.id {
      surface.accessibilityIdentifier = row.id
    }
    let nextTraits: UIAccessibilityTraits = current ? [.button, .selected] : [.button]
    if surface.accessibilityTraits != nextTraits {
      surface.accessibilityTraits = nextTraits
    }
    if let expanded {
      surface.expandCollapseTitle = expanded ? ChatListStyleCache.treeCollapse : ChatListStyleCache.treeExpand
      surface.onExpandOrCollapse = onToggle
    } else if let collapseFamily {
      surface.expandCollapseTitle = ChatListStyleCache.treeCollapse
      surface.onExpandOrCollapse = collapseFamily
    } else {
      surface.expandCollapseTitle = nil
      surface.onExpandOrCollapse = nil
    }
    surface.onMoveUp = moveUp
    surface.onMoveDown = moveDown

    applyBackgroundColor(highlightedOrSelected: isHighlighted || isSelected)
    setNeedsLayout()
  }

  private func configurePlaceIcon(row: LodyListRow) {
    if row.placeIsRepo {
      if placeIconView.layer.cornerRadius != LodyIconSize.xxs / 5 {
        placeIconView.layer.cornerRadius = LodyIconSize.xxs / 5
      }
      if !row.repository.isEmpty && row.repository == boundRepoString && placeIconView.image != nil && placeIconView.image !== ChatListStyleCache.githubIcon {
        return
      }
      boundRepoString = row.repository
      let url = RepositoryImages.url(row.repository)
      boundRepoIconURL = url
      if let url {
        if let mutedImage = RepositoryImages.image(for: url, ready: { [weak self] image in
          guard let self, self.boundRepoIconURL == url else { return }
          self.placeIconView.tintColor = nil
          self.placeIconView.image = image
        }) {
          placeIconView.tintColor = nil
          placeIconView.image = mutedImage
          return
        }
      }
      placeIconView.tintColor = LodyUIColor.iconSecondary
      placeIconView.image = ChatListStyleCache.githubIcon
    } else {
      boundRepoString = ""
      boundRepoIconURL = nil
      if placeIconView.layer.cornerRadius != 0 { placeIconView.layer.cornerRadius = 0 }
      placeIconView.tintColor = LodyUIColor.iconSecondary
      placeIconView.image = row.placeIsChat ? ChatListStyleCache.sessionIcon : ChatListStyleCache.folderIcon
    }
  }

  private func applyFonts() {
    if presentation.nested {
      titleLabel.font = row.unread ? ChatListStyleCache.calloutSemiboldFont : ChatListStyleCache.calloutFont
    } else {
      titleLabel.font = row.unread ? ChatListStyleCache.bodyEmphasisFont : ChatListStyleCache.bodyFont
    }
    valueLabel.font = ChatListStyleCache.footnoteMonoFont
    snippetLabel?.font = ChatListStyleCache.footnoteFont
    projectLabel.font = ChatListStyleCache.footnoteFont
    branchLabel?.font = ChatListStyleCache.footnoteFont
    familyCountLabel?.font = ChatListStyleCache.footnoteMonoFont
  }

  private func applyPRIcon() {
    if presentation.showInlinePR || presentation.showDetailPR {
      // `LodyPullRequestIcon.uiImage` caches rendered bitmaps by `(status, ci, size, traits)`.
      let prImage = LodyPullRequestIcon.uiImage(status: row.prStatus, ci: row.prCI, size: LodyIconSize.sm, traits: traitCollection)
      if presentation.showInlinePR {
        let view = ensureInlinePRView()
        view.image = prImage
        view.isHidden = false
        detailPRView?.isHidden = true
      } else {
        let view = ensureDetailPRView()
        view.image = prImage
        view.isHidden = false
        inlinePRView?.isHidden = true
      }
    } else {
      inlinePRView?.isHidden = true
      detailPRView?.isHidden = true
    }
  }

  private func refreshAppearanceForTraits() {
    ChatListStyleCache.refreshFontsIfNeeded(for: traitCollection)
    applyFonts()
    applyPRIcon()
    if let rail = railLayer, rail.path != nil {
      rail.strokeColor = LodyUIColor.borderDefault.resolvedColor(with: traitCollection).cgColor
    }
    setNeedsLayout()
  }

  override func updateConfiguration(using state: UICellConfigurationState) {
    super.updateConfiguration(using: state)
    applyBackgroundColor(highlightedOrSelected: state.isHighlighted || state.isSelected)
  }

  private func applyBackgroundColor(highlightedOrSelected: Bool) {
    let targetColor: UIColor
    if highlightedOrSelected {
      targetColor = currentHighlightColor
    } else if isCurrentSelected {
      targetColor = LodyUIColor.fillSelected
    } else {
      targetColor = .clear
    }
    applyBackgroundColor(targetColor)
  }

  private func measureRow(for width: CGFloat) -> RowMetrics {
    ChatListStyleCache.refreshFontsIfNeeded(for: traitCollection)
    let nested = !row.parentId.isEmpty
    let leading = nested ? Self.childIndent : LodyLayout.listEdgeX
    let trailingEdge = width - LodyLayout.listEdgeX
    let activeSnippet = (snippetLabel?.isHidden == false) ? snippetLabel : nil
    let hasDetail = !projectLabel.isHidden || branchLabel?.isHidden == false
    let titleH = nested ? ChatListStyleCache.calloutLineHeight : ChatListStyleCache.bodyLineHeight
    let secondH: CGFloat
    if let activeSnippet {
      let textW = max(1, trailingEdge - leading)
      let fitted = activeSnippet.sizeThatFits(CGSize(width: textW, height: ChatListStyleCache.footnoteLineHeight * 2 + 4)).height
      secondH = min(ceil(fitted), ChatListStyleCache.footnoteLineHeight * 2 + 2)
    } else if hasDetail {
      let hasDetailPR = detailPRView?.isHidden == false
      secondH = max(ChatListStyleCache.footnoteLineHeight, hasDetailPR ? LodyIconSize.sm : 0)
    } else {
      secondH = 0
    }
    let hasSecond = secondH > 0
    let vPad: CGFloat = hasSecond ? LodySpacing.sm : 0
    let stackH = titleH + (hasSecond ? LodySpacing.xxs + secondH : 0)
    let minH = nested ? LodySize.controlMd : LodySize.listRow
    let openerH = max(minH, ceil(stackH + vPad * 2))
    // A child's row and the family's end margin, so the line and the first child share one place.
    let familyH: CGFloat = (expanded == false) ? LodySize.controlMd + LodySpacing.sm : 0
    let bottomMargin: CGFloat = (nested && row.lastChild) ? LodySpacing.sm : 0
    return RowMetrics(
      nested: nested,
      titleHeight: titleH,
      secondHeight: secondH,
      stackHeight: stackH,
      openerHeight: openerH,
      familyHeight: familyH,
      bottomMargin: bottomMargin
    )
  }

  override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    // Delegate to super when archive multiselect accessories inset contentView width.
    guard accessories.isEmpty else { return super.preferredLayoutAttributesFitting(layoutAttributes) }
    let width = resolvedFittingWidth(layoutAttributes.frame.width)
    layoutAttributes.frame.size = CGSize(width: width, height: measureRow(for: width).totalHeight)
    return layoutAttributes
  }

  override func systemLayoutSizeFitting(
    _ targetSize: CGSize,
    withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
    verticalFittingPriority: UILayoutPriority
  ) -> CGSize {
    let width = resolvedFittingWidth(targetSize.width)
    return CGSize(width: width, height: measureRow(for: width).totalHeight)
  }

  override func sizeThatFits(_ size: CGSize) -> CGSize {
    let width = resolvedFittingWidth(size.width)
    return CGSize(width: width, height: measureRow(for: width).totalHeight)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let totalBounds = contentView.bounds
    surface.frame = totalBounds
    let width = totalBounds.width
    guard width > 0 else { return }

    let metrics = measureRow(for: width)
    let nested = metrics.nested
    let leadingX = nested ? Self.childIndent : LodyLayout.listEdgeX
    let trailingEdge = width - LodyLayout.listEdgeX
    let familyH = metrics.familyHeight
    // Never from the bounds: they still carry the old height while a fold animates, and the title
    // would jump by half the difference and slide back.
    let openerHeight = metrics.openerHeight

    let activeSnippet = (snippetLabel?.isHidden == false) ? snippetLabel : nil
    let hasBranch = branchLabel?.isHidden == false
    let hasDetail = !projectLabel.isHidden || hasBranch
    let titleH = metrics.titleHeight
    let secondH = metrics.secondHeight
    let stackTop = floor((openerHeight - metrics.stackHeight) / 2)

    // Line 1 trailing accessories (laid out right-to-left).
    var rightCursor = trailingEdge
    let titleMidY = stackTop + titleH / 2

    if let ownerAvatar, !ownerAvatar.isHidden {
      let s = LodyIconSize.md
      ownerAvatar.frame = CGRect(x: rightCursor - s, y: floor(titleMidY - s / 2), width: s, height: s)
      rightCursor = ownerAvatar.frame.minX - LodySpacing.sm
    }

    if let attentionView, !attentionView.isHidden {
      let s = LodyIconSize.md
      attentionView.frame = CGRect(x: rightCursor - s, y: floor(titleMidY - s / 2), width: s, height: s)
      rightCursor = attentionView.frame.minX - LodySpacing.sm
    } else {
      var trailingWidthUsed = false
      if !valueLabel.isHidden {
        let w = min(120, ChatListStyleCache.measureFootnoteWidth(valueLabel.text ?? "", monospacedDigits: true))
        let h = ChatListStyleCache.footnoteLineHeight
        valueLabel.frame = CGRect(x: rightCursor - w, y: floor(titleMidY - h / 2), width: w, height: h)
        rightCursor = valueLabel.frame.minX
        trailingWidthUsed = true
      }
      if let valueSymbolView, !valueSymbolView.isHidden {
        let s: CGFloat = 12
        let gap = trailingWidthUsed ? LodySpacing.xs : 0
        valueSymbolView.frame = CGRect(x: rightCursor - gap - s, y: floor(titleMidY - s / 2), width: s, height: s)
        rightCursor = valueSymbolView.frame.minX
        trailingWidthUsed = true
      }
      if let inlinePRView, !inlinePRView.isHidden {
        let s = LodyIconSize.sm
        let gap = trailingWidthUsed ? LodySpacing.xs : 0
        inlinePRView.frame = CGRect(x: rightCursor - gap - s, y: floor(titleMidY - s / 2), width: s, height: s)
        rightCursor = inlinePRView.frame.minX
        trailingWidthUsed = true
      }
      if trailingWidthUsed {
        rightCursor -= LodySpacing.sm
      }
    }

    let titleWidth = max(0, rightCursor - leadingX)
    titleLabel.frame = CGRect(x: leadingX, y: stackTop, width: titleWidth, height: titleH)

    // Line 2.
    let line2Top = stackTop + titleH + LodySpacing.xxs
    if let activeSnippet {
      activeSnippet.frame = CGRect(x: leadingX, y: line2Top, width: max(0, trailingEdge - leadingX), height: secondH)
    } else if hasDetail {
      let line2MidY = line2Top + secondH / 2
      var line2Right = trailingEdge
      if let detailPRView, !detailPRView.isHidden {
        let s = LodyIconSize.sm
        detailPRView.frame = CGRect(x: line2Right - s, y: floor(line2MidY - s / 2), width: s, height: s)
        line2Right = detailPRView.frame.minX - LodySpacing.sm
      }
      var leftCursor = leadingX
      let iconS = LodyIconSize.xxs
      let fnH = ChatListStyleCache.footnoteLineHeight

      let hasProject = !projectLabel.isHidden
      if hasProject {
        placeIconView.frame = CGRect(x: leftCursor, y: floor(line2MidY - iconS / 2), width: iconS, height: iconS)
        leftCursor += iconS + LodySpacing.xs
        let maxAvail = max(0, line2Right - leftCursor)
        let naturalProjectW = ChatListStyleCache.measureFootnoteWidth(projectLabel.text ?? "", monospacedDigits: false)
        let projectW: CGFloat
        if hasBranch {
          let branchReserve = LodySpacing.xs + iconS + LodySpacing.xs + 48
          projectW = min(naturalProjectW, max(40, maxAvail - branchReserve))
        } else {
          projectW = min(naturalProjectW, maxAvail)
        }
        projectLabel.frame = CGRect(x: leftCursor, y: floor(line2MidY - fnH / 2), width: projectW, height: fnH)
        leftCursor += projectW
      }
      if hasBranch, let branchIconView, let branchLabel {
        if hasProject { leftCursor += LodySpacing.xs + LodySpacing.xs }
        branchIconView.frame = CGRect(x: leftCursor, y: floor(line2MidY - iconS / 2), width: iconS, height: iconS)
        leftCursor += iconS + LodySpacing.xs
        let branchW = max(0, line2Right - leftCursor)
        branchLabel.frame = CGRect(x: leftCursor, y: floor(line2MidY - fnH / 2), width: branchW, height: fnH)
      }
    }

    // Folded family toggle.
    if let button = familyToggleButton, !button.isHidden,
       let chevron = familyChevronView,
       let countLabel = familyCountLabel,
       let attention = familyAttentionView {
      button.frame = CGRect(x: 0, y: openerHeight, width: width, height: familyH)
      let lineMidY = LodySize.controlMd / 2
      chevron.frame = CGRect(x: LodyLayout.listEdgeX, y: lineMidY - Self.chevronSize / 2, width: Self.chevronSize, height: Self.chevronSize)
      var familyRight = trailingEdge
      if !attention.isHidden {
        let s = LodyIconSize.md
        attention.frame = CGRect(x: familyRight - s, y: floor(lineMidY - s / 2), width: s, height: s)
        familyRight = attention.frame.minX - LodySpacing.sm
      }
      let countX = chevron.frame.maxX + LodySpacing.xs
      countLabel.frame = CGRect(
        x: countX,
        y: floor(lineMidY - ChatListStyleCache.footnoteLineHeight / 2),
        width: max(0, familyRight - countX),
        height: ChatListStyleCache.footnoteLineHeight
      )
    }

    // Nested tree rail & first-child collapse gutter.
    if nested {
      let rail = ensureRailLayer()
      let turn = titleLabel.frame.midY
      if hasCollapseFamily, let gutter = collapseGutterButton, let chevron = collapseChevronView {
        gutter.frame = CGRect(x: 0, y: 0, width: Self.childIndent, height: openerHeight)
        chevron.bounds = CGRect(x: 0, y: 0, width: Self.chevronSize, height: Self.chevronSize)
        chevron.center = CGPoint(x: Self.railX, y: turn)
      }
      let railSig = RailSignature(bounds: totalBounds, turn: turn, lastChild: row.lastChild, hasCollapse: hasCollapseFamily)
      if lastRailSignature != railSig || rail.path == nil {
        lastRailSignature = railSig
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = UIBezierPath()
        if hasCollapseFamily {
          if !row.lastChild {
            path.move(to: CGPoint(x: Self.railX, y: turn + Self.chevronSize / 2 + LodySpacing.xs))
            path.addLine(to: CGPoint(x: Self.railX, y: totalBounds.height))
          }
        } else if !row.lastChild {
          // Only the last child turns; the others pass one unbroken trunk.
          path.move(to: CGPoint(x: Self.railX, y: 0))
          path.addLine(to: CGPoint(x: Self.railX, y: totalBounds.height))
        } else {
          let fork = max(0, turn - LodySpacing.md)
          path.move(to: CGPoint(x: Self.railX, y: 0))
          path.addLine(to: CGPoint(x: Self.railX, y: fork))
          path.addCurve(
            to: CGPoint(x: Self.childIndent - LodySpacing.sm, y: turn),
            controlPoint1: CGPoint(x: Self.railX, y: turn - LodyRadius.sm),
            controlPoint2: CGPoint(x: Self.railX + LodySpacing.xs, y: turn)
          )
        }
        rail.frame = totalBounds
        rail.strokeColor = LodyUIColor.borderDefault.resolvedColor(with: traitCollection).cgColor
        rail.path = path.isEmpty ? nil : path.cgPath
        CATransaction.commit()
      }
    } else if let rail = railLayer, rail.path != nil {
      lastRailSignature = nil
      CATransaction.begin()
      CATransaction.setDisableActions(true)
      rail.path = nil
      CATransaction.commit()
    }
  }
}

/// Pure UIKit cell for `.header` / `.link` rows in `ChatListView`.
@MainActor
final class ChatListGroupHeaderCell: ChatListBaseCell {
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let attentionView = ChatAttentionUIView()
  private let badgeLabel = UILabel()
  private let composeButton = UIButton(type: .system)
  private var onAction: ((String) -> Void)?
  private var composeActionId: String?
  private var pressedColor: UIColor = LodyUIColor.fillPressed

  override init(frame: CGRect) {
    super.init(frame: frame)

    iconView.contentMode = .scaleAspectFit
    iconView.tintColor = LodyUIColor.iconPrimary
    contentView.addSubview(iconView)

    titleLabel.numberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.textColor = LodyUIColor.textTertiary
    contentView.addSubview(titleLabel)

    contentView.addSubview(attentionView)

    badgeLabel.numberOfLines = 1
    badgeLabel.textColor = LodyUIColor.textTertiary
    badgeLabel.isHidden = true
    contentView.addSubview(badgeLabel)

    composeButton.setImage(ChatListStyleCache.composeIcon, for: .normal)
    composeButton.tintColor = LodyUIColor.iconSecondary
    composeButton.isHidden = true
    composeButton.addAction(UIAction { [weak self] _ in
      guard let self, let id = self.composeActionId else { return }
      self.onAction?(id)
    }, for: .touchUpInside)
    contentView.addSubview(composeButton)
    contentView.accessibilityTraits = .header
    lodyObserveTraitChanges([.preferredContentSizeCategory]) { (cell: ChatListGroupHeaderCell, _) in
      ChatListStyleCache.refreshFontsIfNeeded(for: cell.traitCollection)
      cell.titleLabel.font = ChatListStyleCache.groupLabelFont
      cell.badgeLabel.font = ChatListStyleCache.footnoteMonoFont
      cell.setNeedsLayout()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(row: LodyListRow, expanded: Bool?, canToggle: Bool, pressedColor: UIColor, onAction: @escaping (String) -> Void) {
    self.onAction = onAction
    self.pressedColor = pressedColor
    ChatListStyleCache.refreshFontsIfNeeded(for: traitCollection)

    switch row.image {
    case "bubble.left": iconView.image = ChatListStyleCache.sessionIcon
    case "pin.fill": iconView.image = ChatListStyleCache.pinIcon
    default: iconView.image = ChatListStyleCache.folderIcon
    }
    titleLabel.font = ChatListStyleCache.groupLabelFont
    titleLabel.text = row.title

    let showBadge = (expanded == false || !canToggle) && !row.badge.isEmpty && row.badge != "0"
    if showBadge {
      attentionView.apply(Attention(tint: row.imageTint, unread: false))
      badgeLabel.font = ChatListStyleCache.footnoteMonoFont
      badgeLabel.text = row.badge
      badgeLabel.isHidden = false
    } else {
      attentionView.apply(nil)
      badgeLabel.isHidden = true
    }

    if let compose = row.menuActions.first(where: { $0.id == "newSession" || $0.id == "newChat" }) {
      composeActionId = compose.id
      composeButton.accessibilityLabel = compose.title
      composeButton.isHidden = false
    } else {
      composeActionId = nil
      composeButton.isHidden = true
    }

    contentView.accessibilityIdentifier = row.id
    if canToggle, let expanded {
      if expanded {
        contentView.accessibilityValue = ChatListStyleCache.listExpanded
      } else {
        contentView.accessibilityValue = [ChatListStyleCache.listCollapsed, row.badge].filter { !$0.isEmpty }.joined(separator: ", ")
      }
    } else {
      contentView.accessibilityValue = row.badge
    }
    setNeedsLayout()
  }

  override func updateConfiguration(using state: UICellConfigurationState) {
    super.updateConfiguration(using: state)
    applyBackgroundColor((state.isHighlighted || state.isSelected) ? pressedColor : .clear)
  }

  override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    layoutAttributes.frame.size = CGSize(width: resolvedFittingWidth(layoutAttributes.frame.width), height: LodySize.listRow)
    return layoutAttributes
  }

  override func systemLayoutSizeFitting(
    _ targetSize: CGSize,
    withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
    verticalFittingPriority: UILayoutPriority
  ) -> CGSize {
    CGSize(width: resolvedFittingWidth(targetSize.width), height: LodySize.listRow)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let width = contentView.bounds.width
    let height = contentView.bounds.height
    let midY = height / 2
    let iconSize = LodyIconSize.md
    iconView.frame = CGRect(x: LodyLayout.listEdgeX, y: floor(midY - iconSize / 2), width: iconSize, height: iconSize)

    var rightCursor = width - LodySpacing.xs
    if !composeButton.isHidden {
      let s = LodySize.touchTarget
      composeButton.frame = CGRect(x: rightCursor - s, y: floor(midY - s / 2), width: s, height: s)
      rightCursor = composeButton.frame.minX - LodySpacing.sm
    } else {
      rightCursor -= LodySpacing.xs
    }

    if !badgeLabel.isHidden {
      let w = ChatListStyleCache.measureFootnoteWidth(badgeLabel.text ?? "", monospacedDigits: true)
      let h = ChatListStyleCache.footnoteLineHeight
      badgeLabel.frame = CGRect(x: rightCursor - w, y: floor(midY - h / 2), width: w, height: h)
      rightCursor = badgeLabel.frame.minX - LodyLayout.listRowGap
      if !attentionView.isHidden {
        let s = Attention.size
        attentionView.frame = CGRect(x: rightCursor - s, y: floor(midY - s / 2), width: s, height: s)
        rightCursor = attentionView.frame.minX - LodySpacing.sm
      }
    }

    let titleX = iconView.frame.maxX + LodyLayout.listRowGap
    let titleH = ChatListStyleCache.groupLabelLineHeight
    titleLabel.frame = CGRect(x: titleX, y: floor(midY - titleH / 2), width: max(0, rightCursor - titleX), height: titleH)
  }
}

/// Pure UIKit cell for `.more` ("Show all settled...") rows in `ChatListView`.
@MainActor
final class ChatListMoreCell: ChatListBaseCell {
  private let titleLabel = UILabel()
  private var pressedColor: UIColor = LodyUIColor.fillPressed

  override init(frame: CGRect) {
    super.init(frame: frame)
    titleLabel.numberOfLines = 1
    titleLabel.textColor = LodyUIColor.textTertiary
    titleLabel.isAccessibilityElement = true
    titleLabel.accessibilityTraits = .button
    contentView.addSubview(titleLabel)
    lodyObserveTraitChanges([.preferredContentSizeCategory]) { (cell: ChatListMoreCell, _) in
      ChatListStyleCache.refreshFontsIfNeeded(for: cell.traitCollection)
      cell.titleLabel.font = ChatListStyleCache.bodyFont
      cell.setNeedsLayout()
    }
  }

  func configure(id: String, title: String, pressedColor: UIColor) {
    self.pressedColor = pressedColor
    ChatListStyleCache.refreshFontsIfNeeded(for: traitCollection)
    titleLabel.font = ChatListStyleCache.bodyFont
    titleLabel.text = title
    titleLabel.accessibilityIdentifier = id
    setNeedsLayout()
  }

  override func updateConfiguration(using state: UICellConfigurationState) {
    super.updateConfiguration(using: state)
    applyBackgroundColor((state.isHighlighted || state.isSelected) ? pressedColor : .clear)
  }

  override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
    layoutAttributes.frame.size = CGSize(width: resolvedFittingWidth(layoutAttributes.frame.width), height: LodySize.listRow)
    return layoutAttributes
  }

  override func systemLayoutSizeFitting(
    _ targetSize: CGSize,
    withHorizontalFittingPriority horizontalFittingPriority: UILayoutPriority,
    verticalFittingPriority: UILayoutPriority
  ) -> CGSize {
    CGSize(width: resolvedFittingWidth(targetSize.width), height: LodySize.listRow)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let x = ChatListSessionCell.childIndent
    titleLabel.frame = CGRect(x: x, y: 0, width: max(0, contentView.bounds.width - x - LodyLayout.listEdgeX), height: contentView.bounds.height)
  }
}

/// Shared model rendered identically by inline `ChatSectionHeaderCell` and floating `ChatPinnedHeaderHost`.
@MainActor
struct ChatSectionHeaderModel: Equatable {
  let id: String
  let title: String
  let repository: String
  let count: String
  let menu: [LodyListAction]
  let foldsEnabled: Bool
  let collapsed: Bool

  var hasMenu: Bool { !title.isEmpty && foldsEnabled && !menu.isEmpty }

  var accessibilityValue: String? {
    guard foldsEnabled else { return nil }
    let state = collapsed ? ChatListStyleCache.listCollapsed : ChatListStyleCache.listExpanded
    let shownCount = collapsed ? count : ""
    return [state, shownCount].filter { !$0.isEmpty }.joined(separator: ", ")
  }
}

/// Shared ⋯ menu button factory & configurator for inline and floating section headers.
@MainActor
enum ChatSectionMenuButton {
  private static let ellipsisImage: UIImage? = UIImage(
    systemName: "ellipsis",
    withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
  )
  private static let menuAccessibilityLabel = String(localized: "home.pins.menu", bundle: .lody)

  static func make() -> UIButton {
    let button = UIButton(type: .system)
    button.setImage(ellipsisImage, for: .normal)
    button.tintColor = LodyUIColor.iconSecondary
    button.showsMenuAsPrimaryAction = true
    button.accessibilityLabel = menuAccessibilityLabel
    button.isHidden = true
    return button
  }

  private static func menuElement(_ action: LodyListAction, onAction: @escaping (String) -> Void) -> UIMenuElement {
    let image = action.symbol.isEmpty ? nil : UIImage(systemName: action.symbol)
    if !action.children.isEmpty {
      return UIMenu(
        title: action.title,
        image: image,
        options: action.inline ? .displayInline : [],
        children: action.children.map { menuElement($0, onAction: onAction) }
      )
    }
    var attributes: UIMenuElement.Attributes = []
    if action.destructive { attributes.insert(.destructive) }
    if action.disabled { attributes.insert(.disabled) }
    return UIAction(title: action.title, image: image, attributes: attributes) { _ in
      onAction(action.id)
    }
  }

  static func configure(
    _ button: UIButton,
    actions: [LodyListAction],
    groupId: String,
    visible: Bool = true,
    onAction: @escaping (String) -> Void
  ) {
    button.accessibilityIdentifier = "label-menu:" + groupId
    button.menu = actions.isEmpty ? nil : UIMenu(children: actions.map { menuElement($0, onAction: onAction) })
    button.isHidden = !visible || actions.isEmpty
  }

  static func frame(in bounds: CGRect, safeTrailingX: CGFloat) -> CGRect {
    let size = LodySize.touchTarget
    return CGRect(x: safeTrailingX - LodySpacing.xs - size, y: bounds.midY - size / 2, width: size, height: size)
  }
}

/// Pure UIKit section title view shared by inline `ChatSectionHeaderCell` and floating `ChatPinnedHeaderHost`.
@MainActor
final class ChatSectionTitleView: UIView {
  private let tapButton = UIButton(type: .custom)
  private let repoIconView = UIImageView()
  private let titleLabel = UILabel()
  private let chevronView = UIImageView()
  private let countLabel = UILabel()

  private var text = ""
  private var repository = ""
  private var hasMenu = false
  private var collapsed: Bool?
  private var boundRepoURL: URL?
  private var onToggle: (() -> Void)?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear

    tapButton.addAction(UIAction { [weak self] _ in self?.onToggle?() }, for: .touchUpInside)
    tapButton.accessibilityTraits = .header
    addSubview(tapButton)

    repoIconView.contentMode = .scaleAspectFill
    repoIconView.clipsToBounds = true
    repoIconView.layer.cornerRadius = LodyIconSize.sm / 5
    repoIconView.isUserInteractionEnabled = false
    repoIconView.isHidden = true
    addSubview(repoIconView)

    titleLabel.numberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.textColor = LodyUIColor.textTertiary
    titleLabel.isUserInteractionEnabled = false
    titleLabel.isAccessibilityElement = false
    addSubview(titleLabel)

    chevronView.image = ChatListStyleCache.sectionChevronImage
    chevronView.tintColor = LodyUIColor.textTertiary
    chevronView.contentMode = .scaleAspectFit
    chevronView.isUserInteractionEnabled = false
    chevronView.isAccessibilityElement = false
    chevronView.isHidden = true
    addSubview(chevronView)

    countLabel.numberOfLines = 1
    countLabel.textColor = LodyUIColor.textTertiary
    countLabel.isUserInteractionEnabled = false
    countLabel.isAccessibilityElement = false
    countLabel.isHidden = true
    addSubview(countLabel)
    lodyObserveTraitChanges([.preferredContentSizeCategory]) { (view: ChatSectionTitleView, _) in
      ChatListStyleCache.refreshFontsIfNeeded(for: view.traitCollection)
      view.titleLabel.font = ChatListStyleCache.groupLabelFont
      view.countLabel.font = ChatListStyleCache.footnoteMonoFont
      view.setNeedsLayout()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  static func preferredHeight(for traits: UITraitCollection, hasText: Bool = true) -> CGFloat {
    guard hasText else { return LodySpacing.sm }
    ChatListStyleCache.refreshFontsIfNeeded(for: traits)
    let lineH = max(ChatListStyleCache.groupLabelLineHeight, LodyIconSize.sm)
    return max(28, ceil(lineH + LodySpacing.xs * 2))
  }

  func configure(
    _ model: ChatSectionHeaderModel,
    animated: Bool = false,
    onToggle: @escaping () -> Void
  ) {
    self.text = model.title
    self.repository = model.repository
    self.hasMenu = model.hasMenu
    self.onToggle = onToggle

    ChatListStyleCache.refreshFontsIfNeeded(for: traitCollection)
    if model.title.isEmpty {
      tapButton.isHidden = true
      repoIconView.isHidden = true
      titleLabel.isHidden = true
      chevronView.isHidden = true
      countLabel.isHidden = true
      boundRepoURL = nil
      self.collapsed = nil
      setNeedsLayout()
      return
    }

    tapButton.isHidden = false
    tapButton.isUserInteractionEnabled = model.foldsEnabled
    tapButton.accessibilityLabel = model.title
    tapButton.accessibilityIdentifier = "label:" + model.id
    tapButton.accessibilityValue = model.accessibilityValue

    titleLabel.isHidden = false
    titleLabel.font = ChatListStyleCache.groupLabelFont
    if titleLabel.text != model.title { titleLabel.text = model.title }

    if !model.repository.isEmpty {
      repoIconView.isHidden = false
      let url = RepositoryImages.url(model.repository)
      if url != boundRepoURL || repoIconView.image == nil {
        boundRepoURL = url
        if let url {
          if let cached = LodyListPhoto.image(for: url, shape: .original, ready: { [weak self] image in
            guard let self, self.boundRepoURL == url else { return }
            self.repoIconView.tintColor = nil
            self.repoIconView.image = image
          }) {
            repoIconView.tintColor = nil
            repoIconView.image = cached
          } else {
            repoIconView.tintColor = LodyUIColor.iconSecondary
            repoIconView.image = ChatListStyleCache.githubIcon
          }
        } else {
          repoIconView.tintColor = LodyUIColor.iconSecondary
          repoIconView.image = ChatListStyleCache.githubIcon
        }
      }
    } else {
      repoIconView.isHidden = true
      boundRepoURL = nil
    }

    let nextCollapsed: Bool? = model.foldsEnabled ? model.collapsed : nil
    let targetTransform: CGAffineTransform = (nextCollapsed == false) ? CGAffineTransform(rotationAngle: .pi / 2) : .identity
    chevronView.isHidden = nextCollapsed == nil
    if animated && self.collapsed != nil && self.collapsed != nextCollapsed && window != nil && !UIAccessibility.isReduceMotionEnabled {
      UIView.animate(withDuration: 0.3, delay: 0, usingSpringWithDamping: 0.85, initialSpringVelocity: 0, options: [.beginFromCurrentState]) {
        self.chevronView.transform = targetTransform
      }
    } else {
      chevronView.transform = targetTransform
    }
    self.collapsed = nextCollapsed

    let showCount = model.foldsEnabled && model.collapsed && !model.count.isEmpty && model.count != "0"
    countLabel.isHidden = !showCount
    if showCount {
      countLabel.font = ChatListStyleCache.footnoteMonoFont
      if countLabel.text != model.count { countLabel.text = model.count }
    }
    setNeedsLayout()
  }

  override func sizeThatFits(_ size: CGSize) -> CGSize {
    CGSize(width: size.width, height: Self.preferredHeight(for: traitCollection, hasText: !text.isEmpty))
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard !text.isEmpty else { return }
    let width = bounds.width
    let height = bounds.height
    let trailingReserve: CGFloat = hasMenu ? LodySize.touchTarget + LodySpacing.xs : 0
    tapButton.frame = CGRect(x: 0, y: 0, width: max(0, width - trailingReserve), height: height)

    let midY = height / 2
    var x = LodyLayout.listEdgeX
    let maxRight = max(x, width - LodyLayout.listEdgeX - trailingReserve)

    if !repoIconView.isHidden {
      let s = LodyIconSize.sm
      repoIconView.frame = CGRect(x: x, y: floor(midY - s / 2), width: s, height: s)
      x += s + LodySpacing.xs
    }

    var trailingReserved: CGFloat = 0
    let chevronW: CGFloat = 10
    if !chevronView.isHidden { trailingReserved += LodySpacing.xs + chevronW }
    var countW: CGFloat = 0
    if !countLabel.isHidden {
      countW = ChatListStyleCache.measureFootnoteWidth(countLabel.text ?? "", monospacedDigits: true)
      trailingReserved += LodySpacing.xs + countW
    }

    let maxTitleW = max(0, maxRight - x - trailingReserved)
    let titleH = ChatListStyleCache.groupLabelLineHeight
    let titleW = min(maxTitleW, ceil(titleLabel.sizeThatFits(CGSize(width: maxTitleW, height: titleH)).width))
    titleLabel.frame = CGRect(x: x, y: floor(midY - titleH / 2), width: titleW, height: titleH)
    x += titleW

    if !chevronView.isHidden {
      x += LodySpacing.xs
      chevronView.bounds = CGRect(x: 0, y: 0, width: chevronW, height: chevronW)
      chevronView.center = CGPoint(x: x + chevronW / 2, y: midY)
      x += chevronW
    }
    if !countLabel.isHidden {
      x += LodySpacing.xs
      let countH = ChatListStyleCache.footnoteLineHeight
      countLabel.frame = CGRect(x: x, y: floor(midY - countH / 2), width: countW, height: countH)
    }
  }
}
