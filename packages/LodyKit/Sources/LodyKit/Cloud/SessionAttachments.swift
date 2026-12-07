import Foundation
import CryptoKit
import ImageIO
import LodyCore
import Security
import UIKit
import UniformTypeIdentifiers

final class AttachmentDownloadBatch {
  private let root: URL
  private var directories: [URL] = []
  private var handedOff = false

  init(root: URL = FileManager.default.temporaryDirectory) {
    self.root = root
  }

  func makeDirectory() -> URL {
    let directory = root.appendingPathComponent(UUID().uuidString)
    directories.append(directory)
    return directory
  }

  func handOff() {
    handedOff = true
  }

  deinit {
    guard !handedOff else { return }
    for directory in directories {
      try? FileManager.default.removeItem(at: directory)
    }
  }
}

/// Upload bytes in native code; only the server's attachment references enter Streams.
enum SessionAttachments {
  struct DownloadError: LocalizedError, AutoRefreshClassifiableError, Equatable, Sendable {
    let message: String
    let isAutoRefreshRetryable: Bool

    var errorDescription: String? { message }
  }

  typealias ProgressHandler = @Sendable (_ attachmentID: String, _ phase: String, _ percent: Int?) -> Void
  static func error(_ message: String) -> NSError {
    NSError(domain: "SessionAttachments", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
  }
  static func segment(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_")))!
  }

  static func imageDownloadURL(workspace: String, session: String, imageId: String) -> URL {
    let path = [workspace, session, imageId].map(segment)
    return URL(string: "\(BackendEnvironment.worker)/api/workspaces/\(path[0])/session-images/\(path[1])/\(path[2])")!
  }

  static func imageThumbnailURL(workspace: String, session: String, imageId: String, width: Int) -> URL {
    var components = URLComponents(
      url: imageDownloadURL(workspace: workspace, session: session, imageId: imageId)
        .appendingPathComponent("thumbnail"),
      resolvingAgainstBaseURL: false
    )!
    components.queryItems = [
      URLQueryItem(name: "width", value: String(width)),
      URLQueryItem(name: "fit", value: "scale-down"),
      URLQueryItem(name: "quality", value: "85"),
    ]
    return components.url!
  }
  static func upload(_ attachments: [[String: Any]], workspace: String, session: String, pins: WorkspaceModePins = .shared,
    onProgress: @escaping ProgressHandler = { _, _, _ in }) async throws -> [[String: Any]] {
    try pins.requirePlaintext(workspace)
    guard attachments.count <= 16,
          attachments.filter({ $0["kind"] as? String == "image" }).count <= 8,
          attachments.filter({ $0["kind"] as? String == "file" }).count <= 8 else {
      throw error(String(localized: "native.attachment.error.limit", bundle: .lody))
    }
    guard let token = try AuthKeychain.read() else { throw error(String(localized: "native.attachment.error.signIn", bundle: .lody)) }
    var blocks: [[String: Any]] = []
    for attachment in attachments {
      try Task.checkCancellation()
      guard let uri = attachment["uri"] as? String, let url = URL(string: uri), url.isFileURL,
            url.resolvingSymlinksInPath().path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"),
            let name = attachment["name"] as? String, !name.isEmpty,
            var kind = attachment["kind"] as? String, ["image", "file"].contains(kind) else {
        throw error(String(localized: "native.attachment.error.invalid", bundle: .lody))
      }
      let attachmentID = attachment["id"] as? String ?? ""
      let attempt = UUID()
      onProgress(attachmentID, "preparing", nil)
      let report: @Sendable (Int64, Int64) -> Void = { sent, total in
        guard total > 0 else { return }
        let percent = min(100, max(0, Int(Double(sent) / Double(total) * 100)))
        onProgress(attachmentID, sent >= total ? "verifying" : "uploading", percent)
      }
      if kind == "image", UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
        kind = "file"
      }
      let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      guard size.isRegularFile == true, let count = size.fileSize, count > 0, count <= 100 * 1024 * 1024 else {
        throw error(String(localized: "native.attachment.error.empty", bundle: .lody))
      }
      let base = "\(BackendEnvironment.worker)/api/workspaces/\(segment(workspace))/session-\(kind == "image" ? "images" : "files")"
      var responseStage: StaticString = kind == "image" ? "image_upload" : "file_upload"
      var result: [String: Any]
      if kind == "image" {
        // The server checks the bytes against the declared type, so classify the content
        // rather than the name: an edited Photos asset keeps its original `.PNG` name
        // while its rendered data is JPEG or HEIC.
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
          throw error(String(localized: "native.attachment.error.imageRead", bundle: .lody))
        }
        let mime = (CGImageSourceGetType(source) as String?).flatMap { UTType($0)?.preferredMIMEType } ?? ""
        var bytes: Data
        var fileName = name
        var contentType = mime
        let converted: Bool
        if ["image/png", "image/jpeg", "image/webp", "image/gif"].contains(mime), count <= 5 * 1024 * 1024 {
          bytes = try Data(contentsOf: url)
          converted = false
          if UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType != mime,
             let ext = UTType(mimeType: mime)?.preferredFilenameExtension {
            fileName = (name as NSString).deletingPathExtension + "." + ext
          }
        } else {
          guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2048,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary), let jpeg = UIImage(cgImage: image).jpegData(compressionQuality: 0.85) else {
            throw error(String(localized: "native.attachment.error.imageRead", bundle: .lody))
          }
          bytes = jpeg; contentType = "image/jpeg"; converted = true
          fileName = (name as NSString).deletingPathExtension + ".jpg"
        }
        DiagnosticsStore.shared.record("attachment", "image_prepared", fields: [
          "attempt": attempt.uuidString, "session": DiagnosticsStore.correlation(session),
          "sourceType": DiagnosticsStore.attachmentMediaType(mime),
          "uploadType": DiagnosticsStore.attachmentMediaType(contentType),
          "sourceBytes": String(count), "imageBytes": String(bytes.count),
          "converted": String(converted),
        ])
        guard bytes.count <= 5 * 1024 * 1024 else { throw error(String(localized: "native.attachment.error.imageTooLarge", bundle: .lody)) }
        let boundary = UUID().uuidString
        let safeName = fileName.replacingOccurrences(of: "\"", with: "_").replacingOccurrences(of: "\r", with: "_").replacingOccurrences(of: "\n", with: "_")
        var body = Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"sessionId\"\r\n\r\n\(session)\r\n--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeName)\"\r\nContent-Type: \(contentType)\r\n\r\n".utf8)
        body.append(bytes); body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        result = try await request(base + "/upload", workspace: workspace, pins: pins, token: token, stage: responseStage, attempt: attempt, headers: ["Content-Type": "multipart/form-data; boundary=\(boundary)"], body: body, onProgress: report)
      } else {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
          try Task.checkCancellation(); hash.update(data: data)
        }
        try file.seek(toOffset: 0)
        let prefix = try file.read(upToCount: 8192) ?? Data()
        try file.seek(toOffset: 0)
        let mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let headers = ["x-session-id": session, "x-file-name": segment(name), "x-file-mime-type": mime,
          "x-file-sha256": hash.finalize().map { String(format: "%02x", $0) }.joined(),
          "x-file-size-bytes": String(count), "x-file-text-preview": String(!prefix.contains(0) && String(data: prefix, encoding: .utf8) != nil)]
        let partSize = 16 * 1024 * 1024
        if count <= partSize {
          result = try await request(base + "/upload", workspace: workspace, pins: pins, token: token, stage: responseStage, attempt: attempt, headers: headers, body: try file.readToEnd(), onProgress: report)
        } else {
          let created = try await request(base + "/multipart/create", workspace: workspace, pins: pins, token: token, stage: "multipart_create", attempt: attempt, headers: headers)
          guard let uploadId = created["uploadId"] as? String, !uploadId.isEmpty,
                let fileId = created["fileId"] as? String, !fileId.isEmpty else { throw invalidResponse(stage: "multipart_create", attempt: attempt) }
          let path = base + "/multipart/" + segment(uploadId)
          let identity = ["x-session-id": session, "x-file-id": fileId]
          do {
            var parts: [[String: Any]] = []
            while let data = try file.read(upToCount: partSize), !data.isEmpty {
              let number = parts.count + 1
              let offset = Int64(parts.count * partSize)
              let part = try await request(path + "/part/\(number)", workspace: workspace, pins: pins, token: token, stage: "multipart_part", attempt: attempt, method: "PUT", headers: identity.merging(["x-file-part-size-bytes": String(data.count)], uniquingKeysWith: { _, new in new }), body: data,
                onProgress: { sent, _ in report(offset + sent, Int64(count)) })
              guard let etag = part["etag"] as? String, !etag.isEmpty else { throw invalidResponse(stage: "multipart_part", attempt: attempt) }
              parts.append(["partNumber": number, "etag": etag])
              report(offset + Int64(data.count), Int64(count))
            }
            responseStage = "multipart_complete"
            result = try await request(path + "/complete", workspace: workspace, pins: pins, token: token, stage: responseStage, attempt: attempt, headers: identity.merging(["Content-Type": "application/json"], uniquingKeysWith: { _, new in new }), body: JSONSerialization.data(withJSONObject: ["parts": parts]))
          } catch {
            // Cleanup also runs after cancellation; never retry message dispatch.
            await Task.detached { _ = try? await request(path + "/abort", workspace: workspace, pins: pins, token: token, stage: "multipart_abort", attempt: attempt, method: "DELETE", headers: identity) }.value
            throw error
          }
        }
      }
      guard let block = result[kind] as? [String: Any], block["type"] as? String == kind,
            let id = block[kind == "image" ? "imageId" : "fileId"] as? String, !id.isEmpty,
            block["mimeType"] is String, let bytes = block["sizeBytes"] as? Int, bytes > 0 else {
        throw invalidResponse(stage: responseStage, attempt: attempt)
      }
      blocks.append(block)
      onProgress(attachmentID, "complete", 100)
    }
    return blocks
  }

  /// Download to disk so a video never becomes a base64 or in-memory file body.
  static func download(workspace: String, session: String, fileId: String, fileName: String, sizeBytes: Int?, directory: URL, image: Bool = false) async throws -> URL {
    guard !workspace.isEmpty, !session.isEmpty, !fileId.isEmpty else {
      throw DownloadError(message: String(localized: "native.attachment.error.invalid", bundle: .lody), isAutoRefreshRetryable: false)
    }
    let limit = 100 * 1024 * 1024
    if let sizeBytes, sizeBytes <= 0 || sizeBytes > limit {
      throw DownloadError(message: String(localized: "native.attachment.error.tooLarge", bundle: .lody), isAutoRefreshRetryable: false)
    }
    guard let token = try AuthKeychain.read() else {
      throw DownloadError(message: String(localized: "native.attachment.error.signIn", bundle: .lody), isAutoRefreshRetryable: true)
    }
    let path = [workspace, session, fileId].map(segment)
    let kind = image ? "session-images" : "session-files"
    var request = URLRequest(url: URL(string: "\(BackendEnvironment.worker)/api/workspaces/\(path[0])/\(kind)/\(path[1])/\(path[2])")!, timeoutInterval: 120)
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    let (temporary, response) = try await URLSession.shared.download(for: request)
    defer { try? FileManager.default.removeItem(at: temporary) }
    try Task.checkCancellation()
    guard let response = response as? HTTPURLResponse else {
      throw DownloadError(message: String(localized: "native.attachment.error.download", bundle: .lody), isAutoRefreshRetryable: true)
    }
    if response.statusCode == 404 || response.statusCode == 410 {
      throw DownloadError(message: String(localized: "native.attachment.error.unavailable", bundle: .lody), isAutoRefreshRetryable: false)
    }
    if response.statusCode == 401 || response.statusCode == 403 {
      throw DownloadError(message: String(localized: "native.attachment.error.permissionDenied", bundle: .lody), isAutoRefreshRetryable: false)
    }
    guard response.statusCode == 200 else {
      throw DownloadError(
        message: String(localized: "native.attachment.error.download", bundle: .lody),
        isAutoRefreshRetryable: AutoRefreshClassifier.isRetryableHTTPStatus(response.statusCode)
      )
    }
    let count = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
    guard count > 0, count <= limit, sizeBytes == nil || sizeBytes == count else {
      throw DownloadError(
        message: String(localized: "native.attachment.error.download", bundle: .lody),
        isAutoRefreshRetryable: count <= limit
      )
    }
    let name = (fileName.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
    let safeName = name.isEmpty || name == "." || name == ".." ? "file" : name
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let destination = directory.appendingPathComponent(safeName)
    try FileManager.default.moveItem(at: temporary, to: destination)
    return destination
  }

  private static func invalidResponse(stage: StaticString, attempt: UUID) -> NSError {
    DiagnosticsStore.shared.record("attachment", "invalid_response", fields: ["stage": stage.description, "attempt": attempt.uuidString])
    return error(String(localized: "native.attachment.error.uploadResponse", bundle: .lody))
  }

  private static func uploadError(status: Int, serverCode: String?) -> NSError {
    let key: String
    switch serverCode {
    case "quota_exceeded", "storage_quota_exceeded": key = "storageQuota"
    case "unauthorized": key = "uploadSignIn"
    case "forbidden": key = "uploadPermission"
    case "invalid_request", "bad_request": key = "uploadInvalid"
    case "not_found": key = "uploadUnavailable"
    case "internal_server_error", "service_unavailable": key = "uploadService"
    case "payload_too_large", "file_too_large": key = "uploadTooLarge"
    case "unsupported_media_type": key = "uploadFormat"
    case "rate_limited", "rate_limit_exceeded": key = "rateLimited"
    default:
      switch status {
      case 400, 422: key = "uploadInvalid"
      case 401: key = "uploadSignIn"
      case 403: key = "uploadPermission"
      case 404, 410: key = "uploadUnavailable"
      case 413: key = "uploadTooLarge"
      case 415: key = "uploadFormat"
      case 429: key = "rateLimited"
      case 500...599: key = "uploadService"
      default: key = "upload"
      }
    }
    let detail = String(localized: String.LocalizationValue("native.attachment.error." + key), bundle: .lody)
    return NSError(domain: "SessionAttachments", code: status,
      userInfo: [NSLocalizedDescriptionKey: "\(detail) (HTTP \(status))"])
  }

  static func request(_ url: String, workspace: String? = nil, pins: WorkspaceModePins = .shared, token: String, stage: StaticString, attempt: UUID, method: String = "POST", headers: [String: String], body: Data? = nil,
    onProgress: (@Sendable (Int64, Int64) -> Void)? = nil) async throws -> [String: Any] {
    try Task.checkCancellation()
    if let workspace, stage.description != "multipart_abort" { try pins.requirePlaintext(workspace) }
    var request = URLRequest(url: URL(string: url)!, timeoutInterval: 120)
    request.httpMethod = method; request.httpBody = body
    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
    var fields = ["stage": stage.description, "attempt": attempt.uuidString,
      "requestBytes": String(body?.count ?? 0)]
    let started = ProcessInfo.processInfo.systemUptime
    DiagnosticsStore.shared.record("attachment", "request_started", fields: fields)
    let data: Data
    let response: URLResponse
    do {
      if let body, let onProgress {
        request.httpBody = nil
        onProgress(0, Int64(body.count))
        (data, response) = try await URLSession.shared.upload(for: request, from: body,
          delegate: AttachmentUploadDelegate(onProgress: onProgress))
        onProgress(Int64(body.count), Int64(body.count))
      } else {
        (data, response) = try await URLSession.shared.data(for: request)
      }
    } catch {
      let failure = error as NSError
      fields["elapsedMs"] = String(Int(max(0, ProcessInfo.processInfo.systemUptime - started) * 1000))
      if failure.domain == NSURLErrorDomain { fields["networkCode"] = String(failure.code) }
      DiagnosticsStore.shared.record("attachment", "transport_failed", fields: fields)
      let key: String
      switch failure.domain == NSURLErrorDomain ? failure.code : 0 {
      case NSURLErrorTimedOut: key = "native.attachment.error.timeout"
      case NSURLErrorCancelled: key = "native.attachment.error.cancelled"
      case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorCannotFindHost, NSURLErrorCannotConnectToHost, NSURLErrorDNSLookupFailed:
        key = "native.attachment.error.network"
      default: key = "native.attachment.error.connection"
      }
      throw NSError(domain: failure.domain, code: failure.code,
        userInfo: [NSLocalizedDescriptionKey: String(localized: String.LocalizationValue(key), bundle: .lody)])
    }
    guard let response = response as? HTTPURLResponse else {
      throw invalidResponse(stage: stage, attempt: attempt)
    }
    fields["httpStatus"] = String(response.statusCode)
    fields["elapsedMs"] = String(Int(max(0, ProcessInfo.processInfo.systemUptime - started) * 1000))
    fields["responseBytes"] = String(data.count)
    switch response.mimeType?.lowercased() {
    case "application/json", "application/problem+json": fields["responseType"] = "json"
    case "text/html": fields["responseType"] = "html"
    case "text/plain": fields["responseType"] = "text"
    case nil: fields["responseType"] = "missing"
    default: fields["responseType"] = "other"
    }
    fields["cfRay"] = response.value(forHTTPHeaderField: "CF-Ray")
    fields["requestId"] = response.value(forHTTPHeaderField: "X-Request-ID")
    guard (200..<300).contains(response.statusCode) else {
      // Classify bounded responses without persisting their text, keys or arbitrary codes.
      fields["serverCodeState"] = "missing"
      if data.isEmpty {
        fields["responseBody"] = "empty"
      } else if data.count > 64 * 1024 {
        fields["responseBody"] = "too_large"
      } else {
        fields["serverErrorFingerprint"] = SHA256.hash(data: data).prefix(8).map { String(format: "%02x", $0) }.joined()
        if let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
          fields["responseBody"] = "json_other"
          if let value = json as? [String: Any] {
            fields["responseBody"] = "json_object"
            let detail = value["error"] as? [String: Any]
            let candidates = [value["code"], detail?["code"], value["error"], detail?["message"], value["message"]]
              .compactMap { $0 as? String }.filter { !$0.isEmpty }
            // An unrecognized top-level code must not mask a recognized nested category.
            if let code = candidates.compactMap(DiagnosticsStore.attachmentServerCode).first {
              fields["serverCode"] = code
              fields["serverCodeState"] = "recognized"
            } else if !candidates.isEmpty {
              fields["serverCodeState"] = "unrecognized"
            }
          }
        } else {
          fields["responseBody"] = "invalid_json"
        }
      }
      DiagnosticsStore.shared.record("attachment", "http_failed", fields: fields)
      throw uploadError(status: response.statusCode, serverCode: fields["serverCode"])
    }
    if data.isEmpty {
      DiagnosticsStore.shared.record("attachment", "request_succeeded", fields: fields)
      return [:]
    }
    let value: [String: Any]
    do {
      guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        throw error(String(localized: "native.attachment.error.uploadResponse", bundle: .lody))
      }
      value = object
    } catch {
      DiagnosticsStore.shared.record("attachment", "invalid_response", fields: fields)
      throw error
    }
    DiagnosticsStore.shared.record("attachment", "request_succeeded", fields: fields)
    return value
  }
}

final class AttachmentUploadDelegate: NSObject, URLSessionTaskDelegate {
  private let onProgress: @Sendable (Int64, Int64) -> Void
  init(onProgress: @escaping @Sendable (Int64, Int64) -> Void) { self.onProgress = onProgress }
  func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
    onProgress(totalBytesSent, totalBytesExpectedToSend)
  }
}

private final class EncryptedAttachmentNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) {
    completionHandler(nil)
  }
}

extension SessionAttachments {
  struct E2EEAttachmentError: Error, Equatable, Sendable {
    let code: String
    let retryable: Bool

    init(_ code: String, retryable: Bool = false) {
      self.code = code
      self.retryable = retryable
    }
  }

  /// Mirrors `@lody/shared` `ENCRYPTED_ATTACHMENT_CHUNK_BYTES` (4 MiB) and 100 MiB max size.
  static let e2eeChunkBytes = 4 * 1024 * 1024
  static let e2eeMaxBytes = 100 * 1024 * 1024
  static let e2eeMaxImageBytes = 5 * 1024 * 1024
  static let e2eeAllowedImageMimeTypes: Set<String> = [
    "image/png", "image/jpeg", "image/webp", "image/gif",
  ]

  private static let e2eeRedirectDelegate = EncryptedAttachmentNoRedirectDelegate()
  private static let e2eeSession: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieAcceptPolicy = .never
    config.urlCache = nil
    config.timeoutIntervalForRequest = 120
    return URLSession(configuration: config, delegate: e2eeRedirectDelegate, delegateQueue: nil)
  }()

  private static func hexEncode(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
  }

  private static func hexDecode(_ hex: String) -> Data? {
    guard hex.count % 2 == 0 else { return nil }
    var data = Data(capacity: hex.count / 2)
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
      data.append(byte)
      index = next
    }
    return data
  }

  private static func isLowerHex(_ value: String, length: Int) -> Bool {
    guard value.count == length else { return false }
    return value.allSatisfy { ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }
  }

  private static func isValidPartId(_ value: String) -> Bool {
    guard !value.isEmpty, value.count <= 128 else { return false }
    return value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
  }

  private static func randomBytes(_ count: Int) throws -> Data {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes { buffer in
      SecRandomCopyBytes(kSecRandomDefault, count, buffer.baseAddress!)
    }
    guard status == errSecSuccess else { throw E2EEAttachmentError("e2ee_rng_failed") }
    return data
  }

  static func e2eeNonce(index: Int) throws -> AES.GCM.Nonce {
    guard index >= 0, index <= Int(UInt32.max) else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_chunk")
    }
    var iv = Data(count: 12)
    var bigEndianIndex = UInt32(index).bigEndian
    withUnsafeBytes(of: &bigEndianIndex) { iv.replaceSubrange(8..<12, with: $0) }
    do {
      return try AES.GCM.Nonce(data: iv)
    } catch {
      throw E2EEAttachmentError("e2ee_attachment_invalid_nonce")
    }
  }

  static func e2eeAdditionalData(
    workspaceId: String,
    sessionId: String,
    resourceId: String,
    kind: String,
    sizeBytes: Int,
    fileName: String,
    mimeType: String,
    chunkBytes: Int = e2eeChunkBytes,
    index: Int
  ) throws -> Data {
    let payload: [Any] = [
      "lody-encrypted-attachment-v1",
      workspaceId,
      sessionId,
      resourceId,
      kind,
      sizeBytes,
      fileName,
      mimeType,
      chunkBytes,
      index,
    ]
    do {
      return try JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes])
    } catch {
      throw E2EEAttachmentError("e2ee_attachment_invalid_aad")
    }
  }

  static func validateEncryptedManifest(
    _ manifest: RuntimeContract.E2eeAttachmentManifest,
    chunkBytes: Int = e2eeChunkBytes
  ) throws {
    guard chunkBytes > 0,
          manifest.v == 1,
          isLowerHex(manifest.key, length: 64),
          isLowerHex(manifest.resourceId, length: 32),
          manifest.sizeBytes > 0,
          manifest.sizeBytes <= e2eeMaxBytes,
          manifest.fileName.count <= 4096,
          manifest.mimeType.count <= 256 else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_manifest")
    }
    if manifest.kind == .image {
      guard manifest.sizeBytes <= e2eeMaxImageBytes,
            e2eeAllowedImageMimeTypes.contains(manifest.mimeType) else {
        throw E2EEAttachmentError("e2ee_attachment_invalid_image_manifest")
      }
    }
    let expectedParts = (manifest.sizeBytes + chunkBytes - 1) / chunkBytes
    guard manifest.parts.count == expectedParts,
          !manifest.parts.isEmpty,
          Set(manifest.parts).count == manifest.parts.count,
          manifest.parts.allSatisfy(isValidPartId) else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_manifest")
    }
  }

  private static func e2eeRouteSegment(_ kind: RuntimeContract.E2eeAttachmentManifestKind) -> String {
    kind == .image ? "session-encrypted-images" : "session-encrypted-files"
  }

  private static func isAllowedE2EEEndpointURL(_ url: URL) -> Bool {
    if url.scheme == "https" { return true }
    if url.scheme == "http", let host = url.host?.lowercased(),
       host == "127.0.0.1" || host == "localhost" || host == "::1" {
      return true
    }
    return false
  }

  private static func e2eeUploadURL(
    workspaceId: String,
    kind: RuntimeContract.E2eeAttachmentManifestKind,
    baseURL: String = BackendEnvironment.worker
  ) throws -> URL {
    let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
    let urlString = "\(base)/api/workspaces/\(segment(workspaceId))/\(e2eeRouteSegment(kind))/upload"
    guard let url = URL(string: urlString), isAllowedE2EEEndpointURL(url) else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_url")
    }
    return url
  }

  private static func e2eeDownloadURL(
    workspaceId: String,
    sessionId: String,
    partId: String,
    kind: RuntimeContract.E2eeAttachmentManifestKind,
    baseURL: String = BackendEnvironment.worker
  ) throws -> URL {
    let base = baseURL.hasSuffix("/") ? String(baseURL.dropLast()) : baseURL
    let urlString = "\(base)/api/workspaces/\(segment(workspaceId))/\(e2eeRouteSegment(kind))/\(segment(sessionId))/\(segment(partId))"
    guard let url = URL(string: urlString), isAllowedE2EEEndpointURL(url) else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_url")
    }
    return url
  }

  private static func extractUploadedPartId(from data: Data) -> String? {
    guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
    let nested = (object["file"] as? [String: Any]) ?? (object["image"] as? [String: Any])
    let candidates: [Any?] = [
      object["fileId"],
      object["imageId"],
      object["objectId"],
      object["partId"],
      object["id"],
      nested?["fileId"],
      nested?["imageId"],
      nested?["objectId"],
      nested?["id"],
    ]
    for candidate in candidates {
      if let id = candidate as? String, isValidPartId(id) {
        return id
      }
    }
    return nil
  }

  /// Thread-safe holder for the active scoped `attachmentToken` across multi-part uploads/downloads.
  private final class AttachmentTokenBox: @unchecked Sendable {
    private let lock = NSLock()
    private var token: String

    init(_ token: String) {
      self.token = token
    }

    func current() -> String {
      lock.withLock { token }
    }

    func update(_ next: String) {
      lock.withLock { token = next }
    }
  }

  /// Streams a local file in 4 MiB AES-256-GCM chunks directly to Worker HTTP,
  /// never passing large base64 payloads through the 12 MiB WebView bridge.
  static func uploadEncrypted(
    workspaceId: String,
    sessionId: String,
    localUri: String,
    kind: RuntimeContract.E2eeAttachmentBlobParamsUploadKind,
    fileName: String,
    mimeType: String,
    attachmentToken: String?,
    pins: WorkspaceModePins = .shared,
    chunkBytes: Int = e2eeChunkBytes,
    baseURL: String = BackendEnvironment.worker,
    urlSession: URLSession = e2eeSession,
    refreshToken: (@Sendable () async -> String?)? = nil,
    uploadPart: (@Sendable (_ sealed: Data, _ index: Int) async throws -> String)? = nil
  ) async throws -> RuntimeContract.E2eeAttachmentBlobResult {
    try pins.requireRuntimeAllowed(workspaceId)
    guard !workspaceId.isEmpty, !sessionId.isEmpty, !fileName.isEmpty, fileName.count <= 4096,
          !mimeType.isEmpty, mimeType.count <= 256, chunkBytes > 0 else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_params")
    }
    guard let url = URL(string: localUri), url.isFileURL else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_uri")
    }
    let resolvedPath = url.resolvingSymlinksInPath().path
    let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"
    guard resolvedPath.hasPrefix(tempRoot) else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_uri")
    }
    let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    guard values.isRegularFile == true, let sizeBytes = values.fileSize,
          sizeBytes > 0, sizeBytes <= e2eeMaxBytes else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_size")
    }
    let manifestKind: RuntimeContract.E2eeAttachmentManifestKind = kind == .image ? .image : .file
    if manifestKind == .image {
      guard sizeBytes <= e2eeMaxImageBytes,
            e2eeAllowedImageMimeTypes.contains(mimeType) else {
        throw E2EEAttachmentError("e2ee_attachment_invalid_image")
      }
    }

    let rawKey = try randomBytes(32)
    let keyHex = hexEncode(rawKey)
    let symmetricKey = SymmetricKey(data: rawKey)
    let resourceId = hexEncode(try randomBytes(16))

    let uploader: @Sendable (Data, Int) async throws -> String
    if let uploadPart {
      uploader = uploadPart
    } else {
      let initialToken: String
      if let attachmentToken, !attachmentToken.isEmpty {
        initialToken = attachmentToken
      } else if let refreshed = await refreshToken?(), !refreshed.isEmpty {
        initialToken = refreshed
      } else {
        throw E2EEAttachmentError("e2ee_attachment_unavailable")
      }
      let tokenBox = AttachmentTokenBox(initialToken)
      let endpoint = try e2eeUploadURL(workspaceId: workspaceId, kind: manifestKind, baseURL: baseURL)
      uploader = { sealed, _ in
        let cipherHash = hexEncode(Data(SHA256.hash(data: sealed)))
        for attempt in 0...1 {
          try Task.checkCancellation()
          try pins.requireRuntimeAllowed(workspaceId)
          var request = URLRequest(url: endpoint, timeoutInterval: 120)
          request.httpMethod = "POST"
          request.cachePolicy = .reloadIgnoringLocalCacheData
          request.setValue("Bearer \(tokenBox.current())", forHTTPHeaderField: "Authorization")
          request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
          request.setValue(sessionId, forHTTPHeaderField: "x-session-id")
          request.setValue("attachment.bin", forHTTPHeaderField: "x-file-name")
          request.setValue("application/octet-stream", forHTTPHeaderField: "x-file-mime-type")
          request.setValue("false", forHTTPHeaderField: "x-file-text-preview")
          request.setValue(String(sealed.count), forHTTPHeaderField: "x-file-size-bytes")
          request.setValue(cipherHash, forHTTPHeaderField: "x-file-sha256")
          let (data, response) = try await urlSession.upload(for: request, from: sealed)
          try Task.checkCancellation()
          try pins.requireRuntimeAllowed(workspaceId)
          guard let http = response as? HTTPURLResponse else {
            throw E2EEAttachmentError("e2ee_attachment_upload_failed", retryable: true)
          }
          if (http.statusCode == 401 || http.statusCode == 403),
             attempt == 0,
             let refreshToken {
            try Task.checkCancellation()
            try pins.requireRuntimeAllowed(workspaceId)
            if let nextToken = await refreshToken(), !nextToken.isEmpty {
              tokenBox.update(nextToken)
              continue
            }
          }
          guard (200..<300).contains(http.statusCode) else {
            let retryable = AutoRefreshClassifier.isRetryableHTTPStatus(http.statusCode)
            throw E2EEAttachmentError("e2ee_attachment_http_\(http.statusCode)", retryable: retryable)
          }
          guard let partId = extractUploadedPartId(from: data) else {
            throw E2EEAttachmentError("e2ee_attachment_invalid_response")
          }
          return partId
        }
        throw E2EEAttachmentError("e2ee_attachment_upload_failed")
      }
    }

    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }

    var plaintextHash = SHA256()
    var parts: [String] = []
    var offset = 0
    var index = 0
    while offset < sizeBytes {
      try Task.checkCancellation()
      let expectedLength = min(chunkBytes, sizeBytes - offset)
      guard let chunk = try handle.read(upToCount: expectedLength),
            chunk.count == expectedLength else {
        throw E2EEAttachmentError("e2ee_attachment_file_changed")
      }
      plaintextHash.update(data: chunk)
      let nonce = try e2eeNonce(index: index)
      let aad = try e2eeAdditionalData(
        workspaceId: workspaceId,
        sessionId: sessionId,
        resourceId: resourceId,
        kind: manifestKind.rawValue,
        sizeBytes: sizeBytes,
        fileName: fileName,
        mimeType: mimeType,
        chunkBytes: chunkBytes,
        index: index
      )
      let sealedBox = try AES.GCM.seal(chunk, using: symmetricKey, nonce: nonce, authenticating: aad)
      var sealed = Data(capacity: sealedBox.ciphertext.count + sealedBox.tag.count)
      sealed.append(sealedBox.ciphertext)
      sealed.append(sealedBox.tag)
      let partId = try await uploader(sealed, index)
      guard isValidPartId(partId) else {
        throw E2EEAttachmentError("e2ee_attachment_invalid_response")
      }
      parts.append(partId)
      offset += expectedLength
      index += 1
    }

    let manifest = RuntimeContract.E2eeAttachmentManifest(
      v: 1,
      key: keyHex,
      resourceId: resourceId,
      kind: manifestKind,
      sizeBytes: sizeBytes,
      fileName: fileName,
      mimeType: mimeType,
      parts: parts
    )
    try validateEncryptedManifest(manifest, chunkBytes: chunkBytes)
    let digest = hexEncode(Data(plaintextHash.finalize()))
    return RuntimeContract.E2eeAttachmentBlobResult(manifest: manifest, sha256: digest)
  }

  /// Streams and authenticates each 4 MiB AES-256-GCM part from Worker HTTP directly to disk.
  static func downloadEncrypted(
    workspaceId: String,
    sessionId: String,
    manifest: RuntimeContract.E2eeAttachmentManifest,
    attachmentToken: String?,
    directory: URL? = nil,
    pins: WorkspaceModePins = .shared,
    chunkBytes: Int = e2eeChunkBytes,
    baseURL: String = BackendEnvironment.worker,
    urlSession: URLSession = e2eeSession,
    refreshToken: (@Sendable () async -> String?)? = nil,
    fetchPart: (@Sendable (_ partId: String, _ expectedBytes: Int) async throws -> Data)? = nil
  ) async throws -> RuntimeContract.E2eeAttachmentBlobResult {
    try pins.requireRuntimeAllowed(workspaceId)
    guard !workspaceId.isEmpty, !sessionId.isEmpty else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_params")
    }
    try validateEncryptedManifest(manifest, chunkBytes: chunkBytes)
    guard let rawKey = hexDecode(manifest.key), rawKey.count == 32 else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_manifest")
    }
    let symmetricKey = SymmetricKey(data: rawKey)

    let fetcher: @Sendable (String, Int) async throws -> Data
    if let fetchPart {
      fetcher = fetchPart
    } else {
      let initialToken: String
      if let attachmentToken, !attachmentToken.isEmpty {
        initialToken = attachmentToken
      } else if let refreshed = await refreshToken?(), !refreshed.isEmpty {
        initialToken = refreshed
      } else {
        throw E2EEAttachmentError("e2ee_attachment_unavailable")
      }
      let tokenBox = AttachmentTokenBox(initialToken)
      fetcher = { partId, expectedBytes in
        let endpoint = try e2eeDownloadURL(
          workspaceId: workspaceId,
          sessionId: sessionId,
          partId: partId,
          kind: manifest.kind,
          baseURL: baseURL
        )
        for attempt in 0...1 {
          try Task.checkCancellation()
          try pins.requireRuntimeAllowed(workspaceId)
          var request = URLRequest(url: endpoint, timeoutInterval: 120)
          request.httpMethod = "GET"
          request.cachePolicy = .reloadIgnoringLocalCacheData
          request.setValue("Bearer \(tokenBox.current())", forHTTPHeaderField: "Authorization")
          let (data, response) = try await urlSession.data(for: request)
          try Task.checkCancellation()
          try pins.requireRuntimeAllowed(workspaceId)
          guard let http = response as? HTTPURLResponse else {
            throw E2EEAttachmentError("e2ee_attachment_download_failed", retryable: true)
          }
          if (http.statusCode == 401 || http.statusCode == 403),
             attempt == 0,
             let refreshToken {
            try Task.checkCancellation()
            try pins.requireRuntimeAllowed(workspaceId)
            if let nextToken = await refreshToken(), !nextToken.isEmpty {
              tokenBox.update(nextToken)
              continue
            }
          }
          guard http.statusCode == 200 else {
            let retryable = AutoRefreshClassifier.isRetryableHTTPStatus(http.statusCode)
            throw E2EEAttachmentError("e2ee_attachment_http_\(http.statusCode)", retryable: retryable)
          }
          guard data.count == expectedBytes else {
            throw E2EEAttachmentError("e2ee_attachment_size_mismatch")
          }
          return data
        }
        throw E2EEAttachmentError("e2ee_attachment_download_failed")
      }
    }

    let targetDir = directory ?? FileManager.default.temporaryDirectory
      .appendingPathComponent("e2ee-attachments", isDirectory: true)
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
    let rawName = (manifest.fileName.replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
    let safeName = rawName.isEmpty || rawName == "." || rawName == ".." ? "attachment" : rawName
    let destination = targetDir.appendingPathComponent(safeName)
    FileManager.default.createFile(atPath: destination.path, contents: nil)

    var handle: FileHandle?
    do {
      handle = try FileHandle(forWritingTo: destination)
      var plaintextHash = SHA256()
      var totalWritten = 0
      for (index, partId) in manifest.parts.enumerated() {
        try Task.checkCancellation()
        let expectedPlaintext = min(chunkBytes, manifest.sizeBytes - index * chunkBytes)
        let expectedCiphertext = expectedPlaintext + 16
        let sealed = try await fetcher(partId, expectedCiphertext)
        guard sealed.count == expectedCiphertext else {
          throw E2EEAttachmentError("e2ee_attachment_size_mismatch")
        }
        let nonce = try e2eeNonce(index: index)
        let aad = try e2eeAdditionalData(
          workspaceId: workspaceId,
          sessionId: sessionId,
          resourceId: manifest.resourceId,
          kind: manifest.kind.rawValue,
          sizeBytes: manifest.sizeBytes,
          fileName: manifest.fileName,
          mimeType: manifest.mimeType,
          chunkBytes: chunkBytes,
          index: index
        )
        let ciphertext = sealed.prefix(expectedPlaintext)
        let tag = sealed.suffix(16)
        let plaintext: Data
        do {
          let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag)
          plaintext = try AES.GCM.open(box, using: symmetricKey, authenticating: aad)
        } catch {
          throw E2EEAttachmentError("e2ee_attachment_decrypt_failed")
        }
        plaintextHash.update(data: plaintext)
        try handle?.write(contentsOf: plaintext)
        totalWritten += plaintext.count
      }
      try handle?.close()
      handle = nil
      guard totalWritten == manifest.sizeBytes else {
        try? FileManager.default.removeItem(at: destination)
        throw E2EEAttachmentError("e2ee_attachment_size_mismatch")
      }
      let digest = hexEncode(Data(plaintextHash.finalize()))
      return RuntimeContract.E2eeAttachmentBlobResult(sha256: digest, localUri: destination.absoluteString)
    } catch {
      try? handle?.close()
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
  }

  /// Decodes a canonical `encryption` manifest dictionary from a session attachment block.
  static func decodeEncryptedManifest(from block: [String: Any]) throws -> RuntimeContract.E2eeAttachmentManifest {
    guard let raw = block["encryption"] as? [String: Any],
          let data = try? JSONSerialization.data(withJSONObject: raw),
          let manifest = try? JSONDecoder().decode(RuntimeContract.E2eeAttachmentManifest.self, from: data) else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_manifest")
    }
    try validateEncryptedManifest(manifest)
    return manifest
  }

  /// Encrypts and uploads a composer attachment batch for an unlocked `.e2ee` workspace,
  /// returning canonical `SessionInputBlock` dictionaries with embedded `encryption` manifests.
  static func uploadEncryptedBatch(
    _ attachments: [[String: Any]],
    workspace: String,
    session: String,
    attachmentToken: String,
    pins: WorkspaceModePins = .shared,
    refreshToken: (@Sendable () async -> String?)? = nil,
    onProgress: @escaping ProgressHandler = { _, _, _ in }
  ) async throws -> [[String: Any]] {
    try pins.requireRuntimeAllowed(workspace)
    guard !attachmentToken.isEmpty else {
      throw E2EEAttachmentError("e2ee_attachment_unavailable")
    }
    guard attachments.count <= 16,
          attachments.filter({ $0["kind"] as? String == "image" }).count <= 8,
          attachments.filter({ $0["kind"] as? String == "file" }).count <= 8 else {
      throw error(String(localized: "native.attachment.error.limit", bundle: .lody))
    }
    var blocks: [[String: Any]] = []
    for attachment in attachments {
      try Task.checkCancellation()
      guard let uri = attachment["uri"] as? String, let url = URL(string: uri), url.isFileURL,
            url.resolvingSymlinksInPath().path.hasPrefix(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path + "/"),
            let name = attachment["name"] as? String, !name.isEmpty,
            var kind = attachment["kind"] as? String, ["image", "file"].contains(kind) else {
        throw error(String(localized: "native.attachment.error.invalid", bundle: .lody))
      }
      let attachmentID = attachment["id"] as? String ?? ""
      onProgress(attachmentID, "preparing", nil)
      if kind == "image", UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true {
        kind = "file"
      }
      let sizeValues = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
      guard sizeValues.isRegularFile == true, let count = sizeValues.fileSize, count > 0, count <= e2eeMaxBytes else {
        throw error(String(localized: "native.attachment.error.empty", bundle: .lody))
      }

      var uploadURL = url
      var tempConvertedURL: URL?
      defer {
        if let tempConvertedURL {
          try? FileManager.default.removeItem(at: tempConvertedURL)
        }
      }

      var preparedFileName = name
      var preparedMimeType = "application/octet-stream"
      var imageWidth: Int?
      var imageHeight: Int?
      var textPreview = false

      if kind == "image" {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
          throw error(String(localized: "native.attachment.error.imageRead", bundle: .lody))
        }
        let mime = (CGImageSourceGetType(source) as String?).flatMap { UTType($0)?.preferredMIMEType } ?? ""
        if e2eeAllowedImageMimeTypes.contains(mime), count <= e2eeMaxImageBytes {
          preparedMimeType = mime
          if UTType(filenameExtension: (name as NSString).pathExtension)?.preferredMIMEType != mime,
             let ext = UTType(mimeType: mime)?.preferredFilenameExtension {
            preparedFileName = (name as NSString).deletingPathExtension + "." + ext
          }
          if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            imageWidth = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
            imageHeight = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
          }
        } else {
          guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceThumbnailMaxPixelSize: 2048,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                ] as CFDictionary),
                let jpeg = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.85) else {
            throw error(String(localized: "native.attachment.error.imageRead", bundle: .lody))
          }
          guard jpeg.count <= e2eeMaxImageBytes else {
            throw error(String(localized: "native.attachment.error.imageTooLarge", bundle: .lody))
          }
          let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("e2ee-img-\(UUID().uuidString).jpg")
          try jpeg.write(to: tmp, options: .atomic)
          tempConvertedURL = tmp
          uploadURL = tmp
          preparedMimeType = "image/jpeg"
          preparedFileName = (name as NSString).deletingPathExtension + ".jpg"
          imageWidth = cgImage.width
          imageHeight = cgImage.height
        }
      } else {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 8192) ?? Data()
        textPreview = !prefix.contains(0) && String(data: prefix, encoding: .utf8) != nil
        preparedMimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
      }

      onProgress(attachmentID, "uploading", 0)
      let uploaded = try await uploadEncrypted(
        workspaceId: workspace,
        sessionId: session,
        localUri: uploadURL.absoluteString,
        kind: kind == "image" ? .image : .file,
        fileName: preparedFileName,
        mimeType: preparedMimeType,
        attachmentToken: attachmentToken,
        pins: pins,
        refreshToken: refreshToken
      )
      guard let manifest = uploaded.manifest, let firstPartId = manifest.parts.first else {
        throw E2EEAttachmentError("e2ee_attachment_invalid_response")
      }
      let manifestDict: [String: Any] = [
        "v": manifest.v,
        "key": manifest.key,
        "resourceId": manifest.resourceId,
        "kind": manifest.kind.rawValue,
        "sizeBytes": manifest.sizeBytes,
        "fileName": manifest.fileName,
        "mimeType": manifest.mimeType,
        "parts": manifest.parts,
      ]
      if kind == "image" {
        var block: [String: Any] = [
          "type": "image",
          "imageId": firstPartId,
          "mimeType": preparedMimeType,
          "fileName": preparedFileName,
          "sizeBytes": manifest.sizeBytes,
          "transport": "r2",
          "encryption": manifestDict,
        ]
        if let imageWidth { block["width"] = imageWidth }
        if let imageHeight { block["height"] = imageHeight }
        blocks.append(block)
      } else {
        blocks.append([
          "type": "file",
          "fileId": firstPartId,
          "fileName": preparedFileName,
          "mimeType": preparedMimeType,
          "sizeBytes": manifest.sizeBytes,
          "sha256": uploaded.sha256 ?? "",
          "textPreview": textPreview,
          "transport": "r2",
          "uploadedAt": Int(Date().timeIntervalSince1970 * 1000),
          "encryption": manifestDict,
        ])
      }
      onProgress(attachmentID, "complete", 100)
    }
    return blocks
  }

  /// Mode-aware remote attachment download:
  /// - `.plaintext`: downloads from `/session-files/` or `/session-images/`.
  /// - `.e2ee`: fails closed unless a valid `encryption` manifest and scoped `attachmentToken`
  ///   are present, then decrypts via `/session-encrypted-files/` or `/session-encrypted-images/`.
  /// - `.unknown`: throws `WorkspaceContentError.blocked`.
  static func downloadForWorkspace(
    workspace: String,
    session: String,
    fileId: String,
    fileName: String,
    sizeBytes: Int?,
    directory: URL,
    image: Bool = false,
    encryption: RuntimeContract.E2eeAttachmentManifest?,
    attachmentToken: String?,
    pins: WorkspaceModePins = .shared,
    chunkBytes: Int = e2eeChunkBytes,
    baseURL: String = BackendEnvironment.worker,
    urlSession: URLSession = e2eeSession,
    refreshToken: (@Sendable () async -> String?)? = nil
  ) async throws -> URL {
    switch pins.mode(workspace) {
    case .plaintext:
      return try await download(
        workspace: workspace,
        session: session,
        fileId: fileId,
        fileName: fileName,
        sizeBytes: sizeBytes,
        directory: directory,
        image: image
      )
    case .e2ee:
      guard let manifest = encryption else {
        throw E2EEAttachmentError("e2ee_attachment_invalid_manifest")
      }
      try validateEncryptedManifest(manifest, chunkBytes: chunkBytes)
      let downloaded = try await downloadEncrypted(
        workspaceId: workspace,
        sessionId: session,
        manifest: manifest,
        attachmentToken: attachmentToken,
        directory: directory,
        pins: pins,
        chunkBytes: chunkBytes,
        baseURL: baseURL,
        urlSession: urlSession,
        refreshToken: refreshToken
      )
      guard let localUri = downloaded.localUri, let url = URL(string: localUri) else {
        throw E2EEAttachmentError("e2ee_attachment_download_failed")
      }
      return url
    case .unknown:
      throw WorkspaceContentError.blocked
    }
  }

  /// Fail-closed in-memory decryption for `.e2ee` images: decrypts into an ephemeral
  /// temporary directory that is immediately deleted on return so plaintext image bytes
  /// never enter Kingfisher disk cache or persistent storage.
  static func downloadEncryptedImage(
    workspace: String,
    session: String,
    manifest: RuntimeContract.E2eeAttachmentManifest?,
    attachmentToken: String?,
    pins: WorkspaceModePins = .shared,
    chunkBytes: Int = e2eeChunkBytes,
    baseURL: String = BackendEnvironment.worker,
    urlSession: URLSession = e2eeSession,
    refreshToken: (@Sendable () async -> String?)? = nil
  ) async throws -> UIImage {
    guard pins.mode(workspace) == .e2ee else {
      throw WorkspaceContentError.blocked
    }
    guard let manifest else {
      throw E2EEAttachmentError("e2ee_attachment_invalid_manifest")
    }
    let tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("e2ee-image-mem-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    let downloaded = try await downloadEncrypted(
      workspaceId: workspace,
      sessionId: session,
      manifest: manifest,
      attachmentToken: attachmentToken,
      directory: tempDir,
      pins: pins,
      chunkBytes: chunkBytes,
      baseURL: baseURL,
      urlSession: urlSession,
      refreshToken: refreshToken
    )
    guard let localUri = downloaded.localUri,
          let fileURL = URL(string: localUri),
          let data = try? Data(contentsOf: fileURL),
          let decoded = UIImage(data: data) else {
      throw E2EEAttachmentError("e2ee_attachment_download_failed")
    }
    return decoded
  }
}
