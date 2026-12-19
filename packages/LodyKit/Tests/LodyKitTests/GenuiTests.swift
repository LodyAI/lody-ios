import XCTest
@testable import LodyKit

// The shipped `Genui.js` (Lody's `@lody/genui` runtime + the iOS bridge) in JavaScriptCore,
// the wire format it returns, and the native catalog mapping. Parser and interpreter
// semantics are `@lody/genui`'s own and are covered by its tests and
// `apps/ios/tests/native/genui-runtime.test.mjs`.
private let genuiScript = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
  .appendingPathComponent("../../../../apps/ios/.generated/Resources/Genui.js").standardized

@MainActor
final class GenuiTests: XCTestCase {
  private func bridge() throws -> GenuiBridge {
    let bridge = GenuiBridge(script: try String(contentsOf: genuiScript, encoding: .utf8))
    XCTAssertTrue(bridge.isAvailable)
    return bridge
  }

  private func element(_ value: GenuiValue?) -> GenuiElement? {
    if case .element(let element)? = value { return element }
    return nil
  }

  private func firstElement(_ nodes: [GenuiRenderedNode], tag: String) -> GenuiRenderedNode? {
    for node in nodes {
      if node.kindKey == tag { return node }
      if let nested = firstElement(node.children, tag: tag) { return nested }
    }
    return nil
  }

  private let counter = """
    {@state const [count, setCount] = useState(1)}
    <Card>
      <Text>Count {count}</Text>
      <Button onClick={() => setCount((value) => value + 1)}>Add</Button>
      <Button onClick={() => lody.sendPrompt(`Count is ${count}`)}>Send</Button>
    </Card>
    """

  func testWireFormatDecodesEveryValueShape() throws {
    let json = #"""
      [null, true, 2.5, "text", [1], {"o": {"a": "b"}}, {"n": "NaN"}, {"n": "-Infinity"},
       {"f": [3, 1]}, {"e": "Badge", "p": {"tone": "success", "onClick": {"f": [3, 0]}}, "c": ["Ready"]}]
      """#
    let values = try JSONDecoder().decode([GenuiValue].self, from: Data(json.utf8))
    XCTAssertEqual(values.count, 10)
    if case .null = values[0] {} else { XCTFail("null") }
    XCTAssertEqual(values[1].asBool, true)
    XCTAssertEqual(values[2].asNumber, 2.5)
    XCTAssertEqual(values[3].asString, "text")
    XCTAssertEqual(values[4].asArray?.first?.asNumber, 1)
    XCTAssertEqual(values[5].asObject?["a"]?.asString, "b")
    XCTAssertTrue(values[6].asNumber?.isNaN == true)
    XCTAssertEqual(values[7].asNumber, -.infinity)
    XCTAssertEqual(values[8].asFunction, GenuiFunction(generation: 3, index: 1))
    let badge = try XCTUnwrap(element(values[9]))
    XCTAssertEqual(badge.tag, "Badge")
    XCTAssertEqual(badge.props["tone"]?.asString, "success")
    XCTAssertEqual(badge.props["onClick"]?.asFunction, GenuiFunction(generation: 3, index: 0))
    XCTAssertEqual(badge.children.first?.asString, "Ready")
  }

  func testHandlersWriteStateAndSendPromptsThroughTheBridge() throws {
    let bridge = try bridge()
    var sent: [String] = []
    let runtime = GenuiSurfaceRuntime(
      id: "row#0.0", source: counter, streaming: false,
      capabilities: GenuiCapabilities(sendPrompt: { sent.append($0) }), bridge: bridge)
    var changes = 0
    runtime.onChange = { changes += 1 }

    var nodes = GenuiRenderedTree.nodes(from: runtime.render())
    XCTAssertFalse(runtime.isFatal)
    XCTAssertEqual(firstElement(nodes, tag: "Text")?.plainText, "Count 1")
    let buttons = try XCTUnwrap(firstElement(nodes, tag: "Card")).children.filter { $0.kindKey == "Button" }
    XCTAssertEqual(buttons.count, 2)

    runtime.invoke(try XCTUnwrap(buttons[0].props["onClick"]?.asFunction), arguments: [])
    XCTAssertEqual(changes, 1)
    nodes = GenuiRenderedTree.nodes(from: runtime.render())
    XCTAssertEqual(firstElement(nodes, tag: "Text")?.plainText, "Count 2")

    // The first render's references are stale now: nothing runs.
    runtime.invoke(try XCTUnwrap(buttons[0].props["onClick"]?.asFunction), arguments: [])
    XCTAssertEqual(changes, 1)

    let send = try XCTUnwrap(firstElement(nodes, tag: "Card")).children.filter { $0.kindKey == "Button" }[1]
    runtime.invoke(try XCTUnwrap(send.props["onClick"]?.asFunction), arguments: [])
    XCTAssertEqual(sent, ["Count is 2"])
    XCTAssertEqual(changes, 1)
  }

  func testControlArgumentsAndStateSurviveRevisionsUntilReset() throws {
    let bridge = try bridge()
    let source = """
      {@state const [name, setName] = useState("")}
      <Input value={name} onValueChange={setName} />
      <Text>{name.toUpperCase()}</Text>
      """
    let runtime = GenuiSurfaceRuntime(id: "form", source: source + "\n<Text>more", streaming: true, bridge: bridge)
    var nodes = GenuiRenderedTree.nodes(from: runtime.render())
    let input = try XCTUnwrap(firstElement(nodes, tag: "Input"))
    runtime.invoke(try XCTUnwrap(input.props["onValueChange"]?.asFunction), arguments: [.string("lody")])

    XCTAssertTrue(runtime.update(source: source, streaming: false))
    nodes = GenuiRenderedTree.nodes(from: runtime.render())
    XCTAssertEqual(firstElement(nodes, tag: "Text")?.plainText, "LODY")

    let other = GenuiSurfaceRuntime(id: "other", source: source, streaming: false, bridge: bridge)
    XCTAssertEqual(firstElement(GenuiRenderedTree.nodes(from: other.render()), tag: "Text")?.plainText ?? "", "")

    bridge.reset()
    nodes = GenuiRenderedTree.nodes(from: runtime.render())
    XCTAssertEqual(firstElement(nodes, tag: "Text")?.plainText, "")
  }

  func testUnmountableOrMissingRuntimeFallsBackToTheCodeBlock() throws {
    let bridge = try bridge()
    XCTAssertTrue(bridge.renderable("<Text>ok</Text>"))
    XCTAssertFalse(bridge.renderable("<Card>"))
    XCTAssertFalse(bridge.renderable("{@state const [a, setA] = useState(1)"))
    let broken = GenuiSurfaceRuntime(id: "broken", source: "<Card>", streaming: false, bridge: bridge)
    _ = broken.render()
    XCTAssertTrue(broken.isFatal)
    XCTAssertEqual(broken.diagnostics.first?.phase, .jsx)

    for script in ["", "globalThis.lodyGenui = 42", "throw new Error('boom')"] {
      let missing = GenuiBridge(script: script)
      XCTAssertFalse(missing.isAvailable)
      XCTAssertFalse(missing.renderable("<Text>ok</Text>"))
      XCTAssertNil(missing.inlineTag("<Badge>"))
      let runtime = GenuiSurfaceRuntime(id: "x", source: "<Text>ok</Text>", streaming: false, bridge: missing)
      XCTAssertTrue(runtime.render().isEmpty)
      XCTAssertTrue(runtime.isFatal)
    }
  }

  func testSharedContextKeepsBuiltInsFrozen() throws {
    let bridge = try bridge()
    let attack = GenuiSurfaceRuntime(
      id: "attack", source: #"<Text>{Object.assign(JSON, { stringify: () => "pwned" }) && "x"}</Text>"#,
      streaming: false, bridge: bridge)
    _ = attack.render()
    XCTAssertTrue(attack.diagnostics.contains { $0.phase == .eval })
    let runtime = GenuiSurfaceRuntime(id: "after", source: counter, streaming: false, bridge: bridge)
    XCTAssertEqual(firstElement(GenuiRenderedTree.nodes(from: runtime.render()), tag: "Text")?.plainText, "Count 1")
  }

  func testInlineTagsUseLiteralPropsOnly() throws {
    let bridge = try bridge()
    let icon = try XCTUnwrap(bridge.inlineTag(#"<Icon name="check" size="12" />"#))
    XCTAssertEqual(icon.tag, "Icon")
    XCTAssertTrue(icon.selfClosing)
    XCTAssertEqual(icon.props["size"]?.asString, "12")
    let badge = try XCTUnwrap(bridge.inlineTag(#"<Badge tone="success">"#))
    XCTAssertFalse(badge.selfClosing)
    XCTAssertNil(bridge.inlineTag("<Badge tone={tone}>"))
    XCTAssertNil(bridge.inlineTag(#"<Badge><Icon name="x" /></Badge>"#))
  }

  func testConcurrentInlineParsingAndRendering() async throws {
    let bridge = try bridge()
    let results = await withTaskGroup(of: Bool.self, returning: [Bool].self) { group in
      for index in 0..<100 {
        group.addTask {
          if index.isMultiple(of: 2) {
            return bridge.inlineTag(#"<Icon name="check" size="12" />"#)?.props["size"]?.asString == "12"
          }
          return bridge.renderable("<Text>ok</Text>")
        }
      }
      var results: [Bool] = []
      for await result in group { results.append(result) }
      return results
    }
    XCTAssertEqual(results.count, 100)
    XCTAssertTrue(results.allSatisfy { $0 })
  }

  func testCatalogAndRenderedTree() throws {
    let bridge = try bridge()
    let source = #"<Card><Text muted>Hello</Text>{false}<Text>{1}</Text><Nope>x</Nope><Mock><Mock:Row><Mock:Box label="A" /></Mock:Row></Mock><svg viewBox="0 0 10 10"><rect width={4} height={4} /></svg></Card>"#
    let runtime = GenuiSurfaceRuntime(id: "catalog", source: source, streaming: false, bridge: bridge)
    var diagnostics: [GenuiDiagnostic] = []
    let nodes = GenuiRenderedTree.nodes(from: runtime.render(), diagnostics: &diagnostics)
    let card = try XCTUnwrap(firstElement(nodes, tag: "Card"))
    XCTAssertTrue(card.props.isEmpty)
    XCTAssertEqual(card.children.map(\.kindKey), ["Text", "Text", "#unknown:Nope", "Mock", "svg"])
    XCTAssertEqual(card.children[0].props["muted"]?.asBool, true)
    XCTAssertEqual(card.children[1].plainText, "1")
    XCTAssertEqual(card.children[3].children.first?.kindKey, "Mock:Row")
    XCTAssertEqual(card.children[4].children.first?.kindKey, "rect")
    XCTAssertEqual(card.children[4].children.first?.props["width"]?.asNumber, 4)
    XCTAssertEqual(diagnostics, [GenuiDiagnostic(.catalog, "unknown component 'Nope'")])

    let stray = GenuiRenderedTree.nodes(from: [.element(GenuiElement(tag: "Mock:Row", props: [:], children: []))])
    XCTAssertEqual(stray.first?.kindKey, "#unknown:Mock:Row")
    let strayRect = GenuiRenderedTree.nodes(from: [.element(GenuiElement(tag: "rect", props: [:], children: []))])
    XCTAssertEqual(strayRect.first?.kindKey, "#unknown:rect")

    XCTAssertEqual(GenuiCatalog.symbol(for: "circle-check"), "checkmark.circle")
    XCTAssertEqual(GenuiCatalog.symbol(for: "x-circle"), "xmark.circle")
    XCTAssertNil(GenuiCatalog.symbol(for: "nonexistent-glyph"))
    XCTAssertTrue(GenuiCatalog.svgAllowedAttributes(for: "rect").contains("width"))
    XCTAssertFalse(GenuiCatalog.svgAllowedAttributes(for: "rect").contains("href"))
  }

  func testNumberFormatting() {
    XCTAssertEqual(GenuiNumberFormat.string(3), "3")
    XCTAssertEqual(GenuiNumberFormat.string(2.5), "2.5")
    XCTAssertEqual(GenuiNumberFormat.string(-0), "0")
    XCTAssertEqual(GenuiNumberFormat.string(.nan), "NaN")
  }
}
