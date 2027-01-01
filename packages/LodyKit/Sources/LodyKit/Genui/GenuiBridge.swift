import Foundation
import JavaScriptCore

/// One isolated JavaScriptCore context running Lody's `@lody/genui` runtime
/// (`apps/ios/runtime/genui`, bundled to `Genui.js`): acorn parsing, the confined
/// interpreter and host-owned surface state, identical to web. Model code is parsed and
/// interpreted with a per-call scope and step budget, never executed as JavaScript, so
/// every surface shares this context. No native callbacks or network capabilities are
/// installed; `lody.sendPrompt` comes back as data from `invoke`.
final class GenuiBridge: @unchecked Sendable {
  private static let sharedLock = NSLock()
  private static let defaultShared = GenuiBridge()
  private nonisolated(unsafe) static var sharedOverride: GenuiBridge?

  static var shared: GenuiBridge {
    sharedLock.lock()
    defer { sharedLock.unlock() }
    return sharedOverride ?? defaultShared
  }

  static func setSharedOverrideForTesting(_ bridge: GenuiBridge?) {
    sharedLock.lock()
    sharedOverride = bridge
    sharedLock.unlock()
  }

  struct Mounted: Decodable {
    let generation: Int
    let fatal: Bool
    let nodes: [GenuiValue]
    let diagnostics: [GenuiDiagnostic]
  }

  struct Invoked: Decodable {
    let prompts: [String]
    let changed: Bool
    let copies: [String]?
    let openSessions: [String]?
  }

  struct InlineTag: Decodable {
    let tag: String
    let props: [String: GenuiValue]
    let selfClosing: Bool
  }

  private let lock = NSLock()
  private let context: JSContext?
  private let api: JSValue?

  init(script: String? = nil) {
    let url = Bundle(for: GenuiBridge.self).url(forResource: "Genui", withExtension: "js")
      ?? Bundle.main.url(forResource: "Genui", withExtension: "js")
    let bundled = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    let context = JSContext()
    context?.name = "Lody GenUI"
    if let source = script ?? bundled { context?.evaluateScript(source) }
    self.context = context
    let api = context?.objectForKeyedSubscript("lodyGenui")
    self.api = (api?.isObject ?? false) ? api : nil
  }

  /// Whether the runtime loaded; without it every fence stays a code block.
  var isAvailable: Bool { api != nil }

  /// Compile (when the source changed) and render one surface. State for `key`
  /// survives source revisions and remounts until `reset`.
  func mount(key: String, source: String, streaming: Bool) -> Mounted? {
    decode(Mounted.self, call("mount", [key, source, streaming]) { $0.isString ? $0.toString() : nil })
  }

  /// Run a handler reference from the latest render of `key`.
  func invoke(key: String, handler: GenuiFunction, arguments: [GenuiValue]) -> Invoked? {
    let encoded = (try? JSONEncoder().encode(arguments)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    return decode(Invoked.self, call("invoke", [key, handler.generation, handler.index, encoded]) { $0.isString ? $0.toString() : nil })
  }

  /// Whether a settled fence mounts at all (otherwise it stays its code block).
  func renderable(_ source: String) -> Bool {
    call("renderable", [source]) { $0.toBool() } ?? false
  }

  /// An inline catalog tag in ordinary Markdown (`<Icon … />`, `<Badge …>`), literal props only.
  func inlineTag(_ source: String) -> InlineTag? {
    decode(InlineTag.self, call("inlineTag", [source]) { $0.isString ? $0.toString() : nil })
  }

  /// Drop every surface's state; the hosting conversation changed.
  func reset() {
    _ = call("reset", []) { _ in true }
  }

  private func call<T>(_ name: String, _ arguments: [Any], transform: (JSValue) -> T?) -> T? {
    lock.lock()
    defer { lock.unlock() }
    guard let context, let api else { return nil }
    context.exception = nil
    let result = api.invokeMethod(name, withArguments: arguments)
    guard context.exception == nil else { return nil }
    guard let result else { return nil }
    return transform(result)
  }

  private func decode<T: Decodable>(_ type: T.Type, _ text: String?) -> T? {
    guard let text else { return nil }
    return try? JSONDecoder().decode(type, from: Data(text.utf8))
  }
}
