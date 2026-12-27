import Foundation
import LodyCore
import XCTest
@testable import LodyKit

final class RepoSqliteStoreTests: XCTestCase {
  private func makeTempStore() -> (RepoSqliteStore, URL) {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let file = dir.appendingPathComponent("repo.sqlite")
    return (RepoSqliteStore(url: file), dir)
  }

  func testDocSnapshotUpdatesCompactionAndDelete() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }

    let empty = try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-1")))
    XCTAssertNil(empty.snapshot)
    XCTAssertEqual(empty.updates, [])

    let snapData = Data([1, 2, 3, 4])
    let upd1 = Data([10, 20])
    let upd2 = Data([30, 40])
    let saveResult = try store.execute(.saveMany(.init(
      workspaceId: "w1",
      accountId: "a1",
      payloads: [
        .docSnapshot(.init(docId: "session-1", data: snapData.base64EncodedString())),
        .docUpdate(.init(docId: "session-1", data: upd1.base64EncodedString())),
        .docUpdate(.init(docId: "session-1", data: upd2.base64EncodedString())),
      ]
    )))
    XCTAssertNotNil(saveResult.digests?["doc:session-1"])

    let loaded = try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-1")))
    XCTAssertEqual(loaded.snapshot, snapData.base64EncodedString())
    XCTAssertEqual(loaded.updates?.count, 2)
    let maxId = try XCTUnwrap(loaded.updates?.last?.id)

    let merged = Data([1, 2, 3, 4, 10, 20, 30, 40])
    let compacted = try store.execute(.saveDocSnapshot(.init(
      workspaceId: "w1",
      accountId: "a1",
      docId: "session-1",
      snapshot: merged.base64EncodedString(),
      deleteUpdatesUpTo: maxId
    )))
    XCTAssertNotNil(compacted.snapshotDigest)

    let afterCompact = try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-1")))
    XCTAssertEqual(afterCompact.snapshot, merged.base64EncodedString())
    XCTAssertEqual(afterCompact.updates, [])

    // Scope isolation: another workspace cannot read w1's doc.
    let otherScope = try store.execute(.loadDoc(.init(workspaceId: "w2", accountId: "a1", docId: "session-1")))
    XCTAssertNil(otherScope.snapshot)

    // Delete doc also clears docCursorIndex.
    _ = try store.execute(.docCursorIndexAdd(.init(workspaceId: "w1", accountId: "a1", docId: "session-1", streamUrl: "https://example.test/s1")))
    let urlsBefore = try store.execute(.docCursorIndexLoad(.init(workspaceId: "w1", accountId: "a1", docId: "session-1")))
    XCTAssertEqual(urlsBefore.urls, ["https://example.test/s1"])

    _ = try store.execute(.deleteDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-1")))
    let afterDelete = try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-1")))
    XCTAssertNil(afterDelete.snapshot)
    let urlsAfter = try store.execute(.docCursorIndexLoad(.init(workspaceId: "w1", accountId: "a1", docId: "session-1")))
    XCTAssertEqual(urlsAfter.urls, [])
  }

  func testFlockReplicaCheckpointsCompactionAndStaleRejection() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }

    // Atomic capture creates a checkpoint generation.
    let cap1 = try store.execute(.captureReplica(.init(
      workspaceId: "w1",
      accountId: "a1",
      flockDocId: "w1:wf:workspace",
      createCheckpoint: true
    )))
    let gen1 = try XCTUnwrap(cap1.checkpoint?.generation)
    XCTAssertEqual(cap1.checkpoint?.cursorsJson, "[]")

    let cursorJson = #"{"streamUrl":"https://example.test/ds/lody/ws","nextOffset":"00000000000000000010","serverLowerBoundVersion":{},"updatedAtMs":100}"#
    _ = try store.execute(.writeCheckpoint(.init(
      workspaceId: "w1",
      accountId: "a1",
      flockDocId: "w1:wf:workspace",
      generation: gen1,
      streamUrl: "https://example.test/ds/lody/ws",
      cursorJson: cursorJson
    )))

    let baseBytes = Data("FLK2base".utf8)
    let updBytes = Data("{\"delta\":1}".utf8)
    _ = try store.execute(.saveMany(.init(
      workspaceId: "w1",
      accountId: "a1",
      payloads: [
        .flockDocSnapshot(.init(flockDocId: "w1:wf:workspace", data: baseBytes.base64EncodedString())),
        .flockDocUpdate(.init(flockDocId: "w1:wf:workspace", data: updBytes.base64EncodedString())),
      ]
    )))

    let cap2 = try store.execute(.captureReplica(.init(
      workspaceId: "w1",
      accountId: "a1",
      flockDocId: "w1:wf:workspace",
      createCheckpoint: true
    )))
    XCTAssertEqual(cap2.checkpoint?.generation, gen1)
    XCTAssertTrue(cap2.checkpoint?.cursorsJson.contains("00000000000000000010") == true)
    let maxUpdateId = try XCTUnwrap(cap2.updates?.last?.id)

    // Compaction uses UPSERT so it preserves the checkpoint generation.
    let compactedBytes = Data("FLK2compacted".utf8)
    let compactResult = try store.execute(.compactFlock(.init(
      workspaceId: "w1",
      accountId: "a1",
      flockDocId: "w1:wf:workspace",
      hadSnapshot: true,
      expectedDigest: cap2.snapshotDigest,
      maxUpdateId: maxUpdateId,
      snapshot: compactedBytes.base64EncodedString()
    )))
    XCTAssertEqual(compactResult.applied, true)

    let cap3 = try store.execute(.captureReplica(.init(
      workspaceId: "w1",
      accountId: "a1",
      flockDocId: "w1:wf:workspace",
      createCheckpoint: true
    )))
    XCTAssertEqual(cap3.checkpoint?.generation, gen1)
    XCTAssertEqual(cap3.snapshot, compactedBytes.base64EncodedString())
    XCTAssertEqual(cap3.updates, [])

    // Deleting the Flock doc invalidates the checkpoint; stale generation writes fail with stale_checkpoint.
    _ = try store.execute(.deleteFlockDoc(.init(workspaceId: "w1", accountId: "a1", flockDocId: "w1:wf:workspace")))
    XCTAssertThrowsError(try store.execute(.writeCheckpoint(.init(
      workspaceId: "w1",
      accountId: "a1",
      flockDocId: "w1:wf:workspace",
      generation: gen1,
      streamUrl: "https://example.test/ds/lody/ws",
      cursorJson: cursorJson
    )))) { error in
      let sqliteError = error as? RepoSqliteError
      XCTAssertEqual(sqliteError?.code, "stale_checkpoint")
    }
  }

  func testCursorsRecoveryClearAllAndCorruptAutoRecovery() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }

    let cursor = #"{"streamUrl":"https://example.test/s1","nextOffset":"00000000000000000042","serverLowerBoundVersion":{},"updatedAtMs":42}"#
    _ = try store.execute(.saveCursor(.init(workspaceId: "w1", accountId: "a1", streamUrl: "https://example.test/s1", cursorJson: cursor)))
    let loadedCursor = try store.execute(.loadCursor(.init(workspaceId: "w1", accountId: "a1", streamUrl: "https://example.test/s1")))
    XCTAssertEqual(loadedCursor.cursorJson, cursor)

    let recovery = #"{"streamUrl":"https://example.test/s1","observedTailOffset":"00000000000000000100","observedSnapshotOffset":null,"attempts":1,"updatedAtMs":42}"#
    _ = try store.execute(.saveRecovery(.init(workspaceId: "w1", accountId: "a1", streamUrl: "https://example.test/s1", recordJson: recovery)))
    let loadedRecovery = try store.execute(.loadRecovery(.init(workspaceId: "w1", accountId: "a1", streamUrl: "https://example.test/s1")))
    XCTAssertEqual(loadedRecovery.recordJson, recovery)

    // clearAll removes persisted state and database files.
    store.clearAll()
    let afterClear = try store.execute(.loadCursor(.init(workspaceId: "w1", accountId: "a1", streamUrl: "https://example.test/s1")))
    XCTAssertNil(afterClear.cursorJson)

    // Corrupt file on disk self-heals on next open.
    store.close()
    let dbFile = dir.appendingPathComponent("repo.sqlite")
    try Data("not a sqlite file at all".utf8).write(to: dbFile)
    let healed = try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-1")))
    XCTAssertNil(healed.snapshot)
  }

  func testSaveManyRollsBackOnInvalidBase64() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }

    XCTAssertThrowsError(try store.execute(.saveMany(.init(
      workspaceId: "w1",
      accountId: "a1",
      payloads: [
        .metaUpdate(.init(data: Data([1, 2, 3]).base64EncodedString())),
        .metaUpdate(.init(data: "!!!not-valid-base64!!!")),
      ]
    )))) { error in
      XCTAssertEqual((error as? RepoSqliteError)?.code, "invalid_base64")
    }

    let cap = try store.execute(.captureReplica(.init(workspaceId: "w1", accountId: "a1", createCheckpoint: false)))
    XCTAssertEqual(cap.updates, [])
  }

  func testSaveManyReturnsUpdateIdsAndFlockDigestsAndPreservesConcurrentUpdates() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }

    let flockSnap = Data("FLK2initial".utf8)
    let flockUpd1 = Data("{\"u\":1}".utf8)
    let metaUpd1 = Data("{\"m\":1}".utf8)
    let save1 = try store.execute(.saveMany(.init(
      workspaceId: "w1",
      accountId: "a1",
      payloads: [
        .flockDocSnapshot(.init(flockDocId: "w1:wf:workspace", data: flockSnap.base64EncodedString())),
        .flockDocUpdate(.init(flockDocId: "w1:wf:workspace", data: flockUpd1.base64EncodedString())),
        .metaUpdate(.init(data: metaUpd1.base64EncodedString())),
      ]
    )))
    let flockDigest = try XCTUnwrap(save1.digests?["flock:w1:wf:workspace"])
    let flockMaxId1 = try XCTUnwrap(save1.digests?["flockMaxUpdateId:w1:wf:workspace"].flatMap(Int.init))
    let metaMaxId1 = try XCTUnwrap(save1.digests?["metaMaxUpdateId"].flatMap(Int.init))

    // Simulate a concurrent update arriving after export captured maxId1.
    let flockUpd2 = Data("{\"u\":2}".utf8)
    let metaUpd2 = Data("{\"m\":2}".utf8)
    _ = try store.execute(.saveMany(.init(
      workspaceId: "w1",
      accountId: "a1",
      payloads: [
        .flockDocUpdate(.init(flockDocId: "w1:wf:workspace", data: flockUpd2.base64EncodedString())),
        .metaUpdate(.init(data: metaUpd2.base64EncodedString())),
      ]
    )))

    let compactFlock = try store.execute(.compactFlock(.init(
      workspaceId: "w1",
      accountId: "a1",
      flockDocId: "w1:wf:workspace",
      hadSnapshot: true,
      expectedDigest: flockDigest,
      maxUpdateId: flockMaxId1,
      snapshot: Data("FLK2compacted".utf8).base64EncodedString()
    )))
    XCTAssertEqual(compactFlock.applied, true)

    let compactMeta = try store.execute(.compactFlock(.init(
      workspaceId: "w1",
      accountId: "a1",
      hadSnapshot: false,
      maxUpdateId: metaMaxId1,
      snapshot: Data("FLK2meta".utf8).base64EncodedString()
    )))
    XCTAssertEqual(compactMeta.applied, true)

    let capFlock = try store.execute(.captureReplica(.init(workspaceId: "w1", accountId: "a1", flockDocId: "w1:wf:workspace", createCheckpoint: false)))
    XCTAssertEqual(capFlock.updates?.count, 1)
    XCTAssertEqual(capFlock.updates?.first?.data, flockUpd2.base64EncodedString())

    let capMeta = try store.execute(.captureReplica(.init(workspaceId: "w1", accountId: "a1", createCheckpoint: false)))
    XCTAssertEqual(capMeta.updates?.count, 1)
    XCTAssertEqual(capMeta.updates?.first?.data, metaUpd2.base64EncodedString())
  }

  func testUnchangedSnapshotAndCursorSkipRedundantWrites() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }

    let snapData = Data(repeating: 0xAB, count: 4096)
    let snapBase64 = snapData.base64EncodedString()
    let first = try store.execute(.saveDocSnapshot(.init(
      workspaceId: "w1",
      accountId: "a1",
      docId: "session-dedup",
      snapshot: snapBase64
    )))
    XCTAssertNotNil(first.snapshotDigest)
    XCTAssertEqual(store.snapshotBlobWriteCount, 1)

    // Saving identical snapshot bytes again skips the BLOB rewrite.
    let second = try store.execute(.saveDocSnapshot(.init(
      workspaceId: "w1",
      accountId: "a1",
      docId: "session-dedup",
      snapshot: snapBase64
    )))
    XCTAssertEqual(second.snapshotDigest, first.snapshotDigest)
    XCTAssertEqual(store.snapshotBlobWriteCount, 1)

    // Identical docSnapshot inside saveMany also skips the BLOB rewrite.
    _ = try store.execute(.saveMany(.init(
      workspaceId: "w1",
      accountId: "a1",
      payloads: [
        .docSnapshot(.init(docId: "session-dedup", data: snapBase64)),
        .docUpdate(.init(docId: "session-dedup", data: Data([9, 8, 7]).base64EncodedString())),
      ]
    )))
    XCTAssertEqual(store.snapshotBlobWriteCount, 1)

    let loadedBeforeDelete = try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-dedup")))
    let updateId = try XCTUnwrap(loadedBeforeDelete.updates?.last?.id)

    // Same snapshot with deleteUpdatesUpTo still trims doc_updates without rewriting the snapshot BLOB.
    _ = try store.execute(.saveDocSnapshot(.init(
      workspaceId: "w1",
      accountId: "a1",
      docId: "session-dedup",
      snapshot: snapBase64,
      deleteUpdatesUpTo: updateId
    )))
    XCTAssertEqual(store.snapshotBlobWriteCount, 1)
    let loadedAfterDelete = try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-dedup")))
    XCTAssertEqual(loadedAfterDelete.updates, [])
    XCTAssertEqual(loadedAfterDelete.snapshot, snapBase64)

    // Cursor dedup: identical JSON skips write, changed JSON writes.
    let cursor1 = #"{"streamUrl":"https://example.test/s1","nextOffset":"00000000000000000001","serverLowerBoundVersion":{},"updatedAtMs":1}"#
    let cursor2 = #"{"streamUrl":"https://example.test/s1","nextOffset":"00000000000000000002","serverLowerBoundVersion":{},"updatedAtMs":2}"#
    _ = try store.execute(.saveCursor(.init(workspaceId: "w1", accountId: "a1", streamUrl: "https://example.test/s1", cursorJson: cursor1)))
    XCTAssertEqual(store.cursorWriteCount, 1)
    _ = try store.execute(.saveCursor(.init(workspaceId: "w1", accountId: "a1", streamUrl: "https://example.test/s1", cursorJson: cursor1)))
    XCTAssertEqual(store.cursorWriteCount, 1)
    _ = try store.execute(.saveCursor(.init(workspaceId: "w1", accountId: "a1", streamUrl: "https://example.test/s1", cursorJson: cursor2)))
    XCTAssertEqual(store.cursorWriteCount, 2)
  }

  func testRemovingAWorkspaceKeepsTheOthers() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }
    let data = Data([1, 2, 3]).base64EncodedString()
    let scopes = [("a1", "w1"), ("a1", "w2"), ("a2", "w1")]
    for (account, workspace) in scopes {
      _ = try store.execute(.saveMany(.init(workspaceId: workspace, accountId: account, payloads: [
        .docSnapshot(.init(docId: "d", data: data)), .docUpdate(.init(docId: "d", data: data)),
      ])))
      _ = try store.execute(.saveCursor(.init(workspaceId: workspace, accountId: account, streamUrl: "https://example.test/s", cursorJson: "{}")))
    }
    try store.removeWorkspace(accountId: "a1", workspaceId: "w1")
    for (index, (account, workspace)) in scopes.enumerated() {
      let doc = try store.execute(.loadDoc(.init(workspaceId: workspace, accountId: account, docId: "d")))
      let cursor = try store.execute(.loadCursor(.init(workspaceId: workspace, accountId: account, streamUrl: "https://example.test/s")))
      XCTAssertEqual(doc.snapshot, index == 0 ? nil : data)
      XCTAssertEqual(doc.updates?.count, index == 0 ? 0 : 1)
      XCTAssertEqual(cursor.cursorJson, index == 0 ? nil : "{}")
    }
  }

  func testLargeSessionReadsOneStablePrefixAcrossPagesAndConcurrentAppends() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }
    let id = "session-large"
    let chunk = 768 * 1024
    let snapshot = Data(repeating: 0x53, count: 17 * 1024 * 1024 + 1)
    let update = Data(repeating: 0x33, count: chunk + 5)
    func read(_ page: RuntimeContract.RepoDocPage? = nil) throws -> RuntimeContract.RepoStorageResult {
      try store.execute(.loadDoc(.init(page: page, workspaceId: "w", accountId: "a", docId: id)))
    }
    func append(_ data: Data) throws {
      _ = try store.execute(.saveMany(.init(workspaceId: "w", accountId: "a", payloads: [
        .docUpdate(.init(docId: id, data: data.base64EncodedString())),
      ])))
    }
    for offset in stride(from: 0, to: snapshot.count, by: chunk) {
      _ = try store.execute(.stageDocChunk(.init(
        workspaceId: "w", accountId: "a", docId: id, transferId: "snapshot", offset: offset,
        totalBytes: snapshot.count, data: snapshot[offset..<min(offset + chunk, snapshot.count)].base64EncodedString()
      )))
    }
    XCTAssertNil(try read().snapshot)
    _ = try store.execute(.saveDocSnapshot(.init(
      transferId: "snapshot", workspaceId: "w", accountId: "a", docId: id, snapshot: ""
    )))
    try append(update)
    var response = try read()
    let stale = try XCTUnwrap(response.nextPage)
    try append(Data([99]))
    var stored = Data()
    var delta = Data()
    while true {
      let part = try XCTUnwrap(Data(base64Encoded: response.snapshot ?? ""))
      let changes = try (response.updates ?? []).map { try XCTUnwrap(Data(base64Encoded: $0.data)) }
      XCTAssertLessThanOrEqual(part.count + changes.reduce(0) { $0 + $1.count }, chunk)
      stored.append(part)
      for bytes in changes { delta.append(bytes) }
      guard let next = response.nextPage else { break }
      response = try read(next)
    }
    XCTAssertEqual(stored, snapshot)
    XCTAssertEqual(delta, update)
    _ = try store.execute(.saveDocSnapshot(.init(
      workspaceId: "w", accountId: "a", docId: id, snapshot: "AQ==", deleteUpdatesUpTo: stale.lastId
    )))
    XCTAssertThrowsError(try read(stale)) {
      XCTAssertEqual(($0 as? RepoSqliteError)?.code, "doc_page_changed")
    }
    XCTAssertEqual(try read().updates?.map(\.data), ["Yw=="])
  }

  func testIncompleteOrForeignTransferCannotReplaceSavedHistoryOrDeleteUpdates() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }
    let id = "session-partial"
    _ = try store.execute(.saveMany(.init(workspaceId: "w", accountId: "a", payloads: [
      .docSnapshot(.init(docId: id, data: "AQ==")), .docUpdate(.init(docId: id, data: "Ag==")),
    ])))
    for (transfer, workspace, count) in [("partial", "w", 2), ("foreign", "other", 1)] {
      _ = try store.execute(.stageDocChunk(.init(workspaceId: workspace, accountId: "a", docId: id,
        transferId: transfer, offset: 0, totalBytes: count, data: "Aw==")))
      XCTAssertThrowsError(try store.execute(.saveDocSnapshot(.init(
        transferId: transfer, workspaceId: "w", accountId: "a", docId: id,
        snapshot: "", deleteUpdatesUpTo: 100
      ))))
    }
    let doc = try store.execute(.loadDoc(.init(workspaceId: "w", accountId: "a", docId: id)))
    XCTAssertEqual(doc.snapshot, "AQ==")
    XCTAssertEqual(doc.updates?.map(\.data), ["Ag=="])
  }

  func testPagedReplayKeepsTheOrderOfStagedAndInlineUpdatesAcrossACompactionBoundary() throws {
    let (store, dir) = makeTempStore()
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }
    let id = "session-replay"
    let prefix = (0..<256).map { Data([UInt8($0)]).base64EncodedString() }
    _ = try store.execute(.saveMany(.init(workspaceId: "w", accountId: "a", payloads:
      prefix.map { .docUpdate(.init(docId: id, data: $0)) }
    )))
    for (offset, data) in [(0, "AQID"), (3, "BA==")] {
      _ = try store.execute(.stageDocChunk(.init(
        workspaceId: "w", accountId: "a", docId: id, transferId: "delta", offset: offset,
        totalBytes: 4, data: data
      )))
    }
    _ = try store.execute(.saveMany(.init(workspaceId: "w", accountId: "a", payloads: [
      .docUpdate(.init(docId: id, data: "", transferId: "delta")),
      .docUpdate(.init(docId: id, data: "BQ==")),
    ])))
    let first = try store.execute(.loadDoc(.init(workspaceId: "w", accountId: "a", docId: id)))
    let page = try XCTUnwrap(first.nextPage)
    let last = try store.execute(.loadDoc(.init(page: page, workspaceId: "w", accountId: "a", docId: id)))
    XCTAssertEqual(first.updates?.map(\.data), prefix)
    XCTAssertEqual(last.updates?.map(\.data), ["AQIDBA==", "BQ=="])
    XCTAssertNil(last.nextPage)
    _ = try store.execute(.saveDocSnapshot(.init(workspaceId: "w", accountId: "a", docId: id,
      snapshot: "Bg==", deleteUpdatesUpTo: first.updates?.last?.id)))
    let replay = try store.execute(.loadDoc(.init(workspaceId: "w", accountId: "a", docId: id)))
    XCTAssertEqual(replay.updates?.map(\.id), last.updates?.map(\.id))
  }

  func testOversizedSessionDocThrowsSessionTooLargeWithoutBlockingOtherDocs() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let file = dir.appendingPathComponent("repo.sqlite")
    let store = RepoSqliteStore(url: file, maxSessionDocBytes: 128)
    defer { store.close(); try? FileManager.default.removeItem(at: dir) }

    let hugeSnap = Data(repeating: 0xAA, count: 100).base64EncodedString()
    let hugeUpd = Data(repeating: 0xBB, count: 40).base64EncodedString()
    let okSnap = Data(repeating: 0x11, count: 64).base64EncodedString()
    let nonSessionSnap = Data(repeating: 0x22, count: 200).base64EncodedString()

    _ = try store.execute(.saveMany(.init(
      workspaceId: "w1",
      accountId: "a1",
      payloads: [
        .docSnapshot(.init(docId: "session-huge", data: hugeSnap)),
        .docUpdate(.init(docId: "session-huge", data: hugeUpd)),
        .docSnapshot(.init(docId: "session-ok", data: okSnap)),
        .docSnapshot(.init(docId: "today-u1-2026-12-24", data: nonSessionSnap)),
      ]
    )))

    XCTAssertThrowsError(
      try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-huge")))
    ) { error in
      let sqliteError = error as? RepoSqliteError
      XCTAssertEqual(sqliteError?.code, "session_too_large")
      XCTAssertEqual(sqliteError?.retryable, false)
    }

    let okLoaded = try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "session-ok")))
    XCTAssertEqual(okLoaded.snapshot, okSnap)

    let nonSessionLoaded = try store.execute(.loadDoc(.init(workspaceId: "w1", accountId: "a1", docId: "today-u1-2026-12-24")))
    XCTAssertEqual(nonSessionLoaded.snapshot, nonSessionSnap)
  }
}
