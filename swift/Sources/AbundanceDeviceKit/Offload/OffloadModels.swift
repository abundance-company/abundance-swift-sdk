import Foundation

/// How a recorded session leaves the device.
///
/// Firmware 1.3 records in the *live* layout by default
/// (`SESSION_LAYOUT=live`): the session is written straight to the SD card
/// with raw per-segment rows that are timed after the fact, so it travels on
/// the card itself. The device lists such a session like any other but
/// refuses its manifest and artifacts with `409 card_only` (before build 37,
/// `500 internal` once it has sealed segments: a known defect, see
/// `RecordingSession.offloadPath`). A device
/// configured for the *staged* layout still publishes sessions that a phone
/// can pull over Wi-Fi with `SessionOffload.offload(_:to:)`.
public enum OffloadPath: String, Sendable, Equatable, CaseIterable {
    /// The session is offloaded by removing or reading the SD card. The
    /// device answers its manifest and artifact routes with `card_only`
    /// (`AbundanceError.cardOnly`); `discard` still works.
    case card
    /// The device serves the session's manifest and artifacts over HTTP:
    /// download, verify, and ack it with `SessionOffload.offload(_:to:)`.
    case phone
}

/// How a published session's timestamps relate to UTC (`utc_fit`). Read it
/// before trusting the CSVs' public timestamp column; the session offloads
/// the same way regardless. The fit runs once, at stop, over the whole
/// session's phone time anchors.
public struct UTCFit: Codable, Sendable, Equatable {
    public enum Status: String, Sendable, Equatable {
        /// Timestamps are UTC; `utcAccuracyNanoseconds` estimates their error.
        case ok
        /// Phone anchors arrived but did not support a fit (`reason` says
        /// why); timestamps are device-clock. Staged layout only.
        case failed
        /// Recorded without usable phone anchors; timestamps are
        /// device-clock. Wire value `none`.
        case noAnchors = "none"
        case unknown
        public init(_ raw: String?) { self = Status(rawValue: raw ?? "") ?? .unknown }
    }

    public let status: Status
    /// The device's explanation of a non-ok status; absent when ok. Read
    /// `reasonCode` rather than parsing it.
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
    /// `segment_count` as listed: the sealed segments of a live-layout
    /// session (recording or not), every published segment of a ready staged
    /// session, the sealed video pairs of a staged session still recording,
    /// and 0 otherwise.
    public let segmentCount: Int
    /// Artifact bytes for a ready session; the whole directory tree (what a
    /// discard reclaims) for an incomplete one.
    public let totalBytes: Int64
    public let state: SessionState
    /// Why the session is incomplete; absent when ready.
    public let reason: String?
    /// On an incomplete session: whether waiting changes anything — true
    /// while the device is still working on it (recording, recovery or
    /// publication pending), false once publication failed for good and only
    /// a discard reclaims the space. Nil on ready sessions.
    public let retryable: Bool?
    /// On a ready session: whether its timestamps are UTC or device-clock.
    /// Nil on incomplete sessions.
    public let utcFit: UTCFit?
    /// How this session leaves the device, when known. `SessionOffload.list()`
    /// fills it from the device's reason for a session still recording, and
    /// asks the device (a manifest probe) for every other session that may
    /// still complete (`retryable` not false). Nil when neither says, and
    /// when the listing was taken without resolving it.
    ///
    /// Firmware before build 37 (1.3.6 and earlier) has a defect: a
    /// live-layout session with sealed segments lists as `.incomplete`
    /// ("recording in progress; 0 segments offerable" while recording, then
    /// "recording ended without a stop; recovery pending" for good) and its
    /// manifest answers `500 internal` instead of `409 card_only`. On those
    /// builds the probe reads that 500 as `.card`. From build 37 such a
    /// session lists like any other and its manifest answers `card_only`.
    public let offloadPath: OffloadPath?

    public init(
        id: String,
        segmentCount: Int,
        totalBytes: Int64,
        state: SessionState,
        reason: String? = nil,
        retryable: Bool? = nil,
        utcFit: UTCFit? = nil,
        offloadPath: OffloadPath? = nil
    ) {
        self.id = id
        self.segmentCount = segmentCount
        self.totalBytes = totalBytes
        self.state = state
        self.reason = reason
        self.retryable = retryable
        self.utcFit = utcFit
        self.offloadPath = offloadPath ?? Self.offloadPathHint(state: state, reason: reason)
    }

    /// A copy with `offloadPath` replaced.
    func with(offloadPath: OffloadPath?) -> RecordingSession {
        RecordingSession(
            id: id, segmentCount: segmentCount, totalBytes: totalBytes, state: state,
            reason: reason, retryable: retryable, utcFit: utcFit, offloadPath: offloadPath
        )
    }

    /// The session is still being recorded. It lists as `.incomplete` and
    /// becomes `.ready` by itself once it stops.
    public var isRecording: Bool {
        state == .incomplete && (reason?.hasPrefix(Self.recordingPrefix) ?? false)
    }

    /// Recorded with device-clock timestamps (`utcFit` not ok). The CSVs'
    /// timestamp column is not UTC.
    public var isStandalone: Bool {
        utcFit.map { !$0.isUTC } ?? false
    }

    /// The device's reason on a session still recording, in both layouts
    /// (internal/store/index.go).
    static let recordingPrefix = "recording in progress"
    /// Tail of a live-layout recording reason: "recording in progress; N
    /// segments on the card".
    static let cardReasonSuffix = " segments on the card"
    /// Tail of a staged-layout recording reason: "recording in progress; N
    /// segments offerable".
    static let phoneReasonSuffix = " segments offerable"

    /// What the listing alone says about the offload path. Only a session
    /// still recording carries a layout-specific reason; a ready session
    /// lists identically in both layouts, so it needs the manifest probe in
    /// `SessionOffload.list()`.
    ///
    /// "N segments offerable" means `.phone` only when N > 0. Firmware
    /// before build 37 cannot parse a live manifest that lists segments (the
    /// recorder writes each segment's `frames` as an integer), so a live
    /// session being recorded lists with the staged wording and N = 0. A
    /// staged session with nothing sealed has nothing to offload yet either,
    /// so N = 0 is left unresolved for the manifest probe.
    static func offloadPathHint(state: SessionState, reason: String?) -> OffloadPath? {
        guard state == .incomplete, let reason, reason.hasPrefix(recordingPrefix) else { return nil }
        if reason.hasSuffix(cardReasonSuffix) { return .card }
        if reason.hasSuffix(phoneReasonSuffix) {
            let head = reason.dropLast(phoneReasonSuffix.count)
            let count = head.split(separator: " ").last.flatMap { Int($0) } ?? 0
            return count > 0 ? .phone : nil
        }
        return nil
    }
}

/// `capture_health` on a manifest: the device's own verdict on the capture
/// (counted frame drops, audio overruns). A failed session still offloads;
/// the verdict travels with the data.
public enum CaptureHealth: String, Sendable, Equatable {
    case pass, fail, unknown
    public init(_ raw: String?) { self = CaptureHealth(rawValue: raw ?? "") ?? .unknown }
}

/// The session's record (`GET /v1/recordings/{id}/manifest`) for a session
/// the device serves to phones (`OffloadPath.phone`): what was recorded, how
/// accurate its timing is, and the hash of every file. Store it before
/// downloading anything; every later verification is against this, and once
/// the last segment is acked the device's copy is gone.
///
/// A live-layout session has no such document on the wire: the route answers
/// `409 card_only` and `SessionOffload.manifest(_:)` throws
/// `AbundanceError.cardOnly`.
///
/// Each segment carries left and right H.265 MPEG-TS (AAC audio rides in the
/// left stream) plus the IMU and frame-timing CSVs. A manifest that lists
/// anything else — a session-level PCM sidecar, MCAPs, or a single panoramic
/// video left on the card by older firmware — names those files in
/// `unsupportedArtifactNames`, and the courier refuses it rather than ack
/// data it did not fetch.
///
/// While a staged session is still recording the route answers with a
/// *partial* manifest (`isPartial`, `state == .recording`): sealed video
/// pairs only. The courier refuses it; offload the session once it is ready.
public struct RecordingManifest: Decodable, Sendable, Equatable {
    public let version: Int
    public let state: ManifestState
    public let sessionID: String
    /// Boot recovery published this session (the open tail was dropped and
    /// the end anchor synthesized).
    public let recovered: Bool
    public let droppedSegmentIndices: [Int]
    /// Estimated error of the session's IMU and frame timestamps: the start
    /// anchor's uncertainty plus the clock fit's worst residual. Not a strict
    /// bound; drift after the anchor is assumed zero, so rows late in a long
    /// session can be off by more. 0 on a standalone (device-clock) session, which makes no UTC
    /// claim.
    public let utcAccuracyNanoseconds: Int64
    /// Whether the timestamps are UTC. Present on a published manifest,
    /// absent on a partial one.
    public let utcFit: UTCFit?
    /// Published with device-clock timestamps; set together with
    /// `timestampSemantics`. Absent on UTC sessions.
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
    /// Identity of the recording device. Empty strings on a partial manifest
    /// and on any manifest that omits them.
    public let deviceId: String
    public let factoryUuid: String
    public let cameraFirmwareVersion: String
    public let nanopiFirmwareVersion: String
    /// The SD card the session was recorded onto (its CID, serial and
    /// size), so a card read at a hub can be matched to the session. Nil
    /// when the manifest does not carry it.
    public let sdCard: DeviceSnapshot.Storage.SDCard?
    /// Per-eye H.265 encoder bitrate the session was captured at.
    public let videoBitrateMbps: Int?
    /// `2` on every session this SDK offloads.
    public let captureProfile: Int?
    /// The device's capture verdict; `.unknown` when the manifest omits it.
    public let captureHealth: CaptureHealth
    public let segments: [SegmentInfo]
    /// Files the manifest lists that this SDK does not download: a
    /// session-level PCM sidecar (`AUDIO_PCM_SIDECAR=1`), segment MCAPs or
    /// single panoramic videos left by older firmware, and video entries
    /// already released mid-session by another client. Empty on every
    /// session firmware 1.3 records with its default settings. When not
    /// empty, `SessionOffload.offload(_:to:)` refuses the session before
    /// acking anything; read the card instead, or `discard` it.
    public let unsupportedArtifactNames: [String]

    /// The session is still recording and this is its partial manifest:
    /// sealed video pairs only, nothing to offload yet.
    public var isPartial: Bool { state == .recording }

    @available(*, deprecated, renamed: "isPartial")
    public var isLive: Bool { isPartial }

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
        case sdCard
        case videoBitrateMbps
        case captureProfile
        case captureHealth
        case segments
        // Listed only to be refused: see `unsupportedArtifactNames`.
        case audio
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
        // partial one serializes them empty) must still offload.
        deviceId = try container.decodeIfPresent(String.self, forKey: .deviceId) ?? ""
        factoryUuid = try container.decodeIfPresent(String.self, forKey: .factoryUuid) ?? ""
        cameraFirmwareVersion = try container.decodeIfPresent(String.self, forKey: .cameraFirmwareVersion) ?? ""
        nanopiFirmwareVersion = try container.decodeIfPresent(String.self, forKey: .nanopiFirmwareVersion) ?? ""
        sdCard = try container.decodeIfPresent(DeviceSnapshot.Storage.SDCard.self, forKey: .sdCard)
        videoBitrateMbps = try container.decodeIfPresent(Int.self, forKey: .videoBitrateMbps)
        captureProfile = try container.decodeIfPresent(Int.self, forKey: .captureProfile)
        captureHealth = CaptureHealth(try container.decodeIfPresent(String.self, forKey: .captureHealth))
        segments = try container.decode([SegmentInfo].self, forKey: .segments)
        var unsupported: [String] = []
        if let audio = try container.decodeIfPresent(ListedFile.self, forKey: .audio) {
            unsupported.append(audio.name)
        }
        unsupported += segments.flatMap(\.unsupportedArtifactNames)
        unsupportedArtifactNames = unsupported
    }
}

/// Which artifact set a segment carries; decides the download routes and the
/// ack proof. Nil (`SegmentInfo.kind`) means a set this SDK does not
/// offload, and the courier leaves such a segment on the device.
public enum SegmentKind: Sendable, Equatable {
    /// Left and right H.265 `.ts` plus the IMU and frame-timing CSVs. Ack
    /// proof: left, right, IMU, and frames hashes.
    case dual
}

/// One eye of the stereo pair, as named on the wire.
public enum VideoEye: String, Sendable, Equatable, CaseIterable {
    case left, right
}

/// The role an artifact plays in a segment; the courier names local files
/// after the artifact, not the role, so this is for bookkeeping.
public enum ArtifactRole: String, Sendable, Equatable {
    case videoLeft, videoRight, imu, frames
}

/// One segment's downloadable artifacts, as listed on the manifest. Every
/// field is optional on the wire; `kind` says whether this is a set the SDK
/// offloads.
public struct SegmentInfo: Decodable, Sendable, Equatable, Identifiable {
    public let index: Int
    /// Left-eye H.265 MPEG-TS; carries the session's AAC audio.
    public let videoLeft: ArtifactRef?
    public let videoRight: ArtifactRef?
    /// IMU samples. Absent on a partial manifest.
    public let imu: ArtifactRef?
    /// Frame-index to exposure-interval map. Absent on a partial manifest.
    public let frames: ArtifactRef?
    /// Files this segment lists that the SDK does not download (an MCAP, a
    /// single panoramic video, or a video entry another client already
    /// released mid-session). Non-empty means `kind` is nil.
    public let unsupportedArtifactNames: [String]

    public var id: Int { index }

    public init(
        index: Int,
        videoLeft: ArtifactRef? = nil,
        videoRight: ArtifactRef? = nil,
        imu: ArtifactRef? = nil,
        frames: ArtifactRef? = nil
    ) {
        self.index = index
        self.videoLeft = videoLeft
        self.videoRight = videoRight
        self.imu = imu
        self.frames = frames
        self.unsupportedArtifactNames = []
    }

    private enum CodingKeys: String, CodingKey {
        case index, videoLeft, videoRight, imu, frames
        // Listed only to be refused.
        case video, mcap
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = try container.decode(Int.self, forKey: .index)
        videoLeft = try container.decodeIfPresent(ArtifactRef.self, forKey: .videoLeft)
        videoRight = try container.decodeIfPresent(ArtifactRef.self, forKey: .videoRight)
        imu = try container.decodeIfPresent(ArtifactRef.self, forKey: .imu)
        frames = try container.decodeIfPresent(ArtifactRef.self, forKey: .frames)
        var unsupported: [String] = []
        for key in [CodingKeys.video, .mcap] {
            if let file = try container.decodeIfPresent(ListedFile.self, forKey: key) {
                unsupported.append(file.name)
            }
        }
        // A video entry flagged delivered was released mid-session: its
        // route answers 404 and the ack it needs is not one this SDK sends.
        for key in [CodingKeys.videoLeft, .videoRight, .imu, .frames] {
            if let file = try container.decodeIfPresent(ListedFile.self, forKey: key), file.delivered == true {
                unsupported.append(file.name)
            }
        }
        unsupportedArtifactNames = unsupported
    }

    /// `.dual` for the one set this SDK offloads; nil for anything else (a
    /// partial manifest's video-only pair, or a segment with
    /// `unsupportedArtifactNames`). The courier never guesses an ack proof
    /// for a nil kind.
    public var kind: SegmentKind? {
        guard unsupportedArtifactNames.isEmpty else { return nil }
        if videoLeft != nil, videoRight != nil, imu != nil, frames != nil {
            return .dual
        }
        return nil
    }

    /// The segment's artifacts in download order (video first, CSVs last),
    /// each with its role.
    public var artifacts: [(role: ArtifactRole, artifact: ArtifactRef)] {
        var list: [(role: ArtifactRole, artifact: ArtifactRef)] = []
        if let videoLeft { list.append((.videoLeft, videoLeft)) }
        if let videoRight { list.append((.videoRight, videoRight)) }
        if let imu { list.append((.imu, imu)) }
        if let frames { list.append((.frames, frames)) }
        return list
    }

    /// Bytes across every artifact (`artifacts`).
    public var totalBytes: Int64 {
        artifacts.reduce(0) { $0 + $1.artifact.sizeBytes }
    }
}

/// The name (and delivered flag) of any listed file, decoded independently
/// of `ArtifactRef` so refusal never depends on that type's fields.
private struct ListedFile: Decodable {
    let name: String
    let delivered: Bool?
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
        case segment(Int)
        /// The segment stays on the device unacked: it lists an artifact set
        /// this SDK does not offload, nothing of it was downloaded, and the
        /// courier stops walking segments here (later acks would be refused
        /// out of order).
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
