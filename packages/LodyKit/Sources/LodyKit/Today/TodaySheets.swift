import LodyCore
import LodyDesignSystem
import SwiftUI
import UIKit

// MARK: - Calendar half-sheet (Yesterday / Today / Tomorrow + registered date dots)

@MainActor
enum TodayCalendarPresenter {
  static func present(
    selectedDate: String,
    registeredDates: Set<String>,
    from controller: UIViewController,
    onSelect: @escaping (String) -> Void
  ) {
    let localToday = TodayDateHelper.localToday()
    let view = TodayCalendarSheetView(
      selectedDate: selectedDate,
      localToday: localToday,
      registeredDates: registeredDates
    ) { picked in
      controller.dismiss(animated: true) {
        onSelect(picked)
      }
    } onDismiss: {
      controller.dismiss(animated: true)
    }
    let host = UIHostingController(rootView: view)
    host.view.backgroundColor = TodayPalette.elevatedSurface
    if let sheet = host.sheetPresentationController {
      sheet.detents = [.medium(), .large()]
      sheet.prefersGrabberVisible = true
    }
    controller.present(host, animated: true)
  }
}

private struct TodayCalendarSheetView: View {
  let selectedDate: String
  let localToday: String
  let registeredDates: Set<String>
  let onPick: (String) -> Void
  let onDismiss: () -> Void

  @State private var displayedMonth: Date

  init(
    selectedDate: String,
    localToday: String,
    registeredDates: Set<String>,
    onPick: @escaping (String) -> Void,
    onDismiss: @escaping () -> Void
  ) {
    self.selectedDate = selectedDate
    self.localToday = localToday
    self.registeredDates = registeredDates
    self.onPick = onPick
    self.onDismiss = onDismiss
    let initial = TodayDateHelper.parse(selectedDate) ?? Date()
    _displayedMonth = State(initialValue: initial)
  }

  private let calendar = Calendar.current
  private let columns = Array(repeating: GridItem(.flexible(), spacing: 4), count: 7)

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: LodySpacing.md) {
        HStack {
          Text(String(localized: "today.calendar.title", bundle: .lody))
            .lodyTextStyle(.headline)
            .foregroundStyle(TodayPalette.labelColor)
          Spacer()
          Button(String(localized: "common.cancel", bundle: .lody), action: onDismiss)
        }

        // Quick jump pills: Yesterday / Today / Tomorrow
        HStack(spacing: 8) {
          quickPill("today.date.yesterday", date: TodayDateHelper.offset(localToday, days: -1) ?? localToday, id: "today-cal-yesterday")
          quickPill("today.date.today", date: localToday, id: "today-cal-today")
          quickPill("today.date.tomorrow", date: TodayDateHelper.offset(localToday, days: 1) ?? localToday, id: "today-cal-tomorrow")
        }

        // Month navigation
        HStack {
          Button { shiftMonth(-1) } label: {
            Image(systemName: "chevron.left")
              .frame(width: 44, height: 44)
          }
          .accessibilityIdentifier("today-cal-prev")
          Spacer()
          Text(displayedMonth.formatted(.dateTime.year().month(.wide)))
            .lodyTextStyle(.headline)
            .foregroundStyle(TodayPalette.labelColor)
          Spacer()
          Button { shiftMonth(1) } label: {
            Image(systemName: "chevron.right")
              .frame(width: 44, height: 44)
          }
          .accessibilityIdentifier("today-cal-next")
        }

        // Weekday headers
        LazyVGrid(columns: columns, spacing: 6) {
          ForEach(Array(calendar.veryShortWeekdaySymbols.enumerated()), id: \.offset) { _, symbol in
            Text(symbol)
              .lodyTextStyle(.caption)
              .foregroundStyle(TodayPalette.tertiaryLabelColor)
              .frame(maxWidth: .infinity)
          }
        }

        // Day cells
        LazyVGrid(columns: columns, spacing: 6) {
          ForEach(Array(monthCells().enumerated()), id: \.offset) { _, cellDate in
            if let cellDate {
              let dateStr = TodayDateHelper.format(date: cellDate, calendar: calendar)
              let isSelected = dateStr == selectedDate
              let isToday = dateStr == localToday
              let hasNotes = registeredDates.contains(dateStr)
              Button { onPick(dateStr) } label: {
                VStack(spacing: 3) {
                  Text("\(calendar.component(.day, from: cellDate))")
                    .font(.system(size: 15, weight: isSelected || isToday ? .semibold : .regular))
                    .foregroundStyle(isSelected ? TodayPalette.onAccentColor : (isToday ? TodayPalette.accentColor : TodayPalette.labelColor))
                  Circle()
                    .fill(hasNotes ? (isSelected ? TodayPalette.onAccentColor : TodayPalette.accentColor) : Color.clear)
                    .frame(width: 4.5, height: 4.5)
                }
                .frame(maxWidth: .infinity, minHeight: 40)
                .background(
                  RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(isSelected ? TodayPalette.accentColor : (isToday ? TodayPalette.accentColor.opacity(0.12) : Color.clear))
                )
              }
              .buttonStyle(.plain)
              .accessibilityIdentifier("today-cal-day-\(dateStr)")
            } else {
              Color.clear.frame(height: 40)
            }
          }
        }
      }
      .padding(.horizontal, LodyLayout.screenPaddingX)
      .padding(.top, LodySpacing.lg)
      .padding(.bottom, LodySpacing.lg)
    }
    .tint(TodayPalette.accentColor)
    .accessibilityIdentifier("today-calendar-sheet")
  }

  private func quickPill(_ key: String, date: String, id: String) -> some View {
    let active = date == selectedDate
    return Button { onPick(date) } label: {
      Text(String(localized: String.LocalizationValue(key), bundle: .lody))
        .font(.system(size: 14, weight: .medium))
        .foregroundStyle(active ? TodayPalette.onAccentColor : TodayPalette.labelColor)
        .frame(maxWidth: .infinity, minHeight: 36)
        .background(
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(active ? TodayPalette.accentColor : TodayPalette.cardFillColor)
        )
    }
    .buttonStyle(.plain)
    .accessibilityIdentifier(id)
  }

  private func shiftMonth(_ delta: Int) {
    if let next = calendar.date(byAdding: .month, value: delta, to: displayedMonth) {
      displayedMonth = next
    }
  }

  private func monthCells() -> [Date?] {
    let comps = calendar.dateComponents([.year, .month], from: displayedMonth)
    guard let firstOfMonth = calendar.date(from: comps),
          let range = calendar.range(of: .day, in: .month, for: firstOfMonth) else { return [] }
    let firstWeekday = calendar.component(.weekday, from: firstOfMonth)
    let leadingBlanks = (firstWeekday - calendar.firstWeekday + 7) % 7
    var cells: [Date?] = Array(repeating: nil, count: leadingBlanks)
    for day in range {
      if let date = calendar.date(from: DateComponents(year: comps.year, month: comps.month, day: day)) {
        cells.append(date)
      }
    }
    return cells
  }
}

// MARK: - Member switcher sheet

@MainActor
enum TodayMemberSheetPresenter {
  static func present(
    members: [WorkspaceMember],
    selectedUserId: String,
    accountUserId: String,
    from controller: UIViewController,
    onSelect: @escaping (String) -> Void
  ) {
    let sheet = TodayMemberSheetController(
      members: members,
      selectedUserId: selectedUserId,
      accountUserId: accountUserId
    ) { picked in
      controller.dismiss(animated: true) {
        onSelect(picked)
      }
    }
    let nav = UINavigationController(rootViewController: sheet)
    if let presentation = nav.sheetPresentationController {
      presentation.detents = [.medium(), .large()]
      presentation.prefersGrabberVisible = true
    }
    controller.present(nav, animated: true)
  }
}

@MainActor
private final class TodayMemberSheetController: UITableViewController {
  private let members: [WorkspaceMember]
  private let selectedUserId: String
  private let accountUserId: String
  private let onSelect: (String) -> Void

  init(
    members: [WorkspaceMember],
    selectedUserId: String,
    accountUserId: String,
    onSelect: @escaping (String) -> Void
  ) {
    self.members = members
    self.selectedUserId = selectedUserId
    self.accountUserId = accountUserId
    self.onSelect = onSelect
    super.init(style: .insetGrouped)
    title = String(localized: "today.member.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.accessibilityIdentifier = "today-member-sheet"
    tableView.backgroundColor = TodayPalette.background
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "MemberCell")
    navigationItem.rightBarButtonItem = UIBarButtonItem(
      systemItem: .close,
      primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) }
    )
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    members.count
  }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "MemberCell", for: indexPath)
    let member = members[indexPath.row]
    var config = UIListContentConfiguration.subtitleCell()
    config.text = member.name.isEmpty ? member.id : member.name
    if member.id == accountUserId {
      config.secondaryText = String(localized: "today.member.you", bundle: .lody)
    }
    config.image = UIImage(systemName: "person.crop.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 22))
    config.imageProperties.tintColor = TodayPalette.accent
    cell.contentConfiguration = config
    cell.tintColor = TodayPalette.accent
    cell.accessoryType = member.id == selectedUserId ? .checkmark : .none
    cell.accessibilityIdentifier = "today-member-row-\(member.id)"
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    onSelect(members[indexPath.row].id)
  }
}

// MARK: - Convert to Task modal (reuses CreateSessionHostController with breadcrumb + include-parent toggle)

@MainActor
final class TodayConvertTaskController: UIViewController {
  private let breadcrumbText: String
  private let plainPrompt: String
  private let promptWithAncestors: String?
  private let hostParams: CreateSessionHostParams
  private let onCreatedSession: @MainActor (String) async throws -> Void

  private let headerContainer = UIView()
  private let breadcrumbLabel = UILabel()
  private let includeParentRow = UIStackView()
  private let includeParentSwitch = UISwitch()
  private let embedContainer = UIView()
  private var embeddedHost: CreateSessionHostController?
  private var includeParent = true
  private var userEditedPrompt = false

  init(
    breadcrumbText: String,
    plainPrompt: String,
    promptWithAncestors: String?,
    hostParams: CreateSessionHostParams,
    onCreatedSession: @escaping @MainActor (String) async throws -> Void
  ) {
    self.breadcrumbText = breadcrumbText
    self.plainPrompt = plainPrompt
    self.promptWithAncestors = promptWithAncestors
    self.hostParams = hostParams
    self.onCreatedSession = onCreatedSession
    self.includeParent = promptWithAncestors != nil
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "today.action.convertToTask", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = TodayPalette.background
    view.accessibilityIdentifier = "today-convert-task-sheet"

    headerContainer.backgroundColor = TodayPalette.elevatedSurface
    headerContainer.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(headerContainer)

    breadcrumbLabel.text = breadcrumbText
    breadcrumbLabel.font = .dynamic(of: 12, weight: .medium)
    breadcrumbLabel.textColor = TodayPalette.secondaryLabel
    breadcrumbLabel.lineBreakMode = .byTruncatingMiddle
    breadcrumbLabel.translatesAutoresizingMaskIntoConstraints = false

    let headerStack = UIStackView(arrangedSubviews: [breadcrumbLabel])
    headerStack.axis = .vertical
    headerStack.spacing = 8
    headerStack.translatesAutoresizingMaskIntoConstraints = false
    headerContainer.addSubview(headerStack)

    if promptWithAncestors != nil {
      let toggleLabel = UILabel()
      toggleLabel.text = String(localized: "today.convert.includeParents", bundle: .lody)
      toggleLabel.font = .dynamic(of: 14)
      toggleLabel.textColor = TodayPalette.label

      includeParentSwitch.isOn = includeParent
      includeParentSwitch.onTintColor = TodayPalette.accent
      includeParentSwitch.accessibilityIdentifier = "today-convert-include-parents"
      includeParentSwitch.addAction(UIAction { [weak self] _ in
        guard let self, !self.userEditedPrompt else { return }
        self.includeParent = self.includeParentSwitch.isOn
        self.mountCreateHost(initialPrompt: self.currentPrompt)
      }, for: .valueChanged)

      includeParentRow.axis = .horizontal
      includeParentRow.alignment = .center
      includeParentRow.addArrangedSubview(toggleLabel)
      includeParentRow.addArrangedSubview(UIView())
      includeParentRow.addArrangedSubview(includeParentSwitch)
      headerStack.addArrangedSubview(includeParentRow)
    }

    let separator = UIView()
    separator.backgroundColor = TodayPalette.separator
    separator.translatesAutoresizingMaskIntoConstraints = false
    headerContainer.addSubview(separator)

    embedContainer.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(embedContainer)

    NSLayoutConstraint.activate([
      headerContainer.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
      headerContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      headerContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),

      headerStack.topAnchor.constraint(equalTo: headerContainer.topAnchor, constant: 10),
      headerStack.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor, constant: -10),
      headerStack.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor, constant: 16),
      headerStack.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor, constant: -16),

      separator.leadingAnchor.constraint(equalTo: headerContainer.leadingAnchor),
      separator.trailingAnchor.constraint(equalTo: headerContainer.trailingAnchor),
      separator.bottomAnchor.constraint(equalTo: headerContainer.bottomAnchor),
      separator.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),

      embedContainer.topAnchor.constraint(equalTo: headerContainer.bottomAnchor),
      embedContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      embedContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      embedContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    mountCreateHost(initialPrompt: currentPrompt)
  }

  private var currentPrompt: String {
    if includeParent, let promptWithAncestors {
      return promptWithAncestors
    }
    return plainPrompt
  }

  private func mountCreateHost(initialPrompt: String) {
    if let existing = embeddedHost {
      existing.willMove(toParent: nil)
      existing.view.removeFromSuperview()
      existing.removeFromParent()
    }
    var params = hostParams
    params.initialText = initialPrompt
    params.relay = false
    params.pushed = false
    let host = CreateSessionHostController(params: params)
    host.onCreated = { [weak self] created in
      guard let self, let session = created["session"] as? [String: Any], let id = session["id"] as? String else { return }
      try await self.onCreatedSession(id)
    }
    addChild(host)
    host.view.frame = embedContainer.bounds
    host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    embedContainer.addSubview(host.view)
    host.didMove(toParent: self)
    embeddedHost = host
  }
}
