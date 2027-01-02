import LodyCore
import SwiftUI
import UIKit

@MainActor
struct E2EEInviteJoinService {
  var join: @MainActor (RuntimeContract.E2eeInviteJoinParams) async throws -> RuntimeContract.E2eeInviteJoinResult
  var status: @MainActor (String) async throws -> RuntimeContract.E2eeStateEvent

  init(
    join: @escaping @MainActor (RuntimeContract.E2eeInviteJoinParams) async throws -> RuntimeContract.E2eeInviteJoinResult,
    status: @escaping @MainActor (String) async throws -> RuntimeContract.E2eeStateEvent = { workspaceId in
      RuntimeContract.E2eeStateEvent(workspaceId: workspaceId, state: .awaitingApproval)
    }
  ) {
    self.join = join
    self.status = status
  }

  static var live: E2EEInviteJoinService {
    E2EEInviteJoinService(
      join: { params in
        let runtime = try DataRuntime.requireCurrent()
        return try await runtime.performE2EE(RuntimeContract.Calls.E2eeInviteJoin.self, params)
      },
      status: { workspaceId in
        if let cached = E2EESessionStore.shared.state(for: workspaceId), cached.isUnlocked {
          return RuntimeContract.E2eeStateEvent(
            workspaceId: workspaceId,
            state: .unlocked,
            genesisHash: cached.genesisHash,
            epoch: cached.epoch,
            deviceId: cached.deviceId,
            safetyNumber: cached.safetyNumber
          )
        }
        let runtime = try DataRuntime.requireCurrent()
        let event = try await runtime.performE2EE(
          RuntimeContract.Calls.E2eeRefresh.self,
          RuntimeContract.E2eeStatusParams(workspaceId: workspaceId)
        )
        switch event.state {
        case .unlocked:
          if runtime.workspace == workspaceId {
            E2EESessionStore.shared.apply(event)
          }
        case .awaitingKeys, .revoked:
          E2EESessionStore.shared.apply(event)
        case .awaitingApproval:
          if E2EESessionStore.shared.state(for: workspaceId)?.kind != .awaitingApproval {
            E2EESessionStore.shared.apply(event)
          }
        case .plaintext, .locked, .upgradeRequired, .error:
          break
        }
        return event
      }
    )
  }
}

@MainActor
final class E2EEInviteJoinViewModel: ObservableObject {
  enum Phase: Equatable {
    case form
    case submitting
    case waiting(requestId: String, workspaceId: String, safetyNumber: String?)
    case awaitingKeys(workspaceId: String, safetyNumber: String?)
    case approved(workspaceId: String)
    case rejected(workspaceId: String, expired: Bool)
    case revoked(workspaceId: String)
  }

  @Published var inviteLinkInput: String = ""
  @Published var phase: Phase = .form
  @Published var errorMessage: String?
  @Published var isCheckingStatus = false
  @Published var isOpeningWorkspace = false
  @Published var lastCheckedAt: Date?

  var openWorkspace: (@MainActor (String) async -> Bool)?
  var closePage: (@MainActor () -> Void)?

  private var pendingInvite: E2EEPendingInvite?
  private let service: E2EEInviteJoinService
  private let pollIntervalNanoseconds: UInt64
  private var pollTask: Task<Void, Never>?

  init(
    pendingInvite: E2EEPendingInvite?,
    service: E2EEInviteJoinService,
    pollIntervalNanoseconds: UInt64 = 5_000_000_000
  ) {
    self.pendingInvite = pendingInvite
    self.service = service
    self.pollIntervalNanoseconds = pollIntervalNanoseconds
  }

  /// The preview has no account of its own.
  var previewEmail: String?

  var email: String? { previewEmail ?? E2EEGuide.email }

  func workspace() -> String {
    E2EEGuide.workspace(activeWorkspaceId ?? pendingInvite?.workspace)
  }

  var hasPrefilledInvite: Bool { pendingInvite != nil }

  var prefilledInviteId: String { pendingInvite?.inviteId ?? "" }

  var hasSecret: Bool { pendingInvite?.secret != nil }

  var activeWorkspaceId: String? {
    switch phase {
    case .waiting(_, let workspaceId, _),
         .awaitingKeys(let workspaceId, _),
         .approved(let workspaceId),
         .rejected(let workspaceId, _),
         .revoked(let workspaceId):
      return workspaceId
    case .form, .submitting:
      return nil
    }
  }

  var activeSafetyNumber: String? {
    switch phase {
    case .waiting(_, _, let safetyNumber),
         .awaitingKeys(_, let safetyNumber):
      return safetyNumber
    case .form, .submitting, .approved, .rejected, .revoked:
      return nil
    }
  }

  private var isPollingPhase: Bool {
    switch phase {
    case .waiting, .awaitingKeys: return true
    case .form, .submitting, .approved, .rejected, .revoked: return false
    }
  }

  func submit() async {
    guard phase == .form else { return }
    errorMessage = nil
    let params: RuntimeContract.E2eeInviteJoinParams
    if let pending = pendingInvite {
      params = RuntimeContract.E2eeInviteJoinParams(
        workspaceId: pending.workspace,
        inviteToken: pending.inviteId,
        memberOffer: pending.offerJson,
        shareSecret: pending.secret,
        deviceLabel: UIDevice.current.name
      )
    } else {
      let trimmed = inviteLinkInput.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else {
        errorMessage = String(localized: "e2ee.invite.join.emptyLink", bundle: .lody)
        return
      }
      // Clear raw pasted input immediately so any `#s=` secret never lingers in UI state.
      inviteLinkInput = ""
      guard case .e2eeInvite(let workspace, let inviteId, let offerJson, let secret) = AppLink.parseInviteInput(trimmed) else {
        errorMessage = String(localized: "e2ee.invite.join.failed", bundle: .lody)
        return
      }
      params = RuntimeContract.E2eeInviteJoinParams(
        workspaceId: workspace,
        inviteToken: inviteId,
        memberOffer: offerJson,
        shareSecret: secret,
        deviceLabel: UIDevice.current.name
      )
    }
    phase = .submitting
    do {
      let result = try await service.join(params)
      lastCheckedAt = nil
      phase = .waiting(
        requestId: result.requestId,
        workspaceId: result.workspaceId,
        safetyNumber: result.safetyNumber
      )
      startPolling()
    } catch {
      phase = .form
      errorMessage = String(localized: "e2ee.invite.join.failed", bundle: .lody)
    }
  }

  func refreshStatus() async {
    guard isPollingPhase, let workspaceId = activeWorkspaceId, !isCheckingStatus else { return }
    isCheckingStatus = true
    defer { isCheckingStatus = false }
    do {
      let event = try await service.status(workspaceId)
      guard isPollingPhase, activeWorkspaceId == workspaceId else { return }
      lastCheckedAt = Date()
      applyStatusEvent(event)
    } catch {
      guard isPollingPhase, activeWorkspaceId == workspaceId else { return }
      errorMessage = String(localized: "e2ee.invite.join.refreshFailed", bundle: .lody)
    }
  }

  func applyStatusEvent(_ event: RuntimeContract.E2eeStateEvent) {
    guard isPollingPhase, let workspaceId = activeWorkspaceId, event.workspaceId == workspaceId else { return }
    let existingSafety = activeSafetyNumber
    let resolvedSafety = event.safetyNumber.flatMap { $0.isEmpty ? nil : $0 } ?? existingSafety
    switch event.state {
    case .unlocked:
      stopPolling()
      errorMessage = nil
      phase = .approved(workspaceId: workspaceId)
    case .awaitingKeys:
      errorMessage = nil
      phase = .awaitingKeys(workspaceId: workspaceId, safetyNumber: resolvedSafety)
    case .awaitingApproval:
      errorMessage = nil
      if case .waiting(let requestId, _, _) = phase {
        phase = .waiting(requestId: requestId, workspaceId: workspaceId, safetyNumber: resolvedSafety)
      }
    case .revoked:
      stopPolling()
      errorMessage = nil
      switch event.reason {
      case "member_join_rejected":
        phase = .rejected(workspaceId: workspaceId, expired: false)
      case "member_join_expired":
        phase = .rejected(workspaceId: workspaceId, expired: true)
      default:
        phase = .revoked(workspaceId: workspaceId)
      }
    case .error:
      errorMessage = String(localized: "e2ee.invite.join.refreshFailed", bundle: .lody)
    case .plaintext, .locked, .upgradeRequired:
      break
    }
  }

  func syncFromSessionStore(_ store: E2EESessionStore = .shared) {
    guard isPollingPhase, let workspaceId = activeWorkspaceId,
          let state = store.state(for: workspaceId) else { return }
    let event = RuntimeContract.E2eeStateEvent(
      workspaceId: state.workspaceId,
      state: state.kind,
      genesisHash: state.genesisHash,
      epoch: state.epoch,
      deviceId: state.deviceId,
      safetyNumber: state.safetyNumber,
      reason: state.reason,
      requiresRecovery: state.requiresRecovery
    )
    applyStatusEvent(event)
  }

  func leaveWaiting() {
    stopPolling()
    closePage?()
  }

  func openApprovedWorkspace() async {
    guard case .approved(let workspaceId) = phase, !isOpeningWorkspace else { return }
    isOpeningWorkspace = true
    errorMessage = nil
    defer { isOpeningWorkspace = false }
    let opened = await (openWorkspace?(workspaceId) ?? false)
    if !opened {
      errorMessage = String(localized: "e2ee.invite.join.openWorkspaceFailed", bundle: .lody)
    }
  }

  func resetToForm() {
    stopPolling()
    pendingInvite = nil
    inviteLinkInput = ""
    errorMessage = nil
    lastCheckedAt = nil
    phase = .form
  }

  func resumePollingIfNeeded() {
    syncFromSessionStore()
    guard isPollingPhase, pollTask == nil else { return }
    startPolling()
  }

  func stopPolling() {
    pollTask?.cancel()
    pollTask = nil
  }

  private func startPolling() {
    stopPolling()
    guard isPollingPhase, pollIntervalNanoseconds > 0 else { return }
    let interval = pollIntervalNanoseconds
    pollTask = Task { @MainActor [weak self] in
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: interval)
        guard !Task.isCancelled, let self, self.isPollingPhase else { return }
        await self.refreshStatus()
      }
    }
  }
}

private struct E2EEInviteJoinContentView: View {
  @ObservedObject var model: E2EEInviteJoinViewModel
  @State private var copiedMessage: String?
  /// Set only by a tap, so the check every few seconds does not change the button.
  @State private var isRefreshing = false
  @FocusState private var linkFocused: Bool
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  /// For changes that move what is around them, so Reduce Motion makes them at once.
  private var moving: Animation? { reduceMotion ? nil : .smooth(duration: 0.3) }

  var body: some View {
    ZStack {
      if case .approved = model.phase {
        welcome.modifier(E2EEStateTransition())
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 20) { content }
              .id(model.phase.stage)
              .modifier(E2EEStateTransition())
            if model.phase.stage != .form { errorText }
          }
          .padding(20)
          .frame(maxWidth: 520, alignment: .leading)
          .frame(maxWidth: .infinity)
        }
      }
    }
    .lodyBottomBar(ground: Color(uiColor: .lodyGround)) {
      VStack(spacing: 4) { actions }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .frame(maxWidth: 520)
        .frame(maxWidth: .infinity)
    }
    .background(Color(uiColor: .lodyGround))
    .animation(moving, value: model.phase.stage)
    .animation(moving, value: model.errorMessage)
    .onChange(of: model.phase.stage) { stage in
      if stage == .approved { UINotificationFeedbackGenerator().notificationOccurred(.success) }
    }
    .onChange(of: model.isCheckingStatus) { checking in
      if !checking { isRefreshing = false }
    }
    .onAppear { model.resumePollingIfNeeded() }
    .onDisappear { model.stopPolling() }
    .onReceive(NotificationCenter.default.publisher(for: .lodyE2EESessionStoreDidChange).receive(on: RunLoop.main)) { _ in
      model.syncFromSessionStore()
    }
  }

  @ViewBuilder
  private var errorText: some View {
    if let errorMessage = model.errorMessage {
      Text(errorMessage)
        .font(.subheadline)
        .foregroundStyle(Color(uiColor: .systemRed))
        .transition(.opacity)
    }
  }

  /// Placed from the top, so an error under the title does not move it.
  private var welcome: some View {
    GeometryReader { page in
      ScrollView {
        VStack(spacing: 20) {
          Image(systemName: "checkmark.circle.fill")
            .font(.system(size: 76))
            .foregroundStyle(Color(uiColor: .systemGreen))
            .accessibilityHidden(true)
          Text(E2EEGuide.text("e2ee.invite.join.approvedTitle", model.workspace()))
            .font(.title.weight(.bold))
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("e2ee.invite.join.title")
          errorText
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, 20)
        .padding(.top, page.size.height * 0.22)
        .padding(.bottom, 20)
        .frame(maxWidth: .infinity)
      }
    }
  }

  @ViewBuilder
  private var content: some View {
    switch model.phase {
    case .form, .submitting:
      heading(
        E2EEGuide.text("e2ee.invite.join.heading", model.workspace()),
        String(localized: "e2ee.invite.join.body", bundle: .lody)
      )
      if !model.hasPrefilledInvite {
        VStack(alignment: .leading, spacing: 8) {
          Text(String(localized: "e2ee.invite.join.pasteLabel", bundle: .lody))
            .font(.subheadline.weight(.medium))
          TextField(
            String(localized: "e2ee.invite.join.pastePlaceholder", bundle: .lody),
            text: $model.inviteLinkInput
          )
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .e2eeField()
          .focused($linkFocused)
          .accessibilityIdentifier("e2ee.invite.join.input")
        }
      }
      errorText
      if let email = model.email {
        Label(E2EEGuide.text("e2ee.invite.join.signedInAs", email), systemImage: "person.crop.circle")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }

    case .waiting(_, _, let safetyNumber):
      heading(
        String(localized: "e2ee.invite.join.waitingTitle", bundle: .lody),
        E2EEGuide.text("e2ee.invite.join.waitingBody", model.workspace())
      )
      VStack(alignment: .leading, spacing: 4) {
        if let email = model.email {
          DisclosureGroup {
            message(E2EEGuide.text("e2ee.invite.join.remindMessage", model.workspace(), email))
            copyMessageButton(E2EEGuide.text("e2ee.invite.join.remindMessage", model.workspace(), email))
              .buttonStyle(.bordered)
              .frame(maxWidth: .infinity, alignment: .leading)
          } label: {
            disclosureLabel("e2ee.invite.join.remind")
          }
        }
        safetyCode(safetyNumber)
      }
      requestStatus

    case .awaitingKeys(_, let safetyNumber):
      heading(
        E2EEGuide.text("e2ee.invite.join.awaitingKeysTitle", model.workspace()),
        E2EEGuide.text("e2ee.invite.join.awaitingKeysBody", model.workspace())
      )
      safetyCode(safetyNumber)
      requestStatus

    case .approved:
      EmptyView()

    case .rejected(_, let expired):
      heading(
        expired
          ? String(localized: "e2ee.invite.join.expiredTitle", bundle: .lody)
          : String(localized: "e2ee.invite.join.rejectedTitle", bundle: .lody),
        String(localized: "e2ee.invite.join.newLinkBody", bundle: .lody),
        id: "e2ee.invite.join.rejectedTitle"
      )
      message(newLinkMessage)

    case .revoked:
      heading(
        String(localized: "e2ee.invite.join.revokedTitle", bundle: .lody),
        String(localized: "e2ee.invite.join.newLinkBody", bundle: .lody)
      )
      message(newLinkMessage)
    }
  }

  @ViewBuilder
  private var actions: some View {
    switch model.phase {
    case .form, .submitting:
      let retry = model.errorMessage != nil && model.hasPrefilledInvite
      primaryButton(
        retry ? String(localized: "common.retry", bundle: .lody) : String(localized: "e2ee.invite.join.submit", bundle: .lody),
        busy: model.phase == .submitting,
        id: "e2ee.invite.join.submit"
      ) {
        // The keyboard would cover what went wrong with the link.
        linkFocused = false
        await model.submit()
      }
      // Above the keyboard of a small iPhone, a second button would cover the link field.
      if !linkFocused {
        plainButton("e2ee.invite.join.notNow", id: "e2ee.invite.join.notNow", action: model.leaveWaiting)
          .disabled(model.phase == .submitting)
      }

    case .waiting, .awaitingKeys:
      primaryButton(
        isRefreshing
          ? String(localized: "e2ee.gate.refreshing", bundle: .lody)
          : String(localized: "e2ee.gate.refreshButton", bundle: .lody),
        busy: isRefreshing, id: "e2ee.invite.join.refresh"
      ) {
        isRefreshing = true
        await model.refreshStatus()
        // An automatic check was already running, so this tap waits for its answer.
        if !model.isCheckingStatus { isRefreshing = false }
      }
      plainButton("common.close", id: "e2ee.invite.join.close", action: model.leaveWaiting)

    case .approved:
      primaryButton(
        model.errorMessage != nil
          ? String(localized: "common.retry", bundle: .lody)
          : E2EEGuide.text("e2ee.invite.join.openWorkspace", model.workspace()),
        busy: model.isOpeningWorkspace, id: "e2ee.invite.join.openWorkspace"
      ) { await model.openApprovedWorkspace() }

    case .rejected, .revoked:
      copyMessageButton(newLinkMessage)
        .buttonStyle(LodyFloatingProminentButtonStyle())
      plainButton("e2ee.invite.join.tryAgain", id: "e2ee.invite.join.tryAgain", action: model.resetToForm)
      plainButton("common.close", id: "e2ee.invite.join.close", action: model.leaveWaiting)
    }
  }

  private var newLinkMessage: String {
    E2EEGuide.text("e2ee.invite.join.newLinkMessage", model.workspace())
  }

  private func heading(_ title: String, _ body: String, id: String = "e2ee.invite.join.title") -> some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(title)
        .font(.title2.weight(.bold))
        .accessibilityAddTraits(.isHeader)
        .accessibilityIdentifier(id)
      Text(body).foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private func disclosureLabel(_ key: String) -> some View {
    Text(E2EEGuide.text(key))
      .fontWeight(.medium)
      .foregroundStyle(Color(uiColor: .label))
      .multilineTextAlignment(.leading)
      .frame(minHeight: 44)
      .accessibilityIdentifier(key)
  }

  private func message(_ text: String) -> some View {
    Text(text)
      .textSelection(.enabled)
      .padding(14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
  }

  private func copyMessageButton(_ text: String) -> some View {
    Button {
      UIPasteboard.general.string = text
      copiedMessage = text
    } label: {
      E2EECopyLabel(title: String(localized: "e2ee.invite.join.copyMessage", bundle: .lody), copied: copiedMessage == text)
        .fontWeight(.semibold)
        .frame(maxWidth: model.phase.asksForNewLink ? CGFloat.infinity : nil, minHeight: 44)
    }
    .accessibilityIdentifier("e2ee.invite.join.copyMessage")
  }

  /// Closed at first: the code is read out only to someone who calls to check the request.
  @ViewBuilder
  private func safetyCode(_ code: String?) -> some View {
    if let code, !code.isEmpty {
      DisclosureGroup {
        VStack(alignment: .leading, spacing: 10) {
          Text(E2EEGuide.text("e2ee.safetyNumber.readOut", model.workspace()))
            .font(.subheadline)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
          E2EESafetyCodeView(code: code)
            .accessibilityIdentifier("e2ee.invite.join.safetyNumber")
        }
      } label: {
        disclosureLabel("e2ee.invite.join.showCode")
      }
    }
  }

  /// The time line keeps its height before the first check, so the page does not move.
  private var requestStatus: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(String(localized: "e2ee.invite.join.closeHint", bundle: .lody))
      Text(
        E2EEGuide.text(
          "e2ee.invite.join.lastChecked", (model.lastCheckedAt ?? Date()).formatted(date: .omitted, time: .shortened)
        )
      )
      .opacity(model.lastCheckedAt == nil ? 0 : 1)
      .accessibilityHidden(model.lastCheckedAt == nil)
    }
    .font(.footnote)
    .foregroundStyle(.secondary)
  }

  private func primaryButton(
    _ title: String, busy: Bool, id: String, action: @escaping @MainActor () async -> Void
  ) -> some View {
    Button {
      Task { await action() }
    } label: {
      E2EEBusyLabel(title: title, busy: busy)
        .fontWeight(.semibold)
        .lineLimit(2)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, minHeight: 44)
    }
    .buttonStyle(LodyFloatingProminentButtonStyle())
    .disabled(busy)
    .animation(.smooth(duration: 0.3), value: busy)
    .accessibilityIdentifier(id)
  }

  private func plainButton(_ key: String, id: String, action: @escaping @MainActor () -> Void) -> some View {
    Button(action: action) {
      Text(E2EEGuide.text(key))
        .fontWeight(.medium)
        .frame(maxWidth: .infinity, minHeight: 44)
    }
    .buttonStyle(.borderless)
    .transition(.e2eeSwap)
    .accessibilityIdentifier(id)
  }
}

private extension E2EEInviteJoinViewModel.Phase {
  /// The page a phase shows. Sending keeps the form, and a poll that only brings a new safety code
  /// keeps the page, so neither animates.
  enum Stage {
    case form, waiting, awaitingKeys, approved, rejected, revoked
  }

  var stage: Stage {
    switch self {
    case .form, .submitting: return .form
    case .waiting: return .waiting
    case .awaitingKeys: return .awaitingKeys
    case .approved: return .approved
    case .rejected: return .rejected
    case .revoked: return .revoked
    }
  }

  var asksForNewLink: Bool {
    switch self {
    case .rejected, .revoked: return true
    case .form, .submitting, .waiting, .awaitingKeys, .approved: return false
    }
  }
}

@MainActor
final class E2EEInviteJoinController: UIViewController {
  let model: E2EEInviteJoinViewModel

  init(
    pendingInvite: E2EEPendingInvite? = E2EESessionStore.shared.consumePendingInvite(),
    service: E2EEInviteJoinService = .live
  ) {
    self.model = E2EEInviteJoinViewModel(pendingInvite: pendingInvite, service: service)
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "e2ee.invite.join.title", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .lodyGround
    model.openWorkspace = { [weak self] workspaceId in
      let beforeAccountId = AuthSession.shared.snapshot.account?.user.id
      await AuthSession.shared.refreshWorkspaceModes()
      guard let beforeAccountId,
            let account = AuthSession.shared.snapshot.account,
            account.user.id == beforeAccountId,
            account.workspaces.contains(where: { $0.id == workspaceId }) else {
        return false
      }
      CatalogSession.shared.selectWorkspace(workspaceId)
      guard let self else { return true }
      LodyShell.shared.close(from: self)
      return true
    }
    model.closePage = { [weak self] in
      guard let self else { return }
      LodyShell.shared.close(from: self)
    }
    let host = UIHostingController(rootView: E2EEInviteJoinContentView(model: model))
    addChild(host)
    host.view.translatesAutoresizingMaskIntoConstraints = false
    host.view.backgroundColor = .clear
    view.addSubview(host.view)
    NSLayoutConstraint.activate([
      host.view.topAnchor.constraint(equalTo: view.topAnchor),
      host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
    ])
    host.didMove(toParent: self)
  }
}

@MainActor
enum E2EEInviteJoinPreview {
  /// `paste` starts without a link; every other name is where the request ends up after Accept.
  static func make(scenario: String) -> UIViewController {
    // Its own id, so a state another preview left in the session store cannot move this page on.
    let workspaceId = "ws-e2ee-invite-preview"
    let service = E2EEInviteJoinService(
      join: { _ in
        .init(
          requestId: "preview", workspaceId: workspaceId, status: "pending",
          safetyNumber: "39382 23797 47255 08153 28098 46495"
        )
      },
      status: { _ in
        switch scenario {
        case "keys": return .init(workspaceId: workspaceId, state: .awaitingKeys)
        case "approved": return .init(workspaceId: workspaceId, state: .unlocked)
        case "declined": return .init(workspaceId: workspaceId, state: .revoked, reason: "member_join_rejected")
        case "expired": return .init(workspaceId: workspaceId, state: .revoked, reason: "member_join_expired")
        case "removed": return .init(workspaceId: workspaceId, state: .revoked)
        default: return .init(workspaceId: workspaceId, state: .awaitingApproval)
        }
      }
    )
    let invite = E2EEPendingInvite(workspace: workspaceId, inviteId: "preview", offerJson: nil, secret: nil)
    let page = E2EEInviteJoinController(pendingInvite: scenario == "paste" ? nil : invite, service: service)
    page.model.previewEmail = "lin@example.test"
    if !["paste", "accept"].contains(scenario) {
      Task { @MainActor in
        await page.model.submit()
        if scenario != "waiting" { await page.model.refreshStatus() }
      }
    }
    return page
  }
}
