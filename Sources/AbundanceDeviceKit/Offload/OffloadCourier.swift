import Foundation

public extension SessionOffload {
    /// The whole courier in one call: persists the manifest, pulls the audio
    /// sidecar when the session has one, walks segments oldest-first
    /// (download every artifact the segment still holds, verify, ack with
    /// the proof the segment's kind requires), then collects and acks the
    /// session logs. Consume the returned stream for progress; it finishes
    /// when the session is fully offloaded.
    ///
    /// Works for every published manifest shape: version-1 triples, dual
    /// capture-profile-2 segments (with or without a 1.1.x MCAP, and with a
    /// video pair already delivered by `liveOffload`), and retired MCAP-only
    /// 1.1.x sessions. A session still recording is refused client-side with
    /// `.sessionStillRecording`: drain it with `liveOffload` and run this
    /// once it has published.
    ///
    /// A segment whose artifact set this SDK does not recognize is reported
    /// as `.skipped` and left on the device, and the walk stops there (the
    /// device refuses later acks out of order); `.done` then carries
    /// `acked: false`.
    ///
    /// Resumable at any point: partial downloads continue from their byte
    /// count, finished files re-verify instead of re-downloading, and already
    /// acked segments are simply gone from the manifest on the next run.
    func offload(
        _ sessionID: String,
        to directory: URL,
        includeLogs: Bool = true
    ) -> AsyncThrowingStream<OffloadProgress, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            let task = Task {
                do {
                    try await runOffload(sessionID, into: directory, includeLogs: includeLogs) {
                        continuation.yield($0)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Firmware 1.2.0+ live drain, the mid-session half of the courier:
    /// reads the partial manifest, downloads each sealed segment's two
    /// videos (verified like every other artifact), and acks each pair with
    /// its two hashes, oldest-first. The device deletes the pair and lists
    /// the segment as delivered after stop, when `offload` fetches only its
    /// CSVs. No manifest is persisted here: the published manifest carries
    /// the delivered pairs' hashes. Finishes immediately (`.done`) when there
    /// is nothing to drain — nothing sealed yet, or the session has already
    /// published. Call it repeatedly while recording; it is idempotent.
    ///
    /// A pair the device cannot release yet (its ack answers
    /// `.device(.ptsCacheMissing)`) is reported as `.skipped` and the walk
    /// continues with the next pair — mid-session acks need no order. Its
    /// downloaded videos stay on disk (the post-stop run re-verifies them
    /// instead of re-downloading) and the segment acks after stop like any
    /// other; `.done` then carries `acked: false`.
    func liveOffload(
        _ sessionID: String,
        to directory: URL
    ) -> AsyncThrowingStream<OffloadProgress, Error> {
        AsyncThrowingStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            let task = Task {
                do {
                    try await runLiveOffload(sessionID, into: directory) {
                        continuation.yield($0)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

private extension SessionOffload {
    func runOffload(
        _ sessionID: String,
        into root: URL,
        includeLogs: Bool,
        emit: @escaping @Sendable (OffloadProgress) -> Void
    ) async throws {
        let directory = root.appending(path: sessionID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // The manifest is persisted verbatim FIRST: once every segment is
        // acked the device forgets the session, and this file is the only
        // remaining record of its hashes and timing guarantees.
        let (manifestData, manifest) = try await rawManifest(sessionID)
        if manifest.isLive {
            // A partial manifest carries no CSVs, audio, or fit; persisting
            // it as the session's record, or acking its logs mid-session,
            // would be wrong. The live half is `liveOffload`. This is the
            // SDK's own refusal, not a device envelope, so it gets its own
            // case rather than a synthesized `.device(.recordingActive)`.
            throw AbundanceError.sessionStillRecording(sessionID: sessionID)
        }
        try manifestData.write(
            to: directory.appending(path: "session-manifest.json"),
            options: .atomic
        )
        emit(OffloadProgress(
            sessionID: sessionID,
            phase: .manifest,
            artifactName: "session-manifest.json",
            bytesReceived: Int64(manifestData.count),
            totalBytes: Int64(manifestData.count),
            acked: false
        ))

        // The session-level PCM sidecar has no ack of its own; it goes with
        // the final segment's cleanup, so it must be safe on disk before any
        // segment is acked.
        if let audio = manifest.audio {
            try await connection.download(
                audioPath(sessionID),
                to: directory.appending(path: audio.name),
                expectedSHA256: audio.sha256
            ) { received in
                emit(OffloadProgress(
                    sessionID: sessionID,
                    phase: .audio,
                    artifactName: audio.name,
                    bytesReceived: received,
                    totalBytes: audio.sizeBytes,
                    acked: false
                ))
            }
        }

        var skipped = false
        for segment in manifest.segments.sorted(by: { $0.index < $1.index }) {
            // An unrecognized segment cannot be acked, so nothing about it is
            // started — and since post-stop acks go in index order, nothing
            // after it can be acked either in this run.
            guard segment.kind != nil else {
                skipped = true
                emit(skippedProgress(sessionID, segment: segment))
                break
            }
            // `artifacts` omits a delivered video pair: its bytes left the
            // device with the mid-session ack, and its routes answer 404.
            for (role, artifact) in segment.artifacts {
                try await connection.download(
                    path(for: role, session: sessionID, index: segment.index),
                    to: directory.appending(path: artifact.name),
                    expectedSHA256: artifact.sha256
                ) { received in
                    emit(OffloadProgress(
                        sessionID: sessionID,
                        phase: .segment(segment.index),
                        artifactName: artifact.name,
                        bytesReceived: received,
                        totalBytes: artifact.sizeBytes,
                        acked: false
                    ))
                }
            }
            try await ack(sessionID, segment: segment)
            let groupBytes = segment.totalBytes
            emit(OffloadProgress(
                sessionID: sessionID,
                phase: .segment(segment.index),
                artifactName: nil,
                bytesReceived: groupBytes,
                totalBytes: groupBytes,
                acked: true
            ))
        }

        if includeLogs {
            // Session logs live in a parallel directory and survive the
            // segment acks above; they ack independently. A log written in
            // the last 3 s is withheld from the listing, so a stop-time
            // user_metadata.json is usually offered only on this pass.
            let logsDirectory = directory.appending(path: "logs")
            for log in try await logs(sessionID) {
                try await connection.download(
                    logPath(sessionID, log.name),
                    to: logsDirectory.appending(path: log.name),
                    expectedSHA256: log.sha256
                ) { received in
                    emit(OffloadProgress(
                        sessionID: sessionID,
                        phase: .log(log.name),
                        artifactName: log.name,
                        bytesReceived: received,
                        totalBytes: log.sizeBytes,
                        acked: false
                    ))
                }
                try await ackLog(sessionID, name: log.name, sha256: log.sha256)
                emit(OffloadProgress(
                    sessionID: sessionID,
                    phase: .log(log.name),
                    artifactName: nil,
                    bytesReceived: log.sizeBytes,
                    totalBytes: log.sizeBytes,
                    acked: true
                ))
            }
        }

        emit(OffloadProgress(
            sessionID: sessionID,
            phase: .done,
            artifactName: nil,
            bytesReceived: 0,
            totalBytes: 0,
            acked: !skipped
        ))
    }

    /// The 1.2 live-drain entry point (docs/per-segment-release.md §2 on the
    /// firmware side): partial manifest → each sealed pair's two videos →
    /// two-hash ack. Mid-session acks need no order (§2.3), so a pair that
    /// cannot be acked now — an artifact set this SDK does not recognize, or
    /// one the device refuses with `pts_cache_missing` — is reported as
    /// `.skipped` and the walk continues with the next one.
    func runLiveOffload(
        _ sessionID: String,
        into root: URL,
        emit: @escaping @Sendable (OffloadProgress) -> Void
    ) async throws {
        var skipped = false
        if let manifest = try await liveManifest(sessionID) {
            let directory = root.appending(path: sessionID)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

            for segment in manifest.segments.sorted(by: { $0.index < $1.index }) {
                // A 1.2 partial manifest lists only video pairs; anything
                // else is a shape this SDK cannot build an ack proof for.
                guard segment.kind == .live else {
                    skipped = true
                    emit(skippedProgress(sessionID, segment: segment))
                    continue
                }
                for (role, artifact) in segment.artifacts {
                    try await connection.download(
                        path(for: role, session: sessionID, index: segment.index),
                        to: directory.appending(path: artifact.name),
                        expectedSHA256: artifact.sha256
                    ) { received in
                        emit(OffloadProgress(
                            sessionID: sessionID,
                            phase: .segment(segment.index),
                            artifactName: artifact.name,
                            bytesReceived: received,
                            totalBytes: artifact.sizeBytes,
                            acked: false
                        ))
                    }
                }
                do {
                    try await ack(sessionID, segment: segment)
                } catch AbundanceError.device(let error) where error.code == .ptsCacheMissing {
                    // The device lost this pair's frame-time cache and will
                    // not release it mid-session; the video stays on the
                    // card and acks after stop with its CSVs. The files just
                    // downloaded stay on disk for that run to re-verify.
                    skipped = true
                    emit(skippedProgress(sessionID, segment: segment))
                    continue
                }
                let groupBytes = segment.totalBytes
                emit(OffloadProgress(
                    sessionID: sessionID,
                    phase: .segment(segment.index),
                    artifactName: nil,
                    bytesReceived: groupBytes,
                    totalBytes: groupBytes,
                    acked: true
                ))
            }
        }

        emit(OffloadProgress(
            sessionID: sessionID,
            phase: .done,
            artifactName: nil,
            bytesReceived: 0,
            totalBytes: 0,
            acked: !skipped
        ))
    }

    /// The `.skipped` event for a segment left on the device untouched.
    func skippedProgress(_ sessionID: String, segment: SegmentInfo) -> OffloadProgress {
        OffloadProgress(
            sessionID: sessionID,
            phase: .skipped(segment.index),
            artifactName: nil,
            bytesReceived: 0,
            totalBytes: segment.totalBytes,
            acked: false
        )
    }
}
