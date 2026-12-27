import Foundation
import UIKit

// One mounted surface. Compilation, evaluation and state live in `@lody/genui` behind
// `GenuiBridge`; this runtime keeps the latest render for the native views, routes
// handler calls back to the bridge, and delivers `lody.sendPrompt` to the host.

/// Host capabilities exposed under the `lody` namespace: the only bridge out of a
/// surface. The manifest is static and versioned with the client.
struct GenuiCapabilities {
  /// Submits a user message on the conversation's ordinary send path.
  var sendPrompt: ((String) -> Void)?
  /// Copies text to the system clipboard (defaults to `UIPasteboard.general.string`).
  var copy: ((String) -> Void)?
}

@MainActor
final class GenuiSurfaceRuntime {
  /// Stable surface identity; state is keyed by it in the bridge.
  let id: String
  var capabilities: GenuiCapabilities

  private let bridge: GenuiBridge
  private(set) var source: String
  private(set) var streaming: Bool
  private(set) var diagnostics: [GenuiDiagnostic] = []
  /// A surface that could not mount at all: the host shows its code block.
  private(set) var isFatal = false
  /// Fired after a handler committed a state write so the hosting view re-renders.
  var onChange: (() -> Void)?

  init(
    id: String,
    source: String,
    streaming: Bool,
    capabilities: GenuiCapabilities = GenuiCapabilities(),
    bridge: GenuiBridge = .shared
  ) {
    self.id = id
    self.source = source
    self.streaming = streaming
    self.capabilities = capabilities
    self.bridge = bridge
  }

  /// Adopt a new streaming revision. Returns whether the source changed.
  @discardableResult
  func update(source: String, streaming: Bool) -> Bool {
    guard source != self.source || streaming != self.streaming else { return false }
    self.source = source
    self.streaming = streaming
    return true
  }

  /// Evaluate the view against the current state and return the top-level children.
  func render() -> [GenuiValue] {
    guard let mounted = bridge.mount(key: id, source: source, streaming: streaming) else {
      // Without the runtime a settled fence degrades to its code block.
      isFatal = !streaming
      diagnostics = []
      return []
    }
    isFatal = mounted.fatal
    diagnostics = mounted.diagnostics
    return mounted.nodes
  }

  /// Call a handler prop (`onClick`, `onChange`, …) from the latest render.
  func invoke(_ function: GenuiFunction, arguments: [GenuiValue]) {
    guard let result = bridge.invoke(key: id, handler: function, arguments: arguments) else { return }
    if result.changed { onChange?() }
    if let copies = result.copies {
      for text in copies {
        if let copy = capabilities.copy {
          copy(text)
        } else {
          UIPasteboard.general.string = text
        }
      }
    }
    guard let sendPrompt = capabilities.sendPrompt else { return }
    for prompt in result.prompts where !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      sendPrompt(prompt)
    }
  }
}
