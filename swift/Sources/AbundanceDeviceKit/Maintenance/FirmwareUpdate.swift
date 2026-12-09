import Foundation

/// A signed firmware bundle held in memory, ready for
/// `Maintenance.sendFirmwareBundle(_:reportProgress:)`. Where it came from
/// is up to you; the device trusts only its signature.
public struct SignedFirmwareBundle: Sendable, Equatable {
    /// The bundle bytes (`*.tar.gz`).
    public let bundleData: Data
    /// The detached signature, as published next to the bundle (`.sig`
    /// contents), sent in `X-Bundle-Signature`.
    public let signature: String
    /// The SHA-256 (hex) you expect the device to arm. When set, the device's
    /// receipt must match it and the byte count, or the send throws
    /// `.hashMismatch` — do not reboot after that.
    public let expectedSHA256: String?

    public init(bundleData: Data, signature: String, expectedSHA256: String? = nil) {
        self.bundleData = bundleData
        self.signature = signature
        self.expectedSHA256 = expectedSHA256
    }
}

/// Verified receipt from `PUT /v1/update/bundle`: the exact bytes the device
/// armed for the next boot.
public struct FirmwareBundleReceipt: Decodable, Sendable, Equatable {
    /// SHA-256 (hex) of the armed bundle.
    public let sha256: String
    /// Its size in bytes.
    public let size: Int64

    public init(sha256: String, size: Int64) {
        self.sha256 = sha256
        self.size = size
    }
}

/// The boot-time updater's verdict (`GET /v1/update/last-result`), written
/// by every update attempt that ran the installer: an API-pushed bundle on
/// the next boot, or an update card at power-on.
///
/// An update card that changes nothing on the device (`.alreadyCurrent`,
/// `.cardOlder`) is recorded only in the receipt on the card
/// (`upgrade/results/<device_id>.json`), never here: after such a card
/// `lastUpdateResult()` still returns the previous real install verdict.
/// The same type decodes that card receipt.
///
/// The device clock is untrusted: `uptimeSeconds` is the honest
/// boot-relative time and `wallclock` is informational only.
/// `bundleReceivedUTC` is the one trustworthy date, and only for a pushed
/// bundle that arrived after the phone sent the time (the SDK does that for
/// you in `sendFirmwareBundle`).
public struct UpdateResult: Decodable, Sendable, Equatable {
    public let deviceID: String
    /// Engraved identity; nil on a unit that was never provisioned.
    public let factoryUUID: String?
    public let hostname: String
    public let status: UpdateStatus
    /// SHA-256 (hex) of the bundle this attempt was about.
    public let bundleSHA256: String
    public let bundleVersion: String
    /// The build running before the attempt.
    public let previousVersion: String
    /// The build installed after the attempt (the same as `previousVersion`
    /// when nothing was installed).
    public let installedVersion: String
    /// Build numbers of those three builds; nil for a build from before
    /// numbers. Numbers, not versions, decide updates — see `FirmwareBuild`.
    public let bundleNumber: Int?
    public let previousNumber: Int?
    public let installedNumber: Int?
    /// Failure detail; empty on success.
    public let error: String
    /// How many times this bundle's install has concluded on this device,
    /// this attempt included; nil when the device did not count.
    public let attempts: Int?
    /// Card receipt only: the device powered on with an update card in while
    /// already running the card's build, proof the install took and boots.
    /// Always false on `GET /v1/update/last-result`, which never carries it.
    public let confirmed: Bool
    /// When an API-pushed bundle arrived, in RFC 3339 UTC, from a phone's
    /// time anchor. Nil for an update card, or when no phone had sent the
    /// time that boot.
    public let bundleReceivedUTC: String?
    public let updaterVersion: String?
    public let uptimeSeconds: Double
    /// Device wall clock at the attempt. Informational only.
    public let wallclock: String

    /// The bundle's build (version and number).
    public var bundleBuild: FirmwareBuild { FirmwareBuild(version: bundleVersion, number: bundleNumber) }
    /// The build that ran before the attempt.
    public var previousBuild: FirmwareBuild { FirmwareBuild(version: previousVersion, number: previousNumber) }
    /// The build installed after the attempt.
    public var installedBuild: FirmwareBuild { FirmwareBuild(version: installedVersion, number: installedNumber) }

    /// `bundleReceivedUTC` parsed; nil when absent or malformed.
    public var bundleReceivedDate: Date? {
        bundleReceivedUTC.flatMap { try? Date($0, strategy: .iso8601) }
    }

    /// The device ends this attempt running the bundle's build: it was just
    /// installed (`.success`) or, on an update card's receipt, was already
    /// running (`.alreadyCurrent`, which `GET /v1/update/last-result` never
    /// returns).
    public var deviceRunsBundle: Bool {
        status == .success || status == .alreadyCurrent
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId, factoryUuid, hostname, status, bundleSha256
        case bundleVersion, previousVersion, installedVersion
        case bundleNumber, previousNumber, installedNumber
        case error, attempts, confirmed, bundleReceivedUtc
        case updaterVersion, uptimeSeconds, wallclock
    }

    public init(from decoder: Decoder) throws {
        // Keys arrive through `.convertFromSnakeCase`. Only `status` is
        // required; the rest default so a field dropped by a future build
        // cannot hide the verdict.
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) throws -> String {
            try c.decodeIfPresent(String.self, forKey: key) ?? ""
        }
        func positive(_ key: CodingKeys) throws -> Int? {
            try c.decodeIfPresent(Int.self, forKey: key).flatMap { $0 > 0 ? $0 : nil }
        }
        deviceID = try string(.deviceId)
        factoryUUID = try c.decodeIfPresent(String.self, forKey: .factoryUuid).flatMap { $0.isEmpty ? nil : $0 }
        hostname = try string(.hostname)
        status = try c.decode(UpdateStatus.self, forKey: .status)
        bundleSHA256 = try string(.bundleSha256)
        bundleVersion = try string(.bundleVersion)
        previousVersion = try string(.previousVersion)
        installedVersion = try string(.installedVersion)
        bundleNumber = try positive(.bundleNumber)
        previousNumber = try positive(.previousNumber)
        installedNumber = try positive(.installedNumber)
        error = try string(.error)
        attempts = try positive(.attempts)
        confirmed = try c.decodeIfPresent(Bool.self, forKey: .confirmed) ?? false
        bundleReceivedUTC = try c.decodeIfPresent(String.self, forKey: .bundleReceivedUtc).flatMap { $0.isEmpty ? nil : $0 }
        updaterVersion = try c.decodeIfPresent(String.self, forKey: .updaterVersion)
        uptimeSeconds = try c.decodeIfPresent(Double.self, forKey: .uptimeSeconds) ?? 0
        wallclock = try string(.wallclock)
    }
}

/// Boot-time updater verdict status (firmware `internal/update/result.go`).
/// Future firmware may add values, so unrecognized ones decode as
/// `.unknown` instead of failing.
public enum UpdateStatus: Sendable, Hashable, Decodable {
    /// The bundle installed.
    case success
    /// More than one bundle was waiting; none was installed.
    case multipleBundles
    case missingSignature
    case signatureInvalid
    /// Copying the bundle off an update card failed.
    case ingestFailed
    case manifestInvalid
    case extractFailed
    case installFailed
    /// An update card whose build the device already runs: nothing to do,
    /// and the receipt confirms the device is on that build. Written to the
    /// card's receipt only; `GET /v1/update/last-result` never returns it.
    case alreadyCurrent
    /// An update card older than the running firmware: never installed.
    /// Card receipt only, like `.alreadyCurrent`.
    case cardOlder
    case unknown(String)

    public init(_ raw: String) {
        switch raw {
        case "success": self = .success
        case "multiple_bundles": self = .multipleBundles
        case "missing_signature": self = .missingSignature
        case "signature_invalid": self = .signatureInvalid
        case "ingest_failed": self = .ingestFailed
        case "manifest_invalid": self = .manifestInvalid
        case "extract_failed": self = .extractFailed
        case "install_failed": self = .installFailed
        case "already_current": self = .alreadyCurrent
        case "card_older": self = .cardOlder
        default: self = .unknown(raw)
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public var rawValue: String {
        switch self {
        case .success: "success"
        case .multipleBundles: "multiple_bundles"
        case .missingSignature: "missing_signature"
        case .signatureInvalid: "signature_invalid"
        case .ingestFailed: "ingest_failed"
        case .manifestInvalid: "manifest_invalid"
        case .extractFailed: "extract_failed"
        case .installFailed: "install_failed"
        case .alreadyCurrent: "already_current"
        case .cardOlder: "card_older"
        case .unknown(let raw): raw
        }
    }
}

/// What `PUT /v1/update/bundle` refused with `update_already_attempted`
/// (409): the device already tried this exact bundle, and says how that
/// went. Read it off the error:
///
/// ```swift
/// } catch AbundanceError.device(let error) where error.code == .updateAlreadyAttempted {
///     let previous = PreviousUpdateAttempt(error)
/// }
/// ```
public struct PreviousUpdateAttempt: Sendable, Equatable {
    public let bundleSHA256: String
    public let bundleVersion: String
    public let status: UpdateStatus

    /// Nil unless `error` is `update_already_attempted`.
    public init?(_ error: DeviceError) {
        guard error.code == .updateAlreadyAttempted else { return nil }
        bundleSHA256 = error.details["bundle_sha256"] ?? ""
        bundleVersion = error.details["bundle_version"] ?? ""
        status = UpdateStatus(error.details["status"] ?? "")
    }
}
