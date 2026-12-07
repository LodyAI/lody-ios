import Foundation
import ImageIO
import UIKit

enum AuthKeychain { static func read() throws -> String? { "synthetic-test-token" } }

final class UploadRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var storedRequests: [URLRequest] = []
  private var storedFailPart = false
  private var storedImageParts: [(String, Data)] = []
  private var storedProgress: [(String, String, Int?)] = []
  private var storedBytes: [Int64] = []
  var progress: [(String, String, Int?)] {
    lock.lock(); defer { lock.unlock() }; return storedProgress
  }
  var bytes: [Int64] {
    lock.lock(); defer { lock.unlock() }; return storedBytes
  }
  func record(_ id: String, _ phase: String, _ percent: Int?) {
    lock.lock(); defer { lock.unlock() }; storedProgress.append((id, phase, percent))
  }
  func recordBytes(_ sent: Int64) {
    lock.lock(); defer { lock.unlock() }; storedBytes.append(sent)
  }
  var requests: [URLRequest] {
    get { lock.lock(); defer { lock.unlock() }; return storedRequests }
    set { lock.lock(); storedRequests = newValue; lock.unlock() }
  }
  var imageParts: [(String, Data)] {
    get { lock.lock(); defer { lock.unlock() }; return storedImageParts }
    set { lock.lock(); storedImageParts = newValue; lock.unlock() }
  }
  var failPart: Bool {
    get { lock.lock(); defer { lock.unlock() }; return storedFailPart }
    set { lock.lock(); storedFailPart = newValue; lock.unlock() }
  }
}

final class UploadProtocol: URLProtocol {
  private static let recorder = UploadRecorder()
  static var requests: [URLRequest] {
    get { recorder.requests }
    set { recorder.requests = newValue }
  }
  static var failPart: Bool {
    get { recorder.failPart }
    set { recorder.failPart = newValue }
  }
  static var imageParts: [(String, Data)] {
    get { recorder.imageParts }
    set { recorder.imageParts = newValue }
  }
  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "api.lody.ai" }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.requests.append(request)
    assert(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-test-token")
    if request.url!.path.hasPrefix("/diagnostics/") {
      let status: Int
      let body: String
      switch request.url!.lastPathComponent {
      case "bad-request":
        status = 400; body = #"{"error":"private-server-message"}"#
      case "nested-code":
        status = 400; body = #"{"code":"private-token","error":{"code":"BAD_REQUEST","message":"private-server-message"}}"#
      case "message-code":
        status = 400; body = #"{"error":{"message":"Bad request"}}"#
      case "empty":
        status = 400; body = ""
      case "oversized":
        status = 400; body = String(repeating: "x", count: 65537)
      case "array":
        status = 400; body = "[]"
      case "too-large":
        status = 413; body = "{}"
      case "format":
        status = 415; body = "{}"
      case "unknown":
        status = 409; body = #"{"error":"private-server-message"}"#
      case "unauthorized":
        status = 401; body = #"{"error":"Unauthorized","message":"private-server-message"}"#
      case "quota":
        status = 403; body = #"{"error":{"code":"STORAGE_QUOTA_EXCEEDED","message":"private-server-message"}}"#
      case "rate":
        status = 429; body = #"{"code":"rate_limited","error":"private-server-message"}"#
      case "private":
        status = 403; body = #"{"code":"private-token","error":"private-server-message"}"#
      case "html":
        status = 502; body = "<html>private-server-message</html>"
      case "malformed":
        status = 200; body = "private-server-message"
      case "timeout", "cancelled":
        let code = request.url!.lastPathComponent == "timeout" ? NSURLErrorTimedOut : NSURLErrorCancelled
        client?.urlProtocol(self, didFailWithError: NSError(domain: NSURLErrorDomain, code: code,
          userInfo: [NSLocalizedDescriptionKey: "private-network-description", NSURLErrorFailingURLErrorKey: URL(string: "https://private-url/?token=private-token")!]))
        return
      default: fatalError("Unknown diagnostic fixture")
      }
      client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
        headerFields: ["Content-Type": request.url!.lastPathComponent == "html" ? "text/html; charset=utf-8" : "application/json",
          "CF-Ray": "0123456789abcdef-SJC", "X-Request-ID": "12345678-1234-1234-1234-123456789abc"])!, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(body.utf8))
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    if request.httpMethod == "GET" {
      let status: Int
      switch request.url!.lastPathComponent {
      case "missing": status = 404
      case "failed": status = 503
      default: status = 200
      }
      client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
        headerFields: ["Content-Length": "3"])!, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data("hi!".utf8))
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    var uploaded = request.httpBody ?? Data()
    if let stream = request.httpBodyStream {
      stream.open(); defer { stream.close() }
      var buffer = [UInt8](repeating: 0, count: 65536)
      while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        uploaded.append(contentsOf: buffer.prefix(count))
      }
    }
    let path = request.url!.path
    var body: [String: Any] = [:]
    var status = 200
    if path.contains("session-images") {
      assert(request.value(forHTTPHeaderField: "Content-Type")!.contains("multipart/form-data"))
      assert(uploaded.range(of: Data("name=\"sessionId\"\r\n\r\ns1\r\n".utf8)) != nil)
      assert(uploaded.range(of: Data("name=\"file\"".utf8)) != nil)
      assert(uploaded.count > 100)
      // Mirror the server: the declared part type must match the image's magic bytes.
      let header = uploaded.range(of: Data("Content-Type: ".utf8), options: .backwards)!
      let end = uploaded.range(of: Data("\r\n\r\n".utf8), in: header.upperBound..<uploaded.endIndex)!
      let declared = String(decoding: uploaded[header.upperBound..<end.lowerBound], as: UTF8.self)
      let magic = ["image/png": [0x89, 0x50, 0x4e, 0x47], "image/jpeg": [0xff, 0xd8, 0xff], "image/gif": [0x47, 0x49, 0x46], "image/webp": [0x52, 0x49, 0x46, 0x46]]
      let content = uploaded[end.upperBound...]
      if let prefix = magic[declared], content.starts(with: prefix.map(UInt8.init)) {
        Self.imageParts.append((declared, uploaded))
      } else {
        status = 400; body = ["success": false, "error": "Image content does not match mime type"]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
        client?.urlProtocolDidFinishLoading(self)
        return
      }
      body = ["image": ["type": "image", "imageId": "image1", "mimeType": "image/png", "fileName": "photo.png", "sizeBytes": 100]]
    } else if path.hasSuffix("/create") {
      assert(request.value(forHTTPHeaderField: "x-file-sha256")!.count == 64)
      body = ["uploadId": "upload1", "fileId": "file1"]
    } else if path.contains("/part/") {
      assert(request.httpMethod == "PUT")
      assert(request.value(forHTTPHeaderField: "x-file-id") == "file1")
      assert(uploaded.count == Int(request.value(forHTTPHeaderField: "x-file-part-size-bytes")!))
      assert(uploaded.allSatisfy { $0 == 65 })
      status = Self.failPart ? 503 : 200
      body = ["etag": "etag-" + path.components(separatedBy: "/").last!]
    } else if path.hasSuffix("/abort") {
      assert(request.httpMethod == "DELETE")
    } else {
      if path.hasSuffix("/complete") {
        let value = try! JSONSerialization.jsonObject(with: uploaded) as! [String: Any]
        let parts = value["parts"] as! [[String: Any]]
        assert(parts.count == 2 && parts[1]["partNumber"] as? Int == 2 && parts[1]["etag"] as? String == "etag-2")
      } else { assert(uploaded == Data("hi!".utf8)) }
      body = ["file": ["type": "file", "fileId": "file1", "fileName": "test.txt", "mimeType": "text/plain", "sizeBytes": 3, "sha256": "abc", "textPreview": true, "transport": "r2", "uploadedAt": 1]]
    }
    client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: body))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

@main struct Check {
  static func main() async throws {
    let pinDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: pinDirectory) }
    let pins = WorkspaceModePins(file: pinDirectory.appendingPathComponent("pins.json"))
    try pins.observe("encrypted", mode: .e2ee)
    for blocked in ["encrypted", "unknown"] {
      do { _ = try await SessionAttachments.upload([], workspace: blocked, session: "s1", pins: pins); preconditionFailure("Blocked attachment upload") }
      catch WorkspaceContentError.blocked { }
    }
    try pins.observe("w1", mode: .plaintext)
    print("PASS: attachment upload rejects encrypted/unknown workspaces before reading credentials or bytes")
    let original = SessionAttachments.imageDownloadURL(workspace: "ws", session: "source", imageId: "img1")
    assert(original.absoluteString == "https://api.lody.ai/api/workspaces/ws/session-images/source/img1")
    assert(!original.path.contains("thumbnail"), "Full image download must not use the thumbnail route")
    let thumb = SessionAttachments.imageThumbnailURL(workspace: "ws", session: "source", imageId: "img1", width: 768)
    assert(thumb.path.hasSuffix("/session-images/source/img1/thumbnail"))
    assert(thumb.query == "width=768&fit=scale-down&quality=85")
    assert(thumb != original, "Lightbox preview must not reuse the thumbnail URL")
    URLProtocol.registerClass(UploadProtocol.self)
    try DiagnosticsStore.shared.clear()
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("test.txt")
    try Data("hi!".utf8).write(to: file)
    let abandonedDirectory: URL
    do {
      let batch = AttachmentDownloadBatch(root: root)
      abandonedDirectory = batch.makeDirectory()
      try FileManager.default.createDirectory(at: abandonedDirectory, withIntermediateDirectories: true)
      try Data("downloaded".utf8).write(to: abandonedDirectory.appendingPathComponent("attachment.txt"))
    }
    assert(!FileManager.default.fileExists(atPath: abandonedDirectory.path),
      "A failed edit preparation must remove every downloaded attachment directory")
    var handedOffBatch: AttachmentDownloadBatch? = AttachmentDownloadBatch(root: root)
    let handedOffDirectory = handedOffBatch!.makeDirectory()
    try FileManager.default.createDirectory(at: handedOffDirectory, withIntermediateDirectories: true)
    handedOffBatch?.handOff()
    handedOffBatch = nil
    assert(FileManager.default.fileExists(atPath: handedOffDirectory.path),
      "A successful edit preparation must retain files handed to the composer")
    try FileManager.default.removeItem(at: handedOffDirectory)
    func attachment(_ url: URL, _ kind: String = "file") -> [String: Any] {
      ["id": url.lastPathComponent, "uri": url.absoluteString, "name": url.lastPathComponent, "kind": kind]
    }
    let smallProgress = UploadRecorder()
    let small = try await SessionAttachments.upload([attachment(file)], workspace: "w1", session: "s1", pins: pins, onProgress: smallProgress.record)
    assert(smallProgress.progress.first?.1 == "preparing" && smallProgress.progress.last?.1 == "complete")
    assert(smallProgress.progress.allSatisfy { $0.0 == "test.txt" })
    assert(small[0]["fileId"] as? String == "file1")
    assert(UploadProtocol.requests.last!.value(forHTTPHeaderField: "x-file-sha256") == "c0ddd62c7717180e7ffb8a15bb9674d3ec92592e0b7ac7d1d5289836b4553be2")
    let image = root.appendingPathComponent("photo.png")
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 10, height: 10))
    try renderer.pngData { context in UIColor.blue.setFill(); context.fill(CGRect(x: 0, y: 0, width: 10, height: 10)) }.write(to: image)
    let imageProgress = UploadRecorder()
    let images = try await SessionAttachments.upload([attachment(image, "image")], workspace: "w1", session: "s1", pins: pins, onProgress: imageProgress.record)
    assert(imageProgress.progress.contains { $0.1 == "uploading" && $0.2 == 0 })
    assert(imageProgress.progress.last?.0 == "photo.png" && imageProgress.progress.last?.1 == "complete")
    assert(images[0]["imageId"] as? String == "image1")
    // An edited Photos screenshot keeps its `.PNG` name while `.current` renders JPEG data.
    let edited = root.appendingPathComponent("IMG_9744.PNG")
    let jpegBytes = UIImage(contentsOfFile: image.path)!.jpegData(compressionQuality: 0.9)!
    try jpegBytes.write(to: edited)
    _ = try await SessionAttachments.upload([attachment(edited, "image")], workspace: "w1", session: "s1", pins: pins)
    let editedPart = UploadProtocol.imageParts.last!
    assert(editedPart.0 == "image/jpeg", "Declare the image type from its bytes, not its file extension")
    assert(editedPart.1.range(of: Data("filename=\"IMG_9744.jpeg\"".utf8)) != nil, "Rename to match the uploaded type")
    assert(editedPart.1.range(of: jpegBytes) != nil, "A supported image whose name lies must upload unchanged, not re-encoded")
    let tiff = root.appendingPathComponent("converted.tiff")
    let destination = CGImageDestinationCreateWithURL(tiff as CFURL, "public.tiff" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, UIImage(contentsOfFile: image.path)!.cgImage!, nil)
    assert(CGImageDestinationFinalize(destination))
    _ = try await SessionAttachments.upload([attachment(tiff, "image")], workspace: "w1", session: "s1", pins: pins)
    let disguised = root.appendingPathComponent("disguised.png")
    try FileManager.default.copyItem(at: tiff, to: disguised)
    _ = try await SessionAttachments.upload([attachment(disguised, "image")], workspace: "w1", session: "s1", pins: pins)
    assert(UploadProtocol.imageParts.last!.0 == "image/jpeg", "Unsupported content behind an image extension converts to JPEG")
    assert(UploadProtocol.imageParts.last!.1.range(of: Data("filename=\"disguised.jpg\"".utf8)) != nil)
    let video = root.appendingPathComponent("IMG_3933.mov")
    try Data("hi!".utf8).write(to: video)
    UploadProtocol.requests = []
    let videos = try await SessionAttachments.upload([attachment(video, "image")], workspace: "w1", session: "s1", pins: pins)
    assert(videos[0]["fileId"] as? String == "file1")
    assert(UploadProtocol.requests.contains { $0.url!.path.contains("session-files") })
    assert(!UploadProtocol.requests.contains { $0.url!.path.contains("session-images") })
    try Data(repeating: 65, count: 16 * 1024 * 1024 + 1).write(to: file)
    UploadProtocol.requests = []
    let multipartProgress = UploadRecorder()
    _ = try await SessionAttachments.upload([attachment(file)], workspace: "w1", session: "s1", pins: pins, onProgress: multipartProgress.record)
    let percentages = multipartProgress.progress.compactMap { $0.2 }
    assert(percentages == percentages.sorted() && percentages.first == 0 && percentages.last == 100,
      "Multipart progress must accumulate across parts without resetting")
    assert(multipartProgress.progress.last?.1 == "complete")
    assert(UploadProtocol.requests.map { $0.url!.lastPathComponent } == ["create", "1", "2", "complete"])
    assert(UploadProtocol.requests[2].value(forHTTPHeaderField: "x-file-part-size-bytes") == "1")
    UploadProtocol.failPart = true
    let failedProgress = UploadRecorder()
    do {
      _ = try await SessionAttachments.upload([attachment(file)], workspace: "w1", session: "s1", pins: pins, onProgress: failedProgress.record)
      fatalError("Failed upload must not produce an attachment")
    } catch { assert(UploadProtocol.requests.last!.url!.lastPathComponent == "abort") }
    assert(!failedProgress.progress.contains { $0.1 == "complete" }, "A failed upload must never report completion")
    func diagnostics() throws -> (String, [[String: Any]]) {
      // Reopen the real on-disk store, then use the same export as Settings.
      DiagnosticsStore.shared.flush()
      let restored = DiagnosticsStore(directory: DiagnosticsStore.shared.directory, process: .app)
      let file = try restored.export(since: 900)
      defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
      let text = try String(contentsOf: file, encoding: .utf8)
      let records = try text.split(separator: "\n").filter { $0.hasPrefix("{") }.map {
        try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
      }
      return (text, records)
    }
    let (_, multipartEvents) = try diagnostics()
    let failedPart = multipartEvents.last { $0["event"] as? String == "http_failed" }!
    let failedPartFields = failedPart["fields"] as! [String: String]
    assert(failedPartFields["stage"] == "multipart_part" && failedPartFields["httpStatus"] == "503")
    assert(multipartEvents.contains {
      let fields = $0["fields"] as? [String: String]
      return $0["event"] as? String == "request_succeeded" && fields?["stage"] == "multipart_abort" && fields?["attempt"] == failedPartFields["attempt"]
    }, "Cleanup must not hide the failed part, and must share its attempt identifier")
    let httpFailures: [(String, Int, String?)] = [("bad-request", 400, nil), ("unauthorized", 401, "unauthorized"), ("quota", 403, "storage_quota_exceeded"),
                                               ("nested-code", 400, "bad_request"), ("message-code", 400, "bad_request"), ("empty", 400, nil), ("oversized", 400, nil), ("array", 400, nil), ("too-large", 413, nil), ("format", 415, nil), ("unknown", 409, nil), ("rate", 429, "rate_limited"), ("private", 403, nil), ("html", 502, nil), ("malformed", 200, nil)]
    for (fixture, status, serverCode) in httpFailures {
      let attempt = UUID()
      do {
        _ = try await SessionAttachments.request("https://api.lody.ai/diagnostics/\(fixture)", token: "synthetic-test-token",
          stage: "image_upload", attempt: attempt, headers: ["x-file-name": "private-filename"])
        fatalError("Failed requests must still reject the upload")
      } catch {
        let message = error.localizedDescription
        assert(!message.contains("private-server-message"), "Raw server text must never reach the alert")
        if fixture == "bad-request" {
          assert(message.contains("400") && !message.contains("quota"), "HTTP 400 must explain an invalid upload request, not suggest quota exhaustion")
        }
        let categories = ["bad-request": "uploadInvalid", "unauthorized": "uploadSignIn", "quota": "storageQuota", "too-large": "uploadTooLarge",
          "format": "uploadFormat", "unknown": "upload", "rate": "rateLimited", "private": "uploadPermission", "html": "uploadService"]
        if let category = categories[fixture] {
          assert(message.hasPrefix(String(localized: String.LocalizationValue("native.attachment.error." + category), bundle: .lody)),
            "The alert must classify the response, with a specific storage-quota code taking precedence over HTTP 403")
          assert(message.contains("HTTP \(status)"), "HTTP failures retain their status for support")
        }
      }
      let (_, records) = try diagnostics()
      let events = records.filter { ($0["fields"] as? [String: String])?["attempt"] == attempt.uuidString }
      assert(events.count == 2 && events.first?["event"] as? String == "request_started")
      assert(events.last?["event"] as? String == (fixture == "malformed" ? "invalid_response" : "http_failed"))
      let fields = events.last!["fields"] as! [String: String]
      assert(fields["stage"] == "image_upload" && fields["httpStatus"] == String(status))
      assert(fields["serverCode"] == serverCode && fields["networkCode"] == nil)
      assert(fields["requestBytes"] == "0" && fields["responseBytes"].flatMap(Int.init) != nil)
      assert(fields["elapsedMs"].flatMap(Int.init).map { $0 >= 0 } == true)
      assert(fields["responseType"] == (fixture == "html" ? "html" : "json"))
      assert(fields["cfRay"] == "0123456789abcdef-SJC")
      assert(fields["requestId"] == "12345678-1234-1234-1234-123456789abc")
      if fixture != "malformed" {
        let bodyStates = ["empty": "empty", "oversized": "too_large", "array": "json_other", "html": "invalid_json"]
        assert(fields["responseBody"] == (bodyStates[fixture] ?? "json_object"))
        let unknownCode = ["bad-request", "unknown", "private"].contains(fixture)
        var codeState = "missing"
        if unknownCode { codeState = "unrecognized" }
        if serverCode != nil { codeState = "recognized" }
        assert(fields["serverCodeState"] == codeState)
        if unknownCode {
          assert(fields["serverErrorFingerprint"]?.count == 16, "Unknown errors remain correlatable without exporting their text")
        }
        if ["bad-request", "unknown"].contains(fixture) { assert(fields["serverErrorFingerprint"] == "127616598055cd1f") }
        if ["empty", "oversized"].contains(fixture) { assert(fields["serverErrorFingerprint"] == nil) }
      }
    }
    for (fixture, code) in [("timeout", NSURLErrorTimedOut), ("cancelled", NSURLErrorCancelled)] {
      let attempt = UUID()
      do {
        _ = try await SessionAttachments.request("https://api.lody.ai/diagnostics/\(fixture)", token: "synthetic-test-token",
          stage: "file_upload", attempt: attempt, headers: [:], body: Data("private-file-contents".utf8), onProgress: { _, _ in })
        fatalError("Network failures must still reject the upload")
      } catch let error as NSError {
        assert(error.domain == NSURLErrorDomain && error.code == code, "Preserve transport and cancellation identity")
        let category = fixture == "timeout" ? "timeout" : "cancelled"
        assert(error.localizedDescription == String(localized: String.LocalizationValue("native.attachment.error." + category), bundle: .lody))
        assert(!error.localizedDescription.contains("private-"), "Transport alerts must not reveal raw network descriptions or URLs")
      }
      let (_, records) = try diagnostics()
      let event = records.last { ($0["fields"] as? [String: String])?["attempt"] == attempt.uuidString }!
      let fields = event["fields"] as! [String: String]
      assert(event["event"] as? String == "transport_failed" && fields["networkCode"] == String(code))
      assert(fields["stage"] == "file_upload" && fields["httpStatus"] == nil)
    }
    let (diagnosticText, finalRecords) = try diagnostics()
    let prepared = finalRecords.first { $0["event"] as? String == "image_prepared" }?["fields"] as? [String: String]
    assert(prepared?["sourceType"] == "image/png" && prepared?["uploadType"] == "image/png")
    assert(prepared?["converted"] == "false")
    let imageBytes = try Data(contentsOf: image).count
    assert(prepared?["sourceBytes"] == String(imageBytes) && prepared?["imageBytes"] == String(imageBytes))
    assert(prepared?["session"]?.count == 16 && prepared?["attempt"] != nil)
    let converted = finalRecords.last { $0["event"] as? String == "image_prepared" }?["fields"] as? [String: String]
    assert(converted?["converted"] == "true" && converted?["sourceType"] == "other" && converted?["uploadType"] == "image/jpeg")
    let convertedBytes = Int(converted?["imageBytes"] ?? "") ?? 0
    assert(convertedBytes > 0 && convertedBytes <= 5 * 1024 * 1024)
    assert(converted?["attempt"] != prepared?["attempt"])
    for secret in ["synthetic-test-token", "private-token", "private-server-message", "private-filename", "private-url", "private-network-description", "private-file-contents", "api.lody.ai", "upload1", "test.txt"] {
      assert(!diagnosticText.contains(secret), "Export must exclude credentials, raw errors, URLs, upload IDs, filenames and attachment contents")
    }
    print("PASS: exported upload diagnostics distinguish HTTP, quota, transport and invalid-response failures without private data")
    let before = UploadProtocol.requests.count
    do {
      _ = try await SessionAttachments.upload([attachment(URL(fileURLWithPath: "/etc/passwd"))], workspace: "w1", session: "s1", pins: pins)
      fatalError("Must reject files outside picker storage")
    } catch { assert(UploadProtocol.requests.count == before) }
    let downloadDirectory = root.appendingPathComponent("download")
    let downloaded = try await SessionAttachments.download(workspace: "w /1", session: "source", fileId: "f /1",
      fileName: "../../report.txt", sizeBytes: 3, directory: downloadDirectory)
    assert(downloaded == downloadDirectory.appendingPathComponent("report.txt"))
    let downloadedBytes = try Data(contentsOf: downloaded)
    assert(downloadedBytes == Data("hi!".utf8))
    assert(UploadProtocol.requests.last!.url!.absoluteString == "https://api.lody.ai/api/workspaces/w%20%2F1/session-files/source/f%20%2F1")
    for (id, size) in [("missing", 3), ("failed", 3), ("incomplete", 4)] {
      let failedDirectory = root.appendingPathComponent(id)
      do {
        _ = try await SessionAttachments.download(workspace: "w1", session: "s1", fileId: id,
          fileName: "report.txt", sizeBytes: size, directory: failedDirectory)
        fatalError("Failed or incomplete downloads must not become previews")
      } catch { assert(!FileManager.default.fileExists(atPath: failedDirectory.path)) }
    }
    let requestCount = UploadProtocol.requests.count
    do {
      _ = try await SessionAttachments.download(workspace: "w1", session: "s1", fileId: "huge",
        fileName: "movie.mp4", sizeBytes: 100 * 1024 * 1024 + 1, directory: root.appendingPathComponent("huge"))
      fatalError("Reject oversized downloads before requesting them")
    } catch { assert(UploadProtocol.requests.count == requestCount) }
    guard let endpoint = ProcessInfo.processInfo.environment["LODY_UPLOAD_TEST_URL"], endpoint.hasPrefix("http://127.0.0.1:") else {
      fatalError("Run with the loopback progress-server.py fixture")
    }
    let transportProgress = UploadRecorder()
    let body = Data(repeating: 65, count: 8 * 1024 * 1024)
    _ = try await SessionAttachments.request(endpoint, token: "synthetic-test-token", stage: "file_upload", attempt: UUID(), headers: [:], body: body) { sent, total in
      assert(total == body.count)
      transportProgress.recordBytes(sent)
    }
    let sent = transportProgress.bytes
    assert(sent.first == 0 && sent.last == Int64(body.count))
    assert(sent.contains { $0 > 0 && $0 < body.count }, "Must observe actual URLSession byte callbacks before completion")
    assert(sent == sent.sorted(), "Upload bytes must progress monotonically")
    print("PASS: real loopback URLSession callbacks, image/file phases, cumulative multipart progress and failed-upload cleanup")
    print("PASS: native image/file upload and disk download, authorization, safe filenames, failed/incomplete responses and size limits")

    // Streaming CryptoKit AES-256-GCM encrypted attachment round-trip, tamper detection, and fail-closed mode gates.
    let e2eeSource = root.appendingPathComponent("e2ee-payload.bin")
    let chunkSize = 64 * 1024
    var sourceBytes = Data(capacity: chunkSize * 2 + 12345)
    for idx in 0..<(chunkSize * 2 + 12345) {
      sourceBytes.append(UInt8(truncatingIfNeeded: idx &* 31 &+ 7))
    }
    try sourceBytes.write(to: e2eeSource)

    // Unknown workspaces must fail closed before reading bytes.
    do {
      _ = try await SessionAttachments.uploadEncrypted(
        workspaceId: "unknown",
        sessionId: "s1",
        localUri: e2eeSource.absoluteString,
        kind: .file,
        fileName: "e2ee-payload.bin",
        mimeType: "application/octet-stream",
        attachmentToken: nil,
        pins: pins,
        chunkBytes: chunkSize,
        uploadPart: { _, _ in preconditionFailure("Unknown workspace must not upload") }
      )
      preconditionFailure("Unknown workspace must be blocked for E2EE attachment upload")
    } catch WorkspaceContentError.blocked { }

    final class EncryptedBlobStore: @unchecked Sendable {
      private let lock = NSLock()
      private var blobs: [String: Data] = [:]
      func put(_ id: String, _ data: Data) { lock.withLock { blobs[id] = data } }
      func get(_ id: String) -> Data? { lock.withLock { blobs[id] } }
      func tamper(_ id: String) {
        lock.withLock {
          if var d = blobs[id], !d.isEmpty {
            d[0] ^= 0xff
            blobs[id] = d
          }
        }
      }
      var count: Int { lock.withLock { blobs.count } }
    }
    let blobStore = EncryptedBlobStore()
    let uploaded = try await SessionAttachments.uploadEncrypted(
      workspaceId: "encrypted",
      sessionId: "s-e2ee",
      localUri: e2eeSource.absoluteString,
      kind: .file,
      fileName: "e2ee-payload.bin",
      mimeType: "application/octet-stream",
      attachmentToken: nil,
      pins: pins,
      chunkBytes: chunkSize,
      uploadPart: { sealed, index in
        let partId = "part_\(index)"
        blobStore.put(partId, sealed)
        return partId
      }
    )
    let manifest = uploaded.manifest!
    precondition(manifest.v == 1 && manifest.parts == ["part_0", "part_1", "part_2"])
    precondition(manifest.sizeBytes == sourceBytes.count)
    precondition(blobStore.count == 3)
    precondition(blobStore.get("part_0")!.count == chunkSize + 16)
    precondition(blobStore.get("part_2")!.count == 12345 + 16)

    let downloadDir = root.appendingPathComponent("e2ee-download")
    let e2eeDownloaded = try await SessionAttachments.downloadEncrypted(
      workspaceId: "encrypted",
      sessionId: "s-e2ee",
      manifest: manifest,
      attachmentToken: nil,
      directory: downloadDir,
      pins: pins,
      chunkBytes: chunkSize,
      fetchPart: { partId, _ in blobStore.get(partId)! }
    )
    let restoredURL = URL(string: e2eeDownloaded.localUri!)!
    let restoredBytes = try Data(contentsOf: restoredURL)
    precondition(restoredBytes == sourceBytes, "Decrypted attachment must match original bytes")
    precondition(e2eeDownloaded.sha256 == uploaded.sha256, "Decrypted SHA-256 must match upload SHA-256")

    // Wrong AAD (different sessionId) must fail authentication and clean up partial file.
    let badSessionDir = root.appendingPathComponent("e2ee-bad-session")
    do {
      _ = try await SessionAttachments.downloadEncrypted(
        workspaceId: "encrypted",
        sessionId: "s-other",
        manifest: manifest,
        attachmentToken: nil,
        directory: badSessionDir,
        pins: pins,
        chunkBytes: chunkSize,
        fetchPart: { partId, _ in blobStore.get(partId)! }
      )
      preconditionFailure("Wrong sessionId AAD must fail decryption")
    } catch let err as SessionAttachments.E2EEAttachmentError {
      precondition(err.code == "e2ee_attachment_decrypt_failed")
      precondition(!FileManager.default.fileExists(atPath: badSessionDir.appendingPathComponent("e2ee-payload.bin").path))
    }

    // Tampered ciphertext must fail authentication and clean up partial file.
    blobStore.tamper("part_1")
    let tamperDir = root.appendingPathComponent("e2ee-tamper")
    do {
      _ = try await SessionAttachments.downloadEncrypted(
        workspaceId: "encrypted",
        sessionId: "s-e2ee",
        manifest: manifest,
        attachmentToken: nil,
        directory: tamperDir,
        pins: pins,
        chunkBytes: chunkSize,
        fetchPart: { partId, _ in blobStore.get(partId)! }
      )
      preconditionFailure("Tampered ciphertext must fail decryption")
    } catch let err as SessionAttachments.E2EEAttachmentError {
      precondition(err.code == "e2ee_attachment_decrypt_failed")
      precondition(!FileManager.default.fileExists(atPath: tamperDir.appendingPathComponent("e2ee-payload.bin").path))
    }
    print("PASS: streaming CryptoKit AES-256-GCM encrypted attachment round-trip, AAD/tamper rejection, and mode gating")

    // Default HTTP transport test for uploadEncrypted & downloadEncrypted via URLProtocol:
    // verifies Bearer <attachmentToken> auth (no BetterAuth, no x-attachment-token),
    // mandatory opaque upload headers, missing-token fail-closed, and multi-chunk round-trip.
    final class E2EEAttachmentHTTPProtocol: URLProtocol {
      private static let lock = NSLock()
      nonisolated(unsafe) static var uploadRequests: [(request: URLRequest, body: Data)] = []
      nonisolated(unsafe) static var downloadRequests: [URLRequest] = []
      nonisolated(unsafe) static var parts: [String: Data] = [:]
      nonisolated(unsafe) static var nextPart = 0
      nonisolated(unsafe) static var requiredBearer: String?

      static func reset() {
        lock.withLock {
          uploadRequests.removeAll()
          downloadRequests.removeAll()
          parts.removeAll()
          nextPart = 0
          requiredBearer = nil
        }
      }

      override class func canInit(with request: URLRequest) -> Bool { true }
      override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

      override func startLoading() {
        let url = request.url!
        let method = request.httpMethod ?? "GET"
        let expectedAuth = Self.lock.withLock { Self.requiredBearer }
        if let expectedAuth, request.value(forHTTPHeaderField: "Authorization") != "Bearer \(expectedAuth)" {
          let response = HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
          client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
          client?.urlProtocolDidFinishLoading(self)
          return
        }
        if method == "POST", url.path.hasSuffix("/upload") {
          var body = request.httpBody ?? Data()
          if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var buf = [UInt8](repeating: 0, count: 65536)
            while stream.hasBytesAvailable {
              let n = stream.read(&buf, maxLength: buf.count)
              if n > 0 { body.append(buf, count: n) } else { break }
            }
            stream.close()
          }
          let partId = Self.lock.withLock { () -> String in
            Self.uploadRequests.append((request, body))
            let id = "http_part_\(Self.nextPart)"
            Self.nextPart += 1
            Self.parts[id] = body
            return id
          }
          let responseData = try! JSONSerialization.data(withJSONObject: ["fileId": partId])
          let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
          client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
          client?.urlProtocol(self, didLoad: responseData)
          client?.urlProtocolDidFinishLoading(self)
          return
        }
        if method == "GET" {
          let partId = url.lastPathComponent
          let blob = Self.lock.withLock { () -> Data? in
            Self.downloadRequests.append(request)
            return Self.parts[partId]
          }
          if let blob {
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/octet-stream"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: blob)
            client?.urlProtocolDidFinishLoading(self)
          } else {
            let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocolDidFinishLoading(self)
          }
          return
        }
        let response = HTTPURLResponse(url: url, statusCode: 405, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
      }

      override func stopLoading() {}
    }

    E2EEAttachmentHTTPProtocol.reset()
    let e2eeHTTPConfig = URLSessionConfiguration.ephemeral
    e2eeHTTPConfig.protocolClasses = [E2EEAttachmentHTTPProtocol.self]
    let e2eeHTTPURLSession = URLSession(configuration: e2eeHTTPConfig)
    let loopbackWorker = "http://127.0.0.1:8787"

    // Missing/empty attachmentToken must fail closed with e2ee_attachment_unavailable (never fall back to BetterAuth).
    for emptyToken in [nil as String?, ""] {
      do {
        _ = try await SessionAttachments.uploadEncrypted(
          workspaceId: "encrypted",
          sessionId: "s-http",
          localUri: e2eeSource.absoluteString,
          kind: .file,
          fileName: "secret-report.txt",
          mimeType: "text/plain",
          attachmentToken: emptyToken,
          pins: pins,
          chunkBytes: chunkSize,
          baseURL: loopbackWorker,
          urlSession: e2eeHTTPURLSession
        )
        preconditionFailure("Missing attachmentToken must fail closed on uploadEncrypted")
      } catch let err as SessionAttachments.E2EEAttachmentError {
        precondition(err.code == "e2ee_attachment_unavailable")
      }
    }

    let secretFile = root.appendingPathComponent("secret-http.txt")
    var secretData = Data()
    let secretMarker = "TOP_SECRET_E2EE_ATTACHMENT_PLAINTEXT_MARKER"
    while secretData.count < chunkSize + 4096 {
      secretData.append(Data((secretMarker + "\n").utf8))
    }
    try secretData.write(to: secretFile)

    let scopedAttachmentToken = "e2ee-scoped-attachment-jwt-xyz"
    let httpUploaded = try await SessionAttachments.uploadEncrypted(
      workspaceId: "encrypted",
      sessionId: "s-http",
      localUri: secretFile.absoluteString,
      kind: .file,
      fileName: "secret-http.txt",
      mimeType: "text/plain",
      attachmentToken: scopedAttachmentToken,
      pins: pins,
      chunkBytes: chunkSize,
      baseURL: loopbackWorker,
      urlSession: e2eeHTTPURLSession
    )
    let httpManifest = httpUploaded.manifest!
    precondition(httpManifest.parts == ["http_part_0", "http_part_1"])
    precondition(E2EEAttachmentHTTPProtocol.uploadRequests.count == 2)
    for (req, body) in E2EEAttachmentHTTPProtocol.uploadRequests {
      precondition(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(scopedAttachmentToken)", "Must use Bearer <attachmentToken>")
      precondition(req.value(forHTTPHeaderField: "x-attachment-token") == nil, "Must not send x-attachment-token")
      precondition(req.value(forHTTPHeaderField: "x-file-name") == "attachment.bin", "Must send opaque x-file-name")
      precondition(req.value(forHTTPHeaderField: "x-file-mime-type") == "application/octet-stream", "Must send opaque x-file-mime-type")
      precondition(req.value(forHTTPHeaderField: "x-file-text-preview") == "false", "Must send opaque x-file-text-preview")
      precondition(req.value(forHTTPHeaderField: "x-session-id") == "s-http")
      precondition(req.value(forHTTPHeaderField: "x-file-size-bytes") == String(body.count))
      precondition(req.value(forHTTPHeaderField: "x-file-sha256")?.count == 64)
      precondition(req.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
      precondition(!String(decoding: body, as: UTF8.self).contains(secretMarker), "Ciphertext blob must never leak plaintext")
    }

    // Missing/empty attachmentToken must fail closed on downloadEncrypted as well.
    do {
      _ = try await SessionAttachments.downloadEncrypted(
        workspaceId: "encrypted",
        sessionId: "s-http",
        manifest: httpManifest,
        attachmentToken: "",
        directory: root.appendingPathComponent("e2ee-http-empty-token"),
        pins: pins,
        chunkBytes: chunkSize,
        baseURL: loopbackWorker,
        urlSession: e2eeHTTPURLSession
      )
      preconditionFailure("Empty attachmentToken must fail closed on downloadEncrypted")
    } catch let err as SessionAttachments.E2EEAttachmentError {
      precondition(err.code == "e2ee_attachment_unavailable")
    }

    // Multi-chunk HTTP download round-trip using Bearer <attachmentToken>.
    let httpDownloadDir = root.appendingPathComponent("e2ee-http-download")
    let httpDownloaded = try await SessionAttachments.downloadEncrypted(
      workspaceId: "encrypted",
      sessionId: "s-http",
      manifest: httpManifest,
      attachmentToken: scopedAttachmentToken,
      directory: httpDownloadDir,
      pins: pins,
      chunkBytes: chunkSize,
      baseURL: loopbackWorker,
      urlSession: e2eeHTTPURLSession
    )
    precondition(E2EEAttachmentHTTPProtocol.downloadRequests.count == 2)
    for req in E2EEAttachmentHTTPProtocol.downloadRequests {
      precondition(req.value(forHTTPHeaderField: "Authorization") == "Bearer \(scopedAttachmentToken)")
      precondition(req.value(forHTTPHeaderField: "x-attachment-token") == nil)
    }
    let httpRestored = try Data(contentsOf: URL(string: httpDownloaded.localUri!)!)
    precondition(httpRestored == secretData, "HTTP multi-chunk round-trip must restore exact plaintext")
    precondition(httpDownloaded.sha256 == httpUploaded.sha256)
    print("PASS: encrypted attachment HTTP Bearer <attachmentToken> auth, opaque headers, fail-closed missing token, and multi-chunk round-trip")

    // Mode-aware downloadForWorkspace:
    // 1. .plaintext hits /session-files/
    let plainModeDir = root.appendingPathComponent("mode-plain-download")
    let plainModeURL = try await SessionAttachments.downloadForWorkspace(
      workspace: "w1",
      session: "source",
      fileId: "f1",
      fileName: "report.txt",
      sizeBytes: 3,
      directory: plainModeDir,
      encryption: nil,
      attachmentToken: nil,
      pins: pins
    )
    let plainModeBytes = try Data(contentsOf: plainModeURL)
    precondition(plainModeBytes == Data("hi!".utf8))
    precondition(UploadProtocol.requests.last!.url!.path.contains("/session-files/"))

    // 2. .e2ee hits /session-encrypted-files/ + Bearer <token> and decrypts exact plaintext
    let prevDownloadCount = E2EEAttachmentHTTPProtocol.downloadRequests.count
    let e2eeModeDir = root.appendingPathComponent("mode-e2ee-download")
    let e2eeModeURL = try await SessionAttachments.downloadForWorkspace(
      workspace: "encrypted",
      session: "s-http",
      fileId: httpManifest.parts[0],
      fileName: "secret-http.txt",
      sizeBytes: httpManifest.sizeBytes,
      directory: e2eeModeDir,
      encryption: httpManifest,
      attachmentToken: scopedAttachmentToken,
      pins: pins,
      chunkBytes: chunkSize,
      baseURL: loopbackWorker,
      urlSession: e2eeHTTPURLSession
    )
    let e2eeModeBytes = try Data(contentsOf: e2eeModeURL)
    precondition(e2eeModeBytes == secretData)
    precondition(E2EEAttachmentHTTPProtocol.downloadRequests.count == prevDownloadCount + 2)
    let latestE2EEReq = E2EEAttachmentHTTPProtocol.downloadRequests.last!
    precondition(latestE2EEReq.url!.path.contains("/session-encrypted-files/"))
    precondition(latestE2EEReq.value(forHTTPHeaderField: "Authorization") == "Bearer \(scopedAttachmentToken)")

    // 3. .e2ee fails closed if manifest or token is missing (never hits plaintext /session-files/)
    let plainCountBeforeFail = UploadProtocol.requests.count
    do {
      _ = try await SessionAttachments.downloadForWorkspace(
        workspace: "encrypted",
        session: "s-http",
        fileId: "part_0",
        fileName: "secret-http.txt",
        sizeBytes: 100,
        directory: root.appendingPathComponent("mode-e2ee-no-manifest"),
        encryption: nil,
        attachmentToken: scopedAttachmentToken,
        pins: pins
      )
      preconditionFailure("Missing encryption manifest in .e2ee must fail closed")
    } catch let err as SessionAttachments.E2EEAttachmentError {
      precondition(err.code == "e2ee_attachment_invalid_manifest")
    }
    do {
      _ = try await SessionAttachments.downloadForWorkspace(
        workspace: "encrypted",
        session: "s-http",
        fileId: httpManifest.parts[0],
        fileName: "secret-http.txt",
        sizeBytes: httpManifest.sizeBytes,
        directory: root.appendingPathComponent("mode-e2ee-no-token"),
        encryption: httpManifest,
        attachmentToken: nil,
        pins: pins,
        chunkBytes: chunkSize
      )
      preconditionFailure("Missing attachmentToken in .e2ee must fail closed")
    } catch let err as SessionAttachments.E2EEAttachmentError {
      precondition(err.code == "e2ee_attachment_unavailable")
    }
    precondition(UploadProtocol.requests.count == plainCountBeforeFail, ".e2ee failure must never fall back to plaintext /session-files/")

    // 4. .unknown fails closed with WorkspaceContentError.blocked
    do {
      _ = try await SessionAttachments.downloadForWorkspace(
        workspace: "unknown",
        session: "s-http",
        fileId: "part_0",
        fileName: "report.txt",
        sizeBytes: 3,
        directory: root.appendingPathComponent("mode-unknown"),
        encryption: nil,
        attachmentToken: nil,
        pins: pins
      )
      preconditionFailure(".unknown workspace must throw WorkspaceContentError.blocked")
    } catch WorkspaceContentError.blocked { }
    precondition(UploadProtocol.requests.count == plainCountBeforeFail)
    print("PASS: mode-aware downloadForWorkspace routes .plaintext vs .e2ee and fails closed on missing manifest, missing token, or .unknown")

    // 5. On-demand attachmentToken refresh when expired/nil and single retry on HTTP 401.
    E2EEAttachmentHTTPProtocol.requiredBearer = scopedAttachmentToken
    defer { E2EEAttachmentHTTPProtocol.requiredBearer = nil }
    final class RefreshCounter: @unchecked Sendable {
      private let lock = NSLock()
      private var _count = 0
      func increment() -> Int { lock.withLock { _count += 1; return _count } }
      var count: Int { lock.withLock { _count } }
    }
    let expiredRefreshCounter = RefreshCounter()
    let refreshedUpload = try await SessionAttachments.uploadEncrypted(
      workspaceId: "encrypted",
      sessionId: "s-http",
      localUri: secretFile.absoluteString,
      kind: .file,
      fileName: "refreshed.txt",
      mimeType: "text/plain",
      attachmentToken: nil,
      pins: pins,
      chunkBytes: chunkSize,
      baseURL: loopbackWorker,
      urlSession: e2eeHTTPURLSession,
      refreshToken: {
        _ = expiredRefreshCounter.increment()
        return scopedAttachmentToken
      }
    )
    precondition(expiredRefreshCounter.count == 1, "nil/expired token must trigger on-demand refresh once")
    let refreshedManifest = refreshedUpload.manifest!

    let retry401UploadCounter = RefreshCounter()
    let retry401Upload = try await SessionAttachments.uploadEncrypted(
      workspaceId: "encrypted",
      sessionId: "s-http",
      localUri: secretFile.absoluteString,
      kind: .file,
      fileName: "retry-401.txt",
      mimeType: "text/plain",
      attachmentToken: "stale-expired-token",
      pins: pins,
      chunkBytes: chunkSize,
      baseURL: loopbackWorker,
      urlSession: e2eeHTTPURLSession,
      refreshToken: {
        _ = retry401UploadCounter.increment()
        return scopedAttachmentToken
      }
    )
    precondition(retry401UploadCounter.count == 1, "HTTP 401 on upload must refresh token once and succeed")
    precondition(retry401Upload.manifest?.parts.count == 2)

    let retry401DownloadCounter = RefreshCounter()
    let retry401DownloadDir = root.appendingPathComponent("retry-401-download")
    let retry401Download = try await SessionAttachments.downloadEncrypted(
      workspaceId: "encrypted",
      sessionId: "s-http",
      manifest: refreshedManifest,
      attachmentToken: "stale-expired-token",
      directory: retry401DownloadDir,
      pins: pins,
      chunkBytes: chunkSize,
      baseURL: loopbackWorker,
      urlSession: e2eeHTTPURLSession,
      refreshToken: {
        _ = retry401DownloadCounter.increment()
        return scopedAttachmentToken
      }
    )
    precondition(retry401DownloadCounter.count == 1, "HTTP 401 on download must refresh token once and succeed")
    let retry401Bytes = try Data(contentsOf: URL(string: retry401Download.localUri!)!)
    precondition(retry401Bytes == secretData)

    // Persistent 401 even after refresh must fail closed after at most 1 refresh attempt (never loops).
    let persistent401Counter = RefreshCounter()
    do {
      _ = try await SessionAttachments.downloadEncrypted(
        workspaceId: "encrypted",
        sessionId: "s-http",
        manifest: refreshedManifest,
        attachmentToken: "stale-token-1",
        directory: root.appendingPathComponent("retry-401-fail"),
        pins: pins,
        chunkBytes: chunkSize,
        baseURL: loopbackWorker,
        urlSession: e2eeHTTPURLSession,
        refreshToken: {
          _ = persistent401Counter.increment()
          return "still-invalid-token"
        }
      )
      preconditionFailure("Persistent 401 after single refresh must fail closed")
    } catch let err as SessionAttachments.E2EEAttachmentError {
      precondition(err.code == "e2ee_attachment_http_401")
      precondition(persistent401Counter.count == 1, "Must attempt token refresh at most once per 401 failure")
    }
    print("PASS: encrypted attachment on-demand token refresh and bounded single retry on HTTP 401")
  }
}
