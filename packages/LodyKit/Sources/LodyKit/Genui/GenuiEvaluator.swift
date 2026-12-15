import Foundation

// The confined evaluator: literals, templates, arithmetic, conditionals, arrow
// functions, calls and member access over state and host capabilities. There is no
// global object, no module system and no ambient API: every name resolves against an
// explicit scope, and the only functions a program can call are host-provided ones,
// the safe builtins below, and arrows it defined itself. Evaluation is synchronous,
// single-stepped and budgeted, so a hostile or broken program fails with a
// diagnostic instead of hanging the renderer.

final class GenuiEnv: @unchecked Sendable {
  struct Binding {
    var value: GenuiValue
    let mutable: Bool
  }

  private var vars: [String: Binding] = [:]
  private let parent: GenuiEnv?

  init(parent: GenuiEnv? = nil) {
    self.parent = parent
  }

  func declare(_ name: String, _ value: GenuiValue, mutable: Bool) {
    vars[name] = Binding(value: value, mutable: mutable)
  }

  func has(_ name: String) -> Bool {
    vars[name] != nil || parent?.has(name) == true
  }

  func get(_ name: String) throws -> GenuiValue {
    if let binding = vars[name] { return binding.value }
    if let parent { return try parent.get(name) }
    throw GenuiError(.eval, "unknown name '\(name)'")
  }

  func assign(_ name: String, _ value: GenuiValue) throws {
    if var binding = vars[name] {
      guard binding.mutable else { throw GenuiError(.eval, "cannot reassign '\(name)'") }
      binding.value = value
      vars[name] = binding
      return
    }
    if let parent {
      try parent.assign(name, value)
      return
    }
    throw GenuiError(.eval, "cannot assign to unknown name '\(name)'")
  }
}

private enum GenuiControlFlow: Error {
  case returnValue(GenuiValue)
  case breakLoop
  case continueLoop
}

final class GenuiEvaluator {
  let maxSteps: Int
  let maxDepth: Int
  private var steps = 0
  private var depth = 0

  init(maxSteps: Int = 20_000, maxDepth: Int = 64) {
    self.maxSteps = maxSteps
    self.maxDepth = maxDepth
  }

  /// Evaluate a node against an environment. Counters reset per top-level entry so a
  /// settled surface (or an event callback) always gets its full budget.
  func evaluateTopLevel(_ expression: GenuiExpr, _ env: GenuiEnv) throws -> GenuiValue {
    steps = 0
    depth = 0
    return try evaluate(expression, env)
  }

  /// Invoke a callback value produced by a render (e.g. an `onClick` prop).
  func callTopLevel(_ fn: GenuiValue, arguments: [GenuiValue]) throws -> GenuiValue {
    steps = 0
    depth = 0
    return try callValue(fn, arguments: arguments)
  }

  // MARK: - Budget

  private func step() throws {
    steps += 1
    if steps > maxSteps { throw GenuiError(.eval, "evaluation budget exceeded") }
  }

  private func enter() throws {
    depth += 1
    if depth > maxDepth { throw GenuiError(.eval, "call depth exceeded") }
  }

  private func leave() {
    depth -= 1
  }

  // MARK: - Expressions

  func evaluate(_ node: GenuiExpr, _ env: GenuiEnv) throws -> GenuiValue {
    try step()
    switch node {
    case .literal(let value):
      return value
    case .identifier(let name):
      return try env.get(name)
    case .template(let parts):
      var output = ""
      for part in parts {
        switch part {
        case .text(let text):
          output += text
        case .expression(let expression):
          output += try evaluate(expression, env).jsString
        }
      }
      return .string(output)
    case .array(let elements):
      var items: [GenuiValue] = []
      for element in elements {
        guard let element else {
          items.append(.undefined)
          continue
        }
        if case .spread(let inner) = element {
          let value = try evaluate(inner, env)
          guard let spread = value.asArray else {
            throw GenuiError(.eval, "spread value is not iterable")
          }
          items.append(contentsOf: spread)
        } else {
          items.append(try evaluate(element, env))
        }
      }
      return .array(items)
    case .object(let entries):
      var fields: [String: GenuiValue] = [:]
      for entry in entries {
        switch entry {
        case .property(let key, let value):
          if GenuiRuntime.forbiddenKeys.contains(key) { throw GenuiError(.eval, "cannot set '\(key)'") }
          fields[key] = try evaluate(value, env)
        case .computed(let keyExpression, let value):
          let key = try evaluate(keyExpression, env).jsString
          if GenuiRuntime.forbiddenKeys.contains(key) { throw GenuiError(.eval, "cannot set '\(key)'") }
          fields[key] = try evaluate(value, env)
        case .spread(let expression):
          let value = try evaluate(expression, env)
          if let spread = value.asObject {
            for (key, field) in spread where !GenuiRuntime.forbiddenKeys.contains(key) {
              fields[key] = field
            }
          }
        }
      }
      return .object(fields)
    case .unary(let op, let argument):
      return GenuiEvaluator.applyUnary(op, try evaluate(argument, env))
    case .binary(let op, let left, let right):
      return try applyBinary(op, try evaluate(left, env), try evaluate(right, env))
    case .logical(let op, let left, let right):
      let value = try evaluate(left, env)
      switch op {
      case "&&": return value.isTruthy ? try evaluate(right, env) : value
      case "||": return value.isTruthy ? value : try evaluate(right, env)
      default: return value.isNullish ? try evaluate(right, env) : value
      }
    case .conditional(let test, let consequent, let alternate):
      return try evaluate(test, env).isTruthy
        ? try evaluate(consequent, env)
        : try evaluate(alternate, env)
    case .member(let object, let key, let optional):
      let value = try evaluate(object, env)
      if value.isNullish {
        if optional { return .undefined }
        throw GenuiError(.eval, "cannot read property of null or undefined")
      }
      return value.property(try memberKey(key, env))
    case .call(let callee, let arguments, let optional):
      return try evaluateCall(callee: callee, arguments: arguments, optional: optional, env: env)
    case .arrow(let parameters, let body):
      return .function(GenuiFunction(name: "", params: parameters, body: body, environment: env))
    case .function(let name, let parameters, let body):
      return .function(GenuiFunction(name: name ?? "", params: parameters, body: body, environment: env))
    case .assignment(let target, let op, let value):
      let right = try evaluate(value, env)
      let next: GenuiValue
      if op == "=" {
        next = right
      } else {
        next = try applyCompound(op, left: try env.get(target), right: right)
      }
      try env.assign(target, next)
      return next
    case .update(let target, let op, let prefix):
      let current = try env.get(target).numberValue
      let delta: Double = op == "++" ? 1 : -1
      let next = current + delta
      try env.assign(target, .number(next))
      return .number(prefix ? next : current)
    case .sequence(let list):
      var result: GenuiValue = .undefined
      for expression in list {
        result = try evaluate(expression, env)
      }
      return result
    case .spread(let expression):
      return try evaluate(expression, env)
    case .jsxElement(let element):
      return try evaluateJsxElement(element, env)
    case .jsxFragment(let fragment):
      return .element(GenuiElement(tag: "#fragment", props: [:], children: try evaluateJsxChildren(fragment.children, env)))
    }
  }

  private func memberKey(_ key: GenuiMemberKey, _ env: GenuiEnv) throws -> String {
    let name: String
    switch key {
    case .name(let value):
      name = value
    case .computed(let expression):
      name = try evaluate(expression, env).jsString
    }
    if GenuiRuntime.forbiddenKeys.contains(name) {
      throw GenuiError(.eval, "cannot access '\(name)'")
    }
    return name
  }

  private func evaluateJsxChildren(_ children: [GenuiJsxChild], _ env: GenuiEnv) throws -> [GenuiValue] {
    var output: [GenuiValue] = []
    for child in children {
      try step()
      switch child {
      case .text(let text):
        output.append(.string(text))
      case .expression(let expression):
        output.append(try evaluate(expression, env))
      case .element(let element):
        output.append(try evaluateJsxElement(element, env))
      case .fragment(let fragment):
        output.append(.element(GenuiElement(tag: "#fragment", props: [:], children: try evaluateJsxChildren(fragment.children, env))))
      }
    }
    return output
  }

  private func evaluateJsxElement(_ element: GenuiJsxElement, _ env: GenuiEnv) throws -> GenuiValue {
    var props: [String: GenuiValue] = [:]
    for prop in element.props {
      try step()
      switch prop {
      case .attribute(let attribute):
        if GenuiRuntime.forbiddenKeys.contains(attribute.name) {
          throw GenuiError(.eval, "cannot set '\(attribute.name)'")
        }
        switch attribute.value {
        case .literal(let value):
          props[attribute.name] = value
        case .expression(let expression):
          props[attribute.name] = try evaluate(expression, env)
        }
      case .spread(let expression):
        let value = try evaluate(expression, env)
        if let spread = value.asObject {
          for (key, field) in spread where !GenuiRuntime.forbiddenKeys.contains(key) {
            props[key] = field
          }
        }
      }
    }
    return .element(GenuiElement(tag: element.tag, props: props, children: try evaluateJsxChildren(element.children, env)))
  }

  // MARK: - Calls

  private func evaluateCall(callee: GenuiExpr, arguments: [GenuiCallArgument], optional: Bool, env: GenuiEnv) throws -> GenuiValue {
    if case .member(let objectExpression, let key, let memberOptional) = callee {
      let object = try evaluate(objectExpression, env)
      if object.isNullish {
        if optional || memberOptional { return .undefined }
        throw GenuiError(.eval, "cannot call a member of null or undefined")
      }
      let name = try memberKey(key, env)
      if let items = object.asArray, GenuiEvaluator.arrayMethods.contains(name) {
        return try runArrayMethod(items, name, arguments: try evaluateArguments(arguments, env), env: env)
      }
      if let string = object.asString, let handled = try runStringMethod(string, name, arguments: try evaluateArguments(arguments, env)) {
        return handled
      }
      if case .number(let number) = object {
        if name == "toFixed" {
          let evaluated = try evaluateArguments(arguments, env)
          let digits = max(0, min(20, Int(evaluated.first?.numberValue ?? 0)))
          return .string(GenuiNumberFormat.fixed(number, digits: digits))
        }
        if name == "toString" {
          return .string(GenuiNumberFormat.string(number))
        }
      }
      let member = object.property(name)
      if member.isNullish {
        if optional { return .undefined }
        throw GenuiError(.eval, "called value is not a function")
      }
      return try callValue(member, arguments: try evaluateArguments(arguments, env))
    }
    let fn = try evaluate(callee, env)
    if fn.isNullish {
      if optional { return .undefined }
      throw GenuiError(.eval, "called value is not a function")
    }
    return try callValue(fn, arguments: try evaluateArguments(arguments, env))
  }

  private func evaluateArguments(_ arguments: [GenuiCallArgument], _ env: GenuiEnv) throws -> [GenuiValue] {
    var values: [GenuiValue] = []
    for argument in arguments {
      switch argument {
      case .value(let expression):
        values.append(try evaluate(expression, env))
      case .spread(let expression):
        let value = try evaluate(expression, env)
        guard let spread = value.asArray else {
          throw GenuiError(.eval, "spread argument is not iterable")
        }
        values.append(contentsOf: spread)
      }
    }
    return values
  }

  func callValue(_ fn: GenuiValue, arguments: [GenuiValue]) throws -> GenuiValue {
    guard let function = fn.asFunction else {
      throw GenuiError(.eval, "attempted to call a non-function value")
    }
    if let native = function.native {
      return native(arguments)
    }
    try enter()
    defer { leave() }
    let env = GenuiEnv(parent: function.environment)
    try bindParameters(function.params, arguments: arguments, env: env)
    if let expression = function.expressionBody {
      return try evaluate(expression, env)
    }
    if let block = function.blockBody {
      do {
        try runBlock(block, env)
        return .undefined
      } catch GenuiControlFlow.returnValue(let value) {
        return value
      }
    }
    return .undefined
  }

  private func bindParameters(_ parameters: [GenuiPattern], arguments: [GenuiValue], env: GenuiEnv) throws {
    var index = 0
    for parameter in parameters {
      if case .rest(let inner) = parameter {
        let remainder = index < arguments.count ? Array(arguments[index...]) : []
        try bindPattern(inner, .array(remainder), env: env, mutable: false)
        index = arguments.count
        continue
      }
      let value = index < arguments.count ? arguments[index] : .undefined
      try bindPattern(parameter, value, env: env, mutable: false)
      index += 1
    }
  }

  private func bindPattern(_ pattern: GenuiPattern, _ value: GenuiValue, env: GenuiEnv, mutable: Bool) throws {
    switch pattern {
    case .identifier(let name):
      env.declare(name, value, mutable: mutable)
    case .assignment(let inner, let fallback):
      let resolved = value.isUndefined ? try evaluate(fallback, env) : value
      try bindPattern(inner, resolved, env: env, mutable: mutable)
    case .rest(let inner):
      try bindPattern(inner, value, env: env, mutable: mutable)
    case .array(let elements):
      let items = value.asArray ?? []
      for (index, element) in elements.enumerated() {
        guard let element else { continue }
        if case .rest(let inner) = element {
          let remainder = index < items.count ? Array(items[index...]) : []
          try bindPattern(inner, .array(remainder), env: env, mutable: mutable)
          break
        }
        let item = index < items.count ? items[index] : .undefined
        try bindPattern(element, item, env: env, mutable: mutable)
      }
    case .object(let properties):
      for (key, inner) in properties {
        try bindPattern(inner, value.property(key), env: env, mutable: mutable)
      }
    }
  }

  // MARK: - Array methods

  private static let arrayMethods: Set<String> = [
    "map", "filter", "forEach", "find", "findIndex", "findLast", "findLastIndex",
    "every", "some", "flatMap", "sort", "reduce", "reduceRight",
    "slice", "join", "includes", "indexOf", "lastIndexOf", "concat", "reverse", "at",
  ]

  private func arrayCallback(_ args: [GenuiValue], method: String) throws -> GenuiValue {
    guard let callback = args.first else {
      throw GenuiError(.eval, "array.\(method) expects a callback")
    }
    return callback
  }

  private func runArrayMethod(_ items: [GenuiValue], _ name: String, arguments args: [GenuiValue], env: GenuiEnv) throws -> GenuiValue {
    switch name {
    case "slice":
      let start = indices(args, items.count).start
      let end = indices(args, items.count).end
      return start < end ? .array(Array(items[start..<end])) : .array([])
    case "join":
      let separator = args.first.map { $0.isUndefined ? "," : $0.jsString } ?? ","
      return .string(items.map { item -> String in
        switch item {
        case .undefined, .null: return ""
        default: return item.jsString
        }
      }.joined(separator: separator))
    case "includes":
      let target = args.first ?? .undefined
      return .boolean(items.contains { $0.strictlyEquals(target) })
    case "indexOf":
      let target = args.first ?? .undefined
      return .number(Double(items.firstIndex { $0.strictlyEquals(target) } ?? -1))
    case "lastIndexOf":
      let target = args.first ?? .undefined
      return .number(Double(items.lastIndex { $0.strictlyEquals(target) } ?? -1))
    case "concat":
      var output = items
      for argument in args {
        if let array = argument.asArray { output.append(contentsOf: array) } else { output.append(argument) }
      }
      return .array(output)
    case "reverse":
      return .array(items.reversed())
    case "at":
      let raw = Int(args.first?.numberValue ?? 0)
      let index = raw < 0 ? items.count + raw : raw
      return index >= 0 && index < items.count ? items[index] : .undefined
    default:
      break
    }

    if name == "sort", args.isEmpty || args[0].isUndefined || args[0].asFunction == nil {
      var paired = items.enumerated().map { (order: $0.offset, value: $0.element) }
      paired.sort { left, right in
        let a = left.value.jsString
        let b = right.value.jsString
        if a == b { return left.order < right.order }
        return a < b
      }
      return .array(paired.map(\.value))
    }
    let callback = try arrayCallback(args, method: name)
    func each(_ values: [GenuiValue]) throws -> GenuiValue {
      try callValue(callback, arguments: values)
    }
    switch name {
    case "map":
      var output: [GenuiValue] = []
      for (index, item) in items.enumerated() {
        try step()
        output.append(try each([item, .number(Double(index)), .array(items)]))
      }
      return .array(output)
    case "filter":
      var output: [GenuiValue] = []
      for (index, item) in items.enumerated() {
        try step()
        if try each([item, .number(Double(index)), .array(items)]).isTruthy { output.append(item) }
      }
      return .array(output)
    case "forEach":
      for (index, item) in items.enumerated() {
        try step()
        _ = try each([item, .number(Double(index)), .array(items)])
      }
      return .undefined
    case "find":
      for (index, item) in items.enumerated() {
        try step()
        if try each([item, .number(Double(index)), .array(items)]).isTruthy { return item }
      }
      return .undefined
    case "findIndex":
      for (index, item) in items.enumerated() {
        try step()
        if try each([item, .number(Double(index)), .array(items)]).isTruthy { return .number(Double(index)) }
      }
      return .number(-1)
    case "findLast":
      for (index, item) in items.enumerated().reversed() {
        try step()
        if try each([item, .number(Double(index)), .array(items)]).isTruthy { return item }
      }
      return .undefined
    case "findLastIndex":
      for (index, item) in items.enumerated().reversed() {
        try step()
        if try each([item, .number(Double(index)), .array(items)]).isTruthy { return .number(Double(index)) }
      }
      return .number(-1)
    case "every":
      for (index, item) in items.enumerated() {
        try step()
        if !(try each([item, .number(Double(index)), .array(items)]).isTruthy) { return .boolean(false) }
      }
      return .boolean(true)
    case "some":
      for (index, item) in items.enumerated() {
        try step()
        if try each([item, .number(Double(index)), .array(items)]).isTruthy { return .boolean(true) }
      }
      return .boolean(false)
    case "flatMap":
      var output: [GenuiValue] = []
      for (index, item) in items.enumerated() {
        try step()
        let mapped = try each([item, .number(Double(index)), .array(items)])
        if let array = mapped.asArray { output.append(contentsOf: array) } else { output.append(mapped) }
      }
      return .array(output)
    case "sort":
      var paired: [(order: Int, value: GenuiValue)] = items.enumerated().map { (order: $0.offset, value: $0.element) }
      paired.sort { left, right in
        let result = (try? each([left.value, right.value]))?.numberValue ?? 0
        if result == 0 || result.isNaN { return left.order < right.order }
        return result < 0
      }
      return .array(paired.map(\.value))
    case "reduce", "reduceRight":
      let hasInitial = args.count > 1
      let source = name == "reduce" ? items : Array(items.reversed())
      var accumulator: GenuiValue
      var startIndex: Int
      if hasInitial {
        accumulator = args[1]
        startIndex = 0
      } else {
        guard let first = source.first else {
          throw GenuiError(.eval, "reduce of empty array with no initial value")
        }
        accumulator = first
        startIndex = 1
      }
      var index = startIndex
      while index < source.count {
        try step()
        accumulator = try each([accumulator, source[index], .number(Double(index)), .array(items)])
        index += 1
      }
      return accumulator
    default:
      throw GenuiError(.eval, "unsupported array method '\(name)'")
    }
  }

  private func indices(_ args: [GenuiValue], _ count: Int) -> (start: Int, end: Int) {
    func resolve(_ value: GenuiValue?, fallback: Int) -> Int {
      guard let value, let number = value.asNumber, !number.isNaN else { return fallback }
      let raw = Int(number)
      if raw < 0 { return max(0, count + raw) }
      return min(count, raw)
    }
    let start = resolve(args.first, fallback: 0)
    let end = args.count > 1 ? resolve(args[1], fallback: count) : count
    return (start, end)
  }

  // MARK: - String methods

  private func runStringMethod(_ string: String, _ name: String, arguments args: [GenuiValue]) throws -> GenuiValue? {
    let characters = Array(string)
    switch name {
    case "toUpperCase": return .string(string.uppercased())
    case "toLowerCase": return .string(string.lowercased())
    case "trim": return .string(string.trimmingCharacters(in: .whitespacesAndNewlines))
    case "trimStart": return .string(String(string.drop(while: \.isWhitespace)))
    case "trimEnd": return .string(String(string.reversed().drop(while: \.isWhitespace).reversed()))
    case "toString": return .string(string)
    case "includes":
      return .boolean(args.first.map { string.contains($0.jsString) } ?? false)
    case "startsWith":
      return .boolean(args.first.map { string.hasPrefix($0.jsString) } ?? false)
    case "endsWith":
      return .boolean(args.first.map { string.hasSuffix($0.jsString) } ?? false)
    case "charAt":
      let index = Int(args.first?.numberValue ?? 0)
      return index >= 0 && index < characters.count ? .string(String(characters[index])) : .string("")
    case "indexOf":
      let needle = args.first?.jsString ?? "undefined"
      guard let range = string.range(of: needle) else { return .number(-1) }
      return .number(Double(string.distance(from: string.startIndex, to: range.lowerBound)))
    case "slice", "substring":
      func resolve(_ value: GenuiValue?, fallback: Int) -> Int {
        guard let value, let number = value.asNumber, !number.isNaN else { return fallback }
        let raw = Int(number)
        if name == "substring" { return max(0, min(characters.count, raw)) }
        if raw < 0 { return max(0, characters.count + raw) }
        return min(characters.count, raw)
      }
      var start = resolve(args.first, fallback: 0)
      var end = args.count > 1 ? resolve(args[1], fallback: characters.count) : characters.count
      if end < start { swap(&start, &end) }
      return .string(start < end ? String(characters[start..<end]) : "")
    case "split":
      guard let separator = args.first?.jsString, !separator.isEmpty else {
        return .array(characters.map { .string(String($0)) })
      }
      return .array(string.components(separatedBy: separator).map { .string($0) })
    case "replace":
      guard args.count >= 2 else { return .string(string) }
      let search = args[0].jsString
      let replacement = args[1].jsString
      guard let range = string.range(of: search) else { return .string(string) }
      return .string(string.replacingCharacters(in: range, with: replacement))
    case "replaceAll":
      guard args.count >= 2 else { return .string(string) }
      return .string(string.replacingOccurrences(of: args[0].jsString, with: args[1].jsString))
    case "repeat":
      let count = max(0, min(1000, Int(args.first?.numberValue ?? 0)))
      return .string(String(repeating: string, count: count))
    case "padStart", "padEnd":
      guard args.count >= 1 else { return .string(string) }
      let target = max(0, min(1000, Int(args[0].numberValue)))
      let pad = (args.count > 1 ? args[1].jsString : " ").isEmpty ? " " : args[1].jsString
      guard characters.count < target else { return .string(string) }
      var padding = ""
      while padding.count < target - characters.count { padding += pad }
      let clipped = String(padding.prefix(target - characters.count))
      return .string(name == "padStart" ? clipped + string : string + clipped)
    case "concat":
      return .string(string + args.map(\.jsString).joined())
    default:
      return nil
    }
  }

  // MARK: - Operators

  static func applyUnary(_ op: String, _ value: GenuiValue) -> GenuiValue {
    switch op {
    case "!": return .boolean(!value.isTruthy)
    case "-": return .number(-value.numberValue)
    case "+": return .number(value.numberValue)
    case "~": return .number(Double(~Int32(value.numberValue.isFinite ? value.numberValue : 0)))
    case "typeof": return .string(value.jsTypeof)
    case "void": return .undefined
    default: return .undefined
    }
  }

  private func applyBinary(_ op: String, _ left: GenuiValue, _ right: GenuiValue) throws -> GenuiValue {
    switch op {
    case "+":
      if case .string = left { return .string(left.jsString + right.jsString) }
      if case .string = right { return .string(left.jsString + right.jsString) }
      return .number(left.numberValue + right.numberValue)
    case "-": return .number(left.numberValue - right.numberValue)
    case "*": return .number(left.numberValue * right.numberValue)
    case "/": return .number(left.numberValue / right.numberValue)
    case "%": return .number(left.numberValue.truncatingRemainder(dividingBy: right.numberValue))
    case "**": return .number(pow(left.numberValue, right.numberValue))
    case "==": return .boolean(left.looselyEquals(right))
    case "!=": return .boolean(!left.looselyEquals(right))
    case "===": return .boolean(left.strictlyEquals(right))
    case "!==": return .boolean(!left.strictlyEquals(right))
    case "<": return .boolean(compare(left, right) < 0)
    case "<=": return .boolean(compare(left, right) <= 0)
    case ">": return .boolean(compare(left, right) > 0)
    case ">=": return .boolean(compare(left, right) >= 0)
    case "&": return .number(Double(Int32(truncatingIfNeeded: integerValue(left)) & Int32(truncatingIfNeeded: integerValue(right))))
    case "|": return .number(Double(Int32(truncatingIfNeeded: integerValue(left)) | Int32(truncatingIfNeeded: integerValue(right))))
    case "^": return .number(Double(Int32(truncatingIfNeeded: integerValue(left)) ^ Int32(truncatingIfNeeded: integerValue(right))))
    case "<<": return .number(Double(Int32(truncatingIfNeeded: integerValue(left)) << (Int(integerValue(right)) & 31)))
    case ">>": return .number(Double(Int32(truncatingIfNeeded: integerValue(left)) >> (Int(integerValue(right)) & 31)))
    case ">>>": return .number(Double(UInt32(truncatingIfNeeded: integerValue(left)) >> (Int(integerValue(right)) & 31)))
    case "in":
      let key = left.jsString
      switch right {
      case .object(let fields): return .boolean(fields[key] != nil)
      case .array(let items):
        guard let index = GenuiValue.arrayIndex(key) else { return .boolean(false) }
        return .boolean(index < items.count)
      default:
        throw GenuiError(.eval, "'in' right side must be an object")
      }
    case "instanceof":
      throw GenuiError(.eval, "'instanceof' is not supported")
    default:
      throw GenuiError(.eval, "unsupported operator '\(op)'")
    }
  }

  /// Relational comparison: strings compare lexicographically, everything else by number.
  private func compare(_ left: GenuiValue, _ right: GenuiValue) -> Int {
    if let leftString = left.asString, let rightString = right.asString {
      if leftString < rightString { return -1 }
      if leftString > rightString { return 1 }
      return 0
    }
    let leftNumber = left.numberValue
    let rightNumber = right.numberValue
    if leftNumber.isNaN || rightNumber.isNaN { return 0 }
    if leftNumber < rightNumber { return -1 }
    if leftNumber > rightNumber { return 1 }
    return 0
  }

  private func integerValue(_ value: GenuiValue) -> Int64 {
    let number = value.numberValue
    guard number.isFinite else { return 0 }
    return Int64(number)
  }

  private func applyCompound(_ op: String, left: GenuiValue, right: GenuiValue) throws -> GenuiValue {
    switch op {
    case "+=": return try applyBinary("+", left, right)
    case "-=": return try applyBinary("-", left, right)
    case "*=": return try applyBinary("*", left, right)
    case "/=": return try applyBinary("/", left, right)
    case "%=": return try applyBinary("%", left, right)
    case "**=": return try applyBinary("**", left, right)
    case "<<=": return try applyBinary("<<", left, right)
    case ">>=": return try applyBinary(">>", left, right)
    case ">>>=": return try applyBinary(">>>", left, right)
    case "&=": return try applyBinary("&", left, right)
    case "|=": return try applyBinary("|", left, right)
    case "^=": return try applyBinary("^", left, right)
    case "??=": return left.isNullish ? right : left
    case "&&=": return left.isTruthy ? right : left
    case "||=": return left.isTruthy ? left : right
    default: throw GenuiError(.eval, "unsupported assignment '\(op)'")
    }
  }

  // MARK: - Statements

  private func runBlock(_ statements: [GenuiStmt], _ env: GenuiEnv) throws {
    for statement in statements {
      try runStatement(statement, env)
    }
  }

  private func runStatement(_ statement: GenuiStmt, _ env: GenuiEnv) throws {
    try step()
    switch statement {
    case .expression(let expression):
      _ = try evaluate(expression, env)
    case .variable(let kind, let declarations):
      let mutable = kind != "const"
      for declaration in declarations {
        let value: GenuiValue
        if let initializer = declaration.initializer {
          value = try evaluate(initializer, env)
        } else {
          value = .undefined
        }
        try bindPattern(declaration.pattern, value, env: env, mutable: mutable)
      }
    case .ifStatement(let test, let consequent, let alternate):
      if try evaluate(test, env).isTruthy {
        try runStatement(consequent, env)
      } else if let alternate {
        try runStatement(alternate, env)
      }
    case .block(let statements):
      try runBlock(statements, GenuiEnv(parent: env))
    case .returnStatement(let value):
      if let value {
        throw GenuiControlFlow.returnValue(try evaluate(value, env))
      }
      throw GenuiControlFlow.returnValue(.undefined)
    case .forStatement(let initializer, let test, let update, let body):
      let loop = GenuiEnv(parent: env)
      if let initializer { try runStatement(initializer, loop) }
      while true {
        try step()
        if let test, !(try evaluate(test, loop).isTruthy) { break }
        do {
          try runStatement(body, loop)
        } catch GenuiControlFlow.breakLoop {
          break
        } catch GenuiControlFlow.continueLoop {
          // fall through to the update step
        }
        if let update { _ = try evaluate(update, loop) }
      }
    case .forOfStatement(let left, let right, let body):
      let iterable = try evaluate(right, env)
      let items: [GenuiValue]
      if let array = iterable.asArray {
        items = array
      } else if let string = iterable.asString {
        items = Array(string).map { .string(String($0)) }
      } else {
        throw GenuiError(.eval, "for..of value is not iterable")
      }
      let loop = GenuiEnv(parent: env)
      for item in items {
        try step()
        let iteration = GenuiEnv(parent: loop)
        switch left {
        case .declaration(let kind, let pattern):
          try bindPattern(pattern, item, env: iteration, mutable: kind != "const")
        case .pattern(let pattern):
          try bindPattern(pattern, item, env: iteration, mutable: false)
        }
        do {
          try runStatement(body, iteration)
        } catch GenuiControlFlow.breakLoop {
          break
        } catch GenuiControlFlow.continueLoop {
          continue
        }
      }
    case .whileStatement(let test, let body):
      while try evaluate(test, env).isTruthy {
        try step()
        do {
          try runStatement(body, env)
        } catch GenuiControlFlow.breakLoop {
          break
        } catch GenuiControlFlow.continueLoop {
          continue
        }
      }
    case .doWhileStatement(let body, let test):
      while true {
        do {
          try runStatement(body, env)
        } catch GenuiControlFlow.breakLoop {
          break
        } catch GenuiControlFlow.continueLoop {
          // continue to the test
        }
        if !(try evaluate(test, env).isTruthy) { break }
      }
    case .breakStatement:
      throw GenuiControlFlow.breakLoop
    case .continueStatement:
      throw GenuiControlFlow.continueLoop
    case .throwStatement(let expression):
      throw GenuiError(.eval, "thrown value: \(try evaluate(expression, env).jsString)")
    case .empty:
      return
    }
  }

  // MARK: - Safe globals

  /// The safe global surface: pure, ambient values only. Built once and shared
  /// read-only across evaluations.
  static let builtins: GenuiEnv = makeBuiltins()

  private static func numberArgument(_ arguments: [GenuiValue], _ index: Int) -> Double {
    index < arguments.count ? arguments[index].numberValue : .nan
  }

  private static func unaryMath(_ body: @escaping (Double) -> Double) -> GenuiValue {
    .function(GenuiFunction(native: { arguments in
      .number(body(numberArgument(arguments, 0)))
    }))
  }

  private static func makeBuiltins() -> GenuiEnv {
    let env = GenuiEnv()

    var math: [String: GenuiValue] = [
      "PI": .number(.pi),
      "E": .number(M_E),
      "LN2": .number(log(2.0)),
      "LN10": .number(log(10.0)),
      "SQRT2": .number(2.0.squareRoot()),
      "abs": unaryMath(abs),
      "floor": unaryMath(floor),
      "ceil": unaryMath(ceil),
      "trunc": unaryMath { $0.rounded(.towardZero) },
      "sqrt": unaryMath { $0.squareRoot() },
      "log": unaryMath(log),
      "log2": unaryMath(log2),
      "log10": unaryMath(log10),
      "exp": unaryMath(exp),
      "sign": unaryMath { $0 > 0 ? 1 : ($0 < 0 ? -1 : $0) },
      "sin": unaryMath(sin),
      "cos": unaryMath(cos),
      "tan": unaryMath(tan),
      "asin": unaryMath(asin),
      "acos": unaryMath(acos),
      "atan": unaryMath(atan),
      "round": unaryMath { ($0 + 0.5).rounded(.down) },
      "random": .function(GenuiFunction(native: { _ in .number(Double.random(in: 0..<1)) })),
      "max": .function(GenuiFunction(native: { arguments in
        guard !arguments.isEmpty else { return .number(-.infinity) }
        return .number(arguments.map(\.numberValue).reduce(-.infinity) { max($0, $1) })
      })),
      "min": .function(GenuiFunction(native: { arguments in
        guard !arguments.isEmpty else { return .number(.infinity) }
        return .number(arguments.map(\.numberValue).reduce(.infinity) { min($0, $1) })
      })),
      "pow": .function(GenuiFunction(native: { arguments in
        .number(pow(numberArgument(arguments, 0), numberArgument(arguments, 1)))
      })),
      "atan2": .function(GenuiFunction(native: { arguments in
        .number(atan2(numberArgument(arguments, 0), numberArgument(arguments, 1)))
      })),
    ]
    math["hypot"] = .function(GenuiFunction(native: { arguments in
      .number(arguments.map(\.numberValue).map { $0 * $0 }.reduce(0, +).squareRoot())
    }))
    env.declare("Math", .object(math), mutable: false)

    env.declare("JSON", .object([
      "stringify": .function(GenuiFunction(native: { arguments in
        guard let value = arguments.first else { return .undefined }
        guard let text = GenuiJSON.stringify(value) else { return .undefined }
        return .string(text)
      })),
      "parse": .function(GenuiFunction(native: { arguments in
        guard let source = arguments.first?.asString else { return .undefined }
        return (try? GenuiJSON.parse(source)) ?? .undefined
      })),
    ]), mutable: false)

    env.declare("Object", .object([
      "keys": .function(GenuiFunction(native: { arguments in
        guard let first = arguments.first else { return .array([]) }
        if let fields = first.asObject { return .array(fields.keys.map { .string($0) }) }
        if let items = first.asArray { return .array(items.indices.map { .string(String($0)) }) }
        return .array([])
      })),
      "values": .function(GenuiFunction(native: { arguments in
        guard let first = arguments.first else { return .array([]) }
        if let fields = first.asObject { return .array(fields.values.map { $0 }) }
        if let items = first.asArray { return .array(items) }
        return .array([])
      })),
      "entries": .function(GenuiFunction(native: { arguments in
        guard let first = arguments.first else { return .array([]) }
        if let fields = first.asObject {
          return .array(fields.map { .array([.string($0.key), $0.value]) })
        }
        if let items = first.asArray {
          return .array(items.enumerated().map { .array([.string(String($0.offset)), $0.element]) })
        }
        return .array([])
      })),
      "assign": .function(GenuiFunction(native: { arguments in
        guard let first = arguments.first else { return .object([:]) }
        var merged = first.asObject ?? [:]
        for argument in arguments.dropFirst() {
          if let fields = argument.asObject {
            for (key, value) in fields where !GenuiRuntime.forbiddenKeys.contains(key) {
              merged[key] = value
            }
          }
        }
        return .object(merged)
      })),
      "fromEntries": .function(GenuiFunction(native: { arguments in
        var fields: [String: GenuiValue] = [:]
        for entry in arguments.first?.asArray ?? [] {
          if let pair = entry.asArray, pair.count >= 2 {
            let key = pair[0].jsString
            if !GenuiRuntime.forbiddenKeys.contains(key) { fields[key] = pair[1] }
          }
        }
        return .object(fields)
      })),
      "is": .function(GenuiFunction(native: { arguments in
        let left = arguments.count > 0 ? arguments[0] : .undefined
        let right = arguments.count > 1 ? arguments[1] : .undefined
        if case .number(let a) = left, case .number(let b) = right, a.isNaN, b.isNaN { return .boolean(true) }
        return .boolean(left.strictlyEquals(right))
      })),
    ]), mutable: false)

    env.declare("Number", .function(GenuiFunction(
      native: { arguments in
        guard let first = arguments.first else { return .number(0) }
        return .number(first.numberValue)
      },
      statics: [
        "isNaN": .function(GenuiFunction(native: { arguments in
          if let value = arguments.first, case .number(let number) = value { return .boolean(number.isNaN) }
          return .boolean(false)
        })),
        "isFinite": .function(GenuiFunction(native: { arguments in
          if let value = arguments.first, case .number(let number) = value { return .boolean(number.isFinite) }
          return .boolean(false)
        })),
        "isInteger": .function(GenuiFunction(native: { arguments in
          if let value = arguments.first, case .number(let number) = value {
            return .boolean(number.isFinite && number == number.rounded())
          }
          return .boolean(false)
        })),
        "parseFloat": .function(GenuiFunction(native: { arguments in
          .number(parseLeadingNumber(arguments.first?.jsString ?? "", allowFloat: true))
        })),
        "parseInt": .function(GenuiFunction(native: { arguments in
          .number(parseLeadingNumber(arguments.first?.jsString ?? "", allowFloat: false))
        })),
        "MAX_SAFE_INTEGER": .number(9_007_199_254_740_991),
        "MIN_SAFE_INTEGER": .number(-9_007_199_254_740_991),
      ]
    )), mutable: false)

    env.declare("Boolean", .function(GenuiFunction(native: { arguments in
      .boolean((arguments.first ?? .undefined).isTruthy)
    })), mutable: false)

    env.declare("String", .function(GenuiFunction(
      native: { arguments in
        guard let first = arguments.first else { return .string("") }
        return .string(first.jsString)
      },
      statics: [
        "fromCharCode": .function(GenuiFunction(native: { arguments in
          .string(String(arguments.compactMap { argument -> Character? in
            guard let scalar = Unicode.Scalar(UInt32(max(0, min(0x10FFFF, Int(argument.numberValue))))) else { return nil }
            return Character(scalar)
          }))
        })),
      ]
    )), mutable: false)

    env.declare("Array", .function(GenuiFunction(
      native: { arguments in
        if arguments.count == 1, case .number(let count) = arguments[0] {
          let clamped = max(0, min(1000, Int(count)))
          return .array(Array(repeating: .undefined, count: clamped))
        }
        return .array(arguments)
      },
      statics: [
        "isArray": .function(GenuiFunction(native: { arguments in
          .boolean(arguments.first?.asArray != nil)
        })),
        "from": .function(GenuiFunction(native: { arguments in
          guard let first = arguments.first else { return .array([]) }
          if let items = first.asArray { return .array(items) }
          if let string = first.asString { return .array(Array(string).map { .string(String($0)) }) }
          return .array([])
        })),
      ]
    )), mutable: false)

    env.declare("parseInt", .function(GenuiFunction(native: { arguments in
      let source = arguments.first?.jsString ?? ""
      if arguments.count > 1, !arguments[1].isUndefined {
        let radix = Int(arguments[1].numberValue)
        if radix >= 2 && radix <= 36 {
          let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
          let negative = trimmed.hasPrefix("-")
          let digits = trimmed.drop(while: { $0 == "-" || $0 == "+" })
          let valid = digits.prefix(while: { character in
            character.isHexDigit || (character.isLetter && Int(String(character), radix: radix) != nil)
          })
          guard let parsed = Int64(String(valid), radix: radix) else { return .number(.nan) }
          return .number(Double(negative ? -parsed : parsed))
        }
      }
      return .number(parseLeadingNumber(source, allowFloat: false))
    })), mutable: false)
    env.declare("parseFloat", .function(GenuiFunction(native: { arguments in
      .number(parseLeadingNumber(arguments.first?.jsString ?? "", allowFloat: true))
    })), mutable: false)
    env.declare("isNaN", .function(GenuiFunction(native: { arguments in
      .boolean((arguments.first ?? .undefined).numberValue.isNaN)
    })), mutable: false)
    env.declare("isFinite", .function(GenuiFunction(native: { arguments in
      .boolean((arguments.first ?? .undefined).numberValue.isFinite)
    })), mutable: false)

    env.declare("undefined", .undefined, mutable: false)
    env.declare("NaN", .nan, mutable: false)
    env.declare("Infinity", .number(.infinity), mutable: false)
    return env
  }

  /// Parse the numeric prefix of a string the way `parseInt` / `parseFloat` do.
  private static func parseLeadingNumber(_ source: String, allowFloat: Bool) -> Double {
    let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
    let characters = Array(trimmed)
    var index = 0
    if index < characters.count, characters[index] == "+" || characters[index] == "-" { index += 1 }
    var digits = ""
    var seenDot = false
    var seenExponent = false
    while index < characters.count {
      let character = characters[index]
      if character.isNumber {
        digits.append(character)
        index += 1
        continue
      }
      if character == ".", allowFloat, !seenDot, !seenExponent {
        seenDot = true
        digits.append(character)
        index += 1
        continue
      }
      if allowFloat, character == "e" || character == "E", !seenExponent, !digits.isEmpty {
        var probe = index + 1
        if probe < characters.count, characters[probe] == "+" || characters[probe] == "-" { probe += 1 }
        if probe < characters.count, characters[probe].isNumber {
          digits.append(character)
          if characters[index + 1] == "+" || characters[index + 1] == "-" {
            digits.append(characters[index + 1])
          }
          index = probe
          seenExponent = true
          continue
        }
      }
      break
    }
    guard !digits.isEmpty, let value = Double(digits) else { return .nan }
    return trimmed.hasPrefix("-") ? -value : value
  }
}

private extension Character {
  var isHexDigit: Bool {
    guard let scalar = unicodeScalars.first, unicodeScalars.count == 1 else { return false }
    switch scalar.value {
    case 48...57, 65...70, 97...102: return true
    default: return false
    }
  }
}

// MARK: - JSON

/// `JSON.stringify` / `JSON.parse` for surface values. Output follows the JS text
/// shape a surface can display or feed back into a prop.
enum GenuiJSON {
  static func stringify(_ value: GenuiValue) -> String? {
    switch value {
    case .undefined, .function:
      return nil
    case .null:
      return "null"
    case .boolean(let flag):
      return flag ? "true" : "false"
    case .number(let number):
      return number.isFinite ? GenuiNumberFormat.string(number) : "null"
    case .string(let text):
      return "\"\(escape(text))\""
    case .array(let items):
      return "[" + items.map { stringify($0) ?? "null" }.joined(separator: ",") + "]"
    case .object(let fields):
      let entries = fields.keys.sorted().compactMap { key -> String? in
        guard let encoded = stringify(fields[key] ?? .undefined) else { return nil }
        return "\"\(escape(key))\":\(encoded)"
      }
      return "{" + entries.joined(separator: ",") + "}"
    case .element:
      return "{}"
    }
  }

  private static func escape(_ text: String) -> String {
    var output = ""
    for scalar in text.unicodeScalars {
      switch scalar {
      case "\"": output += "\\\""
      case "\\": output += "\\\\"
      case "\n": output += "\\n"
      case "\r": output += "\\r"
      case "\t": output += "\\t"
      case "\u{8}": output += "\\b"
      case "\u{C}": output += "\\f"
      default:
        if scalar.value < 0x20 {
          output += "\\u" + hex4(scalar.value)
        } else {
          output.unicodeScalars.append(scalar)
        }
      }
    }
    return output
  }

  private static func hex4(_ value: UInt32) -> String {
    let digits = Array("0123456789abcdef")
    var output = ""
    for shift in stride(from: 12, through: 0, by: -4) {
      let nibble = Int((value >> UInt32(shift)) & 0xF)
      output.append(digits[nibble])
    }
    return output
  }

  static func parse(_ source: String) throws -> GenuiValue {
    let characters = Array(source)
    var index = 0

    func skipWhitespace() {
      while index < characters.count, characters[index].isWhitespace { index += 1 }
    }

    func parseValue() throws -> GenuiValue {
      skipWhitespace()
      guard index < characters.count else { throw GenuiError(.eval, "invalid JSON: unexpected end") }
      let character = characters[index]
      switch character {
      case "{":
        index += 1
        var fields: [String: GenuiValue] = [:]
        skipWhitespace()
        if index < characters.count, characters[index] == "}" {
          index += 1
          return .object(fields)
        }
        while true {
          skipWhitespace()
          guard index < characters.count, characters[index] == "\"" else {
            throw GenuiError(.eval, "invalid JSON: expected a key")
          }
          let key = try parseString()
          skipWhitespace()
          guard index < characters.count, characters[index] == ":" else {
            throw GenuiError(.eval, "invalid JSON: expected ':'")
          }
          index += 1
          if GenuiRuntime.forbiddenKeys.contains(key) { throw GenuiError(.eval, "invalid JSON: forbidden key") }
          fields[key] = try parseValue()
          skipWhitespace()
          guard index < characters.count else { throw GenuiError(.eval, "invalid JSON: unterminated object") }
          if characters[index] == "," {
            index += 1
            continue
          }
          if characters[index] == "}" {
            index += 1
            return .object(fields)
          }
          throw GenuiError(.eval, "invalid JSON: expected ',' or '}'")
        }
      case "[":
        index += 1
        var items: [GenuiValue] = []
        skipWhitespace()
        if index < characters.count, characters[index] == "]" {
          index += 1
          return .array(items)
        }
        while true {
          items.append(try parseValue())
          skipWhitespace()
          guard index < characters.count else { throw GenuiError(.eval, "invalid JSON: unterminated array") }
          if characters[index] == "," {
            index += 1
            continue
          }
          if characters[index] == "]" {
            index += 1
            return .array(items)
          }
          throw GenuiError(.eval, "invalid JSON: expected ',' or ']'")
        }
      case "\"":
        return .string(try parseString())
      case "t":
        if match("true") { return .boolean(true) }
        throw GenuiError(.eval, "invalid JSON")
      case "f":
        if match("false") { return .boolean(false) }
        throw GenuiError(.eval, "invalid JSON")
      case "n":
        if match("null") { return .null }
        throw GenuiError(.eval, "invalid JSON")
      default:
        var end = index
        if characters[end] == "-" { end += 1 }
        var digits = ""
        while end < characters.count, characters[end].isNumber || characters[end] == "." || characters[end] == "e"
          || characters[end] == "E" || characters[end] == "+" || characters[end] == "-"
        {
          digits.append(characters[end])
          end += 1
        }
        guard let number = Double(digits) else { throw GenuiError(.eval, "invalid JSON: invalid number") }
        index = end
        return .number(number)
      }
    }

    func parseString() throws -> String {
      index += 1  // opening quote
      var output = ""
      while index < characters.count {
        let character = characters[index]
        index += 1
        if character == "\"" { return output }
        if character == "\\" {
          guard index < characters.count else { throw GenuiError(.eval, "invalid JSON: unterminated escape") }
          let escaped = characters[index]
          index += 1
          switch escaped {
          case "\"": output.append("\"")
          case "\\": output.append("\\")
          case "/": output.append("/")
          case "b": output.append("\u{8}")
          case "f": output.append("\u{C}")
          case "n": output.append("\n")
          case "r": output.append("\r")
          case "t": output.append("\t")
          case "u":
            guard index + 4 <= characters.count,
              let value = UInt32(String(characters[index..<(index + 4)]), radix: 16),
              let scalar = Unicode.Scalar(value)
            else { throw GenuiError(.eval, "invalid JSON: invalid unicode escape") }
            output.append(Character(scalar))
            index += 4
          default:
            throw GenuiError(.eval, "invalid JSON: invalid escape")
          }
          continue
        }
        output.append(character)
      }
      throw GenuiError(.eval, "invalid JSON: unterminated string")
    }

    func match(_ literal: String) -> Bool {
      let expected = Array(literal)
      guard index + expected.count <= characters.count else { return false }
      for offset in 0..<expected.count where characters[index + offset] != expected[offset] { return false }
      index += expected.count
      return true
    }

    let value = try parseValue()
    skipWhitespace()
    guard index == characters.count else { throw GenuiError(.eval, "invalid JSON: trailing content") }
    return value
  }
}
