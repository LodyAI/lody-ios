import LodyDesignSystem
import SwiftUI
import UIKit

// The Home list in the mobile design language, on iPhone and in the iPad / iPhone Duo split. Reference design:
// the native mobile chat-list layout.
//
// It renders the same `InboxSections` projection as the other list hosts and emits
// the same `rowPress` / `rowAction` events, so `InboxController` keeps owning state,
// preferences and actions. Status replaces the trailing age when a chat needs
// attention; collapsed groups show their count and most urgent
// state. Cells are pure UIKit list cells (`ChatListSessionCell`, `ChatListGroupHeaderCell`,
// `ChatListMoreCell`, `ChatSectionHeaderCell`) styled on design-system tokens for 120Hz scrolling.
//
// With `status` hooks (Home), a long press opens the native context menu with a tail preview
// of the conversation, and moving while still pressed lifts the row into a UIKit drag across
// sections (as desktop, a nested row moves on its own); incoming layouts wait until it lands.
@MainActor
final class ChatListView: UIView, UICollectionViewDelegate {
  private enum TreeRole: Equatable {
    case standalone
    case opener(expanded: Bool)
    case child(isFirst: Bool)
  }

  private enum EntryKind: Equatable {
    case header(expanded: Bool?, canToggle: Bool)
    case link
    case session(TreeRole)
    case more

    var isSession: Bool {
      if case .session = self { return true }
      return false
    }

    var expanded: Bool? {
      switch self {
      case let .header(expanded, _): return expanded
      case let .session(.opener(expanded)): return expanded
      case .link, .more, .session: return nil
      }
    }

    var firstChild: Bool {
      if case .session(.child(isFirst: true)) = self { return true }
      return false
    }
  }

  private enum Item: Hashable {
    case session(String)
    case scoped(section: String, row: String)

    var row: String {
      switch self {
      case .session(let id), .scoped(_, let id): id
      }
    }
  }

  private struct Entry {
    let kind: EntryKind
    let row: LodyListRow
  }

  /// Cohesive committed list state kept in lockstep with `dataSource` before each apply.
  /// Updated before `dataSource.apply` because `UICollectionViewCompositionalLayout`'s section
  /// provider reads `sectionIds` synchronously during apply; `applyingSections` + `sectionGeneration`
  /// fence UIKit geometry queries while an apply is in flight.
  private struct ListProjection {
    var entries: [Item: Entry] = [:]
    var sectionByItem: [Item: String] = [:]
    var moveDirections: [String: StatusViewMoveDirections] = [:]
    var labels: [String: Header] = [:]
    var sectionIds: [String] = []
    var sectionIdSet: Set<String> = []
    var sectionIndexById: [String: Int] = [:]
    var itemIds: [Item] = []

    mutating func collapseSection(_ id: String) -> [Item] {
      var removed: [Item] = []
      for item in itemIds where sectionByItem[item] == id {
        entries[item] = nil
        sectionByItem[item] = nil
        removed.append(item)
      }
      if !removed.isEmpty {
        let removedSet = Set(removed)
        itemIds.removeAll { removedSet.contains($0) }
      }
      return removed
    }

    mutating func expandSection(_ id: String, items inserted: [Item], entries addedEntries: [Item: Entry]) {
      for (item, entry) in addedEntries {
        entries[item] = entry
        sectionByItem[item] = id
      }
      guard !inserted.isEmpty, let sectionIndex = sectionIds.firstIndex(of: id) else { return }
      let priorSections = Set(sectionIds[..<sectionIndex])
      let insertPos = itemIds.lastIndex(where: { item in
        guard let section = sectionByItem[item] else { return false }
        return priorSections.contains(section)
      }).map { $0 + 1 } ?? 0
      itemIds.insert(contentsOf: inserted, at: insertPos)
    }
  }

  private struct ChromeLayoutCache {
    struct InputKey: Equatable {
      let offsetY: CGFloat
      let adjustedTop: CGFloat
      let topAccessoryHeight: CGFloat
      let bounds: CGRect
    }

    var pinnedHeaderModel: ChatSectionHeaderModel?
    var pinnedSlotHeight: CGFloat = 0
    var lastTopFadeFrame: CGRect = .null
    var lastPinnedHeaderFrame: CGRect = .null
    var lastPinnedHeaderAlpha: CGFloat = -1
    var lastInput: InputKey?
    var dirty = true
  }

  var forwarded: ((String, [String: Any]) -> Void)?
  private(set) var collection: UICollectionView!
  private var dataSource: UICollectionViewDiffableDataSource<String, Item>!
  private var projection = ListProjection()
  private var itemVersions: [Item: Int] = [:]
  private var itemVersionCounter = 0
  /// Both the inline and pinned label render this same value. Index-only
  /// changes must not cause a header reload or interrupt a scrub.
  private struct Header: Equatable {
    let title: String
    let isProject: Bool
    let repository: String
    let count: String
    let menu: [LodyListAction]

    init(_ section: LodyListSection) {
      title = section.rows.first?.parent == true ? "" : section.header
      isProject = section.project != nil
      repository = section.project?.repository ?? ""
      count = section.headerValue
      menu = section.headerMenu
    }
  }
  private static let topFadeTail = LodySpacing.xxxl
  private static var topFadeOpacity: CGFloat {
    if #available(iOS 26.0, *) { return LodyEdgeFade.opacity }
    return 1
  }
  private let placeholder = UILabel()
  private let topFade = LodyEdgeFade(
    edge: .top,
    opacity: ChatListView.topFadeOpacity,
    fadeHeight: ChatListView.topFadeTail
  )
  private let pinnedHeader = ChatPinnedHeaderHost()
  private var chrome = ChromeLayoutCache()
  private var usesPinnedTopSlot: Bool {
    guard pinsGroupLabels, let first = projection.sectionIds.first else { return false }
    return !(projection.labels[first]?.title ?? "").isEmpty
  }
  private var placeholderText = ""
  var owners: [String: WorkspaceMember] = [:] { didSet { if owners != oldValue { detailsChanged() } } }
  private var details = ChatRowDetails.stored
  /// The last projection, re-applied when an opener folds or unfolds.
  private var lastSections: [LodyListSection] = []
  /// Device-local group folds and opener family folds persisted with coalesced async writes.
  let folds = ChatListFolds()
  /// The same scope owns folding, cached rows and index availability.
  /// Leave project grouping or change accounts to discard the previous projection.
  var projectScope: String? {
    didSet {
      guard projectScope != oldValue else { return }
      projectGroups = projectScope.map { _ in InboxSections.ProjectGroups(isCollapsed: folds.isGroupCollapsed) }
      projectIndex.update([])
      collection.showsVerticalScrollIndicator = true
    }
  }
  private(set) var projectGroups: InboxSections.ProjectGroups?
  private var projectIndexEnabled: Bool { projectGroups != nil }
  var onProjectFoldChanged: (() -> Void)?
  /// Whether the projection has any row, collapsed or not (the empty-state text hides otherwise).
  private(set) var hasRows = false
  /// Optional height reserved directly beneath the navigation bar (e.g. Home's active filter bar).
  var topAccessoryHeight: CGFloat = 0 {
    didSet {
      guard abs(topAccessoryHeight - oldValue) > 0.5 else { return }
      chrome.dirty = true
      updateTopFade(animateInsets: window != nil)
    }
  }
  /// UIKit owns a single section header and its push-off at the next section.
  /// Search labels remain in the flow and never collapse.
  var pinsGroupLabels = true {
    didSet {
      guard pinsGroupLabels != oldValue else { return }
      folds.groupsEnabled = pinsGroupLabels
      chrome.dirty = true
      collection.collectionViewLayout.invalidateLayout()
      updateTopFade()
    }
  }
  /// Archived mode: a darker, greyer page and grey titles, so the archive never reads as the inbox.
  var archivedStyle = false {
    didSet {
      guard archivedStyle != oldValue else { return }
      let pageColor = archivedStyle ? LodyUIColor.bgArchived : LodyUIColor.bgBase
      backgroundColor = pageColor
      topFade.color = pageColor
      folds.groupScope = archivedStyle ? "archived:" : ""
      var snapshot = dataSource.snapshot()
      snapshot.reconfigureItems(snapshot.itemIdentifiers)
      dataSource.apply(snapshot, animatingDifferences: false)
    }
  }
  /// The conversation shown beside the list (iPad and unfolded iPhone Duo split); it stays highlighted.
  var selectedRowId = "" {
    didSet {
      guard selectedRowId != oldValue else { return }
      var snapshot = dataSource.snapshot()
      let affected = snapshot.itemIdentifiers.filter { $0.row == selectedRowId || $0.row == oldValue }
      guard !affected.isEmpty else { return }
      snapshot.reconfigureItems(affected)
      dataSource.apply(snapshot, animatingDifferences: false)
    }
  }
  private lazy var projectIndex = InboxProjectIndex(scroll: collection)
  private var applyingSections = false
  private var isUpdatingTopFade = false
  private var sectionGeneration = 0
  private var detailsObserver: NSObjectProtocol?
  /// Status view hooks; nil leaves rows undraggable and the context menu flat.
  var status: ChatListStatusHooks? {
    didSet { collection.dragInteractionEnabled = status != nil || referenceDrag != nil }
  }
  /// The payload for dragging a row onto a conversation page to reference it there; nil (or a nil
  /// payload) leaves the row a status move only.
  var referenceDrag: (@MainActor (_ rowId: String) -> SessionReferenceDrag?)? {
    didSet { collection.dragInteractionEnabled = status != nil || referenceDrag != nil }
  }
  /// A reference drag left the list past its trailing edge, toward the conversation beside it.
  var onReferenceDragLeave: (() -> Void)?
  /// A lifted row that only references (it cannot move here).
  private var referenceDragging = false
  /// Provides a conversation tail preview view controller for long-press context menus.
  var previewControllerProvider: ((_ row: LodyListRow, _ width: CGFloat) -> UIViewController?)?
  /// The row being dragged; incoming sections wait in `deferredSections` until it lands.
  private var dragging: Item?
  private var deferredSections: [LodyListSection]?
  private var lastDropTarget: StatusViewCommand?
  private let dropFeedback = UISelectionFeedbackGenerator()
  private var dragScroll: CADisplayLink?
  private var dragScrollSpeed: CGFloat = 0
  /// The drop session the edge scroll belongs to, so the target and haptics follow the rows that
  /// scroll under a finger that stays still.
  private weak var scrollingDrop: UIDropSession?
  private let dropIndicatorLine = UIView()
  private let dropIndicatorDot = UIView()
  private let dropHeaderHighlight = UIView()
  /// The opener whose opened children leave the list while it is dragged, so the family moves as one.
  private var liftedFamily: String?
  private lazy var foldMotion = ChatListFoldMotion(collection: collection)
  /// Set while a fold's snapshot is applied; `foldMotion` animates it.
  private var foldingFamily = false
  private var resignObserver: NSObjectProtocol?

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = LodyUIColor.bgBase
    var config = UICollectionLayoutListConfiguration(appearance: .plain)
    config.showsSeparators = false
    config.backgroundColor = .clear
    config.headerMode = .supplementary
    config.headerTopPadding = 0
    config.trailingSwipeActionsConfigurationProvider = { [weak self] path in self?.swipe(path, leading: false) }
    config.leadingSwipeActionsConfigurationProvider = { [weak self] path in self?.swipe(path, leading: true) }
    let layout = UICollectionViewCompositionalLayout { [weak self] index, environment in
      let id: String?
      if let self, index < self.projection.sectionIds.count {
        id = self.projection.sectionIds[index]
      } else {
        id = self?.dataSource?.sectionIdentifier(for: index)
      }
      let title = id.flatMap { self?.projection.labels[$0]?.title } ?? ""
      var sectionConfig = config
      // Untitled first sections start at the navigation safe area without a blank header.
      // When pinning is active on a titled first section, `pinnedHeader` owns its slot above
      // `collection`'s top content inset so UIKit's soft scroll edge blurs seamlessly behind it.
      if index == 0 && (title.isEmpty || self?.pinsGroupLabels == true) { sectionConfig.headerMode = .none }
      let section = NSCollectionLayoutSection.list(using: sectionConfig, layoutEnvironment: environment)
      section.interGroupSpacing = 0
      section.boundarySupplementaryItems.forEach {
        $0.pinToVisibleBounds = false
        $0.zIndex = 2
      }
      return section
    }
    // Group spacing belongs between sections, not inside the pinned label.
    let layoutConfiguration = UICollectionViewCompositionalLayoutConfiguration()
    layoutConfiguration.interSectionSpacing = LodySpacing.md
    layout.configuration = layoutConfiguration
    let collection = ChatListCollectionView(frame: bounds, collectionViewLayout: layout)
    collection.onLayout = { [weak self] in
      self?.updateTopFade()
      self?.refreshProjectIndex()
    }
    self.collection = collection
    collection.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    collection.backgroundColor = .clear
    collection.delegate = self
    collection.selfSizingInvalidation = .disabled
    collection.allowsSelectionDuringEditing = true
    collection.allowsMultipleSelectionDuringEditing = true
    collection.accessibilityIdentifier = "home-chat-list"
    addSubview(collection)
    collection.dragDelegate = self
    collection.dropDelegate = self
    collection.dragInteractionEnabled = false
    if #available(iOS 26.0, *) {
      collection.topEdgeEffect.isHidden = false
      collection.topEdgeEffect.style = .soft
    }
    topFade.color = LodyUIColor.bgBase
    addSubview(topFade)
    pinnedHeader.isHidden = true
    addSubview(pinnedHeader)
    LodyScrollEdges.shape(pinnedHeader, around: collection, edge: .top)
    dropHeaderHighlight.backgroundColor = LodyUIColor.fillSelected
    dropHeaderHighlight.layer.cornerRadius = LodyRadius.sm
    dropHeaderHighlight.layer.cornerCurve = .continuous
    dropHeaderHighlight.isUserInteractionEnabled = false
    dropHeaderHighlight.isHidden = true
    addSubview(dropHeaderHighlight)
    dropIndicatorLine.backgroundColor = LodyUIColor.accentDefault
    dropIndicatorLine.layer.cornerRadius = 1.25
    dropIndicatorLine.isUserInteractionEnabled = false
    dropIndicatorLine.isHidden = true
    addSubview(dropIndicatorLine)
    dropIndicatorDot.backgroundColor = LodyUIColor.accentDefault
    dropIndicatorDot.layer.cornerRadius = 4
    dropIndicatorDot.isUserInteractionEnabled = false
    dropIndicatorDot.isHidden = true
    addSubview(dropIndicatorDot)
    let sessionCell = UICollectionView.CellRegistration<ChatListSessionCell, Item> { [weak self] cell, _, item in
      if cell.onActivateRow == nil {
        cell.onActivateRow = { [weak self] rowId in
          self?.openRowById(rowId)
        }
      }
      self?.configureSession(cell, item)
    }
    let groupHeaderCell = UICollectionView.CellRegistration<ChatListGroupHeaderCell, Item> { [weak self] cell, _, item in
      self?.configureGroupHeader(cell, item)
    }
    let moreCell = UICollectionView.CellRegistration<ChatListMoreCell, Item> { [weak self] cell, _, item in
      self?.configureMore(cell, item)
    }
    let header = UICollectionView.SupplementaryRegistration<ChatSectionHeaderCell>(
      elementKind: UICollectionView.elementKindSectionHeader
    ) { [weak self] view, _, path in
      guard let self, let id = self.dataSource.sectionIdentifier(for: path.section) else { return }
      self.configureHeaderView(view, id: id)
    }
    dataSource = UICollectionViewDiffableDataSource(collectionView: collection) { [weak self] view, path, item in
      guard let kind = self?.projection.entries[item]?.kind else {
        return view.dequeueConfiguredReusableCell(using: sessionCell, for: path, item: item)
      }
      switch kind {
      case .session:
        return view.dequeueConfiguredReusableCell(using: sessionCell, for: path, item: item)
      case .header, .link:
        return view.dequeueConfiguredReusableCell(using: groupHeaderCell, for: path, item: item)
      case .more:
        return view.dequeueConfiguredReusableCell(using: moreCell, for: path, item: item)
      }
    }
    dataSource.supplementaryViewProvider = { view, _, path in
      view.dequeueConfiguredReusableSupplementary(using: header, for: path)
    }

    placeholder.font = LodyTextStyle.body.uiFont
    placeholder.textColor = LodyUIColor.textSecondary
    placeholder.textAlignment = .center
    placeholder.numberOfLines = 0
    placeholder.adjustsFontForContentSizeCategory = true
    placeholder.isHidden = true
    addSubview(placeholder)
    projectIndex.accessibilityLabel = String(localized: "inbox.projectIndex.accessibility", bundle: .lody)
    projectIndex.accessibilityHint = String(localized: "inbox.projectIndex.hint", bundle: .lody)
    projectIndex.jump = { [weak self] in self?.jumpToSection($0) }
    addSubview(projectIndex)
    detailsObserver = NotificationCenter.default.addObserver(forName: .lodyChatRowDetailsChanged, object: nil, queue: .main) {
      [weak self] _ in MainActor.assumeIsolated { self?.detailsChanged() }
    }
    // A modal, the app switcher or a call interrupts the drag; the edge scroll must not keep running.
    resignObserver = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) {
      [weak self] _ in MainActor.assumeIsolated { self?.stopDragScroll() }
    }
    lodyObserveTraitChanges([.preferredContentSizeCategory]) { (view: ChatListView, _: UITraitCollection) in
      view.handleContentSizeCategoryChange()
    }
  }

  /// Refreshes cached fonts, visible/prefetched cells, headers, and explicit heights on Dynamic Type change.
  private func handleContentSizeCategoryChange() {
    ChatListStyleCache.refreshFontsIfNeeded(for: traitCollection)
    chrome.pinnedSlotHeight = 0
    chrome.pinnedHeaderModel = nil
    chrome.dirty = true
    itemVersionCounter += 1
    let bumped = itemVersionCounter
    for item in projection.itemIds {
      itemVersions[item] = bumped
    }
    for cell in collection.visibleCells {
      if let listCell = cell as? ChatListBaseCell,
         let path = collection.indexPath(for: cell),
         let item = dataSource.itemIdentifier(for: path) {
        configure(listCell, item)
      }
    }
    for case let header as ChatSectionHeaderCell in collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader) {
      configureHeaderView(header, id: header.sectionId)
    }
    collection.collectionViewLayout.invalidateLayout()
    updateTopFade()
  }

  isolated deinit {
    if let detailsObserver { NotificationCenter.default.removeObserver(detailsObserver) }
    if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
  }

  /// The view menu changed which details rows show: re-render visible rows in place.
  private func detailsChanged() {
    details = ChatRowDetails.stored
    var snapshot = dataSource.snapshot()
    snapshot.reconfigureItems(snapshot.itemIdentifiers.filter { projection.entries[$0]?.kind.isSession == true })
    dataSource.apply(snapshot, animatingDifferences: false)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func layoutSubviews() {
    super.layoutSubviews()
    if projectIndex.frame.size != bounds.size { projectIndex.cancel() }
    if collection.frame != bounds { collection.frame = bounds }
    if projectIndex.frame != bounds { projectIndex.frame = bounds }
    refreshProjectIndex()
    updateTopFade()
    let inset = LodyLayout.listEdgeX * 2
    let safe = safeAreaLayoutGuide.layoutFrame
    let safeOriginX = safe.width > 0 ? safe.minX : bounds.minX
    let safeWidth = safe.width > 0 ? safe.width : bounds.width
    let nextPlaceholder = CGRect(x: safeOriginX + inset, y: bounds.midY - 60, width: max(0, safeWidth - inset * 2), height: 120)
    if placeholder.frame != nextPlaceholder { placeholder.frame = nextPlaceholder }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil { stopDragScroll() }
  }

  func setPlaceholder(_ value: String) {
    placeholderText = value
    updatePlaceholder()
  }

  func setSections(_ sections: [LodyListSection]) {
    // A drag holds the rows it was lifted from; the newest projection lands when it ends.
    if dragging != nil {
      deferredSections = sections
      return
    }
    deferredSections = nil
    apply(sections)
  }

  private func headerModel(for id: String) -> ChatSectionHeaderModel? {
    guard let label = projection.labels[id] else { return nil }
    return ChatSectionHeaderModel(
      id: id,
      title: label.title,
      repository: label.repository,
      count: label.count,
      menu: label.menu,
      foldsEnabled: folds.groupsEnabled,
      collapsed: folds.isGroupCollapsed(id)
    )
  }

  private func configureHeaderView(_ view: ChatSectionHeaderCell, id: String, animated: Bool = false) {
    guard let model = headerModel(for: id) else { return }
    view.configure(
      model,
      animated: animated,
      onToggle: { [weak self] in self?.toggleGroup(id) },
      onAction: { [weak self] action in self?.forwarded?("sectionAction", ["id": id, "actionId": action]) }
    )
    view.layer.zPosition = 2
  }

  private func updateVisibleHeaders(_ ids: Set<String>) {
    for case let view as ChatSectionHeaderCell in collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader)
    where ids.contains(view.sectionId) {
      configureHeaderView(view, id: view.sectionId)
    }
  }

  private func projectRows(
    of section: LodyListSection,
    into map: inout [Item: Entry],
    sectionByItem: inout [Item: String]
  ) -> [Item] {
    let children = section.rows.contains { !$0.parent }
    var previous: String?
    // A lone child takes the folded line's height anyway, so it always shows and joins its opener.
    var lone = Set<String>()
    var items: [Item] = []
    items.reserveCapacity(section.rows.count)
    for row in section.rows {
      let kind: EntryKind
      if row.parent {
        kind = .header(expanded: section.headerExpanded, canToggle: section.headerExpanded != nil && children)
      } else if section.headerExpanded == false {
        continue
      } else if row.image == "folder" {
        kind = .link
      } else if row.id.hasPrefix("project:") || row.id.hasPrefix("view:") {
        kind = .more
      } else if !row.parentId.isEmpty, row.parentId == liftedFamily
        || (folds.isOpenerFolded(row.parentId) && !lone.contains(row.parentId)) {
        continue
      } else if row.treeParent, row.childCount == 1 {
        lone.insert(row.id)
        kind = .session(.standalone)
      } else if row.treeParent {
        // The parent keeps its own state; hidden children have a separate summary.
        kind = .session(.opener(expanded: !folds.isOpenerFolded(row.id)))
      } else if !row.parentId.isEmpty {
        kind = .session(.child(isFirst: row.parentId == previous && !lone.contains(row.parentId)))
      } else {
        kind = .session(.standalone)
      }
      let item: Item
      if kind.isSession {
        let candidate = Item.session(row.id)
        item = map[candidate] == nil ? candidate : .scoped(section: section.id, row: row.id)
      } else {
        item = .scoped(section: section.id, row: row.id)
      }
      guard map[item] == nil else { continue }
      map[item] = Entry(kind: kind, row: row)
      sectionByItem[item] = section.id
      previous = row.id
      items.append(item)
    }
    return items
  }

  private func applySnapshot(
    _ snapshot: NSDiffableDataSourceSnapshot<String, Item>,
    animated: Bool,
    updateChrome: Bool = true
  ) {
    chrome.dirty = true
    if projectIndexEnabled { projectIndex.cancel() }
    applyingSections = true
    sectionGeneration += 1
    let generation = sectionGeneration
    dataSource.apply(snapshot, animatingDifferences: animated) { [weak self] in
      guard let self, self.sectionGeneration == generation else { return }
      self.applyingSections = false
      if self.selectingArchive { self.refreshSelection() }
      self.chrome.dirty = true
      self.updateTopFade()
      self.rebuildProjectIndex()
    }
    if updateChrome && chrome.dirty { updateTopFade() }
  }

  private func apply(_ sections: [LodyListSection]) {
    let indexChanged = projectIndexEnabled && !lastSections.elementsEqual(sections) {
      $0.indexTint == $1.indexTint
    }
    lastSections = sections
    hasRows = sections.contains(where: \.hasContent)
    var nextEntries: [Item: Entry] = [:]
    var nextSectionByItem: [Item: String] = [:]
    var nextLabels: [String: Header] = [:]
    let displayed = sections.filter { $0.hasContent || ($0.keepsEmpty && !$0.header.isEmpty) }
    var nextSectionIds: [String] = []
    nextSectionIds.reserveCapacity(displayed.count)
    var nextSectionItems: [(id: String, items: [Item])] = []
    nextSectionItems.reserveCapacity(displayed.count)
    var nextItemIds: [Item] = []
    for section in displayed {
      nextSectionIds.append(section.id)
      let label = Header(section)
      nextLabels[section.id] = label
      if !label.title.isEmpty && folds.isGroupCollapsed(section.id) {
        nextSectionItems.append((section.id, []))
        continue
      }
      let sectionItems = projectRows(of: section, into: &nextEntries, sectionByItem: &nextSectionByItem)
      nextItemIds.append(contentsOf: sectionItems)
      nextSectionItems.append((section.id, sectionItems))
    }
    let previous = projection
    let nextMoveDirections = status?.moveDirections() ?? [:]
    var changed: [Item] = []
    var actionsChanged: [Item] = []
    for (key, new) in nextEntries {
      guard let old = previous.entries[key] else { continue }
      if old.row.actions != new.row.actions || old.row.leadingActions != new.row.leadingActions {
        actionsChanged.append(key)
      } else if !Self.same(old.row, new.row, old.kind.expanded, new.kind.expanded)
        || old.kind != new.kind
        || previous.moveDirections[key.row] != nextMoveDirections[key.row]
      {
        changed.append(key)
      }
    }
    var headersChanged = Set<String>()
    for (sectionId, label) in nextLabels where label != previous.labels[sectionId] {
      headersChanged.insert(sectionId)
    }
    // Session items are section-independent so cross-section moves animate; compare section membership too.
    let structureUnchanged = nextSectionIds == previous.sectionIds
      && nextItemIds == previous.itemIds
      && nextSectionByItem == previous.sectionByItem
      && actionsChanged.isEmpty
    let unchanged = structureUnchanged
      && changed.isEmpty
      && headersChanged.isEmpty
      && previous.moveDirections == nextMoveDirections
    let oldSection0Title = previous.sectionIds.first.flatMap { previous.labels[$0]?.title } ?? ""
    let newSection0Title = nextSectionIds.first.flatMap { nextLabels[$0]?.title } ?? ""
    let section0VisibilityChanged = oldSection0Title.isEmpty != newSection0Title.isEmpty
    projection = ListProjection(
      entries: nextEntries,
      sectionByItem: nextSectionByItem,
      moveDirections: nextMoveDirections,
      labels: nextLabels,
      sectionIds: nextSectionIds,
      sectionIdSet: Set(nextSectionIds),
      sectionIndexById: Dictionary(nextSectionIds.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first }),
      itemIds: nextItemIds
    )
    if !structureUnchanged {
      var nextVersions: [Item: Int] = [:]
      nextVersions.reserveCapacity(nextItemIds.count)
      for item in nextItemIds {
        nextVersions[item] = itemVersions[item] ?? {
          itemVersionCounter += 1
          return itemVersionCounter
        }()
      }
      itemVersions = nextVersions
    }
    for item in changed {
      itemVersionCounter += 1
      itemVersions[item] = itemVersionCounter
    }
    for item in actionsChanged {
      itemVersionCounter += 1
      itemVersions[item] = itemVersionCounter
    }
    chrome.dirty = true
    if unchanged {
      if projectIndexEnabled && (indexChanged || projectIndex.items.isEmpty) { rebuildProjectIndex() }
      updatePlaceholder()
      return
    }
    // Fast path for live catalog updates that only mutate row content or header metadata
    // without altering list structure or row heights: reconfigure visible views in O(visible)
    // without building a diffable snapshot.
    if !applyingSections && structureUnchanged {
      let heightsUnchanged = changed.isEmpty || changed.allSatisfy { key in
        guard let old = previous.entries[key], let new = nextEntries[key] else { return false }
        return Self.sameLayoutGeometry(old, new, details: details)
      }
      if heightsUnchanged {
        if !changed.isEmpty {
          let changedSet = Set(changed)
          for cell in collection.visibleCells {
            guard let listCell = cell as? UICollectionViewListCell,
                  let path = collection.indexPath(for: cell),
                  let item = dataSource.itemIdentifier(for: path),
                  changedSet.contains(item) else { continue }
            configure(listCell, item)
          }
        }
        if !headersChanged.isEmpty {
          updateVisibleHeaders(headersChanged)
        }
        if projectIndexEnabled && (indexChanged || projectIndex.items.isEmpty) { rebuildProjectIndex() }
        updateTopFade()
        updatePlaceholder()
        return
      }
    }
    var snapshot = NSDiffableDataSourceSnapshot<String, Item>()
    snapshot.appendSections(nextSectionIds)
    for (sectionId, sectionItems) in nextSectionItems where !sectionItems.isEmpty {
      snapshot.appendItems(sectionItems, toSection: sectionId)
    }
    var sameSectionReloads: [Item] = []
    var movedSectionReconfigures: [Item] = []
    for item in actionsChanged {
      if let oldSection = previous.sectionByItem[item], oldSection == nextSectionByItem[item] {
        sameSectionReloads.append(item)
      } else {
        movedSectionReconfigures.append(item)
      }
    }
    if !sameSectionReloads.isEmpty { snapshot.reloadItems(sameSectionReloads) }
    let reloadSet = Set(sameSectionReloads)
    var reconfigured = changed.filter { !reloadSet.contains($0) }
    if !movedSectionReconfigures.isEmpty {
      var seen = Set(reconfigured)
      for item in movedSectionReconfigures where seen.insert(item).inserted {
        reconfigured.append(item)
      }
    }
    if !reconfigured.isEmpty { snapshot.reconfigureItems(reconfigured) }
    let shouldAnimate = !structureUnchanged && !foldingFamily && window != nil && !UIAccessibility.isReduceMotionEnabled
    applySnapshot(snapshot, animated: shouldAnimate, updateChrome: false)
    if !headersChanged.isEmpty {
      let liveHeaders = headersChanged.intersection(nextSectionIds)
      if !liveHeaders.isEmpty {
        updateVisibleHeaders(liveHeaders)
      }
    }
    if section0VisibilityChanged {
      collection.collectionViewLayout.invalidateLayout()
    }
    updateTopFade(animateInsets: shouldAnimate)
    updatePlaceholder()
  }

  private func rebuildProjectIndex() {
    guard !applyingSections else { return }
    guard projectIndexEnabled else {
      projectIndex.update([])
      collection.showsVerticalScrollIndicator = true
      return
    }
    let sections = Dictionary(lastSections.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    let items = dataSource.snapshot().sectionIdentifiers.compactMap { id -> InboxProjectIndex.Item? in
      guard let section = sections[id] else { return nil }
      let symbol = ["pinned": "pin.fill", "group:chat": "bubble.left"][id] ?? ""
      let image = section.project.flatMap { RepositoryImages.url($0.repository) }?.absoluteString ?? ""
      return .init(id: id, title: section.header, symbol: symbol, tint: section.indexTint, image: image)
    }
    projectIndex.update(items)
    collection.showsVerticalScrollIndicator = items.count < 2
    refreshProjectIndex()
  }

  private func firstVisibleIndexPath(below y: CGFloat) -> IndexPath? {
    var topPath: IndexPath?
    for cell in collection.visibleCells {
      guard cell.frame.maxY > y, let path = collection.indexPath(for: cell) else { continue }
      if topPath == nil || path < topPath! { topPath = path }
    }
    return topPath
  }

  private func refreshProjectIndex() {
    guard projectIndexEnabled, !applyingSections else { return }
    let top = collection.contentOffset.y + collection.adjustedContentInset.top
    let id = firstVisibleIndexPath(below: top).flatMap { dataSource.sectionIdentifier(for: $0.section) }
    projectIndex.refresh(current: id)
  }

  func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
    guard !applyingSections else { return }
    refreshProjectIndex()
    projectIndex.setScrolling(true)
  }

  func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
    if !decelerate { projectIndex.setScrolling(false) }
  }

  func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
    projectIndex.setScrolling(false)
  }

  private func jumpToSection(_ id: String) {
    guard projectIndexEnabled, !applyingSections else { return }
    let snapshot = dataSource.snapshot()
    guard let sectionIndex = snapshot.indexOfSection(id) else { return }
    let lower = -collection.adjustedContentInset.top
    if usesPinnedTopSlot && sectionIndex == 0 {
      collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: lower), animated: false)
      collection.layoutIfNeeded()
      return
    }
    // Item geometry is unpinned and belongs to the committed snapshot. Never query
    // supplementary attributes with a path retained across a diffable update.
    let header = collection.collectionViewLayout.layoutAttributesForSupplementaryView(
      ofKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: sectionIndex)
    )
    let top: CGFloat
    if let item = snapshot.itemIdentifiers(inSection: id).first, let path = dataSource.indexPath(for: item),
       let attributes = collection.layoutAttributesForItem(at: path) {
      top = usesPinnedTopSlot ? attributes.frame.minY : attributes.frame.minY - (header?.frame.height ?? 0)
    } else if let header, snapshot.numberOfItems(inSection: id) == 0 {
      // A collapsed group has only its label; align it into the pinned slot when active.
      top = usesPinnedTopSlot ? header.frame.maxY : header.frame.minY
    } else {
      return
    }
    let upper = max(lower, collection.contentSize.height - collection.bounds.height + collection.adjustedContentInset.bottom)
    let y = min(upper, max(lower, top - collection.adjustedContentInset.top))
    collection.setContentOffset(CGPoint(x: collection.contentOffset.x, y: y), animated: false)
    collection.layoutIfNeeded()
  }

  func toggleOpener(_ id: String) {
    let start = window != nil && dragging == nil && !UIAccessibility.isReduceMotionEnabled
      ? family(of: id).flatMap { foldMotion.begin($0, visible: visibleRows()) } : nil
    folds.toggleOpener(id)
    foldingFamily = true
    UIView.performWithoutAnimation {
      setSections(lastSections)
      collection.layoutIfNeeded()
    }
    foldingFamily = false
    if let start, let family = family(of: id) { foldMotion.finish(start, family, visible: visibleRows) }
  }

  private func family(of opener: String) -> ChatListFoldMotion.Family? {
    let shown = dataSource.snapshot()
    let children = Set(lastSections.flatMap(\.rows).filter { $0.parentId == opener }.map(\.id))
    for (section, id) in shown.sectionIdentifiers.enumerated() {
      let items = shown.itemIdentifiers(inSection: id)
      guard let index = items.firstIndex(where: { $0.row == opener }) else { continue }
      let count = items.dropFirst(index + 1).prefix { children.contains($0.row) }.count
      return .init(opener: IndexPath(item: index, section: section),
        lastChild: count == 0 ? nil : IndexPath(item: index + count, section: section))
    }
    return nil
  }

  private func visibleRows() -> [AnyHashable: UIView] {
    var rows: [AnyHashable: UIView] = [:]
    for cell in collection.visibleCells {
      if let path = collection.indexPath(for: cell), let item = dataSource.itemIdentifier(for: path) { rows[item] = cell }
    }
    for case let header as ChatSectionHeaderCell in collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader) {
      rows[header.sectionId] = header
    }
    return rows
  }

  /// The label's chevron turns while the group's rows animate out of or into the list.
  func toggleGroup(_ id: String) {
    folds.toggleGroup(id)
    for case let header as ChatSectionHeaderCell in collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader)
    where header.sectionId == id {
      configureHeaderView(header, id: id, animated: true)
    }
    if projection.labels[id]?.isProject == true, let onProjectFoldChanged {
      // Only Home omits folded project rows. Expand against the latest catalog.
      onProjectFoldChanged()
      return
    }
    // Targeted single-section fold/unfold using a flat `NSDiffableDataSourceSnapshot`
    // (avoiding `NSDiffableDataSourceSectionSnapshot`'s outline tree overhead and avoiding
    // full-list re-projection of unchanged sections).
    if dragging == nil,
       projection.sectionIdSet.contains(id),
       let section = lastSections.first(where: { $0.id == id }) {
      let collapsed = folds.isGroupCollapsed(id)
      var snapshot = dataSource.snapshot()
      if collapsed {
        let removed = projection.collapseSection(id)
        if !removed.isEmpty { snapshot.deleteItems(removed) }
      } else {
        var addedEntries: [Item: Entry] = [:]
        var tempSections: [Item: String] = [:]
        let inserted = projectRows(of: section, into: &addedEntries, sectionByItem: &tempSections)
        projection.expandSection(id, items: inserted, entries: addedEntries)
        if !inserted.isEmpty { snapshot.appendItems(inserted, toSection: id) }
      }
      applySnapshot(snapshot, animated: window != nil && !UIAccessibility.isReduceMotionEnabled)
      return
    }
    setSections(lastSections)
  }

  func scrollViewDidChangeAdjustedContentInset(_ scrollView: UIScrollView) {
    chrome.dirty = true
    updateTopFade()
  }

  private func measurePinnedSlotHeight() -> CGFloat {
    guard usesPinnedTopSlot else { return 0 }
    if chrome.pinnedSlotHeight > 0 { return chrome.pinnedSlotHeight }
    chrome.pinnedSlotHeight = ChatSectionTitleView.preferredHeight(for: traitCollection, hasText: true)
    return chrome.pinnedSlotHeight
  }

  private func updateTopFadeFrame(insets: UIEdgeInsets, top: CGFloat, animate: Bool = false) {
    let tail = min(max(0, top), Self.topFadeTail)
    let topBottom = insets.top + tail
    let topHeight = max(100, topBottom)
    let nextFadeFrame = CGRect(x: 0, y: topBottom - topHeight, width: bounds.width, height: topHeight)
    if animate || nextFadeFrame != chrome.lastTopFadeFrame {
      chrome.lastTopFadeFrame = nextFadeFrame
      let applyFrame = { self.topFade.frame = nextFadeFrame }
      if animate {
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: applyFrame)
      } else {
        applyFrame()
      }
    }
  }

  private func updateTopFade(animateInsets: Bool = false) {
    guard !isUpdatingTopFade else { return }
    isUpdatingTopFade = true
    defer { isUpdatingTopFade = false }

    let shouldAnimate = animateInsets && window != nil && !UIAccessibility.isReduceMotionEnabled
    let input = ChromeLayoutCache.InputKey(
      offsetY: collection.contentOffset.y,
      adjustedTop: collection.adjustedContentInset.top,
      topAccessoryHeight: topAccessoryHeight,
      bounds: bounds
    )
    if !shouldAnimate && !chrome.dirty && chrome.lastInput == input {
      return
    }
    chrome.dirty = false
    chrome.lastInput = input

    let slotHeight = measurePinnedSlotHeight()
    let desiredTopInset = topAccessoryHeight + slotHeight
    let insetChanged = abs(collection.contentInset.top - desiredTopInset) > 0.5
    if insetChanged {
      let wasAtTop = collection.contentOffset.y <= -collection.adjustedContentInset.top + 0.5
      let applyInset = {
        self.collection.contentInset.top = desiredTopInset
        self.collection.verticalScrollIndicatorInsets.top = desiredTopInset
        if wasAtTop {
          self.collection.contentOffset.y = -self.collection.adjustedContentInset.top
        }
      }
      if shouldAnimate {
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: applyInset)
      } else {
        applyInset()
      }
    }
    let insets = collection.adjustedContentInset
    let navBottom = max(0, insets.top - collection.contentInset.top)
    let pinnedTop = navBottom + topAccessoryHeight
    let top = collection.contentOffset.y + insets.top
    let visibleSupplementary = collection.visibleSupplementaryViews(ofKind: UICollectionView.elementKindSectionHeader)

    guard slotHeight > 0 else {
      for case let header as ChatSectionHeaderCell in visibleSupplementary {
        if header.alpha != 1 { header.alpha = 1 }
        if header.accessibilityElementsHidden { header.accessibilityElementsHidden = false }
      }
      if !pinnedHeader.isHidden { pinnedHeader.isHidden = true }
      pinnedHeader.setContentVisible(false)
      updateTopFadeFrame(insets: insets, top: top, animate: shouldAnimate && insetChanged)
      return
    }

    let sectionIds = projection.sectionIds
    let liveSections = projection.sectionIdSet
    let sectionIndexById = projection.sectionIndexById
    // Slot in collection content coordinates: [slotTop, slotBottom] = [top - slotHeight, top].
    let slotTop = top - slotHeight
    let slotBottom = top

    // Single-pass scan over visible supplementary headers (no array sorting or snapshot copying).
    var passedHeader: ChatSectionHeaderCell?
    var passedMinY: CGFloat = -.infinity
    var incomingAfterPassed: ChatSectionHeaderCell?
    var incomingAfterPassedMinY: CGFloat = .infinity
    var firstBelowSlotBottom: ChatSectionHeaderCell?
    var firstBelowSlotBottomMinY: CGFloat = .infinity
    var firstAnyHeader: ChatSectionHeaderCell?
    var firstAnyMinY: CGFloat = .infinity

    for case let header as ChatSectionHeaderCell in visibleSupplementary {
      guard liveSections.contains(header.sectionId) else { continue }
      let minY = header.frame.minY
      if minY < firstAnyMinY {
        firstAnyMinY = minY
        firstAnyHeader = header
      }
      if minY <= slotTop + 0.5 {
        if minY >= passedMinY {
          passedMinY = minY
          passedHeader = header
        }
      } else if minY < slotBottom {
        if minY < incomingAfterPassedMinY {
          incomingAfterPassedMinY = minY
          incomingAfterPassed = header
        }
      }
      if minY < slotBottom && minY < firstBelowSlotBottomMinY {
        firstBelowSlotBottomMinY = minY
        firstBelowSlotBottom = header
      }
    }

    var activeId = sectionIds.first ?? ""
    var pushOffset: CGFloat = 0
    var hiddenHeaderCell: ChatSectionHeaderCell?
    if let passedHeader {
      activeId = passedHeader.sectionId
      hiddenHeaderCell = passedHeader
      if let incomingAfterPassed {
        pushOffset = slotBottom - incomingAfterPassed.frame.minY
      }
    } else if let incoming = firstBelowSlotBottom {
      if let incomingIndex = sectionIndexById[incoming.sectionId], incomingIndex > 0 {
        activeId = sectionIds[incomingIndex - 1]
      }
      pushOffset = slotBottom - incoming.frame.minY
    } else if let nextHeader = firstAnyHeader {
      if let nextIndex = sectionIndexById[nextHeader.sectionId], nextIndex > 0 {
        activeId = sectionIds[nextIndex - 1]
      }
    } else if let topCellPath = firstVisibleIndexPath(below: slotBottom), topCellPath.section < sectionIds.count {
      activeId = sectionIds[topCellPath.section]
    }

    for case let header as ChatSectionHeaderCell in visibleSupplementary {
      let hide = header === hiddenHeaderCell || header.frame.minY <= slotTop + 0.5
      let targetAlpha: CGFloat = hide ? 0 : 1
      if header.alpha != targetAlpha { header.alpha = targetAlpha }
      if header.accessibilityElementsHidden != hide { header.accessibilityElementsHidden = hide }
    }

    if let model = headerModel(for: activeId), !model.title.isEmpty {
      if chrome.pinnedHeaderModel != model {
        let sameSection = chrome.pinnedHeaderModel?.id == activeId
        chrome.pinnedHeaderModel = model
        pinnedHeader.configure(
          model,
          animated: sameSection,
          onToggle: model.foldsEnabled ? { [weak self] in self?.toggleGroup(activeId) } : nil,
          onAction: { [weak self] action in
            self?.forwarded?("sectionAction", ["id": activeId, "actionId": action])
          }
        )
      }
      let bounceOffset = max(0, -top)
      let wasHidden = pinnedHeader.isHidden
      if wasHidden { pinnedHeader.isHidden = false }
      pinnedHeader.setContentVisible(true)
      let nextPinnedFrame = CGRect(
        x: 0,
        y: pinnedTop + bounceOffset - pushOffset,
        width: bounds.width,
        height: slotHeight
      )
      let nextAlpha = max(0, 1 - pushOffset / max(1, slotHeight))
      let animate = shouldAnimate && (insetChanged || wasHidden)
      let frameChanged = nextPinnedFrame != chrome.lastPinnedHeaderFrame
      let alphaChanged = abs(nextAlpha - chrome.lastPinnedHeaderAlpha) > 0.002
      if animate && wasHidden {
        pinnedHeader.frame = nextPinnedFrame
        pinnedHeader.alpha = 0
      }
      chrome.lastPinnedHeaderFrame = nextPinnedFrame
      chrome.lastPinnedHeaderAlpha = nextAlpha
      let applyPinned = {
        if frameChanged || animate { self.pinnedHeader.frame = nextPinnedFrame }
        if alphaChanged || animate { self.pinnedHeader.alpha = nextAlpha }
      }
      if animate {
        UIView.animate(withDuration: 0.25, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction], animations: applyPinned)
      } else {
        applyPinned()
      }
      updateTopFadeFrame(insets: insets, top: top, animate: animate)
      return
    } else {
      if !pinnedHeader.isHidden { pinnedHeader.isHidden = true }
      pinnedHeader.setContentVisible(false)
    }

    updateTopFadeFrame(insets: insets, top: top, animate: shouldAnimate && insetChanged)
  }

  private static func sameLayoutGeometry(_ a: Entry, _ b: Entry, details: ChatRowDetails) -> Bool {
    switch (a.kind, b.kind) {
    case (.session, .session):
      return ChatListSessionCell.LayoutSignature(row: a.row, details: details, expanded: a.kind.expanded)
        == ChatListSessionCell.LayoutSignature(row: b.row, details: details, expanded: b.kind.expanded)
    case (.header, .header), (.link, .link), (.more, .more):
      return true
    default:
      return false
    }
  }

  private static func same(_ a: LodyListRow, _ b: LodyListRow, _ ea: Bool?, _ eb: Bool?) -> Bool {
    a.title == b.title && a.subtitle == b.subtitle && a.wrapSubtitle == b.wrapSubtitle && a.unread == b.unread && a.imageTint == b.imageTint
      && a.value == b.value && a.place == b.place && a.placeIsRepo == b.placeIsRepo && a.placeIsChat == b.placeIsChat && a.repository == b.repository && a.branch == b.branch && a.prStatus == b.prStatus && a.prCI == b.prCI
      && a.collapsedImageTint == b.collapsedImageTint && a.collapsedBadge == b.collapsedBadge
      && a.collapsedUnread == b.collapsedUnread && a.collapsedSummary == b.collapsedSummary
      && a.valueSymbol == b.valueSymbol && a.accessibilityValue == b.accessibilityValue && a.menuActions == b.menuActions
      && a.badge == b.badge && a.pinned == b.pinned && a.parentId == b.parentId && a.lastChild == b.lastChild && a.treeParent == b.treeParent && a.childCount == b.childCount && a.highlight == b.highlight && ea == eb
  }

  private func updatePlaceholder() {
    placeholder.text = placeholderText
    placeholder.isHidden = hasRows || placeholderText.isEmpty
  }

  // MARK: Cells

  private var pressedRowColor: UIColor {
    archivedStyle ? LodyUIColor.fillSelected : LodyUIColor.fillPressed
  }

  private func configureSession(_ cell: ChatListSessionCell, _ item: Item) {
    guard let entry = projection.entries[item] else { return }
    cell.boundItemVersion = itemVersions[item] ?? 0
    let current = selectingArchive ? cell.isSelected : (entry.row.id == selectedRowId)
    let expandedState: Bool? = selectingArchive ? nil : entry.kind.expanded
    let toggleAction: (() -> Void)? = expandedState != nil
      ? { [weak self] in self?.toggleOpener(entry.row.id) }
      : nil
    let collapseAction: (() -> Void)? = (entry.kind.firstChild && !selectingArchive)
      ? { [weak self] in self?.toggleOpener(entry.row.parentId) }
      : nil
    let moveUpAction: (() -> Void)? = projection.moveDirections[item.row]?.up == true ? move(item.row, up: true) : nil
    let moveDownAction: (() -> Void)? = projection.moveDirections[item.row]?.down == true ? move(item.row, up: false) : nil
    cell.configure(
      row: entry.row,
      details: details,
      owner: owners[entry.row.id],
      muted: archivedStyle,
      current: current,
      pressedColor: pressedRowColor,
      expanded: expandedState,
      onToggle: toggleAction,
      collapseFamily: collapseAction,
      moveUp: moveUpAction,
      moveDown: moveDownAction
    )
    let needsMultiselect = selectingArchive
    if needsMultiselect != !cell.accessories.isEmpty {
      cell.accessories = needsMultiselect ? [.multiselect()] : []
    }
  }

  private func configureGroupHeader(_ cell: ChatListGroupHeaderCell, _ item: Item) {
    guard let entry = projection.entries[item] else { return }
    cell.boundItemVersion = itemVersions[item] ?? 0
    let expanded: Bool?
    let canToggle: Bool
    if case let .header(exp, toggle) = entry.kind {
      expanded = exp
      canToggle = toggle
    } else {
      expanded = nil
      canToggle = false
    }
    cell.configure(
      row: entry.row,
      expanded: expanded,
      canToggle: canToggle,
      pressedColor: pressedRowColor
    ) { [weak self] action in
      self?.forwarded?("rowAction", ["id": entry.row.id, "actionId": action])
    }
    if !cell.accessories.isEmpty { cell.accessories = [] }
  }

  private func configureMore(_ cell: ChatListMoreCell, _ item: Item) {
    guard let entry = projection.entries[item] else { return }
    cell.boundItemVersion = itemVersions[item] ?? 0
    cell.configure(id: entry.row.id, title: entry.row.title, pressedColor: pressedRowColor)
    if !cell.accessories.isEmpty { cell.accessories = [] }
  }

  func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
    // Reconcile any prefetched offscreen cell whose item changed via the O(visible) fast path
    // or a Dynamic Type refresh while it was outside `visibleCells`.
    guard let base = cell as? ChatListBaseCell,
          let item = dataSource.itemIdentifier(for: indexPath),
          let latestVersion = itemVersions[item],
          base.boundItemVersion != latestVersion else { return }
    configure(base, item)
  }

  private func configure(_ cell: UICollectionViewListCell, _ item: Item) {
    if let sessionCell = cell as? ChatListSessionCell {
      configureSession(sessionCell, item)
    } else if let groupCell = cell as? ChatListGroupHeaderCell {
      configureGroupHeader(groupCell, item)
    } else if let moreCell = cell as? ChatListMoreCell {
      configureMore(moreCell, item)
    }
  }

  private func move(_ id: String, up: Bool) -> () -> Void {
    { [weak self] in
      guard let status = self?.status, let command = status.step(id, up) else { return }
      status.perform(command)
    }
  }

  // MARK: Interaction

  var archiveScope: String? {
    didSet { if oldValue != archiveScope { endSelection() } }
  }
  var selectionChanged: ((Int?, Bool) -> Void)?
  private(set) var selectingArchive = false
  private var archiveItems: [Item] {
    dataSource.snapshot().itemIdentifiers.filter { projection.entries[$0]?.kind.isSession == true }
  }
  var selectedArchives: Set<String> {
    Set((collection.indexPathsForSelectedItems ?? []).compactMap { dataSource.itemIdentifier(for: $0)?.row })
  }

  func beginSelection(_ id: String? = nil) {
    guard archiveScope != nil, !selectingArchive, !archiveItems.isEmpty else { return }
    collection.clearSelection(animated: false)
    selectingArchive = true
    collection.isEditing = true
    if let id, let item = archiveItems.first(where: { $0.row == id }), let path = dataSource.indexPath(for: item) {
      collection.selectItem(at: path, animated: false, scrollPosition: [])
    }
    refreshSelection()
  }

  func endSelection() {
    guard selectingArchive else { return }
    selectingArchive = false
    collection.clearSelection(animated: false)
    collection.isEditing = false
    collection.allowsMultipleSelection = false
    refreshSelection()
  }

  func toggleAll() {
    guard selectingArchive else { return }
    let items = archiveItems
    if selectedArchives.count == items.count {
      collection.clearSelection(animated: false)
    } else {
      for item in items {
        if let path = dataSource.indexPath(for: item) {
          collection.selectItem(at: path, animated: false, scrollPosition: [])
        }
      }
    }
    refreshSelection()
  }

  private func refreshSelection() {
    let count = selectedArchives.count
    selectionChanged?(selectingArchive ? count : nil, count == archiveItems.count)
    for path in collection.indexPathsForVisibleItems {
      if let cell = collection.cellForItem(at: path) as? UICollectionViewListCell,
        let item = dataSource.itemIdentifier(for: path) { configure(cell, item) }
    }
  }

  func collectionView(_ collectionView: UICollectionView, shouldBeginMultipleSelectionInteractionAt indexPath: IndexPath) -> Bool {
    archiveScope != nil
  }

  func collectionView(_ collectionView: UICollectionView, didBeginMultipleSelectionInteractionAt indexPath: IndexPath) {
    selectingArchive = true
    collectionView.isEditing = true
    refreshSelection()
  }

  func collectionView(_ collectionView: UICollectionView, didDeselectItemAt indexPath: IndexPath) {
    if selectingArchive { refreshSelection() }
  }


  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    if selectingArchive { refreshSelection(); return }
    guard let item = dataSource.itemIdentifier(for: indexPath), let entry = projection.entries[item] else {
      collectionView.deselectItem(at: indexPath, animated: true)
      return
    }
    if !entry.kind.isSession { collectionView.deselectItem(at: indexPath, animated: true) }
    if case let .header(expanded?, true) = entry.kind {
      forwarded?("rowPress", ["id": entry.row.id, "expanded": !expanded])
    } else {
      forwarded?("rowPress", ["id": entry.row.id])
    }
  }

  private func openRowById(_ id: String) {
    if let item = projection.itemIds.first(where: { $0.row == id }) {
      openSelecting(item, id: id)
    } else {
      forwarded?("rowPress", ["id": id])
    }
  }

  private func openSelecting(_ item: Item, id: String) {
    if selectingArchive, let path = dataSource.indexPath(for: item) {
      if selectedArchives.contains(id) { collection.deselectItem(at: path, animated: false) }
      else { collection.selectItem(at: path, animated: false, scrollPosition: []) }
      refreshSelection()
      return
    }
    if let path = dataSource.indexPath(for: item) { collection.selectItem(at: path, animated: false, scrollPosition: []) }
    forwarded?("rowPress", ["id": id])
  }

  private func sectionOf(_ item: Item) -> String? {
    dataSource.indexPath(for: item).flatMap { dataSource.sectionIdentifier(for: $0.section) }
  }

  private func swipe(_ path: IndexPath, leading: Bool) -> UISwipeActionsConfiguration? {
    guard !selectingArchive else { return nil }
    guard let item = dataSource.itemIdentifier(for: path), let entry = projection.entries[item], entry.kind.isSession else { return nil }
    let actions = (leading ? entry.row.leadingActions : entry.row.actions).map { action in
      let contextual = UIContextualAction(style: action.destructive ? .destructive : .normal, title: action.title) { [weak self] _, _, done in
        guard let self else {
          done(false)
          return
        }
        let oldSection = self.sectionOf(item)
        self.forwarded?("rowAction", ["id": entry.row.id, "actionId": action.id])
        let movedOrRemoved = self.projection.entries[item] == nil || self.sectionOf(item) != oldSection
        // Passing false keeps a presented sheet/alert from leaving the swipe stuck and stops
        // UIKit's destructive delete animation from racing with diffable removal.
        done(movedOrRemoved && !action.destructive)
      }
      contextual.image = UIImage(systemName: action.symbol)
      if !action.destructive { contextual.backgroundColor = Self.swipeTint(action.tint) }
      return contextual
    }
    guard !actions.isEmpty else { return nil }
    let config = UISwipeActionsConfiguration(actions: actions)
    config.performsFirstActionWithFullSwipe = false
    return config
  }

  private static func swipeTint(_ tint: String) -> UIColor {
    tint == "yellow" ? .systemYellow : LodyUIColor.accentSolid
  }

  func collectionView(
    _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
  ) -> UIContextMenuConfiguration? {
    guard !selectingArchive, dragging == nil, !referenceDragging, let path = indexPaths.first, let item = dataSource.itemIdentifier(for: path),
      let entry = projection.entries[item], let menu = rowMenu(item)
    else { return nil }
    let row = entry.row
    let identifier: NSString? = entry.kind.isSession ? row.id as NSString : nil
    let previewProvider: UIContextMenuContentPreviewProvider?
    if entry.kind.isSession, row.preview == "session", let buildPreview = previewControllerProvider {
      let width = bounds.width > 0 ? bounds.width - LodyLayout.listEdgeX * 2 : 340
      previewProvider = { buildPreview(row, width) }
    } else {
      previewProvider = nil
    }
    return UIContextMenuConfiguration(identifier: identifier, previewProvider: previewProvider) { _ in menu }
  }

  func collectionView(
    _ collectionView: UICollectionView,
    willPerformPreviewActionForMenuWith configuration: UIContextMenuConfiguration,
    animator: UIContextMenuInteractionCommitAnimating
  ) {
    guard let sessionId = configuration.identifier as? String else { return }
    animator.preferredCommitStyle = .pop
    animator.addCompletion { [weak self] in
      self?.forwarded?("rowPress", ["id": sessionId])
    }
  }

  private func rowMenu(_ item: Item) -> UIMenu? {
    guard let entry = projection.entries[item] else { return nil }
    let row = entry.row
    let leading = entry.kind.isSession ? status?.menu(row.id) ?? [] : []
    guard !row.menuActions.isEmpty || !leading.isEmpty else { return nil }
    func makeAction(_ action: LodyListAction) -> UIAction {
      UIAction(
        title: action.title, image: UIImage(systemName: action.symbol),
        attributes: action.destructive ? .destructive : []
      ) { [weak self] _ in self?.forwarded?("rowAction", ["id": row.id, "actionId": action.id]) }
    }
    let primary = row.menuActions.filter { !$0.destructive && $0.id != "archive" }.map(makeAction)
    let lifecycle = row.menuActions.filter { $0.destructive || $0.id == "archive" }.map(makeAction)
    var children: [UIMenuElement] = leading
    if archiveScope != nil {
      children.append(UIAction(title: String(localized: "home.batch.select", bundle: .lody), image: UIImage(systemName: "checkmark.circle")) { [weak self] _ in
        self?.beginSelection(row.id)
      })
    }
    if !primary.isEmpty {
      children.append(UIMenu(options: .displayInline, children: primary))
    }
    if !lifecycle.isEmpty {
      children.append(UIMenu(options: .displayInline, children: lifecycle))
    }
    return UIMenu(children: children)
  }

}

// MARK: - Drag and drop

/// What Home's Status view adds to the list: the status part of a row's context menu, which drops
/// are allowed, accessibility moves, and running the resulting command (which holds the dropped
/// order until the catalog reads it back).
struct ChatListStatusHooks {
  /// Leading context menu elements for a row: compact quick actions + organize actions.
  var menu: @MainActor (_ rowId: String) -> [UIMenuElement]
  /// Whether a row (top-level or nested) may be lifted at all.
  var canDrag: @MainActor (_ rowId: String) -> Bool
  /// The command for dropping row `rowId` into list section `sectionId` in front of `beforeId`; nil forbids the drop.
  var drop: @MainActor (_ rowId: String, _ sectionId: String, _ beforeId: String?) -> StatusViewCommand?
  var moveDirections: @MainActor () -> [String: StatusViewMoveDirections]
  /// Accessibility Move up / Move down; nil at an edge.
  var step: @MainActor (_ rowId: String, _ up: Bool) -> StatusViewCommand?
  var perform: @MainActor (StatusViewCommand) -> Void
}

private extension ChatListView {
  struct DropResult {
    let command: StatusViewCommand
    let indicator: DropIndicator
  }

  enum DropIndicator {
    case line(yInSelf: CGFloat)
    case header(frameInSelf: CGRect)
  }

  private func draggable(_ item: Item) -> Bool {
    // Any conversation row moves on its own, nested ones included (desktop); an expanded opener
    // carries its opened children out of the list while it is lifted.
    guard let entry = projection.entries[item], entry.kind.isSession else { return false }
    return status?.canDrag(item.row) == true
  }

  /// The drop location in this view's coordinates.
  func selfPoint(_ session: UIDropSession) -> CGPoint {
    convert(session.location(in: collection), from: collection)
  }

  @discardableResult
  func updateDropFeedbackAndIndicator(atSelfPoint pointInSelf: CGPoint) -> DropResult? {
    let result = dropTarget(atSelfPoint: pointInSelf)
    updateDropFeedback(result?.command)
    guard let indicator = result?.indicator else {
      hideDropIndicators()
      return result
    }
    switch indicator {
    case .line(let yInSelf):
      dropHeaderHighlight.isHidden = true
      let leading = LodyLayout.listEdgeX
      let lineHeight: CGFloat = 2.5
      let dotSize: CGFloat = 8
      dropIndicatorDot.frame = CGRect(x: leading - dotSize / 2, y: yInSelf - dotSize / 2, width: dotSize, height: dotSize)
      dropIndicatorLine.frame = CGRect(
        x: leading,
        y: yInSelf - lineHeight / 2,
        width: max(0, bounds.width - leading * 2),
        height: lineHeight
      )
      dropIndicatorLine.isHidden = false
      dropIndicatorDot.isHidden = false
      bringSubviewToFront(dropIndicatorLine)
      bringSubviewToFront(dropIndicatorDot)
    case .header(let frameInSelf):
      dropIndicatorLine.isHidden = true
      dropIndicatorDot.isHidden = true
      dropHeaderHighlight.frame = frameInSelf.insetBy(dx: LodySpacing.sm, dy: 0)
      dropHeaderHighlight.isHidden = false
      insertSubview(dropHeaderHighlight, aboveSubview: collection)
    }
    return result
  }

  func hideDropIndicators() {
    dropIndicatorLine.isHidden = true
    dropIndicatorDot.isHidden = true
    dropHeaderHighlight.isHidden = true
  }

  func headerFrameInSelf(of sectionId: String) -> CGRect? {
    if !pinnedHeader.isHidden, chrome.pinnedHeaderModel?.id == sectionId {
      return pinnedHeader.frame
    }
    guard let section = dataSource.snapshot().indexOfSection(sectionId),
      let view = collection.supplementaryView(forElementKind: UICollectionView.elementKindSectionHeader, at: IndexPath(item: 0, section: section))
    else { return nil }
    return convert(view.bounds, from: view)
  }

  func updateDropFeedback(_ command: StatusViewCommand?) {
    guard command != lastDropTarget else { return }
    lastDropTarget = command
    guard command != nil else { return }
    dropFeedback.selectionChanged()
    dropFeedback.prepare()
  }

  func updateDragScroll(at point: CGPoint) {
    let inset = collection.adjustedContentInset
    let safeArea = collection.safeAreaInsets
    let edge: CGFloat = 64
    let fromTop = point.y - (collection.bounds.minY + max(inset.top, safeArea.top))
    let fromBottom = collection.bounds.maxY - max(inset.bottom, safeArea.bottom) - point.y
    let top = min(edge, max(0, fromTop))
    let bottom = min(edge, max(0, fromBottom))
    dragScrollSpeed = (top - bottom) / edge * 420
    // At the end of the content the edge band is just rows: hovering them must not count as scrolling.
    let minimum = -inset.top
    let maximum = max(minimum, collection.contentSize.height - collection.bounds.height + inset.bottom)
    if (dragScrollSpeed < 0 && collection.contentOffset.y <= minimum) || (dragScrollSpeed > 0 && collection.contentOffset.y >= maximum) {
      dragScrollSpeed = 0
    }
    guard dragScrollSpeed != 0 else {
      stopDragScroll()
      return
    }
    guard dragScroll == nil else { return }
    let link = CADisplayLink(target: self, selector: #selector(advanceDragScroll(_:)))
    link.preferredFrameRateRange = LodyFrameRate.high
    dragScroll = link
    link.add(to: .main, forMode: .common)
  }

  @objc func advanceDragScroll(_ link: CADisplayLink) {
    let inset = collection.adjustedContentInset
    let offset = collection.contentOffset
    let minimum = -inset.top
    let maximum = max(minimum, collection.contentSize.height - collection.bounds.height + inset.bottom)
    let y = min(maximum, max(minimum, offset.y + dragScrollSpeed * (link.targetTimestamp - link.timestamp)))
    guard y != offset.y else { return stopDragScroll() }
    collection.contentOffset.y = y
    if let session = scrollingDrop, dragging != nil {
      updateDropFeedbackAndIndicator(atSelfPoint: selfPoint(session))
    }
  }

  func stopDragScroll() {
    dragScroll?.invalidate()
    dragScroll = nil
  }

  /// The command a drop at `pointInSelf` would run and its visual landing indicator.
  func dropTarget(atSelfPoint pointInSelf: CGPoint) -> DropResult? {
    guard let status, let moving = dragging else { return nil }
    let snapshot = dataSource.snapshot()
    // First check the floating pinned section header above the collection (section 0 / sticky header).
    if !pinnedHeader.isHidden, pinnedHeader.frame.contains(pointInSelf), let pinnedId = chrome.pinnedHeaderModel?.id {
      let before = firstDropTarget(in: pinnedId, moving: moving.row, snapshot: snapshot)
      guard let command = status.drop(moving.row, pinnedId, before) else { return nil }
      return DropResult(command: command, indicator: .header(frameInSelf: pinnedHeader.frame))
    }

    let point = convert(pointInSelf, to: collection)
    let headerKind = UICollectionView.elementKindSectionHeader
    let headerPath = collection.indexPathsForVisibleSupplementaryElements(ofKind: headerKind).first { path in
      guard let view = collection.supplementaryView(forElementKind: headerKind, at: path), view.alpha > 0.01 else { return false }
      return view.frame.contains(point)
    }
    if let headerPath, headerPath.section < snapshot.numberOfSections,
      let headerView = collection.supplementaryView(forElementKind: headerKind, at: headerPath) {
      let section = snapshot.sectionIdentifiers[headerPath.section]
      let before = firstDropTarget(in: section, moving: moving.row, snapshot: snapshot)
      guard let command = status.drop(moving.row, section, before) else { return nil }
      return DropResult(command: command, indicator: .header(frameInSelf: convert(headerView.bounds, from: headerView)))
    }

    let rowPath = collection.indexPathForItem(at: point)
    guard let destination = rowPath, destination.section < snapshot.numberOfSections else { return nil }
    let section = snapshot.sectionIdentifiers[destination.section]
    if folds.isGroupCollapsed(section) {
      let before = firstDropTarget(in: section, moving: moving.row, snapshot: snapshot)
      guard let command = status.drop(moving.row, section, before) else { return nil }
      let frame = headerFrameInSelf(of: section) ?? CGRect(x: 0, y: pointInSelf.y, width: bounds.width, height: 32)
      return DropResult(command: command, indicator: .header(frameInSelf: frame))
    }

    let items = snapshot.itemIdentifiers(inSection: section)
    var index = destination.item
    var indicatorY = pointInSelf.y
    if let cell = collection.cellForItem(at: destination) {
      let cellFrameInSelf = convert(cell.bounds, from: cell)
      if point.y >= cell.frame.midY {
        index += 1
        indicatorY = cellFrameInSelf.maxY
      } else {
        indicatorY = cellFrameInSelf.minY
      }
      if let source = items.firstIndex(of: moving), source < index { index -= 1 }
    }
    let before = plannedBeforeId(moving: moving.row, items: items, index: index)
    guard let command = status.drop(moving.row, section, before) else { return nil }
    return DropResult(command: command, indicator: .line(yInSelf: indicatorY))
  }

  private func plannedBeforeId(moving id: String, items: [Item], index: Int) -> String? {
    let roots = Set(items.filter {
      guard let entry = projection.entries[$0] else { return false }
      return entry.kind.isSession && entry.row.parentId.isEmpty
    }.map(\.row))
    let family = Set(items.filter { projection.entries[$0]?.row.parentId == id }.map(\.row))
    return StatusViewPlanning.beforeId(moving: id, family: family, items: items.map(\.row), roots: roots, index: index)
  }

  private func firstDropTarget(in section: String, moving id: String, snapshot: NSDiffableDataSourceSnapshot<String, Item>) -> String? {
    if folds.isGroupCollapsed(section) {
      let rows = lastSections.first { $0.id == section }?.rows ?? []
      return rows.first { $0.parentId.isEmpty && !$0.id.hasPrefix("view:") && $0.id != id }?.id
    }
    return plannedBeforeId(moving: id, items: snapshot.itemIdentifiers(inSection: section), index: 0)
  }
}

extension ChatListView: UICollectionViewDragDelegate, UICollectionViewDropDelegate {
  func collectionView(_ collectionView: UICollectionView, itemsForBeginning session: UIDragSession, at indexPath: IndexPath) -> [UIDragItem] {
    guard dragging == nil, !referenceDragging, !selectingArchive, let item = dataSource.itemIdentifier(for: indexPath),
      projection.entries[item]?.kind.isSession == true else { return [] }
    let movable = draggable(item)
    let reference = referenceDrag?(item.row)
    guard movable || reference != nil else { return [] }
    // The reference payload rides every lift: dropped in this list the row moves, dropped on a
    // conversation page it is referenced there. Never text, which the composer would paste.
    let drag = reference?.dragItem() ?? UIDragItem(itemProvider: NSItemProvider())
    if reference == nil { drag.localObject = item.row }
    session.localContext = movable ? item : nil
    return [drag]
  }

  func collectionView(_ collectionView: UICollectionView, dragSessionWillBegin session: UIDragSession) {
    guard let item = session.localContext as? Item else {
      referenceDragging = true
      return
    }
    // The sticky heading is a sibling covering the collection. Let the collection receive
    // drops there while dropTarget uses the heading's frame to resolve the first slot.
    pinnedHeader.isUserInteractionEnabled = false
    lastDropTarget = nil
    dropFeedback.prepare()
    // Opened children travel with their opener: they leave the list for the drag and return with
    // the next projection, instead of staying behind while the opener moves.
    if let row = projection.entries[item]?.row, row.treeParent, row.childCount == 1 || !folds.isOpenerFolded(row.id) {
      liftedFamily = item.row
      apply(lastSections)
    }
    dragging = item
  }

  func collectionView(_ collectionView: UICollectionView, dragSessionIsRestrictedToDraggingApplication session: UIDragSession) -> Bool { true }

  func collectionView(_ collectionView: UICollectionView, dragSessionAllowsMoveOperation session: UIDragSession) -> Bool { true }

  func collectionView(_ collectionView: UICollectionView, dragPreviewParametersForItemAt indexPath: IndexPath) -> UIDragPreviewParameters? {
    guard let cell = collectionView.cellForItem(at: indexPath) else { return nil }
    let parameters = UIDragPreviewParameters()
    parameters.visiblePath = UIBezierPath(roundedRect: cell.bounds, cornerRadius: LodyRadius.md)
    // Lifted off the page like desktop's row ghost; once lifted a reference flies as its drag card.
    parameters.backgroundColor = archivedStyle ? LodyUIColor.bgArchived : LodyUIColor.bgRaised
    return parameters
  }

  func collectionView(_ collectionView: UICollectionView, dragSessionDidEnd session: UIDragSession) {
    referenceDragging = false
    pinnedHeader.isUserInteractionEnabled = true
    stopDragScroll()
    hideDropIndicators()
    dragging = nil
    lastDropTarget = nil
    scrollingDrop = nil
    let restoresFamily = liftedFamily != nil
    liftedFamily = nil
    if let deferredSections {
      setSections(deferredSections)
    } else if restoresFamily {
      apply(lastSections)
    }
  }

  func collectionView(_ collectionView: UICollectionView, canHandle session: UIDropSession) -> Bool {
    // A reference-only lift is tracked too (refused below), so leaving the list is seen.
    session.localDragSession != nil && (dragging != nil || referenceDragging)
  }

  func collectionView(_ collectionView: UICollectionView, dropSessionDidExit session: UIDropSession) {
    stopDragScroll()
    hideDropIndicators()
    lastDropTarget = nil
    let isRTL = effectiveUserInterfaceLayoutDirection == .rightToLeft
    let x = session.location(in: self).x
    let leftPastTrailing = isRTL ? x <= bounds.minX + 1 : x >= bounds.maxX - 1
    if !SessionReferenceDrag.payloads(in: session).isEmpty, leftPastTrailing {
      onReferenceDragLeave?()
    }
  }

  func collectionView(
    _ collectionView: UICollectionView, dropSessionDidUpdate session: UIDropSession, withDestinationIndexPath destinationIndexPath: IndexPath?
  ) -> UICollectionViewDropProposal {
    guard dragging != nil else { return UICollectionViewDropProposal(operation: .forbidden) }
    scrollingDrop = session
    updateDragScroll(at: session.location(in: collectionView))
    let point = selfPoint(session)
    // The list draws its own insertion line; UIKit's gap would shift the rows the target is read from.
    guard updateDropFeedbackAndIndicator(atSelfPoint: point) != nil else {
      return UICollectionViewDropProposal(operation: .forbidden)
    }
    return UICollectionViewDropProposal(operation: .move, intent: .unspecified)
  }

  func collectionView(_ collectionView: UICollectionView, performDropWith coordinator: UICollectionViewDropCoordinator) {
    stopDragScroll()
    hideDropIndicators()
    guard let status, let moving = dragging, let command = dropTarget(atSelfPoint: selfPoint(coordinator.session))?.command,
      case let .move(_, area, _) = command, let drag = coordinator.items.first?.dragItem
    else { return }
    // Apply the held order now, then settle the lifted row into its new cell.
    dragging = nil
    liftedFamily = nil
    status.perform(command)
    let droppedItem = projection.entries[.session(moving.row)] != nil
      ? Item.session(moving.row)
      : Item.scoped(section: area.sectionId, row: moving.row)
    if let path = dataSource.indexPath(for: droppedItem) {
      coordinator.drop(drag, toItemAt: path)
    } else if let label = headerFrameInSelf(of: area.sectionId) {
      // A collapsed group has no cell for the row: settle the lifted copy into its label, never the
      // cancel animation that would read as a refused drop.
      let center = convert(CGPoint(x: label.midX, y: label.midY), to: collectionView)
      coordinator.drop(drag, to: UIDragPreviewTarget(container: collectionView, center: center, transform: CGAffineTransform(scaleX: 0.1, y: 0.1)))
    }
  }
}

// MARK: - Content

/// The status mark a chat shows, matching the web `SessionRowStatusIndicator` and its priority:
/// failed (circle alert, danger) > waiting for permission (hand) > working (grid) > unread (dot).
/// Idle and done chats show nothing. Shared with the conversation's Tabs panel.
enum Attention {
  case failed, waiting, working, unread

  /// A session's mark, as its row in the Chats list shows it.
  init?(_ session: SessionItem) {
    self.init(tint: SessionState(session).tint, unread: SessionRows.needsEmphasis(session))
  }

  init?(tint: String, unread: Bool) {
    switch tint {
    case "danger": self = .failed
    case "warning": self = .waiting
    case "blue": self = .working
    default:
      guard unread else { return nil }
      self = .unread
    }
  }

  /// The web draws a 12 px mark in a 14 px box beside 14 px text.
  static let size = LodyIconSize.xs + LodySpacing.xxs
}

private struct Glyph: View {
  let icon: LodyIcon
  var size: CGFloat = LodyIconSize.md
  var color: Color = LodyColor.iconPrimary

  var body: some View {
    icon.image.resizable().renderingMode(.template).foregroundStyle(color).frame(width: size, height: size)
  }
}

struct AttentionGlyph: View {
  let attention: Attention

  var body: some View {
    switch attention {
    case .failed: Glyph(icon: .alert, size: Attention.size, color: LodyColor.dangerDefault)
    case .waiting: Glyph(icon: .hand, size: Attention.size, color: LodyColor.accentDefault)
    case .working: LodyWorkingGrid(size: Attention.size, color: LodyColor.accentDefault)
    case .unread: Circle().fill(LodyColor.accentDefault).frame(width: LodySize.dot, height: LodySize.dot)
    }
  }
}

/// Which details a chat row's second line shows. Chosen from the Home view menu and persisted;
/// with none selected (or nothing to show for a row) the row is a single title line.
struct ChatRowDetails: OptionSet, Sendable {
  let rawValue: Int
  static let project = ChatRowDetails(rawValue: 1 << 0)
  static let pullRequest = ChatRowDetails(rawValue: 1 << 1)
  static let branch = ChatRowDetails(rawValue: 1 << 2)
  static let defaults: ChatRowDetails = [.project, .pullRequest]

  private static let key = "homeChatRowDetails"

  static var stored: ChatRowDetails {
    guard UserDefaults.standard.object(forKey: key) != nil else { return defaults }
    return ChatRowDetails(rawValue: UserDefaults.standard.integer(forKey: key))
  }

  static func store(_ value: ChatRowDetails) {
    UserDefaults.standard.set(value.rawValue, forKey: key)
    NotificationCenter.default.post(name: .lodyChatRowDetailsChanged, object: nil)
  }
}

extension Notification.Name {
  static let lodyChatRowDetailsChanged = Notification.Name("LodyChatRowDetailsChanged")
}

/// Shared process-wide store for device-local fold state so concurrent `ChatListView` instances
/// (e.g. Home and Project pages) never overwrite each other's unrelated `UserDefaults` keys.
@MainActor
private final class ChatListFoldsStore {
  static let shared = ChatListFoldsStore()
  private static let collapsedGroupsKey = "homeCollapsedGroups"
  /// Groups that start collapsed (Later, Settled) and the person opened.
  private static let expandedGroupsKey = "homeExpandedGroups"
  private static let foldedOpenersKey = "homeFoldedOpeners"

  private enum DirtyKey: Hashable { case collapsedGroups, expandedGroups, foldedOpeners }

  private var collapsedGroups = Set(UserDefaults.standard.stringArray(forKey: ChatListFoldsStore.collapsedGroupsKey) ?? [])
  private var expandedGroups = Set(UserDefaults.standard.stringArray(forKey: ChatListFoldsStore.expandedGroupsKey) ?? [])
  private var foldedOpeners = Set(UserDefaults.standard.stringArray(forKey: ChatListFoldsStore.foldedOpenersKey) ?? [])
  private var dirtyKeys: Set<DirtyKey> = []
  private var persistScheduled = false

  func isGroupCollapsed(scopedKey: String, startsCollapsed: Bool) -> Bool {
    startsCollapsed ? !expandedGroups.contains(scopedKey) : collapsedGroups.contains(scopedKey)
  }

  func isOpenerFolded(_ id: String) -> Bool {
    foldedOpeners.contains(id)
  }

  func toggleGroup(scopedKey: String, startsCollapsed: Bool) {
    if startsCollapsed {
      if expandedGroups.remove(scopedKey) == nil { expandedGroups.insert(scopedKey) }
      dirtyKeys.insert(.expandedGroups)
    } else {
      if collapsedGroups.remove(scopedKey) == nil { collapsedGroups.insert(scopedKey) }
      dirtyKeys.insert(.collapsedGroups)
    }
    schedulePersist()
  }

  func toggleOpener(_ id: String) {
    if foldedOpeners.remove(id) == nil { foldedOpeners.insert(id) }
    dirtyKeys.insert(.foldedOpeners)
    schedulePersist()
  }

  func reloadUnmodifiedFromDefaults() {
    if !dirtyKeys.contains(.collapsedGroups) {
      collapsedGroups = Set(UserDefaults.standard.stringArray(forKey: Self.collapsedGroupsKey) ?? [])
    }
    if !dirtyKeys.contains(.expandedGroups) {
      expandedGroups = Set(UserDefaults.standard.stringArray(forKey: Self.expandedGroupsKey) ?? [])
    }
    if !dirtyKeys.contains(.foldedOpeners) {
      foldedOpeners = Set(UserDefaults.standard.stringArray(forKey: Self.foldedOpenersKey) ?? [])
    }
  }

  private func schedulePersist() {
    guard !persistScheduled else { return }
    persistScheduled = true
    DispatchQueue.main.async {
      self.persistScheduled = false
      let keysToWrite = self.dirtyKeys
      self.dirtyKeys.removeAll()
      if keysToWrite.contains(.expandedGroups) {
        UserDefaults.standard.set(Array(self.expandedGroups).sorted(), forKey: Self.expandedGroupsKey)
      }
      if keysToWrite.contains(.collapsedGroups) {
        UserDefaults.standard.set(Array(self.collapsedGroups).sorted(), forKey: Self.collapsedGroupsKey)
      }
      if keysToWrite.contains(.foldedOpeners) {
        UserDefaults.standard.set(Array(self.foldedOpeners).sorted(), forKey: Self.foldedOpenersKey)
      }
    }
  }
}

/// Per-list fold view backed by `ChatListFoldsStore.shared`.
@MainActor
final class ChatListFolds {
  private let store = ChatListFoldsStore.shared
  /// Home labels collapse; search labels do not.
  var groupsEnabled = true
  /// Archived buckets reuse the activity ids, so they fold separately.
  var groupScope = ""

  init() {
    store.reloadUnmodifiedFromDefaults()
  }

  private func startsCollapsed(_ id: String) -> Bool {
    groupScope.isEmpty && InboxSections.collapsedByDefault.contains(id)
  }

  func isGroupCollapsed(_ id: String) -> Bool {
    guard groupsEnabled else { return false }
    return store.isGroupCollapsed(scopedKey: groupScope + id, startsCollapsed: startsCollapsed(id))
  }

  func isOpenerFolded(_ id: String) -> Bool {
    store.isOpenerFolded(id)
  }

  func toggleGroup(_ id: String) {
    store.toggleGroup(scopedKey: groupScope + id, startsCollapsed: startsCollapsed(id))
  }

  func toggleOpener(_ id: String) {
    store.toggleOpener(id)
  }
}

/// Compact person identity; shares the native image cache with message avatars.
struct ChatOwnerAvatar: View {
  let member: WorkspaceMember
  @State private var loaded: UIImage?
  @State private var loadedURL: URL?
  private var url: URL? { member.image.flatMap(URL.init(string:)) }
  private var initial: String { String(member.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased() }
  var body: some View {
    Group {
      if let url, loadedURL == url, let loaded {
        Image(uiImage: loaded).resizable().scaledToFill()
      } else {
        Text(initial.isEmpty ? "?" : initial)
          .lodyTextStyle(.caption).foregroundStyle(LodyColor.textSecondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity).background(LodyColor.fillSecondary)
      }
    }
    .frame(width: LodyIconSize.md, height: LodyIconSize.md).clipShape(Circle())
    .accessibilityLabel(member.name)
    .task(id: url) {
      guard let url else { return }
      if let image = LodyListPhoto.image(for: url, shape: .original, ready: { image in
        loadedURL = url; loaded = image
      }) { loadedURL = url; loaded = image }
    }
  }
}

/// Floats the docked pinned section header above the collection's soft scroll edge and monotonic
/// top edge fade, mirroring `SessionController.pageHeader` so UIKit extends the native soft-edge
/// blur cleanly through the pinned label without blurring the label itself.
@MainActor
private final class ChatPinnedHeaderHost: UIView {
  private final class HeadingProxy: UIView {
    var onActivate: (() -> Void)?

    override func accessibilityActivate() -> Bool {
      guard let onActivate else { return false }
      onActivate()
      return true
    }
  }

  private let titleView = ChatSectionTitleView()
  private let headingProxy = HeadingProxy()
  private let menuButton = ChatSectionMenuButton.make()
  private var hasMenu = false
  private var contentVisible = false

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    titleView.backgroundColor = .clear
    titleView.accessibilityElementsHidden = true
    titleView.isHidden = true
    addSubview(titleView)
    headingProxy.backgroundColor = .clear
    headingProxy.isUserInteractionEnabled = false
    headingProxy.isAccessibilityElement = true
    headingProxy.accessibilityTraits = .header
    addSubview(headingProxy)
    addSubview(menuButton)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func configure(
    _ model: ChatSectionHeaderModel,
    animated: Bool,
    onToggle: (() -> Void)?,
    onAction: @escaping (String) -> Void
  ) {
    titleView.configure(model, animated: animated, onToggle: onToggle ?? {})
    titleView.isHidden = !contentVisible
    headingProxy.accessibilityLabel = model.title
    headingProxy.accessibilityValue = model.accessibilityValue
    headingProxy.accessibilityIdentifier = "label:" + model.id
    headingProxy.onActivate = onToggle
    hasMenu = model.hasMenu
    ChatSectionMenuButton.configure(
      menuButton,
      actions: model.hasMenu ? model.menu : [],
      groupId: model.id,
      visible: contentVisible,
      onAction: onAction
    )
    setNeedsLayout()
  }

  func setContentVisible(_ visible: Bool) {
    guard contentVisible != visible || titleView.isHidden == visible else { return }
    contentVisible = visible
    titleView.isHidden = !visible
    headingProxy.isHidden = !visible
    menuButton.isHidden = !visible || !hasMenu
    accessibilityElementsHidden = !visible
  }

  override func safeAreaInsetsDidChange() {
    super.safeAreaInsetsDidChange()
    setNeedsLayout()
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    titleView.frame = bounds
    let safe = safeAreaLayoutGuide.layoutFrame
    let leadingX = safe.width > 0 ? safe.minX : bounds.minX
    let trailingX = safe.width > 0 ? safe.maxX : bounds.maxX
    let trailingReserve = hasMenu ? LodySize.touchTarget + LodySpacing.xs : 0
    headingProxy.frame = CGRect(x: leadingX, y: 0, width: max(0, trailingX - leadingX - trailingReserve), height: bounds.height)
    menuButton.frame = ChatSectionMenuButton.frame(in: bounds, safeTrailingX: trailingX)
    if subviews.last !== menuButton { bringSubviewToFront(menuButton) }
  }

  override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
    guard !isHidden, contentVisible else { return nil }
    if !menuButton.isHidden, menuButton.bounds.contains(menuButton.convert(point, from: self)) {
      return menuButton
    }
    return super.hitTest(point, with: event)
  }
}
