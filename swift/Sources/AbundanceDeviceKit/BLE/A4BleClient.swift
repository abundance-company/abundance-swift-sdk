import Foundation

// MARK: - Transport seam

/// The two characteristics a link talks to.
enum A4BleCharacteristic: Sendable {
    case info
    case command
}

/// One open GATT link to an A4 with the service discovered. The device
/// serves one link at a time and stops advertising while connected, so a
/// link is opened per exchange and closed straight after.
protocol A4BleLink: Sendable {
    /// A full (long) read from offset 0.
    func read(_ characteristic: A4BleCharacteristic) async throws -> Data
    /// One write with response.
    func write(_ characteristic: A4BleCharacteristic, _ value: Data) async throws
    /// The largest value one ATT write carries on this link (MTU - 3).
    func maximumWriteLength() async -> Int
    func close() async
}

/// Scanning and link opening; CoreBluetooth in production, fakes in tests.
protocol A4BleTransport: Sendable {
    func scan() -> AsyncThrowingStream<A4Sighting, Error>
    func open(_ sighting: A4Sighting) async throws -> any A4BleLink
}

/// Clocks and sleep, injectable for tests.
struct A4BleClock: Sendable {
    var monotonicNanoseconds: @Sendable () -> UInt64
    var unixNanoseconds: @Sendable () -> Int64
    var sleep: @Sendable (Duration) async throws -> Void

    static let live = A4BleClock(
        monotonicNanoseconds: { DispatchTime.now().uptimeNanoseconds },
        unixNanoseconds: { Int64(Date().timeIntervalSince1970 * 1_000_000_000) },
        sleep: { try await Task.sleep(for: $0) }
    )
}

// MARK: - Retry policy

/// How a BLE call rides out link failures. Each attempt is a whole fresh
/// exchange (connect, Info read for a new nonce, command). The A4's
/// Bluetooth controller occasionally needs 10–20 s to recover after a
/// crash, so after the quick attempts the call keeps trying at a slower
/// pace until `window` has passed.
public struct A4BleRetryPolicy: Sendable, Equatable {
    /// Attempts made `quickDelay` apart before backing off.
    public var quickAttempts: Int
    public var quickDelay: Duration
    public var backoffDelay: Duration
    /// Delay after `ap_failed` (hostapd busy).
    public var apFailedDelay: Duration
    /// Keep trying until this much time has passed since the first attempt.
    public var window: Duration

    public init(
        quickAttempts: Int = 3,
        quickDelay: Duration = .seconds(1),
        backoffDelay: Duration = .seconds(4),
        apFailedDelay: Duration = .seconds(2),
        window: Duration = .seconds(60)
    ) {
        self.quickAttempts = quickAttempts
        self.quickDelay = quickDelay
        self.backoffDelay = backoffDelay
        self.apFailedDelay = apFailedDelay
        self.window = window
    }

    public static let `default` = A4BleRetryPolicy()
    /// One attempt, no retries.
    public static let none = A4BleRetryPolicy(quickAttempts: 1, window: .zero)

    /// Whether `error` after `attempt` (0-based) of `op` is worth another
    /// try, and after how long; `nil` to give up.
    func delay(after error: A4BleError, op: A4BleOp?, attempt: Int, elapsed: Duration) -> Duration? {
        let more = attempt + 1 < quickAttempts || elapsed < window
        guard more else { return nil }
        switch error {
        case .link:
            break
        case .resultLost:
            // A start whose answer was lost may have started: never repeat it
            // blind. Every other op is idempotent.
            if op == .recordStart { return nil }
        case .apFailed:
            return apFailedDelay
        case .commandFailed(_, let code) where code == "local_api":
            break
        default:
            return nil
        }
        return attempt + 1 < quickAttempts ? quickDelay : backoffDelay
    }
}

// MARK: - One exchange

/// The command flow over one open link: Info read → signed write → poll the
/// result. Pure apart from the link, so it is unit-tested with a fake.
struct A4BleExchange: Sendable {
    let link: any A4BleLink
    let clock: A4BleClock
    /// Result polling cadence; polling also keeps the device's idle-link
    /// reaper from cutting a long op.
    var pollInterval: Duration = .milliseconds(400)

    /// Reads Info (issuing a fresh nonce) and times the read.
    func readInfo() async throws -> (info: A4BleInfo, roundTripNanoseconds: UInt64) {
        let started = clock.monotonicNanoseconds()
        let data: Data
        do {
            data = try await link.read(.info)
        } catch let error as A4BleError {
            throw error
        } catch {
            throw A4BleError.link("Info read failed: \(error.localizedDescription)")
        }
        let finished = clock.monotonicNanoseconds()
        return (try A4BleInfo.decode(data), finished &- started)
    }

    /// Writes one signed command and polls until it settles. Any state but
    /// `ok` throws. Returns the result and the write's round trip.
    func send(
        info: A4BleInfo,
        secret: String,
        op: A4BleOp,
        args: String?,
        timeout: Duration
    ) async throws -> (result: A4BleResult, writeRoundTripNanoseconds: UInt64) {
        try await send(info: info, secret: secret, op: op, argsCandidates: [args], timeout: timeout)
    }

    /// Like `send(args:)`, but signs and sends the first candidate whose
    /// command fits one write on this link. Candidates go from most to least
    /// informative: the A4 does not reassemble long writes, and Apple
    /// devices usually negotiate an ATT MTU of 185 (182-byte writes), where
    /// a `time` command carrying `uncertainty_ns` does not fit.
    func send(
        info: A4BleInfo,
        secret: String,
        op: A4BleOp,
        argsCandidates: [String?],
        timeout: Duration
    ) async throws -> (result: A4BleResult, writeRoundTripNanoseconds: UInt64) {
        let limit = min(await link.maximumWriteLength(), A4BleProtocol.maximumCommandBytes)
        let candidates = argsCandidates.isEmpty ? [nil] : argsCandidates
        let commands = candidates.map {
            A4BleProtocol.signedCommand(secret: secret, deviceID: info.deviceID, nonce: info.nonce, op: op, args: $0)
        }
        guard let command = commands.first(where: { $0.count <= limit }) else {
            throw A4BleError.commandTooLong(bytes: commands.map(\.count).min() ?? 0, limit: limit)
        }
        let started = clock.monotonicNanoseconds()
        do {
            try await link.write(.command, command)
        } catch {
            // The ATT write may or may not have landed.
            throw A4BleError.resultLost(op: op.rawValue, "command write failed: \(error.localizedDescription)")
        }
        let writeRoundTrip = clock.monotonicNanoseconds() &- started
        let deadline = started &+ UInt64(max(0, timeout.nanoseconds))
        while true {
            let data: Data
            do {
                data = try await link.read(.command)
            } catch {
                throw A4BleError.resultLost(op: op.rawValue, "result read failed: \(error.localizedDescription)")
            }
            let result = try A4BleResult.decode(data)
            switch result.state {
            case "pending", "none":
                // "none": this link's write hasn't registered yet.
                guard clock.monotonicNanoseconds() < deadline else {
                    throw A4BleError.resultLost(op: op.rawValue, "still pending after \(timeout)")
                }
                try await clock.sleep(pollInterval)
            case "ok":
                return (result, writeRoundTrip)
            default:
                throw Self.error(for: result, op: op)
            }
        }
    }

    static func error(for result: A4BleResult, op: A4BleOp) -> A4BleError {
        let code = result.error ?? result.state
        switch code {
        case "auth_failed":
            return .authFailed
        case _ where code.hasPrefix("ap_failed"):
            return .apFailed(code)
        case "refused":
            let status = result.code ?? 0
            let mapped = result.body.map { DeviceConnection.error(status: status, body: $0) }
            return .refused(op: op.rawValue, status: status, error: mapped)
        default:
            return .commandFailed(op: op.rawValue, code: code)
        }
    }
}

extension Duration {
    var nanoseconds: Int64 {
        let (seconds, attoseconds) = components
        return seconds * 1_000_000_000 + attoseconds / 1_000_000_000
    }
}

// MARK: - Client

/// Talks to A4s over Bluetooth LE: finds them, turns their Wi-Fi on and
/// returns its credentials, sets the clock, and starts or stops recording
/// without joining Wi-Fi. Pairing and everything else stays on HTTP
/// (`AbundanceDevice`) after the Wi-Fi join; `A4Connector` runs the whole
/// onboarding.
///
/// Every call opens a link, does one exchange and closes it: the A4 serves
/// one link at a time and is invisible to other phones while connected.
///
/// Requires `NSBluetoothAlwaysUsageDescription` in the app's Info.plist.
/// The advert carries no service UUID, so scanning works in the foreground
/// only.
public final class A4BleClient: Sendable {
    private let transport: any A4BleTransport
    private let secrets: any CameraSecretProvider
    private let clock: A4BleClock
    /// Retry behavior for every call.
    public let retry: A4BleRetryPolicy
    let pollInterval: Duration
    /// The last `time` write round trip per unit (by advert id), sent as
    /// `previous_round_trip_ns` on that unit's next `setTime`.
    private let timeWriteRoundTrips = RoundTripCache()

    #if canImport(CoreBluetooth)
    /// A client on the system Bluetooth stack. Creating it does not prompt
    /// for Bluetooth permission; the first scan or call does.
    public convenience init(secrets: any CameraSecretProvider, retry: A4BleRetryPolicy = .default) {
        self.init(transport: CoreBluetoothTransport(), secrets: secrets, retry: retry)
    }
    #endif

    init(
        transport: any A4BleTransport,
        secrets: any CameraSecretProvider,
        retry: A4BleRetryPolicy = .default,
        clock: A4BleClock = .live,
        pollInterval: Duration = .milliseconds(400)
    ) {
        self.transport = transport
        self.secrets = secrets
        self.retry = retry
        self.clock = clock
        self.pollInterval = pollInterval
    }

    // MARK: Scanning

    /// Every A4 advert heard, as it arrives (several a second per unit;
    /// dedupe by `id8`). Ends with `A4BleError.bluetoothUnavailable` when
    /// Bluetooth is off or not allowed. Cancel the consuming task to stop.
    public func sightings() -> AsyncThrowingStream<A4Sighting, Error> {
        transport.scan()
    }

    /// Which unit `find` looks for.
    public enum Target: Sendable, Equatable {
        /// The strongest signal heard during the settle window.
        case nearest
        /// The unit whose device id (full UUID) this is.
        case deviceID(String)
        /// The unit with this SSID suffix / advert id (8 hex).
        case id8(String)
    }

    /// Scans until the target is heard. For `.nearest`, keeps listening for
    /// `settle` after the first A4 and returns the strongest. Throws
    /// `A4BleError.notFound` after `timeout`.
    public func find(
        _ target: Target = .nearest,
        timeout: Duration = .seconds(15),
        settle: Duration = .milliseconds(1500)
    ) async throws -> A4Sighting {
        let wanted: String? = switch target {
        case .nearest: nil
        case .deviceID(let id): A4BleProtocol.id8(ofDeviceID: id)
        case .id8(let id): id.lowercased()
        }
        let clock = self.clock
        let stream = transport.scan()
        let best = SightingBox()
        return try await withThrowingTaskGroup(of: A4Sighting?.self) { group in
            group.addTask {
                var firstAt: UInt64?
                for try await sighting in stream {
                    if let wanted {
                        if sighting.id8 == wanted { return sighting }
                        continue
                    }
                    best.offer(sighting)
                    let now = clock.monotonicNanoseconds()
                    if firstAt == nil { firstAt = now }
                    if let firstAt, now &- firstAt >= UInt64(max(0, settle.nanoseconds)) { return best.value }
                }
                return best.value
            }
            group.addTask {
                try await clock.sleep(timeout)
                // `.nearest` whose adverts stopped inside the settle window
                // still returns the strongest heard.
                return best.value
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let sighting = first else { throw A4BleError.notFound }
            return sighting
        }
    }

    private final class SightingBox: @unchecked Sendable {
        private let lock = NSLock()
        private var best: A4Sighting?
        var value: A4Sighting? { lock.withLock { best } }
        func offer(_ sighting: A4Sighting) {
            lock.withLock {
                if best == nil || sighting.rssi > best!.rssi || sighting.id8 == best!.id8 { best = sighting }
            }
        }
    }

    // MARK: Calls

    /// Reads Info without sending a command (the issued nonce goes unused).
    public func readInfo(_ sighting: A4Sighting) async throws -> A4BleInfo {
        try await withRetry(op: nil) {
            let link = try await self.transport.open(sighting)
            do {
                let (info, _) = try await A4BleExchange(link: link, clock: self.clock).readInfo()
                await link.close()
                try Self.check(info, matches: sighting)
                return info
            } catch {
                await link.close()
                throw error
            }
        }
    }

    /// Turns the unit's SoftAP on (it stays on until reboot) and returns the
    /// credentials to join it. Later calls while the AP is up return the
    /// same session password. The device waits up to 45 s for hostapd.
    ///
    /// - Parameters:
    ///   - expectedDeviceID: fail with `wrongDevice` unless Info reports this
    ///     device id (the sighting's id prefix is always checked).
    ///   - onStep: called with `.connecting`, `.readingInfo` and
    ///     `.enablingAccessPoint` on each attempt.
    public func ensureAccessPoint(
        _ sighting: A4Sighting,
        expectedDeviceID: String? = nil,
        onStep: (@Sendable (A4BleStep) -> Void)? = nil
    ) async throws -> A4AccessPointGrant {
        let (info, result, _, secret) = try await command(
            sighting, op: .apEnsure, expectedDeviceID: expectedDeviceID, timeout: .seconds(50), onStep: onStep
        )
        guard let ap = result.accessPoint, let sealed = ap.pskEnc else {
            throw A4BleError.apFailed("ap_ensure answered without psk_enc")
        }
        let password = try A4BleProtocol.decryptPSK(
            secret: secret, deviceID: info.deviceID, nonce: info.nonce, pskEnc: sealed
        )
        let ssid = ap.ssid ?? info.accessPoint?.ssid ?? A4BleProtocol.ssid(forDeviceID: info.deviceID)
        return A4AccessPointGrant(
            info: info,
            accessPoint: ap,
            wifi: A4WiFiCredentials(ssid: ssid, passphrase: password, bssid: ap.bssid, channel: ap.channel)
        )
    }

    /// Sets a clock anchor over Bluetooth (`POST /v1/time` run by the
    /// device). The claimed time is compensated by half the Info read's round
    /// trip (the write's own round trip is only known afterwards), and that
    /// whole round trip is claimed as the uncertainty.
    ///
    /// The `time` write's round trip brackets the moment the device takes
    /// the anchor. This client remembers it per unit and reports it as
    /// `previous_round_trip_ns` on that unit's next `setTime` (within 10
    /// minutes), so the device widens the earlier anchor's uncertainty to at
    /// least half of it, or drops it past 1 s. A recording start over Wi-Fi
    /// still needs its own fresh anchor (`RecordingControl` does that).
    @discardableResult
    public func setTime(_ sighting: A4Sighting, expectedDeviceID: String? = nil) async throws -> A4BleTimeAnchor {
        let clock = self.clock
        let estimate = EstimateBox()
        let previous = timeWriteRoundTrips.recent(for: sighting.id8, now: clock.monotonicNanoseconds())
        let (_, result, writeRoundTrip, _) = try await command(
            sighting, op: .time, expectedDeviceID: expectedDeviceID, timeout: .seconds(10),
            args: { infoRoundTrip in
                let rtt = max(infoRoundTrip, 1_000_000) // at least 1 ms
                estimate.value = Int64(min(rtt, UInt64(Int64.max)))
                let unixNs = clock.unixNanoseconds() &+ Int64(rtt / 2)
                // Most to least informative; the first that fits the link's
                // write size is sent. Without uncertainty_ns the device uses
                // its 1 s default; the HTTP POST /v1/time after the Wi-Fi
                // join tightens it.
                var candidates: [String?] = []
                if let previous {
                    candidates.append("{\"unix_ns\":\(unixNs),\"uncertainty_ns\":\(rtt),\"previous_round_trip_ns\":\(previous)}")
                }
                candidates.append("{\"unix_ns\":\(unixNs),\"uncertainty_ns\":\(rtt)}")
                candidates.append("{\"unix_ns\":\(unixNs)}")
                return candidates
            }
        )
        timeWriteRoundTrips.store(
            Int64(min(writeRoundTrip, UInt64(Int64.max))), for: sighting.id8, now: clock.monotonicNanoseconds()
        )
        struct Body: Decodable {
            let boot_id: String?
            let utc_unix_ns: Int64?
            let uncertainty_ns: Int64?
        }
        let body = result.body.flatMap { try? JSONDecoder().decode(Body.self, from: $0) }
        return A4BleTimeAnchor(
            bootID: body?.boot_id,
            utcUnixNanoseconds: body?.utc_unix_ns,
            uncertaintyNanoseconds: body?.uncertainty_ns,
            estimateRoundTripNanoseconds: estimate.value,
            writeRoundTripNanoseconds: Int64(min(writeRoundTrip, UInt64(Int64.max)))
        )
    }

    /// Starts recording (`POST /v1/recording/start` run by the device;
    /// identical preconditions, so a fresh clock anchor is needed first:
    /// call `setTime` right before). Not retried after a lost answer
    /// (`resultLost`). A `local_api` failure (the device handler stalled,
    /// which leaves the earlier anchor too old) is retried with `time` sent
    /// again before each try. A storage park shows up afterwards as advert
    /// flag `recorderHalted`. Returns the handler's HTTP status.
    @discardableResult
    public func startRecording(_ sighting: A4Sighting, expectedDeviceID: String? = nil) async throws -> Int {
        let (_, result, _, _) = try await command(
            sighting, op: .recordStart, expectedDeviceID: expectedDeviceID, timeout: .seconds(50),
            beforeRetry: { error in
                if case .commandFailed(_, "local_api") = error {
                    try await self.setTime(sighting, expectedDeviceID: expectedDeviceID)
                }
            }
        )
        // A real start always answers with the recording state. Firmware
        // 1.3.9 (build 39) and earlier answers ok with no body when the start
        // ran past its deadline and never began, so treat that as unknown, not started.
        guard result.body != nil else {
            throw A4BleError.resultLost(op: A4BleOp.recordStart.rawValue, "ok without a recording state")
        }
        return result.code ?? 200
    }

    /// Stops recording (`POST /v1/recording/stop` run by the device; can take
    /// minutes). Idempotent, so it is retried. A retry after a lost answer
    /// reads `.stopped` while the first stop is still tearing down, and
    /// `.wasIdle` once the unit is idle.
    @discardableResult
    public func stopRecording(_ sighting: A4Sighting, expectedDeviceID: String? = nil) async throws -> A4BleStopOutcome {
        let (_, result, _, _) = try await command(
            sighting, op: .recordStop, expectedDeviceID: expectedDeviceID, timeout: .seconds(190)
        )
        switch result.changed {
        case true?: return .stopped
        case false?: return .wasIdle
        case nil: return .unknown
        }
    }

    /// Reads the unit's stop report (Info `last_stop`) and, when `accept`
    /// says so, confirms it with `stop_seen` on the same link so the unit
    /// drops advert flag `stopReport`. Returns the report and whether it was
    /// confirmed; `nil` when there is none. Firmware 1.3.5+.
    public func takeStopReport(
        _ sighting: A4Sighting,
        expectedDeviceID: String? = nil,
        accept: @escaping @Sendable (A4BleStopReport) -> Bool = { _ in true }
    ) async throws -> (report: A4BleStopReport, confirmed: Bool)? {
        try await withRetry(op: .stopSeen) {
            let link = try await self.transport.open(sighting)
            do {
                let exchange = A4BleExchange(link: link, clock: self.clock, pollInterval: self.pollInterval)
                let (info, _) = try await exchange.readInfo()
                try Self.check(info, matches: sighting, expectedDeviceID: expectedDeviceID)
                guard let report = info.lastStop else {
                    await link.close()
                    return nil
                }
                guard accept(report) else {
                    await link.close()
                    return (report, false)
                }
                let secret = try await self.secret(for: info.deviceID)
                _ = try await exchange.send(
                    info: info, secret: secret, op: .stopSeen, args: "{\"seq\":\(report.seq)}", timeout: .seconds(10)
                )
                await link.close()
                return (report, true)
            } catch {
                await link.close()
                throw error
            }
        }
    }

    // MARK: Plumbing

    /// Last `time` write round trip per advert id, with when it was taken.
    private final class RoundTripCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (roundTrip: Int64, at: UInt64)] = [:]
        /// How long a remembered round trip still describes the unit's
        /// latest anchor well enough to report.
        static let maximumAge: UInt64 = 600_000_000_000

        func recent(for id8: String, now: UInt64) -> Int64? {
            lock.withLock {
                guard let entry = entries[id8], now &- entry.at <= Self.maximumAge else { return nil }
                return entry.roundTrip
            }
        }

        func store(_ roundTrip: Int64, for id8: String, now: UInt64) {
            lock.withLock { entries[id8] = (roundTrip, now) }
        }
    }

    private final class EstimateBox: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Int64 = 0
        var value: Int64 {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    /// One signed command with retries: open, Info, (secret), write, poll,
    /// close. Returns the Info, the ok result, the write round trip and the
    /// secret used.
    func command(
        _ sighting: A4Sighting,
        op: A4BleOp,
        expectedDeviceID: String?,
        timeout: Duration,
        args: (@Sendable (_ infoRoundTripNanoseconds: UInt64) -> [String?])? = nil,
        onStep: (@Sendable (A4BleStep) -> Void)? = nil,
        beforeRetry: (@Sendable (A4BleError) async throws -> Void)? = nil
    ) async throws -> (A4BleInfo, A4BleResult, UInt64, String) {
        try await withRetry(op: op, beforeRetry: beforeRetry) {
            onStep?(.connecting)
            let link = try await self.transport.open(sighting)
            do {
                let exchange = A4BleExchange(link: link, clock: self.clock, pollInterval: self.pollInterval)
                onStep?(.readingInfo)
                let (info, infoRoundTrip) = try await exchange.readInfo()
                try Self.check(info, matches: sighting, expectedDeviceID: expectedDeviceID)
                let secret = try await self.secret(for: info.deviceID)
                if op == .apEnsure { onStep?(.enablingAccessPoint) }
                let (result, writeRoundTrip) = try await exchange.send(
                    info: info, secret: secret, op: op, argsCandidates: args?(infoRoundTrip) ?? [nil], timeout: timeout
                )
                await link.close()
                return (info, result, writeRoundTrip, secret)
            } catch {
                await link.close()
                throw error
            }
        }
    }

    private func secret(for deviceID: String) async throws -> String {
        do {
            return try await secrets.cameraSecret(forDeviceID: deviceID)
        } catch {
            throw A4BleError.secretUnavailable(deviceID: deviceID, error.localizedDescription)
        }
    }

    static func check(_ info: A4BleInfo, matches sighting: A4Sighting, expectedDeviceID: String? = nil) throws {
        if let expectedDeviceID, info.deviceID.lowercased() != expectedDeviceID.lowercased() {
            throw A4BleError.wrongDevice(expected: expectedDeviceID, actual: info.deviceID)
        }
        guard sighting.matches(deviceID: info.deviceID) else {
            throw A4BleError.wrongDevice(expected: sighting.id8, actual: info.deviceID)
        }
    }

    /// `beforeRetry` runs after the delay, before the next attempt.
    private func withRetry<T: Sendable>(
        op: A4BleOp?,
        beforeRetry: (@Sendable (A4BleError) async throws -> Void)? = nil,
        _ body: @Sendable () async throws -> T
    ) async throws -> T {
        let started = clock.monotonicNanoseconds()
        var attempt = 0
        while true {
            do {
                return try await body()
            } catch let error as A4BleError {
                let elapsed = Duration.nanoseconds(Int64(min(clock.monotonicNanoseconds() &- started, UInt64(Int64.max))))
                guard let delay = retry.delay(after: error, op: op, attempt: attempt, elapsed: elapsed) else {
                    throw error
                }
                try await clock.sleep(delay)
                try await beforeRetry?(error)
                attempt += 1
            }
        }
    }
}

/// Progress inside one BLE call.
public enum A4BleStep: Sendable, Equatable {
    case connecting
    case readingInfo
    case enablingAccessPoint
}
