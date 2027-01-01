import Foundation
import LodyCore
import UIKit

// One mounted surface. Compilation, evaluation and state live in `@lody/genui` behind
// `GenuiBridge`; this runtime keeps the latest render for the native views, routes
// handler calls back to the bridge, and delivers event-gated `lody.*` capabilities to the host.

/// Validated session navigation target parsed from `lody.openSession(target)`.
/// Covers bare session IDs, canonical `lody://session/<id>[?workspace=<id>[&tab=<id>]]`
/// links, legacy `session://<id>` / `lody://<slug>/sessions/<id>` links, and
/// `https://lody.ai/<slug>/sessions/<id>` URLs. Non-session `AppLink` destinations
/// (`debug`, `pair`, `invite`, `share`, `today`) are rejected.
struct GenuiSessionTarget: Equatable, Sendable {
  let workspace: String?
  let session: String
  let fallbackURL: URL?

  static func resolve(_ raw: String, currentWorkspaceId: String?) -> GenuiSessionTarget? {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, trimmed.count <= 8192 else { return nil }
    guard !trimmed.unicodeScalars.contains(where: {
      $0.value < 32 || $0.value == 127 || $0 == "\\" || CharacterSet.whitespacesAndNewlines.contains($0)
    }) else { return nil }

    let currentWorkspace = currentWorkspaceId?.trimmingCharacters(in: .whitespacesAndNewlines)
    let scopedWorkspace: String? = if let currentWorkspace, !currentWorkspace.isEmpty {
      currentWorkspace
    } else {
      nil
    }

    if let parsed = AppLink.parse(trimmed) {
      guard case .session(let workspace, let session) = parsed else { return nil }
      let fallbackURL = trimmed.lowercased().hasPrefix("https://") ? URL(string: trimmed) : nil
      return GenuiSessionTarget(
        workspace: workspace ?? scopedWorkspace,
        session: session,
        fallbackURL: fallbackURL
      )
    }

    if let legacy = parseLegacySessionScheme(trimmed) {
      return GenuiSessionTarget(workspace: scopedWorkspace, session: legacy, fallbackURL: nil)
    }

    guard isBareSessionIdentifier(trimmed) else { return nil }
    return GenuiSessionTarget(workspace: scopedWorkspace, session: trimmed, fallbackURL: nil)
  }

  private static func parseLegacySessionScheme(_ raw: String) -> String? {
    guard raw.hasPrefix("session://") else { return nil }
    var tail = String(raw.dropFirst("session://".count))
    if tail.hasSuffix("/") { tail.removeLast() }
    guard !tail.isEmpty, tail.count <= 200,
          tail.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") })
    else { return nil }
    return tail
  }

  private static func isBareSessionIdentifier(_ raw: String) -> Bool {
    guard !raw.isEmpty, raw.count <= 200, raw != ".", raw != ".." else { return false }
    return raw.allSatisfy {
      $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == ":" || $0 == "-")
    }
  }
}

/// Host capabilities exposed under the `lody` namespace: the only bridge out of a
/// surface. The manifest is static and versioned with the client.
struct GenuiCapabilities {
  /// Submits a user message on the conversation's ordinary send path.
  var sendPrompt: ((String) -> Void)?
  /// Copies text to the system clipboard (defaults to `UIPasteboard.general.string`).
  var copy: ((String) -> Void)?
  /// Opens another conversation by bare session ID or session link.
  var openSession: ((String) -> Void)?
  /// Shows host feedback when a capability cannot be fulfilled.
  var showToast: ((String, LodyToastKind) -> Void)?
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
    if let openSessions = result.openSessions {
      for target in openSessions {
        if let openSession = capabilities.openSession {
          openSession(target)
        } else {
          let message = String(localized: "notifications.route.gone", bundle: .lody)
          if let showToast = capabilities.showToast {
            showToast(message, .error)
          } else {
            LodyToastOverlay.shared.show(message: message, kind: .error)
          }
        }
      }
    }
    guard let sendPrompt = capabilities.sendPrompt else { return }
    for prompt in result.prompts where !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      sendPrompt(prompt)
    }
  }
}
