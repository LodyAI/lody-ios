import LodyCore
import UIKit

/// Level 3B: Project default MCP server toggles with compact inheritance pill (Custom / Machine / Workspace)
/// and optimistic toggle with rollback on failure.
@MainActor
final class ProjectDefaultMcpController: LodyFormController {
  private let target: ProjectSettingsTarget
  private let workspaceId: String
  private let userId: String
  private let service: ProjectSettingsService
  private let onUpdated: @MainActor (RuntimeContract.ProjectDefaultMcpState) -> Void

  private var state: RuntimeContract.ProjectDefaultMcpState?
  private var loading = false
  private var saving = false
  private var failed = false
  private var loadTask: Task<Void, Never>?

  private let statusBar = UIStackView()
  private let sourcePill = LodyFormPill()
  private let lockPill = LodyFormPill()
  private let listStack = UIStackView()
  private let spinner = UIActivityIndicatorView(style: .medium)

  init(
    target: ProjectSettingsTarget,
    workspaceId: String,
    userId: String,
    initialState: RuntimeContract.ProjectDefaultMcpState? = nil,
    service: ProjectSettingsService = .live,
    onUpdated: @escaping @MainActor (RuntimeContract.ProjectDefaultMcpState) -> Void = { _ in }
  ) {
    self.target = target
    self.workspaceId = workspaceId
    self.userId = userId
    self.state = initialState
    self.service = service
    self.onUpdated = onUpdated
    super.init(nibName: nil, bundle: nil)
    title = ProjectVisibilitySections.text("defaultMcp")
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    loadTask?.cancel()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    stack.spacing = 12

    statusBar.axis = .horizontal
    statusBar.alignment = .center
    statusBar.spacing = 8
    statusBar.addArrangedSubview(sourcePill)
    statusBar.addArrangedSubview(lockPill)
    statusBar.addArrangedSubview(UIView())
    stack.addArrangedSubview(LodyFormGroup.inset(statusBar))

    spinner.hidesWhenStopped = true
    stack.addArrangedSubview(spinner)

    listStack.axis = .vertical
    listStack.spacing = LodyDesign.Rail.groupGap
    stack.addArrangedSubview(listStack)

    render()
    load()
  }

  private func load() {
    loading = state == nil
    failed = false
    render()
    loadTask?.cancel()
    loadTask = Task { [weak self, service, target, workspaceId, userId] in
      do {
        let params: RuntimeContract.ProjectSettingsParams
        switch target {
        case .local(let item):
          params = .getDefaultMcp(RuntimeContract.ProjectSettingsParamsGetDefaultMcp(
            workspaceId: workspaceId,
            userId: userId,
            projectKind: .local,
            machineId: item.machineId,
            localProjectId: item.localProjectId,
            repoFullName: nil
          ))
        case .github(let repo):
          params = .getDefaultMcp(RuntimeContract.ProjectSettingsParamsGetDefaultMcp(
            workspaceId: workspaceId,
            userId: userId,
            projectKind: .github,
            machineId: nil,
            localProjectId: nil,
            repoFullName: repo.repoFullName
          ))
        }
        let result = try await service.call(params)
        guard let self, !Task.isCancelled else { return }
        if case .defaultMcp(let payload) = result {
          self.state = payload.state
          self.onUpdated(payload.state)
        }
        self.loading = false
        self.failed = false
        self.render()
      } catch {
        guard let self, !Task.isCancelled else { return }
        self.loading = false
        self.failed = self.state == nil
        self.render()
      }
    }
  }

  private func toggle(serverId: String, enabled: Bool) {
    guard var current = state, current.canManage, !saving else { return }
    let previous = current
    var nextIds = current.selectedIds.filter { $0 != serverId }
    if enabled { nextIds.append(serverId) }
    current.selectedIds = nextIds
    current.customized = true
    state = current
    saving = true
    render()

    Task { [weak self, service, target, workspaceId, userId] in
      do {
        let params: RuntimeContract.ProjectSettingsParams
        switch target {
        case .local(let item):
          params = .setDefaultMcp(RuntimeContract.ProjectSettingsParamsSetDefaultMcp(
            workspaceId: workspaceId,
            userId: userId,
            projectKind: .local,
            machineId: item.machineId,
            localProjectId: item.localProjectId,
            repoFullName: nil,
            serverIds: nextIds
          ))
        case .github(let repo):
          params = .setDefaultMcp(RuntimeContract.ProjectSettingsParamsSetDefaultMcp(
            workspaceId: workspaceId,
            userId: userId,
            projectKind: .github,
            machineId: nil,
            localProjectId: nil,
            repoFullName: repo.repoFullName,
            serverIds: nextIds
          ))
        }
        let result = try await service.call(params)
        guard let self else { return }
        self.saving = false
        if case .defaultMcp(let payload) = result {
          self.state = payload.state
          self.onUpdated(payload.state)
        }
        self.render()
      } catch {
        guard let self else { return }
        self.saving = false
        self.state = previous
        LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("mcpSaveFailed"), kind: .error)
        self.render()
      }
    }
  }

  private func render() {
    if loading { spinner.startAnimating() } else { spinner.stopAnimating() }
    listStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

    guard let current = state else {
      sourcePill.update(text: nil)
      lockPill.update(text: nil)
      if failed {
        let retryRow = LodyFormValueRow(
          id: "mcp-retry",
          title: String(localized: "common.retry", bundle: .lody),
          symbol: "arrow.clockwise"
        )
        retryRow.update(chevron: false)
        retryRow.addAction(UIAction { [weak self] _ in self?.load() }, for: .touchUpInside)
        listStack.addArrangedSubview(LodyFormGroup(retryRow))
      }
      return
    }

    if current.customized {
      sourcePill.update(
        text: ProjectVisibilitySections.text("mcpScopeCustom"),
        symbol: "slider.horizontal.3",
        tone: .neutral
      )
    } else if current.inheritingMachineDefault {
      sourcePill.update(
        text: ProjectVisibilitySections.text("mcpScopeMachine"),
        symbol: "desktopcomputer",
        tone: .neutral
      )
    } else {
      sourcePill.update(
        text: ProjectVisibilitySections.text("mcpScopeWorkspace"),
        symbol: "building.2",
        tone: .neutral
      )
    }

    if !current.canManage {
      lockPill.update(
        text: ProjectVisibilitySections.text("readOnly"),
        symbol: "lock",
        tone: .neutral
      )
    } else {
      lockPill.update(text: nil)
    }

    if current.servers.isEmpty {
      let empty = LodyFormBadgeRow(
        id: "mcp-empty",
        title: ProjectVisibilitySections.text("mcpEmpty"),
        symbol: "puzzlepiece.extension"
      )
      empty.update(badge: "")
      listStack.addArrangedSubview(LodyFormGroup(empty))
      return
    }

    let selected = Set(current.selectedIds)
    let rows: [UIView] = current.servers.map { server in
      ProjectMcpServerRow(
        server: server,
        isOn: selected.contains(server.id),
        enabled: current.canManage && !saving
      ) { [weak self] isOn in
        self?.toggle(serverId: server.id, enabled: isOn)
      }
    }
    listStack.addArrangedSubview(LodyFormGroup(rows: rows))
  }
}

@MainActor
private final class ProjectMcpServerRow: UIView {
  private let toggle = UISwitch()
  private let onChange: (Bool) -> Void

  init(
    server: RuntimeContract.ProjectDefaultMcpServer,
    isOn: Bool,
    enabled: Bool,
    onChange: @escaping (Bool) -> Void
  ) {
    self.onChange = onChange
    super.init(frame: .zero)

    let icon = UIImageView(image: UIImage(systemName: server.transport == .http ? "globe" : "terminal"))
    icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
    icon.tintColor = server.configured ? .lodySecondary : .lodyTertiary
    icon.contentMode = .scaleAspectFit
    icon.setContentHuggingPriority(.required, for: .horizontal)

    let nameLabel = UILabel()
    nameLabel.text = server.name
    nameLabel.font = .dynamic(of: 15)
    nameLabel.textColor = enabled ? .lodyInk : .lodySecondary
    nameLabel.numberOfLines = 1

    let detailLabel = UILabel()
    if !server.configured {
      detailLabel.text = ProjectVisibilitySections.text("mcpUnconfigured")
      detailLabel.textColor = .lodyTertiary
      detailLabel.font = .dynamic(of: 12.5)
    } else if let summary = server.connectionSummary, !summary.isEmpty {
      detailLabel.text = summary
      detailLabel.textColor = .lodySecondary
      detailLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
    } else if let desc = server.description, !desc.isEmpty {
      detailLabel.text = desc
      detailLabel.textColor = .lodySecondary
      detailLabel.font = .dynamic(of: 12.5)
    } else {
      detailLabel.isHidden = true
    }
    detailLabel.numberOfLines = 1
    detailLabel.lineBreakMode = .byTruncatingMiddle

    let textStack = UIStackView(arrangedSubviews: [nameLabel, detailLabel])
    textStack.axis = .vertical
    textStack.spacing = 2
    textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

    toggle.isOn = isOn
    toggle.isEnabled = enabled
    toggle.accessibilityIdentifier = "project-mcp:\(server.id)"
    toggle.accessibilityLabel = server.name
    toggle.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.onChange(self.toggle.isOn)
    }, for: .valueChanged)

    let row = UIStackView(arrangedSubviews: [icon, textStack, toggle])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 12
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(greaterThanOrEqualToConstant: 54),
      icon.widthAnchor.constraint(equalToConstant: 22),
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LodyFormGroup.margin),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LodyFormGroup.margin),
      row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }
}
