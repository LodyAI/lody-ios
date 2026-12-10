import LodyDesignSystem
import UIKit

/// Level 2A (Add flow): Searchable, grouped provider type picker matching Web's creation catalog
/// (Built-in / ACP Providers / Custom; Presets omitted per Web #4058).
@MainActor
final class AgentProviderTypePickerController: UIViewController {
  private let list = LodyGroupedList(frame: .zero)
  private let options: [AgentProviderCatalogItem]
  private let onSelect: @MainActor (AgentProviderCatalogItem) -> Void
  private var query = ""

  init(options: [AgentProviderCatalogItem], onSelect: @escaping @MainActor (AgentProviderCatalogItem) -> Void) {
    self.options = options.filter { $0.presetId == nil && !($0.cliType == "builtin" && $0.agentType == "sorbet") }
    self.onSelect = onSelect
    super.init(nibName: nil, bundle: nil)
    title = AgentProviderSections.text("chooseType")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    SettingsPage.host(list, in: self) { [weak self] name, body in
      self?.handle(name, body)
    }
    list.setSearchPlaceholder(AgentProviderSections.text("searchPlaceholder"))
    render()
  }

  private func handle(_ name: String, _ body: [String: Any]) {
    if name == "searchChange" {
      query = (body["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      render()
      return
    }
    guard name == "rowPress", let id = body["id"] as? String,
          let option = options.first(where: { "type:\($0.id)" == id }) else { return }
    onSelect(option)
  }

  private func render() {
    let filtered: [AgentProviderCatalogItem]
    if query.isEmpty {
      filtered = options
    } else {
      let needle = query.lowercased()
      filtered = options.filter {
        $0.name.lowercased().contains(needle) || $0.agentType.lowercased().contains(needle)
      }
    }

    let builtins = filtered.filter { $0.cliType == "builtin" }
    let registry = filtered.filter { $0.cliType == "registry" }
    let custom = filtered.filter { $0.cliType == "custom" }

    var sections: [LodyListSection] = []
    if !builtins.isEmpty { sections.append(makeSection(id: "builtin", header: AgentProviderSections.text("groupBuiltin"), items: builtins)) }
    if !registry.isEmpty { sections.append(makeSection(id: "registry", header: AgentProviderSections.text("groupRegistry"), items: registry)) }
    if !custom.isEmpty { sections.append(makeSection(id: "custom", header: AgentProviderSections.text("groupCustom"), items: custom)) }

    list.setPlaceholder(sections.isEmpty ? AgentProviderSections.text("noMatchingTypes") : "")
    list.setSections(sections, animated: false)
  }

  private func makeSection(id: String, header: String, items: [AgentProviderCatalogItem]) -> LodyListSection {
    var section = LodyListSection()
    section.id = id
    section.header = header
    section.rows = items.map { item in
      var row = LodyListRow()
      row.id = "type:\(item.id)"
      row.title = item.name
      row.image = item.cliType == "custom" ? "terminal" : "sparkles"
      row.imageAsset = LodyAgentIcon.asset(cliType: item.cliType, agentType: item.agentType) ?? ""
      row.action = true
      row.disclosure = true
      row.navigates = true
      return row
    }
    return section
  }
}
