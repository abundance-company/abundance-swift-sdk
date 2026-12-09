import Foundation

/// How `A4Connector` gets an `AbundanceDevice` once the phone is on the
/// unit's Wi-Fi.
public enum A4Pairing: Sendable {
    /// First run: `AbundanceDevice.pair`. `clientID` must survive app
    /// restarts (pairing again with it replaces this client's older tokens).
    case pair(clientID: String, clientName: String)
    /// Later runs: `AbundanceDevice.connect` with stored credentials. The
    /// unit to look for is the one these credentials belong to.
    case reconnect(AbundanceCredentials)
}

/// Where onboarding is.
public enum A4ConnectStep: Sendable, Equatable {
    /// Listening for adverts.
    case scanning
    case found(A4Sighting)
    /// Connecting the GATT link and reading Info (fresh nonce).
    case readingInfo
    /// Signed `ap_ensure` sent; the unit may take up to ~45 s to bring
    /// hostapd up.
    case enablingAccessPoint
    /// Joining the SoftAP; `attempt` counts from 1.
    case joiningWiFi(ssid: String, attempt: Int)
    /// `GET /v1/health` on the gateway.
    case probing
    case pairing
    case connected
}

/// Typed failure per onboarding step.
public enum A4ConnectError: Error, Sendable {
    /// Bluetooth is off, not permitted, or unsupported.
    case bleUnavailable(String)
    /// No matching A4 was heard before the scan timeout.
    case notFound
    /// The unit refused the signed command (wrong camera secret), the app had
    /// no secret for it, or the link reached a different unit.
    case authFailed(String)
    /// The Bluetooth exchange failed, or the unit could not turn its SoftAP
    /// on.
    case apFailed(String)
    /// The phone did not get onto the SoftAP, or the unit did not answer
    /// there.
    case joinFailed(String)
    /// The unit answered on Wi-Fi but pairing (or reconnecting with the
    /// stored token) failed.
    case pairFailed(AbundanceError)
}

/// The result of onboarding: a live device handle plus what led to it.
public struct A4Connection: Sendable {
    /// Ready to use; `device.credentials` is what to persist for
    /// `A4Pairing.reconnect` / `AbundanceDevice.connect` next time.
    public let device: AbundanceDevice
    public let credentials: AbundanceCredentials
    /// This boot's SoftAP credentials (they change on reboot; don't persist).
    public let wifi: A4WiFiCredentials
    public let health: DeviceHealth
    public let sighting: A4Sighting
    /// Info as read on the link that turned the AP on.
    public let info: A4BleInfo
}

/// Progress or the final connection, for `A4Connector.connectionEvents`.
public enum A4ConnectEvent: Sendable {
    case step(A4ConnectStep)
    case connected(A4Connection)
}

/// Runs the whole onboarding since firmware 1.2 (Wi-Fi off at boot):
/// scan → Info → signed `ap_ensure` → join `SAI4-<id8>` with the session
/// password → health probe → pair (or reconnect).
///
/// ```swift
/// let connector = A4Connector(secrets: CameraSecretLookup { id in try await mySecrets.secret(for: id) })
/// let connection = try await connector.connect(.pair(clientID: installID, clientName: "Field iPhone")) { step in
///     print(step)
/// }
/// save(connection.credentials)
/// ```
///
/// Needs `NSBluetoothAlwaysUsageDescription` in Info.plist and, for the
/// default iOS joiner, the Hotspot Configuration entitlement.
public final class A4Connector: Sendable {
    /// Tuning for each step.
    public struct Options: Sendable {
        public var scanTimeout: Duration
        /// For `.nearest`: how long to keep listening after the first unit.
        public var scanSettle: Duration
        /// Wi-Fi join attempts. The device docs require at least 3, about
        /// 1.5 s apart: the first association right after the BLE link
        /// closes is sometimes rejected (shared radio).
        public var joinAttempts: Int
        public var joinRetryDelay: Duration
        /// `GET /v1/health` attempts (about 1 s apart) after each join.
        public var probeAttempts: Int
        public var host: String
        public var port: Int

        public init(
            scanTimeout: Duration = .seconds(15),
            scanSettle: Duration = .milliseconds(1500),
            joinAttempts: Int = 3,
            joinRetryDelay: Duration = .milliseconds(1500),
            probeAttempts: Int = 6,
            host: String = AbundanceDeviceFinder.gatewayHost,
            port: Int = AbundanceDeviceFinder.defaultPort
        ) {
            self.scanTimeout = scanTimeout
            self.scanSettle = scanSettle
            self.joinAttempts = joinAttempts
            self.joinRetryDelay = joinRetryDelay
            self.probeAttempts = probeAttempts
            self.host = host
            self.port = port
        }
    }

    /// The BLE client the connector uses; also usable directly for BLE time
    /// and record start/stop.
    public let ble: A4BleClient
    private let wifi: any WiFiJoiner
    public let options: Options
    private let probe: @Sendable (_ host: String, _ port: Int, _ attempts: Int) async -> DeviceHealth?
    private let attach: @Sendable (A4Pairing, _ host: String, _ port: Int) async throws -> AbundanceDevice
    private let sleep: @Sendable (Duration) async throws -> Void

    #if canImport(CoreBluetooth)
    /// - Parameters:
    ///   - secrets: your camera secret lookup; the SDK has no catalog.
    ///   - wifi: how to join the SoftAP; defaults to `defaultWiFiJoiner()`.
    public convenience init(
        secrets: any CameraSecretProvider,
        wifi: any WiFiJoiner = defaultWiFiJoiner(),
        retry: A4BleRetryPolicy = .default,
        options: Options = Options()
    ) {
        self.init(ble: A4BleClient(secrets: secrets, retry: retry), wifi: wifi, options: options)
    }
    #endif

    /// Uses an existing `A4BleClient`.
    public convenience init(ble: A4BleClient, wifi: any WiFiJoiner = defaultWiFiJoiner(), options: Options = Options()) {
        self.init(
            ble: ble, wifi: wifi, options: options,
            probe: { host, port, attempts in await AbundanceDeviceFinder.probe(host: host, port: port, attempts: attempts) },
            attach: { pairing, host, port in
                switch pairing {
                case let .pair(clientID, clientName):
                    try await AbundanceDevice.pair(host: host, port: port, clientID: clientID, clientName: clientName)
                case let .reconnect(credentials):
                    try await AbundanceDevice.connect(credentials: credentials)
                }
            },
            sleep: { try await Task.sleep(for: $0) }
        )
    }

    init(
        ble: A4BleClient,
        wifi: any WiFiJoiner,
        options: Options,
        probe: @escaping @Sendable (String, Int, Int) async -> DeviceHealth?,
        attach: @escaping @Sendable (A4Pairing, String, Int) async throws -> AbundanceDevice,
        sleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.ble = ble
        self.wifi = wifi
        self.options = options
        self.probe = probe
        self.attach = attach
        self.sleep = sleep
    }

    /// Onboards one unit. `target` defaults to the unit the reconnect
    /// credentials belong to, else the nearest. Throws `A4ConnectError`
    /// (or `CancellationError`).
    public func connect(
        _ pairing: A4Pairing,
        target: A4BleClient.Target? = nil,
        progress: (@Sendable (A4ConnectStep) -> Void)? = nil
    ) async throws -> A4Connection {
        let target = target ?? {
            if case let .reconnect(credentials) = pairing { return .deviceID(credentials.deviceID) }
            return .nearest
        }()
        let expectedDeviceID: String? = if case let .deviceID(id) = target { id } else { nil }

        // 1. Scan.
        progress?(.scanning)
        let sighting: A4Sighting
        do {
            sighting = try await ble.find(target, timeout: options.scanTimeout, settle: options.scanSettle)
        } catch {
            throw Self.mapBLE(error)
        }
        progress?(.found(sighting))

        // 2–3. Info + ap_ensure.
        let grant: A4AccessPointGrant
        do {
            grant = try await ble.ensureAccessPoint(sighting, expectedDeviceID: expectedDeviceID) { step in
                switch step {
                case .connecting: break
                case .readingInfo: progress?(.readingInfo)
                case .enablingAccessPoint: progress?(.enablingAccessPoint)
                }
            }
        } catch {
            throw Self.mapBLE(error)
        }

        // 4–5. Join, then prove it with the health probe; retry both.
        let health = try await joinAndProbe(grant, progress: progress)

        // 6. Pair or reconnect.
        progress?(.pairing)
        let device: AbundanceDevice
        do {
            device = try await attach(pairing, options.host, options.port)
        } catch let error as AbundanceError {
            throw A4ConnectError.pairFailed(error)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw A4ConnectError.pairFailed(.transport(error.localizedDescription))
        }
        let credentials = await device.credentials
        progress?(.connected)
        return A4Connection(
            device: device, credentials: credentials, wifi: grant.wifi,
            health: health, sighting: sighting, info: grant.info
        )
    }

    /// `connect` as a stream: `.step` events, then one `.connected`, or the
    /// stream throws `A4ConnectError`. Cancelling the consumer cancels the
    /// onboarding.
    public func connectionEvents(
        _ pairing: A4Pairing,
        target: A4BleClient.Target? = nil
    ) -> AsyncThrowingStream<A4ConnectEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let connection = try await self.connect(pairing, target: target) { step in
                        continuation.yield(.step(step))
                    }
                    continuation.yield(.connected(connection))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func joinAndProbe(
        _ grant: A4AccessPointGrant,
        progress: (@Sendable (A4ConnectStep) -> Void)?
    ) async throws -> DeviceHealth {
        let attempts = max(1, options.joinAttempts)
        var lastReason = "no answer"
        for attempt in 1...attempts {
            if attempt > 1 { try await sleep(options.joinRetryDelay) }
            try Task.checkCancellation()
            progress?(.joiningWiFi(ssid: grant.wifi.ssid, attempt: attempt))
            do {
                try await wifi.join(grant.wifi)
            } catch WiFiJoinError.userDenied {
                throw A4ConnectError.joinFailed("The Wi-Fi join was declined.")
            } catch WiFiJoinError.unsupportedPlatform {
                throw A4ConnectError.joinFailed("No Wi-Fi joiner on this platform; join \(grant.wifi.ssid) manually.")
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastReason = Self.describe(error)
                continue
            }
            progress?(.probing)
            guard let health = await probe(options.host, options.port, options.probeAttempts) else {
                lastReason = "joined, but \(options.host) did not answer"
                continue
            }
            guard health.deviceID.lowercased() == grant.info.deviceID.lowercased() else {
                // Another unit's network (the phone was still on it).
                lastReason = "reached \(health.deviceID), not \(grant.info.deviceID)"
                continue
            }
            return health
        }
        throw A4ConnectError.joinFailed("\(grant.wifi.ssid): \(lastReason) after \(attempts) attempts")
    }

    static func mapBLE(_ error: Error) -> Error {
        guard let error = error as? A4BleError else {
            if error is CancellationError { return error }
            return A4ConnectError.apFailed(describe(error))
        }
        switch error {
        case .bluetoothUnavailable(let reason):
            return A4ConnectError.bleUnavailable(reason)
        case .notFound:
            return A4ConnectError.notFound
        case .authFailed:
            return A4ConnectError.authFailed("The A4 refused this camera secret.")
        case let .secretUnavailable(deviceID, reason):
            return A4ConnectError.authFailed("No camera secret for \(deviceID): \(reason)")
        case let .wrongDevice(expected, actual):
            return A4ConnectError.authFailed("Reached \(actual), not \(expected).")
        case .malformed(let reason) where reason.contains("psk_enc"):
            return A4ConnectError.authFailed(reason)
        case .apFailed(let reason):
            return A4ConnectError.apFailed(reason)
        default:
            return A4ConnectError.apFailed(describe(error))
        }
    }

    static func describe(_ error: Error) -> String {
        switch error {
        case WiFiJoinError.joinFailed(let reason): reason
        case let error as A4BleError: String(describing: error)
        default: error.localizedDescription
        }
    }
}
