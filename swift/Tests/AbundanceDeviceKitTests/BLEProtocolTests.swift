import XCTest
@testable import AbundanceDeviceKit

/// The BLE wire contract against the firmware's published vectors
/// (firmware docs/ble-handoff.md, tests/ble TestPSKEncCrossPlatformVector)
/// and the Android Field app's A4BleTest.kt.
final class BLEProtocolTests: XCTestCase {
    private let secret = "Ab12Cd34Ef56Gh78"
    private let deviceID = "12345678-90ab-4cde-8f01-23456789abcd"
    private let nonce = "00112233445566778899aabbccddeeff"
    private let pskEnc = "AAECAwQFBgcICQoL3bYBKB2taN14bT8DwTY3egyPlyB8eC4bl0rMBJ6m+c1XqA0K"

    // MARK: - Crypto vectors

    func testPSKKeyMatchesFirmwareVector() {
        let key = A4BleProtocol.pskKey(secret: secret, deviceID: deviceID, nonce: nonce)
        XCTAssertEqual(A4BleProtocol.hex(key), "5b62aa1da209845d4ecb6a4ea43f5aba0dd07dc90baceaff7c2a0a4bb8aeb1bd")
    }

    func testPSKEncOpensToSessionPassword() throws {
        XCTAssertEqual(
            try A4BleProtocol.decryptPSK(secret: secret, deviceID: deviceID, nonce: nonce, pskEnc: pskEnc),
            "q7Rk2Vx9Lm4Tb8Wc3Nz6"
        )
    }

    func testPSKEncSealedToAnotherNonceDoesNotOpen() {
        XCTAssertThrowsError(try A4BleProtocol.decryptPSK(
            secret: secret, deviceID: deviceID, nonce: "ffeeddccbbaa99887766554433221100", pskEnc: pskEnc
        ))
        XCTAssertThrowsError(try A4BleProtocol.decryptPSK(
            secret: "wrong-secret", deviceID: deviceID, nonce: nonce, pskEnc: pskEnc
        ))
        XCTAssertThrowsError(try A4BleProtocol.decryptPSK(secret: secret, deviceID: deviceID, nonce: nonce, pskEnc: "AAEC"))
    }

    func testAPEnsureMACMatchesKotlinVector() {
        XCTAssertEqual(
            A4BleProtocol.mac(secret: secret, deviceID: deviceID, nonce: nonce, op: "ap_ensure"),
            "c82e3d63174f6659b4aedc6aed705bac038ba445d305f44156a44d110969ccd5"
        )
    }

    /// One assertion per row of the command-MAC table in sdk/api/ble.md,
    /// with the exact args bytes, so a mistake in how args are signed fails
    /// here rather than only against the SDK's own `mac()`.
    func testCommandMACsMatchSpecVectors() {
        let vectors: [(op: String, args: String?, mac: String)] = [
            ("ap_ensure", nil, "c82e3d63174f6659b4aedc6aed705bac038ba445d305f44156a44d110969ccd5"),
            ("record_start", nil, "fa00829325b473281932be7bdb94cd221d81ee57fe2ddcc1521e6e86fab353af"),
            ("record_stop", nil, "133b28e37be16154d3c16c2e98d226293a64e4d5a06388b12cf4ef83f94df5b5"),
            ("time", #"{"unix_ns":1790000000000000000,"uncertainty_ns":20000000}"#,
             "94b1a21c099b93814d0c6445819645b5d2ef3561197092066eadd19d75eb7a37"),
            ("stop_seen", #"{"seq":41}"#, "025af862923455b0bf9d06fe72ebdf194a412694513209867ab9cd33c64894ba"),
        ]
        for vector in vectors {
            XCTAssertEqual(
                A4BleProtocol.mac(secret: secret, deviceID: deviceID, nonce: nonce, op: vector.op, args: vector.args),
                vector.mac, vector.op
            )
        }
        // The ap_ensure command as written is 134 bytes (ble.md).
        let apMAC = A4BleProtocol.mac(secret: secret, deviceID: deviceID, nonce: nonce, op: "ap_ensure")
        XCTAssertEqual(A4BleProtocol.command(op: "ap_ensure", nonce: nonce, mac: apMAC).count, 134)
    }

    func testSignedMessageFormat() {
        XCTAssertEqual(
            String(decoding: A4BleProtocol.signedMessage(deviceID: deviceID, nonce: nonce, op: "time", args: #"{"unix_ns":1}"#), as: UTF8.self),
            "a4ble-v1|\(deviceID)|\(nonce)|time|{\"unix_ns\":1}"
        )
        XCTAssertEqual(
            String(decoding: A4BleProtocol.signedMessage(deviceID: deviceID, nonce: nonce, op: "ap_ensure"), as: UTF8.self),
            "a4ble-v1|\(deviceID)|\(nonce)|ap_ensure"
        )
        // Empty args sign like none.
        XCTAssertEqual(
            A4BleProtocol.signedMessage(deviceID: deviceID, nonce: nonce, op: "ap_ensure", args: ""),
            A4BleProtocol.signedMessage(deviceID: deviceID, nonce: nonce, op: "ap_ensure")
        )
    }

    func testCommandBytesFitOneWrite() {
        let mac = A4BleProtocol.mac(secret: secret, deviceID: deviceID, nonce: nonce, op: "ap_ensure")
        let command = String(decoding: A4BleProtocol.command(op: "ap_ensure", nonce: nonce, mac: mac), as: UTF8.self)
        XCTAssertEqual(command, "{\"op\":\"ap_ensure\",\"nonce\":\"\(nonce)\",\"mac\":\"\(mac)\"}")
        XCTAssertLessThanOrEqual(command.utf8.count, A4BleProtocol.maximumCommandBytes)

        let args = #"{"seq":41}"#
        let withArgs = String(decoding: A4BleProtocol.signedCommand(secret: secret, deviceID: deviceID, nonce: nonce, op: .stopSeen, args: args), as: UTF8.self)
        let argMAC = A4BleProtocol.mac(secret: secret, deviceID: deviceID, nonce: nonce, op: "stop_seen", args: args)
        XCTAssertEqual(withArgs, "{\"op\":\"stop_seen\",\"nonce\":\"\(nonce)\",\"args\":{\"seq\":41},\"mac\":\"\(argMAC)\"}")

        // A realistic time command stays within the device's single-write limit.
        let timeArgs = #"{"unix_ns":1792079237000000000,"uncertainty_ns":45000000}"#
        let time = A4BleProtocol.signedCommand(secret: secret, deviceID: deviceID, nonce: nonce, op: .time, args: timeArgs)
        XCTAssertLessThanOrEqual(time.count, A4BleProtocol.maximumCommandBytes)
    }

    func testSSIDFromDeviceID() {
        XCTAssertEqual(A4BleProtocol.ssid(forDeviceID: deviceID), "SAI4-12345678")
        XCTAssertEqual(A4BleProtocol.ssid(forDeviceID: "12345678-90AB"), "SAI4-12345678")
        XCTAssertEqual(AbundanceDeviceFinder.ssidPrefix, "SAI4-")
    }

    // MARK: - Advert

    private func advert16() -> [UInt8] {
        [0x41, 0x34, 1, 0x12, 0x34, 0x56, 0x78, 0x06, 31, 0, 1, 2, 0, 0, 0, 255]
    }

    func testAdvertParsesIDPrefixAndFlags() throws {
        let a = try XCTUnwrap(A4Advert(manufacturerData: Data(advert16())))
        XCTAssertEqual(a.id8, "12345678")
        XCTAssertTrue(a.flags.contains(.accessPointUp))
        XCTAssertTrue(a.flags.contains(.cameraReady))
        XCTAssertFalse(a.flags.contains(.recording))
        XCTAssertEqual(a.sdFreeGB, 31)
        XCTAssertEqual(a.firmware, "1.2.0")
        XCTAssertEqual(a.recordingMinutes, 0)
        XCTAssertNil(a.minutesSinceClockAnchor)
        XCTAssertNil(a.screener) // 16 bytes: no screener
        XCTAssertNil(a.problemSince16)

        var noAP = advert16(); noAP[7] = 0x02
        XCTAssertFalse(try XCTUnwrap(A4Advert(manufacturerData: Data(noAP))).flags.contains(.accessPointUp))
        XCTAssertNil(A4Advert(manufacturerData: Data(advert16().prefix(12))))
        var wrongMagic = advert16(); wrongMagic[0] = 0x42
        XCTAssertNil(A4Advert(manufacturerData: Data(wrongMagic)))
        var zeroFW = advert16(); zeroFW[10] = 0; zeroFW[11] = 0
        XCTAssertNil(try XCTUnwrap(A4Advert(manufacturerData: Data(zeroFW))).firmware)
    }

    func testAdvertRequiresVersionOne() {
        // protocol.go rejects every advert version but 1; so does the SDK.
        for version: UInt8 in [0, 2, 255] {
            var other = advert16(); other[2] = version
            XCTAssertNil(A4Advert(manufacturerData: Data(other)), "version \(version)")
        }
    }

    func testAdvertWithCompanyIDPrefix() throws {
        // CoreBluetooth hands manufacturer data over with the LE company ID.
        let a = try XCTUnwrap(A4Advert(manufacturerData: Data([0xFF, 0xFF] + advert16())))
        XCTAssertEqual(a.id8, "12345678")
        XCTAssertEqual(a.raw.count, 16)
    }

    func testAdvertFlagBits() {
        XCTAssertEqual(A4AdvertFlags.recording.rawValue, 0x01)
        XCTAssertEqual(A4AdvertFlags.timeSynced.rawValue, 0x08)
        XCTAssertEqual(A4AdvertFlags.bleRecovering.rawValue, 0x10)
        XCTAssertEqual(A4AdvertFlags.recorderHalted.rawValue, 0x20)
        XCTAssertEqual(A4AdvertFlags.screenerWarning.rawValue, 0x40)
        XCTAssertEqual(A4AdvertFlags.stopReport.rawValue, 0x80)
    }

    func testScreenerBytes() throws {
        let bytes: [UInt8] = [
            0x41, 0x34, 1, 0x12, 0x34, 0x56, 0x78,
            0x03, 31, 0, 2, 0, 0,
            12, 0, 3,
            0x80 | 0x20 | 0x10, // live + hands out + blur
            4,
        ]
        let a = try XCTUnwrap(A4Advert(manufacturerData: Data(bytes)))
        let footage = try XCTUnwrap(a.screener)
        XCTAssertTrue(footage.contains(.noHands))
        XCTAssertTrue(footage.contains(.blurred))
        XCTAssertFalse(footage.contains(.setDown))
        XCTAssertEqual(footage.worst, .blurred)
        XCTAssertEqual(a.handsInViewPercent, 4)
        XCTAssertEqual(a.recordingMinutes, 12)
        XCTAssertEqual(a.minutesSinceClockAnchor, 3)
        XCTAssertNil(a.problemSince16) // 18 bytes

        var unknownHands = bytes; unknownHands[17] = 255
        XCTAssertNil(try XCTUnwrap(A4Advert(manufacturerData: Data(unknownHands))).handsInViewPercent)
        var notLive = bytes; notLive[16] = 0x20
        XCTAssertNil(try XCTUnwrap(A4Advert(manufacturerData: Data(notLive))).screener)
    }

    func testProblemSinceBytes() throws {
        let since: Int64 = 1_792_079_071
        var bytes = [UInt8](repeating: 0, count: 20)
        bytes[0] = 0x41; bytes[1] = 0x34; bytes[2] = 1
        bytes[16] = 0x80 | 0x01
        bytes[17] = 2
        bytes[18] = UInt8((since % 65536) & 0xFF)
        bytes[19] = UInt8((since % 65536) >> 8)
        let a = try XCTUnwrap(A4Advert(manufacturerData: Data(bytes)))
        XCTAssertEqual(a.problemSince16, UInt16(since % 65536))
        var none = bytes; none[18] = 0xFF; none[19] = 0xFF
        XCTAssertNil(try XCTUnwrap(A4Advert(manufacturerData: Data(none))).problemSince16)

        // Heard at 1_792_079_236: the problem began 165 s before.
        let heard = Date(timeIntervalSince1970: 1_792_079_236)
        XCTAssertEqual(a.problemStart(heardAt: heard), heard.addingTimeInterval(-165))
        // A start a few seconds ahead of this phone's clock reads as "now".
        let ahead = UInt16((since + 170) % 65536)
        XCTAssertEqual(A4Advert.problemStart(since16: ahead, heardAt: heard), heard)
        // Across the 65536 s wrap.
        let wrapHeard = Date(timeIntervalSince1970: TimeInterval(65536 * 27_345 + 10))
        XCTAssertEqual(A4Advert.problemStart(since16: 65_516, heardAt: wrapHeard), wrapHeard.addingTimeInterval(-30))
    }

    func testSightingFromNameOnly() throws {
        let id = UUID()
        let s = try XCTUnwrap(A4Sighting(peripheralID: id, manufacturerData: nil, localName: "SAI4-12345678", rssi: -60))
        XCTAssertEqual(s.id8, "12345678")
        XCTAssertNil(s.advert)
        XCTAssertEqual(s.ssid, "SAI4-12345678")
        XCTAssertTrue(s.matches(deviceID: deviceID))
        XCTAssertNil(A4Sighting(peripheralID: id, manufacturerData: nil, localName: "A4-Abundance-12345678", rssi: -60))
        XCTAssertNil(A4Sighting(peripheralID: id, manufacturerData: Data([1, 2, 3]), localName: "Speaker", rssi: -60))
    }

    // MARK: - Messages

    func testInfoDecodes() throws {
        let json = """
        {"v":1,"device_id":"\(deviceID)","factory_uuid":"f00d","firmware":"1.3.6","firmware_number":36,
         "nonce":"\(nonce)","ap":{"ssid":"SAI4-12345678","bssid":"56:31:23:00:00:01","channel":6,"up":false},
         "recording":"idle","camera":"ready","sd_free_gb":31,"time_synced":true,
         "screener":{"warning":"off_head","issues":["off_head","static","hands_out"],"hands_pct":3,
          "picture":0.14,"luma":14.8,"lap":10.6,"flat":1.0,"a4_still":1.0,"age_s":2},
         "last_stop":{"seq":41,"session":"s000023_7tmc9q","reason":"power","started_at":"2026-10-22T12:22:10Z","seconds":975}}
        """
        let info = try A4BleInfo.decode(Data(json.utf8))
        XCTAssertEqual(info.deviceID, deviceID)
        XCTAssertEqual(info.firmwareNumber, 36)
        XCTAssertEqual(info.accessPoint?.ssid, "SAI4-12345678")
        XCTAssertEqual(info.accessPoint?.up, false)
        XCTAssertNil(info.accessPoint?.pskEnc)
        XCTAssertEqual(info.screener?.issues.count, 3)
        XCTAssertEqual(info.screener?.handsPercent, 3)
        XCTAssertEqual(info.screener?.laplacian, 10.6)
        XCTAssertEqual(info.lastStop?.seq, 41)
        XCTAssertEqual(info.lastStop?.reason, "power")
        XCTAssertEqual(info.lastStop?.seconds, 975)

        let minimal = try A4BleInfo.decode(Data(#"{"v":1,"device_id":"d","nonce":"n","ap":{"ssid":"SAI4-0","bssid":"","channel":0,"up":false},"recording":"idle","camera":"ready","sd_free_gb":0,"time_synced":false}"#.utf8))
        XCTAssertNil(minimal.lastStop)
        XCTAssertNil(minimal.screener)
        XCTAssertNil(minimal.firmwareNumber)
    }

    func testResultsDecode() throws {
        let ok = try A4BleResult.decode(Data(#"{"op":"ap_ensure","state":"ok","ap":{"ssid":"SAI4-12345678","bssid":"x","channel":6,"up":true,"psk_enc":"abc"},"took_ms":900}"#.utf8))
        XCTAssertEqual(ok.accessPoint?.ssid, "SAI4-12345678")
        XCTAssertEqual(ok.accessPoint?.pskEnc, "abc")
        XCTAssertEqual(ok.tookMs, 900)
        let err = try A4BleResult.decode(Data(#"{"op":"ap_ensure","state":"error","error":"ap_failed:busy"}"#.utf8))
        XCTAssertEqual(err.error, "ap_failed:busy")
        XCTAssertNil(err.accessPoint)
        XCTAssertEqual(A4BleExchange.error(for: err, op: .apEnsure), .apFailed("ap_failed:busy"))
    }

    func testBridgedStopSaysWhetherItWasRecording() throws {
        let stopped = try A4BleResult.decode(Data(#"{"op":"record_stop","state":"ok","took_ms":41,"code":202,"body":{"changed":true,"state":"stopping"}}"#.utf8))
        XCTAssertEqual(stopped.code, 202)
        XCTAssertEqual(stopped.changed, true)
        let idle = try A4BleResult.decode(Data(#"{"op":"record_stop","state":"ok","code":200,"body":{"changed":false,"state":"idle"}}"#.utf8))
        XCTAssertEqual(idle.changed, false)
        XCTAssertNil(try A4BleResult.decode(Data(#"{"op":"record_stop","state":"ok","code":202}"#.utf8)).changed)
    }

    func testRefusedMapsHandlerError() throws {
        let refused = try A4BleResult.decode(Data(#"{"op":"record_start","state":"error","error":"refused","code":412,"body":{"error":{"code":"sd_absent","message":"no SD card","retryable":true}},"took_ms":40}"#.utf8))
        guard case let .refused(op, status, mapped) = A4BleExchange.error(for: refused, op: .recordStart) else {
            return XCTFail("expected refused")
        }
        XCTAssertEqual(op, "record_start")
        XCTAssertEqual(status, 412)
        guard case let .device(deviceError)? = mapped else { return XCTFail("expected a device error, got \(String(describing: mapped))") }
        XCTAssertEqual(deviceError.message, "no SD card")
        XCTAssertEqual(deviceError.status, 412)

        let auth = try A4BleResult.decode(Data(#"{"op":"time","state":"error","error":"auth_failed"}"#.utf8))
        XCTAssertEqual(A4BleExchange.error(for: auth, op: .time), .authFailed)
        let unknown = try A4BleResult.decode(Data(#"{"op":"x","state":"error","error":"unknown_op"}"#.utf8))
        XCTAssertEqual(A4BleExchange.error(for: unknown, op: .stopSeen), .commandFailed(op: "stop_seen", code: "unknown_op"))
    }

    // MARK: - Retry policy

    func testRetryPolicy() {
        let policy = A4BleRetryPolicy.default
        XCTAssertEqual(policy.delay(after: .link("x"), op: .apEnsure, attempt: 0, elapsed: .zero), .seconds(1))
        XCTAssertEqual(policy.delay(after: .link("x"), op: .apEnsure, attempt: 2, elapsed: .seconds(10)), .seconds(4))
        XCTAssertNil(policy.delay(after: .link("x"), op: .apEnsure, attempt: 5, elapsed: .seconds(61)))
        XCTAssertEqual(policy.delay(after: .apFailed("ap_failed:busy"), op: .apEnsure, attempt: 0, elapsed: .zero), .seconds(2))
        XCTAssertNil(policy.delay(after: .authFailed, op: .apEnsure, attempt: 0, elapsed: .zero))
        XCTAssertNil(policy.delay(after: .refused(op: "record_start", status: 412, error: nil), op: .recordStart, attempt: 0, elapsed: .zero))
        // A start whose answer was lost is never repeated blind; a stop is.
        XCTAssertNil(policy.delay(after: .resultLost(op: "record_start", "x"), op: .recordStart, attempt: 0, elapsed: .zero))
        XCTAssertNotNil(policy.delay(after: .resultLost(op: "record_stop", "x"), op: .recordStop, attempt: 0, elapsed: .zero))
        XCTAssertNil(A4BleRetryPolicy.none.delay(after: .link("x"), op: .apEnsure, attempt: 0, elapsed: .zero))
    }
}
