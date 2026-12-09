import XCTest
import CoreMedia
@testable import AbundanceDeviceKit

/// The ABPV pull-parser against synthetic byte streams.
final class PreviewWireTests: XCTestCase {

    private func stream(_ bytes: [UInt8]) -> AsyncStream<UInt8> {
        AsyncStream { continuation in
            for byte in bytes { continuation.yield(byte) }
            continuation.finish()
        }
    }

    /// Codec byte 1: H.264 on firmware 1.0.x, and what 1.1.0/1.1.1 stamped
    /// over H.265.
    private var validHeader: [UInt8] { [0x41, 0x42, 0x50, 0x56, 0x01, 0x01, 0x00, 0x00] }
    /// Codec byte 2: H.265, firmware 1.1.2+.
    private var h265Header: [UInt8] { [0x41, 0x42, 0x50, 0x56, 0x01, 0x02, 0x00, 0x00] }

    private func framed(_ payload: [UInt8]) -> [UInt8] {
        let length = UInt32(payload.count).bigEndian
        return withUnsafeBytes(of: length) { Array($0) } + payload
    }

    func testHeaderAndFrames() async throws {
        let sps: [UInt8] = [0x67, 0x42, 0x00, 0x33]
        let idr: [UInt8] = [0x65, 0x88, 0x84, 0x00, 0x01]
        var reader = NALUnitReader(stream(validHeader + framed(sps) + framed(idr)))

        try await reader.readHeader()
        let first = try await reader.nextNALUnit()
        XCTAssertEqual(first, PreviewNALUnit(codec: .h264, payload: Data(sps)))
        let second = try await reader.nextNALUnit()
        XCTAssertEqual(second, PreviewNALUnit(codec: .h264, payload: Data(idr)))
        // Clean EOF at a frame boundary is the device ending the stream.
        let third = try await reader.nextNALUnit()
        XCTAssertNil(third)
    }

    func testH265HeaderAccepted() async throws {
        let vps: [UInt8] = [0x40, 0x01, 0x0C, 0x01]
        let idr: [UInt8] = [0x26, 0x01, 0xAF, 0x04]
        var reader = NALUnitReader(stream(h265Header + framed(vps) + framed(idr)))

        try await reader.readHeader()
        let first = try await reader.nextNALUnit()
        XCTAssertEqual(first, PreviewNALUnit(codec: .h265, payload: Data(vps)))
        let second = try await reader.nextNALUnit()
        XCTAssertEqual(second, PreviewNALUnit(codec: .h265, payload: Data(idr)))
        let third = try await reader.nextNALUnit()
        XCTAssertNil(third)
    }

    func testUnsupportedCodecIsProtocolViolation() async {
        var reader = NALUnitReader(stream([0x41, 0x42, 0x50, 0x56, 0x01, 0x03, 0x00, 0x00]))
        do {
            try await reader.readHeader()
            XCTFail("expected unsupportedCodec")
        } catch let error as PreviewStreamError {
            XCTAssertEqual(error, .unsupportedCodec(3))
            XCTAssertTrue(error.isProtocolViolation)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    /// Firmware 1.1.0/1.1.1: codec byte 1 over an H.265 payload. The first
    /// unit (a VPS) settles the codec and every later unit carries it.
    func testH264HeaderOverH265PayloadResolvesToH265() async throws {
        let vps: [UInt8] = [0x40, 0x01, 0x0C, 0x01]
        let sps: [UInt8] = [0x42, 0x01, 0x01, 0x04]
        // A P slice (type 1) whose first byte could never sniff as H.265 on
        // its own; it must inherit the connection's resolved codec.
        let slice: [UInt8] = [0x02, 0x01, 0xD0, 0x0B]
        var reader = NALUnitReader(stream(validHeader + framed(vps) + framed(sps) + framed(slice)))

        try await reader.readHeader()
        XCTAssertNil(reader.codec, "codec is provisional until the first unit")
        let first = try await reader.nextNALUnit()
        XCTAssertEqual(first?.codec, .h265)
        XCTAssertEqual(reader.codec, .h265)
        let second = try await reader.nextNALUnit()
        XCTAssertEqual(second?.codec, .h265)
        let third = try await reader.nextNALUnit()
        XCTAssertEqual(third?.codec, .h265)
    }

    func testH264HeaderWithH264PayloadStaysH264() async throws {
        let sps: [UInt8] = [0x67, 0x42, 0xC0, 0x0A]
        // Resolved once per connection: a later unit that happens to look
        // like an H.265 VPS does not flip it.
        let lookalike: [UInt8] = [0x40, 0x01, 0x0C, 0x01]
        var reader = NALUnitReader(stream(validHeader + framed(sps) + framed(lookalike)))

        try await reader.readHeader()
        let first = try await reader.nextNALUnit()
        XCTAssertEqual(first?.codec, .h264)
        let second = try await reader.nextNALUnit()
        XCTAssertEqual(second?.codec, .h264)
    }

    /// The sniff needs the H.265 NAL header's second byte (layer 0,
    /// temporal id 1) as well; a lone 0x40 is not enough.
    func testSniffRequiresBothHeaderBytes() {
        XCTAssertEqual(PreviewWireFormat.resolveCodec(header: .h264, firstPayload: Data([0x40, 0x01])), .h265)
        XCTAssertEqual(PreviewWireFormat.resolveCodec(header: .h264, firstPayload: Data([0x42, 0x01])), .h265)
        XCTAssertEqual(PreviewWireFormat.resolveCodec(header: .h264, firstPayload: Data([0x44, 0x01])), .h265)
        XCTAssertEqual(PreviewWireFormat.resolveCodec(header: .h264, firstPayload: Data([0x40, 0x00])), .h264)
        XCTAssertEqual(PreviewWireFormat.resolveCodec(header: .h264, firstPayload: Data([0x40])), .h264)
        XCTAssertEqual(PreviewWireFormat.resolveCodec(header: .h264, firstPayload: Data([0x67, 0x42])), .h264)
        // An H.265 header is trusted even when the first unit is not a
        // parameter set (a late joiner sees whatever comes next).
        XCTAssertEqual(PreviewWireFormat.resolveCodec(header: .h265, firstPayload: Data([0x02, 0x01])), .h265)
    }

    func testAcceptHeaderListsBothCodecsH265First() {
        let types = PreviewWireFormat.acceptHeader.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        XCTAssertEqual(types, [
            "application/vnd.abundance.h265-preview.v1",
            "application/vnd.abundance.h264-preview.v1",
        ])
    }

    func testBadMagicIsProtocolViolation() async {
        var reader = NALUnitReader(stream([0x00, 0x42, 0x50, 0x56, 0x01, 0x01, 0x00, 0x00]))
        do {
            try await reader.readHeader()
            XCTFail("expected badMagic")
        } catch let error as PreviewStreamError {
            XCTAssertEqual(error, .badMagic)
            XCTAssertTrue(error.isProtocolViolation)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testUnsupportedVersion() async {
        var reader = NALUnitReader(stream([0x41, 0x42, 0x50, 0x56, 0x02, 0x01, 0x00, 0x00]))
        do {
            try await reader.readHeader()
            XCTFail("expected unsupportedVersion")
        } catch let error as PreviewStreamError {
            XCTAssertEqual(error, .unsupportedVersion(2))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testZeroLengthFrame() async throws {
        var reader = NALUnitReader(stream(validHeader + [0x00, 0x00, 0x00, 0x00]))
        try await reader.readHeader()
        do {
            _ = try await reader.nextNALUnit()
            XCTFail("expected zeroLengthFrame")
        } catch let error as PreviewStreamError {
            XCTAssertEqual(error, .zeroLengthFrame)
            XCTAssertTrue(error.isProtocolViolation)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testOversizeFrame() async throws {
        // 8 MiB length prefix — over the 4 MiB contract cap.
        var reader = NALUnitReader(stream(validHeader + [0x00, 0x80, 0x00, 0x00]))
        try await reader.readHeader()
        do {
            _ = try await reader.nextNALUnit()
            XCTFail("expected oversizeFrame")
        } catch let error as PreviewStreamError {
            XCTAssertEqual(error, .oversizeFrame(8 << 20))
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testTruncatedMidFrame() async throws {
        // Declares 5 bytes, delivers 2.
        var reader = NALUnitReader(stream(validHeader + [0x00, 0x00, 0x00, 0x05, 0x65, 0x88]))
        try await reader.readHeader()
        do {
            _ = try await reader.nextNALUnit()
            XCTFail("expected truncatedStream")
        } catch let error as PreviewStreamError {
            XCTAssertEqual(error, .truncatedStream)
            XCTAssertFalse(error.isProtocolViolation) // transport condition — reconnect
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testErrorMapping() {
        let violation = PreviewStream.mapped(PreviewStreamError.badMagic)
        guard case .previewProtocolViolation(.badMagic) = violation else {
            return XCTFail("expected previewProtocolViolation, got \(violation)")
        }
        let codec = PreviewStream.mapped(PreviewStreamError.unsupportedCodec(3))
        guard case .previewProtocolViolation(.unsupportedCodec(3)) = codec else {
            return XCTFail("expected previewProtocolViolation, got \(codec)")
        }
        let transport = PreviewStream.mapped(PreviewStreamError.truncatedStream)
        guard case .transport = transport else {
            return XCTFail("expected transport, got \(transport)")
        }
        let passthrough = PreviewStream.mapped(AbundanceError.device(DeviceError(
            status: 412, code: .cameraAbsent, message: "no camera connected", retryable: true
        )))
        guard case .device(let device) = passthrough, device.code == .cameraAbsent else {
            return XCTFail("expected device passthrough, got \(passthrough)")
        }
    }
}

/// NAL classification and CMSampleBuffer assembly for both codecs. The
/// parameter sets and keyframes are real encoder output, captured once with
///
///     ffmpeg -f lavfi -i testsrc=size=64x64:rate=30 -frames:v 2 -pix_fmt yuv420p \
///         -c:v libx265 -x265-params keyint=1:repeat-headers=1:no-info=1:qp=45 -f hevc out.h265
///
/// (and the x264 equivalent), split on Annex-B start codes. CoreMedia parses
/// the SPS for real, so a bad byte here fails the format description.
final class PreviewSampleBufferAssemblerTests: XCTestCase {
    typealias Assembler = PreviewSampleBufferAssembler

    private static func bytes(_ hex: String) -> Data {
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            data.append(UInt8(hex[index..<next], radix: 16)!)
            index = next
        }
        return data
    }

    /// x265 VPS (type 32) for a 64x64 testsrc, `keyint=1:repeat-headers=1`.
    private static let hevcVPS = bytes(
        "40010C01FFFF0408000003009FA800000300001EBA0240"
    )
    /// x265 SPS (type 33), 64x64.
    private static let hevcSPS = bytes(
        "4201010408000003009FA800000300001EA020810596EA4932BC05A020000003" +
        "002000000303C1"
    )
    /// x265 PPS (type 34).
    private static let hevcPPS = bytes(
        "4401C1718112"
    )
    /// First x265 keyframe (IDR_N_LP, type 20).
    private static let hevcIDR = bytes(
        "2801AF0418DAADC480FFF16712FDC55BCA98FB8A15A1A6CF3CF4BF8924A99EA2" +
        "AC53BA05251D93467241431595A1519218A88949D2BD809E212FB8F02FC00A76" +
        "B52D7F596B5EABDC69B1A1E0F524D95E16BFBEC3F59F8388588059F519525DB5" +
        "9F706A1C44AD4FC16AAF3D65BA6E198887B1CD20CF32B735AA8EF113F7E421CF" +
        "C9C5E18169EE0132BED88616EB0FE64A93923B049E3CA848695B852EB378F299" +
        "3A83C6490D71193A189313CF4B36830186B661C71C6F89D27C2E890C8DCADC08" +
        "A1838B25817A74A700BD8440673C0AD7AE5CDEC3AF8FAA5F22C05C75CACE88EA" +
        "BB223A7FE4FADDF73ACB1CB335F439FC11C49EB33A13D3ECD0D9567351071920" +
        "E4A0887D7E3F573D255E74F31571FE7885078FAE87715B9340D0DC612A82ABD3" +
        "CB92E37F272886DE66F6A40FE350624E0B98EE1650DED9F3C4DD3F4E67904519"
    )
    /// Second x265 keyframe (IDR_N_LP, type 20).
    private static let hevcIDR2 = bytes(
        "2801AF0418DA5B8901FFE2CE25FB8AB79531F7142B434D9E79E97F1249533D45" +
        "58A7740A4A3B268CE482862B2B42A32431511293A57B013C425F71E05F8014ED" +
        "6A5AFEB2D6BD57B8D36343C1EA49B2BC2D7F7D87EB3F0710B100B3EA32A4BB6B" +
        "3EE0D438895A9F82D55E7ACB74DC33110F639A419E656E6B551DE227EFC8439F" +
        "938BC302D3DC02657DB10C2DD61FCC95272476093C795090D2B70A5D66F1E532" +
        "75078C921AE232743126279E966D06030D6CD263A91BEDE498B69218F72A0A02" +
        "E1358A8AC69E62B6C5A7F1C3CBF86588301E49F1EF97DC6EDC1F14A7A93FA3BF" +
        "B1591745784838B04F58FB843AEAE5298ED2534F29AF26EA5F1589BF1EA25646" +
        "D1669E9D726F303348CC3352AC5B11CD9C7C08F3C90526A252631C40E4E77D5A" +
        "5B72381767F6AD59473AA7F4784D69CD78E0559EEE2B26C5263BD01ED94CA138" +
        "7C28F8"
    )
    /// x265 SPS for a 96x64 testsrc; same VPS/PPS as the 64x64 stream.
    private static let hevcSPS96 = bytes(
        "4201010408000003009FA800000300001EA030810596EA4932BC05A020000003" +
        "002000000303C1"
    )
    /// x265 keyframe (IDR_N_LP) of the 96x64 stream.
    private static let hevcIDR96 = bytes(
        "2801AF0418D8A48F184BDC55EF6F379BDAAB55071BC1D8922EB4710E18333BF3" +
        "50FC393CB70241D5F0C6CE7FC7FA3D8C3784AF9D5ACC20DF6F5B8B5D5FBB8340" +
        "D16F1F84B8D7FF08B20DB0F73506B52764F43856000C760EAB2DF52E3261F71E" +
        "696F6DE192625B06965FE6398A755FF9B116991F0F3227FC6D574C055E4529A2" +
        "61268D0C3C7F66C694E9C685DE77FD2B445F77A7108E4D43A2EDCFEB5925FEC3" +
        "86DD2AFE7D1FF06CAB0F0594F2ED87309382804D97042DD8C505670ED684B3A0" +
        "48663772B15698FB16747EC9C9225FFD6543CB15D983FD2EED1B50BFCDBFEBB0" +
        "9DF5E103891B612293B3E36F62EFD7A72734F9E55780A893847A60B46ACD1A7F" +
        "BDE51991E34C5D3363FC2B008ADF59A986D7E3FFDB9F4614E6B17E0AFED3AD90" +
        "E273A6CADCD6A0B9FABE42BA92B92261D3CF16CF867A6018D78B4D3EA9097BB0" +
        "DC88DA529DA43B72C6D9D29789C5C8137A88F249053D5901F2EB960F4653CAC8" +
        "FD408965E130BBB5E73F010FA52ABCF026153D5A4C4D9B74D3C7D2A5C9CD45BE" +
        "2C870D61BEFDD2"
    )
    /// x264 SPS (type 7) for a 64x64 testsrc, `keyint=1`.
    private static let avcSPS = bytes(
        "6742C00ADC426C0440000003004000000F03C489E0"
    )
    /// x264 PPS (type 8).
    private static let avcPPS = bytes(
        "68CE013720"
    )
    /// First x264 IDR slice (type 5).
    private static let avcIDR = bytes(
        "6588843A0C600300BA6A1872DEBDFCFF81163331E8FFF884C880008C637D5FD0" +
        "211D20D80648306300F48103D14F0B16652A5FFF81E186084000400CC1082876" +
        "C1099CBFCE760FD8FF863045B04002505572CAAE5FD7FFC0E017000100108480" +
        "B87914B2090AD8F82120BD8E18C0012F9693396105563263FC77B84CDDB6F8CE" +
        "4663D7865809040008058230F7DA668C9583323DF0DBC25800471FF691E60218" +
        "047AF6CFFFE9B47B5E3BCE1250FF18EFC779C5CA04267707943CB4CF653C2CE0" +
        "01141BB2010BB18C27F9010791D7994C2EA8779DEAD5EB6CBE93FC2A28EC0042" +
        "7AD7AD37FF03853DCC4806C99EFF4F4F1CE0010CD7B694DAFFF81D23B920B8DA" +
        "60C61FDEC0215A177FF268532FC932DBF8602602C3008508167D0FB4C2E2E312" +
        "C2356693418C09010248E6FF26ED8532C932E9E11000F3868182A7158581DE81" +
        "77B98BCD634F30BE586090208189E967FBF47E5F5F2DFBA606000383C86022A0" +
        "15B8C974140FF081E28C9D94160F5A0338094283AE68FF9687DE0D5CB2AB97E2" +
        "1140E0117945D5C462B80CEF24125DC60970"
    )

    private func h265(_ payload: Data) -> PreviewNALUnit { PreviewNALUnit(codec: .h265, payload: payload) }
    private func h264(_ payload: Data) -> PreviewNALUnit { PreviewNALUnit(codec: .h264, payload: payload) }

    /// The real keyframe with its NAL type rewritten; the slice body is not
    /// parsed at assembly time, so any IRAP type wraps the same bytes.
    private func hevcKeyframe(type: UInt8) -> PreviewNALUnit {
        var payload = Self.hevcIDR
        payload[payload.startIndex] = (type << 1) | (payload[payload.startIndex] & 0x81)
        return h265(payload)
    }

    /// A synthetic P slice (type 1, layer 0, temporal id 1). Never decoded
    /// here, only framed.
    private var hevcPSlice: PreviewNALUnit { h265(Data([0x02, 0x01, 0xD0, 0x0B, 0x7F])) }

    private func feedParameterSets(_ assembler: Assembler) throws {
        XCTAssertNil(try assembler.consume(h265(Self.hevcVPS)))
        XCTAssertNil(try assembler.consume(h265(Self.hevcSPS)))
        XCTAssertNil(try assembler.consume(h265(Self.hevcPPS)))
    }

    // MARK: classification

    func testH265ClassificationTable() {
        for type in UInt8(0)...63 {
            let unit = h265(Data([type << 1, 0x01, 0x00]))
            let expected: Assembler.Kind
            switch type {
            case 32: expected = .vps
            case 33: expected = .sps
            case 34: expected = .pps
            case 16...21: expected = .keyframe // BLA_W_LP...CRA
            case 0...9: expected = .slice
            default: expected = .other // 10...15 reserved, 22/23 reserved IRAP, 35 AUD, 39/40 SEI
            }
            XCTAssertEqual(Assembler.classify(unit), expected, "H.265 type \(type)")
        }
    }

    func testH264ClassificationTable() {
        for type in UInt8(0)...31 {
            let unit = h264(Data([0x60 | type, 0x00]))
            let expected: Assembler.Kind
            switch type {
            case 7: expected = .sps
            case 8: expected = .pps
            case 5: expected = .keyframe
            case 1: expected = .slice
            default: expected = .other
            }
            XCTAssertEqual(Assembler.classify(unit), expected, "H.264 type \(type)")
        }
    }

    // MARK: H.265 assembly

    func testH265ParameterSetsThenKeyframeProducesFrame() throws {
        let assembler = Assembler()
        XCTAssertNil(assembler.dimensions)
        try feedParameterSets(assembler)
        XCTAssertNil(assembler.dimensions, "format is built lazily at the first keyframe")

        let frame = try XCTUnwrap(try assembler.consume(h265(Self.hevcIDR)))
        XCTAssertTrue(frame.isKeyframe)
        XCTAssertTrue(frame.formatChanged)
        let dimensions = try XCTUnwrap(assembler.dimensions)
        XCTAssertEqual(dimensions.width, 64)
        XCTAssertEqual(dimensions.height, 64)
        XCTAssertEqual(CMSampleBufferGetNumSamples(frame.sampleBuffer), 1)
        XCTAssertEqual(CMSampleBufferGetTotalSampleSize(frame.sampleBuffer), 4 + Self.hevcIDR.count)
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(frame.sampleBuffer))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_HEVC)
        XCTAssertTrue(Self.displaysImmediately(frame.sampleBuffer))

        // The device re-sends identical VPS/SPS/PPS before every keyframe;
        // that must not reinstall the format.
        try feedParameterSets(assembler)
        let second = try XCTUnwrap(try assembler.consume(h265(Self.hevcIDR2)))
        XCTAssertTrue(second.isKeyframe)
        XCTAssertFalse(second.formatChanged)
    }

    func testH265SlicesDroppedUntilKeyframe() throws {
        let assembler = Assembler()
        try feedParameterSets(assembler)
        XCTAssertNil(try assembler.consume(hevcPSlice), "P slice before the first keyframe is dropped")
        XCTAssertNotNil(try assembler.consume(h265(Self.hevcIDR)))
        let p = try XCTUnwrap(try assembler.consume(hevcPSlice))
        XCTAssertFalse(p.isKeyframe)
        XCTAssertFalse(p.formatChanged)

        assembler.resetToNextKeyframe()
        XCTAssertNil(try assembler.consume(hevcPSlice), "after a resync, P slices wait again")
        let key = try XCTUnwrap(try assembler.consume(h265(Self.hevcIDR2)))
        XCTAssertTrue(key.isKeyframe)
        XCTAssertFalse(key.formatChanged, "resync does not touch the format")
        XCTAssertNotNil(try assembler.consume(hevcPSlice))
    }

    func testH265AllIRAPTypesAreKeyframes() throws {
        for type: UInt8 in 16...21 {
            let assembler = Assembler()
            try feedParameterSets(assembler)
            let frame = try XCTUnwrap(try assembler.consume(hevcKeyframe(type: type)), "type \(type)")
            XCTAssertTrue(frame.isKeyframe, "type \(type)")
        }
        // Reserved IRAP types 22/23 are not something we can restart on.
        for type: UInt8 in 22...23 {
            let assembler = Assembler()
            try feedParameterSets(assembler)
            XCTAssertNil(try assembler.consume(hevcKeyframe(type: type)), "type \(type)")
        }
    }

    func testH265NonDisplayUnitsDropped() throws {
        let assembler = Assembler()
        try feedParameterSets(assembler)
        let aud = h265(Data([0x46, 0x01, 0x50]))
        let prefixSEI = h265(Data([0x4E, 0x01, 0x05, 0x01, 0x00, 0x80]))
        let suffixSEI = h265(Data([0x50, 0x01, 0x05, 0x01, 0x00, 0x80]))
        XCTAssertNil(try assembler.consume(aud))
        XCTAssertNil(try assembler.consume(prefixSEI))
        XCTAssertNotNil(try assembler.consume(h265(Self.hevcIDR)))
        XCTAssertNil(try assembler.consume(suffixSEI))
        // Neither disturbed the keyframe gate.
        XCTAssertNotNil(try assembler.consume(hevcPSlice))
    }

    func testH265KeyframeBeforeParameterSetsThrows() throws {
        let assembler = Assembler()
        XCTAssertThrowsError(try assembler.consume(h265(Self.hevcIDR))) { error in
            XCTAssertEqual(error as? Assembler.ConsumeError, .sliceBeforeParameterSets)
        }
        // A P slice while waiting is simply dropped, parameter sets or not.
        XCTAssertNil(try assembler.consume(hevcPSlice))
        // VPS and PPS without an SPS is still incomplete.
        XCTAssertNil(try assembler.consume(h265(Self.hevcVPS)))
        XCTAssertNil(try assembler.consume(h265(Self.hevcPPS)))
        XCTAssertThrowsError(try assembler.consume(h265(Self.hevcIDR))) { error in
            XCTAssertEqual(error as? Assembler.ConsumeError, .sliceBeforeParameterSets)
        }
        XCTAssertNil(try assembler.consume(h265(Self.hevcSPS)))
        XCTAssertNotNil(try assembler.consume(h265(Self.hevcIDR)))
    }

    func testEmptyUnitThrows() {
        let assembler = Assembler()
        XCTAssertThrowsError(try assembler.consume(h265(Data()))) { error in
            XCTAssertEqual(error as? Assembler.ConsumeError, .emptyNALUnit)
        }
    }

    func testH265ParameterSetChangeReinstallsFormat() throws {
        let assembler = Assembler()
        try feedParameterSets(assembler)
        XCTAssertNotNil(try assembler.consume(h265(Self.hevcIDR)))
        XCTAssertEqual(assembler.dimensions?.width, 64)

        // Same VPS/PPS, a different SPS: the format is dirty until the next
        // slice, which reinstalls it.
        XCTAssertNil(try assembler.consume(h265(Self.hevcVPS)))
        XCTAssertNil(try assembler.consume(h265(Self.hevcSPS96)))
        XCTAssertNil(try assembler.consume(h265(Self.hevcPPS)))
        let frame = try XCTUnwrap(try assembler.consume(h265(Self.hevcIDR96)))
        XCTAssertTrue(frame.formatChanged)
        XCTAssertEqual(assembler.dimensions?.width, 96)
        XCTAssertEqual(assembler.dimensions?.height, 64)
    }

    func testCodecChangeResetsState() throws {
        let assembler = Assembler()
        try feedParameterSets(assembler)
        XCTAssertNotNil(try assembler.consume(h265(Self.hevcIDR)))

        XCTAssertThrowsError(try assembler.consume(h264(Self.avcSPS))) { error in
            XCTAssertEqual(error as? Assembler.ConsumeError, .codecChanged)
        }
        XCTAssertNil(assembler.dimensions, "cached format is gone")
        // The offending unit was dropped with the reset, so H.264 needs its
        // parameter sets again; H.265 units are now the foreign codec.
        XCTAssertThrowsError(try assembler.consume(h264(Self.avcIDR))) { error in
            XCTAssertEqual(error as? Assembler.ConsumeError, .sliceBeforeParameterSets)
        }
        XCTAssertNil(try assembler.consume(h264(Self.avcSPS)))
        XCTAssertNil(try assembler.consume(h264(Self.avcPPS)))
        XCTAssertThrowsError(try assembler.consume(h265(Self.hevcVPS))) { error in
            XCTAssertEqual(error as? Assembler.ConsumeError, .codecChanged)
        }
        // And back again, from scratch.
        try feedParameterSets(assembler)
        let frame = try XCTUnwrap(try assembler.consume(h265(Self.hevcIDR)))
        XCTAssertTrue(frame.isKeyframe)
        XCTAssertTrue(frame.formatChanged)
    }

    // MARK: H.264 assembly

    func testH264ParameterSetsThenIDRProducesFrame() throws {
        let assembler = Assembler()
        XCTAssertNil(try assembler.consume(h264(Self.avcSPS)))
        XCTAssertNil(try assembler.consume(h264(Self.avcPPS)))
        let sei = h264(Data([0x06, 0x05, 0x01, 0x00, 0x80]))
        XCTAssertNil(try assembler.consume(sei))
        let pSlice = h264(Data([0x41, 0x9A, 0x00, 0x10]))
        XCTAssertNil(try assembler.consume(pSlice), "non-IDR before the first IDR is dropped")

        let frame = try XCTUnwrap(try assembler.consume(h264(Self.avcIDR)))
        XCTAssertTrue(frame.isKeyframe)
        XCTAssertTrue(frame.formatChanged)
        XCTAssertEqual(assembler.dimensions?.width, 64)
        XCTAssertEqual(assembler.dimensions?.height, 64)
        let format = try XCTUnwrap(CMSampleBufferGetFormatDescription(frame.sampleBuffer))
        XCTAssertEqual(CMFormatDescriptionGetMediaSubType(format), kCMVideoCodecType_H264)
        XCTAssertEqual(CMSampleBufferGetTotalSampleSize(frame.sampleBuffer), 4 + Self.avcIDR.count)
        XCTAssertTrue(Self.displaysImmediately(frame.sampleBuffer))

        let p = try XCTUnwrap(try assembler.consume(pSlice))
        XCTAssertFalse(p.isKeyframe)
        XCTAssertFalse(p.formatChanged)
    }

    func testH264IDRBeforeParameterSetsThrows() {
        let assembler = Assembler()
        XCTAssertThrowsError(try assembler.consume(h264(Self.avcIDR))) { error in
            XCTAssertEqual(error as? Assembler.ConsumeError, .sliceBeforeParameterSets)
        }
    }

    private static func displaysImmediately(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[CFString: Any]],
              let first = attachments.first else { return false }
        return (first[kCMSampleAttachmentKey_DisplayImmediately] as? Bool) == true
    }
}
