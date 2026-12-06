import CoreMedia
import UIKit

/// Private gateway packets: `LAVC` H.264 video frames or `LODY` JPEG stills.
@MainActor final class SimulatorStreamDecoder {
  enum Output { case image(UIImage), frame(CMSampleBuffer) }
  enum Failure: Error { case codec, malformed }
  struct Packet { let sequence: UInt32; let output: Output?; let size: CGSize? }

  private static let videoMagic: UInt32 = 0x4C41_5643, imageMagic: UInt32 = 0x4C4F_4459
  private var format: CMVideoFormatDescription?
  private var lastSequence: UInt32 = 0

  func reset() { format = nil; lastSequence = 0 }
  func awaitKeyFrame() { format = nil }

  func handle(_ data: Data, h264: Bool) throws -> Packet {
    let count = data.count
    guard count >= 9, count <= 16 * 1024 * 1024 + 8 else { throw Failure.malformed }
    return try data.withUnsafeBytes { raw in
      let u32 = { (o: Int) in UInt32(raw[o]) << 24 | UInt32(raw[o + 1]) << 16 | UInt32(raw[o + 2]) << 8 | UInt32(raw[o + 3]) }
      let seq = u32(4)
      switch u32(0) {
      case Self.videoMagic:
        guard h264, count >= 12, seq > lastSequence else { throw Failure.codec }
        let tag = raw[8], key = tag == 2, descLen = Int(raw[9]) << 8 | Int(raw[10])
        guard (tag == 2 || tag == 3), descLen <= 4096, key ? descLen >= 7 : descLen == 0, 11 + descLen < count else { throw Failure.codec }
        lastSequence = seq
        if key {
          guard let next = Self.format(avcC: UnsafeRawBufferPointer(rebasing: raw[11..<(11 + descLen)])) else { throw Failure.codec }
          format = next
        }
        guard let format else { return Packet(sequence: seq, output: nil, size: nil) }
        let dim = CMVideoFormatDescriptionGetDimensions(format)
        let sample = Self.sample(UnsafeRawBufferPointer(rebasing: raw[(11 + descLen)..<count]), format: format)
        return Packet(sequence: seq, output: sample.map(Output.frame), size: CGSize(width: Int(dim.width), height: Int(dim.height)))
      case Self.imageMagic:
        guard !h264 else { throw Failure.codec }
        guard seq > 0, let image = UIImage(data: data.dropFirst(8)), let cg = image.cgImage else { throw Failure.malformed }
        return Packet(sequence: seq, output: .image(image), size: CGSize(width: cg.width, height: cg.height))
      default: throw Failure.malformed
      }
    }
  }

  private static func format(avcC raw: UnsafeRawBufferPointer) -> CMVideoFormatDescription? {
    guard raw.count > 7, raw[0] == 1, let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return nil }
    var cursor = 6, ptrs: [UnsafePointer<UInt8>] = [], sizes: [Int] = []
    func readSets(_ n: Int) -> Bool {
      for _ in 0..<n {
        guard cursor + 2 <= raw.count else { return false }
        let len = Int(raw[cursor]) << 8 | Int(raw[cursor + 1]); cursor += 2
        guard len > 0, cursor + len <= raw.count else { return false }
        ptrs.append(base + cursor); sizes.append(len); cursor += len
      }
      return true
    }
    guard readSets(Int(raw[5] & 0x1F)), !ptrs.isEmpty, cursor < raw.count else { return nil }
    let pps = Int(raw[cursor]); cursor += 1
    guard readSets(pps), ptrs.count >= 2 else { return nil }
    var fmt: CMVideoFormatDescription?
    let st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
      allocator: kCFAllocatorDefault, parameterSetCount: ptrs.count, parameterSetPointers: ptrs,
      parameterSetSizes: sizes, nalUnitHeaderLength: Int32(raw[4] & 0x03) + 1, formatDescriptionOut: &fmt)
    return st == noErr ? fmt : nil
  }

  private static func sample(_ payload: UnsafeRawBufferPointer, format: CMVideoFormatDescription) -> CMSampleBuffer? {
    guard let base = payload.baseAddress, !payload.isEmpty else { return nil }
    var block: CMBlockBuffer?, sample: CMSampleBuffer?, size = payload.count
    guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: size,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0, dataLength: size,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr, let block,
          CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: size) == noErr,
          CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1,
            sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return nil }
    if let arr = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true), CFArrayGetCount(arr) > 0 {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                           Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    return sample
  }
}
