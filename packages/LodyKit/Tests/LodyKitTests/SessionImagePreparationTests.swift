import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import LodyKit

final class SessionImagePreparationTests: XCTestCase {
  private var tempDir: URL!

  override func setUpWithError() throws {
    tempDir = FileManager.default.temporaryDirectory
      .appendingPathComponent("lody-img-prep-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
  }

  override func tearDownWithError() throws {
    if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
  }

  private func writePNG(width: Int, height: Int, alpha: Bool, name: String) throws -> (URL, Data) {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = !alpha
    let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
      if !alpha {
        UIColor(red: 0.09, green: 0.1, blue: 0.12, alpha: 1).setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
      }
      UIColor(red: 0.25, green: 0.62, blue: 0.95, alpha: alpha ? 0.6 : 1.0).setFill()
      ctx.fill(CGRect(x: 40, y: 40, width: width / 2, height: height / 2))
    }
    let data = try XCTUnwrap(image.pngData())
    let url = tempDir.appendingPathComponent(name)
    try data.write(to: url)
    return (url, data)
  }

  private func makePhotoCGImage(width: Int, height: Int) throws -> CGImage {
    var rgba = [UInt8](repeating: 255, count: width * height * 4)
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    for y in 0..<height {
      let rBase = 40 + (180 * y) / max(1, height)
      let rowOffset = y * width * 4
      for x in 0..<width {
        state = state &* 2_862_933_555_777_941_757 &+ 3_037_000_493
        let noise = Int((state >> 56) & 0x1F) - 16
        let gBase = 50 + (170 * x) / max(1, width)
        let bBase = 90 + ((x + y) & 0x7F)
        let idx = rowOffset + x * 4
        rgba[idx] = UInt8(clamping: rBase + noise)
        rgba[idx + 1] = UInt8(clamping: gBase + noise)
        rgba[idx + 2] = UInt8(clamping: bBase + noise)
      }
    }
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
    return try rgba.withUnsafeMutableBytes { buf in
      guard let ctx = CGContext(
        data: buf.baseAddress,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo.rawValue
      ), let img = ctx.makeImage() else {
        throw SessionAttachments.error("Failed to create synthetic photo")
      }
      return img
    }
  }

  private func writePhotoJPEG(
    width: Int,
    height: Int,
    quality: CGFloat,
    orientation: Int = 1,
    name: String
  ) throws -> (URL, Data) {
    let cgImage = try makePhotoCGImage(width: width, height: height)
    let url = tempDir.appendingPathComponent(name)
    let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
    var props: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
    if orientation != 1 {
      props[kCGImagePropertyOrientation] = orientation
    }
    CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
    XCTAssertTrue(CGImageDestinationFinalize(dest))
    return (url, try Data(contentsOf: url))
  }

  private func writeAnimatedGIF(frames: Int, width: Int, height: Int, name: String) throws -> (URL, Data) {
    let url = tempDir.appendingPathComponent(name)
    let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, frames, nil))
    let gifProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary
    CGImageDestinationSetProperties(dest, gifProps)
    let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.opaque = true
    for i in 0..<frames {
      let img = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
        UIColor(hue: CGFloat(i) / CGFloat(frames), saturation: 0.7, brightness: 0.8, alpha: 1).setFill()
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
      }
      CGImageDestinationAddImage(dest, try XCTUnwrap(img.cgImage), frameProps)
    }
    XCTAssertTrue(CGImageDestinationFinalize(dest))
    return (url, try Data(contentsOf: url))
  }

  func testPNGScreenshotAndTransparentPNGKeepOriginalFileWithoutReadingIntoRAM() throws {
    let (scrURL, scrData) = try writePNG(width: 2880, height: 1800, alpha: false, name: "retina.png")
    let scrOutcome = try SessionImagePreparation.prepare(url: scrURL, fileName: "retina.png")
    guard case .image(let scr) = scrOutcome else { return XCTFail("Expected .image") }
    XCTAssertFalse(scr.isConverted)
    XCTAssertEqual(scr.payload, .originalFile(url: scrURL, sizeBytes: scrData.count))
    XCTAssertEqual(try scr.payload.readData(), scrData)
    XCTAssertEqual(scr.mimeType, .png)
    XCTAssertEqual(scr.dimensions, .init(width: 2880, height: 1800))

    let (alphaURL, alphaData) = try writePNG(width: 1200, height: 900, alpha: true, name: "logo.png")
    let alphaOutcome = try SessionImagePreparation.prepare(url: alphaURL, fileName: "logo.png")
    guard case .image(let logo) = alphaOutcome else { return XCTFail("Expected .image") }
    XCTAssertFalse(logo.isConverted)
    XCTAssertEqual(logo.payload, .originalFile(url: alphaURL, sizeBytes: alphaData.count))
    XCTAssertEqual(logo.mimeType, .png)
  }

  func testLongScrollingJPEGScreenshotIsNeverDownscaledOrReencoded() throws {
    // Use JPEG (a photo candidate MIME) > 256 KiB and > 2048px so this actually exercises `!isLong`.
    let (url, data) = try writePhotoJPEG(width: 1000, height: 3200, quality: 0.92, name: "long.jpg")
    XCTAssertGreaterThan(data.count, 256 * 1024)
    XCTAssertLessThanOrEqual(data.count, SessionImagePreparation.maxImageBytes)

    let outcome = try SessionImagePreparation.prepare(url: url, fileName: "long.jpg")
    guard case .image(let prepared) = outcome else { return XCTFail("Expected .image") }
    XCTAssertFalse(prepared.isConverted)
    XCTAssertEqual(prepared.payload, .originalFile(url: url, sizeBytes: data.count))
    XCTAssertEqual(prepared.dimensions, .init(width: 1000, height: 3200))
  }

  func testAnimatedGIFPreservesAllFramesWithoutFlattening() throws {
    let (url, data) = try writeAnimatedGIF(frames: 4, width: 320, height: 240, name: "anim.gif")
    let outcome = try SessionImagePreparation.prepare(url: url, fileName: "anim.gif")
    guard case .image(let prepared) = outcome else { return XCTFail("Expected .image") }
    XCTAssertFalse(prepared.isConverted)
    XCTAssertEqual(prepared.mimeType, .gif)
    let source = try XCTUnwrap(CGImageSourceCreateWithData(try prepared.payload.readData() as CFData, nil))
    XCTAssertEqual(CGImageSourceGetCount(source), 4)
    XCTAssertEqual(prepared.sizeBytes, data.count)
  }

  func testHighResPhotoCompressesWithEXIFOrientationAndSmallPhotoSkipsCompression() throws {
    // Landscape pixels (3600x2700) with EXIF orientation 6 (90° CW) -> upright portrait 1536x2048.
    let (rotURL, rotData) = try writePhotoJPEG(width: 3600, height: 2700, quality: 0.90, orientation: 6, name: "portrait.jpg")
    XCTAssertGreaterThan(rotData.count, 256 * 1024)

    let compressedOutcome = try SessionImagePreparation.prepare(url: rotURL, fileName: "portrait.jpg")
    guard case .image(let compressed) = compressedOutcome else { return XCTFail("Expected .image") }
    XCTAssertTrue(compressed.isConverted)
    XCTAssertEqual(compressed.mimeType, .jpeg)
    XCTAssertEqual(compressed.dimensions, .init(width: 1536, height: 2048))
    XCTAssertLessThanOrEqual(Double(compressed.sizeBytes), Double(rotData.count) * 0.85)

    // Small JPEG (<= 256 KiB and <= 2048px) skips re-encoding.
    let (smallURL, smallData) = try writePhotoJPEG(width: 400, height: 300, quality: 0.80, name: "small.jpg")
    XCTAssertLessThanOrEqual(smallData.count, 256 * 1024)
    let smallOutcome = try SessionImagePreparation.prepare(url: smallURL, fileName: "small.jpg")
    guard case .image(let kept) = smallOutcome else { return XCTFail("Expected .image") }
    XCTAssertFalse(kept.isConverted)
    XCTAssertEqual(kept.payload, .originalFile(url: smallURL, sizeBytes: smallData.count))
  }

  func testOversizedScreenshotFallsBackToFileAndDiagnosticsPreservesAllFallbackReasons() throws {
    let (baseURL, baseData) = try writePNG(width: 1200, height: 800, alpha: false, name: "big.png")
    var padded = baseData
    padded.append(Data(repeating: 0, count: SessionImagePreparation.maxImageBytes + 1024 - baseData.count))
    try padded.write(to: baseURL)

    let outcome = try SessionImagePreparation.prepare(url: baseURL, fileName: "big.png")
    XCTAssertEqual(outcome, .fallbackToFile(.screenshotTooLarge))

    // Every FallbackReason must survive DiagnosticsStore's metadata allowlist.
    let store = DiagnosticsStore(
      directory: tempDir.appendingPathComponent("diag", isDirectory: true),
      process: .app
    )
    for reason in SessionImagePreparation.FallbackReason.allCases {
      store.record("attachment", "image_fallback_file", fields: ["reason": reason.rawValue])
    }
    store.flush()
    let exportURL = try store.export(since: 3600)
    defer { try? FileManager.default.removeItem(at: exportURL) }
    let exportedText = try String(contentsOf: exportURL, encoding: .utf8)
    for reason in SessionImagePreparation.FallbackReason.allCases {
      XCTAssertTrue(
        exportedText.contains("\"reason\":\"\(reason.rawValue)\"") ||
          exportedText.contains("\"reason\" : \"\(reason.rawValue)\""),
        "DiagnosticsStore dropped fallback reason \(reason.rawValue)"
      )
    }
  }
}
