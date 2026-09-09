import Foundation

/// Everything the device pushes over its live event stream, typed.
public enum AbundanceEvent: Sendable {
    /// Stream (re)established. Drain `recordings.list()` on every one — it is
    /// the authoritative backlog, so a missed nudge loses nothing.
    case connected
    /// Full snapshot: the first frame on every connect, then a heartbeat
    /// every 20 s. Apply as an idempotent merge.
    case snapshot(DeviceSnapshot)
    /// A camera, recording, preview, or SD-card transition, with a fresh
    /// snapshot. `.app` means a command caused it; `.reconciled` means the
    /// device changed on its own and the ~2 s watcher caught it.
    case stateChanged(DeviceSnapshot, source: StateSource)
    /// Post-stop publication progress in `snapshot.publishing`. Never treat
    /// 100% as done — completion is `sessionPublished`.
    case telemetry(DeviceSnapshot)
    /// A session finished publishing; every segment is offloadable.
    /// At-least-once: a device restart mid-offload re-announces with the
    /// remaining count, so treat repeats as updates.
    case sessionPublished(sessionID: String, segmentCount: Int)
    /// One segment finalized: a low-latency download nudge only. The payload
    /// keeps the version-1 shape, so on a capture-profile-2 segment `video`
    /// is empty (and after retirement all three are); fetch the manifest for
    /// the real artifact list.
    case segmentReady(SegmentRef)
    /// A failure or tripped threshold; see `EventCode`.
    case deviceError(code: EventCode, message: String, snapshot: DeviceSnapshot?)
    /// The connection dropped; the SDK is already backing off to reconnect.
    case disconnected(reason: String?)
}

/// One downloadable artifact as listed on the manifest and the
/// `segmentReady` nudge.
public struct ArtifactRef: Codable, Sendable, Equatable {
    public let name: String
    public let sizeBytes: Int64
    public let sha256: String
    /// The phone pulled and acked this video while the session was still
    /// recording (firmware 1.2.0+): the bytes are no longer on the card,
    /// `sha256` is the hash the ack recorded, and the artifact's route
    /// answers 404. Only ever set on `videoLeft` / `videoRight`.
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

/// A freshly finalized segment, as the `segment_ready` nudge names it. The
/// wire shape is version 1's; a capture-profile-2 segment arrives with an
/// empty `video` entry, and a retired one with all three empty.
public struct SegmentRef: Decodable, Sendable, Equatable {
    public let session: String
    public let index: Int
    public let video: ArtifactRef
    public let imu: ArtifactRef
    public let frames: ArtifactRef

    /// True when the nudge carries no usable artifact (capture profile 2):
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
}
