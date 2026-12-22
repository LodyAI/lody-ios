import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Conservative client-side image preparation shared by plaintext and encrypted
/// iOS attachment uploads:
/// - PNG, WebP, transparent images, long screenshots (`>= 3:1`), and animated
///   images (GIF, animated WebP, APNG, multi-frame assets) are NEVER downscaled
///   or lossy-encoded (Apple ImageIO has no native lossless WebP encoder). Valid
///   originals (`<= 5 MiB`, allowlisted MIME) stay untouched via `.originalFile`;
///   oversized or non-allowlisted inputs return `.fallbackToFile` so original
///   bytes, frames, alpha, and pixels are preserved intact.
/// - Ordinary opaque non-long photos (`jpeg`, `heic`, `heif`, `avif`, `bmp`,
///   `tiff`) are moderately compressed (`<= 2048px`, `JPEG q=0.82`) unless
///   already small (`<= 256 KiB` & `<= 2048px`) or compression saves `< 15%`
///   on a valid original.
enum SessionImagePreparation {
  static let maxImageBytes = 5 * 1024 * 1024
  private static let skipCompressBytes = 256 * 1024
  private static let maxInputBytes = 50 * 1024 * 1024
  private static let photoMaxSide = 2048
  private static let longAspectRatio = 3.0
  private static let minSaving = 0.15
  private static let photoQuality: CGFloat = 0.82
  private static let rescueQualities: [CGFloat] = [0.72, 0.62]

  private static let photoCandidateMimes: Set<String> = [
    "image/jpeg", "image/heic", "image/heif", "image/avif", "image/bmp", "image/tiff",
  ]

  enum AllowedMime: String, CaseIterable, Equatable, Sendable {
    case png = "image/png"
    case jpeg = "image/jpeg"
    case webp = "image/webp"
    case gif = "image/gif"

    var fileExtension: String {
      switch self {
      case .png: return "png"
      case .jpeg: return "jpg"
      case .webp: return "webp"
      case .gif: return "gif"
      }
    }

    func matches(pathExtension ext: String) -> Bool {
      let lower = ext.lowercased()
      if self == .jpeg { return lower == "jpg" || lower == "jpeg" }
      return lower == fileExtension
    }
  }

  struct PixelSize: Equatable, Sendable {
    let width: Int
    let height: Int

    init?(width: Int?, height: Int?) {
      guard let width, let height, width > 0, height > 0 else { return nil }
      self.width = width
      self.height = height
    }
  }

  enum Payload: Equatable, Sendable {
    case originalFile(url: URL, sizeBytes: Int)
    case encoded(Data)

    var sizeBytes: Int {
      switch self {
      case .originalFile(_, let sizeBytes): return sizeBytes
      case .encoded(let data): return data.count
      }
    }

    var isConverted: Bool {
      if case .encoded = self { return true }
      return false
    }

    func readData() throws -> Data {
      switch self {
      case .originalFile(let url, _): return try Data(contentsOf: url)
      case .encoded(let data): return data
      }
    }
  }

  struct PreparedImage: Equatable, Sendable {
    let payload: Payload
    let fileName: String
    let mimeType: AllowedMime
    let sourceMimeType: String
    let dimensions: PixelSize?

    var sizeBytes: Int { payload.sizeBytes }
    var isConverted: Bool { payload.isConverted }

    func withFileURL<T>(_ body: (URL) async throws -> T) async throws -> T {
      switch payload {
      case .originalFile(let url, _):
        return try await body(url)
      case .encoded(let data):
        let tmp = FileManager.default.temporaryDirectory
          .appendingPathComponent("lody-img-\(UUID().uuidString).\(mimeType.fileExtension)")
        try data.write(to: tmp, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tmp) }
        return try await body(tmp)
      }
    }
  }

  enum FallbackReason: String, CaseIterable, Equatable, Sendable {
    case animatedTooLarge = "animated_too_large"
    case screenshotTooLarge = "screenshot_too_large"
    case photoExceedsLimit = "photo_exceeds_limit"
    case originalExceedsLimit = "original_exceeds_limit"
    case unsupportedType = "unsupported_type"
    case unreadableDimensions = "unreadable_dimensions"
  }

  enum Outcome: Equatable, Sendable {
    case image(PreparedImage)
    case fallbackToFile(FallbackReason)
  }

  static func prepare(url: URL, fileName: String) throws -> Outcome {
    let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    guard values.isRegularFile == true, let count = values.fileSize, count > 0 else {
      throw SessionAttachments.error(String(localized: "native.attachment.error.empty", bundle: .lody))
    }

    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
      throw SessionAttachments.error(String(localized: "native.attachment.error.imageRead", bundle: .lody))
    }

    let mime = ((CGImageSourceGetType(source) as String?).flatMap { UTType($0)?.preferredMIMEType } ?? "")
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let allowedMime = AllowedMime(rawValue: mime)
    let originalValid = allowedMime != nil && count <= maxImageBytes

    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let rawWidth = (props?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
    let rawHeight = (props?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
    let orientation = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
    let swapped = orientation >= 5 && orientation <= 8
    let dimensions = PixelSize(
      width: swapped ? rawHeight : rawWidth,
      height: swapped ? rawWidth : rawHeight
    )
    let hasAlpha = (props?[kCGImagePropertyHasAlpha] as? Bool) == true && mime != "image/jpeg"
    let frameCount = CGImageSourceGetCount(source)
    let isAnimated = mime == "image/gif" || frameCount > 1

    func keepOriginalOutcome() -> Outcome? {
      guard originalValid, let allowedMime else { return nil }
      return .image(PreparedImage(
        payload: .originalFile(url: url, sizeBytes: count),
        fileName: normalizedFileName(fileName, forMime: allowedMime),
        mimeType: allowedMime,
        sourceMimeType: mime,
        dimensions: dimensions
      ))
    }

    if isAnimated {
      if let kept = keepOriginalOutcome() { return kept }
      return .fallbackToFile(allowedMime != nil ? .animatedTooLarge : .unsupportedType)
    }

    guard let dimensions else {
      if let kept = keepOriginalOutcome() { return kept }
      return .fallbackToFile(.unreadableDimensions)
    }

    let longSide = max(dimensions.width, dimensions.height)
    let shortSide = max(1, min(dimensions.width, dimensions.height))
    let isLong = Double(longSide) / Double(shortSide) >= longAspectRatio
    let isPhotoCandidate = !isLong && !hasAlpha && photoCandidateMimes.contains(mime)

    if !isPhotoCandidate {
      if let kept = keepOriginalOutcome() { return kept }
      return .fallbackToFile(allowedMime != nil ? .screenshotTooLarge : .unsupportedType)
    }

    if count > maxInputBytes {
      return .fallbackToFile(.originalExceedsLimit)
    }

    if count <= skipCompressBytes && longSide <= photoMaxSide, let kept = keepOriginalOutcome() {
      return kept
    }

    guard let compressed = compressPhoto(source: source, maxSide: min(photoMaxSide, longSide)) else {
      if let kept = keepOriginalOutcome() { return kept }
      return .fallbackToFile(.photoExceedsLimit)
    }

    // Keep valid originals unless compression saves at least 15%.
    if originalValid && Double(compressed.bytes.count) > Double(count) * (1.0 - minSaving),
       let kept = keepOriginalOutcome() {
      return kept
    }

    return .image(PreparedImage(
      payload: .encoded(compressed.bytes),
      fileName: normalizedFileName(fileName, forMime: .jpeg),
      mimeType: .jpeg,
      sourceMimeType: mime,
      dimensions: compressed.dimensions
    ))
  }

  private static func compressPhoto(
    source: CGImageSource,
    maxSide: Int
  ) -> (bytes: Data, dimensions: PixelSize)? {
    func encodeJPEG(side: Int, quality: CGFloat) -> (bytes: Data, dimensions: PixelSize)? {
      guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: side,
        kCGImageSourceCreateThumbnailWithTransform: true,
      ] as CFDictionary),
        let dimensions = PixelSize(width: cgImage.width, height: cgImage.height),
        let jpeg = UIImage(cgImage: cgImage).jpegData(compressionQuality: quality),
        !jpeg.isEmpty
      else {
        return nil
      }
      return (jpeg, dimensions)
    }

    // Phase 1: quality ladder at target size.
    for quality in [photoQuality] + rescueQualities {
      if let candidate = encodeJPEG(side: maxSide, quality: quality),
         candidate.bytes.count <= maxImageBytes {
        return candidate
      }
    }

    // Phase 2: monotonic downscale at minimum rescue quality.
    let minQuality = rescueQualities.last ?? photoQuality
    var side = maxSide
    while side >= 64 {
      let nextSide = Int(Double(side) * 0.85)
      if nextSide >= side || nextSide < 64 { break }
      side = nextSide
      if let candidate = encodeJPEG(side: side, quality: minQuality),
         candidate.bytes.count <= maxImageBytes {
        return candidate
      }
    }
    return nil
  }

  private static func normalizedFileName(_ fileName: String, forMime mime: AllowedMime) -> String {
    let currentExt = (fileName as NSString).pathExtension
    if mime.matches(pathExtension: currentExt) { return fileName }
    let base = (fileName as NSString).deletingPathExtension
    return (base.isEmpty ? "image" : base) + "." + mime.fileExtension
  }
}
