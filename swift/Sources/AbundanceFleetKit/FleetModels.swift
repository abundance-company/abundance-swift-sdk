import AbundanceDeviceKit
import Foundation

/// `GET /v1/fleet/firmware/latest` — the fleet API's verdict on one device's
/// firmware: the release it runs now (when the fleet recognizes the reported
/// version) and the newest release for its board.
public struct FleetFirmwareCheck: Decodable, Sendable, Equatable {
    /// Hardware target. The wire states it once at the top level; decoding
    /// injects it into each release entry below.
    public let board: String
    /// The entry matching the reported version; nil when the fleet has no
    /// record of it (development or dirty builds).
    public let current: FirmwareRelease?
    public let latest: FirmwareRelease
    public let updateAvailable: Bool

    public init(board: String, current: FirmwareRelease?, latest: FirmwareRelease, updateAvailable: Bool) {
        self.board = board
        self.current = current
        self.latest = latest
        self.updateAvailable = updateAvailable
    }

    private enum CodingKeys: String, CodingKey {
        case board
        case current
        case latest
        case updateAvailable = "update_available"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let board = try container.decode(String.self, forKey: .board)
        self.board = board
        current = try container.decodeIfPresent(WireEntry.self, forKey: .current)?.release(board: board)
        latest = try container.decode(WireEntry.self, forKey: .latest).release(board: board)
        updateAvailable = try container.decode(Bool.self, forKey: .updateAvailable)
    }

    /// A fleet release entry: `FirmwareRelease` minus `board`.
    private struct WireEntry: Decodable {
        let version: String
        let bundleSHA256: String
        let bundleBytes: Int64
        let bundleURL: URL
        let signatureURL: URL
        let notes: String?
        let critical: Bool
        let releasedAt: String

        private enum CodingKeys: String, CodingKey {
            case version
            case bundleSHA256 = "bundle_sha256"
            case bundleBytes = "bundle_bytes"
            case bundleURL = "bundle_url"
            case signatureURL = "signature_url"
            case notes
            case critical
            case releasedAt = "released_at"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            version = try container.decode(String.self, forKey: .version)
            bundleSHA256 = try container.decode(String.self, forKey: .bundleSHA256)
            bundleBytes = try container.decode(Int64.self, forKey: .bundleBytes)
            bundleURL = try container.decode(URL.self, forKey: .bundleURL)
            signatureURL = try container.decode(URL.self, forKey: .signatureURL)
            notes = try container.decodeIfPresent(String.self, forKey: .notes)
            critical = try container.decodeIfPresent(Bool.self, forKey: .critical) ?? false
            releasedAt = try container.decode(String.self, forKey: .releasedAt)
        }

        func release(board: String) -> FirmwareRelease {
            FirmwareRelease(
                board: board,
                version: version,
                bundleSHA256: bundleSHA256,
                bundleBytes: bundleBytes,
                bundleURL: bundleURL,
                signatureURL: signatureURL,
                notes: notes,
                critical: critical,
                releasedAt: releasedAt
            )
        }
    }
}
