import Foundation

/// Station: the device's Wi-Fi uplink — scanning, saved profiles, joining.
/// Requires `config`.
///
/// Ships with device firmware 1.1.0; on earlier firmware these endpoints
/// throw `AbundanceError.unexpectedStatus(404)`. Since firmware 1.1.11 the
/// device only hosts its own network: `join` throws
/// `.device(.stationDisabled)` and saved profiles stay dormant, while
/// `scanNetworks`, `savedNetworksAndUplink`, and `forget` still work. The
/// two Wi-Fi interfaces are one radio, and the driver retunes the SoftAP to
/// an associated uplink's channel, dropping every paired phone. Station
/// *upload* (the device pushing sessions to a broker over that uplink,
/// `PUT/GET /v1/upload`) was removed in firmware 1.2.0; the phone is the
/// only offload path.
public struct StationControl: Sendable {
    private let connection: DeviceConnection
    /// Slashes are legal in SSIDs but must not escape their URL path segment.
    private static let ssidPathSegmentAllowed = CharacterSet.urlPathAllowed.subtracting(
        CharacterSet(charactersIn: "/")
    )

    init(connection: DeviceConnection) {
        self.connection = connection
    }

    /// Scans from the device's radio (`GET /v1/wifi/scan`). The single radio
    /// hops channels while scanning, so expect a brief SoftAP stall — not a
    /// disconnect. Refused with `.device(.recordingActive)` while a capture
    /// or preview runs.
    public func scanNetworks() async throws -> WifiScan {
        try await connection.get("/v1/wifi/scan")
    }

    /// Saves a network and joins it (`POST /v1/wifi`), blocking for up to 30
    /// seconds. The profile persists — the device rejoins on every boot — but
    /// a failed join saves nothing, so a typo never leaves the device retrying
    /// a bad credential. The SoftAP follows the uplink channel, so joining a
    /// network on another channel can briefly blip your connection.
    ///
    /// Wrong password or out of range throws `.device(.joinFailed)`. On
    /// firmware 1.1.11 and later every join throws `.device(.stationDisabled)`.
    public func join(ssid: String, passphrase: String) async throws -> StationStatus {
        struct JoinRequest: Encodable {
            let ssid: String
            let psk: String
        }
        return try await connection.send(
            "POST", "/v1/wifi",
            body: JoinRequest(ssid: ssid, psk: passphrase)
        )
    }

    /// Saved networks, current uplink, and the SoftAP (`GET /v1/wifi`). The
    /// same information rides in the snapshot's `network` group, so a client
    /// already reading snapshots does not need this call.
    public func savedNetworksAndUplink() async throws -> WifiStatus {
        try await connection.get("/v1/wifi")
    }

    /// Forgets a saved network (`DELETE /v1/wifi/{ssid}`). If it is the
    /// current uplink the device disconnects; the SoftAP — and your
    /// connection — is unaffected.
    public func forget(ssid: String) async throws {
        struct Response: Decodable { let forgotten: Bool }
        let escaped = ssid.addingPercentEncoding(withAllowedCharacters: Self.ssidPathSegmentAllowed) ?? ssid
        let _: Response = try await connection.delete("/v1/wifi/\(escaped)")
    }
}

// MARK: - Models

public struct WifiScan: Decodable, Sendable, Equatable {
    public let networks: [WifiNetwork]
    public let scannedUptimeS: Double
}

public struct WifiNetwork: Decodable, Sendable, Equatable {
    public let ssid: String
    public let rssiDbm: Int
    public let channel: Int
    /// "2.4" | "5"
    public let band: String
    public let security: String
    /// The device already holds a profile for this network.
    public let saved: Bool
}

/// The device's uplink, as reported after a join or in `WifiStatus`.
public struct StationStatus: Decodable, Sendable, Equatable {
    /// Present while connecting or connected; absent when disconnected.
    public let ssid: String?
    /// Closed enum: "disconnected" | "connecting" | "connected"
    public let state: String
    public let rssiDbm: Int?
    public let channel: Int?
    public let hasInternet: Bool?
}

public struct WifiStatus: Decodable, Sendable, Equatable {
    public let saved: [String]
    public let station: StationStatus?
    public let ap: AccessPoint
}

/// The device's own SoftAP. All keys are present; values may be empty or zero
/// while the SoftAP is idle.
public struct AccessPoint: Decodable, Sendable, Equatable {
    public let ssid: String
    public let channel: Int
    public let widthMhz: Int
}
