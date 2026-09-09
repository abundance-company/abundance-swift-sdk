import Foundation

/// How a published session's timestamps relate to UTC (`utc_fit`, firmware
/// 1.2.0+). Read it before trusting the CSVs' public timestamp column; the
/// session offloads the same way regardless. The fit runs once, at stop,
/// over the whole session's phone anchors.
public struct UTCFit: Codable, Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        /// Timestamps are UTC and `utcAccuracyNanoseconds` bounds their error.
        case ok
        /// Phone anchors arrived but did not support a fit (`reason` says
        /// why); timestamps are device-clock.
        case failed
        /// No phone anchors at all (recorded standalone from frame zero);
        /// timestamps are device-clock. Wire value `none`.
        case noAnchors = "none"
        case unknown
        public init(_ raw: String?) { self = Status(rawValue: raw ?? "") ?? .unknown }
    }

    public let status: Status
    /// The publisher's explanation of a non-ok status; absent when ok.
    public let reason: String?

    public init(status: Status, reason: String? = nil) {
        self.status = status
        self.reason = reason
    }

    /// Timestamps are UTC. Anything else means device-clock timestamps
    /// (`RecordingManifest.timestampSemantics`).
    public var isUTC: Bool { status == .ok }

    private enum CodingKeys: String, CodingKey {
        case status, reason
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        status = Status(try container.decode(String.self, forKey: .status))
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status.rawValue, forKey: .status)
        try container.encodeIfPresent(reason, forKey: .reason)
    }
}

/// One session as listed by `GET /v1/recordings`.
public struct RecordingSession: Sendable, Equatable, Identifiable {
    public let id: String
    /// `segment_count` as listed: every published segment of a ready
    /// session; for one still recording, its sealed video pairs — except on
    /// a card a 1.1.x device left behind, where the device falls back to
    /// the rolling manifest's own count while offering nothing (read
    /// `offerableSegments`, not this, for what `liveOffload` can pull); 0
    /// otherwise.
    public let segmentCount: Int
    /// Artifact bytes for a ready session; the whole directory tree (what a
    /// discard reclaims) for an incomplete one.
    public let totalBytes: Int64
    public let state: SessionState
    /// Why the session is incomplete; absent when ready.
    public let reason: String?
    /// On an incomplete session (firmware 1.2.0+): whether waiting changes
    /// anything — true while the device is still working on it (recording,
    /// recovery or publication pending), false once publication failed for
    /// good and only a discard reclaims the space. Nil on ready sessions and
    /// on firmware that predates it.
    public let retryable: Bool?
    /// On a ready session (firmware 1.2.0+): whether its timestamps are UTC
    /// or device-clock. Nil on incomplete sessions and on older firmware
    /// (which never listed a device-clock session as ready).
    public let utcFit: UTCFit?

    public init(
        id: String,
        segmentCount: Int,
        totalBytes: Int64,
        state: SessionState,
        reason: String? = nil,
        retryable: Bool? = nil,
        utcFit: UTCFit? = nil
    ) {
        self.id = id
        self.segmentCount = segmentCount
        self.totalBytes = totalBytes
        self.state = state
        self.reason = reason
        self.retryable = retryable
        self.utcFit = utcFit
    }

    /// The session is still being recorded (firmware 1.2.0+). It lists as
    /// `.incomplete`; `offerableSegments` sealed video pairs can be pulled
    /// and acked now with `liveOffload`, the rest once it stops and
    /// publishes, when it becomes `.ready` by itself.
    public var isRecording: Bool {
        state == .incomplete && (reason?.hasPrefix("recording in progress") ?? false)
    }

    /// Sealed video pairs a still-recording session offers right now, read
    /// from the device's reason ("recording in progress; N segments
    /// offerable", internal/store/index.go); 0 when the session is not
    /// recording or the count cannot be read. Deliberately not
    /// `segmentCount`: a 1.1.x rolling-manifest card lists a nonzero count
    /// with "0 segments offerable".
    public var offerableSegments: Int {
        guard isRecording, let reason else { return 0 }
        guard let marker = reason.range(of: Self.offerableMarker) else { return 0 }
        let head = reason[..<marker.lowerBound]
        guard let word = head.split(separator: " ").last, let count = Int(word) else { return 0 }
        return count
    }

    /// The tail of the device's live-session reason; the integer before it
    /// is the offerable pair count.
    static let offerableMarker = " segments offerable"

    /// Published with device-clock timestamps (`utcFit` not ok). Offloads
    /// like any other ready session; the CSVs' timestamp column is not UTC.
    public var isStandalone: Bool {
        utcFit.map { !$0.isUTC } ?? false
    }
}

/// `capture_health` on a version-2 manifest: the device's own verdict on the
/// capture (counted frame drops, audio overruns). A failed session still
/// offloads; the verdict travels with the data.
public enum CaptureHealth: String, Sendable, Equatable {
    case pass, fail, unknown
    public init(_ raw: String?) { self = CaptureHealth(rawValue: raw ?? "") ?? .unknown }
}

/// The session's record (`GET /v1/recordings/{id}/manifest`): what was
/// recorded, how accurate its timing is, and the hash of every file. Store it
/// before downloading anything; every later verification is against this,
/// and once the last segment is acked the device's copy is gone.
///
/// Two shapes ride the same document. Version 1 (firmware 1.0.x) lists a
/// video/IMU/frames triple per segment. Version 2 (firmware 1.1.0+, capture
/// profile 2) lists per-eye H.265 video and the CSVs, plus one session-level
/// PCM sidecar. Cards written by 1.1.x may add a segment MCAP beside the
/// sources or, once the device retired them (`artifactsRetired`), carry only
/// the MCAP; firmware 1.2.0 builds no MCAPs. Read `SegmentInfo.kind` rather
/// than testing fields yourself.
///
/// While a session is still recording (firmware 1.2.0+) the same route
/// answers 200 with a *partial* manifest: `state` `.recording`, only the
/// sealed video pairs as segments (no IMU, frames, audio, or `utcFit`), and
/// empty identity fields. See `isLive` and `SessionOffload.liveOffload`.
public struct RecordingManifest: Decodable, Sendable, Equatable {
    public let version: Int
    public let state: ManifestState
    public let sessionID: String
    /// Boot recovery published this session (the open tail was dropped and
    /// the end anchor synthesized).
    public let recovered: Bool
    public let droppedSegmentIndices: [Int]
    /// Bounds the error on every timestamp in the session's IMU and frame
    /// data, anchoring and clock-fit error sources both. 0 on a standalone
    /// (device-clock) session, which makes no UTC claim.
    public let utcAccuracyNanoseconds: Int64
    /// Whether the timestamps are UTC (firmware 1.2.0+; always present on a
    /// published manifest, absent on a partial one and on older firmware,
    /// whose published sessions were always UTC).
    public let utcFit: UTCFit?
    /// Published with device-clock timestamps; set together with
    /// `timestampSemantics` (firmware 1.2.0+). Absent on UTC sessions.
    public let standalone: Bool?
    /// `device_monotonic_nanoseconds` on a standalone session; absent on UTC
    /// sessions.
    public let timestampSemantics: String?
    /// The sensor-delay offset has been applied to the IMU data; false means a
    /// known systematic bias is still uncorrected.
    public let absoluteUVCLatencyCalibrated: Bool
    /// The exact correction applied. Invertible: the raw FPGA column is
    /// untouched, so subtracting this returns the uncorrected value.
    public let imuTimeOffsetNanoseconds: Int64
    /// Identity of the recording device. Empty strings on a partial (live)
    /// manifest, and on any manifest that omits them.
    public let deviceId: String
    public let factoryUuid: String
    public let cameraFirmwareVersion: String
    public let nanopiFirmwareVersion: String
    /// Encoder bitrate the session was captured at. Version 1: the single
    /// panoramic H.264 stream. Version 2: per eye, H.265. Nil on manifests
    /// written before the setting existed (firmware 1.0.6 and earlier).
    public let videoBitrateMbps: Int?
    /// `2` on every capture-profile-2 session; nil on version 1.
    public let captureProfile: Int?
    /// A 1.1.x device verified every segment MCAP and deleted the source
    /// files. Segments then carry only `mcap`, and the side-file routes
    /// answer 404. Never set on a session recorded by firmware 1.2.0+.
    public let artifactsRetired: Bool
    /// The session-level PCM sidecar (S16LE, 48 kHz, stereo) of a non-retired
    /// capture-profile-2 session. Nil on version 1, after retirement (the
    /// audio lives on inside each MCAP), and on a partial manifest.
    public let audio: ArtifactRef?
    /// The device's capture verdict; `.unknown` when the manifest predates it.
    public let captureHealth: CaptureHealth
    public let segments: [SegmentInfo]

    /// The session is still recording and this is its partial manifest:
    /// only sealed video pairs (`SegmentKind.live`), nothing else yet.
    public var isLive: Bool { state == .recording }

    /// Published with device-clock timestamps (`standalone`, or `utcFit` not
    /// ok). False on a partial manifest: the fit has not run yet.
    public var isStandalone: Bool {
        if let standalone { return standalone }
        return utcFit.map { !$0.isUTC } ?? false
    }

    private enum CodingKeys: String, CodingKey {
        // Post-snake-conversion key names (the decoder maps utc_accuracy_ns
        // to utcAccuracyNs before matching).
        case version
        case state
        case sessionId
        case recovered
        case droppedSegmentIndices
        case utcAccuracyNs
        case utcFit
        case standalone
        case timestampSemantics
        case absoluteUvcLatencyCalibrated
        case imuTimeOffsetNs
        case deviceId
        case factoryUuid
        case cameraFirmwareVersion
        case nanopiFirmwareVersion
        case videoBitrateMbps
        case captureProfile
        case artifactsRetired
        case audio
        case captureHealth
        case segments
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = try container.decode(Int.self, forKey: .version)
        state = ManifestState(try container.decode(String.self, forKey: .state))
        sessionID = try container.decode(String.self, forKey: .sessionId)
        recovered = try container.decodeIfPresent(Bool.self, forKey: .recovered) ?? false
        // Serialized as JSON null when no segment was dropped.
        droppedSegmentIndices = try container.decodeIfPresent([Int].self, forKey: .droppedSegmentIndices) ?? []
        // 0 on standalone sessions; tolerate its absence as the same claim.
        utcAccuracyNanoseconds = try container.decodeIfPresent(Int64.self, forKey: .utcAccuracyNs) ?? 0
        utcFit = try container.decodeIfPresent(UTCFit.self, forKey: .utcFit)
        standalone = try container.decodeIfPresent(Bool.self, forKey: .standalone)
        timestampSemantics = try container.decodeIfPresent(String.self, forKey: .timestampSemantics)
        absoluteUVCLatencyCalibrated = try container.decodeIfPresent(Bool.self, forKey: .absoluteUvcLatencyCalibrated) ?? false
        imuTimeOffsetNanoseconds = try container.decodeIfPresent(Int64.self, forKey: .imuTimeOffsetNs) ?? 0
        // Identity fields are informational: a manifest without them (a
        // partial one serializes them empty; a future one may omit them)
        // must still offload.
        deviceId = try container.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        factoryUuid = try container.decodeIfPresent(String.self, forKey: .factoryUuid) ?? ""
        cameraFirmwareVersion = try container.decodeIfPresent(String.self, forKey: .cameraFirmwareVersion) ?? ""
        nanopiFirmwareVersion = try container.decodeIfPresent(String.self, forKey: .nanopiFirmwareVersion) ?? ""
        videoBitrateMbps = try container.decodeIfPresent(Int.self, forKey: .videoBitrateMbps)
        captureProfile = try container.decodeIfPresent(Int.self, forKey: .captureProfile)
        artifactsRetired = try container.decodeIfPresent(Bool.self, forKey: .artifactsRetired) ?? false
        audio = try container.decodeIfPresent(ArtifactRef.self, forKey: .audio)
        captureHealth = CaptureHealth(try container.decodeIfPresent(String.self, forKey: .captureHealth))
        segments = try container.decode([SegmentInfo].self, forKey: .segments)
    }
}

/// Which artifact set a segment carries. Decides the download paths and the
/// ack proof; the courier reads it, and so should any client walking a
/// manifest by hand.
public enum SegmentKind: Sendable, Equatable {
    /// Firmware 1.0.x: one panoramic H.264 `.ts` plus IMU and frames CSVs.
    /// Ack proof: video, IMU, and frames hashes.
    case legacy
    /// Capture profile 2, published: left and right H.265 `.ts` and the CSVs,
    /// plus a segment MCAP on cards written by 1.1.x. Ack proof: left, right,
    /// IMU, and frames hashes, and the MCAP hash when one is listed — unless
    /// the video pair is `SegmentInfo.isDelivered` (acked mid-session), when
    /// only the IMU and frames hashes are asked for.
    case dual
    /// Capture profile 2 after a 1.1.x retirement: the MCAP is the only
    /// artifact and its hash is the whole ack proof.
    case retired
    /// A sealed video pair of a session still recording (firmware 1.2.0+),
    /// as listed on a partial manifest: left and right `.ts` and nothing
    /// else. Ack proof: left and right hashes; the CSVs follow after stop.
    case live
}

/// One eye of the stereo pair, as named on the wire.
public enum VideoEye: String, Sendable, Equatable, CaseIterable {
    case left, right
}

/// The role an artifact plays in a segment; the courier names local files
/// after the artifact, not the role, so this is for bookkeeping.
public enum ArtifactRole: String, Sendable, Equatable {
    case video, videoLeft, videoRight, mcap, imu, frames, audio
}

/// One segment's downloadable artifacts, as listed on the manifest. Every
/// field is optional on the wire; `kind` says which combination this is.
public struct SegmentInfo: Decodable, Sendable, Equatable, Identifiable {
    public let index: Int
    /// Version 1 only: the panoramic `.ts`.
    public let video: ArtifactRef?
    /// Capture profile 2, before retirement. `delivered` on both once the
    /// pair was acked mid-session (firmware 1.2.0+): the entries stay for
    /// their hashes, but there is nothing left to download.
    public let videoLeft: ArtifactRef?
    public let videoRight: ArtifactRef?
    /// Cards written by 1.1.x only: the self-contained dataset (per-eye
    /// video, IMU, frame timing, audio, the session manifest and user
    /// metadata as metadata records). Survives retirement. Never listed on
    /// a session recorded by firmware 1.2.0+.
    public let mcap: ArtifactRef?
    /// Absent after retirement and on a partial (live) manifest.
    public let imu: ArtifactRef?
    public let frames: ArtifactRef?

    public var id: Int { index }

    public init(
        index: Int,
        video: ArtifactRef? = nil,
        videoLeft: ArtifactRef? = nil,
        videoRight: ArtifactRef? = nil,
        mcap: ArtifactRef? = nil,
        imu: ArtifactRef? = nil,
        frames: ArtifactRef? = nil
    ) {
        self.index = index
        self.video = video
        self.videoLeft = videoLeft
        self.videoRight = videoRight
        self.mcap = mcap
        self.imu = imu
        self.frames = frames
    }

    /// Nil when the manifest lists a combination this SDK does not know; the
    /// courier skips such a segment rather than guessing an ack proof.
    public var kind: SegmentKind? {
        if mcap != nil, video == nil, videoLeft == nil, videoRight == nil, imu == nil, frames == nil {
            return .retired
        }
        if videoLeft != nil, videoRight != nil, video == nil, mcap == nil, imu == nil, frames == nil {
            return .live
        }
        // The MCAP is optional here: 1.1.x cards list one beside the sources,
        // 1.2.0+ never does.
        if videoLeft != nil, videoRight != nil, imu != nil, frames != nil, video == nil {
            return .dual
        }
        if video != nil, imu != nil, frames != nil, videoLeft == nil, videoRight == nil, mcap == nil {
            return .legacy
        }
        return nil
    }

    /// The video pair was pulled and acked while the session recorded
    /// (firmware 1.2.0+): both entries are `delivered`, nothing of the video
    /// remains on the card, and the ack after stop covers the CSVs only.
    /// The device acks the pair atomically, so one eye delivered without the
    /// other never occurs on a valid manifest.
    public var isDelivered: Bool {
        videoLeft?.delivered == true && videoRight?.delivered == true
    }

    /// The artifacts still on the device for this segment, in download
    /// order (video first, CSVs last), each with its role. Delivered video
    /// entries are left out: their route answers 404.
    public var artifacts: [(role: ArtifactRole, artifact: ArtifactRef)] {
        var list: [(ArtifactRole, ArtifactRef)] = []
        if let video, !video.delivered { list.append((.video, video)) }
        if let videoLeft, !videoLeft.delivered { list.append((.videoLeft, videoLeft)) }
        if let videoRight, !videoRight.delivered { list.append((.videoRight, videoRight)) }
        if let mcap, !mcap.delivered { list.append((.mcap, mcap)) }
        if let imu, !imu.delivered { list.append((.imu, imu)) }
        if let frames, !frames.delivered { list.append((.frames, frames)) }
        return list.map { (role: $0.0, artifact: $0.1) }
    }

    /// Bytes across every artifact still to download (`artifacts`).
    public var totalBytes: Int64 {
        artifacts.reduce(0) { $0 + $1.artifact.sizeBytes }
    }
}

/// One file a segment fetch left on disk, verified.
public struct SegmentFile: Sendable, Equatable {
    public let role: ArtifactRole
    public let artifact: ArtifactRef
    public let url: URL
}

/// What one segment fetch left on disk, verified.
public struct SegmentFiles: Sendable, Equatable {
    public let index: Int
    public let files: [SegmentFile]

    public func url(for role: ArtifactRole) -> URL? {
        files.first(where: { $0.role == role })?.url
    }
}

/// One finalized per-session log artifact (`GET /v1/recordings/{id}/logs`),
/// and the receipt for an uploaded `user_metadata.json`.
public struct LogArtifact: Sendable, Equatable, Decodable {
    public let name: String
    public let sizeBytes: Int64
    public let sha256: String
}

/// Progress of the whole-session courier (and of the live drain).
public struct OffloadProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case manifest
        /// The session-level PCM sidecar of a non-retired capture-profile-2
        /// session. It has no ack of its own; the last segment ack reclaims it.
        case audio
        case segment(Int)
        /// The segment stays on the device unacked. After stop: it lists an
        /// artifact set this SDK does not recognize, nothing of it was
        /// downloaded, and the courier stops walking segments here (later
        /// acks would be refused out of order) — update the SDK and rerun.
        /// During a live drain: an unrecognized set, or a pair the device
        /// refused to release (`pts_cache_missing`; its videos are on disk
        /// already) — the drain continues and the pair offloads after stop.
        case skipped(Int)
        case log(String)
        case done
    }

    public let sessionID: String
    public let phase: Phase
    /// The artifact currently transferring; nil on ack and done events.
    public let artifactName: String?
    public let bytesReceived: Int64
    public let totalBytes: Int64
    /// True once the phase's artifacts are acked and the device's copy is
    /// gone. On `.done`: true when every segment was acked, false when one
    /// was skipped.
    public let acked: Bool
}
