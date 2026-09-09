import Foundation

/// Session offload: list, download with verification, ack, discard, logs,
/// plus the whole-session courier. Requires `offload`.
///
/// The contract: nothing is deleted until you ack, the ack carries the hashes
/// of what you downloaded, and acks go in segment order. A failed download
/// costs nothing.
///
/// Firmware 1.1.0+ records capture profile 2 (see `SegmentKind`): per-eye
/// video and CSVs per segment plus a session PCM sidecar. Firmware 1.2.0+
/// also offers a session's sealed video pairs while it is still recording
/// (`liveManifest`, `liveOffload`); after stop those segments carry
/// `delivered` video entries and ack with their CSV hashes only. Cards
/// written by 1.1.x may still list an MCAP beside the sources or alone
/// (retired). The typed downloads below throw `.device(.notFound)` for an
/// artifact the segment does not list; `fetchSegment` and the courier read
/// `SegmentInfo.kind` and take whatever is there.
public struct SessionOffload: Sendable {
    let connection: DeviceConnection

    init(connection: DeviceConnection) {
        self.connection = connection
    }

    // MARK: - Listing

    /// Every session on the card, newest first. The authoritative backlog:
    /// drain it on every connect and reconnect. A published session is
    /// `.ready` whatever its `utcFit`; one still recording is `.incomplete`
    /// with `isRecording` true (its sealed video pairs are offerable now, see
    /// `liveOffload`) and becomes `.ready` by itself once it stops and
    /// publishes; a stopped session still publishing is absent until then.
    /// Every other incomplete session is waiting on the device (`retryable`
    /// true) or can only be discarded.
    public func list() async throws -> [RecordingSession] {
        struct Response: Decodable { let recordings: [Wire] }
        struct Wire: Decodable {
            let id: String
            let segmentCount: Int
            let totalBytes: Int64
            let state: String
            let reason: String?
            let retryable: Bool?
            let utcFit: UTCFit?
        }
        let response: Response = try await connection.get("/v1/recordings")
        return response.recordings.map {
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
    }

    /// The session's manifest. Persist it before acking anything; it is your
    /// only copy of the timing guarantees once the device's copy is gone.
    ///
    /// While the session is still recording (firmware 1.2.0+) this is the
    /// partial manifest (`isLive`): only sealed video pairs, no CSVs, audio,
    /// or `utcFit`. `.device(.notFound)` while nothing is sealed yet.
    public func manifest(_ sessionID: String) async throws -> RecordingManifest {
        try await rawManifest(sessionID).manifest
    }

    /// The partial manifest of a session still recording (firmware 1.2.0+):
    /// the sealed video pairs offerable right now, each a `SegmentKind.live`
    /// segment. Nil when there is nothing to drain live — no pair sealed yet
    /// (the device answers 404), or the session has already published (its
    /// manifest is a full one; offload it with `offload` instead). Older
    /// firmware answers 404 for an unpublished session, which reads as nil.
    public func liveManifest(_ sessionID: String) async throws -> RecordingManifest? {
        do {
            let manifest = try await manifest(sessionID)
            return manifest.isLive ? manifest : nil
        } catch AbundanceError.device(let error) where error.code == .notFound {
            return nil
        }
    }

    /// Wire bytes + decoded manifest in one fetch, so the courier can persist
    /// the document verbatim.
    func rawManifest(_ sessionID: String) async throws -> (data: Data, manifest: RecordingManifest) {
        let (data, _) = try await connection.data("/v1/recordings/\(escaped(sessionID))/manifest")
        do {
            return (data, try JSONDecoder.abundance.decode(RecordingManifest.self, from: data))
        } catch {
            throw AbundanceError.decoding(String(describing: error))
        }
    }

    // MARK: - Downloads (typed)

    /// Version-1 segment video (one panoramic MPEG-TS, ~120 s), streamed to
    /// `destination` with resume and verified against the manifest. A
    /// capture-profile-2 segment has no such file: the device answers
    /// `409 dual_stream`; use `downloadVideo(_:index:eye:to:)` or
    /// `downloadMCAP`.
    public func downloadSegment(_ sessionID: String, index: Int, to destination: URL) async throws {
        let segment = try await segmentInfo(sessionID, index: index)
        try await download(sessionID, segment: segment, role: .video, to: destination)
    }

    /// One eye's H.265 MPEG-TS of a capture-profile-2 segment, verified.
    /// Absent after a 1.1.x retirement (the video lives on inside the MCAP)
    /// and once the pair was delivered mid-session (`SegmentInfo.isDelivered`;
    /// the bytes are already yours). Works on a live segment too.
    public func downloadVideo(_ sessionID: String, index: Int, eye: VideoEye, to destination: URL) async throws {
        let segment = try await segmentInfo(sessionID, index: index)
        try await download(sessionID, segment: segment, role: eye == .left ? .videoLeft : .videoRight, to: destination)
    }

    /// The segment's MCAP dataset, verified. Per-eye video, IMU, frame timing,
    /// audio, and the session manifest and user metadata as metadata records,
    /// in one self-describing file. Cards written by firmware 1.1.x only;
    /// 1.2.0+ builds none.
    public func downloadMCAP(_ sessionID: String, index: Int, to destination: URL) async throws {
        let segment = try await segmentInfo(sessionID, index: index)
        try await download(sessionID, segment: segment, role: .mcap, to: destination)
    }

    /// The segment's IMU CSV, verified. Absent after retirement and before
    /// the session stops.
    public func downloadIMU(_ sessionID: String, index: Int, to destination: URL) async throws {
        let segment = try await segmentInfo(sessionID, index: index)
        try await download(sessionID, segment: segment, role: .imu, to: destination)
    }

    /// The segment's frame-timing CSV, verified. Absent after retirement and
    /// before the session stops.
    public func downloadFrames(_ sessionID: String, index: Int, to destination: URL) async throws {
        let segment = try await segmentInfo(sessionID, index: index)
        try await download(sessionID, segment: segment, role: .frames, to: destination)
    }

    /// The session-level PCM sidecar (S16LE, 48 kHz, stereo) of a non-retired
    /// capture-profile-2 session, verified. It has no ack of its own; the
    /// last segment ack reclaims it with the session.
    public func downloadAudio(_ sessionID: String, to destination: URL) async throws {
        let manifest = try await manifest(sessionID)
        guard let audio = manifest.audio else {
            throw AbundanceError.device(DeviceError(
                code: .notFound,
                message: "session \(sessionID) lists no audio sidecar",
                retryable: false
            ))
        }
        try await connection.download(audioPath(sessionID), to: destination, expectedSHA256: audio.sha256)
    }

    /// Every artifact the segment still holds (`SegmentInfo.artifacts`, so a
    /// delivered video pair is not re-fetched) into `directory` under the
    /// artifacts' wire names, each verified. Deliberately does NOT ack; ack
    /// only after your own bookkeeping records the files as safely stored.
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

    /// Acks a segment with the proof its kind requires, taken from the
    /// manifest entry: video/IMU/frames hashes for a version-1 segment;
    /// left/right/IMU/frames (plus the MCAP hash when a 1.1.x card lists one)
    /// for a dual segment, or IMU/frames alone once its video pair was
    /// delivered mid-session; left/right for a live segment; the MCAP hash
    /// alone for a retired one. The ack IS the delete: the device re-checks
    /// every hash against its copies, then unlinks the group. After stop,
    /// acks must go in index order (ahead-of-order returns
    /// `.device(.segmentActive)`); mid-session acks may go in any order, and
    /// one whose frame-time cache the device lost returns
    /// `.device(.ptsCacheMissing)` — offload that segment after stop.
    public func ack(_ sessionID: String, segment: SegmentInfo) async throws {
        // Each kind implies which entries are present (`SegmentInfo.kind`);
        // the guards keep that implication from ever becoming a crash if the
        // two drift apart.
        switch segment.kind {
        case .legacy?:
            guard let video = segment.video, let imu = segment.imu, let frames = segment.frames else {
                throw unrecognized(sessionID, segment)
            }
            try await ack(
                sessionID, index: segment.index,
                video: video.sha256, imu: imu.sha256, frames: frames.sha256
            )
        case .dual? where segment.isDelivered:
            guard let imu = segment.imu, let frames = segment.frames else {
                throw unrecognized(sessionID, segment)
            }
            try await ack(sessionID, index: segment.index, imu: imu.sha256, frames: frames.sha256)
        case .dual?:
            guard let left = segment.videoLeft, let right = segment.videoRight,
                  let imu = segment.imu, let frames = segment.frames else {
                throw unrecognized(sessionID, segment)
            }
            if let mcap = segment.mcap {
                try await ack(
                    sessionID, index: segment.index,
                    left: left.sha256, right: right.sha256,
                    mcap: mcap.sha256, imu: imu.sha256, frames: frames.sha256
                )
            } else {
                try await ack(
                    sessionID, index: segment.index,
                    left: left.sha256, right: right.sha256,
                    imu: imu.sha256, frames: frames.sha256
                )
            }
        case .live?:
            guard let left = segment.videoLeft, let right = segment.videoRight else {
                throw unrecognized(sessionID, segment)
            }
            try await ack(sessionID, index: segment.index, left: left.sha256, right: right.sha256)
        case .retired?:
            guard let mcap = segment.mcap else { throw unrecognized(sessionID, segment) }
            try await ack(sessionID, index: segment.index, mcap: mcap.sha256)
        case nil:
            throw unrecognized(sessionID, segment)
        }
    }

    /// Version-1 ack: all three hashes are required (fail-closed).
    public func ack(
        _ sessionID: String,
        index: Int,
        video: String,
        imu: String,
        frames: String
    ) async throws {
        try await ack(sessionID, index: index, proof: [
            ("sha256", video), ("csv_sha256", imu), ("frames_sha256", frames),
        ])
    }

    /// Dual (capture-profile-2, firmware 1.2.0+ or a 1.1.x card without an
    /// MCAP) ack: all four hashes are required.
    public func ack(
        _ sessionID: String,
        index: Int,
        left: String,
        right: String,
        imu: String,
        frames: String
    ) async throws {
        try await ack(sessionID, index: index, proof: [
            ("left_sha256", left), ("right_sha256", right),
            ("csv_sha256", imu), ("frames_sha256", frames),
        ])
    }

    /// Dual ack on a 1.1.x card that lists an MCAP beside the sources: all
    /// five hashes are required.
    public func ack(
        _ sessionID: String,
        index: Int,
        left: String,
        right: String,
        mcap: String,
        imu: String,
        frames: String
    ) async throws {
        try await ack(sessionID, index: index, proof: [
            ("left_sha256", left), ("right_sha256", right), ("mcap_sha256", mcap),
            ("csv_sha256", imu), ("frames_sha256", frames),
        ])
    }

    /// Live (still recording, firmware 1.2.0+) ack: both video hashes. The
    /// device deletes the pair and remembers the ack; after stop the segment
    /// lists as delivered and acks with the CSV hashes.
    public func ack(_ sessionID: String, index: Int, left: String, right: String) async throws {
        try await ack(sessionID, index: index, proof: [
            ("left_sha256", left), ("right_sha256", right),
        ])
    }

    /// Delivered-segment ack (video acked mid-session, firmware 1.2.0+): the
    /// two CSV hashes are the whole remaining proof.
    public func ack(_ sessionID: String, index: Int, imu: String, frames: String) async throws {
        try await ack(sessionID, index: index, proof: [
            ("csv_sha256", imu), ("frames_sha256", frames),
        ])
    }

    /// Retired-segment ack (1.1.x card): the MCAP hash is the whole proof.
    public func ack(_ sessionID: String, index: Int, mcap: String) async throws {
        try await ack(sessionID, index: index, proof: [("mcap_sha256", mcap)])
    }

    private func ack(_ sessionID: String, index: Int, proof: [(String, String)]) async throws {
        struct Response: Decodable { let acked: Bool }
        var components = URLComponents()
        components.queryItems = proof.map { URLQueryItem(name: $0.0, value: $0.1) }
        let query = components.percentEncodedQuery ?? ""
        let _: Response = try await connection.delete(
            "/v1/recordings/\(escaped(sessionID))/segments/\(index)?\(query)"
        )
    }

    /// Deletes a session outright: recordings and logs, with no hash proof
    /// and nothing transferred first. The escape hatch for a session marked
    /// `.incomplete` that the device is no longer working on (`retryable`
    /// false); on a ready one you are throwing away good data.
    public func discard(_ sessionID: String) async throws {
        struct Response: Decodable { let discarded: Bool }
        let _: Response = try await connection.delete("/v1/recordings/\(escaped(sessionID))")
    }

    // MARK: - Session logs

    /// Finalized logs for a session: `uvc.log`, `wifi.log`, `device.log`,
    /// `capture-health.json`, `clock-model.json`, the phone time-anchor
    /// snapshots `start-time-anchors.json`, `live-time-anchors.json`, and
    /// `end-time-anchors.json` (firmware 1.2.0+; with `clock-model.json`
    /// they let a UTC fit be re-run off-device), and `user_metadata.json`
    /// when the app attached one. A log appears only after it has stopped
    /// growing (3 s without a write), so the same session can offer more on
    /// a later call.
    public func logs(_ sessionID: String) async throws -> [LogArtifact] {
        struct Response: Decodable {
            let id: String
            // Serialized as JSON null when the session has no finalized log.
            let logs: [LogArtifact]?
        }
        let response: Response = try await connection.get(
            "/v1/recordings/\(escaped(sessionID))/logs"
        )
        return response.logs ?? []
    }

    /// One log, verified against its listed hash.
    public func downloadLog(_ sessionID: String, name: String, to destination: URL) async throws {
        let artifacts = try await logs(sessionID)
        guard let artifact = artifacts.first(where: { $0.name == name }) else {
            throw AbundanceError.device(DeviceError(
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
    /// verifies it first.
    public func ackLog(_ sessionID: String, name: String, sha256: String? = nil) async throws {
        struct Response: Decodable { let acked: Bool }
        var path = "/v1/recordings/\(escaped(sessionID))/logs/\(escaped(name))"
        if let sha256 {
            var components = URLComponents()
            components.queryItems = [URLQueryItem(name: "sha256", value: sha256)]
            path += "?" + (components.percentEncodedQuery ?? "")
        }
        let _: Response = try await connection.delete(path)
    }

    // MARK: - Paths

    func segmentPath(_ sessionID: String, _ index: Int) -> String {
        "/v1/recordings/\(escaped(sessionID))/segments/\(index)"
    }

    func audioPath(_ sessionID: String) -> String {
        "/v1/recordings/\(escaped(sessionID))/audio"
    }

    func logPath(_ sessionID: String, _ name: String) -> String {
        "/v1/recordings/\(escaped(sessionID))/logs/\(escaped(name))"
    }

    /// The wire route for one artifact role of a segment.
    func path(for role: ArtifactRole, session sessionID: String, index: Int) -> String {
        let base = segmentPath(sessionID, index)
        switch role {
        case .video: return base
        case .videoLeft: return base + "/video/left"
        case .videoRight: return base + "/video/right"
        case .mcap: return base + "/mcap"
        case .imu: return base + "/imu"
        case .frames: return base + "/frames"
        case .audio: return audioPath(sessionID)
        }
    }

    // MARK: - Plumbing

    private func download(_ sessionID: String, segment: SegmentInfo, role: ArtifactRole, to destination: URL) async throws {
        guard let artifact = segment.artifacts.first(where: { $0.role == role })?.artifact else {
            throw AbundanceError.device(DeviceError(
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
                code: .notFound,
                message: "segment \(index) is not in the manifest for \(sessionID)",
                retryable: false
            ))
        }
        return segment
    }

    func unrecognized(_ sessionID: String, _ segment: SegmentInfo) -> AbundanceError {
        .decoding(
            "segment \(segment.index) of \(sessionID) lists an artifact set this SDK does not recognize; "
            + "update the SDK before acking it"
        )
    }

    private func escaped(_ component: String) -> String {
        component.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? component
    }
}
