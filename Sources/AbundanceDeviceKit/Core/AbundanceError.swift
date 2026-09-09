import Foundation

/// The single error type every throwing call in the SDK throws.
public enum AbundanceError: Error, Sendable {
    /// The device answered with its JSON error envelope.
    case device(DeviceError)
    /// Socket / connection failure — the device never answered.
    case transport(String)
    /// A non-2xx response with no JSON envelope. The device's router answers
    /// unknown paths and wrong methods with plain-text 404/405, outside the
    /// envelope contract.
    case unexpectedStatus(Int)
    case decoding(String)
    /// Raised client-side: downloaded bytes failed SHA-256 verification
    /// against published metadata, before SoftAP transfer.
    case hashMismatch(artifact: String, expected: String, computed: String)
    /// APS offered firmware for a different hardware target.
    case incompatibleFirmwareRelease(expectedBoard: String, actualBoard: String)
    /// The fleet API refused the call — its error envelope's message, meant
    /// for display, or a synthesized one when the envelope was absent.
    case cloud(message: String)
    /// The pre-recording clock-anchor exchange failed client-side (device
    /// rejected an anchor, non-monotonic clock, timestamp overflow).
    case clockSync(String)
    /// The preview stream violated its wire contract — reconnecting cannot fix
    /// a protocol mismatch.
    case previewProtocolViolation(PreviewStreamError)
    /// Raised client-side by `SessionOffload.offload(_:to:)`: the session is
    /// still recording (firmware 1.2.0+), so its manifest is partial and
    /// nothing about it can be persisted or acked as a whole session. Drain
    /// its sealed video pairs with `liveOffload(_:to:)` and offload it once
    /// it has published. The device itself never refuses the manifest read.
    case sessionStillRecording(sessionID: String)
}

extension AbundanceError: LocalizedError {
    /// Only `.cloud` carries server-authored display text; every other case
    /// keeps the default description, so existing handling is unchanged.
    public var errorDescription: String? {
        switch self {
        case .cloud(let message): message
        default: nil
        }
    }
}

/// The wire error envelope: `{"error":{code,message,details?,retryable}}`.
public struct DeviceError: Sendable, Equatable {
    /// Stable machine-readable identifier — the value to switch on.
    public let code: ErrorCode
    /// Human-readable description. Show it to people; don't parse it.
    public let message: String
    /// Whether repeating the identical request can succeed once the condition
    /// clears.
    public let retryable: Bool
    /// Structured context when a code has any; the hash-mismatch codes carry
    /// `expected` and `got`.
    public let details: [String: String]

    public init(code: ErrorCode, message: String, retryable: Bool, details: [String: String] = [:]) {
        self.code = code
        self.message = message
        self.retryable = retryable
        self.details = details
    }
}

/// Every error code the device emits (firmware 1.2.0). Future firmware may
/// add codes, so unrecognized ones decode as `.unknown` instead of failing.
public enum ErrorCode: Sendable, Hashable {
    case unauthorized
    case capabilityDenied
    /// Reserved; never emitted by shipped firmware.
    case pairingClosed
    /// 403 in the device's status table (internal/httpx/errors.go); no
    /// shipped handler emits it. Reserved.
    case badProof
    case notFound
    /// Reserved; never emitted by shipped firmware.
    case restartRequired
    /// 412 on `recording.start()` for the rest of the boot that applied a
    /// firmware bundle; not retryable, reboot first. Firmware 1.1.16+.
    case rebootRequired
    case segmentActive
    case recordingActive
    /// 409 on `recording.start()` while a previous stop is still tearing the
    /// recorder down (`recording.state` is `.stopping`); retryable once the
    /// device is idle. Firmware 1.2.0+.
    case recorderStopping
    case sdBusy
    case updateTransferInProgress
    case updateAlreadyAttempted
    case signatureInvalid
    case lengthRequired
    case insufficientSpace
    case joinFailed
    /// Firmware 1.1.x only: a deletion (segment ack, log ack, discard) while
    /// Station upload owned the session lifecycle. Never emitted by 1.2.0+,
    /// which has no Station upload.
    case stationEnabled
    /// `station.join` on firmware 1.1.11+: the device only hosts its own
    /// network. Not retryable.
    case stationDisabled
    /// The version-1 video route on a capture-profile-2 segment; fetch the
    /// per-eye video or the MCAP instead.
    case dualStream
    case shaMismatch
    case csvShaMismatch
    case framesShaMismatch
    case leftShaMismatch
    case rightShaMismatch
    case mcapShaMismatch
    /// 409 on a mid-session (live) segment ack whose frame-time cache is
    /// missing on the device: the video stays on the card and offloads after
    /// stop like any other segment. Not retryable. Firmware 1.2.0+.
    case ptsCacheMissing
    /// `user_metadata.json` over 1 MiB.
    case tooLarge
    case sdAbsent
    case cameraAbsent
    case timeNotSynced
    case validation
    /// Reserved; never emitted by shipped firmware.
    case rateLimited
    case internalError
    case unknown(String)

    public init(_ raw: String) {
        switch raw {
        case "unauthorized": self = .unauthorized
        case "capability_denied": self = .capabilityDenied
        case "pairing_closed": self = .pairingClosed
        case "bad_proof": self = .badProof
        case "not_found": self = .notFound
        case "restart_required": self = .restartRequired
        case "reboot_required": self = .rebootRequired
        case "segment_active": self = .segmentActive
        case "recording_active": self = .recordingActive
        case "recorder_stopping": self = .recorderStopping
        case "sd_busy": self = .sdBusy
        case "update_transfer_in_progress": self = .updateTransferInProgress
        case "update_already_attempted": self = .updateAlreadyAttempted
        case "signature_invalid": self = .signatureInvalid
        case "length_required": self = .lengthRequired
        case "insufficient_space": self = .insufficientSpace
        case "join_failed": self = .joinFailed
        case "station_enabled": self = .stationEnabled
        case "station_disabled": self = .stationDisabled
        case "dual_stream": self = .dualStream
        case "sha_mismatch": self = .shaMismatch
        case "csv_sha_mismatch": self = .csvShaMismatch
        case "frames_sha_mismatch": self = .framesShaMismatch
        case "left_sha_mismatch": self = .leftShaMismatch
        case "right_sha_mismatch": self = .rightShaMismatch
        case "mcap_sha_mismatch": self = .mcapShaMismatch
        case "pts_cache_missing": self = .ptsCacheMissing
        case "too_large": self = .tooLarge
        case "sd_absent": self = .sdAbsent
        case "camera_absent": self = .cameraAbsent
        case "time_not_synced": self = .timeNotSynced
        case "validation": self = .validation
        case "rate_limited": self = .rateLimited
        case "internal": self = .internalError
        default: self = .unknown(raw)
        }
    }

    public var rawValue: String {
        switch self {
        case .unauthorized: "unauthorized"
        case .capabilityDenied: "capability_denied"
        case .pairingClosed: "pairing_closed"
        case .badProof: "bad_proof"
        case .notFound: "not_found"
        case .restartRequired: "restart_required"
        case .rebootRequired: "reboot_required"
        case .segmentActive: "segment_active"
        case .recordingActive: "recording_active"
        case .recorderStopping: "recorder_stopping"
        case .sdBusy: "sd_busy"
        case .updateTransferInProgress: "update_transfer_in_progress"
        case .updateAlreadyAttempted: "update_already_attempted"
        case .signatureInvalid: "signature_invalid"
        case .lengthRequired: "length_required"
        case .insufficientSpace: "insufficient_space"
        case .joinFailed: "join_failed"
        case .stationEnabled: "station_enabled"
        case .stationDisabled: "station_disabled"
        case .dualStream: "dual_stream"
        case .shaMismatch: "sha_mismatch"
        case .csvShaMismatch: "csv_sha_mismatch"
        case .framesShaMismatch: "frames_sha_mismatch"
        case .leftShaMismatch: "left_sha_mismatch"
        case .rightShaMismatch: "right_sha_mismatch"
        case .mcapShaMismatch: "mcap_sha_mismatch"
        case .ptsCacheMissing: "pts_cache_missing"
        case .tooLarge: "too_large"
        case .sdAbsent: "sd_absent"
        case .cameraAbsent: "camera_absent"
        case .timeNotSynced: "time_not_synced"
        case .validation: "validation"
        case .rateLimited: "rate_limited"
        case .internalError: "internal"
        case .unknown(let raw): raw
        }
    }

    /// The hash-mismatch family: the device's copy disagrees with the hash
    /// you sent; `details` carries `expected` and `got`.
    public var isHashMismatch: Bool {
        switch self {
        case .shaMismatch, .csvShaMismatch, .framesShaMismatch,
             .leftShaMismatch, .rightShaMismatch, .mcapShaMismatch:
            true
        default:
            false
        }
    }
}

/// Wire shape of the envelope. Decoded with the plain key names it uses.
struct WireErrorEnvelope: Decodable {
    let error: Body

    struct Body: Decodable {
        let code: String
        let message: String
        let retryable: Bool
        let details: [String: String]

        private enum CodingKeys: String, CodingKey {
            case code, message, retryable, details
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            code = try container.decode(String.self, forKey: .code)
            message = try container.decode(String.self, forKey: .message)
            retryable = try container.decodeIfPresent(Bool.self, forKey: .retryable) ?? false
            // details is open-shaped context; a future non-string value must
            // not make the whole envelope undecodable.
            details = (try? container.decode([String: String].self, forKey: .details)) ?? [:]
        }
    }

    var deviceError: DeviceError {
        DeviceError(
            code: ErrorCode(error.code),
            message: error.message,
            retryable: error.retryable,
            details: error.details
        )
    }
}
