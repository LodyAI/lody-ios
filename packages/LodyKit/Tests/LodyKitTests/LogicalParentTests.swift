import LodyCore
import XCTest
@testable import LodyKit

final class LogicalParentTests: XCTestCase {
  @MainActor
  func testStatusPreviewDetachAndReparentAcrossGroupingsAndRelations() throws {
    StatusViewPreview.reset(children: true)
    defer { StatusViewPreview.reset() }

    for parent in [nil, "refused"] {
      XCTAssertEqual(StatusViewPreview.setParent("waiting", to: parent), 1)
      var catalog = SessionCatalog()
      StatusViewPreview.project(into: &catalog)
      let child = try XCTUnwrap(catalog.session("waiting"))
      XCTAssertEqual(child.openedBySessionId, "parent")
      XCTAssertEqual(child.detached, parent == nil)
      XCTAssertEqual(child.parentConversationId, parent)
      let view = try XCTUnwrap(catalog.statusView)
      XCTAssertEqual(view.parents?["waiting"], parent)
      for grouping in [HomeGrouping.status, .time, .project] {
        let rows = InboxSections.home(catalog, grouping: grouping, layout: view.team).flatMap(\.rows)
        XCTAssertEqual(rows.filter { $0.id == "waiting" }.map(\.parentId), [parent ?? ""], "\(grouping)")
      }
      let tree = SessionRelations.tree(sessions: catalog.sessions, current: "waiting")
      XCTAssertEqual(tree.rows.map(\.session.id), [parent, "waiting"].compactMap { $0 })
    }
  }

  func testLegacyOpenedDescendantsTraverseFamiliesBreadthFirst() throws {
    let saved = #"""
      {"catalog":{"projects":[],"machineIds":[],"sessions":[
        {"id":"root","openedBySessionId":"leaf"},
        {"id":"leaf","parentConversationId":"tab"},
        {"id":"tab","parentSessionId":"child"},
        {"id":"child","openedBySessionId":"root"},
        {"id":"sibling","openedByRootSessionId":"root"},
        {"id":"alone","openedBySessionId":"child","parentConversationId":null},
        {"id":"gone","openedBySessionId":"child","archived":true}
      ]}}
      """#
    let catalog = try XCTUnwrap(SessionCatalog.decode(saved: Data(saved.utf8)))
    XCTAssertEqual(catalog.activeOpenedDescendants(of: "root"), ["child", "sibling", "leaf"])
  }

  private func catalog() throws -> SessionCatalog {
    let saved = #"""
      {"catalog":{"projects":[],"machineIds":[],"sessions":[
        {"id":"old"},
        {"id":"new"},
        {"id":"tab","parentSessionId":"new"},
        {"id":"legacy","openedBySessionId":"old"},
        {"id":"rootOnly","openedByRootSessionId":"old"},
        {"id":"alone","openedBySessionId":"old","openedByRootSessionId":"old","parentConversationId":null},
        {"id":"moved","openedBySessionId":"old","openedByRootSessionId":"old","parentConversationId":"tab"},
        {"id":"missing","openedBySessionId":"old","parentConversationId":"gone"}
      ]}}
      """#
    return try XCTUnwrap(SessionCatalog.decode(saved: Data(saved.utf8)))
  }

  func testTabWithOpenerOnlyRollsUpUnreadWhenConversationIsDetached() throws {
    let catalog = try catalog()
    for id in ["legacy", "alone", "moved"] {
      let owner = try XCTUnwrap(catalog.session(id))
      let tab = SessionItem(id: "internal", openedBySessionId: "old", parentSessionId: id, lastMessageAt: 30)
      XCTAssertTrue(SessionRows.isUnread(tab))
      let attention = try XCTUnwrap(SessionRows.conversationAttention([owner, tab])[id])
      XCTAssertEqual(attention.emphasis, id == "alone", id)
    }
  }

  func testDetachInCatalogDeltaSurvivesCacheRestore() throws {
    var delta = CatalogDelta()
    let baseline: [(RuntimeContract.CatalogDeltaEventTable, [String])] = [
      (.metadata, [#"{"machineIds":[]}"#]), (.projects, []),
      (.sessions, [#"{"id":"old"}"#, #"{"id":"child","openedBySessionId":"old"}"#]),
    ]
    for (index, entry) in baseline.enumerated() {
      _ = delta.receive(.frame(.init(
        revision: 1, baseRevision: 0, index: index, total: baseline.count, table: entry.0,
        runs: entry.1.isEmpty ? [] : [.insert(.init(rows: entry.1))]
      )), at: 1)
    }
    guard case .committed(let first?) = delta.receive(.synced(1), at: 1) else { return XCTFail("Missing baseline") }
    XCTAssertEqual(first.catalog.session("child")?.logicalParentId, "old")

    let row = #"{"id":"child","openedBySessionId":"old","parentConversationId":null}"#
    _ = delta.receive(.frame(.init(
      revision: 2, baseRevision: 1, index: 0, total: 1, table: .sessions,
      runs: [.copy(.init(source: 0, count: 1)), .insert(.init(rows: [row]))]
    )), at: 2)
    guard case .committed(let next?) = delta.receive(.synced(2), at: 2) else { return XCTFail("Missing delta") }
    XCTAssertTrue(next.listChanged)
    let restored = try XCTUnwrap(SessionCatalog.decode(saved: Data(next.saved().utf8)))
    for catalog in [next.catalog, restored] {
      let child = try XCTUnwrap(catalog.session("child"))
      XCTAssertNil(child.logicalParentId)
      XCTAssertEqual(child.openedBySessionId, "old")
    }
  }

  private func check(_ rows: [LodyListRow], legacy: String = "old", file: StaticString = #filePath, line: UInt = #line) {
    let parents = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.parentId) })
    XCTAssertEqual(parents, [
      "old": "", "new": "", "legacy": legacy, "rootOnly": "old", "alone": "", "moved": "new", "missing": "",
    ], file: file, line: line)
  }

  func testSavedParentsInHomeActivitySearchAndProject() throws {
    var catalog = try catalog()
    let hits = InboxSearchHits(sessions: catalog.sessions.map { ($0.id, nil) })
    for legacy in ["old", "new"] {
      if legacy == "new" {
        var layouts = StatusViewLayouts(mine: .init(), team: .init())
        layouts.parents = ["legacy": "new", "rootOnly": "old", "moved": "new"]
        catalog.statusView = layouts
      }
      check(InboxSections.home(catalog, grouping: .time).flatMap(\.rows), legacy: legacy)
      check(InboxSections.home(catalog, grouping: .project).flatMap(\.rows), legacy: legacy)
      check(InboxSections.inbox(catalog).flatMap(\.rows), legacy: legacy)
      check(InboxSections.search(catalog, hits: hits).flatMap(\.rows), legacy: legacy)
      XCTAssertEqual(ArchiveHold(sessionId: "old", archived: true, catalog: catalog).ids,
                     legacy == "old" ? ["old", "legacy", "rootOnly"] : ["old", "rootOnly"])
    }
    // An omitted entry in a current layout outranks the immutable opener, but not in Archived.
    catalog.statusView?.parents?["legacy"] = nil
    check(InboxSections.inbox(catalog).flatMap(\.rows), legacy: "")
    check(InboxSections.search(catalog, hits: hits).flatMap(\.rows), legacy: "")
    for index in catalog.sessions.indices { catalog.sessions[index].archived = true }
    check(InboxSections.archived(catalog).flatMap(\.rows))
    check(InboxSections.search(catalog, hits: hits).flatMap(\.rows))
    check(SessionRows.treeRows(catalog.sessions, all: catalog.sessions) { SessionRows.row($0) })
    XCTAssertEqual(ArchiveHold(sessionId: "new", archived: false, catalog: catalog).ids, ["new", "tab", "moved"])
  }

  func testRelationsAndArchiveRespectDetachAndTabOwnership() throws {
    let catalog = try catalog()
    let sessions = catalog.sessions
    for id in ["alone", "rootOnly", "missing"] {
      XCTAssertFalse(SessionRelations.hasRelations(sessions: sessions, current: id))
      XCTAssertEqual(SessionRelations.tree(sessions: sessions, current: id).rows.map(\.session.id), [id])
    }
    XCTAssertTrue(SessionRelations.hasRelations(sessions: sessions, current: "tab"))
    XCTAssertEqual(SessionRelations.tree(sessions: sessions, current: "moved").rows.map(\.session.id), ["new", "moved"])
    XCTAssertEqual(SessionRelations.tree(sessions: sessions, current: "old").rows.map(\.session.id), ["old", "legacy"])
    XCTAssertEqual(ArchiveHold(sessionId: "new", archived: true, catalog: catalog).ids, ["new", "tab", "moved"])
    XCTAssertEqual(Set(catalog.activeOpenedDescendants(of: "old")), ["legacy", "rootOnly"])
  }
}
