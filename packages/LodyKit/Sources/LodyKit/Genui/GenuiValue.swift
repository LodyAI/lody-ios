import Foundation

// The confined value model a Generative UI surface evaluates against. It mirrors the
// JavaScript data types the reference runtime (`@lody/genui`) exposes: primitives,
// arrays, plain objects, catalog elements and host/arrow functions. There is no
// bridging to Objective-C or JavaScriptCore: every operation is defined here, so
// the same semantics run on device and in the Linux parser tests.

/// A rendered catalog element produced by evaluating a JSX element.
struct GenuiElement: @unchecked Sendable {
  let tag: String
  let props: [String: GenuiValue]
  let children: [GenuiValue]
}

enum GenuiValue: @unchecked Sendable {
  case undefined
  case null
  case boolean(Bool)
  case number(Double)
  case string(String)
  case array([GenuiValue])
  case object([String: GenuiValue])
  case element(GenuiElement)
  case function(GenuiFunction)

  static let nan: GenuiValue = .number(.nan)
}

/// A callable value: either a native host function or an arrow/function expression
/// that captured its defining environment.
final class GenuiFunction: @unchecked Sendable {
  let name: String
  /// Interpreted functions carry their AST and captured environment.
  let params: [GenuiPattern]
  let expressionBody: GenuiExpr?
  let blockBody: [GenuiStmt]?
  let environment: GenuiEnv?
  /// Native functions (state setters, `lody.*`, builtins) carry a closure instead.
  let native: (([GenuiValue]) -> GenuiValue)?
  /// Static members readable through member access (e.g. `Number.isInteger`).
  var statics: [String: GenuiValue] = [:]

  init(native: @escaping ([GenuiValue]) -> GenuiValue) {
    self.name = ""
    self.params = []
    self.expressionBody = nil
    self.blockBody = nil
    self.environment = nil
    self.native = native
  }

  convenience init(native: @escaping ([GenuiValue]) -> GenuiValue, statics: [String: GenuiValue]) {
    self.init(native: native)
    self.statics = statics
  }

  init(name: String, params: [GenuiPattern], body: GenuiFunctionBody, environment: GenuiEnv) {
    self.name = name
    self.params = params
    switch body {
    case .expression(let expr):
      self.expressionBody = expr
      self.blockBody = nil
    case .block(let statements):
      self.expressionBody = nil
      self.blockBody = statements
    }
    self.environment = environment
    self.native = nil
  }
}

// MARK: - Names the evaluator refuses

enum GenuiRuntime {
  /// Property names that must never be read or written through member access.
  static let forbiddenKeys: Set<String> = ["__proto__", "prototype", "constructor"]
}

// MARK: - JS coercions

extension GenuiValue {
  var isNullish: Bool {
    switch self {
    case .undefined, .null: return true
    default: return false
    }
  }

  var isUndefined: Bool {
    if case .undefined = self { return true }
    return false
  }

  var isTruthy: Bool {
    switch self {
    case .undefined, .null: return false
    case .boolean(let value): return value
    case .number(let value): return value != 0 && !value.isNaN
    case .string(let value): return !value.isEmpty
    case .array, .object, .element, .function: return true
    }
  }

  var jsTypeof: String {
    switch self {
    case .undefined: return "undefined"
    case .null: return "object"
    case .boolean: return "boolean"
    case .number: return "number"
    case .string: return "string"
    case .array, .object, .element: return "object"
    case .function: return "function"
    }
  }

  /// `ToNumber`: strings trim and parse, everything else follows the JS table.
  var numberValue: Double {
    switch self {
    case .undefined: return .nan
    case .null: return 0
    case .boolean(let value): return value ? 1 : 0
    case .number(let value): return value
    case .string(let value):
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      if trimmed.isEmpty { return 0 }
      if trimmed == "Infinity" || trimmed == "+Infinity" { return .infinity }
      if trimmed == "-Infinity" { return -.infinity }
      if trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") {
        return Double(UInt64(trimmed.dropFirst(2), radix: 16) ?? .max)
      }
      if trimmed.hasPrefix("0b") || trimmed.hasPrefix("0B") {
        return Double(UInt64(trimmed.dropFirst(2), radix: 2) ?? .max)
      }
      if trimmed.hasPrefix("0o") || trimmed.hasPrefix("0O") {
        return Double(UInt64(trimmed.dropFirst(2), radix: 8) ?? .max)
      }
      return Double(trimmed) ?? .nan
    case .array(let items):
      switch items.count {
      case 0: return 0
      case 1: return items[0].numberValue
      default: return .nan
      }
    case .object, .element, .function: return .nan
    }
  }

  /// `ToString`, matching the JS conversions a surface relies on (template literals,
  /// string concatenation, `{expr}` text holes).
  var jsString: String {
    switch self {
    case .undefined: return "undefined"
    case .null: return "null"
    case .boolean(let value): return value ? "true" : "false"
    case .number(let value): return GenuiNumberFormat.string(value)
    case .string(let value): return value
    case .array(let items):
      return items.map { item in
        switch item {
        case .undefined, .null: return ""
        default: return item.jsString
        }
      }.joined(separator: ",")
    case .object: return "[object Object]"
    case .element: return "[object Object]"
    case .function: return "function () { [native code] }"
    }
  }

  var asString: String? {
    if case .string(let value) = self { return value }
    return nil
  }

  var asNumber: Double? {
    if case .number(let value) = self { return value }
    return nil
  }

  var asBool: Bool? {
    if case .boolean(let value) = self { return value }
    return nil
  }

  var asObject: [String: GenuiValue]? {
    if case .object(let value) = self { return value }
    return nil
  }

  var asArray: [GenuiValue]? {
    if case .array(let value) = self { return value }
    return nil
  }

  var asFunction: GenuiFunction? {
    if case .function(let value) = self { return value }
    return nil
  }

  var asElement: GenuiElement? {
    if case .element(let value) = self { return value }
    return nil
  }

  /// Read a property. Missing members read as `undefined`, as in JavaScript;
  /// prototype-visible names are refused before they are looked up.
  func property(_ key: String) -> GenuiValue {
    if GenuiRuntime.forbiddenKeys.contains(key) { return .undefined }
    switch self {
    case .array(let items):
      if key == "length" { return .number(Double(items.count)) }
      if let index = GenuiValue.arrayIndex(key), index < items.count { return items[index] }
      return .undefined
    case .string(let value):
      if key == "length" { return .number(Double(value.count)) }
      if let index = GenuiValue.arrayIndex(key) {
        let characters = Array(value)
        if index < characters.count { return .string(String(characters[index])) }
      }
      return .undefined
    case .object(let fields):
      return fields[key] ?? .undefined
    case .element(let element):
      if key == "props" {
        var fields: [String: GenuiValue] = [:]
        for (name, value) in element.props { fields[name] = value }
        return .object(fields)
      }
      return .undefined
    case .function(let function):
      return function.statics[key] ?? .undefined
    default:
      return .undefined
    }
  }

  /// Non-negative integer array index for a property name such as `0` or `12`.
  static func arrayIndex(_ key: String) -> Int? {
    guard !key.isEmpty, key.allSatisfy({ $0.isNumber && $0.isASCII }) else { return nil }
    return Int(key)
  }

  /// `==` (loose equality) for the operand shapes a surface can produce.
  func looselyEquals(_ other: GenuiValue) -> Bool {
    if case .undefined = self, case .null = other { return true }
    if case .null = self, case .undefined = other { return true }
    if case .undefined = self, case .undefined = other { return true }
    if case .null = self, case .null = other { return true }
    if let left = self.asNumber, let right = other.asNumber { return left == right }
    if let left = self.asString, let right = other.asString { return left == right }
    if case .boolean = self { return GenuiValue.number(numberValue).looselyEquals(other) }
    if case .boolean = other { return looselyEquals(GenuiValue.number(other.numberValue)) }
    if case .number = self, let right = other.asString { return numberValue == GenuiValue.string(right).numberValue }
    if case .number = other, let left = self.asString { return GenuiValue.string(left).numberValue == other.numberValue }
    return strictlyEquals(other)
  }

  /// `===` (strict equality).
  func strictlyEquals(_ other: GenuiValue) -> Bool {
    switch (self, other) {
    case (.undefined, .undefined), (.null, .null):
      return true
    case (.boolean(let left), .boolean(let right)):
      return left == right
    case (.number(let left), .number(let right)):
      return left == right
    case (.string(let left), .string(let right)):
      return left == right
    default:
      return false
    }
  }
}

/// ECMAScript `Number::toString` for the finite values a surface renders.
enum GenuiNumberFormat {
  static func string(_ value: Double) -> String {
    if value.isNaN { return "NaN" }
    if value == .infinity { return "Infinity" }
    if value == -.infinity { return "-Infinity" }
    if value == 0 { return "0" }
    let magnitude = abs(value)
    if value == value.rounded(), magnitude < 1e21 {
      // Integer-valued numbers print without a fractional part, including `-0`.
      if magnitude < 9.007_199_254_740_992e15 {
        return String(Int64(value))
      }
      return String(value)
    }
    // Swift's shortest round-trip description matches JavaScript's for the
    // fractional values a surface derives; only exponent spelling differs.
    return String(value)
  }

  /// `toFixed`: fixed-point with `digits` fraction digits, rounding half away
  /// from zero like the JavaScript method.
  static func fixed(_ value: Double, digits: Int) -> String {
    guard value.isFinite else { return string(value) }
    let clamped = max(0, min(20, digits))
    var factor = 1.0
    for _ in 0..<clamped { factor *= 10 }
    let scaled = (abs(value) * factor).rounded()
    let wholeDigits = String(Int64(scaled / factor))
    guard clamped > 0 else { return (value < 0 ? "-" : "") + wholeDigits }
    let remainder = Int64(scaled.truncatingRemainder(dividingBy: factor))
    var fraction = String(remainder)
    while fraction.count < clamped { fraction = "0" + fraction }
    return (value < 0 ? "-" : "") + wholeDigits + "." + fraction
  }
}
