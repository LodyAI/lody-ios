import Foundation
import LodyCore

@MainActor
final class OutboxFixture {
  static func submission(_ payload: String) throws -> (id: String, fields: [String: OutboxValue]) {
    let fields = try JSONDecoder().decode([String: OutboxValue].self, from: Data(payload.utf8))
    guard let id = fields["id"]?.string, !id.isEmpty else { throw OutboxError.invalidRecord }
    return (id, fields)
  }

  // Bind each preview receipt to the submission captured before suspension.
  // Keep an explicit ID intact so a stale receipt stays detectable.
  static func reply<T: Decodable>(_ json: String, inputID: String? = nil) throws -> T {
    var fields = try JSONDecoder().decode([String: OutboxValue].self, from: Data(json.utf8))
    if let inputID, fields["id"] == nil { fields["id"] = .string(inputID) }
    if var session = fields["session"]?.object {
      session.merge([
        "id": .string("fixture"), "machineId": .string("fixture"), "projectId": .string("fixture"),
        "title": .string(""), "status": .string("idle"), "archived": .bool(false), "pinned": .bool(false),
        "createdAt": .string("2026-09-07T00:00:00Z"),
      ]) { value, _ in value }
      fields["session"] = .object(session)
    }
    return try JSONDecoder().decode(T.self, from: JSONEncoder().encode(fields))
  }

  static let user = "ui-outbox-preview"
  static let workspace = "fixture"

  private let store: OutboxStore
  private let alert: (String, String) -> Void
  private let notify: () -> Void
  private var calls = 0
  private var reserves = Set<String>()
  private var failNext = false
  private var quotaNext = false
  private var requests: [CheckedContinuation<Void, Error>] = []
  private lazy var dispatcher = OutboxDispatcher(services: services, inflight: OutboxInflight()) { String(localized: String.LocalizationValue($0), bundle: .lody) }

  init(store: OutboxStore, alert: @escaping (String, String) -> Void, notify: @escaping () -> Void) {
    self.store = store
    self.alert = alert
    self.notify = notify
    dispatcher.update(store: store, inputs: .init(userId: Self.user, connected: true))
  }

  var state: String { #"{"calls":\#(calls),"reserves":\#(reserves.count)}"# }

  func changed(_ store: OutboxStore) {
    if store === self.store { dispatcher.schedule() }
  }

  func perform(_ action: String) {
    switch action {
    case "failNext": failNext = true
    case "quotaNext": quotaNext = true
    case "confirm": confirm(all: false)
    case "confirmAll": confirm(all: true)
    default: break
    }
  }

  func stop() {
    requests.forEach { $0.resume(throwing: CancellationError()) }
    requests = []
  }

  private func confirm(all: Bool) {
    let confirmed = all ? requests : Array(requests.prefix(1))
    requests.removeFirst(confirmed.count)
    confirmed.forEach { $0.resume() }
  }

  private var services: OutboxServices {
    OutboxServices(
      createSession: { [weak self] payload in
        if self?.quotaNext == true {
          self?.quotaNext = false
          return .rejected(.init(reason: .freeSessionLimitReached))
        }
        return try Self.reply(#"{"state":"created","session":"# + payload + "}")
      },
      ensureSession: { [weak self] id in
        guard let self else { throw CancellationError() }
        if self.failNext {
          self.failNext = false
          throw CancellationError()
        }
        self.reserves.insert(id)
        self.notify()
      },
      sendSessionTurn: { [weak self] payload, _ in
        guard let self else { throw CancellationError() }
        let id = try Self.submission(payload).id
        self.calls += 1
        try await withCheckedThrowingContinuation {
          self.requests.append($0)
          self.notify()
        }
        return .accepted(.init(id: id))
      },
      releaseReserve: { [weak self] id in
        self?.reserves.remove(id)
        self?.notify()
      },
      alert: { [weak self] in self?.alert($0, $1) })
  }
}
