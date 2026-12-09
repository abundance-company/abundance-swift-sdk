import Foundation

/// The handle everything hangs off. Get one with `pair` (first run) or
/// `connect` (every later run), then use the capability managers.
///
/// Supports firmware 1.3.x.
public actor AbundanceDevice {
    public nonisolated let deviceID: String
    public nonisolated let firmwareVersion: String
    /// The firmware's build number (`firmware_number`); nil for a build
    /// without one. Update decisions compare build numbers.
    public nonisolated let firmwareNumber: Int?
    public nonisolated let grantedCapabilities: Set<Capability>

    /// Live event stream — requires `metrics`.
    public nonisolated let events: DeviceEvents
    /// Start/stop capture, clock anchoring included — requires `control`.
    public nonisolated let recording: RecordingControl
    /// Live H.265 viewfinder; requires `control`.
    public nonisolated let preview: PreviewStream
    /// Device-wide capture settings; requires `metrics` to read and `config`
    /// to change.
    public nonisolated let settings: SettingsControl
    /// The recordings on the card: listing, logs, discard, and phone offload
    /// for the sessions the device still serves; requires `offload`.
    public nonisolated let recordings: SessionOffload
    /// Storage breakdown, reboot, shutdown, SD eject, firmware update;
    /// requires `control` (`metrics` for storage and the update verdict).
    /// A bundle upload first sends a clock anchor (`POST /v1/time`) so the
    /// device records when the bundle arrived.
    public nonisolated let maintenance: Maintenance
    /// Live screener pictures (hands out of view, device set down, covered,
    /// dark, blurred or frozen picture); requires `control`.
    public nonisolated let screener: ScreenerManager

    private let connection: DeviceConnection
    private var storedCredentials: AbundanceCredentials

    private init(
        connection: DeviceConnection,
        credentials: AbundanceCredentials,
        firmwareVersion: String,
        firmwareNumber: Int?
    ) {
        self.connection = connection
        self.storedCredentials = credentials
        self.deviceID = credentials.deviceID
        self.firmwareVersion = firmwareVersion
        self.firmwareNumber = firmwareNumber.flatMap { $0 > 0 ? $0 : nil }
        self.grantedCapabilities = credentials.capabilities
        // One TimeSync for recording and maintenance, so every anchor this
        // handle sends belongs to one round-trip correction chain.
        let time = TimeSync(connection: connection)
        self.recording = RecordingControl(connection: connection, time: time)
        self.events = DeviceEvents(broadcaster: EventBroadcaster(connection: connection))
        self.preview = PreviewStream(connection: connection)
        self.settings = SettingsControl(connection: connection)
        self.recordings = SessionOffload(
            connection: connection,
            firmware: FirmwareBuild(version: firmwareVersion, number: firmwareNumber)
        )
        self.maintenance = Maintenance(connection: connection, time: time)
        self.screener = ScreenerManager(connection: connection)
    }

    /// The running firmware as a comparable build (version + build number).
    /// Compare it with a bundle's build via `FirmwareBuild.isNewer(than:)`;
    /// the device itself decides updates by build number.
    public nonisolated var firmwareBuild: FirmwareBuild {
        FirmwareBuild(version: firmwareVersion, number: firmwareNumber)
    }

    // MARK: - Entry points

    /// First run: pairs this client and returns a live handle. Being on the
    /// device's SoftAP is the access check — there is no other secret. The
    /// SoftAP is off until a phone enables it over Bluetooth, which also
    /// hands over its per-boot password.
    ///
    /// `clientID` must survive app restarts: pairing again with the same id
    /// replaces this client's older tokens (how you recover from a lost
    /// token), while a different id adds a peer — the device holds 8 and
    /// evicts the oldest.
    public static func pair(
        host: String,
        port: Int = 8443,
        clientID: String,
        clientName: String
    ) async throws -> AbundanceDevice {
        let connection = DeviceConnection(baseURL: baseURL(host: host, port: port), token: nil)
        struct PairRequest: Encodable {
            let clientId: String
            let clientName: String
        }
        let response: WirePairResponse = try await connection.send(
            "POST", "/v1/pair",
            body: PairRequest(clientId: clientID, clientName: clientName)
        )
        await connection.setToken(response.sessionToken)
        let credentials = AbundanceCredentials(
            deviceID: response.deviceId,
            host: host,
            port: port,
            sessionToken: response.sessionToken,
            // The expiry is on the device's clock, which can be months off.
            tokenExpiresAt: await connection.localDate(forDeviceUnixSeconds: Int64(response.tokenExpiresAt)),
            capabilities: Set(response.capabilities.map(Capability.init))
        )
        return AbundanceDevice(
            connection: connection,
            credentials: credentials,
            firmwareVersion: response.firmwareVersion,
            firmwareNumber: response.firmwareNumber
        )
    }

    /// Every later run: re-attaches with stored credentials. The fail-fast
    /// gate — one authenticated `GET /v1/capabilities` proves the device is
    /// reachable, the token is live, and reads the firmware build before any
    /// other call. The handle's capabilities are the set that route reports:
    /// what the device grants at pairing (all four on 1.3.x), not something
    /// the device reads from this token.
    ///
    /// Throws `.device(.unauthorized)` when the token has expired — pair
    /// again with the same `clientID` to replace it.
    public static func connect(credentials: AbundanceCredentials) async throws -> AbundanceDevice {
        let connection = DeviceConnection(
            baseURL: credentials.baseURL,
            token: credentials.sessionToken
        )
        let identity: WireIdentity = try await connection.get("/v1/capabilities")
        guard identity.deviceId == credentials.deviceID else {
            // A different device answering on the same gateway IP must not be
            // silently adopted under the stored identity.
            throw AbundanceError.transport(
                "device at \(credentials.host) is \(identity.deviceId), not the paired \(credentials.deviceID)"
            )
        }
        let refreshed = AbundanceCredentials(
            deviceID: credentials.deviceID,
            host: credentials.host,
            port: credentials.port,
            sessionToken: credentials.sessionToken,
            tokenExpiresAt: credentials.tokenExpiresAt,
            capabilities: Set(identity.capabilities.map(Capability.init))
        )
        return AbundanceDevice(
            connection: connection,
            credentials: refreshed,
            firmwareVersion: identity.firmwareVersion,
            firmwareNumber: identity.firmwareNumber
        )
    }

    #if canImport(CoreBluetooth)
    /// The whole onboarding in one call: finds the unit over Bluetooth,
    /// signs `ap_ensure` with its camera secret to turn on its Wi-Fi and get
    /// the per-boot password, joins `SAI4-<id8>`, then pairs (first run) or
    /// reconnects (stored credentials). Wi-Fi is off at boot on firmware
    /// 1.3.x, so this is the normal way in; `pair`/`connect` alone work only
    /// when the phone is already on the unit's Wi-Fi.
    ///
    /// For progress, a specific unit, or BLE-only control (time, record
    /// start/stop), use `A4Connector` directly.
    ///
    /// - Parameters:
    ///   - pairing: `.pair(clientID:clientName:)` or `.reconnect(credentials)`.
    ///   - secrets: maps a device id to its camera secret; the SDK has none built in.
    ///   - wifi: how to join the SoftAP; defaults to the platform joiner.
    /// - Throws: `A4ConnectError`.
    public static func connectOverBluetooth(
        _ pairing: A4Pairing,
        secrets: any CameraSecretProvider,
        wifi: any WiFiJoiner = defaultWiFiJoiner(),
        progress: (@Sendable (A4ConnectStep) -> Void)? = nil
    ) async throws -> A4Connection {
        let connector = A4Connector(secrets: secrets, wifi: wifi)
        return try await connector.connect(pairing, progress: progress)
    }
    #endif

    // MARK: - Credentials

    /// The current credentials, including any refreshed token — persist these
    /// after `refreshToken`.
    public var credentials: AbundanceCredentials { storedCredentials }

    /// Issues a new session token with the same capabilities and a later
    /// expiry (`POST /v1/token/refresh`). Tokens last 30 days.
    @discardableResult
    public func refreshToken() async throws -> AbundanceCredentials {
        let response: WireTokenRefresh = try await connection.post("/v1/token/refresh")
        await connection.setToken(response.sessionToken)
        storedCredentials = AbundanceCredentials(
            deviceID: storedCredentials.deviceID,
            host: storedCredentials.host,
            port: storedCredentials.port,
            sessionToken: response.sessionToken,
            tokenExpiresAt: await connection.localDate(forDeviceUnixSeconds: Int64(response.tokenExpiresAt)),
            capabilities: Set(response.capabilities.map(Capability.init))
        )
        return storedCredentials
    }

    /// Refreshes only when the token expires within `margin` (default 7
    /// days) — call on every launch and persist the result.
    @discardableResult
    public func refreshTokenIfNeeded(
        expiringWithin margin: Duration = .seconds(7 * 86_400)
    ) async throws -> AbundanceCredentials {
        let horizon = Date.now.addingTimeInterval(TimeInterval(margin.components.seconds))
        guard storedCredentials.tokenExpiresAt <= horizon else { return storedCredentials }
        return try await refreshToken()
    }

    // MARK: - Device-level calls

    /// The full device state in one response (`GET /v1/status`). Requires
    /// `metrics`.
    public func status() async throws -> DeviceSnapshot {
        try await connection.get("/v1/status")
    }

    /// Identity, firmware build, and the capability set the device grants at
    /// pairing (`GET /v1/capabilities`) — the compatibility gate. Requires
    /// `metrics`.
    public func identity() async throws -> DeviceIdentity {
        let identity: WireIdentity = try await connection.get("/v1/capabilities")
        return DeviceIdentity(identity)
    }

    /// Tail of the device's black-box event log (`GET /v1/device-log`),
    /// oldest first. Diagnostic text, not a stable contract — display it,
    /// don't parse it. `lines` is 1...500. Requires `metrics`.
    public func deviceLog(lines: Int = 100) async throws -> [String] {
        let response: WireDeviceLog = try await connection.get("/v1/device-log?n=\(lines)")
        return response.lines
    }

    private static func baseURL(host: String, port: Int) -> URL {
        guard let url = URL(string: "http://\(host):\(port)") else {
            preconditionFailure("unbuildable base URL for host \(host)")
        }
        return url
    }
}
