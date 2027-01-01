import GoogleSignIn
import LodyCore
import LodyDesignSystem
import UIKit

/// One scene owns the runtime and the application coordinators, independently of page lifetimes.
@MainActor
public final class LodyApplication {
  public static let shared = LodyApplication()
  private let accent = LodyAccentLifecycle()
  private let activities = ConversationActivities()
  private let homeWidgets = HomeWidgetCoordinator()
  private let push = PushLifecycle()

  private struct PendingSessionLink {
    let id: UUID
    let workspace: String?
    let session: String
    let user: String?
    let fallbackURL: URL?
  }

  public func launch(_ application: UIApplication, options: [UIApplication.LaunchOptionsKey: Any]?) {
    MobileLodyClientFactory.enforceRustLinkedIfRequired()
    if CommandLine.arguments.contains("-UITestDisableAnimations") {
      UIView.setAnimationsEnabled(false)
    }
    _ = accent.application(application, didFinishLaunchingWithOptions: options)
    _ = push.application(application, didFinishLaunchingWithOptions: options)
  }
  public func active() {
    if !LodyUIVerify.enabled { AuthSession.shared.setMembershipForeground(true) }
    accent.applicationDidBecomeActive(.shared)
    push.applicationDidBecomeActive(.shared)
    let auth = AuthSession.shared.snapshot
    shares.requestWake(ready: auth.localReady && !auth.busy)
    if !LodyUIVerify.enabled {
      LodyAppIcon.publishMark()
      homeWidgets.activate()
      activities.handleDidBecomeActive()
      presentEncryptionLink()
    }
  }
  public func pushToken(_ data: Data) { PushNotifications.shared.deviceToken(data) }
  public func pushRegistrationFailed() { DiagnosticsStore.shared.record("notification", "apns_registration_failed") }
  public func background() {
    AuthSession.shared.setMembershipForeground(false)
    push.applicationDidEnterBackground(.shared)
    if !LodyUIVerify.enabled {
      homeWidgets.background()
      activities.handleDidEnterBackground()
    }
  }
  public func geometryChanged(in scene: UIWindowScene) { HomeController.current?.geometryChanged(in: scene) }

  private let runtime = DataRuntime(localStore: .shared)
  private var observers: [NSObjectProtocol] = []
  private var onboarding: LodyPageController?
  private var firstRunWorkspace: LodyPageController?
  private weak var naming: FirstRunWorkspaceController?
  /// The first-run page already handed over, which can still be waiting or sliding away.
  private weak var leftPage: LodyPageController?
  /// Hides the empty Home from a signed-out launch until sign-in is up.
  private weak var launchCover: UIView?
  private var link: PendingSessionLink?
  private var pendingEncryptionLink: EncryptionLink?
  private weak var encryptionPage: LodyPageController?
  private var linkTimeoutTask: Task<Void, Never>?
  private var lastRuntimeLive = false
  private let shares = NativeShareCoordinator()

  private func configureCacheVault() {
    WorkspaceCacheVault.shared.configureRust(writes: runtime.backendKind == .rust) { account, workspace, create in
      try KeychainKekCustody.shared.cacheKey(accountId: account, workspaceId: workspace, create: create)
    }
  }

  public func start(in window: UIWindow) {
    precondition(observers.isEmpty, "Lody supports one active scene")
    var speech: ComposerDictating?
    if #available(iOS 26.0, *) { speech = SpeechDictation.shared }
    ComposerDictator.defaultEngine = DictationFixture.engine ?? speech
    ContentPreview.clearAll()
    if LodyUIVerify.offline { URLProtocol.registerClass(OfflineProbe.self) }
    lodyApplyWindowAccent()
    runtime.hostWindow = window
    DataRuntime.current = runtime
    configureCacheVault()
    runtime.onRuntimeStart = { [weak self] in self?.configureCacheVault() }
    runtime.onWidgetInputsChanged = { [weak self] in
      guard !LodyUIVerify.enabled else { return }
      self?.homeWidgets.reconcile()
    }
    AuthSession.shared.presenter = { LodyShell.shared.presenter }
    AuthSession.shared.lockRuntime = { [weak self] reason in
      self?.runtime.lockE2EE(.allWorkspaces(reason))
    }
    AuthSession.shared.stopRuntime = { [weak self] in
      self?.homeWidgets.invalidate()
      self?.clearPendingLinkTimeout()
      if self?.pendingEncryptionLink?.recipient != nil { self?.pendingEncryptionLink = nil }
      if let page = self?.encryptionPage { LodyShell.shared.close(from: page) }
      if self?.link?.user != nil { self?.link = nil }
      E2EESessionStore.shared.clearAll()
      SessionPreviewCache.shared.clearAll()
      LodyImagePipeline.clearAuthenticatedMemoryCache()
      MobileTelemetry.shared.reconcile(accountId: nil)
      self?.runtime.stop()
    }
    AuthSession.shared.clearRuntimeStorage = {
      await RuntimeStorageCleanup.signOut()
    }
    AuthSession.shared.lockWorkspace = { [weak self] accountId, workspaceId in
      guard let runtime = self?.runtime, runtime.userId == accountId else { return }
      runtime.lockE2EE(.workspace(WorkspaceId(workspaceId), .memberRemoved))
    }
    AuthSession.shared.removeWorkspaceStorage = { accountId, workspaceId in
      await RuntimeStorageCleanup.removeWorkspaceStorage(accountId: accountId, workspaceId: workspaceId)
    }
    OutboxSession.shared.attach(runtime)
    shares.prepareDelivery = { [weak self] workspaceId, userId in
      guard let self else { return }
      self.runtime.recoverIfRestartLimitReached()
      guard self.runtime.workspace == workspaceId else { return }
      self.runtime.billing.warm(workspace: workspaceId, user: userId)
    }
    CatalogSession.shared.attach(runtime)
    for name in [Notification.Name.lodyAuthDidChange, .lodyCatalogDidChange, .lodyE2EESessionStoreDidChange, .lodyE2EERefreshDidChange, UIApplication.didBecomeActiveNotification] {
      observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
        MainActor.assumeIsolated { self?.reconcile() }
      })
    }
    observers.append(NotificationCenter.default.addObserver(forName: .lodyWorkspaceEncryptionObserved, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard !LodyUIVerify.enabled else { return }
        self?.homeWidgets.reconcile()
      }
    })
    // After `CatalogSession`, which has cleared the list by now.
    observers.append(NotificationCenter.default.addObserver(forName: .lodyE2EEWorkspaceDidClose, object: nil, queue: .main) { note in
      guard let id = note.userInfo?["workspaceId"] as? String else { return }
      MainActor.assumeIsolated {
        guard !LodyUIVerify.enabled, SessionSource.live.state.workspaceId == id else { return }
        SessionPreviewCache.shared.clearAll()
        LodyImagePipeline.clearAuthenticatedMemoryCache()
        LodyShell.shared.popToRoot()
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyDataRuntimeEvent, object: nil, queue: .main) { [weak self] note in
      let info = note.userInfo
      guard info?["session"] == nil && info?["sessionId"] == nil else { return }
      let optionsChanged = info?["creationOptionsChanged"] as? Bool == true && info?["shareOptionsChanged"] as? Bool != false
      let live = info?["state"] as? String == "live"
      MainActor.assumeIsolated {
        guard let self else { return }
        let becameLive = live && !self.lastRuntimeLive
        self.lastRuntimeLive = live
        guard optionsChanged || becameLive, !LodyUIVerify.enabled else { return }
        self.shares.refreshSnapshot()
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyRolesChanged, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard !LodyUIVerify.enabled else { return }
        self?.shares.refreshSnapshot()
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyPreferencesDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard !LodyUIVerify.enabled else { return }
        self?.runtime.applyBackendPreference()
        self?.activities.refresh()
      }
    })
    observers.append(NotificationCenter.default.addObserver(forName: .lodyAppIconDidChange, object: nil, queue: .main) { [weak self] _ in
      MainActor.assumeIsolated {
        guard !LodyUIVerify.enabled else { return }
        self?.activities.redrawMark()
        self?.homeWidgets.redrawMark()
      }
    })
    PushNotifications.shared.onClickAvailable = { [weak self] in self?.reconcile() }
    if LodyUIVerify.enabled {
      NativeDebug.start(in: window)
    } else {
      LodyShell.shared.start(in: window, content: HomeController())
      if case .success(nil) = Result(catching: AuthKeychain.read) {
        let cover = UIView(frame: window.bounds)
        cover.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cover.backgroundColor = LoginPalette.page
        window.addSubview(cover)
        launchCover = cover
      }
      AuthSession.shared.start()
    }
  }

  public func continueUserActivity(_ activity: NSUserActivity) {
    guard activity.activityType == NSUserActivityTypeBrowsingWeb,
          let url = activity.webpageURL else { return }
    switch AppLink.parse(url.absoluteString) {
    case .session(let workspace, let session):
      acceptSessionLink(workspace: workspace, session: session, fallbackURL: url)
    case .today, .e2eeInvite, .e2eePairing:
      open(url)
    default:
      UIApplication.shared.open(url)
    }
  }

  public func open(_ url: URL) {
    if GIDSignIn.sharedInstance.handle(url) { return }
    guard let destination = AppLink.parse(url.absoluteString) else { return }
    switch destination {
    case .share:
      let auth = AuthSession.shared.snapshot
      shares.requestWake(ready: auth.localReady && !auth.busy)
    case .session(let workspace, let session):
      let fallback = url.scheme?.lowercased() == "https" ? url : nil
      acceptSessionLink(workspace: workspace, session: session, fallbackURL: fallback)
    case .today(let workspace, let userId, let date, let focus):
      TodayCoordinator.shared.openDeepLink(workspaceId: workspace, ownerUserId: userId, date: date, focus: focus)
    case .e2eeInvite, .e2eePairing:
      pendingEncryptionLink = EncryptionLink(destination: destination, recipient: AuthSession.shared.snapshot.account?.user.id)
      presentEncryptionLink()
    case .page(let id, let params):
      if id == "debug" { NativeDebug.open(params); return }
      var fields: [String: Any] = params
      if id == "activity" {
        let state = SessionSource.live.state
        fields["userId"] = state.userId; fields["workspaceId"] = state.workspaceId
      }
      let json = SessionController.json(fields)
      LodyShell.shared.openPage(id, params: json, from: nil)
    }
  }

  // Keep the fragment in memory across cold auth restore, including a required
  // login. A link received by an existing account cannot follow an account switch.
  struct EncryptionLink {
    let destination: AppLink
    var recipient: String?

    func canPresent(user: String?, ready: Bool) -> Bool {
      guard ready, let user, !user.isEmpty else { return false }
      return recipient == nil || recipient == user
    }

    @MainActor func confirmation(user: String?, ready: Bool) -> UIViewController? {
      guard canPresent(user: user, ready: ready) else { return nil }
      switch destination {
      case .e2eeInvite(let workspace, let id, let offer, let secret):
        return E2EEInviteJoinController(pendingInvite: .init(
          workspace: workspace, inviteId: id, offerJson: offer, secret: secret
        ))
      case .e2eePairing(let code): return E2EEPairingController(initialCode: code, typesCode: true)
      default: return nil
      }
    }
  }

  // A manual scanner entry can win the race with a deferred sheet transition.
  func consumePairingCode() -> String? {
    let auth = AuthSession.shared.snapshot
    guard let pending = pendingEncryptionLink, case .e2eePairing(let code) = pending.destination,
          pending.canPresent(user: auth.account?.user.id, ready: auth.localReady && !auth.busy) else { return nil }
    pendingEncryptionLink = nil
    return code
  }

  private func presentEncryptionLink() {
    guard let pending = pendingEncryptionLink, !LodyUIVerify.enabled else { return }
    let auth = AuthSession.shared.snapshot
    guard auth.localReady, !auth.busy, let user = auth.account?.user.id else { return }
    if let recipient = pending.recipient, user != recipient { pendingEncryptionLink = nil; return }
    // Bind cold links as soon as login resolves, even if presentation must wait.
    pendingEncryptionLink?.recipient = user
    guard onboarding == nil, encryptionPage == nil, UIApplication.shared.applicationState == .active,
          let presenter = LodyShell.shared.presenter, presenter.viewIfLoaded?.window != nil else { return }
    if let transition = presenter.transitionCoordinator,
       transition.animate(alongsideTransition: nil, completion: { [weak self] _ in
         DispatchQueue.main.async { self?.presentEncryptionLink() }
       }) { return }
    guard let controller = pending.confirmation(user: user, ready: auth.localReady && !auth.busy) else { return }
    pendingEncryptionLink = nil
    let page = LodyShell.shared.presentNative(controller, title: controller.title ?? "", grabber: true)
    encryptionPage = page
    page.onClose = { [weak self] in
      self?.encryptionPage = nil
      DispatchQueue.main.async { self?.reconcile() }
    }
  }

  public func openSessionLink(workspace: String?, session: String, fallbackURL: URL? = nil) {
    acceptSessionLink(workspace: workspace, session: session, fallbackURL: fallbackURL)
  }

  private func acceptSessionLink(workspace: String?, session: String, fallbackURL: URL?) {
    clearPendingLinkTimeout()
    link = PendingSessionLink(
      id: UUID(),
      workspace: workspace,
      session: session,
      user: AuthSession.shared.snapshot.account?.user.id,
      fallbackURL: fallbackURL
    )
    if NativeHomeFixture.active { routeNotification() }
    else { reconcile() }
  }

  private func reconcile() {
    guard !LodyUIVerify.enabled else { return }
    let auth = AuthSession.shared.snapshot
    if auth.localReady && (auth.account == nil || !auth.busy) { homeWidgets.reconcile() }
    guard auth.localReady, !auth.busy else { return }
    activities.refresh()
    if auth.account == nil {
      clearPendingLinkTimeout()
      E2EESessionStore.shared.clearAll()
      SessionPreviewCache.shared.clearAll()
      LodyImagePipeline.clearAuthenticatedMemoryCache()
      MobileTelemetry.shared.reconcile(accountId: nil)
      shares.stop()
      guard onboarding == nil else { return }
      let regular = HomeController.current?.traitCollection.horizontalSizeClass == .regular
      // A sheet left open would be waiting behind the next account's first page.
      if firstRunWorkspace == nil { LodyShell.shared.popToRoot() }
      let signIn = OnboardingController()
      signIn.appeared = { [weak self] in
        // The next account starts on Chats, where its first computer is offered.
        HomeController.current?.selectTab(.chats)
        guard let cover = self?.launchCover else { return }
        // Around the iPad sheet this fades the dimmed Home in.
        UIView.animate(withDuration: LodyMotion.base) { cover.alpha = 0 } completion: { _ in cover.removeFromSuperview() }
      }
      let page = LodyShell.shared.presentNative(signIn, title: "", dismissible: false,
        style: regular ? "formSheet" : "overFullScreen", headerShown: false, animated: launchCover == nil, replacing: firstRunWorkspace, backward: true)
      firstRunWorkspace = nil
      onboarding = page
      page.onClose = { [weak self] in self?.onboarding = nil; self?.reconcile() }
      return
    }
    if let account = auth.account {
      launchCover?.removeFromSuperview()
      presentEncryptionLink()
      MobileTelemetry.shared.reconcile(accountId: account.user.id)
      reconcileFirstRunWorkspace(account)
    }
    routeNotification()
    shares.reconcile()
  }

  /// Moves a signed-in account on from sign-in. One confirmed to have no workspace names one before
  /// anything else. An encryption link goes first: it may be the invitation that gives it a workspace.
  private func reconcileFirstRunWorkspace(_ account: AuthAccount) {
    guard encryptionPage == nil, pendingEncryptionLink == nil else {
      if let page = onboarding { LodyShell.shared.close(from: page) }
      return
    }
    if !account.workspaces.isEmpty {
      guard naming?.isCreating != true else { return }
      leaveFirstRun(created: false)
      return
    }
    guard firstRunWorkspace == nil else { return }
    guard account.workspacesComplete == true else {
      if let page = onboarding { LodyShell.shared.close(from: page) }
      return
    }
    let userId = account.user.id
    let controller = FirstRunWorkspaceController(
      email: account.user.email, name: account.user.name,
      create: { try await AuthSession.shared.createWorkspace(name: $0) },
      created: { [weak self] in
        guard AuthSession.shared.snapshot.account?.user.id == userId else { return }
        CatalogSession.shared.selectWorkspace($0.id)
        self?.leaveFirstRun(created: true)
      },
      signOut: { Task { await AuthSession.shared.logout() } }
    )
    let regular = HomeController.current?.traitCollection.horizontalSizeClass == .regular
    let page = LodyShell.shared.presentNative(controller, title: "", dismissible: false,
      style: regular ? "formSheet" : "overFullScreen", headerShown: false, replacing: onboarding)
    onboarding = nil
    firstRunWorkspace = page
    naming = controller
    page.onClose = { [weak self] in self?.firstRunWorkspace = nil; self?.reconcile() }
  }

  private func leaveFirstRun(created: Bool) {
    guard let page = firstRunWorkspace ?? onboarding, page !== leftPage else { return }
    leftPage = page
    HomeController.current?.firstRun?.leave(page, created: created)
  }

  private var unlockRequest: String?

  private func routeNotification() {
    let pending = PushNotifications.shared.readPending()
    let activeLink = link
    guard activeLink != nil || pending?["route"] != nil else { return }
    let state = SessionSource.live.state
    let auth = AuthSession.shared.snapshot
    let e2eeIds = Set((auth.account?.workspaces ?? []).filter { $0.resolvedMode == .e2ee }.map(\.id))
    let context: NotificationNavigation.Context
    if NativeHomeFixture.active {
      context = NativeHomeFixture.routingContext()
    } else {
      context = NotificationNavigation.Context(
        ready: auth.localReady && !auth.busy,
        userId: auth.account?.user.id ?? "",
        workspaces: auth.account?.workspaces.map { ($0.id, $0.slug) } ?? [],
        selectedId: state.workspaceId,
        loading: state.loading,
        connected: state.connected,
        sessionIds: Set(state.catalog.sessions.map(\.id)),
        e2eeWorkspaceIds: e2eeIds,
        unlockedE2EEWorkspaceIds: E2EESessionStore.shared.unlockedWorkspaceIds,
        pendingE2EEWorkspaceIds: e2eeIds.filter {
          let store = E2EESessionStore.shared
          return store.state(for: $0) == nil || store.refreshingWorkspaceIds.contains($0)
        }
      )
    }

    let destination: NotificationNavigation.Destination
    if let activeLink {
      destination = NotificationNavigation.resolve(
        workspace: activeLink.workspace,
        session: activeLink.session,
        recipient: activeLink.user,
        context: context
      )
    } else if let route = pending?["route"] {
      destination = NotificationNavigation.resolve(route: route, recipient: pending?["userId"], context: context)
    } else {
      return
    }

    switch destination {
    case .wait:
      if let activeLink { schedulePendingLinkTimeout(for: activeLink) }
      return
    case .workspace(let id):
      if let activeLink { schedulePendingLinkTimeout(for: activeLink) }
      if NativeHomeFixture.active {
        try! NativeHomeFixture.apply("selectWorkspace", ["workspaceId": id])
        routeNotification()
      } else { CatalogSession.shared.selectWorkspace(id) }
      return
    case .unlockWorkspace(let id):
      if let activeLink { schedulePendingLinkTimeout(for: activeLink) }
      let request = activeLink?.id.description ?? pending?["id"]
      guard let request, unlockRequest != request else { return }
      unlockRequest = request
      DiagnosticsStore.shared.record("notification", "navigation_unlock_required", fields: [:])
      E2EESessionStore.shared.requestUnlock(workspaceId: id)
      return
    case .session(let id):
      clearPendingLinkTimeout()
      DiagnosticsStore.shared.record("notification", "navigation_opened", fields: [:])
      LodyShell.shared.openSessionFromExternal(id)
    case .discard(let failure):
      clearPendingLinkTimeout()
      DiagnosticsStore.shared.record("notification", "navigation_rejected", fields: ["reason": failure.rawValue])
      showRouteFailureToast(failure, fallbackURL: activeLink?.fallbackURL)
    }
    unlockRequest = nil
    if activeLink != nil { link = nil }
    else if let id = pending?["id"] { PushNotifications.shared.acknowledge(id) }
  }

  private func schedulePendingLinkTimeout(for pending: PendingSessionLink) {
    guard linkTimeoutTask == nil else { return }
    let linkId = pending.id
    let fallbackURL = pending.fallbackURL
    linkTimeoutTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: 15_000_000_000)
      guard !Task.isCancelled, let self, self.link?.id == linkId else { return }
      self.link = nil
      self.linkTimeoutTask = nil
      DiagnosticsStore.shared.record("notification", "navigation_rejected", fields: ["reason": "timeout"])
      self.showRouteFailureToast(.sessionMissing, fallbackURL: fallbackURL)
    }
  }

  private func clearPendingLinkTimeout() {
    linkTimeoutTask?.cancel()
    linkTimeoutTask = nil
  }

  private func showRouteFailureToast(_ failure: NotificationNavigation.Failure, fallbackURL: URL?) {
    let message: String
    let kind: LodyToastKind
    if failure == .encryptedWorkspace {
      message = String(localized: "workspace.e2ee.unsupported", bundle: .lody)
      kind = .warning
    } else {
      let keys: [NotificationNavigation.Failure: String] = [
        .wrongAccount: "wrongAccount",
        .unknownRoute: "unknown",
        .noWorkspace: "noWorkspace",
        .sessionMissing: "gone",
      ]
      let key = keys[failure] ?? "unknown"
      message = String(localized: String.LocalizationValue("notifications.route." + key), bundle: .lody)
      kind = .error
    }
    if let fallbackURL {
      LodyToastOverlay.shared.show(
        message: message,
        kind: kind,
        actionTitle: String(localized: "session.preview.openInSafari", bundle: .lody)
      ) {
        UIApplication.shared.open(fallbackURL)
      }
    } else {
      LodyToastOverlay.shared.show(message: message, kind: kind)
    }
  }
}
