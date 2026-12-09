import Foundation

/// Session offload: list, download with verification, ack, discard, logs,
/// plus the whole-session courier. Requires `offload`.
///
/// Firmware 1.3 records in the live layout by default: those sessions leave
/// the device on its SD card (`OffloadPath.card`), and every manifest,
/// segment, and artifact read of one throws `.device(.cardOnly)`
/// (`AbundanceError.isCardOnly`). `list()` says up front which path each
/// session takes. Listing, logs, and `discard` work for both.
///
/// For sessions the device still serves (`OffloadPath.phone`, staged layout)
/// the contract is: nothing is deleted until you ack, the ack carries the
/// hashes of what you downloaded, and acks go in segment order. A failed
/// download costs nothing.
public struct SessionOffload: Sendable {
    let connection: DeviceConnection
    let liveManifestsAnswer500: Bool
    /// Wait between the courier's log-ack attempts. See `ackLogWhenSettled`.
    var logAckRetryDelay: Duration = .seconds(1)

    init(connection: DeviceConnection, firmware: FirmwareBuild? = nil) {
        self.connection = connection
        self.liveManifestsAnswer500 = (firmware?.number ?? 0) < Self.liveManifestFixBuild
    }

    /// Builds before this answer `500 internal` for a live manifest.
    static let liveManifestFixBuild = 37

    // MARK: - Listing

    /// Every session on the card, newest first, each with its
    /// `offloadPath`. A finished session is `.ready`; one still recording is
    /// `.incomplete` with `isRecording` true and becomes `.ready` by itself
    /// once it stops. Every other incomplete session is waiting on the device
    /// (`retryable` true) or can only be discarded.
    ///
    /// A ready session lists the same in both layouts, so with
    /// `resolvingOffloadPath` true (the default) this asks the device for
    /// the manifest of every session whose path the listing does not give
    /// and that may still complete (`retryable` not false): `card_only`
    /// means `.card`, a manifest means `.phone`. Pass false for a single
    /// request; `offloadPath` is then nil on those sessions, and
    /// `offloadPath(for:)` resolves one later.
    ///
    /// On firmware before build 37 a finished live-layout session with
    /// segments lists as `.incomplete` ("recording ended without a stop;
    /// recovery pending", `retryable` true) rather than `.ready`; it is
    /// probed and resolves to `.card`.
    public func list(resolvingOffloadPath: Bool = true) async throws -> [RecordingSession] {
        let response: WireRecordingList = try await connection.get("/v1/recordings")
        var sessions = response.recordings.map {
            RecordingSession(
                id: $0.id,
                segmentCount: $0.segmentCount,
                totalBytes: $0.totalBytes,
                state: SessionState($0.state),
                reason: $0.reason,
                retryable: $0.retryable,
                utcFit: $0.utcFit
            )
        }
        guard resolvingOffloadPath else { return sessions }
        for (position, session) in sessions.enumerated()
        where session.offloadPath == nil && session.retryable != false {
            sessions[position] = session.with(offloadPath: try await probeOffloadPath(session.id))
        }
        return sessions
    }

    /// How one session leaves the device, asked of the device itself: a
    /// `card_only` refusal of its manifest means `.card`, a manifest means
    /// `.phone`. Throws `.device(.notFound)` for an unknown session (or a
    /// staged session with nothing sealed yet).
    ///
    /// On firmware before build 37 a `500 internal` on the manifest also
    /// reads as `.card`: that is how those builds answer for a live-layout
    /// session with sealed segments (a known defect; the intended answer is
    /// `409 card_only`). On later builds a 500 is a real device error and
    /// throws.
    public func offloadPath(for sessionID: String) async throws -> OffloadPath {
        do {
            _ = try await connection.data(manifestPath(sessionID))
            return .phone
        } catch let error as AbundanceError where error.isCardOnly {
            return .card
        } catch let error as AbundanceError where liveManifestsAnswer500 && error.deviceCode == .internalError {
            return .card
        }
    }

    /// `offloadPath(for:)` for the listing: a session that vanished between
    /// the listing and the probe (acked, discarded), or that the device
    /// refuses for another reason, reads as unknown instead of failing the
    /// whole listing. Transport failures still throw.
    private func probeOffloadPath(_ sessionID: String) async throws -> OffloadPath? {
        do {
            return try await offloadPath(for: sessionID)
        } catch AbundanceError.device {
            return nil
        } catch AbundanceError.unexpectedStatus {
            return nil
        }
    }

    /// The session's manifest (`OffloadPath.phone` sessions). Persist it
    /// before acking anything; it is your only copy of the timing guarantees
    /// once the device's copy is gone.
    ///
    /// Throws `.device(.cardOnly)` for a live-layout session. While a staged
    /// session is still recording this is its partial manifest (`isPartial`);
    /// `.device(.notFound)` while nothing is sealed yet.
    public func manifest(_ sessionID: String) async throws -> RecordingManifest {
        try await rawManifest(sessionID).manifest
    }

    /// Wire bytes + decoded manifest in one fetch, so the courier can persist
    /// the document verbatim.
    func rawManifest(_ sessionID: String) async throws -> (data: Data, manifest: RecordingManifest) {
        let (data, _) = try await connection.data(manifestPath(sessionID))
        do {
            return (data, try JSONDecoder.abundance.decode(RecordingManifest.self, from: data))
        } catch {
            throw AbundanceError.decoding(String(describing: error))
        }
    }

    // MARK: - Downloads (typed)

    /// One eye's H.265 MPEG-TS of a segment, verified against the manifest.
    /// The left eye carries the session's AAC audio.
    public func downloadVideo(_ sessionID: String, index: Int, eye: VideoEye, to destination: URL) async throws {
        let segment = try await segmentInfo(sessionID, index: index)
        try await download(sessionID, segment: segment, role: eye == .left ? .videoLeft : .videoRight, to: destination)
    }

    /// The segment's IMU CSV, verified. Absent on a partial manifest.
    public func downloadIMU(_ sessionID: String, index: Int, to destination: URL) async throws {
        let segment = try await segmentInfo(sessionID, index: index)
        try await download(sessionID, segment: segment, role: .imu, to: destination)
    }

    /// The segment's frame-timing CSV, verified. Absent on a partial
    /// manifest.
    public func downloadFrames(_ sessionID: String, index: Int, to destination: URL) async throws {
        let segment = try await segmentInfo(sessionID, index: index)
        try await download(sessionID, segment: segment, role: .frames, to: destination)
    }

    /// Every artifact of the segment into `directory` under the artifacts'
    /// wire names, each verified. Deliberately does NOT ack; ack only after
    /// your own bookkeeping records the files as safely stored. Throws
    /// `.decoding` for a segment whose `kind` is nil.
    public func fetchSegment(
        _ sessionID: String,
        segment: SegmentInfo,
        into directory: URL
    ) async throws -> SegmentFiles {
        guard segment.kind != nil else { throw unrecognized(sessionID, segment) }
        var files: [SegmentFile] = []
        for (role, artifact) in segment.artifacts {
            let url = directory.appending(path: artifact.name)
            try await connection.download(
                path(for: role, session: sessionID, index: segment.index),
                to: url,
                expectedSHA256: artifact.sha256
            )
            files.append(SegmentFile(role: role, artifact: artifact, url: url))
        }
        return SegmentFiles(index: segment.index, files: files)
    }

    // MARK: - Reclaim

    /// Acks a segment with the left, right, IMU, and frames hashes from its
    /// manifest entry. The ack IS the delete: the device re-checks every hash
    /// against its copies, then unlinks the group. Acks must go in index
    /// order (ahead-of-order returns `.device(.ackOutOfOrder)` from build 40,
    /// `.device(.segmentActive)` on 1.3.9 (39) and earlier). Throws
    /// `.decoding`, sending nothing, for a segment whose `kind` is nil.
    public func ack(_ sessionID: String, segment: SegmentInfo) async throws {
        guard segment.kind == .dual,
              let left = segment.videoLeft, let right = segment.videoRight,
              let imu = segment.imu, let frames = segment.frames else {
            throw unrecognized(sessionID, segment)
        }
        try await ack(
            sessionID, index: segment.index,
            left: left.sha256, right: right.sha256,
            imu: imu.sha256, frames: frames.sha256
        )
    }

    /// Segment ack with explicit hashes; all four are required.
    public func ack(
        _ sessionID: String,
        index: Int,
        left: String,
        right: String,
        imu: String,
        frames: String
    ) async throws {
        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "left_sha256", value: left),
            URLQueryItem(name: "right_sha256", value: right),
            URLQueryItem(name: "csv_sha256", value: imu),
            URLQueryItem(name: "frames_sha256", value: frames),
        ]
        let query = components.percentEncodedQuery ?? ""
        let _: WireAcked = try await connection.delete(
            "/v1/recordings/\(escaped(sessionID))/segments/\(index)?\(query)"
        )
    }

    /// Deletes a session outright: recordings and logs, with no hash proof
    /// and nothing transferred first. Works for both offload paths. The
    /// escape hatch for a session marked `.incomplete` that the device is no
    /// longer working on (`retryable` false), and how a card-path session's
    /// space is reclaimed once its card has been read; on any other ready
    /// session you are throwing away good data.
    ///
    /// Throws `.device(.recordingActive)` (409, retryable) for the session
    /// being recorded or stopping; retry once it is done. Firmware before
    /// build 38 deletes that session instead.
    public func discard(_ sessionID: String) async throws {
        let _: WireDiscarded = try await connection.delete("/v1/recordings/\(escaped(sessionID))")
    }

    // MARK: - Session logs

    /// Finalized logs for a session: `uvc.log`, `wifi.log`, `device.log`,
    /// `health.jsonl`, `capture-health.json`, `clock-model.json`, the phone
    /// time-anchor snapshots `start-time-anchors.json`,
    /// `live-time-anchors.json` and `end-time-anchors.json` (with
    /// `clock-model.json` they let a UTC fit be re-run off-device),
    /// `sd-writes.jsonl` (card write times per seal), and
    /// `user_metadata.json` when the app attached one. A log appears only after it has stopped
    /// growing (3 s without a write), so the same session can offer more on
    /// a later call.
    public func logs(_ sessionID: String) async throws -> [LogArtifact] {
        let response: WireLogList = try await connection.get(
            "/v1/recordings/\(escaped(sessionID))/logs"
        )
        return response.logs ?? []
    }

    /// One log, verified against its listed hash.
    public func downloadLog(_ sessionID: String, name: String, to destination: URL) async throws {
        let artifacts = try await logs(sessionID)
        guard let artifact = artifacts.first(where: { $0.name == name }) else {
            throw AbundanceError.device(DeviceError(
                status: 404,
                code: .notFound,
                message: "log \(name) is not listed for session \(sessionID)",
                retryable: false
            ))
        }
        try await connection.download(
            logPath(sessionID, name),
            to: destination,
            expectedSHA256: artifact.sha256
        )
    }

    /// Ack-and-delete one log. `sha256` is optional; when present the device
    /// verifies it first. A log that can still grow is refused and kept:
    /// `segment_active` while the file was written in the last 3 s, then
    /// `recording_active` while its session is being recorded or stopping.
    /// Both are retryable; `offload(_:to:)` retries them for you. Firmware
    /// before build 39 deletes the log instead.
    public func ackLog(_ sessionID: String, name: String, sha256: String? = nil) async throws {
        var path = "/v1/recordings/\(escaped(sessionID))/logs/\(escaped(name))"
        if let sha256 {
            var components = URLComponents()
            components.queryItems = [URLQueryItem(name: "sha256", value: sha256)]
            path += "?" + (components.percentEncodedQuery ?? "")
        }
        let _: WireAcked = try await connection.delete(path)
    }

    // MARK: - Paths

    func manifestPath(_ sessionID: String) -> String {
        "/v1/recordings/\(escaped(sessionID))/manifest"
    }

    func segmentPath(_ sessionID: String, _ index: Int) -> String {
        "/v1/recordings/\(escaped(sessionID))/segments/\(index)"
    }

    func logPath(_ sessionID: String, _ name: String) -> String {
        "/v1/recordings/\(escaped(sessionID))/logs/\(escaped(name))"
    }

    /// The wire route for one artifact role of a segment.
    func path(for role: ArtifactRole, session sessionID: String, index: Int) -> String {
        let base = segmentPath(sessionID, index)
        switch role {
        case .videoLeft: return base + "/video/left"
        case .videoRight: return base + "/video/right"
        case .imu: return base + "/imu"
        case .frames: return base + "/frames"
        }
    }

    // MARK: - Plumbing

    private func download(_ sessionID: String, segment: SegmentInfo, role: ArtifactRole, to destination: URL) async throws {
        guard let artifact = segment.artifacts.first(where: { $0.role == role })?.artifact else {
            throw AbundanceError.device(DeviceError(
                status: 404,
                code: .notFound,
                message: "segment \(segment.index) of \(sessionID) lists no \(role.rawValue) artifact",
                retryable: false
            ))
        }
        try await connection.download(
            path(for: role, session: sessionID, index: segment.index),
            to: destination,
            expectedSHA256: artifact.sha256
        )
    }

    private func segmentInfo(_ sessionID: String, index: Int) async throws -> SegmentInfo {
        let manifest = try await manifest(sessionID)
        guard let segment = manifest.segments.first(where: { $0.index == index }) else {
            throw AbundanceError.device(DeviceError(
                status: 404,
                code: .notFound,
                message: "segment \(index) is not in the manifest for \(sessionID)",
                retryable: false
            ))
        }
        return segment
    }

    func unrecognized(_ sessionID: String, _ segment: SegmentInfo) -> AbundanceError {
        .decoding(
            "segment \(segment.index) of \(sessionID) lists an artifact set this SDK does not offload; "
            + "read the card instead, or discard the session"
        )
    }

    private func escaped(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? component
    }
}
