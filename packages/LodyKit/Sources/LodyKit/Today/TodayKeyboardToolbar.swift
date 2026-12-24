import LodyDesignSystem
import UIKit

/// Floating Liquid Glass (iOS 26+) / elevated docked (iOS 16–18) UIKit inputAccessoryView for Today editing.
/// Never steals editor focus; surfaces high-frequency structural controls cleanly in the primary capsule,
/// routes secondary outliner actions through a labeled native `UIMenu`, and detaches keyboard dismissal.
@MainActor
final class TodayKeyboardToolbar: UIView, UIScrollViewDelegate {
  enum Action {
    case openSelectedMention
    case statusSelectedMention
    case indent
    case outdent
    case cycleTodo
    case triggerMention
    case moveUp
    case moveDown
    case newline
    case focusNode
    case toggleFold
    case convertToTask
    case multiSelect
    case nodeMenu
    case dismissKeyboard
  }

  enum TodoState: Equatable {
    case none
    case open
    case done
  }

  private enum IconRole {
    case primary
    case utility
    case toggleTodo
  }

  var onAction: ((Action) -> Void)?

  private static var usesFloatingGlass: Bool {
    if #available(iOS 26.0, *) { return true }
    return false
  }

  private static var preferredHeight: CGFloat {
    usesFloatingGlass ? 56 : 44
  }

  private let scrollView = UIScrollView()
  private let stack = UIStackView()
  private let mentionLeadingGroup = UIStackView()
  private let openMentionButton = UIButton(type: .system)
  private let statusMentionButton = UIButton(type: .system)
  private let mentionDivider = UIView()
  private let dismissButton = UIButton(type: .system)

  // iOS 26+ floating Liquid Glass chrome.
  private var glassContainerView: UIVisualEffectView?
  private var leadingGlassView: UIVisualEffectView?
  private var dismissGlassView: UIVisualEffectView?

  // Legacy (iOS 16.4–18) docked bar chrome & hardware-accelerated edge fades.
  private let topSeparator = UIView()
  private let dismissDivider = UIView()
  private let leadingFadeLayer = CAGradientLayer()
  private let trailingFadeLayer = CAGradientLayer()

  // Live stateful controls.
  private var indentButton: UIButton?
  private var outdentButton: UIButton?
  private var todoButton: UIButton?
  private var moreButton: UIButton?

  private var todoState: TodoState = .none
  private var canFold = false
  private var isCollapsed = false
  private var canFocus = true

  private let selectionFeedback = UISelectionFeedbackGenerator()

  override var intrinsicContentSize: CGSize {
    CGSize(width: UIView.noIntrinsicMetric, height: Self.preferredHeight)
  }

  override init(frame: CGRect) {
    super.init(frame: CGRect(x: 0, y: 0, width: max(320, frame.width), height: Self.preferredHeight))
    autoresizingMask = [.flexibleWidth]

    configureScrollAndStack()
    configureMentionGroup()
    configurePrimaryButtons()
    configureDismissButton()

    if Self.usesFloatingGlass {
      installFloatingGlassLayout()
    } else {
      installLegacyDockedLayout()
    }

    rebuildMoreMenu()

    lodyObserveTraitChanges([.userInterfaceStyle, .displayScale, .accessibilityContrast]) { toolbar, _ in
      toolbar.refreshAppearanceDependentAssets()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func layoutSubviews() {
    super.layoutSubviews()
    if !Self.usesFloatingGlass {
      layoutLegacyFadeLayers()
    }
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    let hit = super.hitTest(point, with: event)
    guard Self.usesFloatingGlass else { return hit }
    // Pass taps in transparent floating margins straight through to the editor behind.
    if hit === self || hit === glassContainerView || hit === glassContainerView?.contentView {
      return nil
    }
    return hit
  }

  func update(
    selectedSessionMention: Bool,
    canFold: Bool,
    canFocus: Bool = true,
    todoState: TodoState = .none,
    isCollapsed: Bool = false
  ) {
    let mentionChanged = mentionLeadingGroup.isHidden == selectedSessionMention
    mentionLeadingGroup.isHidden = !selectedSessionMention

    let menuNeedsRebuild = self.canFold != canFold || self.canFocus != canFocus || self.isCollapsed != isCollapsed
    self.canFold = canFold
    self.canFocus = canFocus
    self.isCollapsed = isCollapsed
    if menuNeedsRebuild {
      rebuildMoreMenu()
    }

    if self.todoState != todoState {
      self.todoState = todoState
      todoButton?.isSelected = todoState != .none
      todoButton?.setNeedsUpdateConfiguration()
    }

    if selectedSessionMention {
      scrollView.setContentOffset(.zero, animated: true)
    }
    if mentionChanged {
      setNeedsLayout()
    }
    if !Self.usesFloatingGlass {
      updateLegacyFadeVisibility()
    }
  }

  // MARK: - UIScrollViewDelegate

  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    if !Self.usesFloatingGlass {
      updateLegacyFadeVisibility()
    }
  }

  // MARK: - Setup

  private func configureScrollAndStack() {
    scrollView.showsHorizontalScrollIndicator = false
    scrollView.showsVerticalScrollIndicator = false
    scrollView.alwaysBounceHorizontal = false
    scrollView.delegate = self
    scrollView.translatesAutoresizingMaskIntoConstraints = false
    if #available(iOS 26.0, *) {
      scrollView.leftEdgeEffect.style = .soft
      scrollView.rightEdgeEffect.style = .soft
    }

    stack.axis = .horizontal
    stack.alignment = .center
    stack.spacing = 2
    stack.translatesAutoresizingMaskIntoConstraints = false
    scrollView.addSubview(stack)
  }

  private func configurePrimaryButtons() {
    stack.addArrangedSubview(mentionLeadingGroup)

    let indent = makeActionButton(
      image: makeIndentGlyph(isOutdent: false),
      labelKey: "today.toolbar.indent",
      identifier: "today-tb-indent",
      role: .primary,
      action: .indent
    )
    indentButton = indent
    stack.addArrangedSubview(indent)

    let outdent = makeActionButton(
      image: makeIndentGlyph(isOutdent: true),
      labelKey: "today.toolbar.outdent",
      identifier: "today-tb-outdent",
      role: .primary,
      action: .outdent
    )
    outdentButton = outdent
    stack.addArrangedSubview(outdent)

    let todo = makeTodoButton()
    todoButton = todo
    stack.addArrangedSubview(todo)

    let mention = makeActionButton(
      image: Self.calibratedSymbol("at", pointSize: 15.0, weight: .medium),
      labelKey: "today.toolbar.mention",
      identifier: "today-tb-mention",
      role: .primary,
      action: .triggerMention
    )
    stack.addArrangedSubview(mention)

    let more = makeMoreMenuButton()
    moreButton = more
    stack.addArrangedSubview(more)
  }

  private func configureDismissButton() {
    var config = UIButton.Configuration.plain()
    config.image = Self.calibratedSymbol("chevron.down", pointSize: 15.5, weight: .semibold)
    config.baseForegroundColor = TodayPalette.toolbarUtilityIcon
    config.contentInsets = .zero
    dismissButton.configuration = config
    dismissButton.configurationUpdateHandler = { button in
      var updated = button.configuration ?? .plain()
      if button.isHighlighted {
        updated.baseForegroundColor = TodayPalette.label
        if !Self.usesFloatingGlass {
          updated.background.backgroundColor = TodayPalette.toolbarPressFill
          updated.background.cornerRadius = 17
          updated.background.backgroundInsets = NSDirectionalEdgeInsets(top: 5, leading: 5, bottom: 5, trailing: 5)
        }
      } else {
        updated.baseForegroundColor = TodayPalette.toolbarUtilityIcon
        updated.background.backgroundColor = .clear
      }
      button.configuration = updated
    }
    attachPressScale(to: dismissButton)
    dismissButton.accessibilityIdentifier = "today-tb-dismiss"
    dismissButton.accessibilityLabel = String(localized: "today.toolbar.dismissKeyboard", bundle: .lody)
    dismissButton.addAction(UIAction { [weak self] _ in self?.onAction?(.dismissKeyboard) }, for: .touchUpInside)
    dismissButton.translatesAutoresizingMaskIntoConstraints = false
  }

  // MARK: - iOS 26+ Floating Liquid Glass Layout

  private func installFloatingGlassLayout() {
    backgroundColor = .clear
    isOpaque = false

    let container = UIVisualEffectView(effect: LodyGlass.containerEffect(spacing: 4))
    container.translatesAutoresizingMaskIntoConstraints = false
    addSubview(container)
    glassContainerView = container

    let leadingGlass = UIVisualEffectView(effect: LodyGlass.effect(interactive: true))
    leadingGlass.lodySetCorners(.capsule())
    leadingGlass.translatesAutoresizingMaskIntoConstraints = false
    leadingGlass.contentView.addSubview(scrollView)
    container.contentView.addSubview(leadingGlass)
    leadingGlassView = leadingGlass

    let dismissGlass = UIVisualEffectView(effect: LodyGlass.effect(interactive: true))
    dismissGlass.lodySetCorners(.capsule())
    dismissGlass.translatesAutoresizingMaskIntoConstraints = false
    dismissGlass.contentView.addSubview(dismissButton)
    container.contentView.addSubview(dismissGlass)
    dismissGlassView = dismissGlass

    // Prefer hugging the primary controls cleanly while capping width so the leading capsule
    // never collides with the detached circular dismiss capsule (and scrolls smoothly on overflow).
    let hugContentWidth = scrollView.frameLayoutGuide.widthAnchor.constraint(
      equalTo: scrollView.contentLayoutGuide.widthAnchor
    )
    hugContentWidth.priority = .defaultHigh

    NSLayoutConstraint.activate([
      container.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 14),
      container.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -14),
      container.topAnchor.constraint(equalTo: topAnchor, constant: 4),
      container.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),

      dismissGlass.trailingAnchor.constraint(equalTo: container.contentView.trailingAnchor),
      dismissGlass.centerYAnchor.constraint(equalTo: container.contentView.centerYAnchor),
      dismissGlass.widthAnchor.constraint(equalToConstant: 44),
      dismissGlass.heightAnchor.constraint(equalToConstant: 44),

      dismissButton.leadingAnchor.constraint(equalTo: dismissGlass.contentView.leadingAnchor),
      dismissButton.trailingAnchor.constraint(equalTo: dismissGlass.contentView.trailingAnchor),
      dismissButton.topAnchor.constraint(equalTo: dismissGlass.contentView.topAnchor),
      dismissButton.bottomAnchor.constraint(equalTo: dismissGlass.contentView.bottomAnchor),

      leadingGlass.leadingAnchor.constraint(equalTo: container.contentView.leadingAnchor),
      leadingGlass.trailingAnchor.constraint(lessThanOrEqualTo: dismissGlass.leadingAnchor, constant: -10),
      leadingGlass.centerYAnchor.constraint(equalTo: container.contentView.centerYAnchor),
      leadingGlass.heightAnchor.constraint(equalToConstant: 44),

      scrollView.leadingAnchor.constraint(equalTo: leadingGlass.contentView.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: leadingGlass.contentView.trailingAnchor),
      scrollView.topAnchor.constraint(equalTo: leadingGlass.contentView.topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: leadingGlass.contentView.bottomAnchor),
      hugContentWidth,

      stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -8),
      stack.topAnchor.constraint(equalTo: scrollView.frameLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scrollView.frameLayoutGuide.bottomAnchor),
    ])
  }

  // MARK: - iOS 16.4–18 Docked Layout

  private func installLegacyDockedLayout() {
    backgroundColor = TodayPalette.elevatedSurface

    topSeparator.backgroundColor = TodayPalette.separator
    topSeparator.translatesAutoresizingMaskIntoConstraints = false
    addSubview(topSeparator)

    addSubview(scrollView)

    dismissDivider.backgroundColor = TodayPalette.separator
    dismissDivider.translatesAutoresizingMaskIntoConstraints = false
    addSubview(dismissDivider)

    addSubview(dismissButton)

    leadingFadeLayer.startPoint = CGPoint(x: 0, y: 0.5)
    leadingFadeLayer.endPoint = CGPoint(x: 1, y: 0.5)
    trailingFadeLayer.startPoint = CGPoint(x: 0, y: 0.5)
    trailingFadeLayer.endPoint = CGPoint(x: 1, y: 0.5)
    layer.addSublayer(leadingFadeLayer)
    layer.addSublayer(trailingFadeLayer)
    updateLegacyFadeColors()

    NSLayoutConstraint.activate([
      topSeparator.topAnchor.constraint(equalTo: topAnchor),
      topSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
      topSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
      topSeparator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),

      dismissButton.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -6),
      dismissButton.topAnchor.constraint(equalTo: topAnchor),
      dismissButton.bottomAnchor.constraint(equalTo: bottomAnchor),
      dismissButton.widthAnchor.constraint(equalToConstant: 44),

      dismissDivider.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -4),
      dismissDivider.centerYAnchor.constraint(equalTo: centerYAnchor),
      dismissDivider.widthAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
      dismissDivider.heightAnchor.constraint(equalToConstant: 18),

      scrollView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor),
      scrollView.trailingAnchor.constraint(equalTo: dismissDivider.leadingAnchor, constant: -4),
      scrollView.topAnchor.constraint(equalTo: topAnchor),
      scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),

      stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -8),
      stack.topAnchor.constraint(equalTo: scrollView.frameLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scrollView.frameLayoutGuide.bottomAnchor),
    ])
  }

  private func updateLegacyFadeColors() {
    traitCollection.performAsCurrent {
      let solid = TodayPalette.elevatedSurface.cgColor
      let clear = TodayPalette.elevatedSurface.withAlphaComponent(0).cgColor
      leadingFadeLayer.colors = [solid, clear]
      trailingFadeLayer.colors = [clear, solid]
    }
  }

  private func layoutLegacyFadeLayers() {
    let fadeWidth: CGFloat = 20
    let frame = scrollView.frame
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    leadingFadeLayer.frame = CGRect(x: frame.minX, y: frame.minY + 1, width: fadeWidth, height: max(0, frame.height - 1))
    trailingFadeLayer.frame = CGRect(x: frame.maxX - fadeWidth, y: frame.minY + 1, width: fadeWidth, height: max(0, frame.height - 1))
    CATransaction.commit()
    updateLegacyFadeVisibility()
  }

  private func updateLegacyFadeVisibility() {
    let maxOffset = scrollView.contentSize.width - scrollView.bounds.width
    let canScrollLeft = scrollView.contentOffset.x > 2
    let canScrollRight = maxOffset > 2 && scrollView.contentOffset.x < maxOffset - 2
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    leadingFadeLayer.opacity = canScrollLeft ? 1 : 0
    trailingFadeLayer.opacity = canScrollRight ? 1 : 0
    CATransaction.commit()
  }

  // MARK: - Mention Contextual Pills

  private func configureMentionGroup() {
    mentionLeadingGroup.axis = .horizontal
    mentionLeadingGroup.alignment = .center
    mentionLeadingGroup.spacing = 6
    mentionLeadingGroup.isHidden = true

    configurePill(openMentionButton, titleKey: "today.mention.open", symbol: "arrow.up.right.square", identifier: "today-tb-mention-open") { [weak self] in
      self?.onAction?(.openSelectedMention)
    }
    configurePill(statusMentionButton, titleKey: "today.mention.status", symbol: "circle.dashed", identifier: "today-tb-mention-status") { [weak self] in
      self?.onAction?(.statusSelectedMention)
    }
    mentionDivider.backgroundColor = TodayPalette.separator
    mentionDivider.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      mentionDivider.widthAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
      mentionDivider.heightAnchor.constraint(equalToConstant: 18),
    ])
    mentionLeadingGroup.addArrangedSubview(openMentionButton)
    mentionLeadingGroup.addArrangedSubview(statusMentionButton)
    mentionLeadingGroup.addArrangedSubview(mentionDivider)
  }

  private func configurePill(
    _ button: UIButton,
    titleKey: String,
    symbol: String,
    identifier: String,
    handler: @escaping () -> Void
  ) {
    var config = UIButton.Configuration.filled()
    config.title = String(localized: String.LocalizationValue(titleKey), bundle: .lody)
    config.image = Self.calibratedSymbol(symbol, pointSize: 12, weight: .semibold)
    config.imagePadding = 4
    config.cornerStyle = .capsule
    config.contentInsets = NSDirectionalEdgeInsets(top: 5, leading: 10, bottom: 5, trailing: 10)
    config.baseBackgroundColor = TodayPalette.toolbarChipFill
    config.baseForegroundColor = TodayPalette.accent
    config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = .systemFont(ofSize: 13, weight: .semibold)
      return out
    }
    button.configuration = config
    button.accessibilityIdentifier = identifier
    attachPressScale(to: button)
    button.addAction(UIAction { _ in handler() }, for: .touchUpInside)
  }

  // MARK: - Buttons & Labeled Overflow UIMenu

  private func makeActionButton(
    image: UIImage?,
    labelKey: String,
    identifier: String,
    role: IconRole,
    action: Action
  ) -> UIButton {
    let button = UIButton(type: .system)
    var config = UIButton.Configuration.plain()
    config.image = image
    config.contentInsets = .zero
    button.configuration = config
    applyIconStateHandler(to: button, role: role)
    attachPressScale(to: button)
    button.accessibilityIdentifier = identifier
    button.accessibilityLabel = String(localized: String.LocalizationValue(labelKey), bundle: .lody)
    button.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      button.widthAnchor.constraint(equalToConstant: 44),
      button.heightAnchor.constraint(equalToConstant: 44),
    ])
    button.addAction(UIAction { [weak self] _ in self?.onAction?(action) }, for: .touchUpInside)
    return button
  }

  private func makeTodoButton() -> UIButton {
    let button = UIButton(type: .system)
    var config = UIButton.Configuration.plain()
    config.image = Self.calibratedSymbol("checkmark.square", pointSize: 16.0, weight: .medium)
    config.contentInsets = .zero
    button.configuration = config
    applyIconStateHandler(to: button, role: .toggleTodo)
    attachPressScale(to: button)
    button.accessibilityIdentifier = "today-tb-todo"
    button.accessibilityLabel = String(localized: "today.toolbar.todo", bundle: .lody)
    button.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      button.widthAnchor.constraint(equalToConstant: 44),
      button.heightAnchor.constraint(equalToConstant: 44),
    ])
    button.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.selectionFeedback.selectionChanged()
      self.onAction?(.cycleTodo)
    }, for: .touchUpInside)
    return button
  }

  private func makeMoreMenuButton() -> UIButton {
    let button = UIButton(type: .system)
    var config = UIButton.Configuration.plain()
    config.image = Self.calibratedSymbol("ellipsis", pointSize: 16.5, weight: .medium)
    config.contentInsets = .zero
    button.configuration = config
    applyIconStateHandler(to: button, role: .utility)
    attachPressScale(to: button)
    button.showsMenuAsPrimaryAction = true
    button.accessibilityIdentifier = "today-tb-more"
    button.accessibilityLabel = String(localized: "today.toolbar.more", bundle: .lody)
    button.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
      button.widthAnchor.constraint(equalToConstant: 44),
      button.heightAnchor.constraint(equalToConstant: 44),
    ])
    return button
  }

  private func rebuildMoreMenu() {
    let reorderMenu = UIMenu(options: .displayInline, children: [
      UIAction(
        title: String(localized: "today.toolbar.moveUp", bundle: .lody),
        image: UIImage(systemName: "arrow.up")
      ) { [weak self] _ in
        self?.onAction?(.moveUp)
      },
      UIAction(
        title: String(localized: "today.toolbar.moveDown", bundle: .lody),
        image: UIImage(systemName: "arrow.down")
      ) { [weak self] _ in
        self?.onAction?(.moveDown)
      },
    ])

    let foldTitleKey = isCollapsed ? "today.action.expand" : "today.action.collapse"
    let foldSymbol = isCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical"
    let structureMenu = UIMenu(options: .displayInline, children: [
      UIAction(
        title: String(localized: "today.action.focusNode", bundle: .lody),
        image: UIImage(systemName: "scope"),
        attributes: canFocus ? [] : .disabled
      ) { [weak self] _ in
        self?.onAction?(.focusNode)
      },
      UIAction(
        title: String(localized: String.LocalizationValue(foldTitleKey), bundle: .lody),
        image: UIImage(systemName: foldSymbol),
        attributes: canFold ? [] : .disabled
      ) { [weak self] _ in
        self?.onAction?(.toggleFold)
      },
      UIAction(
        title: String(localized: "today.toolbar.newline", bundle: .lody),
        image: UIImage(systemName: "return")
      ) { [weak self] _ in
        self?.onAction?(.newline)
      },
    ])

    let convertSymbol: String
    if #available(iOS 17.0, *) {
      convertSymbol = "checkmark.circle.badge.plus"
    } else {
      convertSymbol = "plus.circle"
    }
    let actionsMenu = UIMenu(options: .displayInline, children: [
      UIAction(
        title: String(localized: "today.action.convertToTask", bundle: .lody),
        image: UIImage(systemName: convertSymbol)
      ) { [weak self] _ in
        self?.onAction?(.convertToTask)
      },
      UIAction(
        title: String(localized: "today.action.multiSelect", bundle: .lody),
        image: UIImage(systemName: "checkmark.circle")
      ) { [weak self] _ in
        self?.onAction?(.multiSelect)
      },
      UIAction(
        title: String(localized: "today.toolbar.more", bundle: .lody),
        image: UIImage(systemName: "ellipsis")
      ) { [weak self] _ in
        self?.onAction?(.nodeMenu)
      },
    ])

    moreButton?.menu = UIMenu(children: [reorderMenu, structureMenu, actionsMenu])
  }

  private func applyIconStateHandler(to button: UIButton, role: IconRole) {
    button.configurationUpdateHandler = { [weak self] btn in
      var config = btn.configuration ?? .plain()
      let plateInsets = NSDirectionalEdgeInsets(top: 5, leading: 5, bottom: 5, trailing: 5)
      config.background.cornerRadius = 17
      config.background.backgroundInsets = plateInsets

      let currentTodoState = self?.todoState ?? .none
      if role == .toggleTodo {
        let symbolName = currentTodoState == .done ? "checkmark.square.fill" : "checkmark.square"
        config.image = Self.calibratedSymbol(symbolName, pointSize: 16.0, weight: .medium)
      }

      if !btn.isEnabled {
        config.baseForegroundColor = TodayPalette.toolbarDisabledIcon
        config.background.backgroundColor = .clear
      } else if btn.isHighlighted {
        if role == .toggleTodo && currentTodoState != .none {
          config.baseForegroundColor = TodayPalette.accent
        } else {
          config.baseForegroundColor = TodayPalette.label
        }
        config.background.backgroundColor = TodayPalette.toolbarPressFill
      } else if role == .toggleTodo && currentTodoState != .none {
        config.baseForegroundColor = TodayPalette.accent
        config.background.backgroundColor = .clear
      } else {
        switch role {
        case .primary, .toggleTodo:
          config.baseForegroundColor = TodayPalette.toolbarIcon
        case .utility:
          config.baseForegroundColor = TodayPalette.toolbarUtilityIcon
        }
        config.background.backgroundColor = .clear
      }
      btn.configuration = config
    }
  }

  private func attachPressScale(to button: UIButton) {
    button.addAction(UIAction { [weak button] _ in
      guard let button, !UIAccessibility.isReduceMotionEnabled else { return }
      UIView.animate(withDuration: 0.08, delay: 0, options: [.allowUserInteraction, .beginFromCurrentState]) {
        button.transform = CGAffineTransform(scaleX: 0.95, y: 0.95)
      }
    }, for: .touchDown)

    let release = UIAction { [weak button] _ in
      guard let button else { return }
      if UIAccessibility.isReduceMotionEnabled {
        button.transform = .identity
        return
      }
      UIView.animate(
        withDuration: 0.22,
        delay: 0,
        usingSpringWithDamping: 0.85,
        initialSpringVelocity: 0.4,
        options: [.allowUserInteraction, .beginFromCurrentState]
      ) {
        button.transform = .identity
      }
    }
    button.addAction(release, for: .touchUpInside)
    button.addAction(release, for: .touchUpOutside)
    button.addAction(release, for: .touchCancel)
  }

  // MARK: - Optical Glyph Craft

  private static func calibratedSymbol(_ name: String, pointSize: CGFloat, weight: UIImage.SymbolWeight) -> UIImage? {
    UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: pointSize, weight: weight))
  }

  /// Hand-tuned monoline indent / outdent template matching SF Symbols `.medium` optical weight (~1.7pt round stroke)
  /// and optical x-height (~13.2pt outer height), avoiding SF Symbols' heavy filled triangle and asymmetric flip.
  /// Automatically mirrors for RTL locales.
  private func makeIndentGlyph(isOutdent: Bool) -> UIImage {
    let size = CGSize(width: 20, height: 20)
    let format = UIGraphicsImageRendererFormat()
    let scale = traitCollection.displayScale > 0 ? traitCollection.displayScale : UIScreen.main.scale
    format.scale = scale
    let image = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      let path = UIBezierPath()
      path.lineWidth = 1.7
      path.lineCapStyle = .round
      path.lineJoinStyle = .round

      // Three airy horizontal text lines (top & bottom full width, middle indented).
      path.move(to: CGPoint(x: 2.5, y: 4.25))
      path.addLine(to: CGPoint(x: 17.5, y: 4.25))

      path.move(to: CGPoint(x: 9.0, y: 10.0))
      path.addLine(to: CGPoint(x: 17.5, y: 10.0))

      path.move(to: CGPoint(x: 2.5, y: 15.75))
      path.addLine(to: CGPoint(x: 17.5, y: 15.75))

      // Crisp open directional chevron on the leading edge (› for indent, ‹ for outdent).
      if isOutdent {
        path.move(to: CGPoint(x: 5.5, y: 7.4))
        path.addLine(to: CGPoint(x: 2.75, y: 10.0))
        path.addLine(to: CGPoint(x: 5.5, y: 12.6))
      } else {
        path.move(to: CGPoint(x: 2.75, y: 7.4))
        path.addLine(to: CGPoint(x: 5.5, y: 10.0))
        path.addLine(to: CGPoint(x: 2.75, y: 12.6))
      }

      UIColor.black.setStroke()
      path.stroke()
    }
    return image.withRenderingMode(.alwaysTemplate).imageFlippedForRightToLeftLayoutDirection()
  }

  private func refreshAppearanceDependentAssets() {
    indentButton?.configuration?.image = makeIndentGlyph(isOutdent: false)
    outdentButton?.configuration?.image = makeIndentGlyph(isOutdent: true)
    if !Self.usesFloatingGlass {
      updateLegacyFadeColors()
    }
  }
}
