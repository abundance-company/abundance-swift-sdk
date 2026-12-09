import Foundation

/// The error type the HTTP device calls throw. The Bluetooth, Wi-Fi join
/// and preview decode paths throw their own: `A4BleError`,
/// `A4ConnectError`, `WiFiJoinError` and
/// `PreviewSampleBufferAssembler.ConsumeError`.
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
    /// The pre-recording clock-anchor exchange failed client-side (device
    /// rejected an anchor, non-monotonic clock, timestamp overflow).
    case clockSync(String)
    /// The preview stream violated its wire contract — reconnecting cannot fix
    /// a protocol mismatch.
    case previewProtocolViolation(PreviewStreamError)
    /// Raised client-side by `SessionOffload.offload(_:to:)`: the session is
    /// still recording, so its manifest is partial and nothing about it can
    /// be persisted or acked as a whole session. Offload it after it stops.
    case sessionStillRecording(sessionID: String)
}

public extension AbundanceError {
    /// The device's error code when the device answered with its envelope;
    /// nil for transport, decoding, and client-side failures.
    var deviceCode: ErrorCode? {
        if case .device(let error) = self { return error.code }
        return nil
    }

    /// True when the device refused a read because the session travels by
    /// card through a hub, not by phone (`409 card_only`).
    var isCardOnly: Bool { deviceCode == .cardOnly }
}

/// The wire error envelope: `{"error":{code,message,details?,retryable}}`.
public struct DeviceError: Sendable, Equatable {
    /// The HTTP status the device answered with. When `code` is `.unknown`,
    /// branch on the status class. 4xx means the device refused this request.
    /// 5xx means the device failed. A `.notFound` the SDK raises without
    /// asking the device carries 404.
    public let status: Int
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

    public init(status: Int, code: ErrorCode, message: String, retryable: Bool, details: [String: String] = [:]) {
        self.status = status
        self.code = code
        self.message = message
        self.retryable = retryable
        self.details = details
    }
}

// Collected from every `httpx.Error{Code:}` site in the firmware.
/// The error codes firmware 1.3.x emits, as of 1.3.12 (42). Each code maps to
/// one HTTP status, reported in `DeviceError.status`. The exception is
/// `.validation`, which is 422 or 400. Future firmware may add codes, so
/// an unrecognized code decodes as `.unknown` instead of failing.
public enum ErrorCode: Sendable, Hashable {
    /// 401: missing, unknown, or expired bearer token. Pair again with the
    /// same client id to replace it.
    case unauthorized
    /// 403: the token lacks the capability the route requires.
    case capabilityDenied
    /// 404: no such session, segment, artifact, log, moment, saved network,
    /// or update result.
    case notFound
    /// 412 on `recording.start()` for the rest of the boot that applied a
    /// firmware bundle. Not retryable; reboot first.
    case rebootRequired
    /// 412 on `recording.start()` while an update card is in the slot: the
    /// device never records onto one. Not retryable; insert a recording card.
    case updateCardInserted
    /// 412 on `recording.start()` when the mounted card is FAT32 (`vfat`),
    /// which caps a file at 4 GiB. Not retryable; reformat the card as exFAT
    /// or use another one. `DeviceSnapshot.cardFilesystemSupported` reports
    /// the same condition ahead of time.
    case sdUnsupportedFilesystem
    /// 409: the segment, artifact, or log is still being written. Retryable.
    /// On firmware 1.3.9 (39) and earlier this is also the answer to a
    /// segment ack sent before the earlier segments are acked, and that case
    /// does not clear on retry. Build 40 sends `.ackOutOfOrder` instead.
    case segmentActive
    /// 409 (build 40 and later): a segment ack after stop while an earlier
    /// segment of the session is not acked yet. Not retryable; ack the
    /// earlier segments first.
    case ackOutOfOrder
    /// 409: the request cannot run while the device is recording. A Wi-Fi
    /// scan also cannot run while the preview is open. Retryable. The device
    /// answers this for:
    /// - a settings change, reboot, shutdown, SD eject, or firmware update
    ///   while recording
    /// - a Wi-Fi scan while recording or while the preview is open
    /// - a discard of the session being recorded or stopping
    /// - an ack of a log that belongs to that session
    case recordingActive
    /// 409 on `recording.start()` while a previous stop is still tearing the
    /// recorder down (`recording.state` is `.stopping`). Retryable once the
    /// device is idle.
    case recorderStopping
    /// 409 on SD eject while files on the card are still open. Retryable.
    case sdBusy
    /// 409: another firmware bundle upload is already in flight. Retryable.
    case updateTransferInProgress
    /// 409: this exact bundle (same SHA-256) was already attempted on this
    /// device, successfully or not; `PreviousUpdateAttempt` says how it went.
    case updateAlreadyAttempted
    /// 400: the firmware bundle signature header is missing or invalid.
    case signatureInvalid
    /// 411: the firmware bundle upload was chunked (no `Content-Length`).
    /// Not retryable as sent: send it again with that header. The SDK
    /// always sends one. Firmware 1.3.9 (39) and earlier marks it retryable.
    case lengthRequired
    /// 507: not enough internal storage for the firmware bundle. Retryable.
    case insufficientSpace
    /// 409: a Wi-Fi uplink join failed. The network refused it or it timed
    /// out. Retryable. The A4 sends this only with station mode on, which
    /// means the A4 joins another network as a client. No 1.3.x build ships
    /// station mode, so 1.3.x answers `.stationDisabled` instead.
    case joinFailed
    /// 409 on a Wi-Fi uplink join: the device only hosts its own network.
    /// Not retryable.
    case stationDisabled
    /// 409 on a manifest, segment, or artifact read of a session recorded in
    /// the live layout (the firmware 1.3 default): it is offloaded by card at
    /// a hub, never over this API. Not retryable. `SessionOffload.list()`
    /// says which sessions these are before you ask. Firmware before build
    /// 37 answers `500 internal` instead for a live session with sealed
    /// segments (a known defect; see `RecordingSession.offloadPath`).
    case cardOnly
    /// 409: the single-video route on a dual-stream segment; fetch the
    /// per-eye videos instead. Only reachable for sessions the device still
    /// serves (staged layout).
    case dualStream
    /// 409 on ack: the hash you sent does not match the device's copy
    /// (`details` carries `expected` and `got`). Staged-layout sessions and
    /// session logs only.
    case shaMismatch
    case csvShaMismatch
    case framesShaMismatch
    case leftShaMismatch
    case rightShaMismatch
    case mcapShaMismatch
    /// 409 on a mid-session segment ack whose frame-time cache is missing;
    /// the segment offloads after stop instead. Staged layout only; not
    /// retryable.
    case ptsCacheMissing
    /// 413 on `recording.attachUserMetadata(to:json:)`: the body is over
    /// 1 MiB. Not retryable.
    case tooLarge
    /// 412 on `recording.start()` or opening the preview: no SD card
    /// mounted. Retryable.
    case sdAbsent
    /// 412 on `recording.start()` or opening the preview: no camera module
    /// connected. Retryable.
    case cameraAbsent
    /// 412 on `recording.start()`: no time anchor in the last 30 s. The SDK
    /// sends anchors itself right before starting. Retryable.
    case timeNotSynced
    /// 422: a malformed or out-of-range request value. The device answers
    /// 400 instead when it cannot read a `user_metadata.json` body. Not
    /// retryable, except a firmware bundle upload whose body ended early:
    /// that one is retryable from build 40 (send the bundle again). Firmware
    /// 1.3.9 (39) and earlier marks it not retryable.
    case validation
    /// 500: an unexpected device-side failure. `retryable` is true on the
    /// Wi-Fi routes, false elsewhere.
    case internalError
    case unknown(String)

    public init(_ raw: String) {
        switch raw {
        case "unauthorized": self = .unauthorized
        case "capability_denied": self = .capabilityDenied
        case "not_found": self = .notFound
        case "reboot_required": self = .rebootRequired
        case "update_card_inserted": self = .updateCardInserted
        case "sd_unsupported_filesystem": self = .sdUnsupportedFilesystem
        case "segment_active": self = .segmentActive
        case "ack_out_of_order": self = .ackOutOfOrder
        case "recording_active": self = .recordingActive
        case "recorder_stopping": self = .recorderStopping
        case "sd_busy": self = .sdBusy
        case "update_transfer_in_progress": self = .updateTransferInProgress
        case "update_already_attempted": self = .updateAlreadyAttempted
        case "signature_invalid": self = .signatureInvalid
        case "length_required": self = .lengthRequired
        case "insufficient_space": self = .insufficientSpace
        case "join_failed": self = .joinFailed
        case "station_disabled": self = .stationDisabled
        case "card_only": self = .cardOnly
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
        case "internal": self = .internalError
        default: self = .unknown(raw)
        }
    }

    public var rawValue: String {
        switch self {
        case .unauthorized: "unauthorized"
        case .capabilityDenied: "capability_denied"
        case .notFound: "not_found"
        case .rebootRequired: "reboot_required"
        case .updateCardInserted: "update_card_inserted"
        case .sdUnsupportedFilesystem: "sd_unsupported_filesystem"
        case .segmentActive: "segment_active"
        case .ackOutOfOrder: "ack_out_of_order"
        case .recordingActive: "recording_active"
        case .recorderStopping: "recorder_stopping"
        case .sdBusy: "sd_busy"
        case .updateTransferInProgress: "update_transfer_in_progress"
        case .updateAlreadyAttempted: "update_already_attempted"
        case .signatureInvalid: "signature_invalid"
        case .lengthRequired: "length_required"
        case .insufficientSpace: "insufficient_space"
        case .joinFailed: "join_failed"
        case .stationDisabled: "station_disabled"
        case .cardOnly: "card_only"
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

    func deviceError(status: Int) -> DeviceError {
        DeviceError(
            status: status,
            code: ErrorCode(error.code),
            message: error.message,
            retryable: error.retryable,
            details: error.details
        )
    }
}
