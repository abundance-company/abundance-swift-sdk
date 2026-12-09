import Foundation

/// The device answering `GET /v1/health` — unauthenticated identity, usable
/// before pairing.
public struct DeviceHealth: Sendable, Equatable, Decodable {
    public let deviceID: String
    public let firmwareVersion: String
    /// Firmware build number (updates are decided by it); `nil` when the
    /// firmware doesn't report one.
    public let firmwareNumber: Int?
    /// The `status` field (`ok`); `nil` when built by hand.
    public let status: String?
    /// Where the device answered. Decoding sets the SoftAP gateway; `probe`
    /// sets the host it probed.
    public let host: String

    public init(deviceID: String, firmwareVersion: String, firmwareNumber: Int? = nil, status: String? = nil, host: String) {
        self.deviceID = deviceID
        self.firmwareVersion = firmwareVersion
        self.firmwareNumber = firmwareNumber
        self.status = status
        self.host = host
    }

    /// The wire spelling of `deviceID`.
    public var deviceId: String { deviceID }

    private enum CodingKeys: String, CodingKey {
        // As `JSONDecoder.abundance` converts the snake_case wire keys.
        case deviceId, firmwareVersion, firmwareNumber, status
    }

    /// Decodes a `GET /v1/health` body with `JSONDecoder.abundance`
    /// (snake_case conversion).
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try c.decode(String.self, forKey: .deviceId)
        firmwareVersion = try c.decode(String.self, forKey: .firmwareVersion)
        firmwareNumber = try c.decodeIfPresent(Int.self, forKey: .firmwareNumber)
        status = try c.decodeIfPresent(String.self, forKey: .status)
        host = AbundanceDeviceFinder.gatewayHost
    }

    func at(host: String) -> DeviceHealth {
        DeviceHealth(deviceID: deviceID, firmwareVersion: firmwareVersion, firmwareNumber: firmwareNumber, status: status, host: host)
    }
}

/// Finding an A4 on its own Wi-Fi.
///
/// Since firmware 1.2 the A4's SoftAP is off at boot and its password is a
/// per-boot session password, handed out only over Bluetooth to a phone that
/// signs `ap_ensure` with the unit's camera secret. There is no fixed Wi-Fi
/// passphrase. Use `A4Connector` for the whole flow (scan, `ap_ensure`, join,
/// probe, pair), or `A4BleClient.ensureAccessPoint` plus a `WiFiJoiner` to
/// do the steps yourself; this type holds the network constants and the
/// health probe.
public enum AbundanceDeviceFinder {
    /// Wire constant: the SoftAP SSID (and BLE local name) is
    /// `SAI4-<first 8 hex of the device id>`.
    public static let ssidPrefix = A4BleProtocol.localNamePrefix
    /// The SoftAP gateway, where the device API listens.
    public static let gatewayHost = "192.168.42.1"
    /// The device API port.
    public static let defaultPort = 8443

    /// The SSID of the unit with `deviceID`.
    public static func ssid(forDeviceID deviceID: String) -> String {
        A4BleProtocol.ssid(forDeviceID: deviceID)
    }

    #if canImport(NetworkExtension) && os(iOS)
    /// Joins the SoftAP with credentials from `A4BleClient.ensureAccessPoint`
    /// (iOS asks the user to confirm on each join). Requires the Hotspot
    /// Configuration entitlement. See `HotspotWiFiJoiner`.
    public static func joinDeviceNetwork(_ credentials: A4WiFiCredentials) async throws {
        try await HotspotWiFiJoiner().join(credentials)
    }
    #endif

    /// `GET /v1/health` on the SoftAP gateway, retried about once a second —
    /// right after the Wi-Fi join, DHCP may not have settled yet.
    public static func probe(
        host: String = gatewayHost,
        port: Int = defaultPort,
        attempts: Int = 8
    ) async -> DeviceHealth? {
        guard let url = URL(string: "http://\(host):\(port)/v1/health") else { return nil }
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2
        config.waitsForConnectivity = false
        config.allowsCellularAccess = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        for attempt in 0..<max(attempts, 1) {
            if attempt > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return nil }
            }
            guard let (data, response) = try? await session.data(from: url),
                  (response as? HTTPURLResponse)?.statusCode == 200,
                  let health = decodeHealth(data, host: host) else { continue }
            return health
        }
        return nil
    }

    /// Decodes a `GET /v1/health` body.
    static func decodeHealth(_ data: Data, host: String) -> DeviceHealth? {
        (try? JSONDecoder.abundance.decode(DeviceHealth.self, from: data))?.at(host: host)
    }
}
