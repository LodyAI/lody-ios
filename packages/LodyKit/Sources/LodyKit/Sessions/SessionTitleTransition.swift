import LodyDesignSystem
import UIKit

/// Pure eligibility and geometry checks for flying a conversation title between list rows and the
/// conversation detail header. Tested directly without requiring a live navigation stack.
enum SessionTitleTransitionPolicy {
  /// Titles must match verbatim and be non-empty so opening a differently titled Tab or renamed
  /// conversation never morphs unrelated text.
  static func titlesMatch(source: String, destination: String) -> Bool {
    !source.isEmpty && source == destination
  }

  /// Only the tapped conversation or one of its contained Tabs may consume the armed row anchor.
  static func sessionMatches(armedSessionId: String, destinationSessionId: String, parentSessionId: String?) -> Bool {
    guard !armedSessionId.isEmpty else { return false }
    if armedSessionId == destinationSessionId { return true }
    if let parentSessionId, !parentSessionId.isEmpty { return armedSessionId == parentSessionId }
    return false
  }

  /// A frame is eligible only when it has real area and lies within the transition container's
  /// visible bounds (allowing minor sub-pixel overhang).
  static func isValidFrame(_ frame: CGRect, in containerBounds: CGRect) -> Bool {
    guard frame.width > 1, frame.height > 1,
          frame.origin.x.isFinite, frame.origin.y.isFinite,
          frame.width.isFinite, frame.height.isFinite,
          containerBounds.width > 1, containerBounds.height > 1
    else { return false }
    let tolerance: CGFloat = 2
    let visible = containerBounds.insetBy(dx: -tolerance, dy: -tolerance)
    return visible.contains(CGPoint(x: frame.midX, y: frame.midY))
  }

  /// Avoid flying to stale coordinates when the container rotated while the detail page was open.
  static func containerSizesMatch(_ a: CGSize, _ b: CGSize) -> Bool {
    abs(a.width - b.width) < 1 && abs(a.height - b.height) < 1
  }
}

/// Coordinates a shared-element title flight alongside UIKit's native navigation push and
/// interactive pop transitions between `ChatListView` and `SessionController`.
///
/// The flying label lives in the transition coordinator's `containerView` above both pages while
/// temporarily hiding the list row's title and `ChatNavigationTitleButton.titleHost`. Keeping
/// `chat.titleButton` itself unmoved preserves `SessionHeaderTransitionProbe` and native interactive
/// edge/content pop gestures.
@MainActor
enum SessionTitleTransition {
  private struct PendingPush {
    let coordinatorId: ObjectIdentifier
    let sessionId: String
    let title: String
    let style: ChatRowTitleStyle
    weak var anchor: ChatRowTitleAnchor?
    let rowFrame: CGRect
    weak var toView: UIView?
  }

  private static var pendingPush: PendingPush?
  private static let armExpiration: CFTimeInterval = 0.6
  static var onFlightStarted: ((String, CGRect, CGRect) -> Void)?

  static func disarm() {
    ChatListView.armedTitleTransition = nil
    pendingPush = nil
  }

  /// Called from `UINavigationControllerDelegate.navigationController(_:willShow:animated:)`.
  static func willShow(
    _ viewController: UIViewController,
    in navigationController: UINavigationController,
    animated: Bool
  ) {
    guard animated, !UIAccessibility.isReduceMotionEnabled,
          let coordinator = navigationController.transitionCoordinator,
          coordinator.isAnimated
    else {
      ChatListView.armedTitleTransition = nil
      return
    }
    let fromVC = coordinator.viewController(forKey: .from)
    let toVC = coordinator.viewController(forKey: .to)
    let fromView = coordinator.view(forKey: .from) ?? fromVC?.view
    let toView = coordinator.view(forKey: .to) ?? toVC?.view

    if sessionController(in: toVC) != nil, sessionController(in: fromVC) == nil {
      preparePush(fromView: fromView, toView: toView, coordinator: coordinator)
      return
    }

    if let sourceSession = sessionController(in: fromVC),
       let destinationList = visibleChatList(in: toVC) {
      ChatListView.armedTitleTransition = nil
      pendingPush = nil
      beginPop(
        from: sourceSession,
        to: destinationList,
        fromView: fromView,
        toView: toView,
        coordinator: coordinator
      )
      return
    }

    ChatListView.armedTitleTransition = nil
  }

  /// Called from `SessionController.viewIsAppearing(_:)` once back-button visibility and safe areas
  /// are resolved, before UIKit begins running the push transition's animations.
  static func beginPushIfNeeded(for session: SessionController) {
    guard let pending = pendingPush else { return }
    guard !UIAccessibility.isReduceMotionEnabled else {
      pendingPush = nil
      return
    }
    guard let coordinator = transitionCoordinator(for: session),
          ObjectIdentifier(coordinator) == pending.coordinatorId,
          coordinator.isAnimated
    else { return }
    pendingPush = nil

    guard let anchor = pending.anchor,
          let toView = pending.toView
    else { return }

    let destinationTitle = session.chat.titleButton.displayedTitle
    guard SessionTitleTransitionPolicy.sessionMatches(
      armedSessionId: pending.sessionId,
      destinationSessionId: session.sessionId,
      parentSessionId: session.activeSession?.parentSessionId
    ),
      SessionTitleTransitionPolicy.titlesMatch(source: pending.title, destination: destinationTitle)
    else { return }

    UIView.performWithoutAnimation {
      toView.layoutIfNeeded()
      session.view.layoutIfNeeded()
      session.chat.titleButton.layoutIfNeeded()
    }

    let titleHost = session.chat.titleButton.titleHost
    guard !titleHost.isHidden, titleHost.bounds.width > 1, titleHost.bounds.height > 1 else { return }

    let container = coordinator.containerView
    guard SessionTitleTransitionPolicy.containerSizesMatch(toView.bounds.size, container.bounds.size) else {
      return
    }
    let headerFrame = titleHost.convert(titleHost.bounds, to: toView)
    guard SessionTitleTransitionPolicy.isValidFrame(pending.rowFrame, in: container.bounds),
          SessionTitleTransitionPolicy.isValidFrame(headerFrame, in: container.bounds)
    else { return }

    let rtl = session.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
    let flight = SessionTitleFlightView(
      title: destinationTitle,
      sourceStyle: pending.style,
      rowFrame: pending.rowFrame,
      headerFrame: headerFrame,
      rtl: rtl
    )
    UIView.performWithoutAnimation {
      flight.setProgress(0)
      container.addSubview(flight)
    }

    anchor.isHidden = true
    session.chat.titleButton.isTitleHiddenForTransition = true

    let cleanup: @MainActor () -> Void = { [weak anchor, weak titleButton = session.chat.titleButton] in
      flight.removeFromSuperview()
      anchor?.isHidden = false
      titleButton?.isTitleHiddenForTransition = false
    }

    let started = coordinator.animate(alongsideTransition: { _ in
      flight.setProgress(1)
    }, completion: { _ in
      cleanup()
    })
    if started {
      onFlightStarted?("push", pending.rowFrame, headerFrame)
    } else {
      cleanup()
    }
  }

  private static func preparePush(
    fromView: UIView?,
    toView: UIView?,
    coordinator: UIViewControllerTransitionCoordinator
  ) {
    guard let armed = ChatListView.armedTitleTransition else { return }
    ChatListView.armedTitleTransition = nil
    guard CACurrentMediaTime() - armed.armedAt <= armExpiration,
          let anchor = armed.anchor,
          let anchorView = anchor.view,
          let fromView,
          let toView,
          anchorView.isDescendant(of: fromView),
          armed.listView?.isAnchorVisible(anchor) == true
    else { return }

    let container = coordinator.containerView
    guard SessionTitleTransitionPolicy.containerSizesMatch(fromView.bounds.size, container.bounds.size) else {
      return
    }
    let rowFrame = anchorView.convert(anchorView.bounds, to: fromView)
    guard SessionTitleTransitionPolicy.isValidFrame(rowFrame, in: container.bounds) else { return }

    let coordinatorId = ObjectIdentifier(coordinator)
    pendingPush = PendingPush(
      coordinatorId: coordinatorId,
      sessionId: armed.sessionId,
      title: armed.title,
      style: armed.style,
      anchor: anchor,
      rowFrame: rowFrame,
      toView: toView
    )
    coordinator.animate(alongsideTransition: nil) { _ in
      if pendingPush?.coordinatorId == coordinatorId {
        pendingPush = nil
      }
    }
  }

  private static func beginPop(
    from session: SessionController,
    to chatList: ChatListView,
    fromView: UIView?,
    toView: UIView?,
    coordinator: UIViewControllerTransitionCoordinator
  ) {
    guard let fromView, let toView else { return }
    let container = coordinator.containerView
    guard SessionTitleTransitionPolicy.containerSizesMatch(fromView.bounds.size, container.bounds.size),
          SessionTitleTransitionPolicy.containerSizesMatch(toView.bounds.size, container.bounds.size)
    else { return }

    let headerTitle = session.chat.titleButton.displayedTitle
    guard !headerTitle.isEmpty else { return }

    let candidateIds: [String]
    if let parentId = session.activeSession?.parentSessionId, !parentId.isEmpty {
      candidateIds = [session.sessionId, parentId]
    } else {
      candidateIds = [session.sessionId]
    }
    guard let anchor = candidateIds.lazy.compactMap({ chatList.visibleTitleAnchor(for: $0) }).first(where: {
      SessionTitleTransitionPolicy.titlesMatch(source: $0.title, destination: headerTitle)
    }),
      let anchorView = anchor.view
    else { return }

    let titleHost = session.chat.titleButton.titleHost
    guard !titleHost.isHidden, titleHost.bounds.width > 1, titleHost.bounds.height > 1 else { return }

    let headerFrame = titleHost.convert(titleHost.bounds, to: fromView)
    let rowFrame = anchorView.convert(anchorView.bounds, to: toView)
    guard SessionTitleTransitionPolicy.isValidFrame(headerFrame, in: container.bounds),
          SessionTitleTransitionPolicy.isValidFrame(rowFrame, in: container.bounds)
    else { return }

    let rtl = session.view.effectiveUserInterfaceLayoutDirection == .rightToLeft
    let flight = SessionTitleFlightView(
      title: headerTitle,
      sourceStyle: anchor.style,
      rowFrame: rowFrame,
      headerFrame: headerFrame,
      rtl: rtl
    )
    UIView.performWithoutAnimation {
      flight.setProgress(1)
      container.addSubview(flight)
    }

    session.chat.titleButton.isTitleHiddenForTransition = true
    anchor.isHidden = true

    let cleanup: @MainActor () -> Void = { [weak anchor, weak titleButton = session.chat.titleButton] in
      flight.removeFromSuperview()
      anchor?.isHidden = false
      titleButton?.isTitleHiddenForTransition = false
    }

    let started = coordinator.animate(alongsideTransition: { _ in
      flight.setProgress(0)
    }, completion: { _ in
      cleanup()
    })
    if started {
      onFlightStarted?("pop", headerFrame, rowFrame)
    } else {
      cleanup()
    }
  }

  private static func transitionCoordinator(for session: SessionController) -> UIViewControllerTransitionCoordinator? {
    var current: UIViewController? = session
    while let controller = current {
      if let coordinator = controller.transitionCoordinator { return coordinator }
      current = controller.parent
    }
    return nil
  }

  private static func sessionController(in controller: UIViewController?) -> SessionController? {
    guard let controller else { return nil }
    if let session = controller as? SessionController { return session }
    if let page = controller as? LodyPageController { return page.hostedContent as? SessionController }
    if let navigation = controller as? UINavigationController {
      return sessionController(in: navigation.topViewController)
    }
    return nil
  }

  private static func visibleChatList(in controller: UIViewController?) -> ChatListView? {
    guard let controller else { return nil }
    if let tabs = controller as? UITabBarController {
      if #available(iOS 18.0, *), let selected = tabs.selectedTab?.viewController {
        return visibleChatList(in: selected)
      }
      return visibleChatList(in: tabs.selectedViewController)
    }
    if let navigation = controller as? UINavigationController {
      return visibleChatList(in: navigation.topViewController)
    }
    if let page = controller as? LodyPageController {
      return visibleChatList(in: page.hostedContent)
    }
    if let inbox = controller as? InboxController {
      return inbox.list.visibleChatList
    }
    if let project = controller as? ProjectController {
      return project.list.visibleChatList
    }
    return nil
  }
}

/// Overlay that flies the conversation title between its list-row frame and conversation-header
/// frame while crossfading row typography into `.conversationTitle` (with matching trailing fade).
@MainActor
private final class SessionTitleFlightView: UIView {
  private let rowFrame: CGRect
  private let headerFrame: CGRect
  private let rtl: Bool
  private let sourceLabel = UILabel()
  private let targetContainer = UIView()
  private let targetLabel = UILabel()
  private let overflowMaskView = SessionTitleFadeMaskView()
  private let targetNaturalWidth: CGFloat

  init(title: String, sourceStyle: ChatRowTitleStyle, rowFrame: CGRect, headerFrame: CGRect, rtl: Bool) {
    self.rowFrame = rowFrame
    self.headerFrame = headerFrame
    self.rtl = rtl
    let targetFont = LodyTextStyle.conversationTitle.uiFont
    targetNaturalWidth = ceil((title as NSString).size(withAttributes: [.font: targetFont]).width)
    super.init(frame: rowFrame)

    isUserInteractionEnabled = false
    isAccessibilityElement = false
    accessibilityElementsHidden = true
    accessibilityIdentifier = "session-title-flight"
    clipsToBounds = true
    backgroundColor = .clear
    layer.zPosition = 1000

    sourceLabel.numberOfLines = 1
    sourceLabel.lineBreakMode = .byTruncatingTail
    sourceLabel.textAlignment = rtl ? .right : .left
    sourceLabel.attributedText = NSAttributedString(
      string: title,
      attributes: [
        .font: sourceStyle.uiFont,
        .foregroundColor: sourceStyle.uiColor,
        .kern: sourceStyle.textStyle.tracking,
      ]
    )

    targetContainer.clipsToBounds = true
    targetContainer.backgroundColor = .clear
    targetContainer.isUserInteractionEnabled = false

    targetLabel.numberOfLines = 1
    targetLabel.lineBreakMode = .byClipping
    targetLabel.textAlignment = rtl ? .right : .left
    // Match `ChatNavigationTitleBridge` (`fontOnly: true`, zero extra tracking).
    targetLabel.attributedText = NSAttributedString(
      string: title,
      attributes: [
        .font: targetFont,
        .foregroundColor: UIColor.label,
      ]
    )

    addSubview(sourceLabel)
    targetContainer.addSubview(targetLabel)
    addSubview(targetContainer)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  /// `0` places the title at the list row; `1` places it at the conversation header.
  func setProgress(_ progress: CGFloat) {
    let targetFrame = progress >= 0.5 ? headerFrame : rowFrame
    frame = targetFrame
    sourceLabel.alpha = 1 - progress
    targetContainer.alpha = progress

    let sourceHeight = rowFrame.height
    let sourceY = (targetFrame.height - sourceHeight) / 2
    let sourceX = rtl ? targetFrame.width - rowFrame.width : 0
    sourceLabel.frame = CGRect(x: sourceX, y: sourceY, width: rowFrame.width, height: sourceHeight)

    targetContainer.frame = CGRect(origin: .zero, size: targetFrame.size)
    let labelWidth = max(targetFrame.width, targetNaturalWidth)
    let targetHeight = headerFrame.height
    let targetY = (targetFrame.height - targetHeight) / 2
    let targetX = rtl ? targetFrame.width - labelWidth : 0
    targetLabel.frame = CGRect(x: targetX, y: targetY, width: labelWidth, height: targetHeight)

    if targetNaturalWidth > headerFrame.width && targetFrame.width > 0 {
      overflowMaskView.configure(size: targetFrame.size, rtl: rtl)
      targetContainer.mask = overflowMaskView
    } else {
      targetContainer.mask = nil
    }
  }
}

@MainActor
private final class SessionTitleFadeMaskView: UIView {
  override class var layerClass: AnyClass { CAGradientLayer.self }

  private var gradientLayer: CAGradientLayer { layer as! CAGradientLayer }

  func configure(size: CGSize, rtl: Bool) {
    frame = CGRect(origin: .zero, size: size)
    gradientLayer.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
    let fadeRatio = Double(max(0, 1 - 24 / max(1, size.width)))
    gradientLayer.locations = [0, NSNumber(value: fadeRatio), 1]
    gradientLayer.startPoint = CGPoint(x: rtl ? 1 : 0, y: 0.5)
    gradientLayer.endPoint = CGPoint(x: rtl ? 0 : 1, y: 0.5)
  }
}
