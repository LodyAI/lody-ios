import Foundation

// Host-owned interaction state for one surface. The model's program declares slots
// through `{@state const [value, setValue] = useState(init)}`; the store owns the
// values, the host owns the lifecycle, and writes bump a version the renderer
// subscribes to. Setters accept a literal or an updater arrow, so
// `setValue(v => v + 1)` reads the committed value, never a stale closure.

final class GenuiSurfaceState: @unchecked Sendable {
  private var slots: [String: GenuiValue] = [:]
  private var observers: [Int: () -> Void] = [:]
  private var nextObserverToken = 0
  private(set) var version = 0

  /// Register a renderer observer for committed state writes; returns its token.
  func addObserver(_ block: @escaping () -> Void) -> Int {
    nextObserverToken += 1
    observers[nextObserverToken] = block
    return nextObserverToken
  }

  func removeObserver(_ token: Int) {
    observers[token] = nil
  }

  /// Declare a slot once; a re-declare keeps the committed value (Revision semantics).
  func declare(_ name: String, _ initial: GenuiValue) {
    guard slots[name] == nil else { return }
    slots[name] = initial
  }

  func has(_ name: String) -> Bool {
    slots[name] != nil
  }

  func get(_ name: String) -> GenuiValue {
    slots[name] ?? .undefined
  }

  func keys() -> [String] {
    Array(slots.keys)
  }

  func snapshot() -> [String: GenuiValue] {
    slots
  }

  func set(_ name: String, _ value: GenuiValue) {
    guard slots[name] != nil else { return }
    slots[name] = value
    version += 1
    for observer in observers.values { observer() }
  }
}

/// Surface states keyed by a stable surface identity (the fence's ordinal in the
/// message), so a streaming revision or a re-rendered row keeps committed input.
final class GenuiSurfaceStateStore: @unchecked Sendable {
  static let shared = GenuiSurfaceStateStore()

  private var states: [String: GenuiSurfaceState] = [:]

  func state(for id: String) -> GenuiSurfaceState {
    if let existing = states[id] { return existing }
    let state = GenuiSurfaceState()
    states[id] = state
    return state
  }

  func remove(_ id: String) {
    states[id] = nil
  }

  /// Drops every surface's committed state; called when the hosting session changes.
  func reset() {
    states.removeAll()
  }
}

enum GenuiStateDirectiveParser {
  /// Parse one `{@state ...}` directive body: comma-separated `useState` const
  /// declarations. Anything else is rejected — state is declared, not computed.
  static func parse(_ code: String) throws -> [GenuiStateDeclaration] {
    let program = try GenuiParser.parseStatements(code, phase: .state)
    var declarations: [GenuiStateDeclaration] = []
    for statement in program {
      guard case .variable(let kind, let declarators) = statement, kind == "const" else {
        throw GenuiError(.state, "{@state} accepts only `const [x, setX] = useState(init)`")
      }
      for declarator in declarators {
        declarations.append(try parseDeclarator(declarator))
      }
    }
    return declarations
  }

  private static func parseDeclarator(_ declarator: GenuiVariableDeclarator) throws -> GenuiStateDeclaration {
    guard let initializer = declarator.initializer,
      case .call(let callee, let arguments, _) = initializer,
      case .identifier("useState") = callee
    else {
      throw GenuiError(.state, "state must be declared as `const [x, setX] = useState(init)`")
    }
    guard case .array(let elements) = declarator.pattern, elements.count == 2,
      case .identifier(let name)? = elements[0], case .identifier(let setter)? = elements[1]
    else {
      throw GenuiError(.state, "useState must destructure `[name, setName]`")
    }
    let initExpression: GenuiExpr
    if let first = arguments.first {
      switch first {
      case .value(let expression):
        initExpression = expression
      case .spread:
        throw GenuiError(.state, "useState initializer must be an expression")
      }
    } else {
      initExpression = .literal(.undefined)
    }
    return GenuiStateDeclaration(name: name, setter: setter, initializer: initExpression)
  }
}
