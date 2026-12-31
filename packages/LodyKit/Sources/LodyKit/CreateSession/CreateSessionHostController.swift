import LodyCore
import UIKit

struct CreateSessionHostParams: Decodable {
  var userId = ""
  var workspaceId = ""
  var projects: [CreateProject] = []
  var machineIds: [String] = []
  var machineNames: [String: String] = [:]
  var machineOs: [String: String] = [:]
  var machineOwners: [String: String] = [:]
  var projectId: String?
  var context: String?
  var pullRequestRepoKey: String?
  var initialText: String?
  var initialAttachmentsJSON: String?
  var initialSelection: ShareSelectionSnapshot?
  var sendHandoff: Bool?
  var relay: Bool?
  /// Pushed full screen (iPhone Home) rather than presented: the form leads with a back button.
  var pushed: Bool?
  /// The workspace has no conversation yet: offer prompts for the first one.
  var offersPrompts = false

  init() {}

  init(from decoder: any Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    userId = try values.decodeIfPresent(String.self, forKey: .userId) ?? ""
    workspaceId = try values.decodeIfPresent(String.self, forKey: .workspaceId) ?? ""
    projects = try values.decodeIfPresent([CreateProject].self, forKey: .projects) ?? []
    machineIds = try values.decodeIfPresent([String].self, forKey: .machineIds) ?? []
    machineNames = try values.decodeIfPresent([String: String].self, forKey: .machineNames) ?? [:]
    machineOs = try values.decodeIfPresent([String: String].self, forKey: .machineOs) ?? [:]
    machineOwners = try values.decodeIfPresent([String: String].self, forKey: .machineOwners) ?? [:]
    projectId = try values.decodeIfPresent(String.self, forKey: .projectId)
    context = try values.decodeIfPresent(String.self, forKey: .context)
    initialText = try values.decodeIfPresent(String.self, forKey: .initialText)
    initialAttachmentsJSON = try values.decodeIfPresent(String.self, forKey: .initialAttachmentsJSON)
    initialSelection = try values.decodeIfPresent(ShareSelectionSnapshot.self, forKey: .initialSelection)
    sendHandoff = try values.decodeIfPresent(Bool.self, forKey: .sendHandoff)
    relay = try values.decodeIfPresent(Bool.self, forKey: .relay)
    pushed = try values.decodeIfPresent(Bool.self, forKey: .pushed)
  }

  private enum CodingKeys: String, CodingKey {
    case userId, workspaceId, projects, machineIds, machineNames, machineOs, machineOwners, projectId, context, initialText, initialAttachmentsJSON, initialSelection, sendHandoff, relay, pushed
  }
}

/// Owns its header: the shell page hides its bar for the form's own, so the edge swipe back
/// to Home is restored through the owned-header pop delegate.
@MainActor
class CreateSessionHostController: UIViewController, LodyPageOwnedHeader {
  private let params: CreateSessionHostParams
  private let service: CreateSessionService
  private let input = LodyComposerView(frame: .zero)
  private let controller: CreateSessionController
  private let navigation: UINavigationController
  private var mentions: MentionCatalogStore?
  private var created: Any?
  private var opening = false
  private var prompts: FirstRunPromptsView?
  private let optionsObservers = NotificationObservers()
  private var optionsRefresh: Task<Void, Never>?
  private var pendingOptionsRefresh = false
  private var pendingRolesRefresh = false
  private var pendingMcpRefresh = false
  private var pendingVisibilityRefresh = false
  private var rolesRefresh: Task<Void, Never>?
  private var mcpRefresh: Task<Void, Never>?
  private var capabilityTask: Task<Void, Never>?
  private var capabilityConfig: String?
  /// Set once the Outbox holds the typed turn, so a composer that keeps its text visible while
  /// the page dismisses does not write it back as the next new-chat draft.
  private var draftSubmitted = false
  private var submittedDraft: (id: String, value: OutboxDraft)?
  var onCreated: (@MainActor ([String: Any]) async throws -> Void)?
  /// The covering page can leave once the local form is in place, before agent options arrive.
  var onFormReady: (@MainActor () -> Void)?
  /// Invoked after the Outbox accepts a new submission (e.g. to retire a replaced failed creation).
  var onSubmitted: (@MainActor () -> Void)?
  /// The form and its composer, for a page built on this one (Today's Convert to Task).
  var form: CreateSessionController { controller }
  var composer: ChatComposerView { input.composer }

  init(params: CreateSessionHostParams, service: CreateSessionService = .live) {
    self.params = params
    self.service = service
    controller = CreateSessionController(composer: input.composer, host: input)
    navigation = UINavigationController(rootViewController: controller)
    controller.pushed = params.pushed == true
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "create.title", bundle: .lody)
    if params.offersPrompts {
      let prompts = FirstRunPromptsView { [weak self] text in
        self?.composer.replaceSeededDraft(text)
        self?.composer.focusDraft()
      }
      controller.emptyAccessory = prompts
      self.prompts = prompts
    }
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  isolated deinit {
    optionsRefresh?.cancel()
    rolesRefresh?.cancel()
    mcpRefresh?.cancel()
    capabilityTask?.cancel()
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear
    input.scrollEdge = true
    let appearance = UINavigationBarAppearance()
    appearance.configureWithTransparentBackground()
    navigation.navigationBar.standardAppearance = appearance
    navigation.navigationBar.scrollEdgeAppearance = appearance
    navigation.navigationBar.compactAppearance = appearance
    navigation.view.backgroundColor = .clear
    input.composerRelay = relays
    input.composer.sendHandoff = params.sendHandoff ?? true
    input.composer.dismissesKeyboardOnSend = params.pushed != true
    // Web's mobile landing composer: a card that keeps its controls row in view.
    input.composer.cardStyle = true
    wire()
    if service.persistShare {
      DataRuntime.current?.recoverIfRestartLimitReached()
      if DataRuntime.current?.workspace == params.workspaceId {
        DataRuntime.current?.billing.warm(workspace: params.workspaceId, user: params.userId)
      }
      optionsObservers.add(NotificationCenter.default.addObserver(forName: .lodyDataRuntimeEvent, object: nil, queue: .main) { [weak self] note in
        let optionsChanged = note.userInfo?["creationOptionsChanged"] as? Bool == true
        let live = note.userInfo?["state"] as? String == "live"
        guard optionsChanged || live else { return }
        MainActor.assumeIsolated {
          guard let self, DataRuntime.current?.workspace == self.params.workspaceId else { return }
          // A read that failed before the runtime was ready (or while it was offline) is read
          // again once it is live, so neither creation options nor the Role row stay missing.
          let needsOptions = optionsChanged || self.controller.optionsFailed
          let needsRoles = optionsChanged || !self.controller.rolesLoaded
          let needsMcp = optionsChanged || !self.controller.mcpLoaded
          let needsVisibility = !self.controller.visibilityLoaded
          guard needsOptions || needsRoles || needsMcp || needsVisibility else { return }
          self.scheduleRefresh(options: needsOptions, roles: needsRoles, mcp: needsMcp, visibility: needsVisibility)
        }
      })
      optionsObservers.add(NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, DataRuntime.current?.workspace == self.params.workspaceId else { return }
          DataRuntime.current?.recoverIfRestartLimitReached()
          let needsOptions = self.controller.optionsFailed
          let needsRoles = !self.controller.rolesLoaded
          let needsMcp = !self.controller.mcpLoaded
          let needsVisibility = !self.controller.visibilityLoaded
          guard needsOptions || needsRoles || needsMcp || needsVisibility else { return }
          self.scheduleRefresh(options: needsOptions, roles: needsRoles, mcp: needsMcp, visibility: needsVisibility)
        }
      })
      let expectedScope = "\(params.userId):\(params.workspaceId)"
      optionsObservers.add(NotificationCenter.default.addObserver(forName: .lodyRolesChanged, object: nil, queue: .main) { [weak self] note in
        guard note.userInfo?["scopeKey"] as? String == expectedScope else { return }
        MainActor.assumeIsolated {
          guard let self, DataRuntime.current?.workspace == self.params.workspaceId else { return }
          self.rolesRefresh?.cancel()
          self.rolesRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, self.controller.isViewLoaded, self.view.window != nil else { return }
            self.controller.loadAgentRoles()
          }
        }
      })
      optionsObservers.add(NotificationCenter.default.addObserver(forName: .lodyMcpCatalogChanged, object: nil, queue: .main) { [weak self] note in
        guard note.userInfo?["scopeKey"] as? String == expectedScope else { return }
        MainActor.assumeIsolated {
          guard let self, DataRuntime.current?.workspace == self.params.workspaceId else { return }
          self.mcpRefresh?.cancel()
          self.mcpRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
            guard let self, self.controller.isViewLoaded, self.view.window != nil else { return }
            self.controller.loadMcp()
          }
        }
      })
    }
    Task {
      await configure()
      embedForm()
      if let ready = onFormReady {
        onFormReady = nil
        navigation.view.layoutIfNeeded()
        ready()
      }
      flushPendingRefreshes()
    }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    flushPendingRefreshes()
  }

  private func scheduleRefresh(options: Bool, roles: Bool, mcp: Bool, visibility: Bool = false) {
    pendingOptionsRefresh = pendingOptionsRefresh || options
    pendingRolesRefresh = pendingRolesRefresh || roles
    pendingMcpRefresh = pendingMcpRefresh || mcp
    pendingVisibilityRefresh = pendingVisibilityRefresh || visibility
    optionsRefresh?.cancel()
    optionsRefresh = Task { [weak self] in
      do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
      self?.flushPendingRefreshes()
    }
  }

  private func flushPendingRefreshes() {
    guard controller.isViewLoaded, view.window != nil else { return }
    let refreshOptions = pendingOptionsRefresh
    let refreshRoles = pendingRolesRefresh
    let refreshMcp = pendingMcpRefresh
    let refreshVisibility = pendingVisibilityRefresh
    guard refreshOptions || refreshRoles || refreshMcp || refreshVisibility else { return }
    pendingOptionsRefresh = false
    pendingRolesRefresh = false
    pendingMcpRefresh = false
    pendingVisibilityRefresh = false
    if refreshOptions { controller.load(background: true) }
    if refreshRoles { controller.loadAgentRoles() }
    if refreshMcp { controller.loadMcp() }
    if refreshVisibility { controller.loadVisibility() }
  }

  // The form loads its options when its view loads, so it is embedded only once prefs are in place.
  private func embedForm() {
    addChild(navigation)
    navigation.view.frame = view.bounds
    navigation.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(navigation.view)
    navigation.didMove(toParent: self)
  }

  // A pushed picker takes the edge swipe back to the form first.
  var allowsPageSwipeBack: Bool { navigation.viewControllers.count <= 1 }

  // A pushed form covers Home's destination: waiting for its viewDidAppear to adopt the
  // composer would deadlock navigation. Close the form with the native transition instead.
  var relays: Bool { params.relay == true && params.sendHandoff != false && params.pushed != true }

  private func wire() {
    input.forwarded = { [weak self] name, body in
      guard let self else { return }
      switch name {
      case "send": controller.submit(body)
      case "relayReady": relayReady()
      case "contentHeight": controller.setComposerHeight(body["height"] as? CGFloat ?? 64)
      case "mentionBrowse": browseMentions(body)
      case "optionChange": controller.composerOptionChanged(body)
      default: break
      }
    }
    controller.restoreDraft = { [weak self] token in
      self?.draftSubmitted = false
      self?.input.restoreDraft(token: token)
    }
    controller.showMessage = { LodyToastOverlay.shared.show(message: $0, kind: $1) }
    controller.onBeforeRetry = { [weak self] in
      guard let self, self.service.persistShare else { return }
      DataRuntime.current?.recoverIfRestartLimitReached()
    }
    controller.onCancel = { [weak self] in self?.close() }
    let prefsKey = CreateSessionService.prefsKey(userId: params.userId, workspaceId: params.workspaceId)
    controller.onPrefs = { [weak self] prefs in
      guard let self else { return }
      if service.persistShare, service.workspaceMode(params.workspaceId) == .plaintext {
        try? ShareStore.writePrefs(prefs)
      }
      service.writePrefs(prefsKey, prefs)
    }
    controller.onSelection = { [weak self] form in self?.selectionChanged(form) }
    controller.onSubmit = { [weak self] draft, payload in
      guard let draft else { return }
      self?.submit(draft, payload)
    }
    let workspaceId = params.workspaceId
    controller.loadCachedOptions = { [weak self] in
      guard let self else { return nil }
      return await service.cachedOptions(params.userId, workspaceId, nil)
    }
    controller.loadOptions = { [weak self] in
      guard let self else { throw CancellationError() }
      let options = try await service.options(workspaceId, nil)
      if service.persistShare, service.workspaceMode(workspaceId) == .plaintext {
        try? ShareStore.writeOptions(options, target: CreateLogic.chatTarget, merge: true)
      }
      return options
    }
    controller.loadCachedRoles = { [weak self] in
      guard let self else { return nil }
      return await service.cachedRoles(params.userId, workspaceId)
    }
    controller.loadRoles = { [weak self] in
      guard let self else { throw CancellationError() }
      let roles = try await service.roles(workspaceId)
      if service.persistShare, service.workspaceMode(workspaceId) == .plaintext {
        try? ShareStore.writeRoles(roles, userId: params.userId, workspaceId: workspaceId)
      }
      return roles
    }
    controller.loadMcpCatalog = { [weak self] in
      guard let self else { throw CancellationError() }
      return try await service.mcpCatalog(workspaceId)
    }
    controller.loadProjectGroups = { [weak self] in
      guard let self else { throw CancellationError() }
      let groups = try await service.projectGroups(workspaceId)
      if service.persistShare, service.workspaceMode(workspaceId) == .plaintext {
        try? ShareStore.writeProjectGroups(groups, userId: params.userId, workspaceId: workspaceId)
      }
      return groups
    }
    controller.loadProjectVisibility = { [weak self] in
      guard let self else { throw CancellationError() }
      return try await service.projectVisibility(params.userId, workspaceId)
    }
    if service.persistShare {
      controller.liveCatalog = { [params] in
        let state = (HomeController.current?.source ?? .live).state
        guard state.userId == params.userId, state.workspaceId == params.workspaceId else { return nil }
        return state.catalog.createCatalogUpdate
      }
    }
    controller.loadRepositories = { [weak self] in
      guard let self else { throw CancellationError() }
      return try await service.repositories(workspaceId).compactMap(CreateSessionService.githubProject)
    }
    controller.loadCachedBranches = { [weak self, params] repo in
      guard let self else { return nil }
      return await service.cachedBranches(params.userId, params.workspaceId, repo)
    }
    controller.loadBranches = { [weak self] repo, page in
      guard let self else { throw CancellationError() }
      return try await service.branches(workspaceId, repo, page)
    }
    controller.onBranches = { [weak self, params] repo, branches in
      guard let self else { return }
      service.persistBranches(params.userId, params.workspaceId, repo, branches)
      guard service.persistShare, service.workspaceMode(params.workspaceId) == .plaintext else { return }
      try? ShareStore.writeBranches(branches, repo: repo, userId: params.userId, workspaceId: params.workspaceId)
    }
    controller.browseProject = { machineId in
      await DirectoryController.browse(workspaceId: workspaceId, initialMachineId: machineId)
    }
    controller.refreshAgent = { [weak self] agent, progress in
      await self?.refreshCapabilities(agent, progress: progress)
    }
  }

  /// "Refresh <agent>" from the run-config sheet: the machine re-read Settings › Agents runs (every
  /// model's options), with its per-model progress and the same outcome toast, including the
  /// sign-in-on-that-computer warning. The form then reads options again.
  private func refreshCapabilities(_ agent: CreationAgent, progress: @escaping @MainActor (String) -> Void) async {
    let scopeKey = "\(params.userId):\(params.workspaceId)"
    let observer = NotificationCenter.default.addObserver(forName: .lodyProviderRefreshProgress, object: nil, queue: .main) { note in
      guard let value = note.object as? RuntimeContract.AgentProviderRefreshProgress,
            note.userInfo?["scopeKey"] as? String == scopeKey,
            value.machineId == agent.machineId, value.id == agent.id else { return }
      MainActor.assumeIsolated {
        progress(AgentProviderSections.refreshProgress(modelName: value.modelName, index: value.index, total: value.total))
      }
    }
    let target = ProviderTarget(workspaceId: params.workspaceId, machineId: agent.machineId, id: agent.id, readModelOptions: true)
    let result: Result<ProviderProbe, Error>
    do { result = .success(try await service.probeProvider(target)) } catch { result = .failure(error) }
    NotificationCenter.default.removeObserver(observer)
    let outcome = AgentProvidersController.refreshOutcome(result, name: agent.name)
    LodyToastOverlay.shared.show(message: outcome.message, kind: outcome.kind)
  }

  private func configure() async {
    let prefs = await service.readPrefs(CreateSessionService.prefsKey(userId: params.userId, workspaceId: params.workspaceId))
    let mode = service.workspaceMode(params.workspaceId)
    controller.form = CreateSessionForm(
      userId: params.userId,
      workspaceId: params.workspaceId,
      projects: params.projects.filter(CreateSessionForm.isCreatableProject),
      machineIds: params.machineIds,
      machineNames: params.machineNames,
      machineOs: params.machineOs,
      machineOwners: params.machineOwners,
      workspaceEncrypted: mode == .e2ee,
      prefs: prefs
    )
    controller.form.open(
      projectId: params.projectId, context: params.context, seeded: params.initialSelection,
      pullRequestRepoKey: params.pullRequestRepoKey, liveCatalog: controller.liveCatalog?()
    )
    if let text = params.initialText, !text.isEmpty { input.composer.setInitialDraft(text) }
    if let attachments = params.initialAttachmentsJSON, !attachments.isEmpty { input.composer.setInitialAttachments(attachments) }
    persistDraft()
  }

  static func draftKey(userId: String, workspaceId: String) -> String { "create-draft:v1:" + CreateJSON.encode([userId, workspaceId]) }

  /// The typed new-chat text is kept per account and workspace, as a conversation's draft is.
  /// Shared content opens its own page and leaves the stored draft alone; encrypted workspaces
  /// never write plaintext.
  private func persistDraft() {
    guard service.persistShare, service.workspaceMode(params.workspaceId) == .plaintext,
      params.initialText?.isEmpty != false, params.initialAttachmentsJSON?.isEmpty != false else { return }
    let key = Self.draftKey(userId: params.userId, workspaceId: params.workspaceId)
    let store = LocalStore.shared
    let generation = store.generation
    input.composer.onDraftChange = { [weak self] text in
      guard let self, !self.draftSubmitted else { return }
      LocalStore.queue.async { try? store.write(key, text, generation: generation) }
    }
    input.composer.onDraftSubmit = { [weak self] id, text in
      guard let self, !self.draftSubmitted else { return }
      let draft = OutboxDraft(key: key, text: text)
      LocalStore.queue.async { try? store.stageDraft(draft, generation: generation) }
      self.submittedDraft = (id, draft)
    }
    LocalStore.queue.async { [weak self] in
      guard let text = try? store.read(key), !text.isEmpty else { return }
      DispatchQueue.main.async { self?.input.composer.setStoredDraft(text) }
    }
  }

  private func selectionChanged(_ form: CreateSessionForm) {
    let page = form.current
    prompts?.show(project: !page.chat && !page.projectId.isEmpty)
    if page.options?.availability == "online", let agent = page.agent,
       capabilityConfig != agent.id {
      capabilityConfig = agent.id
      capabilityTask?.cancel()
      capabilityTask = Task { [weak self] in
        guard let self else { return }
        try? await service.refreshCapability(params.workspaceId, agent.id)
      }
    }
    guard form.selectedProjectAccess == .allowed, let machineId = page.machine?.id, !machineId.isEmpty else {
      mentions = nil
      input.composer.mentionStore = nil
      input.composer.setMentionItems("null")
      return
    }
    let source = MentionSource(
      workspaceId: form.workspaceId, projectId: page.chat ? nil : page.projectId.nilIfEmpty, machineId: machineId,
      agentConfigId: page.agent?.id, cliType: page.agent?.cliType, agentType: page.agent?.agentType
    )
    guard mentions?.source != source || mentions?.userId != form.userId else { return }
    let store = MentionCatalogStore(source: source, userId: form.userId)
    store.changed = { [weak self, weak store] in
      guard let self, let store, mentions === store else { return }
      input.composer.setMentionItems(store.composerItemsJSON())
    }
    mentions = store
    input.composer.mentionStore = store
    input.composer.setMentionItems(store.composerItemsJSON())
    store.preload()
  }

  private var mentionSequence = 0

  private func browseMentions(_ body: [String: Any]) {
    guard let store = mentions, let category = body["category"] as? String,
          MentionCatalogStore.categories.contains(category) else { return }
    let picker = MentionPickerController(
      category: category, query: body["query"] as? String ?? "", store: store, initial: store.catalog(category)
    ) { [weak self] item in
      guard let self else { return }
      mentionSequence += 1
      let result: [String: Any] = [
        "id": String(mentionSequence), "path": item.path,
        "item": (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(item))) ?? NSNull(),
      ]
      let data = (try? JSONSerialization.data(withJSONObject: result)) ?? Data()
      input.composer.setMentionResult(String(decoding: data, as: UTF8.self))
      if let page = parent, let container = page.navigationController { container.popToViewController(page, animated: true) }
    }
    LodyShell.shared.pushNative(
      picker, title: String(localized: String.LocalizationValue("native.chat.mention." + (ChatMentionItem.labels[category] ?? category)), bundle: .lody), from: self
    )
  }

  private func submit(_ draft: CreateSessionDraft, _ payload: [String: Any]) {
    guard !opening,
          E2EESessionStore.shared.allowsWorkspaceContent(draft.workspaceId, mode: service.workspaceMode(draft.workspaceId)) else {
      return controller.submissionFailed()
    }
    let built = CreateDraftRecord(draft: draft, payload: payload)
    let userId = params.userId, workspaceId = params.workspaceId
    let failed = built.record?.with(phase: .failed, reason: String(localized: "send.error.draftSaveShort", bundle: .lody))
    let task: Task<Void, Error>
    let submitted = submittedDraft?.id == payload["id"] as? String ? submittedDraft?.value : nil
    do { task = try service.submit(user: userId, workspace: workspaceId, json: built.recordJSON, submitted: submitted) }
    catch { controller.submissionFailed(); return }
    draftSubmitted = true
    submittedDraft = nil
    onSubmitted?()
    Task { [service] in
      if (try? await task.value) != nil { NotificationOfferController.offerAfterSend(); return }
      guard let failed else { return }
      _ = try? await service.submit(user: userId, workspace: workspaceId, json: String(decoding: (try? JSONEncoder().encode(failed)) ?? Data(), as: UTF8.self)).value
    }
    created = built.created
    guard relays, input.relayPayload != nil else {
      if let onCreated {
        opening = true
        Task {
          // A pushed form hands over to the conversation prepared beneath it: the sent text flies
          // into its bubble while the form fades, never sliding back like a return to Home.
          do {
            try await onCreated(built.created as! [String: Any])
            opening = false
            close(crossfade: params.pushed == true)
          } catch {
            opening = false
            controller.submissionFailed()
            LodyToastOverlay.shared.show(message: String(localized: "session.toast.openFailed", bundle: .lody), kind: .error)
          }
        }
      } else { LodyShell.shared.finish(from: self, value: built.created); close() }
      return
    }
    opening = true
    Task {
      do {
        if let onCreated { try await onCreated(built.created as! [String: Any]) }
        else { try await LodyShell.shared.callback(from: self, name: "onCreated", value: built.created ?? NSNull()) }
      } catch {
        guard opening, (error as NSError).localizedDescription != "request_reset" else { return }
        opening = false
        created = nil
        controller.submissionFailed()
        LodyToastOverlay.shared.show(message: String(localized: "session.toast.openFailed", bundle: .lody), kind: .error)
        return
      }
      opening = false
    }
  }

  private func relayReady() {
    guard let created else { return }
    LodyShell.shared.finish(from: self, value: created)
    close()
  }

  private func close(crossfade: Bool = false) {
    LodyShell.shared.close(from: self, crossfade: crossfade)
  }
}

private extension String {
  var nilIfEmpty: String? { isEmpty ? nil : self }
}
