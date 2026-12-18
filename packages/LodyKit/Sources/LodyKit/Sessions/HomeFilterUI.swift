import LodyDesignSystem
import UIKit

// MARK: - Active Filter Bar (Merged Dimension Chips + One-Tap Clear)

@MainActor
final class HomeActiveFilterBar: UIView {
  static let height: CGFloat = 44

  struct DisplayModel: Equatable {
    var selectedOwners: [HomeOwnerCandidate] = []
    var selectedMachines: [HomeMachineCandidate] = []

    var isActive: Bool { !selectedOwners.isEmpty || !selectedMachines.isEmpty }
  }

  var onTapOwners: (() -> Void)?
  var onTapMachines: (() -> Void)?
  var onClearOwners: (() -> Void)?
  var onClearMachines: (() -> Void)?
  var onClearAll: (() -> Void)?

  private let scroll = UIScrollView()
  private let stack = UIStackView()
  private var lastModel = DisplayModel()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .clear
    accessibilityIdentifier = "home-active-filter-bar"

    scroll.showsHorizontalScrollIndicator = false
    scroll.alwaysBounceHorizontal = true
    scroll.contentInset = UIEdgeInsets(top: 0, left: LodyLayout.listEdgeX, bottom: 0, right: LodyLayout.listEdgeX)
    scroll.translatesAutoresizingMaskIntoConstraints = false
    addSubview(scroll)

    stack.axis = .horizontal
    stack.spacing = 8
    stack.alignment = .center
    stack.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(stack)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: Self.height),
      scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
      scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
      scroll.topAnchor.constraint(equalTo: topAnchor),
      scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
      stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
      stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func apply(_ model: DisplayModel) {
    guard model != lastModel else { return }
    lastModel = model

    for sub in stack.arrangedSubviews {
      stack.removeArrangedSubview(sub)
      sub.removeFromSuperview()
    }

    guard model.isActive else { return }

    if let firstOwner = model.selectedOwners.first {
      let title: String
      if model.selectedOwners.count == 1 {
        title = firstOwner.name
      } else {
        title = String.localizedStringWithFormat(
          String(localized: "home.filter.chip.more", bundle: .lody),
          firstOwner.name,
          model.selectedOwners.count - 1
        )
      }
      let chip = HomeFilterDimensionChip(
        leading: .owner(initial: firstOwner.initial, image: firstOwner.image),
        title: title,
        identifier: "home-filter-chip-owners",
        clearAccessibilityLabel: String(localized: "home.filter.clearOwners", bundle: .lody),
        onTap: { [weak self] in self?.onTapOwners?() },
        onClear: { [weak self] in self?.onClearOwners?() }
      )
      stack.addArrangedSubview(chip)
    }

    if let firstMachine = model.selectedMachines.first {
      let title: String
      if model.selectedMachines.count == 1 {
        title = firstMachine.name
      } else {
        title = String.localizedStringWithFormat(
          String(localized: "home.filter.chip.more", bundle: .lody),
          firstMachine.name,
          model.selectedMachines.count - 1
        )
      }
      let chip = HomeFilterDimensionChip(
        leading: .machine(online: firstMachine.online, symbol: firstMachine.symbol),
        title: title,
        identifier: "home-filter-chip-machines",
        clearAccessibilityLabel: String(localized: "home.filter.clearMachines", bundle: .lody),
        onTap: { [weak self] in self?.onTapMachines?() },
        onClear: { [weak self] in self?.onClearMachines?() }
      )
      stack.addArrangedSubview(chip)
    }

    var clearConfig = UIButton.Configuration.plain()
    clearConfig.title = String(localized: "home.filter.clear", bundle: .lody)
    clearConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
      var out = incoming
      out.font = LodyTextStyle.label.uiFont
      return out
    }
    clearConfig.baseForegroundColor = LodyUIColor.textSecondary
    clearConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 6, bottom: 10, trailing: 6)
    let clearButton = UIButton(configuration: clearConfig)
    clearButton.accessibilityIdentifier = "home-filter-clear-all"
    clearButton.accessibilityLabel = String(localized: "home.filter.clearAll", bundle: .lody)
    clearButton.addAction(UIAction { [weak self] _ in self?.onClearAll?() }, for: .primaryActionTriggered)
    NSLayoutConstraint.activate([clearButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44)])
    stack.addArrangedSubview(clearButton)
  }
}

@MainActor
private final class HomeFilterDimensionChip: UIView {
  enum Leading {
    case machine(online: Bool?, symbol: String)
    case owner(initial: String, image: String?)
  }

  private let pill = UIView()

  init(
    leading: Leading,
    title: String,
    identifier: String,
    clearAccessibilityLabel: String,
    onTap: @escaping () -> Void,
    onClear: @escaping () -> Void
  ) {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false

    pill.backgroundColor = LodyUIColor.accentSubtle
    pill.lodySetCorners(.capsule())
    pill.layer.borderWidth = 0.75
    pill.translatesAutoresizingMaskIntoConstraints = false
    addSubview(pill)
    updateBorderColor()

    let row = UIStackView()
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 6
    row.isUserInteractionEnabled = false
    row.translatesAutoresizingMaskIntoConstraints = false
    pill.addSubview(row)

    switch leading {
    case .machine(let online, let symbol):
      if let online {
        let dot = UIView()
        dot.backgroundColor = online ? LodyUIColor.successDefault : LodyUIColor.iconTertiary
        dot.layer.cornerRadius = 3.25
        dot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
          dot.widthAnchor.constraint(equalToConstant: 6.5),
          dot.heightAnchor.constraint(equalToConstant: 6.5),
        ])
        row.addArrangedSubview(dot)
      } else {
        let icon = UIImageView(image: UIImage(
          systemName: symbol,
          withConfiguration: UIImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        ))
        icon.tintColor = LodyUIColor.accentOnSubtle
        icon.contentMode = .scaleAspectFit
        row.addArrangedSubview(icon)
      }

    case .owner(let initial, let image):
      row.addArrangedSubview(HomeFilterAvatarView(initial: initial, image: image, size: 17, accent: true))
    }

    let label = UILabel()
    label.text = title
    label.font = LodyTextStyle.label.uiFont
    label.adjustsFontForContentSizeCategory = true
    label.textColor = LodyUIColor.accentOnSubtle
    row.addArrangedSubview(label)

    let tapButton = UIButton(type: .system)
    tapButton.translatesAutoresizingMaskIntoConstraints = false
    tapButton.accessibilityIdentifier = identifier
    tapButton.accessibilityLabel = title
    tapButton.addAction(UIAction { _ in onTap() }, for: .primaryActionTriggered)
    addSubview(tapButton)

    var closeConfig = UIButton.Configuration.plain()
    closeConfig.image = UIImage(
      systemName: "xmark",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 9.5, weight: .bold)
    )
    closeConfig.baseForegroundColor = LodyUIColor.accentOnSubtle
    closeConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 6, bottom: 10, trailing: 10)
    let closeBtn = UIButton(configuration: closeConfig)
    closeBtn.translatesAutoresizingMaskIntoConstraints = false
    closeBtn.accessibilityIdentifier = identifier + "-clear"
    closeBtn.accessibilityLabel = clearAccessibilityLabel
    closeBtn.addAction(UIAction { _ in onClear() }, for: .primaryActionTriggered)
    addSubview(closeBtn)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 44),
      pill.leadingAnchor.constraint(equalTo: leadingAnchor),
      pill.trailingAnchor.constraint(equalTo: trailingAnchor),
      pill.centerYAnchor.constraint(equalTo: centerYAnchor),
      pill.heightAnchor.constraint(equalToConstant: 30),

      row.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 10),
      row.centerYAnchor.constraint(equalTo: pill.centerYAnchor),

      closeBtn.leadingAnchor.constraint(equalTo: row.trailingAnchor),
      closeBtn.trailingAnchor.constraint(equalTo: trailingAnchor),
      closeBtn.topAnchor.constraint(equalTo: topAnchor),
      closeBtn.bottomAnchor.constraint(equalTo: bottomAnchor),
      closeBtn.widthAnchor.constraint(greaterThanOrEqualToConstant: 28),

      tapButton.leadingAnchor.constraint(equalTo: leadingAnchor),
      tapButton.trailingAnchor.constraint(equalTo: closeBtn.leadingAnchor),
      tapButton.topAnchor.constraint(equalTo: topAnchor),
      tapButton.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])

    lodyObserveTraitChanges([.userInterfaceStyle]) { (view: HomeFilterDimensionChip, _: UITraitCollection) in
      view.updateBorderColor()
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func updateBorderColor() {
    pill.layer.borderColor = LodyUIColor.accentDefault
      .resolvedColor(with: traitCollection)
      .withAlphaComponent(0.28)
      .cgColor
  }
}

// MARK: - Unified Filter Sheet (Machines | Owners)

@MainActor
final class HomeFilterSheetController: UIViewController {
  struct Snapshot: Equatable {
    var workspaceKey: String
    var scope: HomeScope
    var machines: [HomeMachineCandidate]
    var owners: [HomeOwnerCandidate]
    var selectedMachineIds: [String]
    var selectedOwnerIds: [String]
    var presenceLive: Bool

    var showsMachines: Bool { machines.count > 1 }
    var showsOwners: Bool { owners.count > 1 }
    var hasActiveFilters: Bool { !selectedMachineIds.isEmpty || !selectedOwnerIds.isEmpty }
  }

  private var snapshot: Snapshot
  private var pickerTab: HomeFilterTab
  private let onToggleMachine: (String) -> Void
  private let onToggleOwner: (String) -> Void
  private let onSelectScope: (HomeScope) -> Void
  private let onResetAll: () -> Void

  private let segment = UISegmentedControl(items: ["", ""])
  private let searchField = HomeFilterSearchField()
  private let tableView = UITableView(frame: .zero, style: .insetGrouped)
  private let emptyLabel = UILabel()
  private var query = ""

  init(
    snapshot: Snapshot,
    initialTab: HomeFilterTab,
    onToggleMachine: @escaping (String) -> Void,
    onToggleOwner: @escaping (String) -> Void,
    onSelectScope: @escaping (HomeScope) -> Void,
    onResetAll: @escaping () -> Void
  ) {
    self.snapshot = snapshot
    if initialTab == .machines && !snapshot.showsMachines && snapshot.showsOwners {
      pickerTab = .owners
    } else if initialTab == .owners && !snapshot.showsOwners && snapshot.showsMachines {
      pickerTab = .machines
    } else {
      pickerTab = initialTab
    }
    self.onToggleMachine = onToggleMachine
    self.onToggleOwner = onToggleOwner
    self.onSelectScope = onSelectScope
    self.onResetAll = onResetAll
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(_ next: Snapshot) {
    guard next != snapshot else { return }
    snapshot = next
    if pickerTab == .machines && !snapshot.showsMachines && snapshot.showsOwners {
      pickerTab = .owners
    } else if pickerTab == .owners && !snapshot.showsOwners && snapshot.showsMachines {
      pickerTab = .machines
    }
    guard isViewLoaded else { return }
    applyHeader()
    tableView.reloadData()
    updateEmptyState()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = LodyUIColor.bgGrouped
    view.accessibilityIdentifier = "home-filter-sheet"

    segment.accessibilityIdentifier = "home-filter-segment"
    segment.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.pickerTab = HomeFilterTab(rawValue: self.segment.selectedSegmentIndex) ?? .machines
      self.query = ""
      self.searchField.text = ""
      self.applyHeader()
      self.tableView.reloadData()
      self.updateEmptyState()
    }, for: .valueChanged)

    searchField.onChange = { [weak self] text in
      self?.query = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      self?.tableView.reloadData()
      self?.updateEmptyState()
    }

    let headerStack = UIStackView(arrangedSubviews: [segment, searchField])
    headerStack.axis = .vertical
    headerStack.spacing = 10
    headerStack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(headerStack)

    tableView.backgroundColor = .clear
    tableView.delegate = self
    tableView.dataSource = self
    tableView.keyboardDismissMode = .onDrag
    tableView.sectionHeaderTopPadding = 10
    tableView.accessibilityIdentifier = "home-filter-table"
    tableView.register(HomeFilterOptionCell.self, forCellReuseIdentifier: "opt")
    tableView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(tableView)

    emptyLabel.font = LodyTextStyle.footnote.uiFont
    emptyLabel.adjustsFontForContentSizeCategory = true
    emptyLabel.textColor = LodyUIColor.textSecondary
    emptyLabel.textAlignment = .center
    emptyLabel.numberOfLines = 0

    NSLayoutConstraint.activate([
      headerStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 6),
      headerStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
      headerStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),

      tableView.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 4),
      tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])

    applyHeader()
    updateEmptyState()
  }

  private func applyHeader() {
    let showSegment = snapshot.showsMachines && snapshot.showsOwners
    segment.isHidden = !showSegment
    if showSegment {
      title = String(localized: "home.filter.title", bundle: .lody)
      let machinesTitle = snapshot.selectedMachineIds.isEmpty
        ? String(localized: "home.filter.machines", bundle: .lody)
        : String.localizedStringWithFormat(
          String(localized: "home.filter.machinesCount", bundle: .lody),
          snapshot.selectedMachineIds.count
        )
      let ownersTitle = snapshot.selectedOwnerIds.isEmpty
        ? String(localized: "home.filter.owners", bundle: .lody)
        : String.localizedStringWithFormat(
          String(localized: "home.filter.ownersCount", bundle: .lody),
          snapshot.selectedOwnerIds.count
        )
      segment.setTitle(machinesTitle, forSegmentAt: 0)
      segment.setTitle(ownersTitle, forSegmentAt: 1)
      segment.selectedSegmentIndex = pickerTab.rawValue
    } else if snapshot.showsMachines {
      title = String(localized: "home.filter.machines", bundle: .lody)
    } else {
      title = String(localized: "home.filter.owners", bundle: .lody)
    }

    searchField.placeholder = pickerTab == .machines
      ? String(localized: "home.filter.searchMachines", bundle: .lody)
      : String(localized: "home.filter.searchOwners", bundle: .lody)

    let reset = UIBarButtonItem(
      title: String(localized: "home.filter.reset", bundle: .lody),
      primaryAction: UIAction { [weak self] _ in self?.onResetAll() }
    )
    reset.isEnabled = snapshot.hasActiveFilters
    reset.accessibilityIdentifier = "home-filter-reset"
    navigationItem.leftBarButtonItem = reset

    let done = UIBarButtonItem(
      title: String(localized: "common.done", bundle: .lody),
      primaryAction: UIAction { [weak self] _ in self?.dismiss(animated: true) }
    )
    done.tintColor = LodyUIColor.textPrimary
    done.accessibilityIdentifier = "home-filter-done"
    navigationItem.rightBarButtonItem = done
  }

  private func updateEmptyState() {
    guard !query.isEmpty else {
      tableView.backgroundView = nil
      return
    }
    let isEmpty: Bool
    if pickerTab == .machines {
      isEmpty = filteredOnlineMachines().isEmpty && filteredOfflineMachines().isEmpty
    } else {
      isEmpty = filteredOwners().isEmpty
    }
    if isEmpty {
      emptyLabel.text = String(localized: "home.filter.noMatch", bundle: .lody)
      tableView.backgroundView = emptyLabel
    } else {
      tableView.backgroundView = nil
    }
  }

  private func filteredOnlineMachines() -> [HomeMachineCandidate] {
    let base: [HomeMachineCandidate]
    if snapshot.presenceLive {
      base = snapshot.machines.filter { $0.online == true }
    } else {
      base = snapshot.machines
    }
    guard !query.isEmpty else { return base }
    return base.filter { $0.name.lowercased().contains(query) }
  }

  private func filteredOfflineMachines() -> [HomeMachineCandidate] {
    guard snapshot.presenceLive else { return [] }
    let base = snapshot.machines.filter { $0.online == false }
    guard !query.isEmpty else { return base }
    return base.filter { $0.name.lowercased().contains(query) }
  }

  private func filteredOwners() -> [HomeOwnerCandidate] {
    guard !query.isEmpty else { return snapshot.owners }
    return snapshot.owners.filter { $0.name.lowercased().contains(query) }
  }

  private enum MachineSection {
    case online([HomeMachineCandidate])
    case offline([HomeMachineCandidate])
    case all([HomeMachineCandidate])
  }

  private func machineSections() -> [MachineSection] {
    if !snapshot.presenceLive {
      let all = filteredOnlineMachines()
      return all.isEmpty ? [] : [.all(all)]
    }
    var result: [MachineSection] = []
    let online = filteredOnlineMachines()
    let offline = filteredOfflineMachines()
    if !online.isEmpty { result.append(.online(online)) }
    if !offline.isEmpty { result.append(.offline(offline)) }
    return result
  }
}

extension HomeFilterSheetController: UITableViewDataSource, UITableViewDelegate {
  func numberOfSections(in tableView: UITableView) -> Int {
    if pickerTab == .machines {
      return machineSections().count
    }
    let owners = filteredOwners()
    if !query.isEmpty { return owners.isEmpty ? 0 : 1 }
    return owners.isEmpty ? 1 : 2
  }

  func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
    if pickerTab == .machines {
      let sections = machineSections()
      guard section < sections.count else { return nil }
      switch sections[section] {
      case .online: return String(localized: "home.filter.section.online", bundle: .lody)
      case .offline: return String(localized: "home.filter.section.offline", bundle: .lody)
      case .all: return String(localized: "home.filter.machines", bundle: .lody)
      }
    }
    if !query.isEmpty {
      return String(localized: "home.filter.section.people", bundle: .lody)
    }
    return section == 0
      ? String(localized: "home.view.scope", bundle: .lody)
      : String(localized: "home.filter.section.people", bundle: .lody)
  }

  func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
    if pickerTab == .machines && snapshot.presenceLive && query.isEmpty {
      let sections = machineSections()
      if section == sections.count - 1 {
        return String(localized: "home.filter.offlineFootnote", bundle: .lody)
      }
    }
    return nil
  }

  func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
    if pickerTab == .machines {
      let sections = machineSections()
      guard section < sections.count else { return 0 }
      switch sections[section] {
      case .online(let items), .offline(let items), .all(let items): return items.count
      }
    }
    if !query.isEmpty { return filteredOwners().count }
    return section == 0 ? 2 : filteredOwners().count
  }

  func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "opt", for: indexPath) as! HomeFilterOptionCell
    if pickerTab == .machines {
      let sections = machineSections()
      let item: HomeMachineCandidate
      switch sections[indexPath.section] {
      case .online(let items), .offline(let items), .all(let items):
        item = items[indexPath.row]
      }
      cell.configureMachine(item, selected: snapshot.selectedMachineIds.contains(item.id))
      return cell
    }
    if query.isEmpty && indexPath.section == 0 {
      let isMine = indexPath.row == 0
      let selected = snapshot.selectedOwnerIds.isEmpty && (isMine ? snapshot.scope == .mine : snapshot.scope == .team)
      let titleKey = isMine ? "home.scope.mine" : "home.scope.team"
      cell.configureScope(
        title: String(localized: String.LocalizationValue(titleKey), bundle: .lody),
        symbol: isMine ? "person" : "person.2",
        selected: selected,
        identifier: isMine ? "home-filter-scope-mine" : "home-filter-scope-team"
      )
      return cell
    }
    let owner = filteredOwners()[indexPath.row]
    cell.configureOwner(owner, selected: snapshot.selectedOwnerIds.contains(owner.id))
    return cell
  }

  func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    tableView.deselectRow(at: indexPath, animated: true)
    if pickerTab == .machines {
      let sections = machineSections()
      let item: HomeMachineCandidate
      switch sections[indexPath.section] {
      case .online(let items), .offline(let items), .all(let items):
        item = items[indexPath.row]
      }
      onToggleMachine(item.id)
      return
    }
    if query.isEmpty && indexPath.section == 0 {
      onSelectScope(indexPath.row == 0 ? .mine : .team)
      return
    }
    let owner = filteredOwners()[indexPath.row]
    onToggleOwner(owner.id)
  }
}

// MARK: - Shared Sheet Subviews

@MainActor
private final class HomeFilterSearchField: UIView {
  var onChange: ((String) -> Void)?
  var placeholder: String = "" {
    didSet {
      textField.attributedPlaceholder = NSAttributedString(
        string: placeholder,
        attributes: [.foregroundColor: LodyUIColor.textPlaceholder]
      )
    }
  }
  var text: String {
    get { textField.text ?? "" }
    set { textField.text = newValue }
  }

  private let iconView = UIImageView()
  private let textField = UITextField()

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = LodyUIColor.bgSunken
    lodySetCorners(.fixed(12))

    iconView.image = UIImage(
      systemName: "magnifyingglass",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.5, weight: .medium)
    )
    iconView.tintColor = LodyUIColor.iconSecondary
    iconView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(iconView)

    textField.font = LodyTextStyle.callout.uiFont
    textField.adjustsFontForContentSizeCategory = true
    textField.textColor = LodyUIColor.textPrimary
    textField.clearButtonMode = .whileEditing
    textField.returnKeyType = .search
    textField.autocorrectionType = .no
    textField.accessibilityIdentifier = "home-filter-search"
    textField.translatesAutoresizingMaskIntoConstraints = false
    textField.addAction(UIAction { [weak self] _ in
      self?.onChange?(self?.textField.text ?? "")
    }, for: .editingChanged)
    addSubview(textField)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(equalToConstant: 38),
      iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
      iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: 16),

      textField.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
      textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
      textField.topAnchor.constraint(equalTo: topAnchor),
      textField.bottomAnchor.constraint(equalTo: bottomAnchor),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}

@MainActor
private final class HomeFilterOptionCell: UITableViewCell {
  private let leadingStack = UIStackView()
  private let titleLabel = UILabel()
  private let countLabel = UILabel()
  private let checkView = UIImageView()

  override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
    super.init(style: style, reuseIdentifier: reuseIdentifier)
    backgroundColor = LodyUIColor.bgRaised
    selectionStyle = .default

    leadingStack.axis = .horizontal
    leadingStack.alignment = .center
    leadingStack.spacing = 8
    leadingStack.translatesAutoresizingMaskIntoConstraints = false

    titleLabel.font = LodyTextStyle.body.uiFont
    titleLabel.adjustsFontForContentSizeCategory = true
    titleLabel.textColor = LodyUIColor.textPrimary
    titleLabel.lineBreakMode = .byTruncatingTail
    titleLabel.translatesAutoresizingMaskIntoConstraints = false

    countLabel.font = LodyTextStyle.footnote.uiFont
    countLabel.adjustsFontForContentSizeCategory = true
    countLabel.textColor = LodyUIColor.textTertiary
    countLabel.translatesAutoresizingMaskIntoConstraints = false
    countLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
    countLabel.setContentHuggingPriority(.required, for: .horizontal)

    checkView.image = UIImage(
      systemName: "checkmark",
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 13.5, weight: .semibold)
    )
    checkView.tintColor = LodyUIColor.accentFg
    checkView.translatesAutoresizingMaskIntoConstraints = false

    contentView.addSubview(leadingStack)
    contentView.addSubview(titleLabel)
    contentView.addSubview(countLabel)
    contentView.addSubview(checkView)

    NSLayoutConstraint.activate([
      contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 48),

      leadingStack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
      leadingStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),

      titleLabel.leadingAnchor.constraint(equalTo: leadingStack.trailingAnchor, constant: 10),
      titleLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: countLabel.leadingAnchor, constant: -8),

      countLabel.trailingAnchor.constraint(equalTo: checkView.leadingAnchor, constant: -10),
      countLabel.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),

      checkView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
      checkView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
      checkView.widthAnchor.constraint(equalToConstant: 16),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private func clearLeading() {
    for sub in leadingStack.arrangedSubviews {
      leadingStack.removeArrangedSubview(sub)
      sub.removeFromSuperview()
    }
  }

  func configureMachine(_ machine: HomeMachineCandidate, selected: Bool) {
    clearLeading()
    if let online = machine.online {
      let dot = UIView()
      dot.backgroundColor = online ? LodyUIColor.successDefault : LodyUIColor.iconTertiary
      dot.layer.cornerRadius = 3.5
      dot.translatesAutoresizingMaskIntoConstraints = false
      NSLayoutConstraint.activate([
        dot.widthAnchor.constraint(equalToConstant: 7),
        dot.heightAnchor.constraint(equalToConstant: 7),
      ])
      leadingStack.addArrangedSubview(dot)
    }

    let icon = UIImageView(image: UIImage(
      systemName: machine.symbol,
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
    ))
    let isOffline = machine.online == false
    icon.tintColor = isOffline ? LodyUIColor.iconTertiary : LodyUIColor.iconPrimary
    icon.contentMode = .scaleAspectFit
    icon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 20)])
    leadingStack.addArrangedSubview(icon)

    titleLabel.text = machine.name
    titleLabel.textColor = isOffline ? LodyUIColor.textSecondary : LodyUIColor.textPrimary
    countLabel.text = String.localizedStringWithFormat(
      String(localized: "home.filter.chatCount", bundle: .lody),
      machine.sessionCount
    )
    countLabel.isHidden = false
    checkView.alpha = selected ? 1 : 0
    accessibilityIdentifier = "home-filter-machine:" + machine.id
    accessibilityTraits = selected ? [.button, .selected] : .button
  }

  func configureOwner(_ owner: HomeOwnerCandidate, selected: Bool) {
    clearLeading()
    leadingStack.addArrangedSubview(HomeFilterAvatarView(initial: owner.initial, image: owner.image, size: 26, accent: selected))
    titleLabel.text = owner.isMe
      ? String.localizedStringWithFormat(String(localized: "home.filter.youFormat", bundle: .lody), owner.name)
      : owner.name
    titleLabel.textColor = LodyUIColor.textPrimary
    countLabel.text = String.localizedStringWithFormat(
      String(localized: "home.filter.chatCount", bundle: .lody),
      owner.sessionCount
    )
    countLabel.isHidden = false
    checkView.alpha = selected ? 1 : 0
    accessibilityIdentifier = "home-filter-owner:" + owner.id
    accessibilityTraits = selected ? [.button, .selected] : .button
  }

  func configureScope(title: String, symbol: String, selected: Bool, identifier: String) {
    clearLeading()
    let icon = UIImageView(image: UIImage(
      systemName: symbol,
      withConfiguration: UIImage.SymbolConfiguration(pointSize: 16, weight: .medium)
    ))
    icon.tintColor = LodyUIColor.iconPrimary
    icon.contentMode = .scaleAspectFit
    icon.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 24)])
    leadingStack.addArrangedSubview(icon)

    titleLabel.text = title
    titleLabel.textColor = LodyUIColor.textPrimary
    countLabel.isHidden = true
    checkView.alpha = selected ? 1 : 0
    accessibilityIdentifier = identifier
    accessibilityTraits = selected ? [.button, .selected] : .button
  }
}

/// Circular owner avatar supporting cached remote photos (`LodyListPhoto`) with a monogram fallback.
@MainActor
private final class HomeFilterAvatarView: UIView {
  private let imageView = UIImageView()
  private let initialLabel = UILabel()
  private var boundURL: URL?

  init(initial: String, image: String?, size: CGFloat, accent: Bool) {
    super.init(frame: .zero)
    translatesAutoresizingMaskIntoConstraints = false
    clipsToBounds = true
    layer.cornerRadius = size / 2
    backgroundColor = accent ? LodyUIColor.accentDefault.withAlphaComponent(0.22) : LodyUIColor.fillSelected

    imageView.contentMode = .scaleAspectFill
    imageView.isHidden = true
    imageView.translatesAutoresizingMaskIntoConstraints = false
    addSubview(imageView)

    initialLabel.text = initial
    initialLabel.font = UIFont.systemFont(ofSize: max(10, size * 0.5), weight: .semibold)
    initialLabel.textColor = accent ? LodyUIColor.accentOnSubtle : LodyUIColor.textSecondary
    initialLabel.textAlignment = .center
    initialLabel.translatesAutoresizingMaskIntoConstraints = false
    addSubview(initialLabel)

    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: size),
      heightAnchor.constraint(equalToConstant: size),
      imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
      imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
      imageView.topAnchor.constraint(equalTo: topAnchor),
      imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
      initialLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
      initialLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])

    if let image, !image.isEmpty, let url = LodyListPhoto.url(image) {
      boundURL = url
      if let loaded = LodyListPhoto.image(for: url, ready: { [weak self] loaded in
        guard let self, self.boundURL == url else { return }
        self.imageView.image = loaded
        self.imageView.isHidden = false
        self.initialLabel.isHidden = true
      }) {
        imageView.image = loaded
        imageView.isHidden = false
        initialLabel.isHidden = true
      }
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}
