import LodyCore
import LodyDesignSystem
import UIKit

/// Level 2: Hero-led, icon-first project configuration page pushed from Settings › Projects.
/// Complex surfaces (Worktree scripts, Default MCP, Conversation Sync) push focused Level 3 pages.
@MainActor
final class ProjectDetailController: LodyFormController {
  private var target: ProjectSettingsTarget
  private let workspaceId: String
  private let userId: String
  private let liveVisibility: Bool
  private let service: ProjectSettingsService
  private let onVisibilityChanged: @MainActor (VisibilitySnapshot) -> Void
  private let onGithubUpdated: @MainActor (VisibilitySnapshot) -> Void
  private let onDeleted: @MainActor () -> Void
  /// The list owns the write, so it outlives this page and both pages show the same name.
  private let onRename: @MainActor (ProjectSettingsTarget.LocalProjectTarget, String) -> Void

  private lazy var moreItem: UIBarButtonItem = {
    let rename = UIAction(title: String(localized: "session.action.rename", bundle: .lody), image: UIImage(systemName: "pencil")) {
      [weak self] _ in self?.openRename()
    }
    rename.accessibilityIdentifier = "project-rename"
    let item = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: UIMenu(children: [rename]))
    item.accessibilityLabel = String(localized: "common.more", bundle: .lody)
    item.accessibilityIdentifier = "project-more"
    return item
  }()

  private let headerCard = ProjectDetailHeaderCard()
  private let shareSwitchRow = ProjectShareToggleRow()
  private let shareBadgeRow = LodyFormBadgeRow(
    id: "project-share-badge",
    title: ProjectVisibilitySections.text("shareTeam"),
    symbol: "person.2"
  )
  private let worktreeRow = LodyFormValueRow(
    id: "project-worktree",
    title: ProjectVisibilitySections.text("worktree"),
    symbol: "terminal"
  )
  private let mcpRow = LodyFormValueRow(
    id: "project-default-mcp",
    title: ProjectVisibilitySections.text("defaultMcp"),
    symbol: "puzzlepiece.extension"
  )
  private let historyRow = LodyFormValueRow(
    id: "project-history-sync",
    title: ProjectVisibilitySections.text("conversationSync"),
    symbol: "arrow.triangle.2.circlepath"
  )
  private let deleteRow = LodyFormValueRow(
    id: "project-delete",
    title: ProjectVisibilitySections.text("delete"),
    symbol: "trash",
    destructive: true
  )

  private var shareGroup: LodyFormGroup?
  private var deleteGroup: LodyFormGroup?
  private var sharingBusy = false
  private var deleting = false
  private var mcpState: RuntimeContract.ProjectDefaultMcpState?
  private var historyProviders: [RuntimeContract.ProjectHistoryProviderState]?
  private var worktreeSetupConfigured = false
  private var worktreeCleanupConfigured = false
  private var prefetchTask: Task<Void, Never>?

  init(
    target: ProjectSettingsTarget,
    workspaceId: String,
    userId: String,
    liveVisibility: Bool,
    service: ProjectSettingsService = .live,
    onVisibilityChanged: @escaping @MainActor (VisibilitySnapshot) -> Void = { _ in },
    onGithubUpdated: @escaping @MainActor (VisibilitySnapshot) -> Void = { _ in },
    onDeleted: @escaping @MainActor () -> Void = {},
    onRename: @escaping @MainActor (ProjectSettingsTarget.LocalProjectTarget, String) -> Void = { _, _ in }
  ) {
    self.target = target
    self.workspaceId = workspaceId
    self.userId = userId
    self.liveVisibility = liveVisibility
    self.service = service
    self.onVisibilityChanged = onVisibilityChanged
    self.onGithubUpdated = onGithubUpdated
    self.onDeleted = onDeleted
    self.onRename = onRename
    super.init(nibName: nil, bundle: nil)
    title = target.title
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    prefetchTask?.cancel()
  }

  override func viewDidLoad() {
    super.viewDidLoad()

    headerCard.onCopyLocation = { [weak self] in
      guard let self, !self.target.location.isEmpty else { return }
      UIPasteboard.general.string = self.target.location
      LodyToastOverlay.shared.show(message: String(localized: "native.chat.copied", bundle: .lody), kind: .neutral)
    }
    stack.addArrangedSubview(headerCard)

    if case .local = target {
      shareSwitchRow.onToggle = { [weak self] shared in self?.toggleShare(shared) }
      let group = LodyFormGroup(rows: [shareSwitchRow, shareBadgeRow])
      shareGroup = group
      stack.addArrangedSubview(group)
    }

    worktreeRow.addAction(UIAction { [weak self] _ in self?.openWorktree() }, for: .touchUpInside)
    mcpRow.addAction(UIAction { [weak self] _ in self?.openDefaultMcp() }, for: .touchUpInside)
    historyRow.addAction(UIAction { [weak self] _ in self?.openHistorySync() }, for: .touchUpInside)

    var configRows: [UIView] = [worktreeRow, mcpRow]
    if target.isLocal { configRows.append(historyRow) }
    stack.addArrangedSubview(LodyFormGroup(rows: configRows))

    if case .local(let item) = target, item.canManageResources {
      deleteRow.update(chevron: false)
      deleteRow.addAction(UIAction { [weak self] _ in self?.confirmDelete() }, for: .touchUpInside)
      let group = LodyFormGroup(deleteRow)
      deleteGroup = group
      stack.addArrangedSubview(group)
    }

    seedGithubWorktreeFlags()
    render()
    prefetchSummaries()
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    guard case .local(let item) = target, item.canRename else { return }
    header?.rightBarButtonItems = [moreItem]
  }

  private func openRename() {
    guard case .local(let item) = target, item.canRename, !deleting else { return }
    ProjectDisplayName.edit(current: item.name, rootPath: item.rootPath, from: self) { [weak self] name in
      self?.onRename(item, name)
    }
  }

  /// The catalog id of the local project shown here.
  var localProjectId: String? {
    guard case .local(let item) = target else { return nil }
    return "\(item.machineId):local:\(item.localProjectId)"
  }

  /// Shows a name the list is saving, or the one it went back to.
  func show(name: String) {
    guard case .local(var item) = target, item.name != name else { return }
    item.name = name
    target = .local(item)
    title = name
    header?.title = name
    if isViewLoaded { render() }
  }

  private func seedGithubWorktreeFlags() {
    guard case .github(let repo) = target else { return }
    worktreeSetupConfigured = !(repo.worktreeSetup?.isEmpty ?? true)
    worktreeCleanupConfigured = !(repo.worktreeCleanup?.isEmpty ?? true)
  }

  private func prefetchSummaries() {
    guard !workspaceId.isEmpty else { return }
    prefetchTask?.cancel()
    prefetchTask = Task { [weak self, service, target, workspaceId, userId] in
      // Non-blocking lightweight reads so Level 2 rows show live badges without blocking navigation.
      let mcpParams: RuntimeContract.ProjectSettingsParams
      switch target {
      case .local(let item):
        mcpParams = .getDefaultMcp(RuntimeContract.ProjectSettingsParamsGetDefaultMcp(
          workspaceId: workspaceId,
          userId: userId,
          projectKind: .local,
          machineId: item.machineId,
          localProjectId: item.localProjectId,
          repoFullName: nil
        ))
      case .github(let repo):
        mcpParams = .getDefaultMcp(RuntimeContract.ProjectSettingsParamsGetDefaultMcp(
          workspaceId: workspaceId,
          userId: userId,
          projectKind: .github,
          machineId: nil,
          localProjectId: nil,
          repoFullName: repo.repoFullName
        ))
      }
      if let result = try? await service.call(mcpParams), case .defaultMcp(let payload) = result {
        guard let self, !Task.isCancelled else { return }
        self.mcpState = payload.state
        self.render()
      }
      if case .local(let item) = target {
        let histParams = RuntimeContract.ProjectSettingsParams.getHistory(
          RuntimeContract.ProjectSettingsParamsGetHistory(
            workspaceId: workspaceId,
            userId: userId,
            machineId: item.machineId,
            localProjectId: item.localProjectId
          )
        )
        if let result = try? await service.call(histParams), case .history(let payload) = result {
          guard let self, !Task.isCancelled else { return }
          self.historyProviders = payload.providers
          self.render()
        }
      }
    }
  }

  private func render() {
    headerCard.update(target: target)

    if case .local(let item) = target {
      if let row = item.visibilityRow, item.owned {
        LodyFormGroup.setRow(shareSwitchRow, hidden: false)
        LodyFormGroup.setRow(shareBadgeRow, hidden: true)
        shareSwitchRow.update(
          isOn: row.sharedWithTeam,
          enabled: liveVisibility && !sharingBusy && !deleting,
          busy: sharingBusy
        )
      } else {
        LodyFormGroup.setRow(shareSwitchRow, hidden: true)
        LodyFormGroup.setRow(shareBadgeRow, hidden: false)
        if let row = item.visibilityRow {
          let label = ProjectVisibilitySections.text(row.sharedWithTeam ? "sharedValue" : "private")
          shareBadgeRow.update(
            badge: label,
            badgeSymbol: ProjectVisibilitySections.symbol(row.sharedWithTeam),
            tone: .neutral
          )
        } else {
          shareBadgeRow.update(
            badge: ProjectVisibilitySections.text("unknownShort"),
            badgeSymbol: "questionmark.circle",
            tone: .neutral
          )
        }
      }
      shareGroup?.isHidden = false
    }

    // Worktree badge
    if worktreeSetupConfigured || worktreeCleanupConfigured {
      let count = (worktreeSetupConfigured ? 1 : 0) + (worktreeCleanupConfigured ? 1 : 0)
      worktreeRow.update(badge: "\(count)", badgeSymbol: "checkmark", badgeTone: .neutral)
    } else if case .local(let item) = target, item.machineStatus == "offline" {
      worktreeRow.update(badge: nil, badgeSymbol: "wifi.slash", badgeTone: .neutral)
    } else {
      worktreeRow.update()
    }

    // Default MCP badge
    if let mcpState {
      let count = mcpState.selectedIds.count
      let badge = count > 0 ? "\(count)" : nil
      mcpRow.update(badge: badge, badgeSymbol: mcpState.customized ? "slider.horizontal.3" : nil, badgeTone: .neutral)
    } else {
      mcpRow.update()
    }

    // History sync badge
    if let providers = historyProviders {
      let sessions = providers.flatMap(\.sessions)
      let conflicts = sessions.filter { $0.status == .syncConflict }.count
      let available = sessions.filter { $0.status == .available }.count
      if conflicts > 0 {
        historyRow.update(badge: "\(conflicts)", badgeSymbol: "exclamationmark.triangle", badgeTone: .neutral)
      } else if available > 0 {
        historyRow.update(badge: "\(available)", badgeTone: .neutral)
      } else {
        historyRow.update()
      }
    } else {
      historyRow.update()
    }

    deleteRow.isEnabled = !deleting
  }

  private func toggleShare(_ shared: Bool) {
    guard case .local(var item) = target, let row = item.visibilityRow, item.owned, liveVisibility, !sharingBusy else { return }
    let previous = row.sharedWithTeam
    sharingBusy = true
    item.visibilityRow?.sharedWithTeam = shared
    target = .local(item)
    render()
    Task { [weak self, service, workspaceId, userId] in
      do {
        let next = try await service.visibility(.set(workspaceId, row: row, shared: shared), userId)
        guard let self else { return }
        self.sharingBusy = false
        if case .local(var updated) = self.target {
          if let fresh = next.rows.first(where: { $0.machineId == row.machineId && $0.localProjectId == row.localProjectId }) {
            updated.visibilityRow = fresh
          } else {
            updated.visibilityRow?.sharedWithTeam = shared
          }
          self.target = .local(updated)
        }
        self.onVisibilityChanged(next)
        self.render()
      } catch {
        guard let self else { return }
        self.sharingBusy = false
        if case .local(var reverted) = self.target {
          reverted.visibilityRow?.sharedWithTeam = previous
          self.target = .local(reverted)
        }
        LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("shareFailed"), kind: .error)
        self.render()
      }
    }
  }

  private func openWorktree() {
    let controller = ProjectWorktreeController(
      target: target,
      workspaceId: workspaceId,
      userId: userId,
      service: service,
      onLocalScriptsChanged: { [weak self] setup, cleanup in
        guard let self else { return }
        self.worktreeSetupConfigured = !setup.isEmpty
        self.worktreeCleanupConfigured = !cleanup.isEmpty
        self.render()
      },
      onGithubUpdated: { [weak self] snapshot in
        guard let self else { return }
        if case .github(let current) = self.target,
           let fresh = snapshot.githubRepos?.first(where: { $0.repoFullName == current.repoFullName }) {
          self.target = .github(fresh)
          self.seedGithubWorktreeFlags()
        }
        self.onGithubUpdated(snapshot)
        self.render()
      }
    )
    LodyShell.shared.pushNative(controller, title: ProjectVisibilitySections.text("worktree"), from: self)
  }

  private func openDefaultMcp() {
    let controller = ProjectDefaultMcpController(
      target: target,
      workspaceId: workspaceId,
      userId: userId,
      initialState: mcpState,
      service: service
    ) { [weak self] next in
      guard let self else { return }
      self.mcpState = next
      self.render()
    }
    LodyShell.shared.pushNative(controller, title: ProjectVisibilitySections.text("defaultMcp"), from: self)
  }

  private func openHistorySync() {
    guard case .local(let item) = target else { return }
    let controller = ProjectHistorySyncController(
      machineId: item.machineId,
      machineName: item.machineName,
      machineOnline: item.machineStatus != "offline",
      localProjectId: item.localProjectId,
      workspaceId: workspaceId,
      userId: userId,
      initialProviders: historyProviders,
      service: service
    ) { [weak self] providers in
      guard let self else { return }
      self.historyProviders = providers
      self.render()
    }
    LodyShell.shared.pushNative(controller, title: ProjectVisibilitySections.text("conversationSync"), from: self)
  }

  private func confirmDelete() {
    guard case .local(let item) = target, item.canManageResources, !deleting else { return }
    let alert = UIAlertController(
      title: ProjectVisibilitySections.text("deleteConfirmTitle"),
      message: ProjectVisibilitySections.text("deleteConfirmMessage"),
      preferredStyle: .alert
    )
    alert.addAction(UIAlertAction(title: String(localized: "common.cancel", bundle: .lody), style: .cancel))
    alert.addAction(UIAlertAction(title: ProjectVisibilitySections.text("delete"), style: .destructive) { [weak self] _ in
      self?.performDelete(item)
    })
    present(alert, animated: true)
  }

  private func performDelete(_ item: ProjectSettingsTarget.LocalProjectTarget) {
    deleting = true
    closeForm()
    Task { @MainActor [service, workspaceId, userId, onDeleted] in
      do {
        let params = RuntimeContract.ProjectSettingsParams.deleteLocalProject(
          RuntimeContract.ProjectSettingsParamsDeleteLocalProject(
            workspaceId: workspaceId,
            userId: userId,
            machineId: item.machineId,
            localProjectId: item.localProjectId,
            projectName: item.name.isEmpty ? nil : item.name,
            originalRootPath: item.rootPath.isEmpty ? nil : item.rootPath
          )
        )
        _ = try await service.call(params)
        LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("deleteRequested"), kind: .neutral)
        onDeleted()
      } catch {
        LodyToastOverlay.shared.show(message: ProjectVisibilitySections.text("deleteFailed"), kind: .error)
      }
    }
  }
}

// MARK: - Hero Card

@MainActor
private final class ProjectDetailHeaderCard: UIView {
  var onCopyLocation: (() -> Void)?

  private let iconBox = UIView()
  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let pathButton = UIButton(type: .system)
  private let pathLabel = UILabel()
  private let copyIcon = UIImageView(image: UIImage(systemName: "doc.on.doc"))
  private let metaStack = UIStackView()
  private let primaryPill = LodyFormPill()
  private let countPill = LodyFormPill()

  override init(frame: CGRect) {
    super.init(frame: frame)
    let card = UIView()
    card.backgroundColor = .secondarySystemGroupedBackground
    card.layer.cornerRadius = 14
    card.layer.cornerCurve = .continuous
    card.translatesAutoresizingMaskIntoConstraints = false
    addSubview(card)

    iconBox.backgroundColor = .tertiarySystemFill
    iconBox.layer.cornerRadius = 11
    iconBox.layer.cornerCurve = .continuous
    iconBox.clipsToBounds = true
    iconBox.translatesAutoresizingMaskIntoConstraints = false

    iconView.contentMode = .scaleAspectFit
    iconView.tintColor = .lodyInk
    iconView.translatesAutoresizingMaskIntoConstraints = false
    iconBox.addSubview(iconView)

    titleLabel.font = .dynamic(of: 17, weight: .semibold)
    titleLabel.textColor = .lodyInk
    titleLabel.numberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail

    pathLabel.font = .monospacedSystemFont(ofSize: 12.5, weight: .regular)
    pathLabel.textColor = .lodySecondary
    pathLabel.numberOfLines = 1
    pathLabel.lineBreakMode = .byTruncatingMiddle

    copyIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
    copyIcon.tintColor = .lodyTertiary
    copyIcon.setContentHuggingPriority(.required, for: .horizontal)
    copyIcon.setContentCompressionResistancePriority(.required, for: .horizontal)

    let pathRow = UIStackView(arrangedSubviews: [pathLabel, copyIcon])
    pathRow.axis = .horizontal
    pathRow.alignment = .center
    pathRow.spacing = 6
    pathRow.isUserInteractionEnabled = false
    pathRow.translatesAutoresizingMaskIntoConstraints = false

    pathButton.addSubview(pathRow)
    pathButton.addAction(UIAction { [weak self] _ in self?.onCopyLocation?() }, for: .touchUpInside)
    NSLayoutConstraint.activate([
      pathRow.leadingAnchor.constraint(equalTo: pathButton.leadingAnchor),
      pathRow.trailingAnchor.constraint(lessThanOrEqualTo: pathButton.trailingAnchor),
      pathRow.topAnchor.constraint(equalTo: pathButton.topAnchor, constant: 2),
      pathRow.bottomAnchor.constraint(equalTo: pathButton.bottomAnchor, constant: -2),
    ])

    metaStack.axis = .horizontal
    metaStack.alignment = .center
    metaStack.spacing = 6
    metaStack.addArrangedSubview(primaryPill)
    metaStack.addArrangedSubview(countPill)
    metaStack.addArrangedSubview(UIView())

    let textStack = UIStackView(arrangedSubviews: [titleLabel, pathButton, metaStack])
    textStack.axis = .vertical
    textStack.spacing = 4
    textStack.setCustomSpacing(6, after: pathButton)

    let row = UIStackView(arrangedSubviews: [iconBox, textStack])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 12
    row.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(row)

    NSLayoutConstraint.activate([
      card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
      card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
      card.topAnchor.constraint(equalTo: topAnchor),
      card.bottomAnchor.constraint(equalTo: bottomAnchor),
      iconBox.widthAnchor.constraint(equalToConstant: 44),
      iconBox.heightAnchor.constraint(equalToConstant: 44),
      iconView.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
      iconView.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
      iconView.widthAnchor.constraint(equalToConstant: 24),
      iconView.heightAnchor.constraint(equalToConstant: 24),
      row.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
      row.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
      row.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
      row.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(target: ProjectSettingsTarget) {
    titleLabel.text = target.title
    let location = target.location
    pathLabel.text = location
    pathButton.isHidden = location.isEmpty

    switch target {
    case .local(let item):
      iconView.contentMode = .scaleAspectFit
      iconView.image = UIImage(systemName: "folder.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .medium))
      iconView.tintColor = .lodySecondary
      let symbol = item.machineStatus == "offline" ? "wifi.slash" : "desktopcomputer"
      primaryPill.update(text: item.machineName, symbol: symbol, tone: .neutral)
      if item.conversationCount > 0 {
        countPill.update(text: "\(item.conversationCount)", symbol: "bubble.left", tone: .neutral)
      } else {
        countPill.update(text: nil)
      }
    case .github(let repo):
      iconView.contentMode = .scaleAspectFill
      iconView.tintColor = .lodySecondary
      if let avatar = RepositoryImages.image(repo.repoFullName, ready: { [weak self] img in
        self?.iconView.image = img
      }) {
        iconView.image = avatar
      } else {
        iconView.image = UIImage(named: "lody.icon.github", in: .lody, compatibleWith: nil)
          ?? UIImage(systemName: "chevron.left.forwardslash.chevron.right")
      }
      primaryPill.update(
        text: ProjectVisibilitySections.text(repo.private ? "private" : "public"),
        symbol: repo.private ? "lock" : "globe",
        tone: .neutral
      )
      countPill.update(text: nil)
    }
  }
}

// MARK: - Share Toggle Row

@MainActor
private final class ProjectShareToggleRow: UIView {
  var onToggle: ((Bool) -> Void)?

  private let iconView = UIImageView()
  private let titleLabel = UILabel()
  private let spinner = UIActivityIndicatorView(style: .medium)
  private let toggle = UISwitch()

  override init(frame: CGRect) {
    super.init(frame: frame)
    iconView.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 16, weight: .regular)
    iconView.contentMode = .scaleAspectFit
    iconView.setContentHuggingPriority(.required, for: .horizontal)

    titleLabel.text = ProjectVisibilitySections.text("shareTeam")
    titleLabel.font = .dynamic(of: 15)
    titleLabel.textColor = .lodyInk

    spinner.hidesWhenStopped = true
    spinner.transform = CGAffineTransform(scaleX: 0.78, y: 0.78)

    toggle.accessibilityIdentifier = "project-share-toggle"
    toggle.accessibilityLabel = titleLabel.text
    toggle.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.onToggle?(self.toggle.isOn)
    }, for: .valueChanged)

    let row = UIStackView(arrangedSubviews: [iconView, titleLabel, UIView(), spinner, toggle])
    row.axis = .horizontal
    row.alignment = .center
    row.spacing = 10
    row.translatesAutoresizingMaskIntoConstraints = false
    addSubview(row)

    NSLayoutConstraint.activate([
      heightAnchor.constraint(greaterThanOrEqualToConstant: 52),
      iconView.widthAnchor.constraint(equalToConstant: 22),
      row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: LodyFormGroup.margin),
      row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -LodyFormGroup.margin),
      row.topAnchor.constraint(equalTo: topAnchor, constant: 10),
      row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(isOn: Bool, enabled: Bool, busy: Bool) {
    if toggle.isOn != isOn { toggle.setOn(isOn, animated: true) }
    toggle.isEnabled = enabled
    iconView.image = UIImage(systemName: isOn ? "person.2" : "lock")
    iconView.tintColor = .lodySecondary
    if busy { spinner.startAnimating() } else { spinner.stopAnimating() }
  }
}
