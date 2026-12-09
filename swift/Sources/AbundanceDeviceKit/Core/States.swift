import Foundation

// Every state on the wire is a closed string enum, and every one of them
// decodes future firmware's unrecognized values to `.unknown` instead of
// failing the parse — the contract's forward-compatibility rule.

/// Camera physical-layer state (`camera.state`).
public enum CameraState: String, Sendable, Equatable {
    case absent, detected, ready, unknown
    public init(_ raw: String?) { self = CameraState(rawValue: raw ?? "") ?? .unknown }
}

/// Recorder lifecycle (`recording.state`). `.stopping` is the window between
/// `stop()` returning and the recorder reaching `.idle`; a `start()` during
/// it is refused with `.device(.recorderStopping)`.
///
/// A recorder unit that exited with an error reports `.idle` with
/// `recording.error_code` `unit_failed` (`DeviceSnapshot.recordingErrorCode`),
/// and the next `start()` clears it. The A4 recorder does not report
/// `.error`; it is kept for recorders that park in it until a full card is
/// freed.
public enum RecordingState: String, Sendable, Equatable {
    case idle, starting, recording, stopping, error, unknown
    public init(_ raw: String?) { self = RecordingState(rawValue: raw ?? "") ?? .unknown }
}

/// Why the recorder is unavailable (`recording.error_code`).
public enum RecordingErrorCode: String, Sendable, Equatable {
    /// The recorder exited with an error; state reads idle and the next
    /// `start()` (or stop) clears it. No reboot is needed.
    case unitFailed = "unit_failed"
    /// The storage watchdog stopped the session, or the start check found
    /// too little free space, and parked the recorder; see `HaltReason`.
    /// Clears when the recorder next starts (a `start()` or a reboot); if
    /// the card is still too full, that start parks it again.
    case storageParked = "storage_parked"
    case unknown
    public init(_ raw: String?) { self = RecordingErrorCode(rawValue: raw ?? "") ?? .unknown }
}

/// Why the storage watchdog parked the recorder (`recording.halt_reason`).
public enum HaltReason: String, Sendable, Equatable {
    /// The card fell under the recorder's free-space floor.
    case sdBudget = "sd_budget"
    case unknown
    public init(_ raw: String?) { self = HaltReason(rawValue: raw ?? "") ?? .unknown }
}

/// Why the recorder ended the last session on its own while idle and not
/// parked (`recording.stop_reason`). The session was stopped and kept
/// normally; the next `start()` records at once.
public enum StopReason: String, Sendable, Equatable {
    /// The session reached the device's maximum recording length.
    case maxDuration = "max_duration"
    case unknown
    public init(_ raw: String?) { self = StopReason(rawValue: raw ?? "") ?? .unknown }
}

/// The Bluetooth LE subsystem's state (`ble.state`).
public enum BLEState: String, Sendable, Equatable {
    case starting, advertising
    /// Running a recovery ladder after failed self-probes.
    case recovering
    /// Recovery has not brought the service back yet. The device keeps
    /// probing and retrying; phones may not reach it over Bluetooth
    /// meanwhile.
    case degraded
    case unknown
    public init(_ raw: String?) { self = BLEState(rawValue: raw ?? "") ?? .unknown }
}

/// Preview pipeline state (`stream.state`).
public enum StreamState: String, Sendable, Equatable {
    case idle, starting, streaming, error, unknown
    public init(_ raw: String?) { self = StreamState(rawValue: raw ?? "") ?? .unknown }
}

/// Post-stop publication progress (`publishing.phase`). Staged layout only:
/// a session recorded in the default live layout is never published on the
/// device. Strictly ordered; completion arrives as the `sessionPublished`
/// event, never as 100%.
public enum PublishingPhase: String, Sendable, Equatable {
    case preparing, loading, fitting, converting, finalizing, unknown
    public init(_ raw: String?) { self = PublishingPhase(rawValue: raw ?? "") ?? .unknown }
}

/// A listed session's offloadability (`recordings[].state`). `.incomplete`
/// can never be acked — discard is the only way to reclaim its space.
public enum SessionState: String, Sendable, Equatable {
    case ready, incomplete, unknown
    public init(_ raw: String?) { self = SessionState(rawValue: raw ?? "") ?? .unknown }
}

/// `manifest.state`, for sessions the device still serves over the API
/// (staged layout). `published` is a stopped session's record; `recording`
/// is the partial manifest of a session still being captured.
public enum ManifestState: String, Sendable, Equatable {
    case published, recording, unknown
    public init(_ raw: String?) { self = ManifestState(rawValue: raw ?? "") ?? .unknown }
}

/// Who caused a `stateChanged` event: a command (`.app`, pushed instantly) or
/// the device on its own (`.reconciled`, caught by the ~2 s watcher poll).
public enum StateSource: String, Sendable, Equatable {
    case app, reconciled, unknown
    public init(_ raw: String?) { self = StateSource(rawValue: raw ?? "") ?? .unknown }
}

/// Event-stream error namespace (`data.code`) — separate from the HTTP
/// `ErrorCode` table.
public enum EventCode: Sendable, Hashable {
    /// The recorder pipeline crash-restarted, silently splitting the capture
    /// into a new session.
    case recordingInterrupted
    /// Recording storage passed 90% full. Once per fill; re-arms below 90%.
    /// Firmware 1.3.9 (39) and earlier also sent it when usage fell back
    /// from 97% to between 90% and 97%.
    case bufferWarn
    /// Recording storage passed 97% full. Recording is not stopped
    /// automatically.
    case bufferFull
    case unknown(String)

    public init(_ raw: String) {
        switch raw {
        case "recording_interrupted": self = .recordingInterrupted
        case "buffer_warn": self = .bufferWarn
        case "buffer_full": self = .bufferFull
        default: self = .unknown(raw)
        }
    }
}

/// What a paired token may reach. Each manager documents the capability it
/// requires; a token without it gets `403 capability_denied`.
public enum Capability: Sendable, Hashable, Codable {
    case metrics
    case control
    case config
    case offload
    case unknown(String)

    public init(_ raw: String) {
        switch raw {
        case "metrics": self = .metrics
        case "control": self = .control
        case "config": self = .config
        case "offload": self = .offload
        default: self = .unknown(raw)
        }
    }

    public var rawValue: String {
        switch self {
        case .metrics: "metrics"
        case .control: "control"
        case .config: "config"
        case .offload: "offload"
        case .unknown(let raw): raw
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}
