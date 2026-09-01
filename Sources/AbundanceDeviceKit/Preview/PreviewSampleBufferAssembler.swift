import Foundation
import CoreMedia

/// Turns wire NAL units into displayable `CMSampleBuffer`s for either
/// preview codec: caches the parameter sets (SPS/PPS for H.264, VPS/SPS/PPS
/// for H.265), builds the `CMVideoFormatDescription`, converts slices to
/// 4-byte-length-prefixed block buffers (AVCC/HVCC framing), and marks every
/// sample display-immediately (the wire carries no timestamps by design).
///
/// One instance serves one connection's codec; feeding it a unit of the
/// other codec throws `ConsumeError.codecChanged` and starts over.
///
/// Single-consumer: confine to one actor. Not Sendable on purpose.
public final class PreviewSampleBufferAssembler {
    public enum ConsumeError: Error, Sendable, Equatable {
        case emptyNALUnit
        /// A slice arrived with no parameter sets cached: contract violation
        /// mid-stream, or a join before the first parameter sets.
        case sliceBeforeParameterSets
        /// The unit's codec differs from the cached parameter sets. State is
        /// reset; the next parameter sets + keyframe start over. Cannot
        /// happen within one wire connection; this guards reuse across
        /// connections of different codecs.
        case codecChanged
        case formatDescription(OSStatus)
        case blockBuffer(OSStatus)
        case sampleBuffer(OSStatus)
    }

    public struct Frame {
        public let sampleBuffer: CMSampleBuffer
        /// H.264 IDR, or H.265 IRAP (BLA/IDR/CRA): decode can restart here.
        public let isKeyframe: Bool
        /// A new format description was installed: flush the renderer before
        /// enqueueing this frame.
        public let formatChanged: Bool

        @available(*, deprecated, renamed: "isKeyframe")
        public var isIDR: Bool { isKeyframe }
    }

    /// What one NAL unit means to the display path.
    enum Kind: Equatable {
        case vps, sps, pps
        case keyframe
        case slice
        /// SEI, AUD, filler, end-of-sequence, reserved: nothing to display.
        case other
    }

    /// Codec of the cached parameter sets; nil until the first one arrives.
    private var codec: PreviewCodec?
    private var vps: Data?
    private var sps: Data?
    private var pps: Data?
    private var formatDescription: CMVideoFormatDescription?
    private var formatDirty = false
    // Trigger: fresh stream, resetToNextKeyframe(), or decoder flush.
    // Why: P slices without their reference frames macroblock-smear; the
    // device guarantees every gap resumes at parameter sets + keyframe
    // within one GOP.
    // Outcome: drop non-key slices until a keyframe restarts decode cleanly.
    private var waitingForKeyframe = true

    public init() {}

    /// Pixel dimensions of the current format description, once known
    /// (after the first keyframe). 1920x1200 on a 1.1.x device, 3840x1200
    /// for the 1.0.x side-by-side pair.
    public var dimensions: CMVideoDimensions? {
        formatDescription.map { CMVideoFormatDescriptionGetDimensions($0) }
    }

    /// Feed one wire NAL unit. Returns a displayable frame, or nil (parameter
    /// set cached / SEI dropped / awaiting keyframe).
    public func consume(_ nal: PreviewNALUnit) throws -> Frame? {
        guard !nal.payload.isEmpty else { throw ConsumeError.emptyNALUnit }
        if let codec, codec != nal.codec {
            reset()
            throw ConsumeError.codecChanged
        }
        switch Self.classify(nal) {
        case .vps:
            cache(nal, into: &vps)
            return nil
        case .sps:
            cache(nal, into: &sps)
            return nil
        case .pps:
            cache(nal, into: &pps)
            return nil
        case .keyframe:
            return try makeFrame(nal, isKeyframe: true)
        case .slice:
            return try makeFrame(nal, isKeyframe: false)
        case .other:
            return nil
        }
    }

    /// After a decode failure / renderer flush: drop non-key slices until the
    /// next keyframe (which the device precedes with its parameter sets).
    public func resetToNextKeyframe() {
        waitingForKeyframe = true
    }

    @available(*, deprecated, renamed: "resetToNextKeyframe")
    public func resetToNextIDR() {
        resetToNextKeyframe()
    }

    /// H.264: type = byte0 & 0x1F (SPS 7, PPS 8, IDR 5, non-IDR 1).
    /// H.265: type = (byte0 >> 1) & 0x3F (VPS 32, SPS 33, PPS 34; keyframes
    /// are the IRAP types 16...21: BLA 16-18, IDR_W_RADL 19, IDR_N_LP 20,
    /// CRA 21; non-key slices are types 0...9).
    static func classify(_ nal: PreviewNALUnit) -> Kind {
        guard let first = nal.payload.first else { return .other }
        switch nal.codec {
        case .h264:
            switch first & 0x1F {
            case 7: return .sps
            case 8: return .pps
            case 5: return .keyframe
            case 1: return .slice
            default: return .other // SEI (6), AUD (9), filler (12)
            }
        case .h265:
            switch (first >> 1) & 0x3F {
            case 32: return .vps
            case 33: return .sps
            case 34: return .pps
            case 16...21: return .keyframe
            case 0...9: return .slice
            default: return .other // AUD (35), SEI (39, 40), EOS/EOB, reserved
            }
        }
    }

    private func cache(_ nal: PreviewNALUnit, into slot: inout Data?) {
        codec = nal.codec
        if slot != nal.payload {
            slot = nal.payload
            formatDirty = true
        }
    }

    private func reset() {
        codec = nil
        vps = nil
        sps = nil
        pps = nil
        formatDescription = nil
        formatDirty = false
        waitingForKeyframe = true
    }

    private func makeFrame(_ nal: PreviewNALUnit, isKeyframe: Bool) throws -> Frame? {
        if waitingForKeyframe && !isKeyframe {
            return nil
        }
        var formatChanged = false
        if formatDescription == nil || formatDirty {
            formatDescription = try makeFormatDescription(for: nal.codec)
            formatDirty = false
            formatChanged = true
        }
        guard let formatDescription else { throw ConsumeError.sliceBeforeParameterSets }

        let sampleBuffer = try makeSampleBuffer(nal.payload, formatDescription: formatDescription)
        if isKeyframe {
            waitingForKeyframe = false
        }
        return Frame(sampleBuffer: sampleBuffer, isKeyframe: isKeyframe, formatChanged: formatChanged)
    }

    private func makeFormatDescription(for codec: PreviewCodec) throws -> CMVideoFormatDescription {
        let parameterSets: [Data]
        switch codec {
        case .h264:
            guard let sps, let pps else { throw ConsumeError.sliceBeforeParameterSets }
            parameterSets = [sps, pps]
        case .h265:
            guard let vps, let sps, let pps else { throw ConsumeError.sliceBeforeParameterSets }
            parameterSets = [vps, sps, pps]
        }
        // One contiguous copy so a single unsafe scope covers every set.
        var storage: [UInt8] = []
        var offsets: [Int] = []
        for set in parameterSets {
            offsets.append(storage.count)
            storage.append(contentsOf: set)
        }
        let sizes = parameterSets.map(\.count)
        return try storage.withUnsafeBufferPointer { raw in
            guard let base = raw.baseAddress else { throw ConsumeError.sliceBeforeParameterSets }
            let pointers: [UnsafePointer<UInt8>] = offsets.map { base + $0 }
            return try pointers.withUnsafeBufferPointer { pp in
                try sizes.withUnsafeBufferPointer { sp in
                    var fd: CMFormatDescription?
                    let status: OSStatus
                    switch codec {
                    case .h264:
                        status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: parameterSets.count,
                            parameterSetPointers: pp.baseAddress!,
                            parameterSetSizes: sp.baseAddress!,
                            nalUnitHeaderLength: 4, // 4-byte lengths, matching makeSampleBuffer
                            formatDescriptionOut: &fd
                        )
                    case .h265:
                        status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                            allocator: kCFAllocatorDefault,
                            parameterSetCount: parameterSets.count,
                            parameterSetPointers: pp.baseAddress!,
                            parameterSetSizes: sp.baseAddress!,
                            nalUnitHeaderLength: 4, // 4-byte lengths, matching makeSampleBuffer
                            extensions: nil,
                            formatDescriptionOut: &fd
                        )
                    }
                    guard status == noErr, let fd else {
                        throw ConsumeError.formatDescription(status)
                    }
                    return fd
                }
            }
        }
    }

    private func makeSampleBuffer(
        _ nal: Data,
        formatDescription: CMVideoFormatDescription
    ) throws -> CMSampleBuffer {
        let totalLength = 4 + nal.count

        var blockOut: CMBlockBuffer?
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: totalLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: totalLength,
            flags: 0,
            blockBufferOut: &blockOut
        )
        guard status == kCMBlockBufferNoErr, let block = blockOut else {
            throw ConsumeError.blockBuffer(status)
        }
        status = CMBlockBufferAssureBlockMemory(block)
        guard status == kCMBlockBufferNoErr else { throw ConsumeError.blockBuffer(status) }

        var lengthBE = UInt32(nal.count).bigEndian
        status = withUnsafeBytes(of: &lengthBE) {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: 4
            )
        }
        guard status == kCMBlockBufferNoErr else { throw ConsumeError.blockBuffer(status) }
        status = nal.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(
                with: $0.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 4,
                dataLength: nal.count
            )
        }
        guard status == kCMBlockBufferNoErr else { throw ConsumeError.blockBuffer(status) }

        var sampleSize = totalLength
        var sampleOut: CMSampleBuffer?
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleOut
        )
        guard status == noErr, let sample = sampleOut else {
            throw ConsumeError.sampleBuffer(status)
        }

        // No wire timestamps: render on arrival.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sample, createIfNecessary: true
        ) as? [CFMutableDictionary],
            let dict = attachments.first {
            CFDictionarySetValue(
                dict,
                Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
            )
        }
        return sample
    }
}

@available(*, deprecated, renamed: "PreviewSampleBufferAssembler")
public typealias H264SampleBufferAssembler = PreviewSampleBufferAssembler
