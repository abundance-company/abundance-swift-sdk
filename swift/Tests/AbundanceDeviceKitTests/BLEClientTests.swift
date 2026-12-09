import XCTest
@testable import AbundanceDeviceKit

/// The command flow and onboarding over fake BLE links: no radio, no Wi-Fi.
final class BLEClientTests: XCTestCase {
    private static let secret = "Ab12Cd34Ef56Gh78"
    private static let deviceID = "12345678-90ab-4cde-8f01-23456789abcd"
    private static let nonce = "00112233445566778899aabbccddeeff"
    private static let pskEnc = "AAECAwQFBgcICQoL3bYBKB2taN14bT8DwTY3egyPlyB8eC4bl0rMBJ6m+c1XqA0K"

    private static let infoJSON = """
    {"v":1,"device_id":"\(deviceID)","firmware":"1.3.6","firmware_number":36,"nonce":"\(nonce)",
     "ap":{"ssid":"SAI4-12345678","bssid":"56:31:23:00:00:01","channel":6,"up":false},
     "recording":"idle","camera":"ready","sd_free_gb":31,"time_synced":false}
    """
    private static let apOK = """
    {"op":"ap_ensure","state":"ok","ap":{"ssid":"SAI4-12345678","bssid":"56:31:23:00:00:01","channel":6,"up":true,"psk_enc":"\(pskEnc)"},"took_ms":900}
    """

    /// A scripted device: Info answers, then each result read pops the next
    /// scripted result (the last one repeats).
    final class FakeLink: A4BleLink, @unchecked Sendable {
        let lock = NSLock()
        var info: String
        var results: [String]
        var writes: [Data] = []
        var closed = false
        var mtu: Int
        var failInfoRead = false

        init(info: String, results: [String], mtu: Int = 512) {
            self.info = info
            self.results = results
            self.mtu = mtu
        }

        func read(_ characteristic: A4BleCharacteristic) async throws -> Data {
            try lock.withLock {
                switch characteristic {
                case .info:
                    if failInfoRead { throw A4BleError.link("ATT 0x0E") }
                    return Data(info.utf8)
                case .command:
                    let next = results.count > 1 ? results.removeFirst() : results[0]
                    return Data(next.utf8)
                }
            }
        }

        func write(_ characteristic: A4BleCharacteristic, _ value: Data) async throws {
            lock.withLock { writes.append(value) }
        }

        func maximumWriteLength() async -> Int { mtu }

        func close() async { lock.withLock { closed = true } }
    }

    final class FakeTransport: A4BleTransport, @unchecked Sendable {
        let lock = NSLock()
        var links: [FakeLink]
        var opened = 0
        var sightings: [A4Sighting]

        init(links: [FakeLink], sightings: [A4Sighting] = []) {
            self.links = links
            self.sightings = sightings
        }

        func scan() -> AsyncThrowingStream<A4Sighting, Error> {
            let sightings = lock.withLock { self.sightings }
            return AsyncThrowingStream { continuation in
                for s in sightings { continuation.yield(s) }
                // Stays open like a real scan.
            }
        }

        func open(_ sighting: A4Sighting) async throws -> any A4BleLink {
            lock.withLock {
                let link = links[min(opened, links.count - 1)]
                opened += 1
                return link
            }
        }
    }

    private static func sighting(_ id8: String = "12345678", rssi: Int = -60) -> A4Sighting {
        A4Sighting(peripheralID: UUID(), id8: id8, advert: nil, localName: "SAI4-\(id8)", rssi: rssi, seenAt: .now)
    }

    /// Retry and poll delays (all under 5 s) pass at once. A scan timeout
    /// (5 s and up in these tests) waits a real 500 ms instead: with a bare
    /// yield the timeout child of `find` could win the race against the scan
    /// child before it had read the fake sighting, failing the test with
    /// `notFound` under load. The wait is cancelled as soon as the scan wins.
    private static let instantClock = A4BleClock(
        monotonicNanoseconds: { DispatchTime.now().uptimeNanoseconds },
        unixNanoseconds: { 1_792_079_237_000_000_000 },
        sleep: { duration in
            if duration >= .seconds(5) {
                try await Task.sleep(for: .milliseconds(500))
            } else {
                await Task.yield()
            }
        }
    )

    private func client(_ transport: FakeTransport, secret: String = BLEClientTests.secret, retry: A4BleRetryPolicy = .default) -> A4BleClient {
        A4BleClient(
            transport: transport,
            secrets: CameraSecretLookup { id in
                XCTAssertEqual(id, Self.deviceID)
                return secret
            },
            retry: retry,
            clock: Self.instantClock,
            pollInterval: .zero
        )
    }

    // MARK: - ap_ensure

    func testEnsureAccessPointDecryptsSessionPassword() async throws {
        let link = FakeLink(info: Self.infoJSON, results: [#"{"op":"ap_ensure","state":"pending"}"#, Self.apOK])
        let transport = FakeTransport(links: [link])
        let grant = try await client(transport).ensureAccessPoint(Self.sighting())
        XCTAssertEqual(grant.wifi.ssid, "SAI4-12345678")
        XCTAssertEqual(grant.wifi.passphrase, "q7Rk2Vx9Lm4Tb8Wc3Nz6")
        XCTAssertFalse(grant.wifi.description.contains("q7Rk"))
        XCTAssertEqual(grant.info.firmwareNumber, 36)
        XCTAssertTrue(link.closed)
        XCTAssertEqual(link.writes.count, 1)
        let mac = A4BleProtocol.mac(secret: Self.secret, deviceID: Self.deviceID, nonce: Self.nonce, op: "ap_ensure")
        XCTAssertEqual(
            String(decoding: link.writes[0], as: UTF8.self),
            "{\"op\":\"ap_ensure\",\"nonce\":\"\(Self.nonce)\",\"mac\":\"\(mac)\"}"
        )
    }

    func testAuthFailureIsNotRetried() async {
        let link = FakeLink(info: Self.infoJSON, results: [#"{"op":"ap_ensure","state":"error","error":"auth_failed"}"#])
        let transport = FakeTransport(links: [link])
        do {
            _ = try await client(transport, secret: "wrong").ensureAccessPoint(Self.sighting())
            XCTFail("expected auth failure")
        } catch {
            XCTAssertEqual(error as? A4BleError, .authFailed)
        }
        XCTAssertEqual(transport.opened, 1)
    }

    func testLinkFailureRetriesWithFreshExchange() async throws {
        let flaky = FakeLink(info: Self.infoJSON, results: [Self.apOK])
        flaky.failInfoRead = true
        let good = FakeLink(info: Self.infoJSON, results: [Self.apOK])
        let transport = FakeTransport(links: [flaky, good])
        let grant = try await client(transport).ensureAccessPoint(Self.sighting())
        XCTAssertEqual(grant.wifi.passphrase, "q7Rk2Vx9Lm4Tb8Wc3Nz6")
        XCTAssertEqual(transport.opened, 2)
        XCTAssertTrue(flaky.closed)
    }

    func testWrongDeviceIsRejected() async {
        let link = FakeLink(info: Self.infoJSON, results: [Self.apOK])
        let transport = FakeTransport(links: [link])
        do {
            _ = try await client(transport).ensureAccessPoint(Self.sighting("aabbccdd"))
            XCTFail("expected wrong device")
        } catch {
            guard case .wrongDevice? = error as? A4BleError else { return XCTFail("got \(error)") }
        }
        XCTAssertTrue(link.writes.isEmpty)
    }

    func testMissingSecretSurfaces() async {
        let transport = FakeTransport(links: [FakeLink(info: Self.infoJSON, results: [Self.apOK])])
        let client = A4BleClient(
            transport: transport,
            secrets: CameraSecretLookup { _ in throw CancellationError() },
            clock: Self.instantClock,
            pollInterval: .zero
        )
        do {
            _ = try await client.ensureAccessPoint(Self.sighting())
            XCTFail("expected secretUnavailable")
        } catch {
            guard case .secretUnavailable(let id, _)? = error as? A4BleError else { return XCTFail("got \(error)") }
            XCTAssertEqual(id, Self.deviceID)
        }
    }

    func testCommandTooLongForMTU() async {
        let link = FakeLink(info: Self.infoJSON, results: [Self.apOK], mtu: 20)
        do {
            _ = try await client(FakeTransport(links: [link])).ensureAccessPoint(Self.sighting())
            XCTFail("expected commandTooLong")
        } catch {
            guard case .commandTooLong(_, 20)? = error as? A4BleError else { return XCTFail("got \(error)") }
        }
    }

    // MARK: - Bridged ops

    func testSetTimeSignsArgsExactlyAsSent() async throws {
        let link = FakeLink(info: Self.infoJSON, results: [
            #"{"op":"time","state":"ok","code":200,"body":{"time_synced":true,"boot_id":"b1","utc_unix_ns":1792079237000000000,"fpga_ns":5,"uncertainty_ns":2000000}}"#,
        ])
        let anchor = try await client(FakeTransport(links: [link])).setTime(Self.sighting())
        XCTAssertEqual(anchor.bootID, "b1")
        XCTAssertEqual(anchor.uncertaintyNanoseconds, 2_000_000)
        let command = try XCTUnwrap(JSONSerialization.jsonObject(with: link.writes[0]) as? [String: Any])
        XCTAssertEqual(command["op"] as? String, "time")
        let written = String(decoding: link.writes[0], as: UTF8.self)
        let argsStart = try XCTUnwrap(written.range(of: "\"args\":"))
        let argsEnd = try XCTUnwrap(written.range(of: ",\"mac\":"))
        let args = String(written[argsStart.upperBound..<argsEnd.lowerBound])
        XCTAssertTrue(args.hasPrefix("{\"unix_ns\":17920792370"))
        XCTAssertEqual(
            command["mac"] as? String,
            A4BleProtocol.mac(secret: Self.secret, deviceID: Self.deviceID, nonce: Self.nonce, op: "time", args: args)
        )
    }

    func testSetTimeReportsPreviousWriteRoundTrip() async throws {
        let ok = #"{"op":"time","state":"ok","code":200,"body":{"time_synced":true,"boot_id":"b1","utc_unix_ns":1792079237000000000,"uncertainty_ns":2000000}}"#
        let first = FakeLink(info: Self.infoJSON, results: [ok])
        let second = FakeLink(info: Self.infoJSON, results: [ok])
        let ble = client(FakeTransport(links: [first, second]))

        let anchor = try await ble.setTime(Self.sighting())
        _ = try await ble.setTime(Self.sighting())

        func args(_ link: FakeLink) throws -> [String: Any] {
            let command = try XCTUnwrap(JSONSerialization.jsonObject(with: link.writes[0]) as? [String: Any])
            return try XCTUnwrap(command["args"] as? [String: Any])
        }
        // The first sync has nothing to report; the second reports the first
        // write's round trip, which bracketed that anchor.
        XCTAssertNil(try args(first)["previous_round_trip_ns"])
        XCTAssertEqual(
            (try args(second)["previous_round_trip_ns"] as? NSNumber)?.int64Value,
            anchor.writeRoundTripNanoseconds
        )
    }

    /// Found on hardware 2026-11-16: a Mac (like most iPhones) negotiates an
    /// ATT MTU of 185, so writes are capped at 182 bytes and the full `time`
    /// command (195 bytes) did not fit. setTime must fall back to a shorter,
    /// still validly signed args form instead of failing.
    func testSetTimeFitsA182ByteLink() async throws {
        let link = FakeLink(info: Self.infoJSON, results: [
            #"{"op":"time","state":"ok","code":200,"body":{"time_synced":true,"boot_id":"b1","utc_unix_ns":1792079237000000000,"uncertainty_ns":1000000000}}"#,
        ], mtu: 182)
        let anchor = try await client(FakeTransport(links: [link])).setTime(Self.sighting())
        XCTAssertEqual(anchor.bootID, "b1")
        XCTAssertEqual(link.writes.count, 1)
        XCTAssertLessThanOrEqual(link.writes[0].count, 182)
        let written = String(decoding: link.writes[0], as: UTF8.self)
        let argsStart = try XCTUnwrap(written.range(of: "\"args\":"))
        let argsEnd = try XCTUnwrap(written.range(of: ",\"mac\":"))
        let args = String(written[argsStart.upperBound..<argsEnd.lowerBound])
        XCTAssertTrue(args.hasPrefix("{\"unix_ns\":"))
        let command = try XCTUnwrap(JSONSerialization.jsonObject(with: link.writes[0]) as? [String: Any])
        XCTAssertEqual(
            command["mac"] as? String,
            A4BleProtocol.mac(secret: Self.secret, deviceID: Self.deviceID, nonce: Self.nonce, op: "time", args: args)
        )
    }

    func testStopRecordingOutcome() async throws {
        let link = FakeLink(info: Self.infoJSON, results: [
            #"{"op":"record_stop","state":"pending"}"#,
            #"{"op":"record_stop","state":"ok","code":200,"body":{"changed":false,"state":"idle"}}"#,
        ])
        let outcome = try await client(FakeTransport(links: [link])).stopRecording(Self.sighting())
        XCTAssertEqual(outcome, .wasIdle)
    }

    func testStartRefusalCarriesHandlerError() async {
        let link = FakeLink(info: Self.infoJSON, results: [
            #"{"op":"record_start","state":"error","error":"refused","code":412,"body":{"error":{"code":"time_not_synced","message":"sync the clock first","retryable":true}}}"#,
        ])
        let transport = FakeTransport(links: [link])
        do {
            try await client(transport).startRecording(Self.sighting())
            XCTFail("expected refused")
        } catch {
            guard case let .refused(_, status, .device(deviceError)?)? = error as? A4BleError else { return XCTFail("got \(error)") }
            XCTAssertEqual(status, 412)
            XCTAssertEqual(deviceError.code, .timeNotSynced)
        }
        XCTAssertEqual(transport.opened, 1)
    }

    /// `local_api` on a start means the device handler stalled 45 s or more,
    /// so the anchor set before it is past the device's 30 s limit. The
    /// retry must send a fresh `time` first or it gets 412 `time_not_synced`.
    func testStartAfterLocalAPISendsTimeBeforeRetrying() async throws {
        let failed = FakeLink(info: Self.infoJSON, results: [
            #"{"op":"record_start","state":"error","error":"local_api","took_ms":45000}"#,
        ])
        let time = FakeLink(info: Self.infoJSON, results: [
            #"{"op":"time","state":"ok","code":200,"body":{"time_synced":true,"boot_id":"b1","utc_unix_ns":1792079237000000000,"uncertainty_ns":2000000}}"#,
        ])
        let started = FakeLink(info: Self.infoJSON, results: [
            #"{"op":"record_start","state":"ok","code":200,"body":{"changed":true,"state":"starting"}}"#,
        ])
        let transport = FakeTransport(links: [failed, time, started])
        let status = try await client(transport).startRecording(Self.sighting())
        XCTAssertEqual(status, 200)
        let ops = try [failed, time, started].flatMap(\.writes).map { write in
            try XCTUnwrap(JSONSerialization.jsonObject(with: write) as? [String: Any])["op"] as? String
        }
        XCTAssertEqual(ops, ["record_start", "time", "record_start"])
    }

    func testStartAfterLocalAPIHonoursNoRetryPolicy() async {
        let failed = FakeLink(info: Self.infoJSON, results: [
            #"{"op":"record_start","state":"error","error":"local_api","took_ms":45000}"#,
        ])
        let transport = FakeTransport(links: [failed])
        do {
            try await client(transport, retry: .none).startRecording(Self.sighting())
            XCTFail("expected local_api")
        } catch {
            guard case .commandFailed(_, "local_api")? = error as? A4BleError else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(transport.opened, 1)
    }

    /// A start that keeps failing with `local_api` is retried within the
    /// policy, with a fresh `time` before each try.
    func testStartRetriesLocalAPIWithinPolicyWithFreshTime() async throws {
        let localAPI = #"{"op":"record_start","state":"error","error":"local_api","took_ms":5}"#
        let timeOK = #"{"op":"time","state":"ok","code":200,"body":{"time_synced":true,"boot_id":"b1","utc_unix_ns":1792079237000000000,"uncertainty_ns":2000000}}"#
        let links = [
            FakeLink(info: Self.infoJSON, results: [localAPI]),
            FakeLink(info: Self.infoJSON, results: [timeOK]),
            FakeLink(info: Self.infoJSON, results: [localAPI]),
            FakeLink(info: Self.infoJSON, results: [timeOK]),
            FakeLink(info: Self.infoJSON, results: [#"{"op":"record_start","state":"ok","code":200,"body":{"changed":true,"state":"starting"}}"#]),
        ]
        let status = try await client(FakeTransport(links: links)).startRecording(Self.sighting())
        XCTAssertEqual(status, 200)
        let ops = try links.flatMap(\.writes).map { write in
            try XCTUnwrap(JSONSerialization.jsonObject(with: write) as? [String: Any])["op"] as? String
        }
        XCTAssertEqual(ops, ["record_start", "time", "record_start", "time", "record_start"])
    }

    func testStartOkWithoutBodyIsNotSuccess() async {
        // Firmware 1.3.9 (build 39) and earlier reports a start that ran past
        // its deadline as ok with no body, though nothing started.
        let link = FakeLink(info: Self.infoJSON, results: [
            #"{"op":"record_start","state":"ok","code":200,"took_ms":45000}"#,
        ])
        let transport = FakeTransport(links: [link])
        do {
            try await client(transport).startRecording(Self.sighting())
            XCTFail("expected resultLost")
        } catch {
            guard case .resultLost? = error as? A4BleError else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(transport.opened, 1)
    }

    func testStartWithLostAnswerIsNotRepeated() async {
        let link = FakeLink(info: Self.infoJSON, results: [#"{"op":"record_start","state":"pending"}"#])
        let transport = FakeTransport(links: [link])
        let client = A4BleClient(
            transport: transport,
            secrets: CameraSecretLookup { _ in Self.secret },
            clock: A4BleClock(
                monotonicNanoseconds: Self.steppingClock(),
                unixNanoseconds: { 1 },
                sleep: { _ in await Task.yield() }
            ),
            pollInterval: .zero
        )
        do {
            try await client.startRecording(Self.sighting())
            XCTFail("expected resultLost")
        } catch {
            guard case .resultLost? = error as? A4BleError else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(transport.opened, 1)
    }

    func testTakeStopReportConfirmsWithSeq() async throws {
        let info = Self.infoJSON.replacingOccurrences(
            of: #""time_synced":false}"#,
            with: #""time_synced":false,"last_stop":{"seq":41,"session":"s1","reason":"power","started_at":"","seconds":975}}"#
        )
        let link = FakeLink(info: info, results: [#"{"op":"stop_seen","state":"ok"}"#])
        let taken = try await client(FakeTransport(links: [link])).takeStopReport(Self.sighting())
        XCTAssertEqual(taken?.report.seq, 41)
        XCTAssertEqual(taken?.confirmed, true)
        XCTAssertTrue(String(decoding: link.writes[0], as: UTF8.self).contains(#""args":{"seq":41}"#))
    }

    // MARK: - Scan

    func testFindByDeviceID() async throws {
        let transport = FakeTransport(links: [], sightings: [Self.sighting("aabbccdd", rssi: -40), Self.sighting()])
        let found = try await client(transport).find(.deviceID(Self.deviceID), timeout: .seconds(5))
        XCTAssertEqual(found.id8, "12345678")
    }

    func testFindTimesOut() async {
        let transport = FakeTransport(links: [], sightings: [Self.sighting("aabbccdd")])
        do {
            _ = try await client(transport).find(.id8("12345678"), timeout: .milliseconds(10))
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? A4BleError, .notFound)
        }
    }

    // MARK: - Connector

    final class Joins: WiFiJoiner, @unchecked Sendable {
        let lock = NSLock()
        var joined: [A4WiFiCredentials] = []
        func join(_ credentials: A4WiFiCredentials) async throws {
            lock.withLock { joined.append(credentials) }
        }
    }

    final class Steps: @unchecked Sendable {
        let lock = NSLock()
        var all: [A4ConnectStep] = []
        func add(_ step: A4ConnectStep) { lock.withLock { all.append(step) } }
    }

    private func connector(
        _ transport: FakeTransport,
        joins: Joins,
        probe: @escaping @Sendable (String, Int, Int) async -> DeviceHealth?
    ) -> A4Connector {
        A4Connector(
            ble: client(transport),
            wifi: joins,
            options: .init(scanTimeout: .seconds(5), scanSettle: .zero),
            probe: probe,
            attach: { _, host, _ in throw AbundanceError.transport("no device at \(host) in tests") },
            sleep: { _ in }
        )
    }

    func testConnectorRunsStepsAndMapsPairFailure() async {
        let transport = FakeTransport(links: [FakeLink(info: Self.infoJSON, results: [Self.apOK])], sightings: [Self.sighting()])
        let joins = Joins()
        let steps = Steps()
        let connector = connector(transport, joins: joins) { host, _, _ in
            DeviceHealth(deviceID: Self.deviceID, firmwareVersion: "1.3.6", firmwareNumber: 36, host: host)
        }
        do {
            _ = try await connector.connect(.pair(clientID: "c", clientName: "n")) { steps.add($0) }
            XCTFail("expected pairFailed")
        } catch {
            guard case .pairFailed? = error as? A4ConnectError else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(joins.joined.map(\.passphrase), ["q7Rk2Vx9Lm4Tb8Wc3Nz6"])
        XCTAssertEqual(steps.all.first, .scanning)
        XCTAssertTrue(steps.all.contains(.readingInfo))
        XCTAssertTrue(steps.all.contains(.enablingAccessPoint))
        XCTAssertTrue(steps.all.contains(.joiningWiFi(ssid: "SAI4-12345678", attempt: 1)))
        XCTAssertEqual(steps.all.last, .pairing)
    }

    func testConnectorRetriesJoinThenFails() async {
        let transport = FakeTransport(links: [FakeLink(info: Self.infoJSON, results: [Self.apOK])], sightings: [Self.sighting()])
        let joins = Joins()
        let connector = connector(transport, joins: joins) { _, _, _ in nil }
        do {
            _ = try await connector.connect(.pair(clientID: "c", clientName: "n"))
            XCTFail("expected joinFailed")
        } catch {
            guard case .joinFailed? = error as? A4ConnectError else { return XCTFail("got \(error)") }
        }
        XCTAssertEqual(joins.joined.count, 3)
    }

    func testConnectorMapsAuthFailure() async {
        let transport = FakeTransport(
            links: [FakeLink(info: Self.infoJSON, results: [#"{"op":"ap_ensure","state":"error","error":"auth_failed"}"#])],
            sightings: [Self.sighting()]
        )
        let connector = connector(transport, joins: Joins()) { _, _, _ in nil }
        do {
            _ = try await connector.connect(.pair(clientID: "c", clientName: "n"))
            XCTFail("expected authFailed")
        } catch {
            guard case .authFailed? = error as? A4ConnectError else { return XCTFail("got \(error)") }
        }
    }

    /// Each reading advances 1 s, so polling passes any deadline quickly.
    private static func steppingClock() -> @Sendable () -> UInt64 {
        final class Counter: @unchecked Sendable {
            let lock = NSLock()
            var value: UInt64 = 0
        }
        let counter = Counter()
        return {
            counter.lock.withLock {
                counter.value += 1_000_000_000
                return counter.value
            }
        }
    }
}
