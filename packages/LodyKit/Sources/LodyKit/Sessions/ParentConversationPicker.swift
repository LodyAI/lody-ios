import LodyDesignSystem
import UIKit

/// Set / Change parent conversation…: a searchable list of the conversations the runtime allows as
/// the new parent (`parentConversationCandidates`, desktop's cycle-free filter). Picking one closes
/// the sheet and hands the id back; the runtime validates the write again.
@MainActor
final class ParentConversationPicker: UITableViewController, UISearchResultsUpdating {
  /// Candidate conversations, most recently active first; nil while loading.
  var candidates: [SessionItem]? {
    didSet { reload() }
  }
  var failed = false {
    didSet { reload() }
  }
  private let current: String?
  private let pick: (String) -> Void
  private var term = ""
  private var shown: [SessionItem] = []
  private let search = UISearchController(searchResultsController: nil)

  init(current: String?, pick: @escaping (String) -> Void) {
    self.current = current
    self.pick = pick
    super.init(style: .insetGrouped)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    title = String(localized: "session.parent.title", bundle: .lody)
    view.backgroundColor = LodyUIColor.bgBase
    tableView.backgroundColor = LodyUIColor.bgBase
    tableView.register(UITableViewCell.self, forCellReuseIdentifier: "cell")
    tableView.accessibilityIdentifier = "parent-conversation-picker"
    search.searchResultsUpdater = self
    search.obscuresBackgroundDuringPresentation = false
    search.searchBar.placeholder = String(localized: "session.parent.search", bundle: .lody)
    navigationItem.searchController = search
    navigationItem.hidesSearchBarWhenScrolling = false
    navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .cancel, primaryAction: UIAction { [weak self] _ in
      self?.closePicker()
    })
    reload()
  }

  func updateSearchResults(for searchController: UISearchController) {
    term = (searchController.searchBar.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    reload()
  }

  private func closePicker(completion: (() -> Void)? = nil) {
    // With search active, dismissing from the table closes only the search controller.
    // Dismiss the entire navigation sheet, including any search presentation above it.
    navigationController?.presentingViewController?.dismiss(animated: true, completion: completion)
  }

  private func reload() {
    let all = candidates ?? []
    shown = term.isEmpty ? all : all.filter { $0.title.lowercased().contains(term) }
    guard isViewLoaded else { return }
    let message: String?
    if failed {
      message = String(localized: "session.parent.failed", bundle: .lody)
    } else if candidates == nil {
      message = String(localized: "common.loading", bundle: .lody)
    } else if shown.isEmpty {
      message = String(localized: "session.parent.empty", bundle: .lody)
    } else {
      message = nil
    }
    if let message {
      let label = UILabel()
      label.text = message
      label.textAlignment = .center
      label.numberOfLines = 0
      label.font = .preferredFont(forTextStyle: .footnote)
      label.adjustsFontForContentSizeCategory = true
      label.textColor = .secondaryLabel
      tableView.backgroundView = label
    } else {
      tableView.backgroundView = nil
    }
    tableView.reloadData()
  }

  override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { shown.count }

  override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
    let cell = tableView.dequeueReusableCell(withIdentifier: "cell", for: indexPath)
    let session = shown[indexPath.row]
    var content = UIListContentConfiguration.subtitleCell()
    content.text = session.title
    content.secondaryText = session.branchName
    content.secondaryTextProperties.color = .secondaryLabel
    cell.contentConfiguration = content
    cell.accessoryType = session.id == current ? .checkmark : .none
    cell.accessibilityIdentifier = "parent-candidate:" + session.id
    return cell
  }

  override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
    let id = shown[indexPath.row].id
    tableView.deselectRow(at: indexPath, animated: true)
    guard id != current else {
      closePicker()
      return
    }
    closePicker { [pick] in pick(id) }
  }
}
