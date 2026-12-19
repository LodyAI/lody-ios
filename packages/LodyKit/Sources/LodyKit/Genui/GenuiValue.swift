import Foundation

// Values a rendered surface hands to the native catalog. They are decoded from the JSON
// `GenuiBridge` returns (see `apps/ios/runtime/genui/index.ts` for the wire format);
// evaluation itself happens in Lody's `@lody/genui` runtime, so this is data only.

/// A rendered catalog element.
struct GenuiElement: Sendable {
  let tag: String
  let props: [String: GenuiValue]
  let children: [GenuiValue]
}

/// A callable prop from one render: the bridge resolves it against that render only.
struct GenuiFunction: Sendable, Equatable {
  let generation: Int
  let index: Int
}

enum GenuiValue: Sendable {
  case undefined
  case null
  case boolean(Bool)
  case number(Double)
  case string(String)
  case array([GenuiValue])
  case object([String: GenuiValue])
  case element(GenuiElement)
  case function(GenuiFunction)
}

extension GenuiValue {
  /// `ToString` for the values a catalog control turns into text (option labels).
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
    case .object, .element: return "[object Object]"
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
}

// MARK: - Wire format

extension GenuiValue: Codable {
  private enum Tag: String, CodingKey {
    case object = "o"
    case element = "e"
    case props = "p"
    case children = "c"
    case function = "f"
    case number = "n"
  }

  init(from decoder: Decoder) throws {
    let single = try decoder.singleValueContainer()
    if single.decodeNil() {
      self = .null
    } else if let value = try? single.decode(Bool.self) {
      self = .boolean(value)
    } else if let value = try? single.decode(Double.self) {
      self = .number(value)
    } else if let value = try? single.decode(String.self) {
      self = .string(value)
    } else if let value = try? single.decode([GenuiValue].self) {
      self = .array(value)
    } else {
      let tagged = try decoder.container(keyedBy: Tag.self)
      if let tag = try tagged.decodeIfPresent(String.self, forKey: .element) {
        self = .element(GenuiElement(
          tag: tag,
          props: try tagged.decodeIfPresent([String: GenuiValue].self, forKey: .props) ?? [:],
          children: try tagged.decodeIfPresent([GenuiValue].self, forKey: .children) ?? []))
      } else if let fields = try tagged.decodeIfPresent([String: GenuiValue].self, forKey: .object) {
        self = .object(fields)
      } else if let reference = try tagged.decodeIfPresent([Int].self, forKey: .function), reference.count == 2 {
        self = .function(GenuiFunction(generation: reference[0], index: reference[1]))
      } else if let special = try tagged.decodeIfPresent(String.self, forKey: .number) {
        self = .number(Double(special) ?? .nan)
      } else {
        self = .undefined
      }
    }
  }

  /// Arguments a control passes to a handler: JSON data only.
  func encode(to encoder: Encoder) throws {
    var single = encoder.singleValueContainer()
    switch self {
    case .undefined, .null, .function, .element: try single.encodeNil()
    case .boolean(let value): try single.encode(value)
    case .number(let value): try value.isFinite ? single.encode(value) : single.encodeNil()
    case .string(let value): try single.encode(value)
    case .array(let items): try single.encode(items)
    case .object(let fields): try single.encode(fields)
    }
  }
}

/// ECMAScript `Number::toString` for the finite values a control displays.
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
}
