import Foundation

/// One signed firmware release: where its bundle and detached signature
/// live, and the hash and size they must match. However your app learns of
/// a release, download it into a `VerifiedFirmwareBundle` and hand that to
/// `Maintenance.sendFirmwareBundle(_:reportProgress:)`; the device verifies
/// the signature itself before installing.
public struct FirmwareRelease: Sendable, Equatable {
    /// The board the bundle is built for (`a4-nanopi` for the A4).
    public let board: String
    public let version: String
    /// SHA-256 (hex) the downloaded bundle must match.
    public let bundleSHA256: String
    /// Byte count the downloaded bundle must match.
    public let bundleBytes: Int64
    public let bundleURL: URL
    public let signatureURL: URL
    /// Short "what's new" text for an update screen, if you have one.
    public let notes: String?
    /// Marks a release the app should escalate (for example a data-loss
    /// fix).
    public let critical: Bool
    /// When the release was published, for display and audit only. Update
    /// decisions must not use device wallclock time.
    public let releasedAt: String

    /// Memberwise creation for callers that assemble releases themselves.
    public init(
        board: String,
        version: String,
        bundleSHA256: String,
        bundleBytes: Int64,
        bundleURL: URL,
        signatureURL: URL,
        notes: String? = nil,
        critical: Bool = false,
        releasedAt: String
    ) {
        self.board = board
        self.version = version
        self.bundleSHA256 = bundleSHA256
        self.bundleBytes = bundleBytes
        self.bundleURL = bundleURL
        self.signatureURL = signatureURL
        self.notes = notes
        self.critical = critical
        self.releasedAt = releasedAt
    }
}

/// A verified bundle held in memory, ready for
/// `Maintenance.sendFirmwareBundle`. Never written to disk on the phone;
/// if the app loses it (e.g. the screen is recreated), download again.
public struct VerifiedFirmwareBundle: Sendable, Equatable {
    public let release: FirmwareRelease
    public let bundleData: Data
    public let signature: String

    /// Wraps bytes you have already checked against `release`: the byte
    /// count and SHA-256 must match `bundleBytes` and `bundleSHA256`, and
    /// `signature` is the detached signature text from `signatureURL`.
    public init(release: FirmwareRelease, bundleData: Data, signature: String) {
        self.release = release
        self.bundleData = bundleData
        self.signature = signature
    }
}
