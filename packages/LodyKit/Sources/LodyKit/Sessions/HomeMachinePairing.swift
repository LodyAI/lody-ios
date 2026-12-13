import Foundation

@MainActor
struct MachinePairingService {
  struct Request: Decodable {
    enum Status: String, Decodable { case pending, claimed, registered, cancelled, expired }

    let id: String
    let status: Status
    let expiresAt: Date
  }

  struct Created: Decodable {
    let request: Request
    let token: String
  }

  var create: () async throws -> Created
  var status: (String) async throws -> Request?
  var cancel: (String) async -> Void
}

@MainActor
final class HomeMachinePairing {
  enum State: Equatable {
    case closed, creating, waiting(String, Date), signingIn(Date), connected, expired, manual
  }

  private static let installer = "curl -fsSL 'https://api.lody.ai/install.sh' | sh -s -- --channel 'stable'"
  static func command(token: String) -> String? {
    guard !token.isEmpty, !token.utf8.contains(where: { $0 < 32 || $0 == 127 }) else { return nil }
    return "\(installer) --auth '\(token.replacingOccurrences(of: "'", with: "'\"'\"'"))'"
  }

  var changed: (() -> Void)?
  var ticked: (() -> Void)?
  private(set) var state: State = .closed { didSet { if state != oldValue { changed?() } } }
  private let service: MachinePairingService?
  private var visible = false
  private var dismissed = false
  private var generation = 0
  private var activeRequestId: String?
  private var observation: Task<Void, Never>?
  private var countdown: Timer?
  private var expiry: Timer?

  init(service: MachinePairingService?) {
    self.service = service
    if service == nil { state = .manual }
  }

  isolated deinit { stopRequest() }

  var supportsPairing: Bool { service != nil }
  var keepsGuide: Bool { state == .creating || activeRequestId != nil || state == .connected || state == .expired }

  var command: String? {
    switch state {
    case .waiting(let command, let expiresAt) where expiresAt > Date(): return command
    case .manual: return Self.installer
    default: return nil
    }
  }

  var deadline: Date? {
    switch state {
    case .waiting(_, let expiresAt), .signingIn(let expiresAt): return expiresAt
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
    guard visible, let service, [.closed, .expired, .connected, .manual].contains(state) else { return }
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
        guard let command = Self.command(token: result.token), !result.request.id.isEmpty else {
          if !result.request.id.isEmpty { Task { await service.cancel(result.request.id) } }
          self.state = .manual
          return
        }
        self.activeRequestId = result.request.id
        self.apply(result.request, command: command)
        self.resumeObservation()
      } catch {
        guard let self, self.generation == attempt else { return }
        self.state = .manual
      }
    }
  }

  private func resumeObservation() {
    guard visible, observation == nil, let id = activeRequestId, let service else { return }
    if let deadline, deadline <= Date() {
      expiry?.invalidate()
      state = .expired
    }
    ticked?()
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
          case .some(let request) where request.id == id: self.apply(request, command: self.command)
          case nil: self.finish(.expired)
          default: break
          }
        } catch {
          guard !Task.isCancelled else { return }
          if let self, self.state == .expired { self.finish(.expired); return }
          // A transient read failure leaves the last confirmed state and deadline in place.
        }
        try? await Task.sleep(for: .seconds(2))
      }
    }
    guard deadline != nil else { return }
    countdown = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.ticked?() }
    }
  }

  private func apply(_ request: MachinePairingService.Request, command: String?) {
    let previousDeadline = deadline
    switch request.status {
    case .pending:
      if request.expiresAt <= Date() { finish(.expired) }
      else if let command { state = .waiting(command, request.expiresAt) }
    case .claimed:
      if request.expiresAt <= Date() { finish(.expired) }
      else { state = .signingIn(request.expiresAt) }
    case .registered: finish(.connected)
    case .expired, .cancelled: finish(.expired)
    }
    guard let deadline, deadline != previousDeadline else { return }
    expiry?.invalidate()
    // One wakeup drops the command at its deadline even while polling is paused.
    let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.pauseObservation()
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
