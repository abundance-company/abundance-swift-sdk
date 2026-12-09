import Foundation

/// Everything the device pushes over its live event stream, typed
/// (`GET /v1/events` frame types: `snapshot`, `state`, `telemetry`,
/// `session_published`, `segment_ready`, `error`).
///
/// Under the firmware 1.3 default (live session layout) a stopped session is
/// complete at once and travels by card, so `sessionPublished`,
/// `segmentReady`, and publishing `telemetry` never fire for it. Each
/// `snapshot`, `stateChanged` and `telemetry` event carries the full current
/// state. Read `recordingState` from every one and wait for it to return to
/// idle. Do not wait for `stateChanged` alone. Sometimes a `snapshot` is
/// the only event that reports the transition: the first one after a
/// reconnect, or, on firmware 1.3.9 (39) and earlier, a heartbeat. Then read
/// `recordings.list()` for what is on the card; never wait on
/// `sessionPublished` to learn that a session ended.
///
/// Events arrive in the order the A4 sent them. The SDK does not expose
/// the wire frame's `seq` or `ts`. `seq` counts frames per connection and
/// restarts at 1 on each new connection. `ts` comes from the A4's own
/// clock, which can be wrong.
public enum AbundanceEvent: Sendable {
    /// Stream (re)established. Re-read anything you cache from
    /// `recordings.list()` — the stream has no resume, so events sent while
    /// disconnected are gone.
    case connected
    /// Full snapshot: the first frame on every connect, then a heartbeat
    /// every 20 s. Replace your cached state with it.
    case snapshot(DeviceSnapshot)
    /// A camera, recording, preview, or SD-card transition, with a fresh
    /// snapshot. `.app` means a command caused it; `.reconciled` means the
    /// device changed on its own and the ~2 s watcher (from build 40, also
    /// the 20 s heartbeat) caught it (a session
    /// that hit its maximum length shows `recording.stop_reason`).
    case stateChanged(DeviceSnapshot, source: StateSource)
    /// Staged layout only: post-stop publication progress in
    /// `snapshot.publishing`. Never treat 100% as done — completion is
    /// `sessionPublished`.
    case telemetry(DeviceSnapshot)
    /// Staged layout only: a session finished publishing on the device and
    /// every segment is phone-offloadable. At-least-once: a device restart
    /// mid-offload re-announces with the remaining count, so treat repeats
    /// as updates. Never sent for live-layout (card-only) sessions.
    case sessionPublished(sessionID: String, segmentCount: Int)
    /// Staged layout only: one segment finalized, a low-latency download
    /// nudge. The payload keeps the version-1 shape, so on a dual-stream
    /// segment `video` is empty; fetch the manifest for the real artifact
    /// list. Never sent for live-layout (card-only) sessions.
    case segmentReady(SegmentRef)
    /// A failure or tripped threshold; see `EventCode`.
    case deviceError(code: EventCode, message: String, snapshot: DeviceSnapshot?)
    /// The connection dropped; the SDK is already backing off to reconnect.
    case disconnected(reason: String?)
    /// The stream stopped and will not reconnect. This is the last event,
    /// and the `subscribe()` stream finishes after it. The device answered
    /// 401 or 403:
    /// - `.device` with `deviceCode == .unauthorized` (401): the token is
    ///   expired or unknown.
    /// - `.device` with `deviceCode == .capabilityDenied` (403): the token
    ///   lacks `metrics`.
    /// - `.unexpectedStatus(401)` or `.unexpectedStatus(403)`: the same
    ///   refusals, sent without an error body.
    ///
    /// A 401 or 403 that carries another error code also ends the stream.
    /// Pair again (a new pairing grants `metrics`), then call `subscribe()`
    /// on the device the pairing returns. The old device keeps the refused
    /// token, so subscribing on it ends again at once.
    case ended(AbundanceError)
}

/// One downloadable artifact as listed on the manifest and the
/// `segmentReady` nudge.
public struct ArtifactRef: Codable, Sendable, Equatable {
    public let name: String
    public let sizeBytes: Int64
    public let sha256: String
    /// The phone pulled and acked this video while the session was still
    /// recording (staged layout): the bytes are no longer on the card,
    /// `sha256` is the hash the ack recorded, and the artifact's route
    /// answers 404. Only ever set on `videoLeft` / `videoRight`; false on
    /// everything else.
    public let delivered: Bool

    public init(name: String, sizeBytes: Int64, sha256: String, delivered: Bool = false) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.sha256 = sha256
        self.delivered = delivered
    }

    private enum CodingKeys: String, CodingKey {
        case name, sizeBytes, sha256, delivered
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        sizeBytes = try container.decode(Int64.self, forKey: .sizeBytes)
        sha256 = try container.decode(String.self, forKey: .sha256)
        // Omitted on the wire unless true.
        delivered = try container.decodeIfPresent(Bool.self, forKey: .delivered) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(name, forKey: .name)
        try container.encode(sizeBytes, forKey: .sizeBytes)
        try container.encode(sha256, forKey: .sha256)
        if delivered {
            try container.encode(delivered, forKey: .delivered)
        }
    }
}

/// A freshly finalized segment, as the `segment_ready` nudge names it
/// (staged layout only). The wire shape is version 1's; a dual-stream
/// segment arrives with an empty `video` entry.
public struct SegmentRef: Decodable, Sendable, Equatable {
    public let session: String
    public let index: Int
    public let video: ArtifactRef
    public let imu: ArtifactRef
    public let frames: ArtifactRef

    /// True when the nudge carries no usable video (dual-stream segment):
    /// read `recordings.manifest(session)` for the segment's real files.
    public var isNudgeOnly: Bool {
        video.name.isEmpty || video.sha256.isEmpty
    }
}

/// Wire envelope every SSE frame arrives in.
struct Envelope<T: Decodable & Sendable>: Decodable, Sendable {
    let v: Int
    let seq: Int?
    let ts: Double?
    let data: T
}

/// The `data` payload of a live frame, straight off the wire.
struct LiveFrame: Decodable, Sendable {
    let type: String
    let snapshot: DeviceSnapshot?
    let source: String?
    let code: String?
    let message: String?
    let segment: SegmentRef?
    let session: String?
    let segmentCount: Int?

    /// The typed event, or nil for a frame type this build does not know
    /// (future types ride through unannounced) or one missing its payload.
    var event: AbundanceEvent? {
        switch type {
        case "snapshot":
            return snapshot.map { .snapshot($0) }
        case "state":
            return snapshot.map { .stateChanged($0, source: StateSource(source)) }
        case "telemetry":
            return snapshot.map { .telemetry($0) }
        case "session_published":
            return session.map { .sessionPublished(sessionID: $0, segmentCount: segmentCount ?? 0) }
        case "segment_ready":
            return segment.map { .segmentReady($0) }
        case "error":
            return code.map { .deviceError(code: EventCode($0), message: message ?? "", snapshot: snapshot) }
        default:
            return nil
        }
    }
}
