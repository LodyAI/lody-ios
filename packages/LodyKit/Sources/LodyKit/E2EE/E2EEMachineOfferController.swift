import LodyCore
import UIKit

// The legacy WebView schema only has create/poll/cancel, and polling there can
// approve a machine. Keep explicit approval strictly on the native RPC.
enum NativeMachineOffer: RuntimeCall {
  static let method = RuntimeContract.Calls.E2eeMachineOffer.method
  static let timeout = RuntimeContract.Calls.E2eeMachineOffer.timeout

  struct Params: Encodable, Sendable {
    enum Operation: String, Encodable { case create, poll, approve, cancel }
    let operation: Operation
    let workspaceId: String
    var offerId: String?
    var machineId: String?
    var ttlMs: Int?
    var deploymentUrl: String?
    var ingressUrl: String?
    var confirmationSummary: String?
    var machineLocation: String?
  }

  struct Result: Decodable, Sendable {
    let status: String
    var offerId: String?
    var cliCommand: String?
    var offer: String?
    var expiresAt: Double?
    var machineId: String?
    var machineName: String?
    var autoApproved: Bool?
    var confirmationSummary: String?
    var machineLocation: String?
  }

  static func result(_ value: RuntimeContract.CallResult) -> Result? {
    guard let reply = RuntimeContract.Calls.E2eeMachineOffer.result(value) else { return nil }
    return Result(status: reply.status, offerId: reply.offerId, cliCommand: reply.cliCommand,
                  machineId: reply.machineId, machineName: reply.machineName, autoApproved: reply.autoApproved)
  }
}

enum MachineOfferPollOutcome: String {
  case pending, claimed, registered, expired, cancelled
  case macMismatch = "mac_mismatch"
  case claimSecretLost = "claim_secret_lost"

  init?(status: String) {
    switch status {
    case "offered": self = .pending
    case "awaiting_approval": self = .claimed
    default: self.init(rawValue: status)
    }
  }
}

@MainActor
enum EncryptedMachinePairing {
  typealias Call = @MainActor (NativeMachineOffer.Params) async throws -> NativeMachineOffer.Result
  static let lifetime = 30 * 60

  static func live(userId: String, workspaceId: String) -> MachinePairingService {
    service(workspaceId: workspaceId) { params in
      guard let runtime = DataRuntime.current, runtime.backendKind == .rust,
            runtime.userId == userId, runtime.workspace == workspaceId,
            AuthSession.shared.snapshot.account?.user.id == userId,
            E2EESessionStore.shared.isUnlocked(workspaceId) else { throw WorkspaceContentError.blocked }
      return try await runtime.performE2EE(NativeMachineOffer.self, params)
    }
  }

  static func service(workspaceId: String, call: @escaping Call) -> MachinePairingService {
    MachinePairingService(
      create: {
        let limit = Date().addingTimeInterval(TimeInterval(lifetime))
        let reply = try await call(.init(operation: .create, workspaceId: workspaceId, ttlMs: lifetime * 1000,
                                         deploymentUrl: BackendEnvironment.convex, ingressUrl: BackendEnvironment.worker))
        guard let id = reply.offerId, !id.isEmpty else { throw WorkspaceContentError.blocked }
        let words = (reply.cliCommand ?? "").split(separator: " ")
        let flag = words.firstIndex { $0 == "--e2ee-offer" || $0 == "--offer" }
        let token = reply.offer ?? flag.flatMap { words.indices.contains($0 + 1) ? String(words[$0 + 1]) : nil }
        // A local timer cannot extend a signed offer. Reject legacy create replies
        // without a deadline before issuing even the first poll.
        guard let token, let expiry = reply.expiresAt, expiry.isFinite,
              Date(timeIntervalSince1970: expiry / 1000) > Date(),
              ["pending", "offered"].contains(reply.status), reply.autoApproved != true else {
          _ = try? await call(.init(operation: .cancel, workspaceId: workspaceId, offerId: id))
          throw WorkspaceContentError.blocked
        }
        let deadline = min(limit, Date(timeIntervalSince1970: expiry / 1000))
        return .init(request: .init(id: id, status: .pending, expiresAt: deadline), token: token)
      },
      status: { id in
        let reply = try await call(.init(operation: .poll, workspaceId: workspaceId, offerId: id))
        return try pollRequest(id: id, reply: reply)
      },
      cancel: { id in
        _ = try? await call(.init(operation: .cancel, workspaceId: workspaceId, offerId: id))
      },
      approve: { claim in
        guard let machine = claim.machineId else { throw WorkspaceContentError.blocked }
        let id = claim.id
        let reply = try await call(.init(operation: .approve, workspaceId: workspaceId, offerId: id, machineId: machine,
                                         confirmationSummary: claim.confirmationSummary, machineLocation: claim.machineLocation))
        guard reply.status == "approved", reply.offerId == id, reply.machineId == machine,
              reply.autoApproved != true else { throw WorkspaceContentError.blocked }
        return .init(id: id, status: .registered, expiresAt: .distantFuture, machineId: machine)
      }
    )
  }

  static func pollRequest(id: String, reply: NativeMachineOffer.Result) throws -> MachinePairingService.Request? {
    guard reply.offerId == id, reply.autoApproved != true,
          let outcome = MachineOfferPollOutcome(status: reply.status) else {
      throw MachinePairingService.PollRejected()
    }
    let deadline = reply.expiresAt.map { Date(timeIntervalSince1970: $0 / 1000) } ?? Date.distantFuture
    switch outcome {
    case .pending:
      return .init(id: id, status: .pending, expiresAt: deadline)
    case .claimed:
      return .init(id: id, status: .claimed, expiresAt: deadline,
                   machineId: reply.machineId, machineName: reply.machineName,
                   confirmationSummary: reply.confirmationSummary, machineLocation: reply.machineLocation)
    case .registered:
      return .init(id: id, status: .registered, expiresAt: deadline)
    case .expired, .cancelled: return nil
    case .macMismatch, .claimSecretLost: throw MachinePairingService.PollRejected()
    }
  }

  static func preview(workspaceId: String, claimed: @escaping () -> Bool) -> MachinePairingService {
    service(workspaceId: workspaceId) { params in
      switch params.operation {
      case .create:
        return .init(status: "pending", offerId: "demo", cliCommand: "lody machine pair --e2ee-offer demo_offer",
                     expiresAt: Date().addingTimeInterval(TimeInterval(lifetime)).timeIntervalSince1970 * 1000)
      case .poll:
        if claimed() { return .init(status: "claimed", offerId: "demo", machineId: "demo-mac", machineName: "Studio Mac",
                                    confirmationSummary: "427 591", machineLocation: "Studio") }
        return .init(status: "pending", offerId: "demo")
      case .approve: return .init(status: "approved", offerId: "demo", machineId: params.machineId)
      case .cancel: return .init(status: "cancelled", offerId: "demo")
      }
    }
  }
}

/// Settings and the empty Home list use the same guide and approval state machine.
@MainActor
final class E2EEMachineOfferController: UIViewController {
  private let pairing: HomeMachinePairing
  private let observers = NotificationObservers()
  private let workspaceId: String
  private let userId: String
  private let previewMode: Bool

  init(workspaceId: String, previewMode: Bool = false, encrypted: Bool = true) {
    let user = AuthSession.shared.snapshot.account?.user.id ?? ""
    self.userId = user
    self.workspaceId = workspaceId
    self.previewMode = previewMode
    let service: MachinePairingService?
    if previewMode {
      service = encrypted ? EncryptedMachinePairing.preview(workspaceId: workspaceId, claimed: { false }) : nil
    } else if encrypted {
      service = EncryptedMachinePairing.live(userId: user, workspaceId: workspaceId)
    } else {
      service = MachinePairingCloud.service(userId: user, workspaceId: workspaceId)
    }
    pairing = HomeMachinePairing(service: service, encrypted: encrypted)
    super.init(nibName: nil, bundle: nil)
    title = String(localized: "home.onboarding.pairing.open", bundle: .lody)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    let guide = HomeOnboardingView(frame: view.bounds, pairing: pairing)
    guide.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    guide.share = { [weak self] items, source in
      let sheet = UIActivityViewController(activityItems: items, applicationActivities: nil)
      sheet.popoverPresentationController?.sourceView = source
      sheet.popoverPresentationController?.sourceRect = source.bounds
      self?.present(sheet, animated: true)
    }
    view.addSubview(guide)
    LodyScrollEdges.bind(guide.scrollView, to: self)
    guard !previewMode else { return }
    for event in [Notification.Name.lodyAuthDidChange, .lodyCatalogDidChange, .lodyE2EESessionStoreDidChange] {
      observers.observe(event) { [weak self] in self?.checkScope() }
    }
  }

  private func checkScope() {
    let state = SessionSource.live.state
    guard state.userId == userId, state.workspaceId == workspaceId,
          state.workspace?.resolvedMode == (pairing.encrypted ? .e2ee : .plaintext),
          !pairing.encrypted || E2EESessionStore.shared.isUnlocked(workspaceId) else {
      pairing.dismiss()
      pairing.setVisible(false)
      view.isHidden = true
      if view.window != nil { LodyShell.shared.close(from: self) }
      return
    }
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    if !previewMode { checkScope() }
    pairing.setVisible(!view.isHidden)
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    pairing.setVisible(false)
  }
}
