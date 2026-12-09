import Foundation

/// The `/v1/preview` wire: an 8-byte stream header, then repeating frames of
/// `[uint32 big-endian length][NAL unit]`, Annex-B start codes stripped, no
/// timestamps (display immediately). The header's codec byte says which
/// codec the NAL units belong to; the NAL header bytes are raw H.264 or
/// H.265 as the encoder produced them.
///
/// Firmware 1.3.x always sends codec 0x02 (H.265). It streams the left eye
/// only, 1920x1200 at 30 fps (15 fps on `low`), and sends VPS/SPS/PPS
/// before every keyframe. After a gap, from frames dropped under
/// backpressure or a pipeline restart, the stream resumes with parameter
/// sets and then a keyframe. A new or lagging subscriber receives nothing
/// until then, so keep parsing after a stall.
public enum PreviewWireFormat {
    public static let magic: [UInt8] = [0x41, 0x42, 0x50, 0x56] // "ABPV"
    public static let version: UInt8 = 1
    public static let codecH264: UInt8 = 1
    public static let codecH265: UInt8 = 2
    public static let headerLength = 8 // magic + version + codec + 2 reserved

    /// Both media types, H.265 first. The device ignores Accept, but the
    /// request should still say what the client can decode.
    public static let acceptHeader =
        "application/vnd.abundance.h265-preview.v1, application/vnd.abundance.h264-preview.v1"

    /// A worst-case keyframe at this bitrate/GOP is well under 1 MiB;
    /// anything larger means the stream is not what we think it is.
    public static let maxNALUnitSize = 4 << 20

    /// Which codec a stream carries, given its header byte and the first NAL
    /// unit. The SDK trusts a header that says H.265, which is what 1.3.x
    /// always sends. Firmware 1.1.0 and 1.1.1 sent the H.264 byte over an
    /// H.265 stream, so the SDK checks the first unit before believing an
    /// H.264 header. An H.265 VPS/SPS/PPS (first byte 0x40/0x42/0x44, second
    /// byte 0x01) means the stream is H.265.
    static func resolveCodec(header: PreviewCodec, firstPayload: Data) -> PreviewCodec {
        guard header == .h264 else { return header }
        guard firstPayload.count >= 2 else { return .h264 }
        let first = firstPayload[firstPayload.startIndex]
        let second = firstPayload[firstPayload.startIndex + 1]
        switch (first, second) {
        case (0x40, 0x01), (0x42, 0x01), (0x44, 0x01):
            return .h265
        default:
            return .h264
        }
    }
}

/// Video codec of a preview stream, as the wire header's codec byte.
public enum PreviewCodec: UInt8, Sendable, Equatable {
    case h264 = 1
    case h265 = 2
}

/// One wire NAL unit with the codec it belongs to. `payload` starts at the
/// NAL header byte (one byte for H.264, two for H.265); no start code, no
/// length prefix.
public struct PreviewNALUnit: Sendable, Equatable {
    public let codec: PreviewCodec
    public let payload: Data

    public init(codec: PreviewCodec, payload: Data) {
        self.codec = codec
        self.payload = payload
    }
}

/// Preview stream failures. Protocol violations mean reconnecting cannot
/// help; the rest are transport conditions a reconnect loop owns.
public enum PreviewStreamError: Error, Sendable, Equatable {
    case badStatus(Int)
    case badMagic
    case unsupportedVersion(UInt8)
    /// The header's codec byte is neither H.264 (1) nor H.265 (2).
    case unsupportedCodec(UInt8)
    case zeroLengthFrame
    case oversizeFrame(Int)
    /// EOF mid-header or mid-frame.
    case truncatedStream
    case network(String)

    /// True when the failure is a wire-contract violation — do not retry.
    public var isProtocolViolation: Bool {
        switch self {
        case .badMagic, .unsupportedVersion, .unsupportedCodec, .zeroLengthFrame, .oversizeFrame:
            true
        case .badStatus, .truncatedStream, .network:
            false
        }
    }
}

/// Pull-parser for the preview wire over any byte stream — generic so
/// production plugs in `URLSession.AsyncBytes` and tests plug in synthetic
/// sequences.
struct NALUnitReader<Bytes: AsyncSequence> where Bytes.Element == UInt8 {
    private var iterator: Bytes.AsyncIterator
    /// What the header claimed; provisional for H.264 until the first unit.
    private var headerCodec: PreviewCodec?
    /// Settled at the first NAL unit and stamped on every unit after it.
    private(set) var codec: PreviewCodec?

    init(_ bytes: Bytes) {
        iterator = bytes.makeAsyncIterator()
    }

    /// Validates the 8-byte stream header. Call once, first.
    mutating func readHeader() async throws {
        guard let header = try await read(count: PreviewWireFormat.headerLength) else {
            throw PreviewStreamError.truncatedStream
        }
        guard header.prefix(4).elementsEqual(PreviewWireFormat.magic) else {
            throw PreviewStreamError.badMagic
        }
        guard header[4] == PreviewWireFormat.version else {
            throw PreviewStreamError.unsupportedVersion(header[4])
        }
        guard let codec = PreviewCodec(rawValue: header[5]) else {
            throw PreviewStreamError.unsupportedCodec(header[5])
        }
        headerCodec = codec
    }

    /// The next NAL unit, or nil on a clean EOF at a frame boundary (device
    /// ended the stream). EOF anywhere else is `truncatedStream`. The codec
    /// is resolved once, on the first unit; see
    /// `PreviewWireFormat.resolveCodec`.
    mutating func nextNALUnit() async throws -> PreviewNALUnit? {
        guard let lengthBytes = try await read(count: 4, cleanEOFAllowed: true) else {
            return nil
        }
        let length = Int(lengthBytes[0]) << 24
            | Int(lengthBytes[1]) << 16
            | Int(lengthBytes[2]) << 8
            | Int(lengthBytes[3])
        guard length > 0 else { throw PreviewStreamError.zeroLengthFrame }
        guard length <= PreviewWireFormat.maxNALUnitSize else {
            throw PreviewStreamError.oversizeFrame(length)
        }
        guard let payload = try await read(count: length) else {
            throw PreviewStreamError.truncatedStream
        }
        let codec: PreviewCodec
        if let resolved = self.codec {
            codec = resolved
        } else {
            // readHeader() ran first or the caller skipped it; a skipped
            // header cannot be told apart from an H.264 one, so treat it so.
            codec = PreviewWireFormat.resolveCodec(
                header: headerCodec ?? .h264, firstPayload: payload
            )
            self.codec = codec
        }
        return PreviewNALUnit(codec: codec, payload: payload)
    }

    /// Reads exactly `count` bytes. Nil only when EOF lands before the first
    /// byte AND `cleanEOFAllowed`; EOF mid-read always throws.
    private mutating func read(count: Int, cleanEOFAllowed: Bool = false) async throws -> Data? {
        var data = Data(capacity: count)
        while data.count < count {
            guard let byte = try await iterator.next() else {
                if data.isEmpty && cleanEOFAllowed { return nil }
                throw PreviewStreamError.truncatedStream
            }
            data.append(byte)
        }
        return data
    }
}
