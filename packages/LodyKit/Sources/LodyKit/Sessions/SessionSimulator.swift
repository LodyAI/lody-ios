import Foundation
import LodyCore

enum DevicePlatform: String, CaseIterable, Sendable {
  case ios, android
  static var androidSymbol: String { if #available(iOS 17.0, *) { return "smartphone" }; return "iphone.gen2" }
}

enum DevicePreviewQuality: String, CaseIterable, Sendable { case saver, balanced, clear }

struct SimulatorStreamSource: Codable, Equatable, Sendable {
  let streamId, url, udid, name: String
  let operationId, platform: String?
  var android: Bool { platform == "android" }
  func matchesStream(_ o: Self?) -> Bool {
    guard let o else { return false }
    return streamId == o.streamId && url == o.url && udid == o.udid && operationId == o.operationId && platform == o.platform
  }
}

@MainActor
struct SimulatorService {
  enum Command: Equatable {
    case list, start(id: String, quality: DevicePreviewQuality?), status(operationId: String?), stop(operationId: String, shutdownDevice: Bool = false)
  }
  struct Device: Equatable, Sendable {
    var id, name, runtime, deviceType, state: String; var available: Bool; var unavailableReason: String?; var occupied: Bool
  }
  struct Preview: Equatable, Sendable { var operationId, deviceId, phase: String; var viewerUrl, message: String? }
  struct Reply { var success: Bool; var devices: [Device]?; var preview: Preview?; var error, message: String? }

  let platform: DevicePlatform
  var call: @MainActor (Command) async throws -> Reply

  private static func mapReply<D, P>(success: Bool?, devices: [D]?, preview: P?, error: String?, message: String?,
                                     device: (D) -> Device, previewMap: (P) -> Preview) -> Reply {
    Reply(success: success == true, devices: devices?.map(device), preview: preview.map(previewMap), error: error, message: message)
  }

  static func ios(_ call: @escaping @MainActor (RuntimeContract.IosSimulatorControlParamsCommand) async throws -> RuntimeContract.IosSimulatorControlResult) -> Self {
    Self(platform: .ios) { cmd in
      let wire: RuntimeContract.IosSimulatorControlParamsCommand = switch cmd {
      case .list: .list(.init())
      case .start(let id, _): .start(.init(udid: id))
      case .status(let op): .status(.init(operationId: op))
      case .stop(let op, let sd): .stop(.init(operationId: op, shutdownDevice: sd ? true : nil))
      }
      let r = try await call(wire)
      return mapReply(success: r.success, devices: r.devices, preview: r.preview, error: r.error, message: r.message,
        device: { Device(id: $0.udid, name: $0.name, runtime: $0.runtime, deviceType: $0.deviceType, state: $0.state, available: $0.available, unavailableReason: $0.unavailableReason, occupied: $0.occupancy == .otherSession) },
        previewMap: { Preview(operationId: $0.operationId, deviceId: $0.udid, phase: $0.phase.rawValue, viewerUrl: $0.viewerUrl, message: $0.message) })
    }
  }

  static func android(_ call: @escaping @MainActor (RuntimeContract.AndroidEmulatorControlParamsCommand) async throws -> RuntimeContract.AndroidEmulatorControlResult) -> Self {
    Self(platform: .android) { cmd in
      let wire: RuntimeContract.AndroidEmulatorControlParamsCommand = switch cmd {
      case .list: .list(.init())
      case .start(let id, let q): .start(.init(id: id, quality: q.flatMap { .init(rawValue: $0.rawValue) }))
      case .status(let op): .status(.init(operationId: op))
      case .stop(let op, let sd): .stop(.init(operationId: op, shutdownDevice: sd ? true : nil))
      }
      let r = try await call(wire)
      return mapReply(success: r.success, devices: r.devices, preview: r.preview, error: r.error, message: r.message,
        device: { Device(id: $0.id, name: $0.name, runtime: $0.runtime, deviceType: $0.deviceType, state: $0.state, available: $0.available, unavailableReason: $0.unavailableReason, occupied: $0.occupancy == .otherSession) },
        previewMap: { Preview(operationId: $0.operationId, deviceId: $0.id, phase: $0.phase.rawValue, viewerUrl: $0.viewerUrl, message: $0.message) })
    }
  }

  static func live(_ platform: DevicePlatform, workspaceId: String, userId: String, sessionId: String) -> Self {
    func rt() throws -> DataRuntime {
      guard let r = DataRuntime.current, r.workspace == workspaceId, r.userId == userId else { throw OutboxError.scopeExpired }
      return r
    }
    if platform == .ios {
      return .ios { try await rt().perform(RuntimeContract.Calls.IosSimulatorControl.self, .init(workspaceId: workspaceId, sessionId: sessionId, userId: userId, command: $0)) }
    }
    return .android { try await rt().perform(RuntimeContract.Calls.AndroidEmulatorControl.self, .init(workspaceId: workspaceId, sessionId: sessionId, userId: userId, command: $0)) }
  }
}

@MainActor
final class SessionSimulator {
  typealias Device = SimulatorService.Device
  private struct Watcher { weak var owner: AnyObject?; let changed: () -> Void }
  private static let pollDelaysMs = [250, 350, 500, 750, 1000]
  private static let phaseKeys = ["preparing": "starting", "booting": "starting", "connecting": "connecting", "ready": "ready", "failed": "failed", "closed": "closed"]

  let sessionId: String; let service: SimulatorService
  var platform: DevicePlatform { service.platform }
  var canShutdownDevice = false { didSet { if oldValue != canShutdownDevice { publish() } } }
  private(set) var deviceType = "", name = "", phase = "closed", message = ""
  private(set) var preview: SimulatorService.Preview?
  private(set) var quality = DevicePreviewQuality.balanced
  var onStop: (() -> Void)?
  private var version = 0, hidden: String?, watchers: [Watcher] = []
  private var task: Task<Void, Never>?, metadataTask: Task<Void, Never>?, prefetchedDevices: (at: Date, task: Task<[Device], Error>)?

  var running: Bool { phase != "failed" && phase != "closed" }
  var connecting: Bool { phase == "preparing" || phase == "booting" || phase == "connecting" }
  var phaseText: String {
    let key = Self.phaseKeys[phase] ?? "closed"
    let prefix = platform == .android && (key == "starting" || key == "failed") ? "emulator.phase." : "simulator.phase."
    return String(localized: String.LocalizationValue(prefix + key), bundle: .lody)
  }
  var streamSource: SimulatorStreamSource? {
    guard phase == "ready", let preview, let url = preview.viewerUrl else { return nil }
    return SimulatorStreamSource(streamId: "\(platform.rawValue):\(sessionId):\(preview.operationId)",
                                 url: url, udid: preview.deviceId, name: name, operationId: preview.operationId, platform: platform.rawValue)
  }
  var previewSource: SimulatorStreamSource? { hidden == preview?.operationId ? nil : streamSource }
  var sourceJSON: String { (streamSource.flatMap { try? JSONEncoder().encode($0) }).map { String(decoding: $0, as: UTF8.self) } ?? "" }
  var previewJSON: String { hidden == preview?.operationId ? "" : sourceJSON }

  init(sessionId: String, service: SimulatorService) { self.sessionId = sessionId; self.service = service }
  isolated deinit { task?.cancel(); metadataTask?.cancel(); prefetchedDevices?.task.cancel() }
  func finish() { version += 1; task?.cancel(); task = nil; metadataTask?.cancel(); metadataTask = nil; prefetchedDevices = nil }
  func watch(_ owner: AnyObject, changed: @escaping () -> Void) {
    watchers.removeAll { $0.owner == nil || $0.owner === owner }; watchers.append(.init(owner: owner, changed: changed))
  }
  private func publish() { watchers.removeAll { $0.owner == nil }; watchers.forEach { $0.changed() } }
  func hidePreview() { hidden = preview?.operationId; publish() }
  func revealPreview() { hidden = nil; publish() }

  func devices() async throws -> [Device] {
    if let cached = prefetchedDevices, Date().timeIntervalSince(cached.at) < 10 {
      prefetchedDevices = nil
      if let list = try? await cached.task.value { return list }
    }
    return try await fetchDevices()
  }

  private func fetchDevices() async throws -> [Device] {
    guard let devices = try await request(.list).devices else {
      throw NSError(domain: "LodyKit.Simulator", code: 1, userInfo: [NSLocalizedDescriptionKey: "simulator_invalid_response"])
    }
    return devices
  }

  func resume() async throws -> Bool {
    version += 1; let token = version; metadataTask?.cancel(); phase = "connecting"; message = ""; publish()
    // Run status and list concurrently: cold-open reuses list with 0 extra RTT; warm-resume mounts stream immediately.
    let statusTask = Task { try await self.request(.status(operationId: nil)) }
    let listTask = Task { try await self.fetchDevices() }
    prefetchedDevices = (Date(), listTask)
    do {
      let reply = try await statusTask.value
      guard token == version else { listTask.cancel(); return false }
      guard let preview = reply.preview, preview.phase != "failed", preview.phase != "closed" else {
        phase = "closed"; self.preview = nil; publish(); return false
      }
      prefetchedDevices = nil
      if name.isEmpty { name = preview.deviceId }
      apply(reply); poll(token: token)
      metadataTask = Task { [weak self] in
        guard let list = try? await listTask.value, !Task.isCancelled, let self, token == version,
              let cur = list.first(where: { $0.id == preview.deviceId }) else { return }
        name = cur.name; deviceType = cur.deviceType; publish()
      }
      return true
    } catch { listTask.cancel(); if token == version { fail(error) }; throw error }
  }

  func start(_ device: Device) { deviceType = device.deviceType; start(id: device.id, name: device.name) }

  func setQuality(_ next: DevicePreviewQuality) {
    guard platform == .android, let preview, next != quality else { return }
    quality = next; start(id: preview.deviceId, name: name)
  }

  private func start(id: String, name: String) {
    version += 1; let token = version; task?.cancel(); metadataTask?.cancel(); prefetchedDevices = nil
    self.name = name; preview = nil; hidden = nil; phase = "preparing"; message = ""; publish()
    let q = platform == .android ? quality : nil
    task = Task { [weak self] in
      guard let self else { return }
      do {
        let reply = try await request(.start(id: id, quality: q))
        guard !Task.isCancelled, token == version else { return }
        apply(reply); try await polling(token: token)
      } catch { if !Task.isCancelled, token == version { fail(error) } }
    }
  }

  func stop(shutdownDevice: Bool = false) async throws {
    version += 1; task?.cancel(); task = nil; metadataTask?.cancel(); metadataTask = nil; prefetchedDevices = nil
    let opId = preview?.operationId; preview = nil; phase = "closed"; publish(); onStop?()
    if let opId { _ = try await request(.stop(operationId: opId, shutdownDevice: shutdownDevice)) }
  }

  private func request(_ command: SimulatorService.Command) async throws -> SimulatorService.Reply {
    let reply = try await service.call(command)
    guard reply.success else {
      let missing = platform == .android && command == .list && reply.error == "unavailable"
      let fallback = String(localized: String.LocalizationValue(missing ? "emulator.sdkUnavailable" : "simulator.phase.failed"), bundle: .lody)
      throw NSError(domain: "LodyKit.Simulator", code: 1, userInfo: [NSLocalizedDescriptionKey: missing ? fallback : (reply.message ?? reply.error ?? fallback)])
    }
    return reply
  }

  private func apply(_ r: SimulatorService.Reply) { preview = r.preview; phase = r.preview?.phase ?? "closed"; message = r.preview?.message ?? ""; publish() }
  private func fail(_ e: Error) { phase = "failed"; message = e.localizedDescription; publish() }

  private func poll(token: Int) {
    task?.cancel()
    task = Task { [weak self] in
      do { try await self?.polling(token: token) }
      catch { if !Task.isCancelled, let self, token == version { fail(error) } }
    }
  }

  private func polling(token: Int) async throws {
    for attempt in 0..<180 {
      guard token == version, connecting, let opId = preview?.operationId else { return }
      try await Task.sleep(for: .milliseconds(Self.pollDelaysMs[min(attempt, Self.pollDelaysMs.count - 1)]))
      let reply = try await request(.status(operationId: opId))
      guard token == version, !Task.isCancelled else { return }
      apply(reply)
    }
    if token == version, connecting {
      let key = platform == .android ? "emulator.phase.failed" : "simulator.phase.failed"
      throw NSError(domain: "LodyKit.Simulator", code: 1, userInfo: [NSLocalizedDescriptionKey: String(localized: String.LocalizationValue(key), bundle: .lody)])
    }
  }
}
