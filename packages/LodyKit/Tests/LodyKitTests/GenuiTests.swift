import MarkdownParser
import UIKit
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
    let numeric = try XCTUnwrap(bridge.inlineTag(#"<Icon name="check" size={16} />"#))
    XCTAssertEqual(numeric.tag, "Icon")
    XCTAssertEqual(numeric.props["size"]?.asNumber, 16)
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

  // MARK: - Layout & Rendering

  private func mountHost(
    id: String,
    source: String,
    width: CGFloat = 320,
    bridge: GenuiBridge
  ) -> GenuiSurfaceHost {
    let runtime = GenuiSurfaceRuntime(id: id, source: source, streaming: false, bridge: bridge)
    let host = GenuiSurfaceHost(runtime: runtime, context: GenuiRenderContext())
    let height = host.measure(width)
    host.frame = CGRect(x: 0, y: 0, width: width, height: height)
    host.layoutIfNeeded()
    layoutRecursively(host)
    return host
  }

  private func layoutRecursively(_ view: UIView) {
    view.setNeedsLayout()
    view.layoutIfNeeded()
    for subview in view.subviews {
      layoutRecursively(subview)
    }
  }

  private func descendants<T: UIView>(of type: T.Type, in root: UIView) -> [T] {
    var result: [T] = []
    for subview in root.subviews {
      if let match = subview as? T { result.append(match) }
      result.append(contentsOf: descendants(of: type, in: subview))
    }
    return result
  }

  func testRowDoesNotCollapseNestedColumnOrCardAndRespectsFlex() throws {
    let bridge = try bridge()
    let source = """
      <Column gap={8}>
        <Row gap={8}>
          <Column>
            <Heading level={4}>Cluster Sizing</Heading>
            <Text muted>Automatic replica failover</Text>
          </Column>
          <Button>Apply</Button>
        </Row>
        <Row gap={8}>
          <Column flex={1}><Text>Left</Text></Column>
          <Column flex={2}><Text>Right</Text></Column>
        </Row>
        <Row gap={8}>
          <Card flex={1}><Text>Card A</Text></Card>
          <Card flex={1}><Text>Card B</Text></Card>
        </Row>
      </Column>
      """
    let host = mountHost(id: "row-nested", source: source, width: 320, bridge: bridge)
    let rows = descendants(of: GenuiStackView.self, in: host).filter { $0.genuiKind == "Row" }
    XCTAssertEqual(rows.count, 3)

    // Row 0: Column must not collapse to 1 pt and must stay beside Button within 320 pt.
    let firstColumn = try XCTUnwrap(rows[0].children.first)
    let firstButton = try XCTUnwrap(rows[0].children.last)
    XCTAssertGreaterThan(firstColumn.frame.width, 100)
    XCTAssertEqual(firstColumn.frame.minY, 0, accuracy: 20)
    XCTAssertLessThanOrEqual(firstButton.frame.maxX, 320.5)
    XCTAssertGreaterThan(firstButton.frame.minX, firstColumn.frame.maxX)

    // Row 1: flex={1} and flex={2} divide 312 pt (320 - 8 gap) 1:2.
    let flexLeft = rows[1].children[0]
    let flexRight = rows[1].children[1]
    XCTAssertEqual(flexLeft.frame.width, 104, accuracy: 1.5)
    XCTAssertEqual(flexRight.frame.width, 208, accuracy: 1.5)

    // Row 2: Two flex={1} Cards sit side by side without collapsing.
    let cardA = rows[2].children[0]
    let cardB = rows[2].children[1]
    XCTAssertEqual(cardA.frame.width, 156, accuracy: 1.5)
    XCTAssertEqual(cardB.frame.width, 156, accuracy: 1.5)
    XCTAssertEqual(cardA.frame.minY, cardB.frame.minY, accuracy: 1)
  }

  func testRowShrinksTextBeforeWrappingAndClampsOversizedButton() throws {
    let bridge = try bridge()
    let shrinkSource = """
      <Row gap={8}>
        <Text>Enable automatic high-availability replica failover for production shards</Text>
        <Switch checked={true} />
      </Row>
      """
    let host = mountHost(id: "row-shrink", source: shrinkSource, width: 320, bridge: bridge)
    let row = try XCTUnwrap(descendants(of: GenuiStackView.self, in: host).first { $0.genuiKind == "Row" })
    let textView = row.children[0]
    let switchView = row.children[1]
    // Text shrinks to share the line with Switch rather than kicking Switch to a second line.
    XCTAssertGreaterThan(textView.frame.width, 150)
    XCTAssertLessThanOrEqual(switchView.frame.maxX, 320.5)
    XCTAssertGreaterThanOrEqual(switchView.frame.minX, textView.frame.maxX)
    XCTAssertLessThan(switchView.frame.minY, textView.frame.maxY)

    let longButtonSource = """
      <Row>
        <Button>Generate Terraform configuration for all twelve production database shards with failover</Button>
      </Row>
      """
    let buttonHost = mountHost(id: "row-long-button", source: longButtonSource, width: 240, bridge: bridge)
    let buttonRow = try XCTUnwrap(descendants(of: GenuiStackView.self, in: buttonHost).first { $0.genuiKind == "Row" })
    XCTAssertLessThanOrEqual(buttonRow.children[0].frame.maxX, 240.5)
  }

  func testGridSpanCardHeaderAndBoxLayout() throws {
    let bridge = try bridge()
    let source = """
      <Grid cols={2} gap={12}>
        <Card title="Latency" subtitle="p95"><Text>42 ms</Text></Card>
        <Box variant="tinted" tone="success"><Text>Healthy</Text></Box>
        <Card span={2} caption="Updated live"><Text>All checks passing</Text></Card>
      </Grid>
      """
    let host = mountHost(id: "grid-card-box", source: source, width: 320, bridge: bridge)
    let grid = try XCTUnwrap(descendants(of: GenuiGridView.self, in: host).first)
    XCTAssertEqual(grid.children.count, 3)
    XCTAssertEqual(grid.children[0].frame.width, 154, accuracy: 1)
    XCTAssertEqual(grid.children[1].frame.width, 154, accuracy: 1)
    // Equal-height stretch across row 0.
    XCTAssertEqual(grid.children[0].frame.height, grid.children[1].frame.height, accuracy: 1)
    // Span=2 item fills the full 320 pt grid width on row 1.
    XCTAssertEqual(grid.children[2].frame.width, 320, accuracy: 1)
    XCTAssertGreaterThan(grid.children[2].frame.minY, grid.children[0].frame.maxY)
  }

  func testUnknownContainerPreservesChildrenAndReconciles() throws {
    let bridge = try bridge()
    let source = #"<FuturePanel><Button>Retry</Button></FuturePanel>"#
    let host = mountHost(id: "unknown-container", source: source, width: 320, bridge: bridge)
    let unknown = try XCTUnwrap(descendants(of: GenuiUnknownView.self, in: host).first)
    XCTAssertEqual(unknown.genuiKind, "#unknown:FuturePanel")
    let buttons = descendants(of: GenuiButtonView.self, in: unknown)
    XCTAssertEqual(buttons.count, 1)
    XCTAssertGreaterThan(buttons[0].frame.height, 20)
  }

  func testMockExplicitSizeAndRightSideLabelsRender() throws {
    let bridge = try bridge()
    let explicitSource = #"<Mock w={120} h={44}><Mock:Row><Mock:Box label="A" /><Mock:Box label="B" /></Mock:Row></Mock>"#
    let smallHost = mountHost(id: "mock-small", source: explicitSource, width: 320, bridge: bridge)
    let smallMock = try XCTUnwrap(descendants(of: GenuiMockView.self, in: smallHost).first)
    XCTAssertEqual(smallMock.naturalWidth(), 120)
    XCTAssertEqual(smallMock.measure(320), 44)

    // Wide default 480-pt Mock drawn into a narrower 300-pt viewport must still draw right-column labels.
    let wideSource = """
      <Mock>
        <Mock:Row>
          <Mock:Box tone="faint" label="Left" />
          <Mock:Box tone="faint" label="Middle" />
          <Mock:Box tone="faint" label="RightColumn" />
        </Mock:Row>
      </Mock>
      """
    let wideHost = mountHost(id: "mock-wide", source: wideSource, width: 300, bridge: bridge)
    let wideMock = try XCTUnwrap(descendants(of: GenuiMockView.self, in: wideHost).first)
    let emptyRight = """
      <Mock>
        <Mock:Row>
          <Mock:Box tone="faint" label="Left" />
          <Mock:Box tone="faint" label="Middle" />
          <Mock:Box tone="faint" />
        </Mock:Row>
      </Mock>
      """
    let emptyHost = mountHost(id: "mock-wide-empty", source: emptyRight, width: 300, bridge: bridge)
    let emptyMock = try XCTUnwrap(descendants(of: GenuiMockView.self, in: emptyHost).first)
    let withLabel = UIGraphicsImageRenderer(size: wideMock.bounds.size).image { context in
      wideMock.layer.render(in: context.cgContext)
    }
    let withoutLabel = UIGraphicsImageRenderer(size: emptyMock.bounds.size).image { context in
      emptyMock.layer.render(in: context.cgContext)
    }
    XCTAssertNotEqual(withLabel.pngData(), withoutLabel.pngData())
  }

  func testSvgRespectsExplicitDimensions() throws {
    let bridge = try bridge()
    let source = #"<svg viewBox="0 0 64 32" width="64" height="32"><rect width="64" height="32" fill="hsl(171 58% 39%)" /></svg>"#
    let host = mountHost(id: "svg-explicit", source: source, width: 320, bridge: bridge)
    let svg = try XCTUnwrap(descendants(of: GenuiSVGView.self, in: host).first)
    XCTAssertEqual(svg.naturalWidth(), 64)
    XCTAssertEqual(svg.measure(320), 32)
  }

  func testSurfaceHostSkipsSizeCallbackWhenHeightIsUnchanged() throws {
    let bridge = try bridge()
    let runtime = GenuiSurfaceRuntime(id: "same-height", source: counter, streaming: false, bridge: bridge)
    let host = GenuiSurfaceHost(runtime: runtime, context: GenuiRenderContext())
    let initialHeight = host.measure(320)
    host.frame = CGRect(x: 0, y: 0, width: 320, height: initialHeight)
    layoutRecursively(host)

    var sizeCallbacks = 0
    host.onContentSizeChange = { sizeCallbacks += 1 }
    let nodes = GenuiRenderedTree.nodes(from: runtime.render())
    let card = try XCTUnwrap(firstElement(nodes, tag: "Card"))
    let addButton = try XCTUnwrap(card.children.first { $0.kindKey == "Button" })
    runtime.invoke(try XCTUnwrap(addButton.props["onClick"]?.asFunction), arguments: [])
    XCTAssertEqual(sizeCallbacks, 0)

    let expandingSource = """
      {@state const [open, setOpen] = useState(false)}
      <Card>
        <Button onClick={() => setOpen(true)}>Expand</Button>
        {open && <Text>Line one\nLine two\nLine three</Text>}
      </Card>
      """
    let expandingRuntime = GenuiSurfaceRuntime(id: "grow-height", source: expandingSource, streaming: false, bridge: bridge)
    let expandingHost = GenuiSurfaceHost(runtime: expandingRuntime, context: GenuiRenderContext())
    let beforeHeight = expandingHost.measure(320)
    expandingHost.frame = CGRect(x: 0, y: 0, width: 320, height: beforeHeight)
    layoutRecursively(expandingHost)

    var growCallbacks = 0
    expandingHost.onContentSizeChange = { growCallbacks += 1 }
    let expNodes = GenuiRenderedTree.nodes(from: expandingRuntime.render())
    let expButton = try XCTUnwrap(firstElement(expNodes, tag: "Button"))
    expandingRuntime.invoke(try XCTUnwrap(expButton.props["onClick"]?.asFunction), arguments: [])
    XCTAssertEqual(growCallbacks, 1)
    XCTAssertGreaterThan(expandingHost.measure(320), beforeHeight)
  }

  func testMarkdownGenuiScopeStaysStableAcrossListSplitStreaming() throws {
    let bridge = try bridge()
    let markdown = """
      - Item one
      - Item two
      - Item three

      ```genui
      <Text>Hello</Text>
      ```
      """
    let parsed = MarkdownParser().parse(markdown)
    let settled = MarkdownGenui.blocks(
      parsed.document,
      streaming: false,
      scope: MarkdownGenui.Scope(owner: "msg-1", firstOrdinal: 0),
      bridge: bridge
    )
    let streamingBlocks = ChatParseCache.streamingBlocks(from: parsed.document)
    XCTAssertGreaterThan(streamingBlocks.count, parsed.document.count)
    var ordinal = 0
    var streamingSurfaces: [MarkdownGenui.Surface] = []
    for block in streamingBlocks {
      let start = ordinal
      ordinal += MarkdownGenui.fenceCount(in: [block])
      let rewritten = MarkdownGenui.blocks(
        [block],
        streaming: true,
        scope: MarkdownGenui.Scope(owner: "msg-1", firstOrdinal: start),
        bridge: bridge
      )
      for node in rewritten {
        if case .paragraph(let content) = node, case .text(let text)? = content.first,
           let surface = MarkdownGenui.decode(text) {
          streamingSurfaces.append(surface)
        }
      }
    }
    var settledSurfaces: [MarkdownGenui.Surface] = []
    for node in settled {
      if case .paragraph(let content) = node, case .text(let text)? = content.first,
         let surface = MarkdownGenui.decode(text) {
        settledSurfaces.append(surface)
      }
    }
    XCTAssertEqual(streamingSurfaces.map(\.id), ["msg-1#genui.0"])
    XCTAssertEqual(settledSurfaces.map(\.id), ["msg-1#genui.0"])
  }

  private func waitForGenuiChatSettled(_ view: LodyChatView, expectHost: Bool) async {
    let settled = expectation(description: "genui chat settled")
    func check() {
      let idle = !view.applying && !view.needsApply && !view.needsTextRefresh && !view.decoding
      let hostReady = !expectHost || !descendants(of: GenuiSurfaceHost.self, in: view).isEmpty
      if idle && hostReady {
        settled.fulfill()
      } else {
        DispatchQueue.main.async(execute: check)
      }
    }
    DispatchQueue.main.async(execute: check)
    await fulfillment(of: [settled], timeout: 5)
  }

  func testChatViewLaysOutGenuiSurfaceWithoutCollapsedWidth() async throws {
    let bridge = try bridge()
    GenuiBridge.setSharedOverrideForTesting(bridge)
    defer { GenuiBridge.setSharedOverrideForTesting(nil) }

    let source = """
      {@state const [mode, setMode] = useState('torus')}
      {@state const [p, setP] = useState(3)}
      {@state const [q, setQ] = useState(5)}
      {@state const [showShadow, setShowShadow] = useState(true)}
      {@state const [showWeb, setShowWeb] = useState(true)}
      {@state const [showAxes, setShowAxes] = useState(true)}
      <Card>
        <Column gap={10}>
          <Row gap={8}>
            <Icon name="sparkles" size={16} />
            <Heading level={3}>3D 谐波几何雕塑工坊</Heading>
            <Spacer />
            <Badge tone="running">{mode === 'torus' ? 'Torus Knot 3D' : 'Maurer Rose 3D'}</Badge>
          </Row>
          <svg viewBox="0 0 420 270" role="img" aria-label="Viewport">
            <rect x="2" y="2" width="416" height="266" rx="10" fill="currentColor" fill-opacity="0.03" stroke="currentColor" stroke-opacity="0.14" stroke-width="1" />
            <circle cx="210" cy="135" r="40" fill="none" stroke="#06b6d4" stroke-width="2" />
          </svg>
          <Row gap={6}>
            <Button size="small" variant="secondary" onClick={() => setMode('torus')}>三叶纽结</Button>
            <Button size="small" variant="secondary" onClick={() => setMode('maurer')}>星云玫瑰</Button>
            <Spacer />
            <Button size="small" variant="ghost" onClick={() => setP((v) => v + 1)}>旋转 +30°</Button>
          </Row>
          <Divider />
          <Row gap={10}>
            <Text muted>几何引擎</Text>
            <Select
              items={[
                { value: 'torus', label: '3D 环面纽结 (Torus Knot)' },
                { value: 'maurer', label: '3D 毛勒玫瑰 (Maurer Rose)' }
              ]}
              value={mode}
              onValueChange={(v) => { if (v) setMode(v); }}
            />
            <Spacer />
            <Text muted>光效配色</Text>
            <Select
              items={[
                { value: '#06b6d4', label: '赛博青 Cyan' },
                { value: '#ec4899', label: '霓虹粉 Rose' }
              ]}
              value="#06b6d4"
              onValueChange={() => {}}
            />
          </Row>
          <Row gap={12}>
            <Slider value={p} min={1} max={9} step={1} onChange={(n) => setP(n)} />
            <Slider value={q} min={1} max={12} step={1} onChange={(n) => setQ(n)} />
          </Row>
          <Divider />
          <Row gap={10}>
            <Row gap={6}>
              <Switch checked={showShadow} onCheckedChange={(v) => setShowShadow(v)} />
              <Text muted={!showShadow}>地面阴影</Text>
            </Row>
            <Row gap={6}>
              <Switch checked={showWeb} onCheckedChange={(v) => setShowWeb(v)} />
              <Text muted={!showWeb}>谐波弦网</Text>
            </Row>
            <Row gap={6}>
              <Switch checked={showAxes} onCheckedChange={(v) => setShowAxes(v)} />
              <Text muted={!showAxes}>空间网格</Text>
            </Row>
            <Spacer />
            <Button variant="primary" size="small" onClick={() => lody.sendPrompt('export')}>导出当前雕塑</Button>
          </Row>
        </Column>
      </Card>
      """
    let markdown = """
      这是一个基于 Lody GenUI 构建的 **3D 谐波几何雕塑工坊**。

      ```genui
      \(source)
      ```

      点击下方按钮测试交互。
      """
    let payload: [[String: Any]] = [[
      "id": "turn-1",
      "role": "assistant",
      "status": "completed",
      "finished": true,
      "items": [[
        "itemId": "item-1",
        "type": "text",
        "text": markdown,
      ]],
    ]]
    let json = String(data: try JSONSerialization.data(withJSONObject: payload), encoding: .utf8)!

    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 1000))
    window.backgroundColor = .systemBackground

    // Case 1: Entries arrive while LodyChatView is still at .zero, then attached to window.
    let chatBefore = LodyChatView(frame: .zero)
    chatBefore.setEntries(json, animate: false, synced: true)
    chatBefore.scheduleUpdate()
    await waitForGenuiChatSettled(chatBefore, expectHost: false)
    chatBefore.frame = window.bounds
    window.addSubview(chatBefore)
    window.makeKeyAndVisible()
    window.layoutIfNeeded()
    await waitForGenuiChatSettled(chatBefore, expectHost: true)

    // Case 2: Entries arrive after LodyChatView is already laid out in the window.
    chatBefore.removeFromSuperview()
    let chatAfter = LodyChatView(frame: window.bounds)
    window.addSubview(chatAfter)
    window.layoutIfNeeded()
    chatAfter.setEntries(json, animate: false, synced: true)
    chatAfter.scheduleUpdate()
    await waitForGenuiChatSettled(chatAfter, expectHost: true)

    for (label, chat) in [("chatBefore", chatBefore), ("chatAfter", chatAfter)] {
      let hosts = descendants(of: GenuiSurfaceHost.self, in: chat)
      XCTAssertEqual(hosts.count, 1, "\(label): expected 1 host")
      let host = try XCTUnwrap(hosts.first)
      XCTAssertGreaterThan(host.frame.width, 300, "\(label): host frame=\(host.frame)")

      let cards = descendants(of: GenuiCardView.self, in: host)
      XCTAssertEqual(cards.count, 1)
      XCTAssertGreaterThan(cards[0].frame.width, 300, "\(label): card frame=\(cards[0].frame)")

      let svgs = descendants(of: GenuiSVGView.self, in: host)
      XCTAssertEqual(svgs.count, 1)
      XCTAssertTrue(svgs[0].clipsToBounds)
      XCTAssertGreaterThan(svgs[0].frame.width, 300, "\(label): svg frame=\(svgs[0].frame)")
      XCTAssertGreaterThan(svgs[0].frame.height, 180, "\(label): svg frame=\(svgs[0].frame)")

      // Both Select triggers wrap cleanly onto separate lines instead of truncating to 88 pt.
      let selects = descendants(of: GenuiSelectView.self, in: host)
      XCTAssertEqual(selects.count, 2)
      XCTAssertGreaterThan(selects[0].frame.width, 150, "\(label): select[0]=\(selects[0].frame)")
      XCTAssertGreaterThan(selects[1].frame.width, 100, "\(label): select[1]=\(selects[1].frame)")

      // Two sliders share one row equally without collapsing.
      let sliders = descendants(of: GenuiSliderView.self, in: host)
      XCTAssertEqual(sliders.count, 2)
      XCTAssertGreaterThan(sliders[0].frame.width, 140)
      XCTAssertEqual(sliders[0].frame.width, sliders[1].frame.width, accuracy: 1)

      // Nested Switch+Text rows stay single-line and never split vertically.
      let switches = descendants(of: GenuiSwitchView.self, in: host)
      XCTAssertEqual(switches.count, 3)
      for sw in switches {
        let pairRow = try XCTUnwrap(sw.superview as? GenuiStackView)
        XCTAssertLessThanOrEqual(pairRow.frame.height, 36, "\(label): switch pair wrapped: \(pairRow.frame)")
      }
    }
  }

  func testFullWebCatalogParityComponentsLocalFunctionsAndUnifiedControls() throws {
    let bridge = try bridge()
    let source = """
      const PLANS = [
        { value: 'starter', label: 'Starter', price: 24 },
        { value: 'pro', label: 'Pro', price: 68 },
      ]
      const [plan, setPlan] = useState('starter')
      const [seats, setSeats] = useState(4)
      const [annual, setAnnual] = useState(false)
      function PlanPill({ item }) {
        return <Badge tone={item.value === plan ? 'success' : 'neutral'}>{item.label}</Badge>
      }
      <Card title="Parity Workbench">
        <Column gap={10}>
          <Flow title="Release Flow">
            <Flow:Node variant="subtle" title="Level 1" subtitle="Basics" />
            <Flow:Arrow label="next" />
            <Flow:Split labels={['No', 'Yes']}>
              <Flow:Node variant="tinted" tone="success" title="Ship" />
              <Flow:Node variant="outlined" tone="warning" title="Fix" />
            </Flow:Split>
          </Flow>
          <Grid cols={2} gap={8}>
            <Stat label="Latency" value="18 ms" tone="success" progress={82} />
            <Progress label="Coverage" value={90} max={100} showValue tone="accent" />
          </Grid>
          <Alert tone="warning" title="Heads up"><Text>Preview active</Text></Alert>
          <Tabs defaultValue="bar">
            <Tabs:Panel value="bar" label="Bar">
              <BarChart title="Throughput" items={[{ label: 'Build', value: 78 }]} unit="%" />
            </Tabs:Panel>
            <Tabs:Panel value="time" label="Schedule">
              <Timeline columns={['D1', 'D2']} rows={[{ label: 'Core', start: 'D1', end: 'D2', tone: 'teal' }]} />
            </Tabs:Panel>
          </Tabs>
          <Row gap={8}>
            <SegmentedControl value={plan} onChange={setPlan} options={PLANS} />
            {PLANS.map((p) => <PlanPill key={p.value} item={p} />)}
          </Row>
          <NumberField label="Seats" value={seats} min={1} max={20} onChange={setSeats} />
          <Select label="Plan" value={plan} options={PLANS} onChange={setPlan} />
          <Switch checked={annual} onChange={setAnnual}>Annual billing</Switch>
          <Checkbox checked={annual} onChange={setAnnual} label="Confirm" />
          <RadioGroup label="Tier" value={plan} onChange={setPlan} options={PLANS} />
          <Slider label="Seats" value={seats} min={1} max={20} unit=" seats" onChange={setSeats} />
          <Input label="Note" value={plan} onChange={setPlan} />
          <Textarea label="Details" value="hello" rows={3} onChange={() => {}} />
          <Chart
            type="bar"
            title="Cost"
            xKey="name"
            series={[{ dataKey: 'cost', label: 'Cost', valuePrefix: '$' }]}
            data={PLANS.map((p) => ({ name: p.label, cost: p.price * seats }))}
          />
          <Table compact caption="Pricing">
            <Table:Row header>
              <Table:Cell>Tier</Table:Cell>
              <Table:Cell align="end">Total</Table:Cell>
            </Table:Row>
            {PLANS.map((p) => (
              <Table:Row key={p.value} selected={p.value === plan} onClick={() => setPlan(p.value)}>
                <Table:Cell><Text weight="medium">{p.label}</Text></Table:Cell>
                <Table:Cell align="end"><Text tabular>{'$' + (p.price * seats)}</Text></Table:Cell>
              </Table:Row>
            ))}
          </Table>
          <Accordion defaultValue="faq">
            <Accordion:Item value="faq" title="FAQ">
              <List marker="number">
                <List:Item><Text>Item <Span weight="semibold" tone="accent">one</Span></Text></List:Item>
              </List>
            </Accordion:Item>
          </Accordion>
          <CodeBlock language="swift" title="Snippet" code="let x = 1" />
          <Diff title="Draft" before="old value" after="new value" />
          <Link href="https://lody.ai">Docs</Link>
          <svg viewBox="0 0 100 40" width="100" height="40">
            <defs>
              <linearGradient id="g1" x1="0%" y1="0%" x2="100%" y2="0%">
                <stop offset="0%" stop-color="#3b82f6" />
                <stop offset="100%" stop-color="#10b981" />
              </linearGradient>
            </defs>
            <rect x="0" y="0" width="100" height="40" fill="url(#g1)" />
          </svg>
        </Column>
      </Card>
      """

    var copied: [String] = []
    let runtime = GenuiSurfaceRuntime(
      id: "parity#0.0",
      source: source,
      streaming: false,
      capabilities: GenuiCapabilities(copy: { copied.append($0) }),
      bridge: bridge
    )
    let values = runtime.render()
    XCTAssertFalse(runtime.isFatal)
    XCTAssertTrue(runtime.diagnostics.isEmpty, "Unexpected runtime diagnostics: \(runtime.diagnostics)")

    var catalogDiagnostics: [GenuiDiagnostic] = []
    let nodes = GenuiRenderedTree.nodes(from: values, diagnostics: &catalogDiagnostics)
    XCTAssertTrue(catalogDiagnostics.isEmpty, "Unexpected catalog diagnostics: \(catalogDiagnostics)")

    let context = GenuiRenderContext()
    let host = GenuiSurfaceHost(runtime: runtime, context: context)
    let height = host.measure(360)
    XCTAssertGreaterThan(height, 400)
    host.frame = CGRect(x: 0, y: 0, width: 360, height: height)
    host.layoutSubtreeIfNeeded()

    // Zero GenuiUnknownView placeholders anywhere in the rendered view hierarchy.
    let unknowns = descendants(of: GenuiUnknownView.self, in: host)
    XCTAssertTrue(unknowns.isEmpty, "Found unexpected unknown placeholder views: \(unknowns)")
    XCTAssertEqual(descendants(of: GenuiFlowView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiFlowNodeView.self, in: host).count, 3)
    XCTAssertEqual(descendants(of: GenuiFlowArrowView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiFlowSplitView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiChartView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiTableView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiAccordionView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiSegmentedControlView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiNumberFieldView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiRadioGroupView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiCodeBlockView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiDiffView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiLinkView.self, in: host).count, 1)
    XCTAssertEqual(descendants(of: GenuiListView.self, in: host).count, 1)
    XCTAssertFalse(nodes.isEmpty)
  }

  func testGenuiSessionTargetResolvesBareAndCanonicalLinksWithoutRelaxingActions() {
    // Bare session ID scopes to current workspace.
    XCTAssertEqual(
      GenuiSessionTarget.resolve("sess_42", currentWorkspaceId: "ws-1"),
      GenuiSessionTarget(workspace: "ws-1", session: "sess_42", fallbackURL: nil)
    )
    // Bot-style bare IDs with colons remain scoped to current workspace.
    XCTAssertEqual(
      GenuiSessionTarget.resolve("bot:specialist:u1:abc", currentWorkspaceId: "ws-1"),
      GenuiSessionTarget(workspace: "ws-1", session: "bot:specialist:u1:abc", fallbackURL: nil)
    )
    // Full canonical link preserves explicit workspaceId (never overwritten by current workspace).
    XCTAssertEqual(
      GenuiSessionTarget.resolve("lody://session/sess_99?workspace=ws-2", currentWorkspaceId: "ws-1"),
      GenuiSessionTarget(workspace: "ws-2", session: "sess_99", fallbackURL: nil)
    )
    // Canonical link with tab selects exact child tab and preserves workspaceId.
    XCTAssertEqual(
      GenuiSessionTarget.resolve("lody://session/root_1?workspace=ws-2&tab=child_2", currentWorkspaceId: "ws-1"),
      GenuiSessionTarget(workspace: "ws-2", session: "child_2", fallbackURL: nil)
    )
    // Workspaceless canonical link and legacy session:// link scope to current workspace.
    XCTAssertEqual(
      GenuiSessionTarget.resolve("lody://session/sess_88", currentWorkspaceId: "ws-1"),
      GenuiSessionTarget(workspace: "ws-1", session: "sess_88", fallbackURL: nil)
    )
    XCTAssertEqual(
      GenuiSessionTarget.resolve("session://legacy_7", currentWorkspaceId: "ws-1"),
      GenuiSessionTarget(workspace: "ws-1", session: "legacy_7", fallbackURL: nil)
    )
    // Web HTTPS session URL preserves workspace slug, tab target, and fallback URL.
    XCTAssertEqual(
      GenuiSessionTarget.resolve("https://lody.ai/team-one/sessions/root_1?tab=session:child_2", currentWorkspaceId: "ws-1"),
      GenuiSessionTarget(
        workspace: "team-one",
        session: "child_2",
        fallbackURL: URL(string: "https://lody.ai/team-one/sessions/root_1?tab=session:child_2")
      )
    )

    // Non-session AppLinks and malformed inputs are rejected.
    for rejected in [
      "",
      "   ",
      ".",
      "..",
      "bad session/with spaces",
      "javascript:alert(1)",
      "lody://debug",
      "lody://pair/1234-5678",
      "lody://invite/open?token=abc",
      "lody://today/user1/2026-12-19?workspace=ws-1",
      "lody://session/s1?workspace=ws-1&unknown=1",
      "https://evil.example/ws/sessions/s1",
    ] {
      XCTAssertNil(GenuiSessionTarget.resolve(rejected, currentWorkspaceId: "ws-1"), "Expected rejection for \(rejected)")
    }
  }

  func testOpenSessionCapabilityRoutesValidTargetsAndToastsWhenUnsupported() throws {
    let bridge = try bridge()
    let source = """
      <Column>
        <Button onClick={() => lody.openSession("sess_42")}>Bare</Button>
        <Button onClick={() => lody.openSession("lody://session/sess_99?workspace=ws-2")}>Full</Button>
        <Button onClick={() => lody.sendPrompt("still works")}>Send</Button>
      </Column>
      """

    var opened: [String] = []
    var sent: [String] = []
    let runtime = GenuiSurfaceRuntime(
      id: "open-session#0.0",
      source: source,
      streaming: false,
      capabilities: GenuiCapabilities(
        sendPrompt: { sent.append($0) },
        openSession: { opened.append($0) }
      ),
      bridge: bridge
    )
    let nodes = GenuiRenderedTree.nodes(from: runtime.render())
    XCTAssertFalse(runtime.isFatal)
    XCTAssertTrue(runtime.diagnostics.isEmpty)
    let buttons = try XCTUnwrap(firstElement(nodes, tag: "Column")).children.filter { $0.kindKey == "Button" }
    XCTAssertEqual(buttons.count, 3)

    runtime.invoke(try XCTUnwrap(buttons[0].props["onClick"]?.asFunction), arguments: [])
    runtime.invoke(try XCTUnwrap(buttons[1].props["onClick"]?.asFunction), arguments: [])
    runtime.invoke(try XCTUnwrap(buttons[2].props["onClick"]?.asFunction), arguments: [])
    XCTAssertEqual(opened, ["sess_42", "lody://session/sess_99?workspace=ws-2"])
    XCTAssertEqual(sent, ["still works"])

    // When openSession is unsupported, surface clear error feedback instead of failing silently.
    var toasts: [(String, LodyToastKind)] = []
    let unsupportedRuntime = GenuiSurfaceRuntime(
      id: "open-session-unsupported#0.0",
      source: #"<Button onClick={() => lody.openSession("sess_42")}>Open</Button>"#,
      streaming: false,
      capabilities: GenuiCapabilities(showToast: { toasts.append(($0, $1)) }),
      bridge: bridge
    )
    let unsupportedNodes = GenuiRenderedTree.nodes(from: unsupportedRuntime.render())
    let unsupportedBtn = try XCTUnwrap(firstElement(unsupportedNodes, tag: "Button"))
    unsupportedRuntime.invoke(try XCTUnwrap(unsupportedBtn.props["onClick"]?.asFunction), arguments: [])
    XCTAssertEqual(toasts.count, 1)
    XCTAssertEqual(toasts.first?.1, .error)
    XCTAssertFalse(toasts.first?.0.isEmpty ?? true)
  }
}
