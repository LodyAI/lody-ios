import Foundation
import LodyCore
import XCTest
@testable import LodyKit

final class FileReadErrorMapperTests: XCTestCase {
  private func makeError(_ description: String) -> NSError {
    NSError(domain: "LodyKit.FileReadErrorMapperTests", code: 1, userInfo: [NSLocalizedDescriptionKey: description])
  }

  func testAllFilePreviewV3ErrorCodesMapToSpecificLocalizedMessages() {
    let expected: [String: String] = [
      "too_large": "native.file.error.tooLarge",
      "file_not_found": "native.file.error.notFound",
      "permission_denied": "native.file.error.permissionDenied",
      "forbidden": "native.file.error.permissionDenied",
      "session_archived": "files.error.archived",
      "path_not_allowed": "native.file.error.pathNotAllowed",
      "decode_error": "native.file.error.decode",
      "machine_offline": "native.file.error.offline",
      "workspace_root_unavailable": "native.file.error.workspaceRootUnavailable",
      "session_not_found": "native.file.error.sessionNotFound",
      "not_a_file": "native.file.error.notAFile",
      "invalid_path": "native.file.error.invalidPath",
      "unsupported_protocol": "native.file.error.unsupportedProtocol",
      "transient_io": "native.file.error.transientIo",
      "paid_plan_required": "native.file.error.paidPlanRequired",
      "file_changed": "native.file.error.fileChanged",
    ]

    let generic = FileReadErrorMapper.message(forCode: "unrecognized_code")
    XCTAssertNotEqual(generic, FileReadErrorMapper.fallbackKey)

    let retryablePreviewCodes: Set<String> = [
      "machine_offline",
      "workspace_root_unavailable",
      "transient_io",
    ]

    for (code, expectedKey) in expected {
      let classified = FileReadErrorMapper.classify(code: code)
      XCTAssertEqual(classified.code, code, "Code should be preserved for \(code)")
      XCTAssertEqual(classified.localizationKey, expectedKey, "Wrong key for \(code)")
      XCTAssertEqual(classified.isRetryable, retryablePreviewCodes.contains(code), "Wrong retryability for \(code)")

      let localized = FileReadErrorMapper.message(for: classified)
      XCTAssertFalse(localized.isEmpty, "Empty message for \(code)")
      XCTAssertNotEqual(localized, expectedKey, "Unresolved localization key \(expectedKey)")
      XCTAssertNotEqual(localized, generic, "Code \(code) fell back to generic read error")
    }

    for (code, expectedKey) in FileReadErrorMapper.transportErrorKeys {
      let classified = FileReadErrorMapper.classify(code: code)
      XCTAssertEqual(classified.code, code, "Transport code should be preserved for \(code)")
      XCTAssertEqual(classified.localizationKey, expectedKey, "Wrong transport key for \(code)")
      XCTAssertTrue(classified.isRetryable, "Transport code \(code) must be retryable")
    }

    // Trimming and case normalization on explicit error codes.
    XCTAssertEqual(
      FileReadErrorMapper.classify(code: "  MACHINE_OFFLINE \n"),
      .init(code: "machine_offline", localizationKey: "native.file.error.offline", isRetryable: true)
    )

    // Unknown and empty codes fall back to the generic read error while keeping safe diagnostic codes.
    XCTAssertEqual(
      FileReadErrorMapper.classify(code: "future_error_code"),
      .init(code: "future_error_code", localizationKey: "native.file.error.read", isRetryable: true)
    )
    XCTAssertEqual(
      FileReadErrorMapper.classify(code: "/Users/secret/path.md"),
      .init(code: "unknown", localizationKey: "native.file.error.read", isRetryable: true)
    )
    XCTAssertEqual(
      FileReadErrorMapper.classify(code: ""),
      .init(code: "unknown", localizationKey: "native.file.error.read", isRetryable: true)
    )
  }

  func testThrownErrorClassificationCoversOfflineTimeoutNotReadyAndEmbeddedPreviewCodes() {
    let offlineCases: [(String, String)] = [
      ("command_failed: machine_offline", "machine_offline"),
      ("command_failed: machine_unavailable", "machine_unavailable"),
      ("Machine is offline right now", "offline"),
      ("Peer disconnected unexpectedly", "disconnected"),
      ("Transport not_connected", "not_connected"),
    ]
    for (description, expectedCode) in offlineCases {
      let classified = FileReadErrorMapper.classify(error: makeError(description))
      XCTAssertEqual(classified.code, expectedCode, description)
      XCTAssertEqual(classified.localizationKey, "native.file.error.offline", description)
    }

    let timeoutCases: [(Error, String)] = [
      (makeError("send_timeout: Request timed out"), "send_timeout"),
      (makeError("command_failed: timeout"), "timeout"),
      (makeError("TimeoutError: signal aborted"), "timeout"),
      (makeError("The operation timed out."), "timeout"),
      (NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut), "timeout"),
    ]
    for (error, expectedCode) in timeoutCases {
      let classified = FileReadErrorMapper.classify(error: error)
      XCTAssertEqual(classified.code, expectedCode, "\(error)")
      XCTAssertEqual(classified.localizationKey, "native.file.error.timeout", "\(error)")
    }

    let notReadyCases: [(String, String)] = [
      ("command_failed: metadata_not_ready", "metadata_not_ready"),
      ("not_ready: The session is not synced yet", "not_ready"),
    ]
    for (description, expectedCode) in notReadyCases {
      let classified = FileReadErrorMapper.classify(error: makeError(description))
      XCTAssertEqual(classified.code, expectedCode, description)
      XCTAssertEqual(classified.localizationKey, "native.file.error.notReady", description)
    }

    let retryablePreviewCodes: Set<String> = [
      "machine_offline",
      "workspace_root_unavailable",
      "transient_io",
    ]
    for (code, expectedKey) in FileReadErrorMapper.previewErrorKeys {
      let classified = FileReadErrorMapper.classify(error: makeError("command_failed: \(code)"))
      XCTAssertEqual(classified.code, code, "Embedded preview code \(code)")
      XCTAssertEqual(classified.localizationKey, expectedKey, "Embedded preview key \(code)")
      XCTAssertEqual(classified.isRetryable, retryablePreviewCodes.contains(code), "Embedded preview retryability \(code)")
    }

    let authError = NSError(domain: NSURLErrorDomain, code: NSURLErrorUserAuthenticationRequired)
    XCTAssertFalse(FileReadErrorMapper.classify(error: authError).isRetryable)

    // Unrelated RPC rejections and unknown errors map to generic read failure without mislabeling.
    let unknownCases = [
      "Code Collab RPC owner session mismatch.",
      "Unexpected runtime failure",
      "custom_not_ready_token",
    ]
    for description in unknownCases {
      let classified = FileReadErrorMapper.classify(error: makeError(description))
      XCTAssertEqual(classified.code, "unknown", description)
      XCTAssertEqual(classified.localizationKey, "native.file.error.read", description)
    }
  }

  func testRecordFailurePersistsStructuredDiagnosticsWithoutLeakingSensitivePaths() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: "lody-file-error-diag-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = DiagnosticsStore(directory: root, process: .app)

    FileReadErrorMapper.recordFailure(
      sessionId: "sensitive-session-id-123",
      stage: .contentRpc,
      code: "metadata_not_ready",
      store: store
    )
    FileReadErrorMapper.recordFailure(
      sessionId: "sensitive-session-id-123",
      stage: .quickLookResponse,
      code: "/Users/alice/private-secret.md",
      store: store
    )
    store.flush()

    let exportURL = try store.export(since: 3600)
    defer { try? FileManager.default.removeItem(at: exportURL.deletingLastPathComponent()) }
    let text = try String(contentsOf: exportURL, encoding: .utf8)
    XCTAssertFalse(text.contains("sensitive-session-id-123"))
    XCTAssertFalse(text.contains("private-secret.md"))

    let records = try text.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
      try XCTUnwrap(try JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any])
    }
    XCTAssertEqual(records.count, 2)

    let firstFields = try XCTUnwrap(records[0]["fields"] as? [String: String])
    XCTAssertEqual(records[0]["category"] as? String, "file-preview")
    XCTAssertEqual(records[0]["event"] as? String, "read_failed")
    XCTAssertEqual(firstFields["stage"], "file_content_rpc")
    XCTAssertEqual(firstFields["fileErrorCode"], "metadata_not_ready")
    XCTAssertEqual(firstFields["session"], DiagnosticsStore.correlation("sensitive-session-id-123"))

    let secondFields = try XCTUnwrap(records[1]["fields"] as? [String: String])
    XCTAssertEqual(secondFields["stage"], "quicklook_response")
    XCTAssertEqual(secondFields["fileErrorCode"], "unknown")
  }

  @MainActor
  func testFilesControllerErrorClassificationSeparatesPermissionDeniedFromArchived() {
    let denied = FilesController.classifyError(makeError("command_failed: permission_denied"))
    XCTAssertEqual(denied.key, "files.error.permissionDenied")
    XCTAssertTrue(denied.clearEntries)

    let forbidden = FilesController.classifyError(makeError("command_failed: forbidden"))
    XCTAssertEqual(forbidden.key, "files.error.permissionDenied")
    XCTAssertTrue(forbidden.clearEntries)

    let archived = FilesController.classifyError(makeError("command_failed: session_archived"))
    XCTAssertEqual(archived.key, "files.error.archived")
    XCTAssertTrue(archived.clearEntries)

    let generic = FilesController.classifyError(makeError("command_failed: machine_offline"))
    XCTAssertEqual(generic.key, "files.error.directory")
    XCTAssertFalse(generic.clearEntries)
  }

  func testSessionSharingProjectsTeammateAndNullContextRowsWithoutFailing() throws {
    let validContext: [String: Any] = [
      "hostInstance": String(repeating: "a", count: 32),
      "capabilityGeneration": 1,
      "capabilities": [
        "codeCollabV3StreamsBrowse": 1,
        "codeCollabV3StreamsFiles": 1,
        "codeCollabV3StreamsDiffList": 1,
        "codeCollabV3StreamsDiff": 1,
      ],
    ]
    let rows: [[String: Any]] = [
      ["machineId": "owned-v3", "canManage": true, "codeCollabV3StreamsContext": validContext],
      ["machineId": "owned-null", "canManage": true, "codeCollabV3StreamsContext": NSNull()],
      ["machineId": "teammate-legacy", "canManage": false, "codeCollabV3StreamsContext": validContext],
      ["machineId": "teammate-null", "canManage": false, "codeCollabV3StreamsContext": NSNull()],
    ]
    let projected = try SessionSharing.projectSessionAccessRows(rows)
    XCTAssertEqual(projected.map { $0["machineId"] as? String }, ["owned-v3", "owned-null", "teammate-legacy", "teammate-null"])
    XCTAssertNotNil(projected[0]["context"] as? [String: Any])
    XCTAssertNil(projected[1]["context"])
    XCTAssertNil(projected[2]["context"])
    XCTAssertNil(projected[3]["context"])

    XCTAssertThrowsError(try SessionSharing.projectSessionAccessRows([
      ["machineId": "bad-context", "canManage": true, "codeCollabV3StreamsContext": "not-an-object"],
    ]))
  }

  @MainActor
  func testDiffAndWorkspaceChangesNeverMislabelPermissionDeniedAsArchived() {
    XCTAssertEqual(FileDiffController.failureLocalizationKey(for: makeError("command_failed: permission_denied")), "files.error.permissionDenied")
    XCTAssertEqual(FileDiffController.failureLocalizationKey(for: makeError("command_failed: forbidden")), "files.error.permissionDenied")
    XCTAssertEqual(FileDiffController.failureLocalizationKey(for: makeError("command_failed: session_archived")), "files.error.archived")
    XCTAssertEqual(FileDiffController.failureLocalizationKey(for: makeError("command_failed: machine_offline")), "diff.error.offline")

    XCTAssertEqual(FileDiffController.unavailableLocalizationKey(forReason: "permission_denied"), "files.error.permissionDenied")
    XCTAssertEqual(FileDiffController.unavailableLocalizationKey(forReason: "forbidden"), "files.error.permissionDenied")
    XCTAssertEqual(FileDiffController.unavailableLocalizationKey(forReason: "session_archived"), "files.error.archived")
    XCTAssertEqual(FileDiffController.unavailableLocalizationKey(forReason: "base_unavailable"), "diff.reason.baseUnavailable")

    let wsDenied = WorkspaceChangesController.classifyUnavailable(reason: "permission_denied")
    XCTAssertEqual(wsDenied.key, "files.error.permissionDenied")
    XCTAssertTrue(wsDenied.clearResults)

    let wsArchived = WorkspaceChangesController.classifyUnavailable(reason: "session_archived")
    XCTAssertEqual(wsArchived.key, "files.error.archived")
    XCTAssertTrue(wsArchived.clearResults)

    let wsThrownDenied = WorkspaceChangesController.classifyError(makeError("command_failed: forbidden"))
    XCTAssertEqual(wsThrownDenied.key, "files.error.permissionDenied")
    XCTAssertTrue(wsThrownDenied.clearResults)

    let wsThrownGeneric = WorkspaceChangesController.classifyError(makeError("command_failed: timeout"))
    XCTAssertEqual(wsThrownGeneric.key, "workspaceChanges.error")
    XCTAssertFalse(wsThrownGeneric.clearResults)
  }

  @MainActor
  func testChunkDownloadedUtf8MarkdownOver64KiBPromotesToTextPreviewWhileBinaryStaysBinary() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "lody-chunk-preview-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let largeMarkdown = "# Large report\n\n" + String(repeating: "line of markdown prose\n", count: 4000)
    let mdURL = dir.appending(path: "report.md")
    try Data(largeMarkdown.utf8).write(to: mdURL)
    let loadedText = FileContentController.loadDownloadedFile(url: mdURL, path: "docs/report.md", sessionId: "s-chunk-1")
    if case .ready(let handle, let text, let content) = loadedText {
      XCTAssertEqual(text, largeMarkdown)
      XCTAssertEqual(content.kind, "markdown")
      let stored = try XCTUnwrap(ContentStore.shared.get(handle))
      XCTAssertEqual(stored.kind, "markdown")
    } else {
      XCTFail("Expected large UTF-8 Markdown download to promote to .ready, got \(loadedText)")
    }

    let binURL = dir.appending(path: "archive.bin")
    try Data([0x00, 0x01, 0x02, 0xFF]).write(to: binURL)
    let loadedBinary = FileContentController.loadDownloadedFile(url: binURL, path: "archive.bin", sessionId: "s-chunk-1")
    if case .binary(let url, let bytes) = loadedBinary {
      XCTAssertEqual(url, binURL)
      XCTAssertEqual(bytes, 4)
    } else {
      XCTFail("Expected binary file with NUL bytes to remain .binary, got \(loadedBinary)")
    }
  }

  @MainActor
  func testUnifiedReadContentChunksLargeTextAndBinaryFilesOver64KiB() async throws {
    let store = ContentStore(limit: 16 * 1024 * 1024)

    // 1. Small single-shot file returns immediately without requesting chunks.
    var chunkCalls = 0
    let smallHandle = store.put(StoredContent(data: Data("hi".utf8), kind: "text", path: "a.txt", session: "s1", mimeType: "text/plain"))
    let small = try await FilePreview.readContent(
      sessionId: "s1",
      path: "a.txt",
      readSingle: { _, _ in .ok(handle: smallHandle) },
      readChunk: { _, _, _, _ in
        chunkCalls += 1
        XCTFail("Unexpected chunk call for single-shot success")
        return .error(.init(path: "a.txt", code: "read_failed"))
      },
      store: store
    )
    XCTAssertEqual(small, .ok(handle: smallHandle))
    XCTAssertEqual(chunkCalls, 0)

    // 2. Non-too_large error passes straight through without chunking.
    let denied = try await FilePreview.readContent(
      sessionId: "s1",
      path: "secret.txt",
      readSingle: { _, _ in .failed(code: "permission_denied") },
      readChunk: { _, _, _, _ in
        chunkCalls += 1
        return .error(.init(path: "secret.txt", code: "read_failed"))
      },
      store: store
    )
    XCTAssertEqual(denied, .failed(code: "permission_denied"))
    XCTAssertEqual(chunkCalls, 0)

    // 3. Large UTF-8 JS/Markdown/HTML asset (> 64 KiB) falls back to readFileChunk and lands in ContentStore.
    let largeScript = "export const payload = " + String(repeating: "\"chunked-line\";\n", count: 6000)
    let scriptData = Data(largeScript.utf8)
    XCTAssertGreaterThan(scriptData.count, 65_536)
    var seenOffsets: [Int] = []
    var seenRevisions: [String?] = []
    let chunkSize = 65_536
    let assembledScript = try await FilePreview.readContent(
      sessionId: "s1",
      path: "assets/app.js",
      readSingle: { _, _ in .failed(code: "too_large") },
      readChunk: { _, path, offset, revision in
        seenOffsets.append(offset)
        seenRevisions.append(revision)
        let end = min(scriptData.count, offset + chunkSize)
        let slice = scriptData.subdata(in: offset..<end)
        return .ok(.init(
          path: path,
          revision: "cc3.rev1",
          sizeBytes: scriptData.count,
          offset: offset,
          data: slice.base64EncodedString()
        ))
      },
      store: store
    )
    guard case .ok(let scriptHandle) = assembledScript else {
      return XCTFail("Expected chunk-assembled JS file to succeed, got \(assembledScript)")
    }
    let storedScript = try XCTUnwrap(store.get(scriptHandle))
    XCTAssertEqual(storedScript.data, scriptData)
    XCTAssertEqual(storedScript.kind, "text")
    XCTAssertEqual(storedScript.path, "assets/app.js")
    XCTAssertEqual(storedScript.session, "s1")
    XCTAssertEqual(seenOffsets, [0, 65_536])
    XCTAssertEqual(seenRevisions, [nil, "cc3.rev1"])

    // 4. Large binary PNG image (> 64 KiB) falls back to readFileChunk and classifies as image/png.
    let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D])
    let pngBody = Data(repeating: 0xAB, count: 80_000)
    let pngData = pngHeader + pngBody
    let assembledPng = try await FilePreview.readContent(
      sessionId: "s1",
      path: "docs/screenshot.png",
      readSingle: { _, _ in .failed(code: "too_large") },
      readChunk: { _, path, offset, _ in
        let end = min(pngData.count, offset + chunkSize)
        let slice = pngData.subdata(in: offset..<end)
        return .ok(.init(
          path: path,
          revision: "cc3.png1",
          sizeBytes: pngData.count,
          offset: offset,
          data: slice.base64EncodedString()
        ))
      },
      store: store
    )
    guard case .ok(let pngHandle) = assembledPng else {
      return XCTFail("Expected chunk-assembled PNG to succeed, got \(assembledPng)")
    }
    let storedPng = try XCTUnwrap(store.get(pngHandle))
    XCTAssertEqual(storedPng.data, pngData)
    XCTAssertEqual(storedPng.kind, "image")
    XCTAssertEqual(storedPng.mimeType, "image/png")

    // 5. Files exceeding maxBytes fail fast after chunk 0 without downloading remaining chunks.
    var overBudgetCalls = 0
    let overBudget = try await FilePreview.readContent(
      sessionId: "s1",
      path: "huge.png",
      maxBytes: 100_000,
      readSingle: { _, _ in .failed(code: "too_large") },
      readChunk: { _, path, offset, _ in
        overBudgetCalls += 1
        return .ok(.init(
          path: path,
          revision: "cc3.huge",
          sizeBytes: 250_000,
          offset: offset,
          data: Data(repeating: 1, count: 16).base64EncodedString()
        ))
      },
      store: store
    )
    XCTAssertEqual(overBudget, .failed(code: "too_large"))
    XCTAssertEqual(overBudgetCalls, 1)

    // 6. unsupported_protocol from chunk RPC maps back to too_large; revision drift maps to file_changed.
    let unsupported = try await FilePreview.readContent(
      sessionId: "s1",
      path: "legacy.bin",
      readSingle: { _, _ in .failed(code: "too_large") },
      readChunk: { _, path, _, _ in .error(.init(path: path, code: "unsupported_protocol")) },
      store: store
    )
    XCTAssertEqual(unsupported, .failed(code: "too_large"))

    let drifted = try await FilePreview.readContent(
      sessionId: "s1",
      path: "changing.txt",
      readSingle: { _, _ in .failed(code: "too_large") },
      readChunk: { _, path, offset, _ in
        .ok(.init(
          path: path,
          revision: offset == 0 ? "rev-a" : "rev-b",
          sizeBytes: 100,
          offset: offset,
          data: Data(repeating: 65, count: 50).base64EncodedString()
        ))
      },
      store: store
    )
    XCTAssertEqual(drifted, .failed(code: "file_changed"))
  }

  func testSessionArchivedAndForbiddenAreTerminalInAutoRefreshDiffAndHTMLPreview() {
    XCTAssertFalse(AutoRefreshClassifier.isRetryable(makeError("command_failed: session_archived")))
    XCTAssertFalse(AutoRefreshClassifier.isRetryable(makeError("command_failed: forbidden")))

    let archivedDiff = RuntimeContract.DiffResult.unavailable(.init(base: .current, path: "a.txt", reason: "session_archived"))
    if case .terminal = archivedDiff.autoRefreshOutcome {} else {
      XCTFail("Expected session_archived diff result to be terminal")
    }
    let archivedChanges = RuntimeContract.WorkspaceChanges.unavailable(.init(reason: "session_archived"))
    if case .terminal = archivedChanges.autoRefreshOutcome {} else {
      XCTFail("Expected session_archived workspaceChanges result to be terminal")
    }

    XCTAssertEqual(HTMLPreviewText.readError(makeError("command_failed: forbidden")), "forbidden")
    XCTAssertEqual(HTMLPreviewText.readError(makeError("command_failed: session_archived")), "session_archived")
    XCTAssertEqual(HTMLPreviewText.issue(["code": "forbidden"]), String(localized: "native.file.error.permissionDenied", bundle: .lody))
    XCTAssertEqual(HTMLPreviewText.issue(["code": "session_archived"]), String(localized: "files.error.archived", bundle: .lody))
  }

  @MainActor
  func testStalePaginationClassificationAndReloadRecovery() {
    for reason in ["stale", "handle_expired", "context_mismatch", "invalid_cursor", "cursor_expired"] {
      XCTAssertTrue(FileReadErrorMapper.isStalePaginationReason(reason), reason)
      XCTAssertTrue(FileReadErrorMapper.isStalePaginationError(makeError("command_failed: \(reason)")), reason)
    }
    XCTAssertFalse(FileReadErrorMapper.isStalePaginationReason("permission_denied"))
    XCTAssertFalse(FileReadErrorMapper.isStalePaginationReason("machine_offline"))

    let filesStale = FilesController.classifyLoadMoreError(makeError("command_failed: handle_expired"))
    XCTAssertEqual(filesStale.key, "native.file.error.stale")
    XCTAssertFalse(filesStale.clearEntries)
    XCTAssertTrue(filesStale.staleCursor)

    let wsStaleReason = WorkspaceChangesController.classifyLoadMoreUnavailable(reason: "context_mismatch")
    XCTAssertEqual(wsStaleReason.key, "native.file.error.stale")
    XCTAssertFalse(wsStaleReason.clearResults)
    XCTAssertTrue(wsStaleReason.staleCursor)

    let wsStaleErr = WorkspaceChangesController.classifyLoadMoreError(makeError("command_failed: stale"))
    XCTAssertEqual(wsStaleErr.key, "native.file.error.stale")
    XCTAssertFalse(wsStaleErr.clearResults)
    XCTAssertTrue(wsStaleErr.staleCursor)

    let ok = RuntimeContract.WorkspaceChangesOk(
      base: "HEAD",
      files: [.init(path: "a.swift", add: 1, del: 0, kind: .modified)],
      nextCursor: nil,
      coverage: .partial
    )
    let section = WorkspaceChangesController.section(ok, loadingMore: false, stalePagination: true, errorFooter: "Stale")
    XCTAssertEqual(section.rows.last?.id, "action:reload")
    XCTAssertEqual(section.rows.last?.title, String(localized: "session.preview.reload", bundle: .lody))
    XCTAssertTrue(section.footer.contains("Stale"))
  }

  @MainActor
  func testContentStoreEvictionRehydratesActiveFileContentHandle() async throws {
    let store = ContentStore(limit: 64)
    let body = "# Hello\n\nRetained after eviction"
    let stored = StoredContent(data: Data(body.utf8), kind: "markdown", path: "README.md", session: "s-evict", mimeType: "text/markdown")
    let initialHandle = ContentStore.shared.put(stored)
    let service = FileContentService(
      read: { _, _ in .ok(handle: initialHandle) },
      quickLook: { _, _, _ in false }
    )
    let controller = FileContentController(sessionId: "s-evict", path: "README.md", service: service)
    controller.loadViewIfNeeded()
    // Let the initial async reload settle on MainActor.
    for _ in 0..<20 {
      if controller.ensureStoredHandle(in: store) != nil { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    // Evict from ContentStore by inserting a larger entry; controller must still re-hydrate.
    store.clearAll()
    let rehydrated = try XCTUnwrap(controller.ensureStoredHandle(in: store))
    let restored = try XCTUnwrap(store.get(rehydrated))
    XCTAssertEqual(restored.data, Data(body.utf8))
    XCTAssertEqual(restored.path, "README.md")
  }
}
