import XCTest
@testable import LodyKit

/// Unit coverage for the confined Generative UI runtime: directive extraction,
/// JSX/streaming parsing, the expression evaluator, the host-owned state store and
/// the surface compiler's fallback behavior. Pure Foundation; no UIKit.
final class GenuiTests: XCTestCase {
  private var surfaceCounter = 0

  private func check(
    _ condition: Bool, _ name: String, _ detail: @autoclosure () -> String = "",
    file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertTrue(condition, "\(name) \(detail())", file: file, line: line)
  }

  private func checkEqual(
    _ actual: String, _ expected: String, _ name: String,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    check(actual == expected, name, "got '\(actual)' expected '\(expected)'", file: file, line: line)
  }

  private func checkEqual(
    _ actual: Bool, _ expected: Bool, _ name: String,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    check(actual == expected, name, "got \(actual) expected \(expected)", file: file, line: line)
  }

  private func checkEqual(
    _ actual: Double, _ expected: Double, _ name: String,
    file: StaticString = #filePath, line: UInt = #line
  ) {
    check(actual == expected, name, "got \(actual) expected \(expected)", file: file, line: line)
  }

  private func makeRuntime(
    _ source: String, streaming: Bool = false, capabilities: GenuiCapabilities = GenuiCapabilities()
  ) -> GenuiSurfaceRuntime {
    surfaceCounter += 1
    return GenuiSurfaceRuntime(
      id: "test-\(surfaceCounter)", source: source, streaming: streaming, capabilities: capabilities)
  }

  private func textContent(of value: GenuiValue) -> String {
    switch value {
    case .string(let text): return text
    case .number(let number): return GenuiNumberFormat.string(number)
    case .array(let items): return items.map(textContent).joined()
    case .element(let element): return element.children.map(textContent).joined()
    default: return ""
    }
  }

  /// Evaluates one expression the way a `{expr}` hole does. Evaluation failures
  /// come back as a sentinel string so a missing throw fails the assertion cleanly.
  private func evaluateExpression(_ source: String) -> GenuiValue {
    do {
      let expression = try GenuiParser.parseExpressionString(source, phase: .eval)
      let evaluator = GenuiEvaluator()
      return try evaluator.evaluateTopLevel(expression, GenuiEnv(parent: GenuiEvaluator.builtins))
    } catch {
      return .string("<threw: \(error)>")
    }
  }

  private func evaluateExpressionExpression(_ expression: GenuiExpr) throws -> GenuiValue {
    let evaluator = GenuiEvaluator()
    return try evaluator.evaluateTopLevel(expression, GenuiEnv(parent: GenuiEvaluator.builtins))
  }

  private func findElementProps(_ values: [GenuiValue], tag: String) -> [String: GenuiValue]? {
    for value in values {
      if case .element(let element) = value {
        if element.tag == tag { return element.props }
        if let found = findElementProps(element.children, tag: tag) { return found }
      }
    }
    return nil
  }

  // MARK: - Directives
  func testDirectives() throws {

do {
  let source = """
    {@state const [seats, setSeats] = useState(3)}
    {@state const [tier, setTier] = useState('nvme')}
    <Card><Text>{seats}</Text></Card>
    """
  let split = try GenuiDirectives.split(source)
  check(split.directives.count == 2, "directive count")
  check(split.directives[0].name == "state", "directive name")
  checkEqual(split.directives[0].code, "const [seats, setSeats] = useState(3)", "directive code")
  check(split.view.contains("<Card>"), "view keeps markup")

  // Braces inside strings, template literals and comments do not end a directive early.
  let tricky = """
    {@state const [label, setLabel] = useState(`a } ${'}'} b`)}
    <Text>{label}</Text>
    """
  let trickySplit = try GenuiDirectives.split(tricky)
  check(trickySplit.directives.count == 1, "template directive")
  check(trickySplit.view.contains("<Text>"), "template view")

  let commented = "{@state const [a, setA] = useState(1) /* } */}\n<Text>{a}</Text>"
  let commentedSplit = try GenuiDirectives.split(commented)
  check(commentedSplit.directives.count == 1, "comment directive")

  // Object braces inside a JSX hole are not directives.
  let withHole = "<Text>{JSON.stringify({ a: 1 })}</Text>{@state const [x, setX] = useState(1)}"
  let holeSplit = try GenuiDirectives.split(withHole)
  check(holeSplit.directives.count == 1, "hole braces kept")
  check(holeSplit.view.contains("JSON.stringify({ a: 1 })"), "hole preserved")

  // Streaming holds back an unclosed directive instead of failing.
  let partial = GenuiDirectives.splitPartial("{@state const [x, setX] = useState(1)}\n<Text>ok</Text>\n{@state const [y")
  check(partial.directives.count == 1, "partial directive committed")
  check(partial.pending.hasPrefix("{@state const [y"), "pending directive")

  do {
    _ = try GenuiDirectives.split("{@state const [x, setX] = useState(1)\n<Text/>")
    check(false, "unclosed directive throws")
  } catch let error as GenuiError {
    check(error.phase == .directives, "unclosed directive phase")
  }
}

  }

  // MARK: - JSXparsing
  func testJSXparsing() throws {

do {
  let fragment = try GenuiParser.parseView("<Card><Row gap={8}><Text muted>Hello</Text></Row></Card>")
  check(fragment.children.count == 1, "top-level element")
  if case .element(let card) = fragment.children[0] {
    checkEqual(card.tag, "Card", "card tag")
    if case .element(let row) = card.children[0] {
      checkEqual(row.tag, "Row", "row tag")
      check(row.props.count == 1, "row props")
    } else {
      check(false, "row element")
    }
  } else {
    check(false, "card element")
  }

  // JSX whitespace normalization.
  let textTree = try GenuiParser.parseView("""
    <Text>
      line one
        line   two
      <Badge tone="success">ok</Badge>
    </Text>
    """)
  if case .element(let text) = textTree.children[0] {
    if case .text(let value) = text.children[0] {
      checkEqual(value, "line one line   two", "jsx text normalization")
    } else {
      check(false, "jsx text child")
    }
    check(text.children.count == 2, "jsx nested element child")
  } else {
    check(false, "text element")
  }

  // Namespaced tags, SVG tag and attribute names.
  let namespaced = try GenuiParser.parseView("<Mock><Mock:Row><Mock:Box flex={2} tone=\"soft\" label=\"A\" /></Mock:Row></Mock><svg viewBox=\"0 0 10 10\"><svg:text x={1} y={2}>t</svg:text><rect rx={2} /></svg>")
  check(namespaced.children.count == 2, "namespaced top level")
  if case .element(let mock) = namespaced.children[0] {
    if case .element(let row) = mock.children[0] {
      checkEqual(row.tag, "Mock:Row", "namespaced row")
    } else {
      check(false, "namespaced row element")
    }
  } else {
    check(false, "mock element")
  }

  // Unclosed element fails strict parse.
  do {
    _ = try GenuiParser.parseView("<Card><Text>hello</Card>")
    check(false, "mismatched closing tag throws")
  } catch {
    check(true, "mismatched closing tag")
  }

  // Errors inside attribute expressions surface as jsx phase.
  do {
    _ = try GenuiParser.parseView("<Card><Text>{1 +}</Text></Card>")
    check(false, "bad expression throws")
  } catch let error as GenuiError {
    check(error.phase == .jsx, "bad expression phase")
  }
}

  }

  // MARK: - Partialviewstreaming
  func testPartialviewstreaming() throws {

do {
  let partial = GenuiPartialView.parse("<Card>\n  <Text>Hello</Text>\n  <Row><Tex")
  check(partial.children.count == 1, "only committed top-level nodes")
  if case .element(let card) = partial.children[0] {
    check(card.children.count == 2, "committed children only")
    if case .element(let row) = card.children[1] {
      checkEqual(row.tag, "Row", "open child committed")
      check(row.children.isEmpty, "open child has no committed children")
    } else {
      check(false, "open child element")
    }
  } else {
    check(false, "partial card element")
  }
  check(partial.pending.contains("<Tex"), "pending tail")
  check(partial.diagnostics.isEmpty, "partial no diagnostics for truncated open tag")

  let midAttribute = GenuiPartialView.parse("<Card><Badge tone=\"warn")
  check(midAttribute.children.count == 1, "half-written attribute holds element")
  if case .element(let badge) = midAttribute.children.first {
    check(badge.children.isEmpty, "held element has no children")
  } else {
    check(false, "held element")
  }
  check(midAttribute.pending.contains("tone="), "pending half attribute")

  let midElement = GenuiPartialView.parse("<Card>\n  <Text>Hi</Text>\n  <Badge tone=\"warning\">High</Badge>")
  if case .element(let card) = midElement.children.first {
    check(card.children.count == 2, "later sibling committed after close")
  } else {
    check(false, "mid element")
  }

  let hole = GenuiPartialView.parse("<Text>{value")
  check(hole.children.count == 1, "unclosed hole holds element")
  if case .element(let text) = hole.children.first {
    check(text.children.isEmpty, "unclosed hole has no committed child")
  } else {
    check(false, "unclosed hole element")
  }
  check(hole.pending == "{value", "unclosed hole text")

  let emptyHole = GenuiPartialView.parse("<Text>{/* comment */}done</Text>")
  if case .element(let text) = emptyHole.children.first {
    check(text.children.count == 1, "comment hole skipped")
    if case .text(let content) = text.children[0] {
      checkEqual(content, "done", "text after comment hole")
    }
  } else {
    check(false, "empty hole element")
  }

  let invalid = GenuiPartialView.parse("<Text>{1 +}</Text>")
  check(invalid.diagnostics.count == 1, "invalid expression diagnostic")
  check(invalid.diagnostics.first?.phase == .jsx, "invalid expression phase")
}

  }

  // MARK: - Statedeclarations
  func testStatedeclarations() throws {

do {
  let declarations = try GenuiStateDirectiveParser.parse("const [shards, setShards] = useState(4), [tier, setTier] = useState('nvme')")
  check(declarations.count == 2, "two declarators")
  checkEqual(declarations[0].name, "shards", "state name")
  checkEqual(declarations[0].setter, "setShards", "state setter")
  checkEqual(declarations[1].name, "tier", "second state name")

  let noInitial = try GenuiStateDirectiveParser.parse("const [x, setX] = useState()")
  check(try evaluateExpressionExpression(noInitial[0].initializer).isUndefined, "missing initializer")

  do {
    _ = try GenuiStateDirectiveParser.parse("let [x, setX] = useState(1)")
    check(false, "let state throws")
  } catch {
    check(true, "let state throws")
  }
  do {
    _ = try GenuiStateDirectiveParser.parse("const x = useState(1)")
    check(false, "non-array pattern throws")
  } catch {
    check(true, "non-array pattern throws")
  }
  do {
    _ = try GenuiStateDirectiveParser.parse("const [x, setX] = createState(1)")
    check(false, "non-useState throws")
  } catch {
    check(true, "non-useState throws")
  }
}

  }

  // MARK: - Expressions
  func testExpressions() throws {

do {
  checkEqual((evaluateExpression("1 + 2 * 3")).asNumber ?? .nan, 7, "precedence")
  checkEqual((evaluateExpression("2 ** 3 ** 2")).asNumber ?? .nan, 512, "power right assoc")
  checkEqual((evaluateExpression("'a' + 1 + 2")).asString ?? "", "a12", "string concat")
  checkEqual((evaluateExpression("1 + 2 + 'a'")).asString ?? "", "3a", "number then concat")
  checkEqual((evaluateExpression("10 / 4")).asNumber ?? .nan, 2.5, "division")
  checkEqual((evaluateExpression("'5' * 2")).asNumber ?? .nan, 10, "string coercion")
  checkEqual((evaluateExpression("true ? 'yes' : 'no'")).asString ?? "", "yes", "ternary")
  checkEqual((evaluateExpression("null ?? 'fallback'")).asString ?? "", "fallback", "nullish")
  checkEqual((evaluateExpression("0 || 4")).asNumber ?? .nan, 4, "or")
  checkEqual((evaluateExpression("1 && 'x'")).asString ?? "", "x", "and")
  checkEqual((evaluateExpression("`a${1 + 1}b`")).asString ?? "", "a2b", "template")
  checkEqual((evaluateExpression("!0")).asBool ?? false, true, "unary not")
  checkEqual((evaluateExpression("typeof [1]")).asString ?? "", "object", "typeof array")
  checkEqual((evaluateExpression("-3 + 5")).asNumber ?? .nan, 2, "unary minus")
  checkEqual((evaluateExpression("[1, 2, 3].length")).asNumber ?? .nan, 3, "array length")
  checkEqual((evaluateExpression("[1, 2, 3][1]")).asNumber ?? .nan, 2, "array index")
  checkEqual((evaluateExpression("'hello'.toUpperCase()")).asString ?? "", "HELLO", "string method")
  checkEqual((evaluateExpression("' a b '.trim()")).asString ?? "", "a b", "trim")
  checkEqual((evaluateExpression("'abcdef'.slice(1, 4)")).asString ?? "", "bcd", "string slice")
  checkEqual((evaluateExpression("'a-b-c'.split('-').join('|')")).asString ?? "", "a|b|c", "split join")
  checkEqual((evaluateExpression("[1,2,3].map((n) => n * 2).join(',')")).asString ?? "", "2,4,6", "map callback")
  checkEqual((evaluateExpression("[1,2,3,4].filter((n) => n % 2 === 0).length")).asNumber ?? .nan, 2, "filter")
  checkEqual((evaluateExpression("[1,2,3].reduce((a, b) => a + b, 0)")).asNumber ?? .nan, 6, "reduce")
  checkEqual((evaluateExpression("[3,1,2].sort((a, b) => a - b).join(',')")).asString ?? "", "1,2,3", "sort")
  checkEqual((evaluateExpression("[1,2,3].find((n) => n > 1)")).asNumber ?? .nan, 2, "find")
  checkEqual((evaluateExpression("[1,2,3].some((n) => n > 2)")).asBool ?? false, true, "some")
  checkEqual((evaluateExpression("[1,2,3].every((n) => n > 0)")).asBool ?? false, true, "every")
  checkEqual((evaluateExpression("[[1],[2]].flatMap((a) => a).join(',')")).asString ?? "", "1,2", "flatMap")
  checkEqual((evaluateExpression("({ a: 1, b: 2 }).b")).asNumber ?? .nan, 2, "object literal")
  checkEqual((evaluateExpression("({ ...{ a: 1 }, b: 2 }).a")).asNumber ?? .nan, 1, "object spread")
  checkEqual((evaluateExpression("Object.keys({ a: 1, b: 2 }).sort().join(',')")).asString ?? "", "a,b", "object keys")
  checkEqual((evaluateExpression("JSON.stringify({ a: [1, 'x'] })")).asString ?? "", "{\"a\":[1,\"x\"]}", "json stringify")
  checkEqual((evaluateExpression("JSON.parse('{\"a\":2}').a")).asNumber ?? .nan, 2, "json parse")
  checkEqual((evaluateExpression("Math.max(1, 9, 4)")).asNumber ?? .nan, 9, "math max")
  checkEqual((evaluateExpression("Math.round(2.5)")).asNumber ?? .nan, 3, "math round")
  checkEqual((evaluateExpression("(3).toFixed(2)")).asString ?? "", "3.00", "toFixed")
  checkEqual((evaluateExpression("String(12)")).asString ?? "", "12", "String()")
  checkEqual((evaluateExpression("Number('12') + 1")).asNumber ?? .nan, 13, "Number()")
  checkEqual((evaluateExpression("parseInt('42px')")).asNumber ?? .nan, 42, "parseInt")
  checkEqual((evaluateExpression("parseFloat('3.5rem')")).asNumber ?? .nan, 3.5, "parseFloat")
  checkEqual((evaluateExpression("(null)?.foo === undefined")).asBool ?? false, true, "optional chain")
  checkEqual((evaluateExpression("`${undefined}`")).asString ?? "", "undefined", "template undefined")
  checkEqual((evaluateExpression("[1,2,3].map((n, i) => i + ':' + n).join(' ')")).asString ?? "", "0:1 1:2 2:3", "map with index")
  checkEqual((evaluateExpression("((x) => { const y = x * 2; return y + 1; })(4)")).asNumber ?? .nan, 9, "arrow block body")
  checkEqual((evaluateExpression("(() => { let total = 0; for (const n of [1,2,3]) { total += n; } return total; })()")).asNumber ?? .nan, 6, "for of block")
  checkEqual((evaluateExpression("[1,2,3].includes(2)")).asBool ?? false, true, "includes")
  checkEqual((evaluateExpression("'aB'.toLowerCase()")).asString ?? "", "ab", "lowercase")
  checkEqual((evaluateExpression("Object.entries({ a: 1 })[0][0]")).asString ?? "", "a", "entries")
  checkEqual((evaluateExpression("Array.isArray([])")).asBool ?? false, true, "isArray")
  checkEqual((evaluateExpression("Number.isInteger(3)")).asBool ?? false, true, "isInteger")
  checkEqual((evaluateExpression("isNaN(Number('x'))")).asBool ?? false, true, "isNaN")
}

// Unknown names throw; prototype access is refused.
do {
  check(evaluateExpression("2 * (tier === 'nvme' ? 1 : 2)").asString?.hasPrefix("<threw") == true, "unknown name throws")
  check(evaluateExpression("({}).constructor").asString?.hasPrefix("<threw") == true, "constructor access refused")
}

// JSX inside a callback expression.
do {
  let value = evaluateExpression("[1,2].map((n) => <Badge tone=\"warning\">{n}</Badge>)")
  guard let array = value.asArray else {
    check(false, "jsx map array")
    return
  }
  check(array.count == 2, "jsx map count")
  if case .element(let element) = array[1] {
    checkEqual(element.tag, "Badge", "jsx map tag")
    checkEqual(element.props["tone"]?.asString ?? "", "warning", "jsx map prop")
    checkEqual(textContent(of: .element(element)), "2", "jsx map child")
  } else {
    check(false, "jsx map element")
  }
}

  }

  // MARK: - Surfaceruntime
  func testSurfaceruntime() throws {

do {
  let source = """
    {@state const [seats, setSeats] = useState(3)}
    <Card>
      <Row>
        <Text>{seats} seats · ${seats * 24}/month</Text>
        <Slider value={seats} min={1} max={10} onChange={(n) => setSeats(n)} />
      </Row>
    </Card>
    """
  let runtime = makeRuntime(source)
  let first = runtime.render()
  checkEqual(textContent(of: first.first ?? .undefined), "3 seats · $72/month", "initial render text")
  check(runtime.diagnostics.isEmpty, "no diagnostics", "\(runtime.diagnostics)")

  guard let props = findElementProps(first, tag: "Slider"), let onChange = props["onChange"]?.asFunction else {
    check(false, "slider onChange found")
    return
  }
  _ = try runtime.evaluator.callTopLevel(.function(onChange), arguments: [.number(7)])
  let second = runtime.render()
  checkEqual(textContent(of: second.first ?? .undefined), "7 seats · $168/month", "state write rerenders")
  check(runtime.state.get("seats").asNumber == 7, "state stored")

  runtime.state.set("seats", .number(2))
  let rendered = runtime.render()
  checkEqual(textContent(of: rendered.first ?? .undefined), "2 seats · $48/month", "direct state set")
}

// Updater arrows read the committed value.
do {
  let source = """
    {@state const [count, setCount] = useState(0)}
    <Card><Button onClick={() => setCount((c) => c + 1)}>Add</Button></Card>
    """
  let runtime = makeRuntime(source)
  let children = runtime.render()
  guard let props = findElementProps(children, tag: "Button"), let onClick = props["onClick"]?.asFunction else {
    check(false, "button onClick")
    return
  }
  _ = try runtime.evaluator.callTopLevel(.function(onClick), arguments: [])
  check(runtime.state.get("count").asNumber == 1, "updater setter", "value \(runtime.state.get("count"))")
}

// Duplicate state names are diagnosed; the first declaration wins.
do {
  let source = """
    {@state const [value, setValue] = useState(65)}
    {@state const [enabled, setEnabled] = useState(true)}
    {@state const [value, setDup] = useState(1)}
    <Card><Text>{value}</Text><Checkbox checked={enabled} onCheckedChange={setEnabled} /></Card>
    """
  let runtime = makeRuntime(source)
  let rendered = runtime.render()
  check(runtime.diagnostics.contains { $0.phase == .state && $0.message.contains("duplicate state 'value'") }, "duplicate state diagnostic")
  checkEqual(textContent(of: rendered.first ?? .undefined), "65", "first declaration wins")
}

do {
  let runtime = makeRuntime("{@state const [broken, setBroken] = useState(missing + 1)}<Text>{broken}</Text>")
  let rendered = runtime.render()
  check(!runtime.diagnostics.isEmpty, "initializer error diagnosed")
  check(rendered.isEmpty, "missing state drops expression, not the surface")
  check(!runtime.isFatal, "state error is not fatal")
}

// Capabilities: lody.sendPrompt bridges to the host.
do {
  var sent: [String] = []
  var capabilities = GenuiCapabilities()
  capabilities.sendPrompt = { sent.append($0) }
  let runtime = makeRuntime("<Card><Button onClick={() => lody.sendPrompt(`Draft ${2} shards`)}>Go</Button></Card>", capabilities: capabilities)
  let children = runtime.render()
  guard let props = findElementProps(children, tag: "Button"), let onClick = props["onClick"]?.asFunction else {
    check(false, "sendPrompt button")
    return
  }
  _ = try runtime.evaluator.callTopLevel(.function(onClick), arguments: [])
  check(sent == ["Draft 2 shards"], "sendPrompt capability", "\(sent)")
}

// Streaming flag and commit behavior.
do {
  let runtime = makeRuntime("<Card><Text>hi</Text></Card>", streaming: true)
  _ = runtime.render()
  check(!runtime.isFatal, "streaming empty view not fatal yet")
  check(runtime.update(source: "<Card><Text>hi</Text></Card>", streaming: false), "streaming flag change updates")
  _ = runtime.render()
  check(!runtime.isFatal, "committed view mounts")
}

do {
  let broken = makeRuntime("<Card><Text>{1 +}</Text></Card>")
  _ = broken.render()
  check(broken.compiled.diagnostics.contains { $0.phase == .jsx }, "syntax error diagnostic")
  check(broken.isFatal, "unparseable view falls back to code block")
}

// Unknown directive is reported and the rest of the surface still mounts.
do {
  let runtime = makeRuntime("{@effect const x = 1}\n<Text>ok</Text>")
  let rendered = runtime.render()
  check(runtime.diagnostics.contains { $0.phase == .directives && $0.message.contains("unknown directive") }, "unknown directive")
  checkEqual(textContent(of: rendered.first ?? .undefined), "ok", "unknown directive keeps view")
}

// State survives a streaming revision for the same surface id (Revision contract).
do {
  let store = GenuiSurfaceStateStore()
  let first = GenuiSurfaceRuntime(id: "revision", source: "{@state const [seats, setSeats] = useState(3)}\n<Text>{seats}</Text>", streaming: true, stateStore: store)
  _ = first.render()
  first.state.set("seats", .number(9))
  let second = GenuiSurfaceRuntime(id: "revision", source: "{@state const [seats, setSeats] = useState(3)}\n<Text>{seats} seats</Text>", streaming: true, stateStore: store)
  let children = second.render()
  checkEqual(textContent(of: children.first ?? .undefined), "9 seats", "state survives revision")
}

// Streaming partial surface renders committed nodes only and ignores the pending tail.
do {
  let runtime = makeRuntime("{@state const [n, setN] = useState(2)}\n<Card><Text>{n} items</Text><Row><Te", streaming: true)
  let children = runtime.render()
  checkEqual(textContent(of: children.first ?? .undefined), "2 items", "streaming prefix renders")
  check(runtime.compiled.pending.contains("<Te"), "pending tail held")
  check(runtime.diagnostics.isEmpty, "streaming tail no diagnostics")
  check(!runtime.isFatal, "streaming not fatal")
}

// Comment holes are skipped.
do {
  let runtime = makeRuntime("<Card>{/* nothing */}<Text>ok</Text></Card>")
  let children = runtime.render()
  checkEqual(textContent(of: children.first ?? .undefined), "ok", "comment hole")
}

  }

  // MARK: - Numberformatting
  func testNumberformatting() throws {

do {
  checkEqual(GenuiNumberFormat.string(3), "3", "integer formatting")
  checkEqual(GenuiNumberFormat.string(2.5), "2.5", "fraction formatting")
  checkEqual(GenuiNumberFormat.string(-0), "0", "negative zero")
  checkEqual(GenuiNumberFormat.string(.nan), "NaN", "nan")
  checkEqual(GenuiNumberFormat.fixed(3, digits: 2), "3.00", "toFixed integer")
  checkEqual(GenuiNumberFormat.fixed(1.006, digits: 2), "1.01", "toFixed rounding")
  checkEqual(GenuiNumberFormat.fixed(-2.5, digits: 0), "-3", "toFixed negative")
}

  }
  // MARK: - CatalogAndRenderedTree
  func testCatalogAndRenderedTree() throws {

do {
  let runtime = makeRuntime("<Card><Text muted>Hello</Text>{false}<Text>{1}</Text><Nope>x</Nope><Mock><Mock:Row><Mock:Box label=\"A\" /></Mock:Row></Mock><svg viewBox=\"0 0 10 10\"><rect width={4} height={4} /></svg></Card>")
  let values = runtime.render()
  var diagnostics: [GenuiDiagnostic] = []
  let nodes = GenuiRenderedTree.nodes(from: values, diagnostics: &diagnostics)
  if case .element(let tag, let props, let children)? = nodes.first, tag == "Card" {
    check(props.isEmpty, "card props empty")
    check(children.count == 5, "rendered child count", "\(children.count)")
    check(children[0].kindKey == "Text" && children[0].plainText == "Hello", "text child")
    check(children[1].plainText == "1", "number child renders as text")
    check(children[2].kindKey == "#unknown:Nope", "unknown tag placeholder")
    check(children[3].kindKey == "Mock" && children[3].children.first?.kindKey == "Mock:Row", "mock subtree kept")
    check(children[4].kindKey == "svg" && children[4].children.first?.kindKey == "rect", "svg subtree kept")
  } else {
    check(false, "card root node")
  }
  check(diagnostics.count == 1 && diagnostics.first?.phase == .catalog, "unknown tag diagnostic")

  let stray = GenuiRenderedTree.nodes(from: [.element(GenuiElement(tag: "Mock:Row", props: [:], children: []))])
  check(stray.first?.kindKey == "#unknown:Mock:Row", "mock child outside mock")
  let strayRect = GenuiRenderedTree.nodes(from: [.element(GenuiElement(tag: "rect", props: [:], children: []))])
  check(strayRect.first?.kindKey == "#unknown:rect", "svg child outside svg")

  check(GenuiCatalog.symbol(for: "circle-check") == "checkmark.circle", "icon map direct")
  check(GenuiCatalog.symbol(for: "x-circle") == "xmark.circle", "icon map alias")
  check(GenuiCatalog.symbol(for: "nonexistent-glyph") == nil, "icon map unknown")
  check(GenuiCatalog.svgAllowedAttributes(for: "rect").contains("width"), "svg whitelist rect")
  check(!GenuiCatalog.svgAllowedAttributes(for: "rect").contains("href"), "svg whitelist refuses href")
}

  }
}
