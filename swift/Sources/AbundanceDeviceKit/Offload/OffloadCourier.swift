import Foundation

public extension SessionOffload {
    /// The whole courier in one call, for a session the device serves to
    /// phones (`OffloadPath.phone`, staged layout): persists the manifest,
    /// walks segments oldest-first (download every artifact, verify, ack
    /// with the four hashes), then collects and acks the session logs.
    /// Consume the returned stream for progress; it finishes when the
    /// session is fully offloaded.
    ///
    /// Refusals, all before anything is written or acked:
    /// - a live-layout session (`OffloadPath.card`) throws
    ///   `.device(.cardOnly)` — read its SD card instead;
    /// - a session still recording throws `.sessionStillRecording` — run
    ///   this once it is ready;
    /// - a manifest with `unsupportedArtifactNames` (a PCM sidecar, MCAPs,
    ///   or older-firmware video) throws `.decoding`, because acking its
    ///   segments would delete files this SDK did not fetch.
    ///
    /// A segment whose `kind` is nil is reported as `.skipped` and left on
    /// the device, and the walk stops there (the device refuses later acks
    /// out of order); `.done` then carries `acked: false`.
    ///
    /// Right after a stop the device can refuse a log ack for a few seconds
    /// (`recording_active` while the recorder finishes stopping,
    /// `segment_active` for a file just written). The courier retries for
    /// about 10 s, then leaves that log on the device, reports it as
    /// `.log(name)` with `acked: false`, and carries on.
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
}

private extension SessionOffload {
    func runOffload(
        _ sessionID: String,
        into root: URL,
        includeLogs: Bool,
        emit: @escaping @Sendable (OffloadProgress) -> Void
    ) async throws {
        // A live-layout session fails here with the device's own
        // `card_only` refusal, before any directory is created.
        let (manifestData, manifest) = try await rawManifest(sessionID)
        if manifest.isPartial {
            // A partial manifest carries no CSVs or fit; persisting it as the
            // session's record, or acking its logs mid-session, would be
            // wrong. This is the SDK's own refusal, not a device envelope.
            throw AbundanceError.sessionStillRecording(sessionID: sessionID)
        }
        guard manifest.unsupportedArtifactNames.isEmpty else {
            throw AbundanceError.decoding(
                "session \(sessionID) lists files this SDK does not offload ("
                + manifest.unsupportedArtifactNames.joined(separator: ", ")
                + "); acking its segments would delete them, so nothing was acked. "
                + "Read the card instead, or discard the session"
            )
        }

        let directory = root.appending(path: sessionID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // The manifest is persisted verbatim FIRST: once every segment is
        // acked the device forgets the session, and this file is the only
        // remaining record of its hashes and timing guarantees.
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

        var skipped = false
        for segment in manifest.segments.sorted(by: { $0.index < $1.index }) {
            // An unrecognized segment cannot be acked, so nothing about it is
            // started — and since acks go in index order, nothing after it
            // can be acked either in this run.
            guard segment.kind != nil else {
                skipped = true
                emit(skippedProgress(sessionID, segment: segment))
                break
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
                let acked = try await ackLogWhenSettled(sessionID, log)
                emit(OffloadProgress(
                    sessionID: sessionID,
                    phase: .log(log.name),
                    artifactName: nil,
                    bytesReceived: log.sizeBytes,
                    totalBytes: log.sizeBytes,
                    acked: acked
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

    /// Acks a downloaded log, retrying while the device says it can still
    /// grow. False when it is still refused after the last attempt: the log
    /// stays on the device. By then every segment is acked and the session's
    /// manifest is gone, so failing here would make the offload impossible
    /// to finish.
    func ackLogWhenSettled(_ sessionID: String, _ log: LogArtifact) async throws -> Bool {
        let attempts = 10
        for attempt in 1...attempts {
            do {
                try await ackLog(sessionID, name: log.name, sha256: log.sha256)
                return true
            } catch let error as AbundanceError
                where error.deviceCode == .recordingActive || error.deviceCode == .segmentActive {
                if attempt == attempts { return false }
                try await Task.sleep(for: logAckRetryDelay)
            }
        }
        return false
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
