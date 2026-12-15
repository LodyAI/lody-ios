import Foundation

// Compile a surface source into a program, and hold one program's runtime state.
// `GenuiSurfaceCompiler.compile` is pure; `GenuiSurfaceRuntime` installs `{@state}`
// declarations into a `GenuiSurfaceState` and evaluates the view against the current
// scope on every render. Evaluation is per-render over the versioned state store:
// every committed write re-evaluates every expression, with no dependency tracking.

struct GenuiCompiledSurface {
  let declarations: [GenuiStateDeclaration]
  /// Committed top-level view children (`#fragment` children).
  let view: [GenuiJsxChild]
  let diagnostics: [GenuiDiagnostic]
  /// Truncated streaming tail that has not committed yet.
  let pending: String
}

enum GenuiSurfaceCompiler {
  /// Strict compile of a settled fence. An unparseable view yields diagnostics and
  /// an empty view, which the host renders as its original code block.
  static func compile(_ source: String) -> GenuiCompiledSurface {
    let split: GenuiSplitSource
    do {
      split = try GenuiDirectives.split(source)
    } catch {
      let diagnostic = GenuiError.diagnostic(error, phase: .directives)
      return GenuiCompiledSurface(declarations: [], view: [], diagnostics: [diagnostic], pending: "")
    }
    var diagnostics: [GenuiDiagnostic] = []
    let declarations = parseDeclarations(split.directives, diagnostics: &diagnostics)
    var view: [GenuiJsxChild] = []
    do {
      view = try GenuiParser.parseView(split.view).children
    } catch {
      diagnostics.append(GenuiError.diagnostic(error, phase: .jsx))
    }
    return GenuiCompiledSurface(declarations: declarations, view: view, diagnostics: diagnostics, pending: "")
  }

  /// Streaming compile: committed directives and nodes compile as usual while the
  /// truncated tail comes back as `pending` with no diagnostics, so a fence still
  /// being written renders its prefix.
  static func compilePartial(_ source: String) -> GenuiCompiledSurface {
    let split = GenuiDirectives.splitPartial(source)
    var diagnostics: [GenuiDiagnostic] = []
    let declarations = parseDeclarations(split.directives, diagnostics: &diagnostics)
    let partial = GenuiPartialView.parse(split.view)
    return GenuiCompiledSurface(
      declarations: declarations,
      view: partial.children,
      diagnostics: diagnostics + partial.diagnostics,
      pending: partial.pending + split.pending
    )
  }

  private static func parseDeclarations(
    _ directives: [GenuiDirective],
    diagnostics: inout [GenuiDiagnostic]
  ) -> [GenuiStateDeclaration] {
    var declarations: [GenuiStateDeclaration] = []
    for directive in directives {
      guard directive.name == "state" else {
        diagnostics.append(GenuiDiagnostic(.directives, "unknown directive '@\(directive.name)'", offset: directive.offset))
        continue
      }
      do {
        declarations.append(contentsOf: try GenuiStateDirectiveParser.parse(directive.code))
      } catch {
        var diagnostic = GenuiError.diagnostic(error, phase: .state)
        if diagnostic.offset == nil {
          diagnostic = GenuiDiagnostic(diagnostic.phase, diagnostic.message, offset: directive.offset)
        }
        diagnostics.append(diagnostic)
      }
    }
    return declarations
  }
}

/// Host capabilities exposed under the `lody` namespace: the only bridge out of a
/// surface. The manifest is static and versioned with the client.
struct GenuiCapabilities {
  /// Submits a user message on the conversation's ordinary send path.
  var sendPrompt: ((String) -> Void)?

  var lody: GenuiValue {
    var fields: [String: GenuiValue] = [:]
    if let sendPrompt {
      fields["sendPrompt"] = .function(GenuiFunction(native: { arguments in
        let text = arguments.first?.jsString ?? ""
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
          sendPrompt(text)
        }
        return .undefined
      }))
    }
    return .object(fields)
  }
}

final class GenuiSurfaceRuntime {
  let id: String
  let state: GenuiSurfaceState
  let evaluator: GenuiEvaluator
  var capabilities: GenuiCapabilities

  private(set) var source: String
  private(set) var streaming: Bool
  private(set) var compiled: GenuiCompiledSurface
  private(set) var diagnostics: [GenuiDiagnostic] = []
  private(set) var lastRenderedChildren: [GenuiValue] = []
  /// A settled surface that could not mount at all: the host shows its code block.
  private(set) var isFatal = false
  /// Fired after a committed state write so the hosting view re-renders.
  var onChange: (() -> Void)?

  private var declarationDiagnostics: [GenuiDiagnostic] = []
  private var observerToken: Int?

  init(
    id: String,
    source: String,
    streaming: Bool,
    capabilities: GenuiCapabilities = GenuiCapabilities(),
    stateStore: GenuiSurfaceStateStore = .shared
  ) {
    self.id = id
    self.source = source
    self.streaming = streaming
    self.capabilities = capabilities
    self.state = stateStore.state(for: id)
    self.evaluator = GenuiEvaluator()
    self.compiled = streaming ? GenuiSurfaceCompiler.compilePartial(source) : GenuiSurfaceCompiler.compile(source)
    self.observerToken = state.addObserver { [weak self] in self?.onChange?() }
    installDeclarations()
  }

  deinit {
    if let token = observerToken {
      state.removeObserver(token)
    }
  }

  /// Recompile for a new streaming revision. Returns whether the source changed.
  @discardableResult
  func update(source: String, streaming: Bool) -> Bool {
    guard source != self.source || streaming != self.streaming else { return false }
    self.source = source
    self.streaming = streaming
    compiled = streaming ? GenuiSurfaceCompiler.compilePartial(source) : GenuiSurfaceCompiler.compile(source)
    installDeclarations()
    return true
  }

  /// Evaluate the view against the current scope and return the top-level children.
  func render() -> [GenuiValue] {
    let environment = makeEnvironment()
    var evalDiagnostics: [GenuiDiagnostic] = []
    var output: [GenuiValue] = []
    for child in compiled.view {
      do {
        switch child {
        case .text(let text):
          output.append(.string(text))
        case .expression(let expression):
          output.append(try evaluator.evaluateTopLevel(expression, environment))
        case .element(let element):
          output.append(try evaluator.evaluateTopLevel(.jsxElement(element), environment))
        case .fragment(let fragment):
          output.append(try evaluator.evaluateTopLevel(.jsxFragment(fragment), environment))
        }
      } catch {
        evalDiagnostics.append(GenuiError.diagnostic(error, phase: .eval))
      }
    }
    lastRenderedChildren = output
    isFatal = !streaming && compiled.view.isEmpty
    diagnostics = compiled.diagnostics + declarationDiagnostics + evalDiagnostics
    return output
  }

  // MARK: - Scope

  private func installDeclarations() {
    declarationDiagnostics = []
    let environment = GenuiEnv(parent: GenuiEvaluator.builtins)
    environment.declare("lody", capabilities.lody, mutable: false)
    var seen = Set<String>()
    for declaration in compiled.declarations {
      guard !seen.contains(declaration.name) else {
        declarationDiagnostics.append(GenuiDiagnostic(.state, "duplicate state '\(declaration.name)'"))
        continue
      }
      seen.insert(declaration.name)
      if !state.has(declaration.name) {
        do {
          let initial = try evaluator.evaluateTopLevel(declaration.initializer, environment)
          state.declare(declaration.name, initial)
        } catch {
          declarationDiagnostics.append(GenuiError.diagnostic(error, phase: .state))
          continue
        }
      }
      environment.declare(declaration.name, state.get(declaration.name), mutable: false)
      environment.declare(declaration.setter, setterFunction(declaration.name), mutable: false)
    }
  }

  private func makeEnvironment() -> GenuiEnv {
    let environment = GenuiEnv(parent: GenuiEvaluator.builtins)
    environment.declare("lody", capabilities.lody, mutable: false)
    var seen = Set<String>()
    for declaration in compiled.declarations {
      guard !seen.contains(declaration.name) else { continue }
      seen.insert(declaration.name)
      guard state.has(declaration.name) else { continue }
      environment.declare(declaration.name, state.get(declaration.name), mutable: false)
      environment.declare(declaration.setter, setterFunction(declaration.name), mutable: false)
    }
    return environment
  }

  private func setterFunction(_ name: String) -> GenuiValue {
    .function(GenuiFunction(native: { [weak self] arguments in
      guard let self else { return .undefined }
      let next = arguments.first ?? .undefined
      var value = next
      if let updater = next.asFunction {
        guard let resolved = try? self.evaluator.callTopLevel(
          .function(updater), arguments: [self.state.get(name)])
        else { return .undefined }
        value = resolved
      }
      self.state.set(name, value)
      return .undefined
    }))
  }
}
