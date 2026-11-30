import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox

/// H.264 in Annex B (start-code delimited NAL units, as Android's MediaCodec and so scrcpy send it),
/// turned into what VideoToolbox takes: parameter sets for the format, length-prefixed NAL units per frame.
enum AnnexB {
    /// NAL units without their start codes.
    static func units(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        let n = bytes.count
        var starts: [(code: Int, body: Int)] = []
        var i = 0
        while i + 2 < n {
            if bytes[i] == 0, bytes[i + 1] == 0 {
                if bytes[i + 2] == 1 { starts.append((i, i + 3)); i += 3; continue }
                if i + 3 < n, bytes[i + 2] == 0, bytes[i + 3] == 1 { starts.append((i, i + 4)); i += 4; continue }
            }
            i += 1
        }
        guard !starts.isEmpty else { return n > 0 ? [data] : [] }
        var out: [Data] = []
        for (k, s) in starts.enumerated() {
            let end = k + 1 < starts.count ? starts[k + 1].code : n
            if end > s.body { out.append(Data(bytes[s.body..<end])) }
        }
        return out
    }

    static func type(_ nal: Data) -> UInt8 { nal.first.map { $0 & 0x1F } ?? 0 }

    static let sps: UInt8 = 7, pps: UInt8 = 8, aud: UInt8 = 9, idr: UInt8 = 5

    /// The last SPS and PPS in a config packet.
    static func parameterSets(_ data: Data) -> (sps: Data, pps: Data)? {
        let u = units(data)
        guard let s = u.last(where: { type($0) == sps }), let p = u.last(where: { type($0) == pps }) else { return nil }
        return (s, p)
    }

    /// Frame NAL units with 4-byte big-endian lengths in place of start codes. Parameter sets and access
    /// unit delimiters are left out: the format description carries the former.
    static func avcc(_ data: Data) -> Data {
        var out = Data()
        for nal in units(data) where ![sps, pps, aud].contains(type(nal)) {
            let n = UInt32(nal.count)
            out.append(contentsOf: [UInt8(n >> 24), UInt8(n >> 16 & 0xFF), UInt8(n >> 8 & 0xFF), UInt8(n & 0xFF)])
            out.append(nal)
        }
        return out
    }
}

/// Hardware H.264 decoding into IOSurface-backed BGRA pixel buffers, which a layer can show as they are.
/// Not thread safe: one serial queue owns it (the stream's).
final class H264Decoder {
    private var format: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private var parameterSets: (sps: Data, pps: Data)?
    /// Frames before the first key frame after a (re)configure can't be decoded; they are skipped.
    private var waitingForKeyFrame = true
    private(set) var decodedFrames = 0
    private(set) var failedFrames = 0

    deinit { invalidate() }

    func invalidate() {
        if let session { VTDecompressionSessionInvalidate(session) }
        session = nil
        format = nil
    }

    /// New SPS and PPS from a config packet. Returns false when they can't make a format.
    @discardableResult
    func configure(_ config: Data) -> Bool {
        guard let ps = AnnexB.parameterSets(config) else { return false }
        if let old = parameterSets, old.sps == ps.sps, old.pps == ps.pps, session != nil { return true }
        parameterSets = ps
        guard let fmt = Self.makeFormat(sps: ps.sps, pps: ps.pps) else { return false }
        if let session, VTDecompressionSessionCanAcceptFormatDescription(session, formatDescription: fmt) {
            format = fmt
        } else {
            invalidate()
            format = fmt
            session = Self.makeSession(fmt)
        }
        waitingForKeyFrame = true
        return session != nil
    }

    /// The decoded picture, or nil when the frame was skipped or failed. Synchronous: the caller's queue
    /// is the backpressure.
    func decode(_ packet: Data, keyFrame: Bool, pts: UInt64?) -> CVPixelBuffer? {
        guard let session, let format else { return nil }
        if waitingForKeyFrame && !keyFrame { return nil }
        let avcc = AnnexB.avcc(packet)
        guard !avcc.isEmpty, let sample = Self.makeSample(avcc, format: format, pts: pts) else { failedFrames += 1; return nil }
        let box = DecodeBox()
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, _, image, _, _ in
            if status == noErr, let image { box.image = image }
        }
        guard status == noErr, let image = box.image else {
            failedFrames += 1
            // A broken reference chain: wait for the next key frame rather than show garbage.
            waitingForKeyFrame = true
            return nil
        }
        waitingForKeyFrame = false
        decodedFrames += 1
        return image
    }

    private final class DecodeBox: @unchecked Sendable { var image: CVPixelBuffer? }

    static func makeFormat(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        var fmt: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { (s: UnsafeRawBufferPointer) -> OSStatus in
            pps.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> OSStatus in
                guard let sb = s.bindMemory(to: UInt8.self).baseAddress, let pb = p.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                let pointers = [sb, pb]
                let sizes = [sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2, parameterSetPointers: pointers,
                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &fmt)
            }
        }
        return status == noErr ? fmt : nil
    }

    private static func makeSession(_ fmt: CMVideoFormatDescription) -> VTDecompressionSession? {
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey: [String: Any](),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]
        let spec: [CFString: Any] = [kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder: true]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(allocator: kCFAllocatorDefault, formatDescription: fmt,
                                                  decoderSpecification: spec as CFDictionary,
                                                  imageBufferAttributes: attrs as CFDictionary,
                                                  outputCallback: nil, decompressionSessionOut: &session)
        guard status == noErr, let session else { return nil }
        VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return session
    }

    private static func makeSample(_ avcc: Data, format: CMVideoFormatDescription, pts: UInt64?) -> CMSampleBuffer? {
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: avcc.count,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
                                                 dataLength: avcc.count, flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == kCMBlockBufferNoErr, let block else { return nil }
        let copied = avcc.withUnsafeBytes { raw -> OSStatus in
            guard let base = raw.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(with: base, blockBuffer: block, offsetIntoDestination: 0, dataLength: avcc.count)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: pts.map { CMTime(value: CMTimeValue($0), timescale: 1_000_000) } ?? .invalid,
                                        decodeTimeStamp: .invalid)
        var size = avcc.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: format,
                                        sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }
}
