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

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        switch model.phase {
        case .form, .submitting:
          VStack(alignment: .leading, spacing: 8) {
            Label(
              String(localized: "e2ee.invite.join.heading", bundle: .lody),
              systemImage: "lock.shield"
            )
            .font(.headline)
            Text(String(localized: "e2ee.invite.join.body", bundle: .lody))
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }

          if model.hasPrefilledInvite {
            VStack(alignment: .leading, spacing: 6) {
              Text(String(localized: "e2ee.invite.join.readyLabel", bundle: .lody))
                .font(.subheadline.weight(.medium))
              Text(
                model.hasSecret
                  ? String(localized: "e2ee.invite.join.secretAttached", bundle: .lody)
                  : String(localized: "e2ee.invite.join.noSecret", bundle: .lody)
              )
              .font(.footnote)
              .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
          } else {
            VStack(alignment: .leading, spacing: 8) {
              Text(String(localized: "e2ee.invite.join.pasteLabel", bundle: .lody))
                .font(.subheadline.weight(.medium))
              TextField(
                String(localized: "e2ee.invite.join.pastePlaceholder", bundle: .lody),
                text: $model.inviteLinkInput
              )
              .textInputAutocapitalization(.never)
              .autocorrectionDisabled()
              .padding(12)
              .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
              .accessibilityIdentifier("e2ee.invite.join.input")
            }
          }

          if let errorMessage = model.errorMessage {
            Text(errorMessage)
              .font(.footnote)
              .foregroundStyle(Color(uiColor: .systemRed))
          }

          Button {
            Task { await model.submit() }
          } label: {
            HStack {
              if model.phase == .submitting {
                ProgressView().padding(.trailing, 4)
              }
              Text(String(localized: "e2ee.invite.join.submit", bundle: .lody))
                .fontWeight(.semibold)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
          }
          .buttonStyle(LodyProminentButtonStyle())
          .disabled(model.phase == .submitting)
          .accessibilityIdentifier("e2ee.invite.join.submit")

        case .waiting(_, _, let safetyNumber):
          waitingView(
            title: String(localized: "e2ee.invite.join.waitingTitle", bundle: .lody),
            bodyText: String(localized: "e2ee.invite.join.waitingBody", bundle: .lody),
            symbol: "hourglass",
            safetyNumber: safetyNumber
          )

        case .awaitingKeys(_, let safetyNumber):
          waitingView(
            title: String(localized: "e2ee.invite.join.awaitingKeysTitle", bundle: .lody),
            bodyText: String(localized: "e2ee.invite.join.awaitingKeysBody", bundle: .lody),
            symbol: "key.horizontal.fill",
            safetyNumber: safetyNumber
          )

        case .approved:
          VStack(alignment: .leading, spacing: 14) {
            Label(
              String(localized: "e2ee.invite.join.approvedTitle", bundle: .lody),
              systemImage: "checkmark.shield.fill"
            )
            .font(.headline)
            .foregroundStyle(Color(uiColor: .systemGreen))

            Text(String(localized: "e2ee.invite.join.approvedBody", bundle: .lody))
              .font(.subheadline)
              .foregroundStyle(.secondary)

            if let errorMessage = model.errorMessage {
              Text(errorMessage)
                .font(.footnote)
                .foregroundStyle(Color(uiColor: .systemRed))
            }

            Button {
              Task { await model.openApprovedWorkspace() }
            } label: {
              HStack {
                if model.isOpeningWorkspace {
                  ProgressView().padding(.trailing, 4)
                }
                Text(
                  model.errorMessage != nil
                    ? String(localized: "e2ee.invite.join.retryOpenWorkspace", bundle: .lody)
                    : String(localized: "e2ee.invite.join.openWorkspace", bundle: .lody)
                )
                .fontWeight(.semibold)
              }
              .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(LodyProminentButtonStyle())
            .disabled(model.isOpeningWorkspace)
            .accessibilityIdentifier("e2ee.invite.join.openWorkspace")
          }

        case .rejected(_, let expired):
          VStack(alignment: .leading, spacing: 14) {
            Label(
              expired
                ? String(localized: "e2ee.invite.join.expiredTitle", bundle: .lody)
                : String(localized: "e2ee.invite.join.rejectedTitle", bundle: .lody),
              systemImage: "xmark.shield.fill"
            )
            .font(.headline)
            .foregroundStyle(Color(uiColor: .systemRed))
            .accessibilityIdentifier("e2ee.invite.join.rejectedTitle")

            Text(
              expired
                ? String(localized: "e2ee.invite.join.expiredBody", bundle: .lody)
                : String(localized: "e2ee.invite.join.rejectedBody", bundle: .lody)
            )
            .font(.subheadline)
            .foregroundStyle(.secondary)

            Button {
              model.resetToForm()
            } label: {
              Text(String(localized: "e2ee.invite.join.tryAgain", bundle: .lody))
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(LodyProminentButtonStyle())
            .accessibilityIdentifier("e2ee.invite.join.tryAgain")

            Button {
              model.leaveWaiting()
            } label: {
              Text(String(localized: "e2ee.invite.join.closeButton", bundle: .lody))
                .fontWeight(.medium)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.borderless)
            .accessibilityIdentifier("e2ee.invite.join.close")
          }

        case .revoked:
          VStack(alignment: .leading, spacing: 14) {
            Label(
              String(localized: "e2ee.invite.join.revokedTitle", bundle: .lody),
              systemImage: "exclamationmark.shield.fill"
            )
            .font(.headline)
            .foregroundStyle(Color(uiColor: .systemRed))

            Text(String(localized: "e2ee.invite.join.revokedBody", bundle: .lody))
              .font(.subheadline)
              .foregroundStyle(.secondary)

            Button {
              model.resetToForm()
            } label: {
              Text(String(localized: "e2ee.invite.join.tryAgain", bundle: .lody))
                .fontWeight(.semibold)
                .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(LodyProminentButtonStyle())
            .accessibilityIdentifier("e2ee.invite.join.tryAgain")
          }
        }
      }
      .padding(20)
    }
    .background(Color(uiColor: .lodyGround))
    .onAppear { model.resumePollingIfNeeded() }
    .onDisappear { model.stopPolling() }
    .onReceive(NotificationCenter.default.publisher(for: .lodyE2EESessionStoreDidChange).receive(on: RunLoop.main)) { _ in
      model.syncFromSessionStore()
    }
  }

  @ViewBuilder
  private func waitingView(
    title: String,
    bodyText: String,
    symbol: String,
    safetyNumber: String?
  ) -> some View {
    VStack(alignment: .leading, spacing: 14) {
      Label(title, systemImage: symbol)
        .font(.headline)
      Text(bodyText)
        .font(.subheadline)
        .foregroundStyle(.secondary)

      if let safetyNumber, !safetyNumber.isEmpty {
        VStack(alignment: .leading, spacing: 6) {
          Text(String(localized: "e2ee.safetyNumber.title", bundle: .lody))
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Text(safetyNumber)
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
            .accessibilityIdentifier("e2ee.invite.join.safetyNumber")
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
      }

      if let errorMessage = model.errorMessage {
        Text(errorMessage)
          .font(.footnote)
          .foregroundStyle(Color(uiColor: .systemRed))
      }

      if let lastCheckedAt = model.lastCheckedAt {
        Text(
          String.localizedStringWithFormat(
            String(localized: "e2ee.invite.join.lastChecked", bundle: .lody),
            lastCheckedAt.formatted(date: .omitted, time: .shortened)
          )
        )
        .font(.caption)
        .foregroundStyle(.secondary)
      }

      Button {
        Task { await model.refreshStatus() }
      } label: {
        HStack {
          if model.isCheckingStatus {
            ProgressView().padding(.trailing, 4)
          }
          Text(
            model.isCheckingStatus
              ? String(localized: "e2ee.gate.refreshing", bundle: .lody)
              : String(localized: "e2ee.invite.join.refreshButton", bundle: .lody)
          )
          .fontWeight(.semibold)
        }
        .frame(maxWidth: .infinity, minHeight: 44)
      }
      .buttonStyle(LodyProminentButtonStyle())
      .disabled(model.isCheckingStatus)
      .accessibilityIdentifier("e2ee.invite.join.refresh")

      Button {
        model.leaveWaiting()
      } label: {
        Text(String(localized: "e2ee.invite.join.closeButton", bundle: .lody))
          .fontWeight(.medium)
          .frame(maxWidth: .infinity, minHeight: 44)
      }
      .buttonStyle(.borderless)
      .accessibilityIdentifier("e2ee.invite.join.close")

      Text(String(localized: "e2ee.invite.join.closeHint", bundle: .lody))
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .center)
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
        default: return .init(workspaceId: workspaceId, state: .awaitingApproval)
        }
      }
    )
    let invite = E2EEPendingInvite(workspace: workspaceId, inviteId: "preview", offerJson: nil, secret: nil)
    let page = E2EEInviteJoinController(pendingInvite: scenario == "paste" ? nil : invite, service: service)
    if !["paste", "accept"].contains(scenario) {
      Task { @MainActor in
        await page.model.submit()
        if scenario != "waiting" { await page.model.refreshStatus() }
      }
    }
    return page
  }
}
