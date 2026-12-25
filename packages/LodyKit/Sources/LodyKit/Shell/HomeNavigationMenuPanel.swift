import LodyDesignSystem
import UIKit

/// Linear-style floating Liquid Glass navigation menu anchored to `HomeBottomBar`'s leading pill.
/// Expands upward from the pill's exact bottom edge while leaving the trailing circular create button
/// visible beside it. Includes a workspace header, Customize button (`slider.horizontal.3`), and all
/// destinations (pinned first, then collapsed).
@MainActor
final class HomeNavigationMenuPanel: UIViewController {
  static let cornerRadius: CGFloat = 26
  private static let headerHeight: CGFloat = 52
  private static let rowHeight: CGFloat = 48
  private static let avatarSide: CGFloat = 26
  private static let iconSide: CGFloat = 20
  private static let verticalInset: CGFloat = 8
  private static let separatorHeight: CGFloat = 0.5
  private static let sectionDividerPad: CGFloat = 4
  private static let rowPillInsetX: CGFloat = 8
  private static let rowPillInsetY: CGFloat = 2
  private static let rowPillCornerRadius: CGFloat = 18
  private static let edgeMargin: CGFloat = 16
  private static let trailingCreateGap: CGFloat = 10

  private let workspace: HomeMenuWorkspace
  private let barLayout: HomeBarLayout
  private let selectedDestination: HomeTab
  private let onSelect: (HomeTab) -> Void
  private let onCustomize: () -> Void
  private let onDebug: () -> Void
  private var menuTransition: HomeNavigationMenuTransition?

  private let card = UIVisualEffectView(effect: LodyGlass.effect())
  private let headerView = UIView()
  private let avatarView = UIImageView()
  private let workspaceLabel = LodyFadingLabel()
  private let customizeButton = UIButton(type: .system)
  private let headerSeparator = UIView()
  private let scroll = UIScrollView()
  private let stack = UIStackView()

  init(
    workspace: HomeMenuWorkspace,
    layout: HomeBarLayout,
    selected: HomeTab,
    onSelect: @escaping (HomeTab) -> Void,
    onCustomize: @escaping () -> Void,
    onDebug: @escaping () -> Void
  ) {
    self.workspace = workspace
    self.barLayout = layout
    self.selectedDestination = selected
    self.onSelect = onSelect
    self.onCustomize = onCustomize
    self.onDebug = onDebug
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configureAnchoredPresentation(
    from pillAnchor: UIView,
    avoiding createAnchor: UIView?,
    onVisibilityChanged: @escaping (Bool, Bool) -> Void
  ) {
    let transition = HomeNavigationMenuTransition(
      pillAnchor: pillAnchor,
      createAnchor: createAnchor,
      onVisibilityChanged: onVisibilityChanged
    )
    menuTransition = transition
    modalPresentationStyle = .custom
    transitioningDelegate = transition
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear
    view.clipsToBounds = false
    view.accessibilityViewIsModal = true
    if #unavailable(iOS 26.0) {
      view.layer.shadowColor = UIColor.black.cgColor
      view.layer.shadowOpacity = 0.18
      view.layer.shadowRadius = 22
      view.layer.shadowOffset = CGSize(width: 0, height: 8)
    }

    card.translatesAutoresizingMaskIntoConstraints = false
    card.lodySetCorners(.fixed(Self.cornerRadius))
    card.contentView.clipsToBounds = true
    card.accessibilityIdentifier = "home-navigation-menu"
    if #unavailable(iOS 26.0) {
      card.layer.borderWidth = 0.5
      card.layer.borderColor = LodyUIColor.borderSubtle.cgColor
    }
    view.addSubview(card)

    setupHeader()

    headerSeparator.translatesAutoresizingMaskIntoConstraints = false
    headerSeparator.backgroundColor = .separator
    card.contentView.addSubview(headerSeparator)

    scroll.translatesAutoresizingMaskIntoConstraints = false
    scroll.alwaysBounceVertical = false
    scroll.showsHorizontalScrollIndicator = false
    card.contentView.addSubview(scroll)

    stack.axis = .vertical
    stack.spacing = 0
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)

    NSLayoutConstraint.activate([
      card.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      card.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      card.topAnchor.constraint(equalTo: view.topAnchor),
      card.bottomAnchor.constraint(equalTo: view.bottomAnchor),

      headerView.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor),
      headerView.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor),
      headerView.topAnchor.constraint(equalTo: card.contentView.topAnchor, constant: 4),
      headerView.heightAnchor.constraint(equalToConstant: Self.headerHeight),

      headerSeparator.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor, constant: 16),
      headerSeparator.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor, constant: -16),
      headerSeparator.topAnchor.constraint(equalTo: headerView.bottomAnchor),
      headerSeparator.heightAnchor.constraint(equalToConstant: Self.separatorHeight),

      scroll.leadingAnchor.constraint(equalTo: card.contentView.leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: card.contentView.trailingAnchor),
      scroll.topAnchor.constraint(equalTo: headerSeparator.bottomAnchor),
      scroll.bottomAnchor.constraint(equalTo: card.contentView.bottomAnchor),

      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: Self.verticalInset),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -Self.verticalInset),
      stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
    ])

    rebuildRows()
    updatePreferredSize()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    if #available(iOS 26.0, *) { return }
    view.layer.shadowPath = UIBezierPath(roundedRect: view.bounds, cornerRadius: Self.cornerRadius).cgPath
  }

  override func accessibilityPerformEscape() -> Bool {
    dismiss(animated: true)
    return true
  }

  private func setupHeader() {
    headerView.translatesAutoresizingMaskIntoConstraints = false
    card.contentView.addSubview(headerView)

    avatarView.translatesAutoresizingMaskIntoConstraints = false
    avatarView.layer.cornerRadius = Self.avatarSide / 2
    avatarView.clipsToBounds = true
    avatarView.contentMode = .scaleAspectFill
    avatarView.image = Self.workspaceAvatar(workspace, side: Self.avatarSide) { [weak self] image in
      self?.avatarView.image = image
    }
    headerView.addSubview(avatarView)

    workspaceLabel.translatesAutoresizingMaskIntoConstraints = false
    workspaceLabel.text = workspace.name
    workspaceLabel.font = LodyDesign.font(.body, size: 16, weight: .semibold)
    headerView.addSubview(workspaceLabel)

    var config = UIButton.Configuration.plain()
    config.image = UIImage(
      systemName: "slider.horizontal.3",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
    )
    config.baseForegroundColor = LodyUIColor.iconPrimary
    customizeButton.configuration = config
    customizeButton.translatesAutoresizingMaskIntoConstraints = false
    customizeButton.accessibilityIdentifier = "home-menu-customize"
    customizeButton.accessibilityLabel = String(localized: "home.bar.customize", bundle: .lody)
    customizeButton.addAction(UIAction { [weak self] _ in
      self?.openCustomize()
    }, for: .primaryActionTriggered)
    headerView.addSubview(customizeButton)

    NSLayoutConstraint.activate([
      avatarView.leadingAnchor.constraint(equalTo: headerView.leadingAnchor, constant: 16),
      avatarView.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
      avatarView.widthAnchor.constraint(equalToConstant: Self.avatarSide),
      avatarView.heightAnchor.constraint(equalToConstant: Self.avatarSide),

      workspaceLabel.leadingAnchor.constraint(equalTo: avatarView.trailingAnchor, constant: 10),
      workspaceLabel.trailingAnchor.constraint(equalTo: customizeButton.leadingAnchor, constant: -4),
      workspaceLabel.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
      workspaceLabel.heightAnchor.constraint(equalToConstant: 24),

      customizeButton.trailingAnchor.constraint(equalTo: headerView.trailingAnchor, constant: -6),
      customizeButton.centerYAnchor.constraint(equalTo: headerView.centerYAnchor),
      customizeButton.widthAnchor.constraint(equalToConstant: 44),
      customizeButton.heightAnchor.constraint(equalToConstant: 44),
    ])
  }

  private func rebuildRows() {
    stack.arrangedSubviews.forEach { $0.removeFromSuperview() }

    for tab in barLayout.pinned {
      stack.addArrangedSubview(makeRow(for: tab))
    }

    if !barLayout.collapsed.isEmpty {
      let dividerHost = UIView()
      dividerHost.translatesAutoresizingMaskIntoConstraints = false
      let line = UIView()
      line.translatesAutoresizingMaskIntoConstraints = false
      line.backgroundColor = .separator
      dividerHost.addSubview(line)
      NSLayoutConstraint.activate([
        dividerHost.heightAnchor.constraint(equalToConstant: Self.sectionDividerPad * 2 + Self.separatorHeight),
        line.leadingAnchor.constraint(equalTo: dividerHost.leadingAnchor, constant: 16),
        line.trailingAnchor.constraint(equalTo: dividerHost.trailingAnchor, constant: -16),
        line.centerYAnchor.constraint(equalTo: dividerHost.centerYAnchor),
        line.heightAnchor.constraint(equalToConstant: Self.separatorHeight),
      ])
      stack.addArrangedSubview(dividerHost)

      for tab in barLayout.collapsed {
        stack.addArrangedSubview(makeRow(for: tab))
      }
    }
  }

  private func makeRow(for tab: HomeTab) -> UIView {
    let row = HomeNavigationMenuRow(
      tab: tab,
      selected: tab == selectedDestination,
      iconSide: Self.iconSide,
      pillInsetX: Self.rowPillInsetX,
      pillInsetY: Self.rowPillInsetY,
      pillCornerRadius: Self.rowPillCornerRadius
    )
    row.heightAnchor.constraint(equalToConstant: Self.rowHeight).isActive = true
    row.addAction(UIAction { [weak self] _ in
      self?.choose(tab)
    }, for: .touchUpInside)
    if tab == .settings {
      row.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(settingsLongPressed(_:))))
    }
    return row
  }

  private func updatePreferredSize() {
    let rowCount = barLayout.pinned.count + barLayout.collapsed.count
    let dividerHeight: CGFloat = barLayout.collapsed.isEmpty ? 0 : (Self.sectionDividerPad * 2 + Self.separatorHeight)
    let height = ceil(
      4 + Self.headerHeight + Self.separatorHeight + Self.verticalInset * 2
        + CGFloat(rowCount) * Self.rowHeight + dividerHeight
    )
    preferredContentSize = CGSize(width: 268, height: height)
  }

  private func choose(_ tab: HomeTab) {
    let onSelect = onSelect
    dismiss(animated: true) {
      onSelect(tab)
    }
  }

  private func openCustomize() {
    let onCustomize = onCustomize
    dismiss(animated: true) {
      onCustomize()
    }
  }

  @objc private func settingsLongPressed(_ gesture: UILongPressGestureRecognizer) {
    guard gesture.state == .began else { return }
    let onDebug = onDebug
    dismiss(animated: true) {
      onDebug()
    }
  }

  private static func workspaceAvatar(
    _ workspace: HomeMenuWorkspace,
    side: CGFloat,
    loaded: @escaping (UIImage) -> Void
  ) -> UIImage {
    if let url = LodyListPhoto.url(workspace.image),
       let photo = LodyListPhoto.image(for: url, ready: loaded) {
      return photo
    }
    return LodyListPhoto.monogram(workspace.monogram, side: side)
  }

  /// Computes the floating menu card's frame aligned to the bottom-leading edge of `pillRect`,
  /// expanding upward while keeping `createRect` (the trailing compose button) uncovered.
  static func panelFrame(
    in containerBounds: CGRect,
    preferredSize: CGSize,
    pillRect: CGRect,
    createRect: CGRect?,
    safeArea: UIEdgeInsets,
    rtl: Bool
  ) -> CGRect {
    let minX = safeArea.left + edgeMargin
    let maxRight = containerBounds.width - safeArea.right - edgeMargin
    let fullAvailableWidth = max(0, maxRight - minX)

    let targetMaxWidth: CGFloat
    if let createRect, !createRect.isEmpty {
      let besideCreate: CGFloat
      if rtl {
        besideCreate = maxRight - (createRect.maxX + trailingCreateGap)
      } else {
        besideCreate = (createRect.minX - trailingCreateGap) - pillRect.minX
      }
      targetMaxWidth = besideCreate >= 210 ? besideCreate : fullAvailableWidth
    } else {
      targetMaxWidth = fullAvailableWidth
    }

    let desiredWidth = max(pillRect.width, preferredSize.width)
    let width = min(desiredWidth, min(targetMaxWidth, fullAvailableWidth))

    let rawX = rtl ? pillRect.maxX - width : pillRect.minX
    let maxX = max(minX, maxRight - width)
    let x = min(max(rawX, minX), maxX)

    let maxBottom = containerBounds.height - max(safeArea.bottom, edgeMargin)
    let bottomY = min(pillRect.maxY, containerBounds.height - 8)
    let topFloor = safeArea.top + edgeMargin
    let availableHeight = max(0, bottomY - topFloor)
    let height = min(preferredSize.height, availableHeight)
    let y = max(topFloor, min(bottomY, maxBottom + 16) - height)
    return CGRect(x: x, y: y, width: width, height: height)
  }
}

@MainActor
private final class HomeNavigationMenuRow: UIControl {
  private static let pressedFill = UIColor { traits in
    traits.userInterfaceStyle == .dark
      ? UIColor(white: 1, alpha: 0.16)
      : UIColor(white: 0, alpha: 0.10)
  }

  private let selectionPill = UIView()
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let isCurrent: Bool

  init(
    tab: HomeTab,
    selected: Bool,
    iconSide: CGFloat,
    pillInsetX: CGFloat,
    pillInsetY: CGFloat,
    pillCornerRadius: CGFloat
  ) {
    self.isCurrent = selected
    super.init(frame: .zero)

    selectionPill.lodySetCorners(.fixed(pillCornerRadius))
    selectionPill.isUserInteractionEnabled = false

    iconView.image = tab.icon.uiImage?.withRenderingMode(.alwaysTemplate)
    iconView.tintColor = selected ? LodyUIColor.accentFg : LodyUIColor.iconPrimary
    iconView.contentMode = .scaleAspectFit
    iconView.isUserInteractionEnabled = false

    titleLabel.text = tab.title
    titleLabel.font = LodyDesign.font(.body, size: 17, weight: selected ? .semibold : .regular)
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.textColor = .lodyInk
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.isUserInteractionEnabled = false

    for view in [selectionPill, iconView, titleLabel] as [UIView] {
      view.translatesAutoresizingMaskIntoConstraints = false
      addSubview(view)
    }

    NSLayoutConstraint.activate([
      selectionPill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pillInsetX),
      selectionPill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pillInsetX),
      selectionPill.topAnchor.constraint(equalTo: topAnchor, constant: pillInsetY),
      selectionPill.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -pillInsetY),

      iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
      iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: iconSide),
      iconView.heightAnchor.constraint(equalToConstant: iconSide),

      titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 14),
      titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
      titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])

    applyBackground()
    isAccessibilityElement = true
    accessibilityIdentifier = "home-menu-item-\(tab)"
    accessibilityLabel = tab.title
    accessibilityTraits = selected ? [.button, .selected] : [.button]
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override var isHighlighted: Bool {
    didSet { applyBackground() }
  }

  private func applyBackground() {
    if isHighlighted {
      selectionPill.backgroundColor = Self.pressedFill
    } else if isCurrent {
      selectionPill.backgroundColor = LodyUIColor.fillSelected
    } else {
      selectionPill.backgroundColor = .clear
    }
  }
}

@MainActor
private final class HomeNavigationMenuTransition: NSObject, UIViewControllerTransitioningDelegate {
  private weak var pillAnchor: UIView?
  private weak var createAnchor: UIView?
  private let onVisibilityChanged: (Bool, Bool) -> Void

  init(pillAnchor: UIView, createAnchor: UIView?, onVisibilityChanged: @escaping (Bool, Bool) -> Void) {
    self.pillAnchor = pillAnchor
    self.createAnchor = createAnchor
    self.onVisibilityChanged = onVisibilityChanged
  }

  func presentationController(
    forPresented presented: UIViewController,
    presenting: UIViewController?,
    source: UIViewController
  ) -> UIPresentationController? {
    HomeNavigationMenuPresentationController(
      presentedViewController: presented,
      presenting: presenting,
      pillAnchor: pillAnchor,
      createAnchor: createAnchor,
      onVisibilityChanged: onVisibilityChanged
    )
  }

  func animationController(
    forPresented presented: UIViewController,
    presenting: UIViewController,
    source: UIViewController
  ) -> UIViewControllerAnimatedTransitioning? {
    HomeNavigationMenuAnimator(presenting: true, pillAnchor: pillAnchor)
  }

  func animationController(forDismissed dismissed: UIViewController) -> UIViewControllerAnimatedTransitioning? {
    HomeNavigationMenuAnimator(presenting: false, pillAnchor: pillAnchor)
  }
}

@MainActor
private final class HomeNavigationMenuPresentationController: UIPresentationController {
  private weak var pillAnchor: UIView?
  private weak var createAnchor: UIView?
  private let onVisibilityChanged: (Bool, Bool) -> Void
  private let backdrop = UIView()
  private var lastPillRect: CGRect?
  private var lastCreateRect: CGRect?

  init(
    presentedViewController: UIViewController,
    presenting: UIViewController?,
    pillAnchor: UIView?,
    createAnchor: UIView?,
    onVisibilityChanged: @escaping (Bool, Bool) -> Void
  ) {
    self.pillAnchor = pillAnchor
    self.createAnchor = createAnchor
    self.onVisibilityChanged = onVisibilityChanged
    super.init(presentedViewController: presentedViewController, presenting: presenting)
  }

  override var frameOfPresentedViewInContainerView: CGRect {
    guard let containerView else { return .zero }
    let pillRect = resolvedPillRect(in: containerView)
    let createRect = resolvedCreateRect(in: containerView)
    let rtl = containerView.effectiveUserInterfaceLayoutDirection == .rightToLeft
    return HomeNavigationMenuPanel.panelFrame(
      in: containerView.bounds,
      preferredSize: presentedViewController.preferredContentSize,
      pillRect: pillRect,
      createRect: createRect,
      safeArea: containerView.safeAreaInsets,
      rtl: rtl
    )
  }

  private func resolvedPillRect(in container: UIView) -> CGRect {
    if let pillAnchor, pillAnchor.window != nil {
      let rect = pillAnchor.convert(pillAnchor.bounds, to: container)
      lastPillRect = rect
      return rect
    }
    if let lastPillRect { return lastPillRect }
    return CGRect(
      x: container.safeAreaInsets.left + 16,
      y: container.bounds.height - max(container.safeAreaInsets.bottom, 22) - 54,
      width: 240,
      height: 54
    )
  }

  private func resolvedCreateRect(in container: UIView) -> CGRect? {
    if let createAnchor, createAnchor.window != nil {
      let rect = createAnchor.convert(createAnchor.bounds, to: container)
      lastCreateRect = rect
      return rect
    }
    return lastCreateRect
  }

  override func presentationTransitionWillBegin() {
    guard let containerView else { return }
    backdrop.backgroundColor = .clear
    backdrop.frame = containerView.bounds
    backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    let tap = UITapGestureRecognizer(target: self, action: #selector(dismissFromBackdrop))
    backdrop.addGestureRecognizer(tap)
    containerView.insertSubview(backdrop, at: 0)
    onVisibilityChanged(true, true)
  }

  override func presentationTransitionDidEnd(_ completed: Bool) {
    if !completed {
      backdrop.removeFromSuperview()
      onVisibilityChanged(false, false)
    }
  }

  override func dismissalTransitionWillBegin() {
    onVisibilityChanged(false, true)
  }

  override func dismissalTransitionDidEnd(_ completed: Bool) {
    if completed {
      backdrop.removeFromSuperview()
      onVisibilityChanged(false, false)
    }
  }

  override func containerViewWillLayoutSubviews() {
    super.containerViewWillLayoutSubviews()
    guard let containerView else { return }
    backdrop.frame = containerView.bounds
    guard let presentedView, !presentedViewController.isBeingPresented, !presentedViewController.isBeingDismissed else { return }
    presentedView.frame = frameOfPresentedViewInContainerView
  }

  @objc private func dismissFromBackdrop() {
    presentedViewController.dismiss(animated: true)
  }
}

@MainActor
private final class HomeNavigationMenuAnimator: NSObject, UIViewControllerAnimatedTransitioning {
  private let presenting: Bool
  private weak var pillAnchor: UIView?

  init(presenting: Bool, pillAnchor: UIView?) {
    self.presenting = presenting
    self.pillAnchor = pillAnchor
  }

  func transitionDuration(using transitionContext: (any UIViewControllerContextTransitioning)?) -> TimeInterval {
    presenting ? 0.30 : 0.16
  }

  func animateTransition(using transitionContext: any UIViewControllerContextTransitioning) {
    let container = transitionContext.containerView
    let reduceMotion = UIAccessibility.isReduceMotionEnabled
    if presenting {
      guard let toController = transitionContext.viewController(forKey: .to),
            let toView = transitionContext.view(forKey: .to)
      else {
        transitionContext.completeTransition(false)
        return
      }
      let finalFrame = transitionContext.finalFrame(for: toController)
      toView.frame = finalFrame
      container.addSubview(toView)
      toView.layoutIfNeeded()
      let collapsed = collapsedTransform(for: finalFrame, in: container)
      toView.alpha = 0
      if !reduceMotion { toView.transform = collapsed }
      UISelectionFeedbackGenerator().selectionChanged()
      UIView.lodySpring(
        duration: transitionDuration(using: transitionContext),
        bounce: 0.12,
        options: [.beginFromCurrentState, .allowUserInteraction]
      ) {
        toView.alpha = 1
        toView.transform = .identity
      } completion: { _ in
        transitionContext.completeTransition(!transitionContext.transitionWasCancelled)
      }
    } else {
      guard let fromView = transitionContext.view(forKey: .from) else {
        transitionContext.completeTransition(false)
        return
      }
      let collapsed = collapsedTransform(for: fromView.frame, in: container)
      UIView.animate(
        withDuration: transitionDuration(using: transitionContext),
        delay: 0,
        options: [.curveEaseIn, .beginFromCurrentState]
      ) {
        fromView.alpha = 0
        if !reduceMotion { fromView.transform = collapsed }
      } completion: { _ in
        let finished = !transitionContext.transitionWasCancelled
        if finished { fromView.removeFromSuperview() }
        transitionContext.completeTransition(finished)
      }
    }
  }

  private func collapsedTransform(for frame: CGRect, in container: UIView) -> CGAffineTransform {
    let sx: CGFloat = 0.88
    let sy: CGFloat = 0.68
    let rtl = container.effectiveUserInterfaceLayoutDirection == .rightToLeft
    let originX: CGFloat
    if let pillAnchor, pillAnchor.window != nil {
      let rect = pillAnchor.convert(pillAnchor.bounds, to: container)
      originX = rtl ? min(frame.maxX, rect.maxX) : max(frame.minX, rect.minX)
    } else {
      originX = rtl ? frame.maxX : frame.minX
    }
    let originY = frame.maxY
    let dx = originX - frame.midX
    let dy = originY - frame.midY
    return CGAffineTransform(
      translationX: dx * (1 - sx),
      y: dy * (1 - sy) + 6
    ).scaledBy(x: sx, y: sy)
  }
}
