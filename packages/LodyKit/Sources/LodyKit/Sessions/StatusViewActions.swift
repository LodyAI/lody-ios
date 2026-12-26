import LodyDesignSystem
import SwiftUI
import UIKit

/// Status view and pin section actions shared by Home rows, section labels and the conversation
/// page's More menu. Every write is a `StatusViewCommand` planned by the runtime; this type only
/// decides what to offer (from the layout row's tier and permissions), asks the questions desktop
/// asks, and confirms Settle and Later with an Undo notice.
@MainActor
final class StatusViewActions {
  private let source: SessionSource
  /// Optimistic Home hold store; nil outside Home (e.g. Today or conversation More menus).
  weak var holds: HomeHoldStore?
  private var presets: (at: Date, items: [StatusViewSnoozePreset], workspaceId: String)?

  /// The runtime's server clock; layouts, countdowns and presets are all on it.
  static var clock = StatusViewClock()
  static var now: Double { clock.now(device: LodyRelativeTime.now()) }

  init(source: SessionSource) {
    self.source = source
  }

  /// Whether the signed-in user is a read-only member (from the member list's role).
  static func readOnly(_ state: SessionListState) -> Bool {
    WorkspaceMembers.readOnly(userId: state.userId, workspaceId: state.workspaceId) == true
  }

  /// The layout Home shows in the current scope.
  var layout: StatusViewLayout? {
    let state = source.state
    let scope = HomeScope.stored(for: state.key)
    if let held = holds?.layout(in: state.key, scope: scope) { return held }
    return state.catalog.statusView?.layout(team: scope == .team, readOnly: Self.readOnly(state))
  }

  func row(_ id: String) -> StatusViewRow? {
    let state = source.state
    let scope = HomeScope.stored(for: state.key)
    if let held = holds?.layout(in: state.key, scope: scope)?.index[id] { return held }
    return state.catalog.statusView?.row(id, team: scope == .team, readOnly: Self.readOnly(state))
  }

  // MARK: Menus

  /// Only the default section offers Unpin. Named sections share the storage flag.
  private func isPinned(_ row: StatusViewRow) -> Bool {
    let state = source.state
    let flag = holds?.pinned(of: row.id, in: state.key, scope: HomeScope.stored(for: state.key)) ?? state.catalog.session(row.id)?.pinned
    return row.tier == .pinned && !row.followsParent && layout?.root(of: row.id)?.area == .pinned(nil) && flag != false
  }

  /// A Home row's status menu, laid out cleanly below the conversation tail preview:
  /// - Top compact quick-action bar (`.medium` tiles when 2+ items): Later ▸ / Settle or Focus / Pin
  ///   (or Unpin / Settle / Move to Section ▸ on pinned rows; settling unpins).
  /// - Organize section below: Move to Section ▸ (when non-pinned), Move to Top (the menu form of a
  ///   drag) and the parent conversation actions.
  /// `reorders` is false where the row cannot move in this grouping (non-pinned rows outside the
  /// Status grouping).
  func menu(_ id: String, from controller: UIViewController, reorders: Bool = true) -> [UIMenuElement] {
    guard let layout, let row = layout.index[id] else { return [] }
    let pinned = isPinned(row)

    var quickItems: [UIMenuElement] = []
    var organizeItems: [UIMenuElement] = []

    if pinned {
      if row.canPrefer {
        quickItems.append(UIAction(
          title: text("session.action.unpin"), image: UIImage(systemName: "pin.slash")
        ) { [weak self] _ in self?.run(.setPinned(sessionId: id, pinned: false)) })
      }
      if row.canManage {
        quickItems.append(UIAction(title: text("home.status.settle"), image: UIImage(systemName: "checkmark.circle")) { [weak self, weak controller] _ in
          guard let controller else { return }
          self?.settle(id, from: controller)
        })
      }
      if row.canPrefer {
        quickItems.append(sectionMenu(row, layout: layout, from: controller))
      }
    } else {
      if row.canManage {
        let settle = UIAction(title: text("home.status.settle"), image: UIImage(systemName: "checkmark.circle")) { [weak self, weak controller] _ in
          guard let controller else { return }
          self?.settle(id, from: controller)
        }
        switch row.tier {
        case .focus, .later:
          if row.canSnooze { quickItems.append(laterMenu(row, from: controller)) }
          quickItems.append(settle)
        case .settled:
          if row.canSnooze { quickItems.append(laterMenu(row, from: controller)) }
          quickItems.append(focusAction(id, from: controller, compact: true))
        case .pinned:
          // A named section can be replaced with another status.
          if row.canSnooze { quickItems.append(laterMenu(row, from: controller, includeFocus: true)) }
          quickItems.append(settle)
        }
      }
      if row.canPin {
        quickItems.append(UIAction(
          title: text("session.action.pin"), image: UIImage(systemName: "pin")
        ) { [weak self] _ in self?.run(.setPinned(sessionId: id, pinned: true)) })
        organizeItems.append(sectionMenu(row, layout: layout, from: controller))
      }
    }

    if reorders, let top = StatusViewPlanning.moveToTop(id, in: layout) {
      organizeItems.append(UIAction(title: text("home.status.moveToTop"), image: UIImage(systemName: "arrow.up.to.line")) { [weak self] _ in
        self?.run(top)
      })
    }
    organizeItems += parentItems(row, from: controller)

    var sections: [UIMenuElement] = []
    if !quickItems.isEmpty {
      let quick = UIMenu(options: .displayInline, children: quickItems)
      if quickItems.count >= 2 {
        quick.preferredElementSize = .medium
      }
      sections.append(quick)
    }
    if !organizeItems.isEmpty {
      sections.append(UIMenu(options: .displayInline, children: organizeItems))
    }
    return sections
  }

  /// Later / Settle / Move to Focus for the row's tier; the conversation page's More menu uses these
  /// alone. A row its parent places has no Later of its own, and restores only out of Settled.
  func tierItems(_ row: StatusViewRow, from controller: UIViewController) -> [UIMenuElement] {
    guard row.canManage else { return [] }
    let id = row.id
    let settle = UIAction(title: text("home.status.settle"), image: UIImage(systemName: "checkmark.circle")) { [weak self, weak controller] _ in
      guard let controller else { return }
      self?.settle(id, from: controller)
    }
    let later = row.canSnooze ? [laterMenu(row, from: controller)] : []
    switch row.tier {
    case .focus, .later: return later + [settle]
    // Spec: Later is offered on every tier; Settled adds Move to Focus instead of Settle.
    case .settled: return later + [focusAction(id, from: controller)]
    case .pinned:
      // Named sections offer the same status actions as other active conversations.
      guard !isPinned(row) else { return [settle] }
      return later + [settle] + (row.canSnooze ? [focusAction(id, from: controller)] : [])
    }
  }

  private func focusAction(_ id: String, from controller: UIViewController, compact: Bool = false) -> UIAction {
    UIAction(
      title: text(compact ? "home.status.focus" : "home.status.moveToFocus"),
      image: UIImage(systemName: "arrow.uturn.backward.circle")
    ) { [weak self, weak controller] _ in
      guard let controller else { return }
      self?.moveToFocus(id, from: controller)
    }
  }

  /// Presets with their resolved times (cached from the runtime), a custom time, and Move to
  /// Focus while snoozed. A preset is resolved again when picked, so its instant is current.
  private func laterMenu(_ row: StatusViewRow, from controller: UIViewController, includeFocus: Bool = false) -> UIMenu {
    let workspaceId = source.state.workspaceId
    let id = row.id
    let resolved = UIDeferredMenuElement.uncached { [weak self, weak controller] complete in
      Task { @MainActor in
        guard let self, let controller, self.source.state.workspaceId == workspaceId else { return complete([]) }
        var items = self.cachedPresets(workspaceId)
        if items.isEmpty || self.presets.map({ Date().timeIntervalSince($0.at) >= 60 }) == true {
          items = (try? await self.loadPresets(workspaceId)) ?? items
        }
        guard self.source.state.workspaceId == workspaceId else { return complete([]) }
        complete(items.map { preset in
          UIAction(title: self.presetTitle(preset.id), subtitle: Self.resolved(preset.timestamp)) { [weak self, weak controller] _ in
            guard let self, let controller else { return }
            Task {
              let fresh = (try? await self.loadPresets(workspaceId))?.first { $0.id == preset.id }
              guard self.source.state.workspaceId == workspaceId else { return }
              self.snooze(id, until: fresh?.timestamp ?? preset.timestamp, from: controller)
            }
          }
        })
      }
    }
    var children: [UIMenuElement] = [resolved]
    children.append(UIAction(title: text("home.status.later.custom"), image: UIImage(systemName: "calendar")) { [weak self, weak controller] _ in
      guard let controller else { return }
      self?.presentLater(id, from: controller)
    })
    if row.tier == .later || includeFocus { children.append(focusAction(id, from: controller)) }
    return UIMenu(title: text("home.status.later"), image: UIImage(systemName: "clock"), children: children)
  }

  /// Move to section ▸: the other pin sections (each places the row at its top) and New section….
  private func sectionMenu(_ row: StatusViewRow, layout: StatusViewLayout, from controller: UIViewController) -> UIMenu {
    let id = row.id
    let current = row.tier == .pinned ? layout.root(of: id)?.area : nil
    // Section definitions arrive in render order, including sections the layout leaves out.
    var targets: [(StatusViewArea, String)] = [(.pinned(nil), text("inbox.section.pinned"))]
    if source.state.catalog.statusView?.sectionsLoaded != false {
      targets += source.state.catalog.pinSections.map { (StatusViewArea.pinned($0.id), $0.name) }
    }
    var children: [UIMenuElement] = targets.filter { $0.0 != current }.map { area, name in
      UIAction(title: name) { [weak self] _ in
        let top = layout.rows(in: area).first { $0.id != id }?.id
        self?.run(.move(sessionId: id, to: area, beforeId: top))
      }
    }
    if layout.canManageSections {
      children.append(UIAction(title: text("home.pins.newSection"), image: UIImage(systemName: "plus")) { [weak self, weak controller] _ in
        guard let controller else { return }
        self?.promptSectionName(title: self?.text("home.pins.newSection") ?? "", initial: "", from: controller) { name in
          let sectionId = UUID().uuidString.lowercased()
          Task { [weak self] in
            guard let self, (await self.perform(.createSection(sectionId: sectionId, name: name)) ?? 0) > 0 else { return }
            self.run(.move(sessionId: id, to: .pinned(sectionId), beforeId: nil))
          }
        }
      })
    }
    return UIMenu(title: text("home.status.moveToSection"), image: UIImage(systemName: "folder"), children: children)
  }

  // MARK: Parent conversation

  /// The row's parent by the runtime's rule; nil for a root (or a runtime older than the field).
  private func parentId(_ id: String) -> String? {
    source.state.catalog.statusView?.parents?[id]
  }

  /// Set / Change parent conversation… and Detach as standalone (desktop's row menu), for a managed
  /// conversation; Tabs are never rows. Detach shows only while the row has a parent.
  func parentItems(_ row: StatusViewRow, from controller: UIViewController) -> [UIMenuElement] {
    guard row.canManage, source.state.catalog.statusView?.parents != nil else { return [] }
    let id = row.id
    let hasParent = parentId(id) != nil
    var items: [UIMenuElement] = [
      UIAction(
        title: text(hasParent ? "session.parent.change" : "session.parent.set"), image: UIImage(systemName: "arrow.triangle.branch")
      ) { [weak self, weak controller] _ in
        guard let controller else { return }
        self?.presentParentPicker(id, from: controller)
      },
    ]
    if hasParent {
      items.append(UIAction(title: text("session.parent.detach"), image: UIImage(systemName: "link.badge.plus")) { [weak self] _ in
        self?.setParent(id, to: nil)
      })
    }
    return items
  }

  /// A searchable list of the conversations the runtime says may become the parent.
  func presentParentPicker(_ id: String, from controller: UIViewController) {
    let workspaceId = source.state.workspaceId
    let picker = ParentConversationPicker(current: parentId(id)) { [weak self] parent in
      self?.setParent(id, to: parent)
    }
    let navigation = UINavigationController(rootViewController: picker)
    navigation.sheetPresentationController?.detents = [.medium(), .large()]
    navigation.sheetPresentationController?.prefersGrabberVisible = true
    controller.present(navigation, animated: true)
    Task { [weak self, weak picker] in
      guard let self else { return }
      do {
        let ids = try await StatusViewRuntime.parentCandidates(workspaceId, sessionId: id)
        guard self.source.state.workspaceId == workspaceId else { return }
        let sessions = Dictionary(self.source.state.catalog.sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        picker?.candidates = ids.compactMap { sessions[$0] }.sorted { $0.activityAt > $1.activityAt }
      } catch {
        picker?.failed = true
      }
    }
  }

  /// Writes the new parent (nil detaches); the runtime validates as desktop and refuses cycles.
  func setParent(_ id: String, to parent: String?) {
    let workspaceId = source.state.workspaceId
    guard !workspaceId.isEmpty, !Self.readOnly(source.state) else { return }
    Task {
      do {
        _ = try await StatusViewRuntime.setParent(workspaceId, sessionId: id, parentId: parent)
      } catch {
        guard self.source.state.workspaceId == workspaceId else { return }
        LodyToastOverlay.shared.show(message: self.text("session.parent.failed"), kind: .error)
      }
    }
  }

  // MARK: Row actions

  /// `rowAction` ids from swipe actions (`InboxSections.statusActions`).
  func perform(_ actionId: String, row id: String, from controller: UIViewController) -> Bool {
    switch actionId {
    case InboxSections.statusActions.settle: settle(id, from: controller)
    case InboxSections.statusActions.later: presentLater(id, from: controller)
    case InboxSections.statusActions.focus: moveToFocus(id, from: controller)
    case "pin":
      guard let row = row(id) else { return false }
      if row.canPin { run(.setPinned(sessionId: id, pinned: !isPinned(row))) }
    default: return false
    }
    return true
  }

  func settle(_ id: String, from controller: UIViewController) {
    guard row(id) != nil else { return }
    askOpened(id, action: "settle", from: controller) { [weak self] opened in
      guard let self else { return }
      self.confirming(
        .settle(sessionId: id, includeOpened: opened), previous: self.snapshot(id, opened: opened),
        message: self.text("home.status.toast.settled")
      )
    }
  }

  func moveToFocus(_ id: String, from controller: UIViewController) {
    askOpened(id, action: "focus", from: controller) { [weak self] opened in
      self?.run(.moveToFocus(sessionId: id, includeOpened: opened))
    }
  }

  func snooze(_ id: String, until: Double, from controller: UIViewController) {
    guard row(id) != nil else { return }
    guard until > Self.now else {
      LodyToastOverlay.shared.show(message: text("home.status.later.past"), kind: .error)
      return
    }
    askOpened(id, action: "snooze", from: controller) { [weak self] opened in
      guard let self else { return }
      let message = String.localizedStringWithFormat(self.text("home.status.toast.snoozed"), Self.resolved(until))
      self.confirming(.snooze(sessionId: id, until: until, includeOpened: opened), previous: self.snapshot(id, opened: opened), message: message)
    }
  }

  /// The Later sheet: the runtime's presets with resolved times and a custom date and time.
  func presentLater(_ id: String, from controller: UIViewController) {
    let workspaceId = source.state.workspaceId
    let model = StatusLaterModel(presets: cachedPresets(workspaceId))
    let sheet = UIHostingController(rootView: StatusLaterSheet(model: model))
    model.dismiss = { [weak sheet] in sheet?.dismiss(animated: true) }
    model.serverOffset = Self.clock.offset
    model.pick = { [weak self, weak controller, weak sheet] until in
      sheet?.dismiss(animated: true) {
        guard let self, let controller, self.source.state.workspaceId == workspaceId else { return }
        self.snooze(id, until: until, from: controller)
      }
    }
    sheet.view.backgroundColor = LodyUIColor.bgBase
    if let presentation = sheet.sheetPresentationController {
      presentation.detents = [.medium(), .large()]
      presentation.prefersGrabberVisible = true
    }
    controller.present(sheet, animated: true)
    Task {
      do {
        model.presets = try await loadPresets(workspaceId)
        model.serverOffset = Self.clock.offset
      } catch {
        model.failed = model.presets.isEmpty
      }
    }
  }

  // MARK: Section actions

  /// `sectionAction` ids from a pin section label's ⋯ menu (`InboxSections.sectionActions`).
  func performSection(_ actionId: String, section listId: String, from controller: UIViewController) {
    guard let layout, layout.canManageSections, case .pinned(let sectionId)? = StatusViewArea(sectionId: listId) else { return }
    let actions = InboxSections.sectionActions
    let definitions = source.state.catalog.pinSections
    let userSections = definitions.map(\.id)
    let name = definitions.first { $0.id == sectionId }?.name ?? layout.pinned.first { $0.sectionId == sectionId }?.name ?? ""
    switch actionId {
    case actions.create:
      promptSectionName(title: text("home.pins.newSection"), initial: "", from: controller) { [weak self] name in
        self?.run(.createSection(sectionId: UUID().uuidString.lowercased(), name: name))
      }
    case actions.rename:
      guard let sectionId else { return }
      promptSectionName(title: text("home.pins.rename"), initial: name, from: controller) { [weak self] next in
        guard next != name else { return }
        self?.run(.renameSection(sectionId: sectionId, name: next))
      }
    case actions.up, actions.down:
      guard let sectionId, let command = StatusViewPlanning.moveSection(sectionId, up: actionId == actions.up, sections: userSections) else { return }
      run(command)
    case actions.delete:
      guard let sectionId else { return }
      let alert = UIAlertController(
        title: String.localizedStringWithFormat(text("home.pins.delete.title"), name), message: text("home.pins.delete.message"),
        preferredStyle: .alert
      )
      alert.addAction(UIAlertAction(title: text("common.cancel"), style: .cancel))
      alert.addAction(UIAlertAction(title: text("home.pins.delete"), style: .destructive) { [weak self] _ in
        self?.run(.deleteSection(sectionId: sectionId))
      })
      controller.present(alert, animated: true)
    default:
      break
    }
  }

  private func promptSectionName(title: String, initial: String, from controller: UIViewController, done: @escaping (String) -> Void) {
    let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
    alert.addTextField { field in
      field.text = initial
      field.placeholder = String(localized: "home.pins.name", bundle: .lody)
      field.autocapitalizationType = .sentences
    }
    alert.addAction(UIAlertAction(title: text("common.cancel"), style: .cancel))
    alert.addAction(UIAlertAction(title: text("common.save"), style: .default) { [weak alert] _ in
      let name = String((alert?.textFields?.first?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).prefix(200))
      guard !name.isEmpty else { return }
      done(name)
    })
    controller.present(alert, animated: true)
  }

  // MARK: Running commands

  @discardableResult
  func run(_ command: StatusViewCommand) -> Task<Int?, Never> {
    if let holds { return holds.run(command) }
    return Task { await perform(command) }
  }

  /// Runs `command` in the current Home scope; a failure warns once. Returns the rows the runtime
  /// wrote (0: the planner refused it or nothing changed), or nil when the write failed.
  func perform(_ command: StatusViewCommand) async -> Int? {
    let state = source.state
    let workspaceId = state.workspaceId
    guard !workspaceId.isEmpty, !Self.readOnly(state) else { return nil }
    do {
      return try await source.statusCommand(workspaceId, command, HomeScope.stored(for: state.key))
    } catch {
      if source.state.workspaceId == workspaceId {
        LodyToastOverlay.shared.show(message: text("home.status.toast.failed"), kind: .error)
      }
      return nil
    }
  }

  /// The rows a Settle or Later on `id` changes, as rendered before it: the row, then (when they
  /// follow) its visible sub-conversations in the same partition, so Undo restores each one's own
  /// prior tier.
  private func snapshot(_ id: String, opened: Bool) -> [StatusViewRow] {
    guard let root = row(id) else { return [] }
    guard opened else { return [root] }
    return [root] + root.children
  }

  /// Settle and Later confirm with an Undo notice that puts every changed conversation back where it was.
  private func confirming(
    _ command: StatusViewCommand, previous: [StatusViewRow], message: String
  ) {
    var places: [String: (area: StatusViewArea, beforeId: String?)] = [:]
    for group in layout?.pinned ?? [] {
      for (index, root) in group.rows.enumerated() {
        let next = index + 1 < group.rows.count ? group.rows[index + 1].id : nil
        for member in root.family { places[member.id] = (.pinned(group.sectionId), next) }
      }
    }
    let pins = places
    let workspaceId = source.state.workspaceId
    let task = run(command)
    Task { [weak self] in
      // Nothing written (already settled, or refused) has nothing to undo.
      guard let self, (await task.value ?? 0) > 0, self.source.state.workspaceId == workspaceId else { return }
      LodyToastOverlay.shared.show(message: message, kind: .neutral, actionTitle: self.text("home.status.toast.undo")) { [weak self] in
        let undo = StatusViewPlanning.undo(previous, now: Self.now, pins: pins)
        // In order: a pinned row returns to Focus state before it is pinned back.
        Task { [weak self] in
          for command in undo {
            guard let self, self.source.state.workspaceId == workspaceId else { return }
            _ = await self.run(command).value
          }
        }
      }
    }
  }

  /// Active (not archived) conversations below `id` by the runtime's parent rule (the planner's
  /// opened tree), Tabs excluded. A runtime older than `parents` falls back to direct openers.
  private func openedSessions(_ id: String) -> [SessionItem] {
    let catalog = source.state.catalog
    return catalog.activeOpenedDescendants(of: id).compactMap { catalog.session($0) }
  }

  /// Visible sub-conversations rendered under `id` in the same Status view partition.
  private func visibleChildSessions(_ id: String) -> [SessionItem] {
    guard let root = row(id) else { return [] }
    let catalog = source.state.catalog
    return root.children.compactMap { catalog.session($0.id) }
  }

  /// Desktop's "apply to opened sub-conversations too?" question, asked only when the conversation
  /// has matching sub-conversations (visible same-partition children for Settle and Later; active
  /// opened sub-conversations for Move to Focus). Those that go where the conversation goes need no
  /// question about Later or Focus. `done` receives whether the others are included.
  private func askOpened(_ id: String, action: String, from controller: UIViewController, done: @escaping (Bool) -> Void) {
    var opened = (action == "settle" || action == "snooze") ? visibleChildSessions(id) : openedSessions(id)
    if action != "settle" {
      opened.removeAll { session in row(session.id).map { $0.followsParent && $0.tier != .settled } ?? false }
    }
    guard !opened.isEmpty else { return done(false) }
    let working = opened.filter { SessionState($0) == .live }.count
    let key = "home.status.opened." + action
    let alert = UIAlertController(
      title: text(key + ".title"),
      message: working > 0 ? String.localizedStringWithFormat(text("home.status.opened.working"), working) : nil,
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: text("common.cancel"), style: .cancel))
    alert.addAction(UIAlertAction(title: text(key + ".only"), style: .default) { _ in done(false) })
    alert.addAction(UIAlertAction(title: text(key + ".all"), style: .default) { _ in done(true) })
    controller.present(alert, animated: true)
  }

  // MARK: Presets

  private func cachedPresets(_ workspaceId: String) -> [StatusViewSnoozePreset] {
    guard let presets, presets.workspaceId == workspaceId else { return [] }
    let now = Self.now
    return presets.items.filter { $0.timestamp > now }
  }

  /// Fetches the presets; their `nowMs` also calibrates the server clock.
  private func loadPresets(_ workspaceId: String) async throws -> [StatusViewSnoozePreset] {
    let result = try await StatusViewRuntime.presets(workspaceId)
    Self.clock.observe(serverNow: result.nowMs, deviceNow: LodyRelativeTime.now())
    presets = (Date(), result.presets, workspaceId)
    return result.presets
  }

  private func presetTitle(_ id: String) -> String {
    let keys = ["oneHour": "home.status.later.oneHour", "laterToday": "home.status.later.laterToday",
                "tomorrowMorning": "home.status.later.tomorrowMorning", "nextWeek": "home.status.later.nextWeek"]
    return keys[id].map(text) ?? id
  }

  /// A server-clock instant as the person reads it on this device.
  static func resolved(_ timestamp: Double) -> String {
    let date = Date(timeIntervalSince1970: (timestamp - clock.offset) / 1000)
    if Calendar.current.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
    return date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute())
  }

  private func text(_ key: String) -> String {
    String(localized: String.LocalizationValue(key), bundle: .lody)
  }
}

// MARK: - Later sheet

@MainActor
final class StatusLaterModel: ObservableObject {
  @Published var presets: [StatusViewSnoozePreset]
  @Published var failed = false
  /// Server clock minus device clock; the date picker works on device time.
  var serverOffset = 0.0
  var pick: @MainActor (Double) -> Void = { _ in }
  var dismiss: @MainActor () -> Void = {}

  init(presets: [StatusViewSnoozePreset]) {
    self.presets = presets
  }
}

/// Later: the four presets, each with its resolved time, and a custom date and time in the same
/// sheet. Past times are refused.
private struct StatusLaterSheet: View {
  @Environment(\.dynamicTypeSize) private var typeSize
  @ObservedObject var model: StatusLaterModel
  @State private var custom = Date().addingTimeInterval(3600)
  @State private var refused = false

  private static let titles = [
    "oneHour": "home.status.later.oneHour", "laterToday": "home.status.later.laterToday",
    "tomorrowMorning": "home.status.later.tomorrowMorning", "nextWeek": "home.status.later.nextWeek",
  ]

  var body: some View {
    // The medium detent leaves too little height for every control at large text sizes or on small
    // phones; the sheet scrolls instead of cutting off the custom time and its confirm button.
    ScrollView {
      content
        .padding(.horizontal, LodyLayout.screenPaddingX)
        .padding(.top, LodySpacing.xl)
        .padding(.bottom, LodySpacing.lg)
    }
    // Actions use the app's Ink accent, not the system blue.
    .tint(LodyColor.accentSolid)
  }

  private var detailLayout: AnyLayout {
    typeSize.isAccessibilitySize
      ? AnyLayout(VStackLayout(alignment: .leading, spacing: LodySpacing.xs))
      : AnyLayout(HStackLayout())
  }

  private var content: some View {
    VStack(alignment: .leading, spacing: LodySpacing.md) {
      detailLayout {
        Text(String(localized: "home.status.later", bundle: .lody)).lodyTextStyle(.headline).foregroundStyle(LodyColor.textPrimary)
        if !typeSize.isAccessibilitySize { Spacer() }
        Button(String(localized: "common.cancel", bundle: .lody)) { model.dismiss() }
      }
      VStack(spacing: 0) {
        ForEach(model.presets, id: \.id) { preset in
          Button { model.pick(preset.timestamp) } label: {
            detailLayout {
              Text(String(localized: String.LocalizationValue(Self.titles[preset.id] ?? preset.id), bundle: .lody))
                .lodyTextStyle(.body).foregroundStyle(LodyColor.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
              if !typeSize.isAccessibilitySize { Spacer() }
              Text(StatusViewActions.resolved(preset.timestamp))
                .lodyTextStyle(.footnote).foregroundStyle(LodyColor.textSecondary).monospacedDigit()
            }
            .frame(maxWidth: .infinity, minHeight: LodySize.listRow, alignment: .leading)
            .padding(.vertical, typeSize.isAccessibilitySize ? LodySpacing.xs : 0)
            .contentShape(Rectangle())
          }
          .buttonStyle(.plain)
          .accessibilityIdentifier("later-preset:" + preset.id)
        }
        if model.presets.isEmpty {
          Text(String(localized: String.LocalizationValue(model.failed ? "home.status.later.presetsFailed" : "common.loading"), bundle: .lody))
            .lodyTextStyle(.footnote).foregroundStyle(LodyColor.textTertiary)
            .frame(maxWidth: .infinity, minHeight: LodySize.listRow, alignment: .leading)
        }
      }
      Divider()
      if typeSize.isAccessibilitySize {
        VStack(alignment: .leading, spacing: LodySpacing.xs) {
          Text(customTitle)
            .lodyTextStyle(.body)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityHidden(true)
          datePicker.labelsHidden().accessibilityLabel(customTitle)
        }
      } else {
        datePicker
      }
      if refused {
        Text(String(localized: "home.status.later.past", bundle: .lody)).lodyTextStyle(.footnote).foregroundStyle(LodyColor.dangerDefault)
      }
      Button {
        let until = custom.timeIntervalSince1970 * 1000 + model.serverOffset
        guard until > LodyRelativeTime.now() + model.serverOffset else {
          refused = true
          return
        }
        model.pick(until)
      } label: {
        Text(String(localized: "home.status.later.confirm", bundle: .lody)).frame(maxWidth: .infinity)
      }
      .buttonStyle(LodyProminentButtonStyle())
      .accessibilityIdentifier("later-custom-confirm")
    }
  }

  private var customTitle: String {
    String(localized: "home.status.later.custom", bundle: .lody)
  }

  private var datePicker: some View {
    DatePicker(customTitle, selection: $custom, in: Date()..., displayedComponents: [.date, .hourAndMinute])
      .lodyTextStyle(.body)
      .onChange(of: custom) { _ in refused = false }
  }
}
