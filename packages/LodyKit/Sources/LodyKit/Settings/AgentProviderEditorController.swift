import LodyCore
import LodyDesignSystem
import UIKit

struct AgentProviderFields: Encodable, Sendable {
  var name: String
  var prompt: String
  var cliType: String
  var agentType: String
  var command: String
  var args: [String]
  var detailRevision: String?
  var description: String?
  var envPatch: [String: String?]?
  var runtimeOverrides: ProviderJSON?
  var titleGeneration: ProviderJSON?
  var codexAuth: ProviderJSON?
  var accountProfile: ProviderJSON?
  var profileSharedAssets: Bool?
  var presetId: String?
  var presetModeId: String?
  var presetEndpoint: String?
}

/// Level 2B: Clean, icon-led provider configuration screen pushed onto the Settings navigation stack.
/// Short text values use direct inline inputs; deeper settings push focused Level 3 subpages.
@MainActor
final class AgentProviderEditorController: LodyFormController {
  var saved: ((AgentProviderSnapshot) -> Void)?
  var willSave: ((AgentProviderItem) -> Void)?
  var saveFailed: (() -> Void)?
  var deleteRequested: ((AgentProviderItem) -> Void)?
  /// Target view controller to pop back to after creating a new provider (skips the Level 2A type picker).
  weak var returnTarget: UIViewController?

  private let draft: AgentProviderDraft
  private let scope: SettingsActor
  private let scopeKey: String
  private let service: AgentProviderService
  private let details: ProviderDetailService

  private let headerCard = AgentProviderHeaderCard()
  private let nameField = LodyFormInlineFieldRow(
    id: "provider-name",
    title: AgentProviderSections.text("name"),
    symbol: "tag",
    placeholder: AgentProviderSections.text("namePlaceholder"),
    limit: 200
  )
  private let commandField = LodyFormInlineFieldRow(
    id: "provider-command",
    title: AgentProviderSections.text("command"),
    symbol: "terminal",
    placeholder: "npx -y my-acp-agent --flag",
    limit: 4096,
    monospace: true
  )

  // Connection & Account controls
  private let presetModeSegment = LodyFormSegmentedRow(
    id: "provider-credential-mode",
    title: AgentProviderSections.text("mode"),
    symbol: "slider.horizontal.3"
  )
  private let deepSeekModeSegment = LodyFormSegmentedRow(
    id: "provider-deepseek-mode",
    title: AgentProviderSections.text("endpoint"),
    symbol: "globe"
  )
  private let codexModeSegment = LodyFormSegmentedRow(
    id: "provider-codex-mode",
    title: AgentProviderSections.text("credentials"),
    symbol: "key"
  )
  private let accountModeSegment = LodyFormSegmentedRow(
    id: "provider-account-mode",
    title: AgentProviderSections.agentText("accountMode.label"),
    symbol: "person.crop.circle"
  )
  /// The account an existing provider was created with; it cannot change.
  private let codexLockedRow = LodyFormBadgeRow(
    id: "provider-codex-locked",
    title: AgentProviderSections.agentText("accountMode.label"),
    symbol: "key"
  )
  private let accountNotice = LodyFormGroup.caption(size: 13.5)
  private lazy var accountNoticeRow = LodyFormGroup.inset(accountNotice, top: 10, bottom: 10)
  private lazy var sharedAssetsToggle = LodyFormToggle(
    id: "provider-shared-assets",
    title: AgentProviderSections.agentText("profileSharedAssets.label"),
    symbol: "doc.on.doc",
    isOn: draft.sharedAssets
  )
  private var sharedAssetsGroup: LodyFormGroup?
  private let apiKeyField = LodyFormInlineFieldRow(
    id: "provider-credential",
    title: AgentProviderSections.text("apiKey"),
    symbol: "key.fill",
    placeholder: "••••••••",
    limit: 32000,
    monospace: true,
    secure: true
  )
  private let endpointChoiceButton = UIButton.lodyFormPicker("provider-endpoint-choice")
  private lazy var endpointChoiceRow = LodyFormRow(
    label: AgentProviderSections.text("endpoint"),
    content: endpointChoiceButton,
    picker: true
  )
  private let endpointField = LodyFormInlineFieldRow(
    id: "provider-endpoint",
    title: AgentProviderSections.text("endpointURL"),
    symbol: "link",
    placeholder: "https://",
    limit: 2048,
    monospace: true,
    url: true
  )
  private let signInRow = LodyFormValueRow(
    id: "provider-sign-in",
    title: AgentProviderSections.text("account"),
    symbol: "person.badge.key"
  )

  // Level 3 navigation rows
  private let titleGenRow = LodyFormValueRow(
    id: "provider-title-generation",
    title: AgentProviderSections.text("titleGeneration"),
    symbol: "sparkles"
  )
  private let promptRow = LodyFormValueRow(
    id: "provider-custom-prompt",
    title: AgentProviderSections.text("customPrompt"),
    symbol: "text.alignleft"
  )
  private let envRow = LodyFormValueRow(
    id: "provider-environment",
    title: AgentProviderSections.text("environment"),
    symbol: "slider.horizontal.3"
  )
  private let deleteRow = LodyFormValueRow(
    id: "provider-delete",
    title: AgentProviderSections.text("delete"),
    symbol: "trash",
    destructive: true
  )

  private var commandGroup: LodyFormGroup?
  private var accountGroup: LodyFormGroup?
  private var deleteGroup: LodyFormGroup?
  private let errorNotice = LodyFormGroup.caption(color: .systemRed, size: 13.5)
  private var errorContainer: UIView?

  private var saving = false
  private var invalid = false
  private var uncertain = false
  private var failureMessage = AgentProviderSections.text("writeFailed")
  private var draftObserverID: UUID?
  private var refreshObserver: NSObjectProtocol?
  private var detailRetryTask: Task<Void, Never>?
  /// When the machine last read this provider's models and modes; a successful refresh moves it on.
  private var capabilitiesReadAt: Double?
  private var modelListReadAt: Double?

  private lazy var saveItem = Self.barButton(
    symbol: "checkmark",
    label: RemoteSettingsSections.remote("save"),
    prominent: true
  ) { [weak self] in self?.save() }

  init(
    machine: AgentProviderMachine,
    item: AgentProviderItem?,
    catalog: [AgentProviderCatalogItem],
    selectedOption: AgentProviderCatalogItem? = nil,
    scope: SettingsActor,
    service: @escaping AgentProviderService,
    details: ProviderDetailService = .cloud,
    presets: [ProviderPreset] = [],
    sameTypeCount: Int = 0
  ) {
    self.scope = scope
    self.scopeKey = scope.key
    self.service = service
    self.details = details
    let resolved: AgentProviderCatalogItem?
    if let selectedOption {
      resolved = selectedOption
    } else if let item {
      resolved = catalog.first { $0.cliType == item.cliType && $0.agentType == item.agentType && $0.presetId == nil }
        ?? AgentProviderCatalogItem(
          id: item.agentType,
          name: RemoteSettingsSections.agentName(item.agentType),
          cliType: item.cliType,
          agentType: item.agentType
        )
    } else {
      resolved = catalog.first
    }
    self.draft = AgentProviderDraft(machine: machine, item: item, selected: resolved, presets: presets, sameTypeCount: sameTypeCount)
    self.capabilitiesReadAt = item?.capabilitiesReadAt
    self.modelListReadAt = item?.modelListReadAt
    super.init(nibName: nil, bundle: nil)
    title = item?.name.isEmpty == false ? item?.name : (resolved?.name ?? AgentProviderSections.text("provider"))
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    detailRetryTask?.cancel()
    if let draftObserverID { draft.removeObserver(draftObserverID) }
    if let refreshObserver { NotificationCenter.default.removeObserver(refreshObserver) }
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    scope.watch(self) { [weak self] in
      guard let self else { return }
      self.invalid = self.scope.key != self.scopeKey
      if self.invalid { self.draft.clearSecrets() }
      self.render()
    }

    // Header card
    headerCard.onRefresh = { [weak self] in self?.refreshModels() }
    headerCard.onStatusTap = { [weak self] in
      guard let self else { return }
      if self.draft.authRequired && self.draft.supportsAuthentication { self.openSignIn() }
    }
    headerCard.onQuotaTap = { [weak self] in self?.openUsage() }
    stack.addArrangedSubview(headerCard)

    // Inline error container (hidden unless an error occurs)
    errorNotice.accessibilityIdentifier = "provider-editor-notice"
    let errBox = LodyFormGroup.inset(errorNotice)
    errBox.isHidden = true
    errorContainer = errBox
    stack.addArrangedSubview(errBox)

    // Group 1: Basics
    nameField.text = draft.name
    nameField.onChanged = { [weak self] value in
      guard let self else { return }
      self.draft.name = value
      self.render()
    }
    stack.addArrangedSubview(LodyFormGroup(nameField))

    // Group 1B: Custom Launch Command (Custom ACP only, single-line matching Web)
    commandField.text = draft.commandLine
    commandField.onChanged = { [weak self] value in
      guard let self else { return }
      self.draft.commandLine = value
      self.render()
    }
    let cmdGroup = LodyFormGroup(header: AgentProviderSections.text("custom"), commandField)
    commandGroup = cmdGroup
    stack.addArrangedSubview(cmdGroup)

    // Group 2: Connection & Account
    presetModeSegment.onSelect = { [weak self] id in
      guard let self else { return }
      self.draft.presetModeID = id
      self.draft.endpointValue = nil
      self.draft.credentialDraft = ""
      self.apiKeyField.text = ""
      self.draft.presetChanged = true
      self.render()
    }
    deepSeekModeSegment.onSelect = { [weak self] id in
      guard let self else { return }
      self.draft.deepSeekCustomEndpoint = (id == "custom")
      self.draft.deepSeekEndpointChanged = true
      if !self.draft.deepSeekCustomEndpoint {
        self.draft.endpointValue = AgentProviderDraft.deepSeekOfficialURL
      } else if self.draft.endpointValue == AgentProviderDraft.deepSeekOfficialURL {
        self.draft.endpointValue = ""
      }
      self.render()
    }
    codexModeSegment.onSelect = { [weak self] id in
      guard let self else { return }
      self.draft.accountSelection = id
      self.render()
    }
    accountModeSegment.onSelect = { [weak self] id in
      guard let self else { return }
      self.draft.accountSelection = id
      self.render()
    }
    apiKeyField.onChanged = { [weak self] value in
      guard let self else { return }
      self.draft.credentialDraft = value
      self.render()
    }
    endpointField.onChanged = { [weak self] value in
      guard let self else { return }
      if self.draft.showsCodex {
        self.draft.codexURL = value
      } else {
        self.draft.endpointValue = value
        if self.draft.isDeepSeek { self.draft.deepSeekEndpointChanged = true }
        else { self.draft.presetChanged = true }
      }
      self.render()
    }
    signInRow.addAction(UIAction { [weak self] _ in self?.openSignIn() }, for: .touchUpInside)
    let accGroup = LodyFormGroup(header: AgentProviderSections.text("account"), rows: [
      presetModeSegment,
      deepSeekModeSegment,
      codexModeSegment,
      accountModeSegment,
      codexLockedRow,
      accountNoticeRow,
      apiKeyField,
      endpointChoiceRow,
      endpointField,
      signInRow,
    ])
    accountGroup = accGroup
    stack.addArrangedSubview(accGroup)

    // Group 2B: what an isolated account shares with the host
    sharedAssetsToggle.toggle.onTintColor = .lodyAccent
    sharedAssetsToggle.toggle.addAction(UIAction { [weak self] _ in
      guard let self else { return }
      self.draft.sharedAssets = self.sharedAssetsToggle.toggle.isOn
      self.render()
    }, for: .valueChanged)
    let assetsGroup = LodyFormGroup(footer: AgentProviderSections.agentText("accountMode.complianceHint"), sharedAssetsToggle)
    sharedAssetsGroup = assetsGroup
    stack.addArrangedSubview(assetsGroup)

    // Group 3: Configuration (Level 3 subpages)
    titleGenRow.addAction(UIAction { [weak self] _ in self?.openTitleGen() }, for: .touchUpInside)
    promptRow.addAction(UIAction { [weak self] _ in self?.openPrompt() }, for: .touchUpInside)
    envRow.addAction(UIAction { [weak self] _ in self?.openEnvironment() }, for: .touchUpInside)
    stack.addArrangedSubview(LodyFormGroup(header: AgentProviderSections.text("configuration"), rows: [
      titleGenRow,
      promptRow,
      envRow,
    ]))

    // Group 4: Delete
    deleteRow.update(chevron: false)
    deleteRow.addAction(UIAction { [weak self] _ in self?.confirmDelete() }, for: .touchUpInside)
    let delGroup = LodyFormGroup(deleteRow)
    deleteGroup = delGroup
    stack.addArrangedSubview(delGroup)

    draftObserverID = draft.observe { [weak self] in self?.render() }
    refreshObserver = NotificationCenter.default.addObserver(
      forName: .lodyProviderRefreshProgress,
      object: nil,
      queue: .main
    ) { [weak self] notification in
      guard let progress = notification.object as? RuntimeContract.AgentProviderRefreshProgress else { return }
      let eventScope = notification.userInfo?["scopeKey"] as? String
      MainActor.assumeIsolated {
        guard let self, self.scope.key == self.scopeKey, eventScope == self.scopeKey,
              self.draft.refreshingModels, self.draft.providerID == progress.id,
              self.draft.machine.id == progress.machineId else { return }
        self.draft.refreshModelName = progress.modelName
        self.draft.refreshIndex = progress.index
        self.draft.refreshTotal = progress.total
        self.draft.notifyChanged()
      }
    }

    render()
    if !draft.isNew { loadDetail(attempt: 0) }
  }

  override func didMove(toParent parent: UIViewController?) {
    super.didMove(toParent: parent)
    if !isPushedInNavigation {
      let cancel = Self.barButton(symbol: "xmark", label: String(localized: "common.cancel", bundle: .lody)) { [weak self] in
        self?.closeForm()
      }
      header?.leftBarButtonItems = [cancel]
    }
    renderBarItems()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    if SettingsPage.leaving(self) {
      detailRetryTask?.cancel()
      draft.clearSecrets()
    }
  }

  /// Refreshing and signing in need only ownership; changing configuration also needs the machine to accept it.
  private var operable: Bool {
    !saving && !draft.detailLoading && !draft.detailFailed && !invalid && !uncertain && !draft.isReadOnly
  }

  private var editable: Bool { operable && draft.machine.agentBlock == nil }

  private var canOperate: Bool {
    operable && draft.machine.online && !draft.isNew
  }

  private var target: ProviderTarget {
    ProviderTarget(workspaceId: scope.workspaceId, machineId: draft.machine.id, id: draft.providerID)
  }

  private func renderBarItems() {
    if draft.isReadOnly {
      header?.rightBarButtonItems = []
      return
    }
    saveItem.isEnabled = editable && draft.isValid && draft.hasChanges && (draft.isNew || draft.detail != nil)
    if header?.rightBarButtonItems?.count != 1 {
      header?.rightBarButtonItems = [saveItem]
    }
  }

  private func render() {
    guard isViewLoaded else { return }
    let canEdit = editable
    renderBarItems()

    // Header Card
    let displayTitle = draft.trimmedName.isEmpty ? (draft.selected?.name ?? AgentProviderSections.text("provider")) : draft.trimmedName
    let typeBadge = draft.selected?.name ?? ""
    headerCard.update(
      name: displayTitle,
      typeBadge: typeBadge == displayTitle ? nil : typeBadge,
      machine: draft.machine,
      asset: LodyAgentIcon.asset(cliType: draft.selected?.cliType ?? "builtin", agentType: draft.selected?.agentType ?? "") ?? "",
      custom: draft.isCustom,
      draft: draft,
      canRefresh: canOperate && !draft.refreshingModels,
      lastRead: AgentProviderSections.lastRead(capabilitiesReadAt),
      quotas: usageWindows()
    )

    // Error Notice
    if invalid || uncertain || draft.detailFailed {
      errorContainer?.isHidden = false
      if invalid { errorNotice.text = AgentProviderSections.text("scopeChanged") }
      else if uncertain { errorNotice.text = failureMessage }
      else {
        // Desktop's "Could not open <name>", then what to do.
        let opening = String.localizedStringWithFormat(AgentProviderSections.agentText("machineOwned.openFailed"), providerName)
        errorNotice.text = opening + "\n" + AgentProviderSections.text("detailFailed")
      }
    } else {
      errorContainer?.isHidden = true
    }

    // Basics
    nameField.isEnabled = canEdit
    if nameField.text != draft.name { nameField.text = draft.name }
    commandGroup?.isHidden = !draft.isCustom
    commandField.isEnabled = canEdit
    if commandField.text != draft.commandLine { commandField.text = draft.commandLine }

    // Connection & Account
    let showPresetModes = (draft.preset?.modes.count ?? 0) >= 2
    LodyFormGroup.setRow(presetModeSegment, hidden: !showPresetModes)
    if showPresetModes, let preset = draft.preset {
      presetModeSegment.update(
        options: preset.modes.map { ($0.id, $0.displayName) },
        selectedID: draft.activePresetMode?.id
      )
      presetModeSegment.isEnabled = canEdit
    }

    LodyFormGroup.setRow(deepSeekModeSegment, hidden: !draft.isDeepSeek)
    if draft.isDeepSeek {
      deepSeekModeSegment.update(
        options: [
          ("official", AgentProviderSections.text("endpointOfficial")),
          ("custom", AgentProviderSections.text("endpointCustom")),
        ],
        selectedID: draft.deepSeekCustomEndpoint ? "custom" : "official"
      )
      deepSeekModeSegment.isEnabled = canEdit
    }

    // Account mode: chosen once on create, read-only afterwards (desktop `resolveBuiltinAccountModeState`).
    let machineDefault = AgentProviderSections.agentText("accountMode.machineDefault")
    let showCodexCreate = draft.showsCodex && draft.isNew
    LodyFormGroup.setRow(codexModeSegment, hidden: !showCodexCreate)
    if showCodexCreate {
      codexModeSegment.update(
        options: [
          ("default", machineDefault),
          ("chatgpt", "ChatGPT"),
          ("api-key", AgentProviderSections.agentText("codex.customApi")),
        ],
        selectedID: draft.accountMode
      )
      codexModeSegment.isEnabled = canEdit
    }
    let showAccountCreate = draft.accountPolicy == .managed && draft.isNew
    LodyFormGroup.setRow(accountModeSegment, hidden: !showAccountCreate)
    if showAccountCreate {
      accountModeSegment.update(
        options: [
          ("default", machineDefault),
          ("oauth", AgentProviderSections.agentText("accountMode.newIsolated")),
        ],
        selectedID: draft.accountMode
      )
      accountModeSegment.isEnabled = canEdit
    }
    let selectable = draft.accountPolicy == .codex || draft.accountPolicy == .managed
    let showAccountLocked = !draft.isNew && draft.detail != nil && (selectable || draft.hasIsolatedAccount)
    LodyFormGroup.setRow(codexLockedRow, hidden: !showAccountLocked)
    if showAccountLocked {
      let lockedLabels = [
        "default": machineDefault,
        "api-key": AgentProviderSections.agentText("codex.customApi"),
      ]
      codexLockedRow.update(
        badge: lockedLabels[draft.accountMode] ?? AgentProviderSections.agentText("accountMode.isolated"),
        badgeSymbol: "lock.fill",
        tone: .neutral
      )
    }
    var notice: String?
    var noticeColor = UIColor.lodySecondary
    if draft.showsSharedDefaultWarning {
      notice = AgentProviderSections.agentText("accountMode.sharedDefaultWarning")
      noticeColor = .systemOrange
    } else if let restricted = draft.restrictedAccountNotice {
      notice = restricted
    } else if showAccountLocked, draft.hasIsolatedAccount, draft.accountMode != "api-key" {
      notice = AgentProviderSections.agentText("accountMode.isolatedEditNote")
    }
    LodyFormGroup.setRow(accountNoticeRow, hidden: notice == nil)
    accountNotice.text = notice
    accountNotice.textColor = noticeColor

    sharedAssetsGroup?.isHidden = !draft.hasIsolatedAccount
    if sharedAssetsToggle.toggle.isOn != draft.sharedAssets {
      sharedAssetsToggle.toggle.setOn(draft.sharedAssets, animated: false)
    }
    sharedAssetsToggle.toggle.isEnabled = canEdit
    sharedAssetsToggle.iconView?.tintColor = draft.sharedAssets ? .lodyAccent : .lodySecondary

    LodyFormGroup.setRow(apiKeyField, hidden: !draft.hasCredentials)
    if draft.hasCredentials {
      apiKeyField.isEnabled = canEdit
      if !draft.credentialDraft.isEmpty {
        apiKeyField.setBadge(text: AgentProviderSections.text("credentialNew"), symbol: "pencil", tone: .accent)
      } else if draft.hasSavedCredential {
        apiKeyField.setBadge(text: AgentProviderSections.text("credentialSet"), symbol: "lock.fill", tone: .success)
      } else {
        apiKeyField.setBadge(text: AgentProviderSections.text("required"), tone: .warning)
      }
      if let prefix = draft.activePresetMode?.tokenPrefix {
        apiKeyField.setPlaceholder("\(prefix)…")
      } else {
        apiKeyField.setPlaceholder("sk-…")
      }
    }

    let clusterEndpoints = draft.activePresetMode?.endpoints ?? []
    LodyFormGroup.setRow(endpointChoiceRow, hidden: !draft.hasCredentials || clusterEndpoints.isEmpty)
    if !clusterEndpoints.isEmpty {
      let currentURL = draft.currentEndpointText
      endpointChoiceButton.isEnabled = canEdit
      endpointChoiceButton.configuration?.title = clusterEndpoints.first { $0.url == currentURL }?.displayName
        ?? AgentProviderSections.text("chooseEndpoint")
      endpointChoiceButton.menu = UIMenu(children: clusterEndpoints.map { endpoint in
        UIAction(title: endpoint.displayName, state: endpoint.url == currentURL ? .on : .off) { [weak self] _ in
          guard let self else { return }
          self.draft.presetChanged = true
          self.draft.endpointValue = endpoint.url
          self.render()
        }
      })
    }

    let showEndpointInput = (draft.isDeepSeek && draft.deepSeekCustomEndpoint)
      || (draft.activePresetMode?.customEndpoint == true)
      || (draft.showsCodex && draft.isNew && draft.accountMode == "api-key")
    LodyFormGroup.setRow(endpointField, hidden: !showEndpointInput)
    if showEndpointInput {
      let expected = draft.showsCodex ? draft.codexURL : draft.currentEndpointText
      if endpointField.text != expected { endpointField.text = expected }
      endpointField.isEnabled = canEdit
    }

    let showSignIn = draft.supportsAuthentication
    LodyFormGroup.setRow(signInRow, hidden: !showSignIn)
    if showSignIn {
      signInRow.isEnabled = canOperate
      if draft.authRequired {
        signInRow.update(
          badge: AgentProviderSections.text("signIn"),
          badgeSymbol: "key.fill",
          badgeTone: .warning,
          chevron: true
        )
      } else {
        signInRow.update(
          value: AgentProviderSections.text("reauthenticate"),
          chevron: true
        )
      }
    }

    let hasAnyAccountRow = showPresetModes || draft.isDeepSeek || showCodexCreate || showAccountCreate || showAccountLocked
      || notice != nil || draft.hasCredentials || showSignIn
    accountGroup?.isHidden = !hasAnyAccountRow

    // Configuration rows (unset values stay blank — no default labels)
    LodyFormGroup.setRow(titleGenRow, hidden: !draft.showsTitleGeneration)
    if draft.showsTitleGeneration {
      let summary = draft.titleSummary()
      titleGenRow.isEnabled = canEdit || summary != nil
      titleGenRow.update(
        value: summary ?? "",
        chevron: true
      )
    }

    let promptTrimmed = draft.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
    promptRow.isEnabled = canEdit || !promptTrimmed.isEmpty
    if promptTrimmed.isEmpty {
      promptRow.update(value: "", chevron: true)
    } else {
      promptRow.update(badge: AgentProviderSections.text("set"), badgeTone: .neutral, chevron: true)
    }

    let envCount = draft.effectiveEnvCount
    envRow.isEnabled = canEdit || envCount > 0
    envRow.update(
      badge: envCount > 0 ? "\(envCount)" : nil,
      badgeSymbol: draft.envHasPendingChanges ? "circle.fill" : nil,
      badgeTone: draft.envHasPendingChanges ? .accent : .neutral,
      chevron: true
    )

    // Delete
    deleteGroup?.isHidden = draft.isNew || draft.isReadOnly || draft.machine.agentBlock != nil
    deleteRow.isEnabled = !saving && !invalid && !uncertain
    isModalInPresentation = saving
  }

  // MARK: Level 3 Navigation

  private func openTitleGen() {
    guard draft.showsTitleGeneration else { return }
    let page = AgentProviderTitleGenController(draft: draft, editable: editable)
    LodyShell.shared.pushNative(page, title: page.title ?? "", from: self)
  }

  private func openPrompt() {
    let page = LodyPromptEditorController(
      id: "provider-prompt-input",
      title: AgentProviderSections.text("customPrompt"),
      editable: editable,
      read: { [weak draft] in draft?.prompt ?? "" },
      write: { [weak draft] next in
        draft?.prompt = next
        draft?.notifyChanged()
      }
    )
    LodyShell.shared.pushNative(page, title: page.title ?? "", from: self)
  }

  private func openEnvironment() {
    let page = AgentProviderEnvListController(draft: draft, editable: editable)
    LodyShell.shared.pushNative(page, title: page.title ?? "", from: self)
  }

  private func openSignIn() {
    guard canOperate else { return }
    let controller = AgentProviderAuthController(
      target: target,
      methods: draft.capabilities.authMethods,
      scope: scope,
      service: details
    )
    controller.authenticated = { [weak self] in
      guard let self else { return }
      self.draft.authRequired = false
      self.loadDetail(attempt: 0)
      self.refreshModels()
    }
    LodyShell.shared.pushNative(controller, title: AgentProviderSections.text("signIn"), from: self)
  }

  private func openUsage() {
    guard let item = draft.item else { return }
    let supported = draft.detail.map { detail in
      detail.supportsRateLimitsRefresh != false && !detail.unavailableActions.contains { $0.action == "rate-limits-refresh" }
    }
    let controller = AgentProviderUsageController(
      machine: draft.machine,
      item: item,
      scope: scope,
      details: details,
      canRefresh: !draft.isReadOnly && draft.machine.online && !invalid,
      supported: supported
    )
    LodyShell.shared.pushNative(controller, title: AgentProviderUsageController.sheetTitle(item), from: self)
  }

  // MARK: Load, Refresh, Test, Save & Delete

  private func loadDetail(attempt: Int) {
    detailRetryTask?.cancel()
    draft.detailLoading = true
    draft.detailFailed = false
    render()
    Task { [weak self, details, target] in
      do {
        let detail = try await details.detail(target)
        guard let self, self.scope.key == self.scopeKey else { return }
        self.draft.detailLoading = false
        self.draft.detailFailed = false
        self.draft.load(detail)
      } catch {
        guard let self, self.scope.key == self.scopeKey else { return }
        self.draft.detailLoading = false
        let delays = [1, 2, 4]
        if attempt < delays.count {
          let wait = delays[attempt]
          self.detailRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(wait)) } catch { return }
            guard !Task.isCancelled else { return }
            self?.loadDetail(attempt: attempt + 1)
          }
        } else {
          self.draft.detailFailed = true
          self.render()
        }
      }
    }
  }

  private var providerName: String {
    draft.item.map(AgentProviderSections.displayName) ?? (title ?? "")
  }

  /// The list row's refresh with its toasts (`AgentProvidersController.refreshOutcome`); the status
  /// bar keeps the failure until the next refresh.
  private func refreshModels() {
    let refreshKey = AgentProviderSections.refreshKey(machineId: target.machineId, id: target.id)
    guard canOperate, !draft.refreshingModels, scope.key == scopeKey,
          ProviderRefreshRegistry.begin(refreshKey) else { return }
    draft.refreshingModels = true
    draft.refreshModelName = ""
    draft.refreshIndex = 0
    draft.refreshTotal = 0
    draft.refreshError = nil
    draft.notifyChanged()
    var request = target
    request.readModelOptions = true
    let name = providerName, readAt = modelListReadAt
    Task { [weak self, details] in
      let result: Result<ProviderProbe, Error>
      do { result = .success(try await details.probe(request)) } catch { result = .failure(error) }
      ProviderRefreshRegistry.end(refreshKey)
      guard let self, self.scope.key == self.scopeKey else { return }
      let outcome = AgentProvidersController.refreshOutcome(result, name: name, previousReadAt: readAt)
      LodyToastOverlay.shared.show(message: outcome.message, kind: outcome.kind)
      self.draft.refreshingModels = false
      if case .success(let probe) = result {
        self.draft.updateCapabilities(probe.capabilities, authRequired: probe.authRequired)
        if outcome.kind == .success {
          self.capabilitiesReadAt = LodyRelativeTime.now()
          self.modelListReadAt = self.capabilitiesReadAt
        }
      }
      if outcome.kind == .error {
        self.draft.refreshError = String.localizedStringWithFormat(AgentProviderSections.agentText("provider.refreshFailed"), name)
      }
      self.draft.notifyChanged()
      // Refreshing writes no configuration. Re-reading the Agent would replace unsaved edits
      // (name, shared assets, …) with the machine's values, so it is skipped while there are any.
      if case .success = result, !self.draft.hasChanges { self.loadDetail(attempt: 0) }
    }
  }

  private func save() {
    guard saveItem.isEnabled, scope.key == scopeKey, let fields = draft.buildFields() else { return }
    view.endEditing(true)
    saving = true
    render()
    let request = AgentProviderRequest(
      workspaceId: scope.workspaceId,
      action: "save",
      machineId: draft.machine.id,
      id: draft.providerID,
      base: draft.item,
      fields: fields
    )
    willSave?(AgentProviderItem(
      id: draft.providerID,
      machineId: draft.machine.id,
      name: fields.name,
      cliType: fields.cliType,
      agentType: fields.agentType,
      prompt: fields.prompt,
      readOnly: false,
      command: fields.command,
      args: fields.args,
      brandId: draft.item?.brandId,
      account: draft.listAccount
    ))
    Task { [weak self, service] in
      do {
        let next = try await service(request)
        guard let self, self.scope.key == self.scopeKey else { return }
        self.saving = false
        self.saved?(next)
        self.draft.clearSecrets()
        self.finishAndReturn()
      } catch {
        guard let self else { return }
        self.saving = false
        self.uncertain = true
        self.failureMessage = AgentProviderSections.writeMessage(error)
        self.saveFailed?()
        LodyToastOverlay.shared.show(message: self.failureMessage, kind: .error)
        self.render()
      }
    }
  }

  private func finishAndReturn() {
    if let target = returnTarget,
       let targetPage = target.parent,
       let nav = (parent ?? self).navigationController,
       nav.viewControllers.contains(targetPage) {
      nav.popToViewController(targetPage, animated: true)
      return
    }
    closeForm()
  }

  private func confirmDelete() {
    guard let item = draft.item, !saving else { return }
    SettingsPage.confirm(
      from: self,
      title: AgentProviderSections.text("delete"),
      message: String.localizedStringWithFormat(AgentProviderSections.text("deleteConfirm"), item.name),
      action: AgentProviderSections.text("delete"),
      destructive: true
    ) { [weak self] in
      guard let self, self.scope.key == self.scopeKey else { return }
      self.deleteRequested?(item)
      self.finishAndReturn()
    }
  }

  private func usageWindows() -> [LodyListVisualItem] {
    guard let item = draft.item, let reported = RemoteSettingsContext.current().agentUsage[draft.machine.id] else { return [] }
    let setting = RemoteSetting(kind: "agent", id: item.id, name: item.name, machineId: draft.machine.id, detail: item.agentType)
    return RemoteSettingsSections.rings(setting, reported, now: LodyRelativeTime.now())
  }
}

// MARK: - Header Card (Identity + Machine Chip + Non-blocking Capability & Refresh Bar + Quota)

@MainActor
final class AgentProviderHeaderCard: UIView {
  var onRefresh: (() -> Void)?
  var onStatusTap: (() -> Void)?
  var onQuotaTap: (() -> Void)?

  private let card = UIView()
  private let markBackground = UIView()
  private let mark = UIImageView()
  private let titleLabel = UILabel()
  private let typePill = LodyFormPill()
  private let presenceDot = UIView()
  private let machineIcon = UIImageView()
  private let machineLabel = UILabel()
  private let lockIcon = UIImageView()

  private let statusDivider = UIView()
  private let statusRow = UIStackView()
  private let statusButton = UIControl()
  private let statusIcon = UIImageView()
  private let statusSpinner = UIActivityIndicatorView(style: .medium)
  private let statusText = UILabel()
  private let refreshButton = UIButton(type: .system)
  private let lastReadLabel = UILabel()
  private let progressBar = UIProgressView(progressViewStyle: .default)
  private let quotaLine = AgentProviderQuotaLine()

  override init(frame: CGRect) {
    super.init(frame: frame)
    card.backgroundColor = .tertiarySystemFill
    card.layer.cornerRadius = 16
    card.layer.cornerCurve = .continuous
    card.translatesAutoresizingMaskIntoConstraints = false
    addSubview(card)

    markBackground.backgroundColor = .lodyGround
    markBackground.layer.cornerRadius = 12
    markBackground.layer.cornerCurve = .continuous
    mark.contentMode = .scaleAspectFit
    mark.tintColor = .lodyInk
    mark.translatesAutoresizingMaskIntoConstraints = false
    markBackground.addSubview(mark)

    titleLabel.font = .dynamic(of: 18, weight: .semibold)
    titleLabel.textColor = .lodyInk
    titleLabel.numberOfLines = 1
    titleLabel.lineBreakMode = .byTruncatingTail

    let titleLine = UIStackView(arrangedSubviews: [titleLabel, typePill, UIView()])
    titleLine.axis = .horizontal
    titleLine.alignment = .center
    titleLine.spacing = 8

    presenceDot.layer.cornerRadius = 3.5
    machineIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .medium)
    machineIcon.tintColor = .lodySecondary
    machineLabel.font = .dynamic(of: 13)
    machineLabel.textColor = .lodySecondary
    machineLabel.lineBreakMode = .byTruncatingTail
    lockIcon.image = UIImage(systemName: "lock.fill")
    lockIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 11, weight: .medium)
    lockIcon.tintColor = .lodyTertiary

    let metaRow = UIStackView(arrangedSubviews: [presenceDot, machineIcon, machineLabel, lockIcon, UIView()])
    metaRow.axis = .horizontal
    metaRow.alignment = .center
    metaRow.spacing = 5

    let identityText = UIStackView(arrangedSubviews: [titleLine, metaRow])
    identityText.axis = .vertical
    identityText.spacing = 4

    let topRow = UIStackView(arrangedSubviews: [markBackground, identityText])
    topRow.axis = .horizontal
    topRow.alignment = .center
    topRow.spacing = 12

    // Capability & Refresh bar
    statusDivider.backgroundColor = .lodyLine
    statusIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 14, weight: .medium)
    statusSpinner.hidesWhenStopped = true
    statusSpinner.transform = CGAffineTransform(scaleX: 0.75, y: 0.75)
    statusText.font = .dynamic(of: 13, weight: .medium)
    statusText.textColor = .lodySecondary
    statusText.lineBreakMode = .byTruncatingTail

    let statusContent = UIStackView(arrangedSubviews: [statusSpinner, statusIcon, statusText])
    statusContent.axis = .horizontal
    statusContent.alignment = .center
    statusContent.spacing = 6
    statusContent.isUserInteractionEnabled = false
    statusContent.translatesAutoresizingMaskIntoConstraints = false
    statusButton.addSubview(statusContent)
    statusButton.addAction(UIAction { [weak self] _ in self?.onStatusTap?() }, for: .touchUpInside)

    var refreshConfig = UIButton.Configuration.tinted()
    refreshConfig.image = UIImage(systemName: "arrow.clockwise")
    refreshConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
    refreshConfig.cornerStyle = .capsule
    refreshConfig.baseForegroundColor = .lodyAccent
    refreshConfig.baseBackgroundColor = UIColor.lodyAccent.withAlphaComponent(0.12)
    refreshConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
    refreshButton.configuration = refreshConfig
    refreshButton.accessibilityIdentifier = "provider-header-refresh"
    refreshButton.accessibilityLabel = AgentProviderSections.text("refresh")
    refreshButton.setContentHuggingPriority(.required, for: .horizontal)
    refreshButton.addAction(UIAction { [weak self] _ in self?.onRefresh?() }, for: .touchUpInside)

    statusRow.axis = .horizontal
    statusRow.alignment = .center
    statusRow.spacing = 8
    statusRow.addArrangedSubview(statusButton)
    statusRow.addArrangedSubview(UIView())
    statusRow.addArrangedSubview(refreshButton)

    lastReadLabel.font = .dynamic(of: 12)
    lastReadLabel.textColor = .lodyTertiary
    lastReadLabel.numberOfLines = 1
    lastReadLabel.lineBreakMode = .byTruncatingTail
    lastReadLabel.isHidden = true

    progressBar.progressTintColor = .lodyAccent
    progressBar.trackTintColor = .tertiarySystemFill
    progressBar.isHidden = true

    quotaLine.addAction(UIAction { [weak self] _ in self?.onQuotaTap?() }, for: .touchUpInside)

    let mainStack = UIStackView(arrangedSubviews: [topRow, quotaLine, statusDivider, statusRow, lastReadLabel, progressBar])
    mainStack.axis = .vertical
    mainStack.spacing = 10
    mainStack.translatesAutoresizingMaskIntoConstraints = false
    card.addSubview(mainStack)

    let margin = LodyFormGroup.margin
    NSLayoutConstraint.activate([
      card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: margin),
      card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -margin),
      card.topAnchor.constraint(equalTo: topAnchor, constant: 4),
      card.bottomAnchor.constraint(equalTo: bottomAnchor),

      markBackground.widthAnchor.constraint(equalToConstant: 48),
      markBackground.heightAnchor.constraint(equalToConstant: 48),
      mark.centerXAnchor.constraint(equalTo: markBackground.centerXAnchor),
      mark.centerYAnchor.constraint(equalTo: markBackground.centerYAnchor),
      mark.widthAnchor.constraint(equalToConstant: 26),
      mark.heightAnchor.constraint(equalToConstant: 26),

      presenceDot.widthAnchor.constraint(equalToConstant: 7),
      presenceDot.heightAnchor.constraint(equalToConstant: 7),
      statusDivider.heightAnchor.constraint(equalToConstant: 0.5),

      statusContent.leadingAnchor.constraint(equalTo: statusButton.leadingAnchor),
      statusContent.trailingAnchor.constraint(equalTo: statusButton.trailingAnchor),
      statusContent.topAnchor.constraint(equalTo: statusButton.topAnchor, constant: 4),
      statusContent.bottomAnchor.constraint(equalTo: statusButton.bottomAnchor, constant: -4),

      mainStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
      mainStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
      mainStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 14),
      mainStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -14),
    ])
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  func update(
    name: String,
    typeBadge: String?,
    machine: AgentProviderMachine,
    asset: String,
    custom: Bool,
    draft: AgentProviderDraft,
    canRefresh: Bool,
    lastRead: String? = nil,
    quotas: [LodyListVisualItem]
  ) {
    titleLabel.text = name
    typePill.update(text: typeBadge, tone: .neutral)
    let image = asset.isEmpty ? nil : UIImage(named: asset, in: .main, compatibleWith: nil)
    mark.image = (image ?? UIImage(systemName: custom ? "terminal" : "sparkles"))?.withRenderingMode(.alwaysTemplate)

    presenceDot.backgroundColor = machine.online ? .systemGreen : .tertiaryLabel
    machineIcon.image = UIImage(systemName: AgentProviderSections.machineSymbol(machine))
    machineLabel.text = machine.name.isEmpty ? machine.id : machine.name
    lockIcon.isHidden = !machine.readOnly

    quotaLine.update(quotas)

    let showStatus = !draft.isNew
    statusDivider.isHidden = !showStatus
    statusRow.isHidden = !showStatus
    refreshButton.isHidden = draft.isReadOnly || !machine.online
    refreshButton.isEnabled = canRefresh
    // Desktop's "Last read" tooltip: a quiet line under the refresh bar, and the button's hint.
    refreshButton.accessibilityHint = lastRead
    lastReadLabel.text = lastRead
    lastReadLabel.isHidden = !showStatus || draft.refreshingModels || (lastRead ?? "").isEmpty

    if !showStatus {
      progressBar.isHidden = true
      return
    }

    if draft.refreshingModels {
      statusSpinner.startAnimating()
      statusIcon.isHidden = true
      statusText.textColor = .lodySecondary
      if draft.refreshTotal > 0 {
        statusText.text = "\(draft.refreshIndex)/\(draft.refreshTotal) · \(draft.refreshModelName)"
        progressBar.isHidden = false
        progressBar.setProgress(Float(draft.refreshIndex) / Float(max(1, draft.refreshTotal)), animated: true)
      } else {
        statusText.text = AgentProviderSections.agentText("provider.refreshing")
        progressBar.isHidden = true
      }
    } else if draft.authRequired {
      statusSpinner.stopAnimating()
      statusIcon.isHidden = false
      statusIcon.image = UIImage(systemName: "key.fill")
      statusIcon.tintColor = .systemOrange
      statusText.text = AgentProviderSections.text("signIn")
      statusText.textColor = .systemOrange
      progressBar.isHidden = true
    } else if let error = draft.refreshError, !error.isEmpty {
      statusSpinner.stopAnimating()
      statusIcon.isHidden = false
      statusIcon.image = UIImage(systemName: "exclamationmark.triangle.fill")
      statusIcon.tintColor = .systemRed
      statusText.text = error
      statusText.textColor = .systemRed
      progressBar.isHidden = true
    } else {
      statusSpinner.stopAnimating()
      statusIcon.isHidden = false
      let modelCount = draft.capabilities.models.count
      if modelCount > 0 {
        statusIcon.image = UIImage(systemName: "checkmark.circle.fill")
        statusIcon.tintColor = .systemGreen
        statusText.text = String.localizedStringWithFormat(AgentProviderSections.text("modelsCount"), modelCount)
        statusText.textColor = .lodySecondary
      } else {
        statusIcon.image = UIImage(systemName: "sparkles")
        statusIcon.tintColor = .lodyTertiary
        statusText.text = AgentProviderSections.text("tapToRefresh")
        statusText.textColor = .lodyTertiary
      }
      progressBar.isHidden = true
    }
  }
}
