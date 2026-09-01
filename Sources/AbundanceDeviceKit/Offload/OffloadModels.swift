import Foundation

/// One session as listed by `GET /v1/recordings`.
public struct RecordingSession: Sendable, Equatable, Identifiable {
    public let id: String
    public let segmentCount: Int
    /// Artifact bytes for a ready session; the whole directory tree (what a
    /// discard reclaims) for an incomplete one.
    public let totalBytes: Int64
    public let state: SessionState
    /// Why the session is incomplete; absent when ready.
    public let reason: String?
    /// Segments whose MCAP has already landed on the card while the session
    /// still drains from the device's internal staging volume. Present only
    /// mid-drain (firmware 1.1.1+); nil otherwise.
    public let segmentsDrained: Int?
    /// Bytes already on the card for a draining session. See `segmentsDrained`.
    public let drainedBytes: Int64?

    public init(
        id: String,
        segmentCount: Int,
        totalBytes: Int64,
        state: SessionState,
        reason: String? = nil,
        segmentsDrained: Int? = nil,
        drainedBytes: Int64? = nil
    ) {
        self.id = id
        self.segmentCount = segmentCount
        self.totalBytes = totalBytes
        self.state = state
        self.reason = reason
        self.segmentsDrained = segmentsDrained
        self.drainedBytes = drainedBytes
    }

    /// The device is still moving this session onto the card; it flips to
    /// `.ready` by itself. Every other incomplete session never will.
    public var isDraining: Bool {
        state == .incomplete && (reason?.contains("retry shortly") ?? false)
    }

    /// Recorded with no phone anchors (device-clock timestamps). The API never
    /// offers it for offload; pull the card to retrieve it.
    public var isStandalone: Bool {
        reason?.hasPrefix("standalone") ?? false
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
/// profile 2) lists per-eye H.265 video, the segment MCAP, and the CSVs, plus
/// one session-level PCM sidecar; once every MCAP is verified the device
/// retires the sources and the manifest says `artifactsRetired`, after which
/// each segment carries only its MCAP. Read `SegmentInfo.kind` rather than
/// testing fields yourself.
public struct RecordingManifest: Decodable, Sendable, Equatable {
    public let version: Int
    public let state: ManifestState
    public let sessionID: String
    /// Boot recovery published this session (the open tail was dropped and
    /// the end anchor synthesized).
    public let recovered: Bool
    public let droppedSegmentIndices: [Int]
    /// Bounds the error on every timestamp in the session's IMU and frame
    /// data, anchoring and clock-fit error sources both.
    public let utcAccuracyNanoseconds: Int64
    /// The sensor-delay offset has been applied to the IMU data; false means a
    /// known systematic bias is still uncorrected.
    public let absoluteUVCLatencyCalibrated: Bool
    /// The exact correction applied. Invertible: the raw FPGA column is
    /// untouched, so subtracting this returns the uncorrected value.
    public let imuTimeOffsetNanoseconds: Int64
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
    /// The device verified every segment MCAP and deleted the source files.
    /// Segments then carry only `mcap`, and the side-file routes answer 404.
    public let artifactsRetired: Bool
    /// The session-level PCM sidecar (S16LE, 48 kHz, stereo) of a non-retired
    /// capture-profile-2 session. Nil on version 1 and after retirement (the
    /// audio lives on inside each MCAP).
    public let audio: ArtifactRef?
    /// The device's capture verdict; `.unknown` when the manifest predates it.
    public let captureHealth: CaptureHealth
    public let segments: [SegmentInfo]

    private enum CodingKeys: String, CodingKey {
        // Post-snake-conversion key names (the decoder maps utc_accuracy_ns
        // to utcAccuracyNs before matching).
        case version
        case state
        case sessionId
        case recovered
        case droppedSegmentIndices
        case utcAccuracyNs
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
        utcAccuracyNanoseconds = try container.decode(Int64.self, forKey: .utcAccuracyNs)
        absoluteUVCLatencyCalibrated = try container.decodeIfPresent(Bool.self, forKey: .absoluteUvcLatencyCalibrated) ?? false
        imuTimeOffsetNanoseconds = try container.decodeIfPresent(Int64.self, forKey: .imuTimeOffsetNs) ?? 0
        deviceId = try container.decode(String.self, forKey: .deviceId)
        factoryUuid = try container.decode(String.self, forKey: .factoryUuid)
        cameraFirmwareVersion = try container.decode(String.self, forKey: .cameraFirmwareVersion)
        nanopiFirmwareVersion = try container.decode(String.self, forKey: .nanopiFirmwareVersion)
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
    /// Capture profile 2 before retirement: left and right H.265 `.ts`, the
    /// segment MCAP, and the CSVs. Ack proof: all five hashes.
    case dual
    /// Capture profile 2 after retirement: the MCAP is the only artifact and
    /// its hash is the whole ack proof.
    case retired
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
    /// Capture profile 2, before retirement.
    public let videoLeft: ArtifactRef?
    public let videoRight: ArtifactRef?
    /// Capture profile 2: the self-contained dataset (per-eye video, IMU,
    /// frame timing, audio, the session manifest and user metadata as
    /// metadata records). The transport artifact; survives retirement.
    public let mcap: ArtifactRef?
    /// Absent after retirement.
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
    /// courier refuses such a segment rather than guessing an ack proof.
    public var kind: SegmentKind? {
        if let mcap = mcap, video == nil, videoLeft == nil, videoRight == nil, imu == nil, frames == nil {
            _ = mcap
            return .retired
        }
        if videoLeft != nil, videoRight != nil, mcap != nil, imu != nil, frames != nil, video == nil {
            return .dual
        }
        if video != nil, imu != nil, frames != nil, videoLeft == nil, videoRight == nil, mcap == nil {
            return .legacy
        }
        return nil
    }

    /// The artifacts this segment lists, in download order (video first,
    /// CSVs last), each with its role.
    public var artifacts: [(role: ArtifactRole, artifact: ArtifactRef)] {
        var list: [(ArtifactRole, ArtifactRef)] = []
        if let video { list.append((.video, video)) }
        if let videoLeft { list.append((.videoLeft, videoLeft)) }
        if let videoRight { list.append((.videoRight, videoRight)) }
        if let mcap { list.append((.mcap, mcap)) }
        if let imu { list.append((.imu, imu)) }
        if let frames { list.append((.frames, frames)) }
        return list.map { (role: $0.0, artifact: $0.1) }
    }

    /// Bytes across every listed artifact.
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

/// Progress of the whole-session courier.
public struct OffloadProgress: Sendable, Equatable {
    public enum Phase: Sendable, Equatable {
        case manifest
        /// The session-level PCM sidecar of a non-retired capture-profile-2
        /// session. It has no ack of its own; the last segment ack reclaims it.
        case audio
        case segment(Int)
        case log(String)
        case done
    }

    public let sessionID: String
    public let phase: Phase
    /// The artifact currently transferring; nil on ack and done events.
    public let artifactName: String?
    public let bytesReceived: Int64
    public let totalBytes: Int64
    /// True once the phase's artifacts are acked and the device's copy is gone.
    public let acked: Bool
}
