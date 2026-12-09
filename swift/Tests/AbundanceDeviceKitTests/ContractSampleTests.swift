import XCTest
import CoreGraphics
@testable import AbundanceDeviceKit

/// Contract tests against the firmware's own wire captures in
/// `sdk/api/samples/`, read from the checkout next to this file.
///
/// Every file in that folder must have a contract here, so a sample added
/// by `samples/tools/generate.sh` fails until someone maps it. Each JSON
/// sample is decoded twice:
///
/// 1. by the SDK's real decoder into the type the SDK uses for that
///    response: a missing required field or a changed type fails;
/// 2. by `KeyTracingDecoder`, which lists every key the Swift model never
///    read: a field the firmware added (or renamed) that the SDK silently
///    drops fails, unless it is in `ignoredKeys` with a reason.
///
/// Enum-like strings (states, error codes, statuses) must also map to a
/// known case, not `.unknown`.
final class ContractSampleTests: XCTestCase {

    // MARK: - Fixtures

    /// sdk/api/samples, found from this file's path rather than bundled:
    /// SwiftPM's native build copies a symlinked resource as a dangling link.
    private static let samplesDirectory: URL = {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // AbundanceDeviceKitTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // swift
            .deletingLastPathComponent()  // sdk
            .appendingPathComponent("api/samples", isDirectory: true)
    }()

    private static func sampleFiles() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: samplesDirectory.path)
            .filter { name in
                var isDirectory: ObjCBool = false
                FileManager.default.fileExists(atPath: samplesDirectory.appendingPathComponent(name).path, isDirectory: &isDirectory)
                return !isDirectory.boolValue
                    && name != "README.md"
                    && !name.hasPrefix("INDEX.")
                    && !name.hasPrefix(".")
            }
            .sorted()
    }

    private static func data(_ name: String) throws -> Data {
        try Data(contentsOf: samplesDirectory.appendingPathComponent(name))
    }

    private static func json(_ name: String) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data(name)) as? [String: Any] else {
            throw ContractFailure("\(name) is not a JSON object")
        }
        return object
    }

    private static var vectors: [String: Any] {
        get throws { try json("ble.vectors.json") }
    }

    /// Sample keys the SDK deliberately does not model, by file prefix. Every
    /// entry needs a reason; keep this list short.
    private static let ignoredKeys: [(prefix: String, keys: Set<String>, reason: String)] = [
        // Station mode is internal (POST /v1/wifi is always 409
        // station_disabled); the SDK reads only the SoftAP and station
        // state, which also ride on /v1/status `network`.
        ("wifi.get", ["saved"], "station mode is internal"),
        // The bridged handler body is kept verbatim (A4BleResult.body) and
        // decoded per op below.
        ("ble.result.", ["body"], "checked separately per op"),
        // `values` is always [false, true] for a boolean setting.
        ("settings.", ["accepted.pwm_mitigation.values"], "a Bool's accepted values carry no information"),
    ]

    // MARK: - The checker checks

    /// The key trace must report a field the model does not read.
    func testTraceReportsUnreadKeys() throws {
        let json = #"{"acked": true, "brand_new": {"x": 1}}"#
        let unread = try KeyTrace.unreadKeys(WireAcked.self, from: Data(json.utf8), snakeCase: true)
        XCTAssertEqual(unread, ["brand_new", "brand_new.x"])
    }

    /// Snake-case keys read through `convertFromSnakeCase`, nested arrays
    /// included, count as read.
    func testTraceFollowsSnakeCaseAndArrays() throws {
        let json = #"{"recordings": [{"id": "s1", "segment_count": 1, "total_bytes": 2, "state": "ready", "utc_fit": {"status": "ok"}}]}"#
        let unread = try KeyTrace.unreadKeys(WireRecordingList.self, from: Data(json.utf8), snakeCase: true)
        XCTAssertEqual(unread, [])
    }

    /// A missing required field fails the real decode the contracts run.
    func testMissingRequiredFieldFails() {
        let json = #"{"recordings": [{"id": "s1", "total_bytes": 2, "state": "ready"}]}"#
        XCTAssertThrowsError(try JSONDecoder.abundance.decode(WireRecordingList.self, from: Data(json.utf8)))
    }

    /// Build 40's out-of-order ack answer decodes to its own case, not
    /// `.segmentActive`, and is not retryable.
    func testOutOfOrderAckSampleIsAckOutOfOrder() throws {
        let envelope = try JSONDecoder.abundance.decode(WireErrorEnvelope.self, from: Self.data("ack.error.out-of-order.json"))
        XCTAssertEqual(ErrorCode(envelope.error.code), .ackOutOfOrder)
        XCTAssertFalse(envelope.error.retryable)
    }

    // MARK: - The test

    func testEverySampleHasAContractAndDecodes() throws {
        let files = try Self.sampleFiles()
        XCTAssertGreaterThan(files.count, 90, "expected the full sample set in \(Self.samplesDirectory.path)")
        var checked = 0
        for file in files {
            guard let contract = Self.contract(for: file) else {
                XCTFail("\(file): no contract. Map it in ContractSampleTests.contract(for:).")
                continue
            }
            do {
                var unread = try contract(try Self.data(file))
                for entry in Self.ignoredKeys where file.hasPrefix(entry.prefix) {
                    unread = unread.filter { path in
                        !entry.keys.contains { path == $0 || path.hasPrefix($0 + ".") || path.hasPrefix($0 + "[]") }
                    }
                }
                XCTAssert(
                    unread.isEmpty,
                    "\(file): keys the SDK model never reads: \(unread.sorted().joined(separator: ", "))"
                )
                checked += 1
            } catch {
                XCTFail("\(file): \(error)")
            }
        }
        XCTAssertEqual(checked, files.count)
    }

    // MARK: - Routing

    typealias Contract = @Sendable (Data) throws -> Set<String>

    // swiftlint:disable:next cyclomatic_complexity
    private static func contract(for file: String) -> Contract? {
        if file.hasSuffix(".jpg") { return jpeg }
        guard file.hasSuffix(".json") else { return nil }
        if file == "ble.vectors.json" { return { _ in try bleVectors(); return [] } }
        if file.hasPrefix("ble.advert.") { return advert }
        if file.hasPrefix("ble.command.") { return { try bleCommand($0) } }
        if file.hasPrefix("ble.info.") { return strict(A4BleInfo.self, snakeCase: false) }
        if file.hasPrefix("ble.result.") { return { try bleResult($0, file: file) } }
        if file.hasPrefix("event.") { return event }
        if let isError = try? json(file)["error"] is [String: Any], isError { return errorEnvelope }

        switch true {
        case file.hasPrefix("ack.ok"):
            return strict(WireAcked.self)
        case file.hasPrefix("capabilities."):
            return strict(WireIdentity.self) { identity in
                try expect(identity.firmwareNumber == 43, "firmware_number")
                try expect(!identity.capabilities.map(Capability.init).contains { if case .unknown = $0 { true } else { false } }, "capabilities")
            }
        case file.hasPrefix("device-log."):
            return strict(WireDeviceLog.self)
        case file.hasPrefix("device-reboot."), file.hasPrefix("device-shutdown."):
            return strict(WireAccepted.self)
        case file.hasPrefix("discard."):
            return strict(WireDiscarded.self)
        case file.hasPrefix("health."):
            return strict(DeviceHealth.self) { health in
                try expect(health.firmwareNumber == 43, "firmware_number")
            }
        case file.hasPrefix("logs.list"):
            return strict(WireLogList.self)
        case file.hasPrefix("manifest."):
            return strict(RecordingManifest.self) { manifest in
                try expect(manifest.unsupportedArtifactNames.isEmpty, "manifest lists artifacts the SDK refuses: \(manifest.unsupportedArtifactNames)")
                try expect(manifest.segments.allSatisfy { $0.kind == .dual }, "every 1.3 segment is dual-stream")
            }
        case file.hasPrefix("pair."):
            return strict(WirePairResponse.self) { try expect($0.firmwareNumber == 43, "firmware_number") }
        case file.hasPrefix("recording-start."), file.hasPrefix("recording-stop."):
            return strict(WireRecordingChange.self) { change in
                try expect(RecordingState(change.state) != .unknown, "recording state \(change.state)")
            }
        case file.hasPrefix("recordings.list"):
            return strict(WireRecordingList.self) { list in
                for session in list.recordings {
                    try expect(SessionState(session.state) != .unknown, "session state \(session.state)")
                    if let fit = session.utcFit {
                        try expect(fit.status != .unknown, "utc_fit status")
                        if fit.reason != nil, case .other(let raw) = fit.reasonCode {
                            throw ContractFailure("unknown utc_fit reason \(raw)")
                        }
                    }
                }
            }
        case file.hasPrefix("screener-moments."):
            return strict(WireScreenerMoments.self) { wire in
                for moment in wire.moments(receivedAt: Date()) {
                    for problem in moment.problems {
                        if case .unknown(let raw) = problem { throw ContractFailure("unknown screener problem \(raw)") }
                    }
                }
            }
        case file.hasPrefix("sd-eject."):
            return strict(WireChanged.self)
        case file.hasPrefix("settings."):
            return strict(DeviceSettings.self)
        case file.hasPrefix("status."):
            return strict(DeviceSnapshot.self) { try checkSnapshot($0) }
        case file.hasPrefix("storage."):
            return strict(StorageBreakdown.self)
        case file.hasPrefix("time."):
            return strict(TimeAnchor.self)
        case file.hasPrefix("token-refresh."):
            return strict(WireTokenRefresh.self)
        case file.hasPrefix("update-bundle."):
            return strict(FirmwareBundleReceipt.self)
        case file.hasPrefix("update-last-result."):
            return strict(UpdateResult.self) { result in
                if case .unknown(let raw) = result.status { throw ContractFailure("unknown update status \(raw)") }
                try expect(result.bundleNumber != nil, "bundle_number")
                // Card-only outcomes never reach the device-local result.
                try expect(result.status != .alreadyCurrent && result.status != .cardOlder, "no card-only status")
                try expect(!result.confirmed, "confirmed is card-only")
            }
        case file.hasPrefix("update-card-result."):
            // The update card's receipt (upgrade/results/<device_id>.json):
            // the same struct, read from the card rather than the API.
            return strict(UpdateResult.self) { result in
                if case .unknown(let raw) = result.status { throw ContractFailure("unknown update status \(raw)") }
                try expect(result.status == .alreadyCurrent || result.status == .cardOlder, "card-only status")
            }
        case file.hasPrefix("user-metadata."):
            return strict(LogArtifact.self)
        case file.hasPrefix("wifi.get"):
            // Only the SoftAP and station state are modelled (the same types
            // `DeviceSnapshot.network` uses).
            return strict(WifiStatusProbe.self)
        case file.hasPrefix("wifi-scan."):
            // Station mode is internal on 1.3 (POST /v1/wifi is always 409
            // station_disabled), so the SDK has no scan model on purpose.
            return { _ in [] }
        default:
            return nil
        }
    }

    // MARK: - Contracts

    /// Real decode (authoritative) + key trace (unread keys).
    private static func strict<T: Decodable & SendableMetatype>(
        _ type: T.Type,
        snakeCase: Bool = true,
        check: (@Sendable (T) throws -> Void)? = nil
    ) -> Contract {
        { data in
            let decoder = snakeCase ? JSONDecoder.abundance : JSONDecoder()
            let value = try decoder.decode(T.self, from: data)
            try check?(value)
            return try KeyTrace.unreadKeys(T.self, from: data, snakeCase: snakeCase)
        }
    }

    private static let errorEnvelope: Contract = strict(WireErrorEnvelope.self) { envelope in
        if case .unknown(let raw) = ErrorCode(envelope.error.code) {
            throw ContractFailure("error code \(raw) is not an ErrorCode case")
        }
        try expect(!envelope.error.message.isEmpty, "error message")
    }

    private static let event: Contract = strict(Envelope<LiveFrame>.self) { envelope in
        try expect(envelope.v == 1, "envelope v")
        guard let event = envelope.data.event else {
            throw ContractFailure("frame type \(envelope.data.type) does not map to an AbundanceEvent")
        }
        switch event {
        case .deviceError(let code, _, _):
            if case .unknown(let raw) = code { throw ContractFailure("event code \(raw) is not an EventCode case") }
        case .stateChanged(let snapshot, let source):
            try expect(source != .unknown, "state source")
            try checkSnapshot(snapshot)
        case .snapshot(let snapshot), .telemetry(let snapshot):
            try checkSnapshot(snapshot)
        default:
            break
        }
    }

    private static func checkSnapshot(_ snapshot: DeviceSnapshot) throws {
        try expect(snapshot.recordingState != .unknown, "recording.state \(snapshot.recording?.state ?? "nil")")
        try expect(snapshot.cameraState != .unknown, "camera.state \(snapshot.camera?.state ?? "nil")")
        try expect(snapshot.streamState != .unknown, "stream.state \(snapshot.stream?.state ?? "nil")")
        if let code = snapshot.recordingErrorCode { try expect(code != .unknown, "recording.error_code") }
        if let halt = snapshot.haltReason { try expect(halt != .unknown, "recording.halt_reason") }
        if let stop = snapshot.stopReason { try expect(stop != .unknown, "recording.stop_reason") }
        if let ble = snapshot.bleState { try expect(ble != .unknown, "ble.state") }
        if let phase = snapshot.publishingPhase { try expect(phase != .unknown, "publishing.phase") }
    }

    private static let jpeg: Contract = { data in
        let image = try ScreenerManager.decodeImage(data)
        try expect(image.width > 0 && image.height > 0, "jpeg dimensions")
        return []
    }

    private static let advert: Contract = { data in
        guard let sample = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let decoded = sample["decoded"] as? [String: Any],
              let hex = sample["manufacturer_data_hex"] as? String,
              let bytes = Data(hex: hex),
              let advert = A4Advert(manufacturerData: bytes)
        else { throw ContractFailure("advert does not parse") }
        func int(_ key: String) -> Int? { (decoded[key] as? NSNumber)?.intValue }
        func sentinel(_ key: String, _ none: Int) -> Int? { int(key).flatMap { $0 == none ? nil : $0 } }
        try expect(sample["manufacturer_id"] as? Int == Int(A4BleProtocol.manufacturerID), "manufacturer_id")
        try expect(sample["service_uuid"] as? String == A4BleProtocol.serviceUUID, "service_uuid")
        try expect(sample["local_name"] as? String == A4BleProtocol.localNamePrefix + advert.id8, "local_name")
        try expect(Int(advert.version) == int("version"), "version")
        try expect(advert.id8 == decoded["device_id_prefix"] as? String, "id8")
        try expect(Int(advert.flags.rawValue) == int("flags"), "flags")
        try expect(advert.sdFreeGB == int("sd_free_gb"), "sd_free_gb")
        try expect(advert.firmware == decoded["firmware"] as? String, "firmware")
        try expect(advert.recordingMinutes == int("recording_minutes"), "recording_minutes")
        try expect(advert.minutesSinceClockAnchor == sentinel("anchor_age_min", -1), "anchor_age_min")
        try expect(advert.handsInViewPercent == sentinel("hands_pct", -1), "hands_pct")
        try expect(advert.problemSince16.map(Int.init) == sentinel("problem_since_unix_mod_65536", 65535), "problem_since")
        let issues = int("screener_issues") ?? 0
        let expectedScreener = issues & 0x80 != 0 ? issues & 0x7F : nil
        try expect(advert.screener.map { Int($0.rawValue) } == expectedScreener, "screener_issues")
        return []
    }

    private static func bleVectors() throws {
        let v = try vectors
        guard let secret = v["secret"] as? String,
              let deviceID = v["device_id"] as? String,
              let nonce = v["nonce"] as? String,
              let ap = v["ap_ensure"] as? [String: String],
              let psk = v["psk"] as? [String: String],
              let commands = v["commands"] as? [[String: String]], !commands.isEmpty
        else { throw ContractFailure("vectors shape") }
        try expect(v["local_name"] as? String == A4BleProtocol.ssid(forDeviceID: deviceID), "local_name")
        try expect(String(decoding: A4BleProtocol.signedMessage(deviceID: deviceID, nonce: nonce, op: "ap_ensure"), as: UTF8.self) == ap["signed_message"], "ap_ensure message")
        try expect(A4BleProtocol.mac(secret: secret, deviceID: deviceID, nonce: nonce, op: "ap_ensure") == ap["mac"], "ap_ensure mac")
        try expect(A4BleProtocol.hex(A4BleProtocol.pskKey(secret: secret, deviceID: deviceID, nonce: nonce)) == psk["key_hex"], "psk key")
        try expect(try A4BleProtocol.decryptPSK(secret: secret, deviceID: deviceID, nonce: nonce, pskEnc: psk["psk_enc"] ?? "") == psk["plaintext"], "psk_enc")
        for row in commands {
            guard let op = row["op"] else { throw ContractFailure("command vector without op") }
            let args = row["args"].flatMap { $0.isEmpty ? nil : $0 }
            try expect(String(decoding: A4BleProtocol.signedMessage(deviceID: deviceID, nonce: nonce, op: op, args: args), as: UTF8.self) == row["signed_message"], "\(op) message")
            try expect(A4BleProtocol.mac(secret: secret, deviceID: deviceID, nonce: nonce, op: op, args: args) == row["mac"], "\(op) mac")
        }
    }

    /// The client's own writes: the op must be one the SDK sends, and the
    /// MAC must be reproducible from the test secret over the exact args.
    private static func bleCommand(_ data: Data) throws -> Set<String> {
        let v = try vectors
        guard let command = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let opName = command["op"] as? String,
              let nonce = command["nonce"] as? String,
              let mac = command["mac"] as? String,
              let secret = v["secret"] as? String,
              let deviceID = v["device_id"] as? String
        else { throw ContractFailure("command shape") }
        guard let op = A4BleOp(rawValue: opName) else { throw ContractFailure("op \(opName) is not an A4BleOp") }
        let args = try (command["args"] as? [String: Any]).map { try compactArgs($0, raw: data) }
        try expect(A4BleProtocol.mac(secret: secret, deviceID: deviceID, nonce: nonce, op: op.rawValue, args: args) == mac, "mac over \(args ?? "no args")")
        let written = A4BleProtocol.command(op: op.rawValue, nonce: nonce, mac: mac, args: args)
        try expect(written.count <= A4BleProtocol.maximumCommandBytes, "command fits one write")
        let unknown = Set(command.keys).subtracting(["op", "nonce", "args", "mac"])
        return unknown
    }

    /// Rebuilds the compact args string the firmware signed: keys in the
    /// order the sample lists them, integer values.
    private static func compactArgs(_ args: [String: Any], raw: Data) throws -> String {
        let text = String(decoding: raw, as: UTF8.self)
        guard let argsStart = text.range(of: "\"args\"") else { throw ContractFailure("args position") }
        let tail = text[argsStart.upperBound...]
        let ordered = args.keys.sorted { a, b in
            (tail.range(of: "\"\(a)\"")?.lowerBound ?? tail.endIndex) < (tail.range(of: "\"\(b)\"")?.lowerBound ?? tail.endIndex)
        }
        let fields = try ordered.map { key -> String in
            guard let number = args[key] as? NSNumber else { throw ContractFailure("non-numeric arg \(key)") }
            return "\"\(key)\":\(number.int64Value)"
        }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private static func bleResult(_ data: Data, file: String) throws -> Set<String> {
        let unread = try strict(A4BleResult.Wire.self, snakeCase: false)(data)
        let result = try A4BleResult.decode(data)
        try expect(["ok", "error", "pending", "none"].contains(result.state), "state \(result.state)")
        if let opName = result.op, !opName.isEmpty {
            try expect(A4BleOp(rawValue: opName) != nil, "op \(opName)")
        }
        let op = result.op.flatMap(A4BleOp.init(rawValue:))
        if result.state == "error" {
            let known = ["bad_request", "auth_failed", "unknown_op", "ap_failed", "ap_failed:busy", "local_api", "refused"]
            try expect(known.contains(result.error ?? ""), "BLE error \(result.error ?? "nil")")
            if result.error == "refused" {
                guard let body = result.body else { throw ContractFailure("refused without body") }
                _ = try errorEnvelope(body)
                if case .refused(_, _, let device?) = A4BleExchange.error(for: result, op: op ?? .recordStart) {
                    if case .device(let error) = device, case .unknown(let raw) = error.code {
                        throw ContractFailure("refused code \(raw) unknown")
                    }
                } else {
                    throw ContractFailure("refused result does not map to A4BleError.refused with a device error")
                }
            }
        }
        if result.state == "ok", let body = result.body {
            switch op {
            case .time: try expect(try strict(TimeAnchor.self)(body).isEmpty, "time body keys")
            case .recordStart, .recordStop: try expect(try strict(WireRecordingChange.self)(body).isEmpty, "record body keys")
            default: break
            }
        }
        if op == .apEnsure, result.state == "ok" {
            guard let ap = result.accessPoint, let enc = ap.pskEnc else { throw ContractFailure("ap_ensure ok without psk_enc") }
            let v = try vectors
            // The nonce is the one ble.command.ap-ensure.json was signed with; the password is from INDEX.ble.json's note.
            let password = try A4BleProtocol.decryptPSK(
                secret: v["secret"] as? String ?? "",
                deviceID: v["device_id"] as? String ?? "",
                nonce: try json("ble.command.ap-ensure.json")["nonce"] as? String ?? "",
                pskEnc: enc
            )
            try expect(password == "Fk3SessionPw9Abc7Xyz", "psk_enc opens to the session password")
            try expect(ap.ssid == A4BleProtocol.ssid(forDeviceID: v["device_id"] as? String ?? ""), "ssid")
        }
        return unread
    }

    private static func expect(_ condition: Bool, _ what: @autoclosure () -> String) throws {
        if !condition { throw ContractFailure("mismatch: \(what())") }
    }
}

/// `GET /v1/wifi` read with the SoftAP and station types the snapshot uses.
private struct WifiStatusProbe: Decodable {
    let ap: AccessPoint?
    let station: StationStatus?
}

struct ContractFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private extension Data {
    init?(hex: String) {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex) ?? hex.endIndex
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}
