import LodyDesignSystem
import UIKit

/// Linear-inspired floating Liquid Glass bottom navigation bar:
/// - Leading capsule holds the user's pinned destinations (icon-only with sliding selection pill)
///   plus a trailing expand trigger (`↕`) that opens `HomeNavigationMenuPanel`. When viewing a
///   collapsed destination (Today, Pull Requests, Schedules by default), the expand slot highlights
///   and shows `[activeIcon ↕]` so the active destination stays visible without cluttering the bar.
/// - Trailing circular Liquid Glass button holds the primary create action on the same row.
@MainActor
final class HomeBottomBar: UIView {
  enum Style {
    case compact
    case pad

    var height: CGFloat {
      switch self {
      case .compact: 54
      case .pad: 44
      }
    }

    var horizontalMargin: CGFloat { 16 }

    var gap: CGFloat {
      switch self {
      case .compact: 12
      case .pad: 10
      }
    }

    var preferredSlotWidth: CGFloat {
      switch self {
      case .compact: 70
      case .pad: 46
      }
    }

    var pillPaddingX: CGFloat { 4 }

    var selectionInsetY: CGFloat { 4 }

    var selectionInsetX: CGFloat {
      switch self {
      case .compact: 2
      case .pad: 2
      }
    }

    var iconSide: CGFloat {
      switch self {
      case .compact: 22
      case .pad: 20
      }
    }

    var createAccessibilityIdentifier: String {
      switch self {
      case .compact: "home-new-session"
      case .pad: "home-create"
      }
    }
  }

  let style: Style
  var onSelect: ((HomeTab) -> Void)?
  var onOpenMenu: (() -> Void)?
  var onCreate: (() -> Void)?
  var onDebug: (() -> Void)?

  var barLayout: HomeBarLayout {
    didSet {
      guard barLayout != oldValue else { return }
      rebuildSlots(animated: window != nil && !UIAccessibility.isReduceMotionEnabled)
    }
  }

  var selectedDestination: HomeTab = .chats {
    didSet {
      guard selectedDestination != oldValue else { return }
      applySelection(animated: window != nil && !UIAccessibility.isReduceMotionEnabled)
    }
  }

  var pillAnchorView: UIView { pillGlass }
  var createAnchorView: UIView { createButton }

  private let glassContainer: UIVisualEffectView?
  private let pillGlass = UIVisualEffectView(effect: LodyGlass.effect(interactive: true))
  private let selectionPill = UIView()
  private let slotsStack = UIStackView()
  private var tabButtons: [HomeTab: HomeBarSlotControl] = [:]
  private let moreButton: HomeBarMoreControl
  private let createButton = UIButton(configuration: .lodyGlass())
  private var pillPreferredWidthConstraint: NSLayoutConstraint?
  private var pillHeightConstraint: NSLayoutConstraint?
  private var hasLaidOutSelection = false

  init(style: Style, layout: HomeBarLayout = HomeBarPreferences.load()) {
    self.style = style
    self.barLayout = layout
    self.moreButton = HomeBarMoreControl(style: style)
    if let containerEffect = LodyGlass.containerEffect(spacing: style.gap) {
      self.glassContainer = UIVisualEffectView(effect: containerEffect)
    } else {
      self.glassContainer = nil
    }
    super.init(frame: .zero)
    setupViews()
    rebuildSlots(animated: false)
    applySelection(animated: false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func setupViews() {
    backgroundColor = .clear
    clipsToBounds = false

    let hostView: UIView
    if let glassContainer {
      glassContainer.translatesAutoresizingMaskIntoConstraints = false
      addSubview(glassContainer)
      NSLayoutConstraint.activate([
        glassContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
        glassContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
        glassContainer.topAnchor.constraint(equalTo: topAnchor),
        glassContainer.bottomAnchor.constraint(equalTo: bottomAnchor),
      ])
      hostView = glassContainer.contentView
    } else {
      hostView = self
    }

    pillGlass.translatesAutoresizingMaskIntoConstraints = false
    pillGlass.lodySetCorners(.capsule())
    pillGlass.accessibilityIdentifier = "home-bottom-pill"
    if #unavailable(iOS 26.0) {
      pillGlass.layer.borderWidth = 0.5
      pillGlass.layer.borderColor = LodyUIColor.borderSubtle.cgColor
      pillGlass.layer.shadowColor = UIColor.black.cgColor
      pillGlass.layer.shadowOpacity = 0.12
      pillGlass.layer.shadowRadius = 10
      pillGlass.layer.shadowOffset = CGSize(width: 0, height: 4)
    }
    hostView.addSubview(pillGlass)

    selectionPill.backgroundColor = LodyUIColor.fillSelected
    selectionPill.isUserInteractionEnabled = false
    selectionPill.lodySetCorners(.capsule())
    pillGlass.contentView.addSubview(selectionPill)

    slotsStack.axis = .horizontal
    slotsStack.distribution = .fillEqually
    slotsStack.alignment = .fill
    slotsStack.spacing = 0
    slotsStack.translatesAutoresizingMaskIntoConstraints = false
    pillGlass.contentView.addSubview(slotsStack)

    moreButton.accessibilityIdentifier = "home-tab-more"
    moreButton.addAction(UIAction { [weak self] _ in
      self?.onOpenMenu?()
    }, for: .touchUpInside)

    createButton.translatesAutoresizingMaskIntoConstraints = false
    createButton.accessibilityIdentifier = style.createAccessibilityIdentifier
    createButton.addAction(UIAction { [weak self] _ in
      self?.onCreate?()
    }, for: .primaryActionTriggered)
    if #unavailable(iOS 26.0) {
      createButton.layer.shadowColor = UIColor.black.cgColor
      createButton.layer.shadowOpacity = 0.12
      createButton.layer.shadowRadius = 10
      createButton.layer.shadowOffset = CGSize(width: 0, height: 4)
    }
    hostView.addSubview(createButton)

    let preferredWidth = pillGlass.widthAnchor.constraint(equalToConstant: preferredPillWidth())
    preferredWidth.priority = .defaultHigh
    pillPreferredWidthConstraint = preferredWidth
    pillHeightConstraint = heightAnchor.constraint(equalToConstant: style.height)

    NSLayoutConstraint.activate([
      pillHeightConstraint!,
      pillGlass.leadingAnchor.constraint(equalTo: hostView.leadingAnchor, constant: style.horizontalMargin),
      pillGlass.topAnchor.constraint(equalTo: hostView.topAnchor),
      pillGlass.bottomAnchor.constraint(equalTo: hostView.bottomAnchor),
      preferredWidth,
      pillGlass.trailingAnchor.constraint(lessThanOrEqualTo: createButton.leadingAnchor, constant: -style.gap),

      slotsStack.leadingAnchor.constraint(equalTo: pillGlass.contentView.leadingAnchor, constant: style.pillPaddingX),
      slotsStack.trailingAnchor.constraint(equalTo: pillGlass.contentView.trailingAnchor, constant: -style.pillPaddingX),
      slotsStack.topAnchor.constraint(equalTo: pillGlass.contentView.topAnchor),
      slotsStack.bottomAnchor.constraint(equalTo: pillGlass.contentView.bottomAnchor),

      createButton.trailingAnchor.constraint(equalTo: hostView.trailingAnchor, constant: -style.horizontalMargin),
      createButton.centerYAnchor.constraint(equalTo: hostView.centerYAnchor),
      createButton.widthAnchor.constraint(equalToConstant: style.height),
      createButton.heightAnchor.constraint(equalToConstant: style.height),
    ])

    lodyObserveTraitChanges([.userInterfaceStyle]) { [weak self] _, _ in
      self?.refreshBorderColors()
    }
  }

  private func refreshBorderColors() {
    guard #unavailable(iOS 26.0) else { return }
    pillGlass.layer.borderColor = LodyUIColor.borderSubtle.cgColor
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    updateSelectionPillFrame(animated: false)
    if #unavailable(iOS 26.0) {
      createButton.updateCapsuleShadowPathIfNeeded()
    }
  }

  /// Only the pill and create button take touches; content scrolls freely through the gap.
  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    if pillGlass.alpha > 0.01, pillGlass.isUserInteractionEnabled {
      let inPill = pillGlass.convert(point, from: self)
      if pillGlass.bounds.contains(inPill) { return true }
    }
    let inCreate = createButton.convert(point, from: self)
    return createButton.bounds.contains(inCreate)
  }

  func attachScrollEdge(to scrollView: UIScrollView?) {
    if let scrollView { LodyScrollEdges.floatingControls(scrollView) }
    LodyScrollEdges.shape(self, around: scrollView, edge: .bottom)
  }

  func setMenuExpanded(_ expanded: Bool, animated: Bool) {
    pillGlass.isUserInteractionEnabled = !expanded
    let changes = {
      self.pillGlass.alpha = expanded ? 0 : 1
    }
    if animated, !UIAccessibility.isReduceMotionEnabled {
      UIView.animate(
        withDuration: expanded ? 0.14 : 0.20,
        delay: 0,
        options: [.beginFromCurrentState, .curveEaseInOut],
        animations: changes
      )
    } else {
      changes()
    }
  }

  private func preferredPillWidth() -> CGFloat {
    let slotCount = barLayout.pinned.count + 1
    return CGFloat(slotCount) * style.preferredSlotWidth + style.pillPaddingX * 2
  }

  private func rebuildSlots(animated: Bool) {
    slotsStack.arrangedSubviews.forEach { view in
      slotsStack.removeArrangedSubview(view)
      view.removeFromSuperview()
    }
    tabButtons.removeAll()

    for tab in barLayout.pinned {
      let control = HomeBarSlotControl(tab: tab, style: style)
      control.addAction(UIAction { [weak self] _ in
        self?.onSelect?(tab)
      }, for: .touchUpInside)
      if tab == .settings {
        control.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(settingsLongPressed(_:))))
      }
      tabButtons[tab] = control
      slotsStack.addArrangedSubview(control)
    }
    slotsStack.addArrangedSubview(moreButton)
    pillPreferredWidthConstraint?.constant = preferredPillWidth()

    let applyLayout = {
      self.layoutIfNeeded()
      self.applySelection(animated: false)
    }
    if animated {
      UIView.lodySpring(duration: 0.28, bounce: 0.10, options: [.beginFromCurrentState, .allowUserInteraction]) {
        applyLayout()
      }
    } else {
      applyLayout()
    }
  }

  private func applySelection(animated: Bool) {
    let activeInPinned = barLayout.isPinned(selectedDestination)
    for (tab, button) in tabButtons {
      button.setSelected(tab == selectedDestination)
    }
    moreButton.configure(activeCollapsed: activeInPinned ? nil : selectedDestination)

    // Keep create button enabled and styled consistently across states; on Schedules it adds a schedule.
    var create = UIButton.Configuration.lodyGlass()
    create.image = LodyIcon.compose.uiImage?.withRenderingMode(.alwaysTemplate)
    create.baseForegroundColor = LodyUIColor.accentFg
    createButton.configuration = create
    let labelKey = selectedDestination == .schedules ? "schedules.new" : "tabs.newSession"
    createButton.accessibilityLabel = String(localized: String.LocalizationValue(labelKey), bundle: .lody)

    updateSelectionPillFrame(animated: animated && hasLaidOutSelection)
  }

  private func targetSelectionControl() -> UIView? {
    if let button = tabButtons[selectedDestination] {
      return button
    }
    return moreButton
  }

  private func updateSelectionPillFrame(animated: Bool) {
    guard let target = targetSelectionControl() else {
      selectionPill.isHidden = true
      return
    }
    let converted = pillGlass.contentView.convert(target.bounds, from: target)
    guard converted.width > 0, converted.height > 0 else { return }
    let frame = converted.insetBy(dx: style.selectionInsetX, dy: style.selectionInsetY)
    selectionPill.isHidden = false
    if animated, !UIAccessibility.isReduceMotionEnabled {
      UIView.lodySpring(duration: 0.28, bounce: 0.14, options: [.beginFromCurrentState, .allowUserInteraction]) {
        self.selectionPill.frame = frame
      }
    } else {
      selectionPill.frame = frame
    }
    hasLaidOutSelection = true
  }

  @objc private func settingsLongPressed(_ gesture: UILongPressGestureRecognizer) {
    guard gesture.state == .began else { return }
    onDebug?()
  }
}

/// Icon-only pinned destination button inside `HomeBottomBar`.
@MainActor
private final class HomeBarSlotControl: UIControl {
  let tab: HomeTab
  private let iconView = UIImageView()
  private var active = false

  init(tab: HomeTab, style: HomeBottomBar.Style) {
    self.tab = tab
    super.init(frame: .zero)
    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconView.contentMode = .scaleAspectFit
    iconView.image = tab.icon.uiImage?.withRenderingMode(.alwaysTemplate)
    iconView.isUserInteractionEnabled = false
    addSubview(iconView)
    NSLayoutConstraint.activate([
      iconView.centerXAnchor.constraint(equalTo: centerXAnchor),
      iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: style.iconSide),
      iconView.heightAnchor.constraint(equalToConstant: style.iconSide),
    ])
    isAccessibilityElement = true
    accessibilityIdentifier = "home-tab-\(tab)"
    accessibilityLabel = tab.title
    accessibilityTraits = .button
    applyTint()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func setSelected(_ selected: Bool) {
    active = selected
    accessibilityTraits = selected ? [.button, .selected] : .button
    applyTint()
  }

  override var isHighlighted: Bool {
    didSet {
      let scale: CGFloat = isHighlighted ? 0.90 : 1
      let alpha: CGFloat = isHighlighted ? 0.72 : 1
      if UIAccessibility.isReduceMotionEnabled {
        iconView.alpha = alpha
      } else {
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
          self.iconView.transform = CGAffineTransform(scaleX: scale, y: scale)
          self.iconView.alpha = alpha
        }
      }
    }
  }

  private func applyTint() {
    iconView.tintColor = active ? LodyUIColor.accentFg : LodyUIColor.iconSecondary
  }
}

/// Trailing expand/menu slot inside `HomeBottomBar`. Shows a clean `↕` when a pinned tab is active,
/// or `[activeIcon ↕]` when a collapsed destination (e.g. Today, PRs, Schedules) is active.
@MainActor
private final class HomeBarMoreControl: UIControl {
  private let style: HomeBottomBar.Style
  private let contentStack = UIStackView()
  private let activeIconView = UIImageView()
  private let chevronView = UIImageView()

  init(style: HomeBottomBar.Style) {
    self.style = style
    super.init(frame: .zero)
    contentStack.axis = .horizontal
    contentStack.alignment = .center
    contentStack.spacing = 2
    contentStack.isUserInteractionEnabled = false
    contentStack.translatesAutoresizingMaskIntoConstraints = false
    addSubview(contentStack)

    activeIconView.contentMode = .scaleAspectFit
    activeIconView.translatesAutoresizingMaskIntoConstraints = false
    let iconSide = style.iconSide - 2
    NSLayoutConstraint.activate([
      activeIconView.widthAnchor.constraint(equalToConstant: iconSide),
      activeIconView.heightAnchor.constraint(equalToConstant: iconSide),
    ])

    chevronView.contentMode = .scaleAspectFit
    chevronView.translatesAutoresizingMaskIntoConstraints = false

    contentStack.addArrangedSubview(activeIconView)
    contentStack.addArrangedSubview(chevronView)

    NSLayoutConstraint.activate([
      contentStack.centerXAnchor.constraint(equalTo: centerXAnchor),
      contentStack.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])

    isAccessibilityElement = true
    configure(activeCollapsed: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(activeCollapsed: HomeTab?) {
    let menuTitle = String(localized: "home.bar.more", bundle: .lody)
    if let tab = activeCollapsed {
      activeIconView.isHidden = false
      activeIconView.image = tab.icon.uiImage?.withRenderingMode(.alwaysTemplate)
      activeIconView.tintColor = LodyUIColor.accentFg
      let chevronPoint: CGFloat = style == .compact ? 11 : 10
      chevronView.image = UIImage(
        systemName: "chevron.up.chevron.down",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: chevronPoint, weight: .semibold)
      )
      chevronView.tintColor = LodyUIColor.accentFg
      accessibilityLabel = "\(tab.title), \(menuTitle)"
      accessibilityTraits = [.button, .selected]
    } else {
      activeIconView.isHidden = true
      activeIconView.image = nil
      let chevronPoint: CGFloat = style == .compact ? 15 : 13
      chevronView.image = UIImage(
        systemName: "chevron.up.chevron.down",
        withConfiguration: UIImage.SymbolConfiguration(pointSize: chevronPoint, weight: .semibold)
      )
      chevronView.tintColor = LodyUIColor.iconSecondary
      accessibilityLabel = menuTitle
      accessibilityTraits = .button
    }
  }

  override var isHighlighted: Bool {
    didSet {
      let scale: CGFloat = isHighlighted ? 0.90 : 1
      let alpha: CGFloat = isHighlighted ? 0.72 : 1
      if UIAccessibility.isReduceMotionEnabled {
        contentStack.alpha = alpha
      } else {
        UIView.animate(withDuration: 0.12, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
          self.contentStack.transform = CGAffineTransform(scaleX: scale, y: scale)
          self.contentStack.alpha = alpha
        }
      }
    }
  }
}
