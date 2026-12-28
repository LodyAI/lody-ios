import AnchoredOverlayKit
import UIKit

extension UIColor {
  /// The scrim behind the `+` overlay's media pages.
  static let lodyOverlayDim = UIColor { traits in
    UIColor.black.withAlphaComponent(traits.userInterfaceStyle == .dark ? 0.45 : 0.25)
  }
}

/// App-owned actions/localization; layout and controls belong to the overlay kit.
@MainActor enum ChatAttachmentMenu {
  static var mediaActionAppearance: OverlayActionAppearance {
    .clearGlass(backingColor: .black.withAlphaComponent(0.60))
  }

  static var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

  /// The `+` menu's radius; its pages share it as their top radius.
  static var menuRadius: CGFloat { isPhone ? 44 : 34 }

  /// Tallest an @ category page grows to while searching (also capped by the room above the keyboard).
  static let searchMaxHeight: CGFloat = 520

  /// Native menu proportions (as the system's iOS 26 menus): roomier rows and icon discs on
  /// iPhone, a denser grid on iPad. Every page of the overlay shares them.
  static var metrics: OverlayControlMetrics {
    var metrics = OverlayControlMetrics()
    if isPhone {
      metrics.diameter = 40
      metrics.rowHeight = 64
      metrics.symbolSize = 15
      metrics.labelGap = 17
    } else {
      metrics.diameter = 44
      metrics.rowHeight = 58
      metrics.symbolSize = 18
    }
    metrics.menuRadius = menuRadius
    return metrics
  }

  /// The @ categories the menu offers as pushed pages, in the @ panel's order.
  static let referenceCategories = ["role", "shortcut", "skill", "session"]

  /// Categories with something to list; skills always show, as at the @ panel's root.
  static func references(in items: [ChatMentionItem]?) -> [String] {
    guard let items else { return [] }
    return referenceCategories.filter { category in
      category == "skill" || items.contains { $0.kind != "category" && $0.category == category }
    }
  }

  enum Action: String, CaseIterable {
    case recentPhotos, takePhoto, files, mcp
    var image: String {
      switch self {
      case .recentPhotos: return "photo"
      case .takePhoto: return "camera"
      case .files: return "paperclip"
      case .mcp: return "powerplug"
      }
    }
  }
}

/// Root view of the composer `+` popover: attachment items, the @ categories (Agent Roles, prompt
/// shortcuts, skills, conversations) that push their lists, and a separated MCP entry when the
/// workspace has servers. Scrolls when the overlay caps its height.
@MainActor
final class ChatAttachmentMenuView: UIView, OverlayContentSizing {
  private let metrics: OverlayControlMetrics
  private let scroll = UIScrollView()
  private let stack = UIStackView()
  private let referenceSeparator = UIView()
  private let referenceStack = UIStackView()
  private let mcpSeparator = UIView()
  private let mcpButton = UIButton(type: .custom)
  private let mcpLabel = UILabel()
  private let onSelect: (ChatAttachmentMenu.Action) -> Void
  private let onReference: (String) -> Void
  private var references: [String] = []
  private var referencesEnabled = true

  init(mcp: ChatComposerMcpState?, references: [String], referencesEnabled: Bool,
       metrics: OverlayControlMetrics = ChatAttachmentMenu.metrics,
       onSelect: @escaping (ChatAttachmentMenu.Action) -> Void, onReference: @escaping (String) -> Void) {
    self.metrics = metrics
    self.onSelect = onSelect
    self.onReference = onReference
    super.init(frame: .zero)
    scroll.alwaysBounceVertical = false
    // The panel crosses the Home Indicator while it morphs; system insets would shift the rows.
    scroll.contentInsetAdjustmentBehavior = .never
    scroll.showsHorizontalScrollIndicator = false
    scroll.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scroll)
    stack.axis = .vertical
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)
    NSLayoutConstraint.activate([
      scroll.topAnchor.constraint(equalTo: topAnchor),
      scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
      scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: metrics.menuVerticalInset),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -metrics.menuVerticalInset),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
    ])

    let attachmentActions: [ChatAttachmentMenu.Action] = [.recentPhotos, .takePhoto, .files]
    for action in attachmentActions {
      let title = String(localized: String.LocalizationValue("native.chat.composer." + action.rawValue), bundle: .lody)
      stack.addArrangedSubview(makeRow(
        title: title,
        systemImage: action.image,
        identifier: "attachment-menu-" + action.rawValue,
        trailingChevron: false
      ) {
        onSelect(action)
      })
    }

    Self.configureSeparator(referenceSeparator)
    stack.addArrangedSubview(referenceSeparator)
    referenceStack.axis = .vertical
    stack.addArrangedSubview(referenceStack)
    self.references = references
    self.referencesEnabled = referencesEnabled
    rebuildReferences()

    Self.configureSeparator(mcpSeparator)
    stack.addArrangedSubview(mcpSeparator)

    configureMcpButton()
    stack.addArrangedSubview(mcpButton)
    updateMcp(mcp)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func overlayHeight(forWidth width: CGFloat) -> CGFloat {
    let size = stack.systemLayoutSizeFitting(
      CGSize(width: max(width, 1), height: UIView.layoutFittingCompressedSize.height),
      withHorizontalFittingPriority: .required,
      verticalFittingPriority: .fittingSizeLevel
    )
    return ceil(size.height + metrics.menuVerticalInset * 2)
  }

  func updateMcp(_ mcp: ChatComposerMcpState?) {
    let visible = mcp?.hasServers == true
    mcpSeparator.isHidden = !visible
    mcpButton.isHidden = !visible
    guard let mcp, visible else { return }
    let title = SessionMcpLogic.menuLabel(selectedCount: mcp.selectedCount)
    mcpLabel.text = title
    mcpButton.accessibilityLabel = title
    mcpButton.isEnabled = !mcp.disabled
  }

  /// Rebuilds the @ category rows when the offered categories change. Returns whether the
  /// menu's natural height changed, so the host can resize the overlay.
  @discardableResult
  func updateReferences(_ categories: [String], enabled: Bool) -> Bool {
    guard categories != references || enabled != referencesEnabled else { return false }
    let resized = categories.count != references.count
    references = categories
    referencesEnabled = enabled
    rebuildReferences()
    return resized
  }

  private func rebuildReferences() {
    for row in referenceStack.arrangedSubviews {
      referenceStack.removeArrangedSubview(row)
      row.removeFromSuperview()
    }
    for category in references {
      let row = makeRow(
        title: ChatMentionPanel.title(category),
        systemImage: ChatMentionItem.glyphs[category] ?? "at",
        identifier: "attachment-menu-reference-" + category,
        trailingChevron: true
      ) { [weak self] in
        self?.onReference(category)
      }
      row.isEnabled = referencesEnabled
      referenceStack.addArrangedSubview(row)
    }
    referenceSeparator.isHidden = references.isEmpty
    referenceStack.isHidden = references.isEmpty
  }

  private static func configureSeparator(_ separator: UIView) {
    separator.backgroundColor = .separator.withAlphaComponent(0.35)
    separator.translatesAutoresizingMaskIntoConstraints = false
    separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale).isActive = true
  }

  private func configureMcpButton() {
    configureRow(
      button: mcpButton,
      label: mcpLabel,
      title: SessionMcpLogic.menuLabel(selectedCount: 0),
      systemImage: ChatAttachmentMenu.Action.mcp.image,
      identifier: "attachment-menu-mcp",
      trailingChevron: true
    ) { [weak self] in
      self?.onSelect(.mcp)
    }
  }

  private func makeRow(
    title: String,
    systemImage: String,
    identifier: String,
    trailingChevron: Bool,
    action: @escaping () -> Void
  ) -> UIButton {
    let button = UIButton(type: .custom)
    let label = UILabel()
    configureRow(
      button: button,
      label: label,
      title: title,
      systemImage: systemImage,
      identifier: identifier,
      trailingChevron: trailingChevron,
      action: action
    )
    return button
  }

  private func configureRow(
    button: UIButton,
    label: UILabel,
    title: String,
    systemImage: String,
    identifier: String,
    trailingChevron: Bool,
    action: @escaping () -> Void
  ) {
    button.accessibilityLabel = title
    button.accessibilityIdentifier = identifier
    button.addAction(UIAction { _ in action() }, for: .touchUpInside)
    button.configurationUpdateHandler = { control in
      control.alpha = !control.isEnabled || control.isHighlighted ? 0.55 : 1
    }

    let disc = ChatOverlayIconDisc(metrics: metrics)
    disc.setSymbol(systemImage)

    label.text = title
    label.font = .preferredFont(forTextStyle: .body)
    label.adjustsFontForContentSizeCategory = true
    label.textColor = .label
    label.translatesAutoresizingMaskIntoConstraints = false
    label.isUserInteractionEnabled = false
    label.isAccessibilityElement = false

    button.addSubview(disc)
    button.addSubview(label)

    var constraints: [NSLayoutConstraint] = [
      button.heightAnchor.constraint(greaterThanOrEqualToConstant: metrics.rowHeight),
      disc.leadingAnchor.constraint(equalTo: button.leadingAnchor, constant: metrics.menuSideInset),
      disc.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      label.leadingAnchor.constraint(equalTo: disc.trailingAnchor, constant: metrics.labelGap),
      label.centerYAnchor.constraint(equalTo: button.centerYAnchor),
      label.topAnchor.constraint(greaterThanOrEqualTo: button.topAnchor, constant: 12),
      label.bottomAnchor.constraint(lessThanOrEqualTo: button.bottomAnchor, constant: -12),
    ]

    if trailingChevron {
      let chevron = ChatOverlayIconDisc.chevron(metrics: metrics)
      button.addSubview(chevron)
      constraints += [
        chevron.trailingAnchor.constraint(equalTo: button.trailingAnchor, constant: -metrics.menuSideInset),
        chevron.centerYAnchor.constraint(equalTo: button.centerYAnchor),
        label.trailingAnchor.constraint(lessThanOrEqualTo: chevron.leadingAnchor, constant: -metrics.labelGap),
      ]
    } else {
      constraints.append(label.trailingAnchor.constraint(lessThanOrEqualTo: button.trailingAnchor, constant: -metrics.menuSideInset))
    }

    NSLayoutConstraint.activate(constraints)
  }
}

/// The overlay kit's menu icon: an SF Symbol (or a Role's emoji) on a faint disc.
@MainActor
final class ChatOverlayIconDisc: UIView {
  private let metrics: OverlayControlMetrics
  private let icon = UIImageView()

  init(metrics: OverlayControlMetrics) {
    self.metrics = metrics
    super.init(frame: .zero)
    backgroundColor = .label.withAlphaComponent(0.08)
    layer.cornerRadius = metrics.diameter / 2
    translatesAutoresizingMaskIntoConstraints = false
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    icon.preferredSymbolConfiguration = metrics.symbolConfiguration
    icon.tintColor = .label
    icon.contentMode = .center
    icon.translatesAutoresizingMaskIntoConstraints = false
    addSubview(icon)
    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: metrics.diameter),
      heightAnchor.constraint(equalToConstant: metrics.diameter),
      icon.centerXAnchor.constraint(equalTo: centerXAnchor),
      icon.centerYAnchor.constraint(equalTo: centerYAnchor),
      icon.widthAnchor.constraint(equalToConstant: metrics.symbolBox),
      icon.heightAnchor.constraint(equalToConstant: metrics.symbolBox),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func setSymbol(_ name: String) {
    icon.image = UIImage(systemName: name)
  }

  /// An emoji in its own colours, sized like the symbols.
  func setEmoji(_ emoji: String) {
    icon.image = ChatMentionItem.emojiImage(emoji, size: metrics.symbolBox)
  }

  /// The trailing disclosure chevron of a row that pushes a page.
  static func chevron(metrics: OverlayControlMetrics) -> UIImageView {
    let chevron = UIImageView(image: UIImage(systemName: "chevron.right"))
    chevron.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
    chevron.tintColor = .tertiaryLabel
    chevron.contentMode = .center
    chevron.translatesAutoresizingMaskIntoConstraints = false
    chevron.isUserInteractionEnabled = false
    chevron.widthAnchor.constraint(equalToConstant: metrics.symbolBox).isActive = true
    return chevron
  }
}
