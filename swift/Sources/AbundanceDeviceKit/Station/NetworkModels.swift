import Foundation

// The two Wi-Fi models the snapshot's `network` group still reports.
// The Station uplink API that used to live beside them (scan, join, forget)
// is gone from the SDK: the device has refused every uplink join since
// firmware 1.1.11 and only hosts its own network.

/// The device's Wi-Fi uplink as reported in `DeviceSnapshot.network`. Always
/// disconnected in practice: firmware 1.3 refuses uplink joins and drops
/// saved profiles' autoconnect when the SoftAP comes up.
public struct StationStatus: Decodable, Sendable, Equatable {
    /// Present while connecting or connected; absent when disconnected.
    public let ssid: String?
    /// Closed enum: "disconnected" | "connecting" | "connected"
    public let state: String
    public let rssiDbm: Int?
    public let channel: Int?
    public let hasInternet: Bool?
}

/// The device's own SoftAP. All keys are present; values may be empty or zero
/// while the SoftAP is idle.
public struct AccessPoint: Decodable, Sendable, Equatable {
    public let ssid: String
    public let channel: Int
    public let widthMhz: Int
}
