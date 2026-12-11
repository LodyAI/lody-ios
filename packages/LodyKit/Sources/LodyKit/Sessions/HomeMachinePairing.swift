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

  init(service: MachinePairingService?) {
    self.service = service
    if service == nil { state = .manual }
  }

  isolated deinit { stopRequest() }

  var supportsPairing: Bool { service != nil }
  var keepsGuide: Bool { activeRequestId != nil || state == .connected || state == .expired }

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
      if !dismissed { generate() }
    } else {
      stopRequest()
      state = .closed
    }
  }

  func dismiss() {
    dismissed = true
    stopRequest()
    state = .closed
  }

  func generate() {
    guard visible, let service, activeRequestId == nil, state != .creating else { return }
    dismissed = false
    state = .creating
    let attempt = generation
    // Let creation return even if the view closes in flight so its request can be cancelled.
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
        if self.activeRequestId != nil { self.observe(result.request.id, service: service) }
      } catch {
        guard let self, self.generation == attempt else { return }
        self.state = .manual
      }
    }
  }

  private func observe(_ id: String, service: MachinePairingService) {
    observation = Task { [weak self] in
      while !Task.isCancelled {
        do {
          let request = try await service.status(id)
          guard !Task.isCancelled, let self, self.activeRequestId == id else { return }
          switch request {
          case .some(let request) where request.id == id: self.apply(request, command: self.command)
          case nil: self.finish(.expired)
          default: break
          }
        } catch {
          // A transient read failure leaves the last confirmed state and deadline in place.
        }
        try? await Task.sleep(for: .seconds(2))
      }
    }
    countdown = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated {
        guard let self, let deadline = self.deadline else { return }
        if deadline <= Date() {
          self.stopRequest()
          self.state = .expired
        } else { self.ticked?() }
      }
    }
  }

  private func apply(_ request: MachinePairingService.Request, command: String?) {
    switch request.status {
    case .pending:
      if request.expiresAt <= Date() {
        stopRequest()
        state = .expired
      } else if let command {
        state = .waiting(command, request.expiresAt)
      }
    case .claimed: state = .signingIn(request.expiresAt)
    case .registered: finish(.connected)
    case .expired, .cancelled: finish(.expired)
    }
  }

  private func finish(_ state: State) {
    activeRequestId = nil
    stopRequest()
    self.state = state
  }

  private func stopRequest() {
    generation += 1
    observation?.cancel()
    observation = nil
    countdown?.invalidate()
    countdown = nil
    if let id = activeRequestId, let service {
      activeRequestId = nil
      Task { await service.cancel(id) }
    }
  }
}
