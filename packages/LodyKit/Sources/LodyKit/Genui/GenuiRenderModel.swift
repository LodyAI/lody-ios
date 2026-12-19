import Foundation

// The rendered tree the view layer consumes: evaluated surface values converted into
// text, catalog elements and unknown-tag placeholders. Keeping this conversion pure
// makes the catalog contract testable without UIKit.

indirect enum GenuiRenderedNode {
  case text(String)
  case element(tag: String, props: [String: GenuiValue], children: [GenuiRenderedNode])
  case unknown(tag: String, children: [GenuiRenderedNode])

  /// Stable identity for view reconciliation: same key, same view instance.
  var kindKey: String {
    switch self {
    case .text: return "#text"
    case .element(let tag, _, _): return tag
    case .unknown(let tag, _): return "#unknown:\(tag)"
    }
  }

  var children: [GenuiRenderedNode] {
    switch self {
    case .text: return []
    case .element(_, _, let children), .unknown(_, let children): return children
    }
  }

  var props: [String: GenuiValue] {
    if case .element(_, let props, _) = self { return props }
    return [:]
  }

  /// Text a renderer shows for a leaf or inline element, joining nested children.
  var plainText: String {
    switch self {
    case .text(let text): return text
    case .element(_, _, let children), .unknown(_, let children): return children.map(\.plainText).joined()
    }
  }
}

enum GenuiRenderedTree {
  private enum Scope {
    case normal, mock, svg
  }

  static func nodes(from values: [GenuiValue]) -> [GenuiRenderedNode] {
    var diagnostics: [GenuiDiagnostic] = []
    return nodes(from: values, diagnostics: &diagnostics)
  }

  static func nodes(from values: [GenuiValue], diagnostics: inout [GenuiDiagnostic]) -> [GenuiRenderedNode] {
    convert(values, scope: .normal, diagnostics: &diagnostics)
  }

  private static func convert(
    _ values: [GenuiValue],
    scope: Scope,
    diagnostics: inout [GenuiDiagnostic]
  ) -> [GenuiRenderedNode] {
    var output: [GenuiRenderedNode] = []
    for value in values {
      output.append(contentsOf: convert(value, scope: scope, diagnostics: &diagnostics))
    }
    return output
  }

  private static func convert(
    _ value: GenuiValue,
    scope: Scope,
    diagnostics: inout [GenuiDiagnostic]
  ) -> [GenuiRenderedNode] {
    switch value {
    case .undefined, .null, .boolean:
      // `{cond && <Badge/>}` renders nothing when the condition is false.
      return []
    case .string(let text):
      // An empty text hole (`{false}` joined into text) renders nothing, as in React.
      return text.isEmpty ? [] : [.text(text)]
    case .number(let number):
      return [.text(GenuiNumberFormat.string(number))]
    case .array(let items):
      return convert(items, scope: scope, diagnostics: &diagnostics)
    case .object, .function:
      return [.text(value.jsString)]
    case .element(let element):
      return convert(element, scope: scope, diagnostics: &diagnostics)
    }
  }

  private static func convert(
    _ element: GenuiElement,
    scope: Scope,
    diagnostics: inout [GenuiDiagnostic]
  ) -> [GenuiRenderedNode] {
    if element.tag == "#fragment" {
      return convert(element.children, scope: scope, diagnostics: &diagnostics)
    }
    if element.tag == GenuiCatalog.mockRoot {
      let children = convert(element.children, scope: .mock, diagnostics: &diagnostics)
      return [.element(tag: element.tag, props: element.props, children: children)]
    }
    if element.tag == GenuiCatalog.svgRoot {
      let children = convert(element.children, scope: .svg, diagnostics: &diagnostics)
      return [.element(tag: element.tag, props: element.props, children: children)]
    }
    switch scope {
    case .mock where GenuiCatalog.mockChildren.contains(element.tag):
      let children = convert(element.children, scope: .mock, diagnostics: &diagnostics)
      return [.element(tag: element.tag, props: element.props, children: children)]
    case .svg where GenuiCatalog.svgChildren.contains(element.tag):
      let children = convert(element.children, scope: .svg, diagnostics: &diagnostics)
      return [.element(tag: element.tag, props: element.props, children: children)]
    case .normal where GenuiCatalog.components.contains(element.tag):
      let children = convert(element.children, scope: .normal, diagnostics: &diagnostics)
      return [.element(tag: element.tag, props: element.props, children: children)]
    default:
      diagnostics.append(GenuiDiagnostic(.catalog, "unknown component '\(element.tag)'"))
      let children = convert(element.children, scope: .normal, diagnostics: &diagnostics)
      return [.unknown(tag: element.tag, children: children)]
    }
  }
}
