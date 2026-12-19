import Foundation
import LodyCore

@MainActor
struct MachinePairingService {
  struct PollRejected: Error {}

  struct Request: Decodable, Equatable {
    enum Status: String, Decodable { case pending, claimed, registered, cancelled, expired }

    let id: String
    let status: Status
    let expiresAt: Date
    var machineId: String?
    var machineName: String?
    var confirmationSummary: String?
    var machineLocation: String?
  }

  struct Created: Decodable {
    let request: Request
    let token: String
  }

  var create: () async throws -> Created
  var status: (String) async throws -> Request?
  var cancel: (String) async -> Void
  var approve: ((_ claim: Request) async throws -> Request)?
}

@MainActor
final class HomeMachinePairing {
  enum State: Equatable {
    case closed, creating, waiting(String, Date), signingIn(Date), connected, expired, manual, failed
    case approval(MachinePairingService.Request, Date), approving(Date)
  }

  private static let installer = "curl -fsSL 'https://api.lody.ai/install.sh' | sh -s -- --channel 'stable'"
  enum Platform { case shell, windows }
  private static let powershell = "& ([scriptblock]::Create((irm 'https://api.lody.ai/install.ps1'))) -Channel 'stable'"

  static func command(token: String, platform: Platform = .shell, encrypted: Bool = false) -> String? {
    guard !token.isEmpty, !token.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return nil }
    if encrypted {
      // Only an encoded offer can cross the shell boundary. Never run a server-provided command.
      guard token.utf8.allSatisfy({ byte in
        (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte)
          || [45, 46, 95, 61, 43, 47].contains(byte)
      }), !token.hasPrefix("-") else { return nil }
      // The stable installers don't accept pairing options. Install without signing in,
      // then pass the offer to the CLI, including clients spelling the flag --offer.
      switch platform {
      case .shell:
        return #"(\#(installer) --no-start && cli="${XDG_BIN_HOME:-$HOME/.local/bin}/lody" && set -- --e2ee-offer '\#(token)' && { "$cli" machine pair --help | grep -q -- --e2ee-offer || set -- --offer "$2"; } && "$cli" machine pair "$@")"#
      case .windows:
        return #"& { \#(powershell) -NoStart; if (!$?) { return }; $bin = if ($env:XDG_BIN_HOME) { $env:XDG_BIN_HOME } else { "$HOME\.local\bin" }; $cli = Join-Path $bin 'lody.cmd'; $flag = '--e2ee-offer'; if (!(& $cli machine pair --help | Select-String -SimpleMatch $flag)) { $flag = '--offer' }; & $cli machine pair $flag '\#(token)' }"#
      }
    }
    switch platform {
    case .shell: return "\(installer) --auth '\(token.replacingOccurrences(of: "'", with: "'\"'\"'"))'"
    case .windows: return "\(powershell) -Auth '\(token.replacingOccurrences(of: "'", with: "''"))'"
    }
  }

  var platform: Platform = .shell { didSet { changed?() } }
  let encrypted: Bool
  var changed: (() -> Void)?
  var ticked: (() -> Void)?
  private(set) var state: State = .closed { didSet { if state != oldValue { changed?() } } }
  private(set) var approvalRetryError = false
  private let service: MachinePairingService?
  private var visible = false
  private var dismissed = false
  private var generation = 0
  private var activeRequestId: String?
  private var observation: Task<Void, Never>?
  private var countdown: Timer?
  private var expiry: Timer?

  init(service: MachinePairingService?, encrypted: Bool = false) {
    self.encrypted = encrypted
    self.service = service
    if service == nil { state = encrypted ? .failed : .manual }
  }

  isolated deinit { stopRequest() }

  var supportsPairing: Bool { service != nil }
  var keepsGuide: Bool { state == .creating || activeRequestId != nil || state == .connected || state == .expired }

  var command: String? {
    switch state {
    case .waiting(let token, let expiresAt) where expiresAt > Date():
      return Self.command(token: token, platform: platform, encrypted: encrypted)
    case .manual where !encrypted:
      return platform == .shell ? Self.installer : "irm 'https://api.lody.ai/install.ps1' | iex"
    default: return nil
    }
  }

  var deadline: Date? {
    switch state {
    case .waiting(_, let expiresAt), .signingIn(let expiresAt), .approval(_, let expiresAt), .approving(let expiresAt):
      return expiresAt
    default: return nil
    }
  }

  func setVisible(_ visible: Bool) {
    guard self.visible != visible else { return }
    self.visible = visible
    guard supportsPairing else { return }
    if visible {
      if state == .closed, !dismissed { generate() }
      else { resumeObservation() }
    } else {
      pauseObservation()
    }
  }

  func dismiss() {
    dismissed = true
    stopRequest()
    state = .closed
  }

  func generate() {
    guard visible, let service, [.closed, .expired, .connected, .manual, .failed].contains(state) else { return }
    guard encrypted == (service.approve != nil) else { state = .failed; return }
    stopRequest()
    dismissed = false
    state = .creating
    let attempt = generation
    // Hiding the guide keeps this attempt. Dismissal or a scope change invalidates it.
    Task { [weak self] in
      do {
        let result = try await service.create()
        guard let self, self.generation == attempt else {
          await service.cancel(result.request.id)
          return
        }
        guard Self.command(token: result.token, encrypted: self.encrypted) != nil, !result.request.id.isEmpty else {
          if !result.request.id.isEmpty { Task { await service.cancel(result.request.id) } }
          self.state = self.encrypted ? .failed : .manual
          return
        }
        self.activeRequestId = result.request.id
        self.apply(result.request, token: result.token)
        self.resumeObservation()
      } catch {
        guard let self, self.generation == attempt else { return }
        self.state = self.encrypted ? .failed : .manual
      }
    }
  }

  static func isRetryableApprovalError(_ error: Error) -> Bool {
    if let failure = error as? RuntimeFailure {
      return failure.retryable || RuntimeError.isConnectionFailure(failure.code)
    }
    if RuntimeError.isConnectionFailure(error) {
      return true
    }
    if let code = (error as NSError).userInfo[DataRuntime.failureCodeKey] as? String {
      return RuntimeError.isConnectionFailure(code)
    }
    return false
  }

  // Only the explicit button action enters this path. Freeze the first claim on
  // screen until the user confirms that exact machine or cancels.
  func approve() {
    guard visible, let approve = service?.approve, let id = activeRequestId,
          case .approval(let claim, let deadline) = state, claim.id == id,
          let machineId = claim.machineId, deadline > Date() else { return }
    approvalRetryError = false
    state = .approving(deadline)
    let attempt = generation
    Task { [weak self] in
      do {
        guard let self, self.generation == attempt, deadline > Date() else { return }
        let request = try await approve(claim)
        guard self.generation == attempt else { return }
        guard request.id == id, request.status == .registered, request.machineId == machineId else {
          self.stopRequest()
          self.state = .failed
          return
        }
        self.finish(.connected)
      } catch {
        guard let self, self.generation == attempt else { return }
        if deadline <= Date() {
          self.finish(.expired)
        } else if Self.isRetryableApprovalError(error) {
          self.approvalRetryError = true
          self.state = .approval(claim, deadline)
        } else {
          self.approvalRetryError = false
          self.stopRequest()
          self.state = .failed
        }
      }
    }
  }

  private func resumeObservation() {
    guard visible, observation == nil, let id = activeRequestId, let service else { return }
    if let deadline, deadline <= Date() {
      if encrypted { stopRequest(); state = .expired; return }
      expiry?.invalidate()
      state = .expired
    }
    ticked?()
    if deadline != nil {
      countdown = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated { self?.ticked?() }
      }
    }
    if case .approval = state { return }
    if case .approving = state { return }
    observation = Task { [weak self] in
      while !Task.isCancelled {
        do {
          let request = try await service.status(id)
          guard !Task.isCancelled, let self, self.activeRequestId == id else { return }
          if self.state == .expired {
            // It may have registered before the deadline while Chats was hidden.
            self.finish(request?.id == id && request?.status == .registered ? .connected : .expired)
            return
          }
          switch request {
          case .some(let request) where request.id == id:
            self.apply(request)
            if case .approval = self.state { self.observation = nil; return }
          case nil: self.finish(.expired)
          default: break
          }
        } catch is MachinePairingService.PollRejected {
          guard !Task.isCancelled, let self, self.activeRequestId == id else { return }
          self.finish(.failed)
          return
        } catch {
          guard !Task.isCancelled else { return }
          if let self, self.state == .expired { self.finish(.expired); return }
          // A transient read failure leaves the last confirmed state and deadline in place.
        }
        try? await Task.sleep(for: .seconds(2))
      }
    }
  }

  private func apply(_ request: MachinePairingService.Request, token: String? = nil) {
    let previousDeadline = deadline
    let expiresAt = encrypted ? min(previousDeadline ?? .distantFuture, request.expiresAt) : request.expiresAt
    switch request.status {
    case .pending:
      if expiresAt <= Date() { finish(.expired) }
      else if let token { state = .waiting(token, expiresAt) }
      else if case .waiting(let previous, _) = state { state = .waiting(previous, expiresAt) }
    case .claimed:
      if expiresAt <= Date() { finish(.expired) }
      else if encrypted {
        guard let machine = request.machineId, !machine.isEmpty else {
          stopRequest()
          state = .failed
          return
        }
        state = .approval(request, expiresAt)
      } else { state = .signingIn(expiresAt) }
    case .registered: finish(encrypted ? .failed : .connected)
    case .expired, .cancelled: finish(.expired)
    }
    guard let deadline, deadline != previousDeadline else { return }
    expiry?.invalidate()
    // One wakeup drops the command at its deadline even while polling is paused.
    let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        if self.encrypted { self.stopRequest() } else { self.pauseObservation() }
        self.state = .expired
        self.resumeObservation()
      }
    }
    expiry = timer
    RunLoop.main.add(timer, forMode: .common)
  }

  private func finish(_ state: State) {
    activeRequestId = nil
    stopRequest()
    self.state = state
  }

  private func pauseObservation() {
    observation?.cancel()
    observation = nil
    countdown?.invalidate()
    countdown = nil
  }

  private func stopRequest() {
    approvalRetryError = false
    generation += 1
    pauseObservation()
    expiry?.invalidate()
    expiry = nil
    if let id = activeRequestId, let service {
      activeRequestId = nil
      Task { await service.cancel(id) }
    }
  }
}
