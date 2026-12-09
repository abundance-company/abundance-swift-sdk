import AbundanceDeviceKit
import Foundation

/// What the fleet API needs to answer "is there an update for the camera this
/// phone pairs with" — captured at pair/connect time, so the check runs later
/// on the internet, away from the camera's Wi-Fi.
public struct PairedDeviceRecord: Codable, Sendable, Equatable {
    public let deviceID: String
    /// Factory identity when the device reports one; nil on firmware that
    /// predates it. Keys the fleet's Wi-Fi and calibration lookups.
    public let factoryUUID: String?
    public let firmwareVersion: String
    public let recordedAt: Date

    public init(deviceID: String, factoryUUID: String?, firmwareVersion: String, recordedAt: Date = Date()) {
        self.deviceID = deviceID
        self.factoryUUID = factoryUUID
        self.firmwareVersion = firmwareVersion
        self.recordedAt = recordedAt
    }
}

/// Remembers the last paired device for fleet lookups. Backed by
/// `UserDefaults` — the `com.abundance.devicekit` suite unless one is
/// injected. UserDefaults is documented thread-safe and this class holds no
/// other state, hence `@unchecked Sendable`.
public final class PairedDeviceStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private static let recordKey = "abundance.fleet.pairedDevice"

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
            ?? UserDefaults(suiteName: "com.abundance.devicekit")
            ?? .standard
    }

    public func record(_ record: PairedDeviceRecord) {
        guard let data = try? JSONEncoder().encode(record) else { return }
        defaults.set(data, forKey: Self.recordKey)
    }

    /// Captures the paired device's identity from a live handle. Device id
    /// and firmware come straight off the handle; the factory UUID needs one
    /// `identity()` read (`GET /v1/capabilities`, `metrics` capability) and
    /// stays nil when that call fails or the device reports none.
    public func record(from device: AbundanceDevice) async {
        let factoryUUID = (try? await device.identity())?.factoryUUID
        record(PairedDeviceRecord(
            deviceID: device.deviceID,
            factoryUUID: factoryUUID,
            firmwareVersion: device.firmwareVersion,
            recordedAt: Date()
        ))
    }

    public func load() -> PairedDeviceRecord? {
        guard let data = defaults.data(forKey: Self.recordKey) else { return nil }
        return try? JSONDecoder().decode(PairedDeviceRecord.self, from: data)
    }

    public func clear() {
        defaults.removeObject(forKey: Self.recordKey)
    }
}
