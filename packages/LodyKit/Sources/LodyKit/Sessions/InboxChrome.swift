import LodyDesignSystem
import SwiftUI
import UIKit

@MainActor
final class InboxChrome {
  struct Model: Equatable {
    var accountEmail = ""
    var workspaces: [AuthWorkspace]
    var selected: AuthWorkspace?
    var devices: InboxDevices
    var connection: HomeSyncState = .live

    static func == (lhs: Model, rhs: Model) -> Bool {
      lhs.accountEmail == rhs.accountEmail
        && lhs.workspaces == rhs.workspaces
        && lhs.selected == rhs.selected
        && lhs.devices.summary == rhs.devices.summary
        && lhs.connection == rhs.connection
    }
  }

  struct FilterMenuState: Equatable {
    var showsMachines = false
    var showsOwners = false
    var selectedMachineCount = 0
    var selectedOwnerCount = 0

    var active: Bool { selectedMachineCount > 0 || selectedOwnerCount > 0 }
  }

  var selectWorkspace: ((String) -> Void)?
  var createWorkspace: (() -> Void)? {
    didSet { workspace.createWorkspace = createWorkspace }
  }
  var openSettings: (() -> Void)?
  var openDebug: (() -> Void)?
  var openPullRequests: (() -> Void)?
  var pullRequestsAttentionCount = 0
  var newSession: (() -> Void)?
  var searchChanged: ((String) -> Void)?
  var openFilter: ((HomeFilterTab) -> Void)?
  var clearFilters: (() -> Void)?
  var selectScope: ((HomeScope) -> Void)?
  var filterState = FilterMenuState() {
    didSet {
      guard filterState != oldValue else { return }
      applyFilterButtonAppearance()
    }
  }
  /// Regular width: the Home destination this page is, and how to switch to another (`InboxPadBar`).
  var destination: HomeTab = .chats { didSet { padBar.destination = destination } }
  var selectDestination: ((HomeTab) -> Void)?
  /// Regular width can host a page (Schedules) in the detail column, as the desktop main area:
  /// it keeps search and its view menu under a plain title, without the capsule or bottom bar.
  private(set) var detailTitle: String?
  private var lastModel: Model?
  /// Replaces the Chats view menu (the Projects tab has its own choices).
  var compactMenu: (() -> UIMenu)?
  /// Replaces the view menu on every size class for pages with their own choices (Schedules).
  var pageMenu: (() -> UIMenu)?
  var selectArchives: (() -> Void)?
  var canMarkAllRead = false
  var markAllRead: (() -> Void)?
  var cancelSelection: (() -> Void)?
  var toggleAll: (() -> Void)?
  var deleteSelection: (() -> Void)?
  var selection: (count: Int, all: Bool)? { didSet { update(lastModel) } }

  private weak var host: UIViewController?
  private var header: LodyNavigationHeader?
  private let workspace = LodyMenuButton(frame: .zero)
  private let search = LodyNavigationSearch()
  private let padBar = InboxPadBar()
  private weak var content: UIViewController?
  private lazy var workspaceSlot = InboxBarSlot(workspace)
  private var workspaceItem: UIBarButtonItem?
  private var filterItem: UIBarButtonItem?
  private var toolbar: [UIBarButtonItem] = []
  private var naturalWidth: CGFloat = 44
  private var waitingForTransition = false
  /// While the expanded search field is active, the workspace capsule steps aside for it.
  private var searching = false
  private let syncPill = UIHostingConfiguration { HomeSyncPill(state: nil) }.margins(.all, 0).makeContentView()
  private var workspaceCollapsed = false
  private var syncState: HomeSyncState = .live
  private var syncShown: HomeSyncPill.Shown?
  private var recoveryTask: Task<Void, Never>?
  private(set) var syncConfigurationUpdateCount = 0
  private(set) var syncLayoutPassCount = 0
  private(set) var workspaceApplyCount = 0
  var currentSyncShown: HomeSyncPill.Shown? { syncShown }
  var isWorkspaceCollapsed: Bool { workspaceCollapsed }

  init(searchPlaceholder: String = String(localized: "search.field.placeholder", bundle: .lody)) {
    syncPill.backgroundColor = .clear
    syncPill.isUserInteractionEnabled = false
    syncPill.accessibilityIdentifier = "home-sync-status"
    workspace.accessibilityIdentifier = "workspace-menu"
    workspace.createWorkspace = { CreateWorkspaceController.present() }
    workspace.selected = { [weak self] id in self?.selected(id) }
    workspace.sized = { [weak self] width in
      self?.naturalWidth = width
      self?.layout()
    }
    workspace.scanToJoin = { E2EEPairingController.presentScanner() }
    // Every width: a search button that expands into the field (iOS 26 integratedButton).
    // No toolbar integration: with a toolbar-less page UIKit otherwise drops the button to the
    // bottom edge, under the system tab bar; without it UIKit keeps the button in the navigation bar.
    search.configure(LodyNavigationSearch.Config(
      placeholder: searchPlaceholder, placement: "integratedButton", hideWhenScrolling: false,
      allowToolbarIntegration: false
    ))
    search.emit = { [weak self] event, text in
      guard let self else { return }
      switch event {
      case "change": self.searchChanged?(text)
      case "focus": self.setSearching(true)
      case "cancel": self.setSearching(false)
      case "blur" where text.isEmpty: self.setSearching(false)
      default: break
      }
    }
    padBar.select = { [weak self] tab in self?.selectDestination?(tab) }
    padBar.openSettings = { [weak self] in self?.openSettings?() }
    padBar.openDebug = { [weak self] in self?.openDebug?() }
    padBar.create = { [weak self] in self?.newSession?() }
  }

  func attach(to host: UIViewController, content: UIViewController, scrollView: UIScrollView) {
    self.host = host
    self.content = content
    header = LodyNavigationHeader.of(host.navigationItem)
    padBar.attachScrollEdge(to: scrollView)
  }

  /// The list column's scroll view changed (the first-run guide replaced the empty list).
  func attachScrollEdge(_ scrollView: UIScrollView) { padBar.attachScrollEdge(to: scrollView) }

  func update(_ model: Model?) {
    guard let host, let header else { return }
    guard let model else {
      lastModel = nil
      clear()
      return
    }
    let modelChanged = lastModel != model
    lastModel = model
    if modelChanged {
      workspaceApplyCount += 1
      let name = model.selected?.name ?? String(localized: "common.workspace", bundle: .lody)
      workspace.setAccessibilityName(
        "\(String.localizedStringWithFormat(String(localized: "inbox.workspaceSwitch.accessibility", bundle: .lody), String(describing: name))), \(model.devices.summary)"
      )
      var avatar = LodyMenuAvatar()
      avatar.text = String(name.prefix(1))
      avatar.image = model.selected?.image ?? ""
      workspace.setAvatar(avatar)
      workspace.setLabel(name)
      // The capsule keeps to logo + name; connection state floats in the centre pill instead.
      updateSync(model.connection)
      workspace.setAccountEmail(model.accountEmail)
      workspace.setItems(menuItems(model))
      layout()
    } else {
      updateSync(model.connection)
    }
    let left = [workspaceItem ?? UIBarButtonItem(customView: workspaceSlot)]
    let filter = filterItem ?? UIBarButtonItem(image: UIImage(systemName: "line.3.horizontal.decrease"), menu: nil)
    filter.accessibilityLabel = String(localized: "inbox.settings.section.view", bundle: .lody)
    // Every size class shares the Chats view menu (grouping, scope, filters, row details, archive).
    if filterItem == nil || pageMenu != nil || compactMenu != nil {
      filter.menu = pageMenu?() ?? compactMenu?() ?? viewMenu()
    }
    filterItem = filter
    applyFilterButtonAppearance()
    if selection != nil {
      if header.search != nil { header.search = nil }
    } else if header.search !== search {
      header.search = search
    }
    // Destinations (including Today), Settings and create sit in the iPhone tab bar, or in `InboxPadBar` at regular width.
    var right = [filter]
    (workspaceItem, filterItem) = (left[0], filter)
    var shownLeft = searching || detailTitle != nil ? [] : left
    var navTitle: String? = detailTitle
    if let selection {
      let all = selection.all ? String(localized: "home.batch.none", bundle: .lody) : String(localized: "home.batch.all", bundle: .lody)
      shownLeft = [UIBarButtonItem(title: all, primaryAction: UIAction { [weak self] _ in self?.toggleAll?() })]
      let trash = UIBarButtonItem(systemItem: .trash, primaryAction: UIAction { [weak self] _ in self?.deleteSelection?() })
      trash.isEnabled = selection.count > 0
      trash.tintColor = .systemRed
      trash.accessibilityIdentifier = "archive-delete"
      right = [UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.cancelSelection?() }), trash]
      navTitle = String.localizedStringWithFormat(String(localized: "home.batch.count", bundle: .lody), String(selection.count))
    }
    if host.navigationItem.title != navTitle { host.navigationItem.title = navTitle }
    if header.leftItems ?? [] != shownLeft { header.leftItems = shownLeft.isEmpty ? nil : shownLeft }
    if header.rightItems != right { header.rightItems = right }
    showToolbar()
  }

  /// Moves the page between the list column (or a tab) and the regular-width detail column.
  func setDetailTitle(_ title: String?) {
    guard detailTitle != title else { return }
    detailTitle = title
    if detailTitle != nil, lastModel == nil, let host { showSync(nil, in: host) }
    update(lastModel)
  }

  func detach() {
    clear()
    header = nil
    host = nil
  }

  private func clear() {
    lastModel = nil
    workspace.setAccountEmail("")
    workspace.setItems([])
    recoveryTask?.cancel()
    recoveryTask = nil
    syncState = .live
    if syncShown != nil {
      syncShown = nil
      syncConfigurationUpdateCount += 1
      syncPill.configuration = UIHostingConfiguration { HomeSyncPill(state: nil) }.margins(.all, 0)
    }
    workspaceCollapsed = false
    workspace.setLabelHidden(false)
    guard let header else { return }
    if let item = workspaceItem, header.leftItems == [item] { header.leftItems = nil }
    if let right = header.rightItems, right.contains(where: { $0 === filterItem }) {
      header.rightItems = nil
    }
    if header.search === search { header.search = nil }
    if let host, host.navigationItem.titleView === syncPill { host.navigationItem.titleView = nil }
    showPadBar(false)
    if let host, !toolbar.isEmpty, host.toolbarItems ?? [] == toolbar {
      host.setToolbarItems(nil, animated: false)
      if let navigation = host.navigationController, navigation.topViewController === host {
        navigation.setToolbarHidden(true, animated: false)
      }
    }
  }

  private func showToolbar() {
    guard let host else { return }
    // Even a nonanimated item update can replace UIKit's retiring glass during push/pop.
    if let transition = host.navigationController?.transitionCoordinator {
      guard !waitingForTransition else { return }
      waitingForTransition = true
      transition.animate(alongsideTransition: nil) { [weak self] _ in
        self?.waitingForTransition = false
        self?.showToolbar()
      }
      return
    }
    let regular = host.traitCollection.horizontalSizeClass == .regular
    showPadBar(regular && detailTitle == nil)
    // iPhone's search lives in the navigation bar and new chat in the system tab bar, so no bottom toolbar on either layout.
    if !toolbar.isEmpty, host.toolbarItems ?? [] == toolbar { host.setToolbarItems(nil, animated: false) }
    toolbar = []
    if let navigation = host.navigationController, navigation.topViewController === host {
      navigation.setToolbarHidden(true, animated: false)
    }
  }

  func layout() {
    guard let host else { return }
    let insets = host.view.safeAreaInsets
    let width = host.view.bounds.width - insets.left - insets.right
    let limit = max(44, width - 192)
    workspaceSlot.size = CGSize(width: min(naturalWidth, limit), height: 44)
    updatePadBarSafeArea(shown: padBar.superview === host.view)
  }

  private func updatePadBarSafeArea(shown: Bool) {
    guard let content else { return }
    let inset: CGFloat
    if shown, let host {
      let baseSafeBottom = max(
        0,
        host.view.safeAreaInsets.bottom - (host === content ? host.additionalSafeAreaInsets.bottom : 0)
      )
      let bottomClearance = max(InboxPadBar.bottomSpacing, InboxPadBar.minimumBottomInset - baseSafeBottom)
      inset = InboxPadBar.height + bottomClearance + InboxPadBar.contentGap
    } else {
      inset = 0
    }
    if abs(content.additionalSafeAreaInsets.bottom - inset) > 0.5 {
      content.additionalSafeAreaInsets.bottom = inset
    }
  }

  private func showPadBar(_ shown: Bool) {
    updatePadBarSafeArea(shown: shown)
    guard shown, let host else {
      padBar.removeFromSuperview()
      return
    }
    guard padBar.superview !== host.view else { return }
    padBar.removeFromSuperview()
    padBar.translatesAutoresizingMaskIntoConstraints = false
    host.view.addSubview(padBar)
    let keyboard = padBar.bottomAnchor.constraint(
      equalTo: host.view.keyboardLayoutGuide.topAnchor,
      constant: -InboxPadBar.bottomSpacing
    )
    keyboard.priority = .defaultHigh
    NSLayoutConstraint.activate([
      padBar.leadingAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.leadingAnchor),
      padBar.trailingAnchor.constraint(equalTo: host.view.safeAreaLayoutGuide.trailingAnchor),
      keyboard,
      padBar.bottomAnchor.constraint(
        lessThanOrEqualTo: host.view.safeAreaLayoutGuide.bottomAnchor,
        constant: -InboxPadBar.bottomSpacing
      ),
      padBar.bottomAnchor.constraint(
        lessThanOrEqualTo: host.view.bottomAnchor,
        constant: -InboxPadBar.minimumBottomInset
      ),
    ])
  }

  /// The switcher lists only workspaces; devices and workspace editing live in Settings.
  private func menuItems(_ model: Model) -> [LodyMenuItem] {
    model.workspaces.map { workspace in
      var item = LodyMenuItem()
      item.id = workspace.id
      item.title = workspace.name
      item.encrypted = workspace.resolvedMode == .e2ee
      item.retrySelection = workspace.resolvedMode != .plaintext
      item.selected = workspace.id == model.selected?.id
      // Each workspace shows its real logo, its initial until that loads (as the capsule).
      item.photo = workspace.image ?? ""
      item.monogram = String(workspace.name.prefix(1)).uppercased()
      return item
    }
  }

  private func selected(_ id: String) {
    selectWorkspace?(id)
  }

  private func setSearching(_ value: Bool) {
    guard searching != value, let header else { return }
    searching = value
    guard let workspaceItem else { return }
    header.leftItems = value || detailTitle != nil ? nil : [workspaceItem]
  }

  /// Chats view menu: toggles for what each chat row's second line shows. Built when the menu
  /// opens (uncached) so the checkmarks always match the stored choice, and a tap closes the menu:
  /// keeping it open never redrew the checkmark (UIKit shows a copy of the actions), so the
  /// setting changed while the check stayed put.
  func viewMenu() -> UIMenu {
    let options: [(ChatRowDetails, String, String)] = [
      (.project, "home.view.project", "folder"),
      (.pullRequest, "home.view.pullRequest", "arrow.triangle.pull"),
      (.branch, "home.view.branch", "arrow.triangle.branch"),
    ]
    let toggles: [UIMenuElement] = [UIDeferredMenuElement.uncached { completion in
      let current = ChatRowDetails.stored
      completion(options.map { option, key, symbol in
        UIAction(
          title: String(localized: String.LocalizationValue(key), bundle: .lody), image: UIImage(systemName: symbol),
          state: current.contains(option) ? .on : .off
        ) { _ in
          var next = ChatRowDetails.stored
          if next.contains(option) { next.remove(option) } else { next.insert(option) }
          ChatRowDetails.store(next)
        }
      })
    }]
    // Single choice; uncached so the check follows the stored value after each pick.
    let groupings = UIDeferredMenuElement.uncached { completion in
      let current = HomeGrouping.stored
      completion([(HomeGrouping.time, "clock"), (.project, "folder"), (.status, "circle.dashed")].map { grouping, symbol in
        UIAction(
          title: String(localized: String.LocalizationValue("home.grouping." + grouping.rawValue), bundle: .lody),
          image: UIImage(systemName: symbol), state: current == grouping ? .on : .off
        ) { _ in HomeGrouping.store(grouping) }
      })
    }
    let scopes = UIDeferredMenuElement.uncached { [weak self] completion in
      let current = HomeScope.stored
      completion([(HomeScope.mine, "person"), (.team, "person.2")].map { scope, symbol in
        UIAction(
          title: String(localized: String.LocalizationValue("home.scope." + scope.rawValue), bundle: .lody),
          image: UIImage(systemName: symbol), state: current == scope ? .on : .off
        ) { [weak self] _ in
          if let selectScope = self?.selectScope {
            selectScope(scope)
          } else {
            HomeScope.store(scope)
          }
        }
      })
    }
    let filters = UIDeferredMenuElement.uncached { [weak self] completion in
      guard let self else { completion([]); return }
      let state = self.filterState
      var items: [UIMenuElement] = []
      if state.showsMachines {
        let title = state.selectedMachineCount == 0
          ? String(localized: "home.filter.machines", bundle: .lody)
          : String.localizedStringWithFormat(
            String(localized: "home.filter.machinesCount", bundle: .lody),
            state.selectedMachineCount
          )
        items.append(UIAction(
          title: title,
          image: UIImage(systemName: "desktopcomputer"),
          state: state.selectedMachineCount > 0 ? .on : .off
        ) { [weak self] _ in self?.openFilter?(.machines) })
      }
      if state.showsOwners {
        let title = state.selectedOwnerCount == 0
          ? String(localized: "home.filter.owners", bundle: .lody)
          : String.localizedStringWithFormat(
            String(localized: "home.filter.ownersCount", bundle: .lody),
            state.selectedOwnerCount
          )
        items.append(UIAction(
          title: title,
          image: UIImage(systemName: "person.crop.circle"),
          state: state.selectedOwnerCount > 0 ? .on : .off
        ) { [weak self] _ in self?.openFilter?(.owners) })
      }
      completion(items)
    }
    // UIKit caps a menu's height and gives no API to raise it, so the single-choice and filter
    // sections lay their options side by side (.medium) to keep every row on screen without scrolling.
    let scopeMenu = UIMenu(title: String(localized: "home.view.scope", bundle: .lody), options: [.displayInline, .singleSelection], children: [scopes])
    scopeMenu.preferredElementSize = .medium
    let groupingMenu = UIMenu(title: String(localized: "home.view.grouping", bundle: .lody), options: [.displayInline, .singleSelection], children: [groupings])
    groupingMenu.preferredElementSize = .medium
    let filterMenu = UIMenu(title: String(localized: "home.filter.menuTitle", bundle: .lody), options: .displayInline, children: [filters])
    filterMenu.preferredElementSize = .medium
    let pullRequestsEntry = UIMenu(options: .displayInline, children: [UIDeferredMenuElement.uncached { [weak self] completion in
      guard let self, let open = self.openPullRequests else { completion([]); return }
      let attention = self.pullRequestsAttentionCount
      let subtitle: String?
      if attention > 0 {
        subtitle = String.localizedStringWithFormat(
          String(localized: "prs.menu.attentionSubtitle", bundle: .lody),
          attention
        )
      } else {
        subtitle = nil
      }
      completion([UIAction(
        title: String(localized: "prs.title", bundle: .lody),
        subtitle: subtitle,
        image: LodyIcon.pullRequest.uiImage ?? UIImage(systemName: "arrow.triangle.pull")
      ) { _ in open() }])
    }])
    return UIMenu(
      children: [
        pullRequestsEntry,
        scopeMenu,
        groupingMenu,
        filterMenu,
        UIMenu(title: String(localized: "home.view.details", bundle: .lody), options: .displayInline, children: toggles),
        archiveAndReadMenu(),
        UIDeferredMenuElement.uncached { [weak self] completion in
          guard let select = self?.selectArchives else { completion([]); return }
          completion([UIAction(title: String(localized: "home.batch.select", bundle: .lody), image: UIImage(systemName: "checkmark.circle")) { _ in select() }])
        },
      ]
    )
  }

  private func applyFilterButtonAppearance() {
    guard let filterItem else { return }
    let showActive = pageMenu == nil && compactMenu == nil && filterState.active
    if showActive {
      filterItem.image = UIImage(systemName: "line.3.horizontal.decrease.circle.fill")?
        .withTintColor(LodyUIColor.accentFg, renderingMode: .alwaysOriginal)
      filterItem.tintColor = LodyUIColor.accentFg
    } else {
      filterItem.image = UIImage(systemName: "line.3.horizontal.decrease")
      filterItem.tintColor = .label
    }
  }

  /// Centre pill, as on the web mobile header: syncing / connecting, plus a brief "connected" flash on recovery.
  private func updateSync(_ next: HomeSyncState) {
    guard let host else { return }
    let previous = syncState
    syncState = next
    if next == .live, previous != .live {
      recoveryTask?.cancel()
      showSync(.recovered, in: host)
      recoveryTask = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(1200))
        guard let self, !Task.isCancelled, self.syncState == .live, let host = self.host else { return }
        self.showSync(nil, in: host)
      }
      return
    }
    if next != .live { recoveryTask?.cancel() }
    let shown: HomeSyncPill.Shown? = switch next {
    case .live: syncShown == .recovered ? .recovered : nil
    case .syncing: .syncing
    case .connecting: .connecting
    }
    showSync(shown, in: host)
  }

  private func showSync(_ shown: HomeSyncPill.Shown?, in host: UIViewController) {
    let collapsed = shown != nil && detailTitle == nil && selection == nil
    let expectedTitleView: UIView? = collapsed ? syncPill : nil
    let configChanged = syncShown != shown
    let layoutChanged = workspaceCollapsed != collapsed || host.navigationItem.titleView !== expectedTitleView
    guard configChanged || layoutChanged else { return }
    if configChanged {
      syncShown = shown
      syncConfigurationUpdateCount += 1
      syncPill.configuration = UIHostingConfiguration { HomeSyncPill(state: shown) }.margins(.all, 0)
    }
    guard layoutChanged || collapsed else { return }
    let animate = workspaceCollapsed != collapsed && host.viewIfLoaded?.window != nil && !UIAccessibility.isReduceMotionEnabled
    workspaceCollapsed = collapsed
    syncLayoutPassCount += 1
    let bar = host.navigationController?.navigationBar
    bar?.layoutIfNeeded()
    let changes = {
      self.workspace.setLabelHidden(collapsed)
      host.navigationItem.titleView = expectedTitleView
      bar?.layoutIfNeeded()
    }
    if animate {
      let fadeDuration = collapsed ? LodyMotion.base : LodyMotion.slower
      let layoutDuration = collapsed ? LodyMotion.slow : LodyMotion.slower
      UIView.transition(with: workspace.nameView, duration: fadeDuration, options: [.transitionCrossDissolve, .allowAnimatedContent, .beginFromCurrentState]) {
        UIView.animate(
          withDuration: layoutDuration, delay: 0, options: [.curveEaseInOut, .beginFromCurrentState], animations: changes
        ) { _ in self.workspace.settle() }
      }
    } else {
      changes()
      workspace.settle()
    }
  }

  /// Mark all as read (directly above Archived; disabled when there are no unread conversations)
  /// and the Archived switch. Uncached so both enabled state and checkmark stay fresh when opened.
  private func archiveAndReadMenu() -> UIMenuElement {
    UIMenu(options: .displayInline, children: [UIDeferredMenuElement.uncached { [weak self] completion in
      completion(self?.archiveAndReadActions() ?? [])
    }])
  }

  func archiveAndReadActions() -> [UIAction] {
    let canMark = canMarkAllRead && markAllRead != nil
    let markAll = UIAction(
      title: String(localized: "home.view.markAllRead", bundle: .lody),
      image: UIImage(systemName: "envelope.open"),
      attributes: canMark ? [] : .disabled
    ) { [weak self] _ in
      self?.markAllRead?()
    }
    let shown = HomeArchive.shown
    let archived = UIAction(
      title: String(localized: "home.view.archived", bundle: .lody), image: UIImage(systemName: "archivebox"),
      state: shown ? .on : .off
    ) { _ in HomeArchive.set(!shown) }
    return [markAll, archived]
  }
}

// UIKit sizes bar custom views to the bar's height; the control keeps its 44 pt target and overflows the slot.
// The control is pinned to the slot's leading edge, never centred: while the bar resizes the slot (the name
// collapsing to the logo) or gives it less width than asked, centring pushed the avatar past the leading edge.
private final class InboxBarSlot: UIView {
  private let content: UIView
  private var width: NSLayoutConstraint!
  private var height: NSLayoutConstraint!
  var size = CGSize(width: 44, height: 44) {
    didSet {
      width.constant = size.width
      height.constant = size.height
      setNeedsLayout()
    }
  }

  init(_ content: UIView) {
    self.content = content
    super.init(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
    translatesAutoresizingMaskIntoConstraints = false
    addSubview(content)
    width = widthAnchor.constraint(equalToConstant: 44)
    height = heightAnchor.constraint(equalToConstant: 44)
    NSLayoutConstraint.activate([width, height])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func layoutSubviews() {
    super.layoutSubviews()
    let x = effectiveUserInterfaceLayoutDirection == .rightToLeft ? bounds.maxX - size.width : bounds.minX
    content.frame = CGRect(x: x, y: bounds.midY - size.height / 2, width: size.width, height: size.height)
  }
}
