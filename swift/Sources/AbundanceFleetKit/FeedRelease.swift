import AbundanceDeviceKit
import Foundation

/// The release feed's JSON for one release, decoded into the device SDK's
/// plain `FirmwareRelease`. The feed's schema belongs to this package, not
/// to AbundanceDeviceKit.
struct FeedRelease: Decodable {
    let release: FirmwareRelease

    private enum CodingKeys: String, CodingKey {
        case board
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
        release = FirmwareRelease(
            board: try container.decode(String.self, forKey: .board),
            version: try container.decode(String.self, forKey: .version),
            bundleSHA256: try container.decode(String.self, forKey: .bundleSHA256),
            bundleBytes: try container.decode(Int64.self, forKey: .bundleBytes),
            bundleURL: try container.decode(URL.self, forKey: .bundleURL),
            signatureURL: try container.decode(URL.self, forKey: .signatureURL),
            // Optional feed keys; a missing `critical` reads as false.
            notes: try container.decodeIfPresent(String.self, forKey: .notes),
            critical: try container.decodeIfPresent(Bool.self, forKey: .critical) ?? false,
            releasedAt: try container.decode(String.self, forKey: .releasedAt)
        )
    }
}
