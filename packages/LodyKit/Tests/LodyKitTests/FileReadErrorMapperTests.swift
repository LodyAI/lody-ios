import Foundation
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
    if case .ready(let handle, let text) = loadedText {
      XCTAssertEqual(text, largeMarkdown)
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
}
