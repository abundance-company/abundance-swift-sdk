import Foundation

public extension SessionOffload {
    /// The whole courier in one call: persists the manifest, pulls the audio
    /// sidecar when the session has one, walks segments oldest-first
    /// (download every listed artifact, verify, ack with the proof the
    /// segment's kind requires), then collects and acks the session logs.
    /// Consume the returned stream for progress; it finishes when the session
    /// is fully offloaded.
    ///
    /// Works for every manifest shape: version-1 triples, dual
    /// capture-profile-2 segments, and retired MCAP-only sessions, which is
    /// what a fielded 1.1.x device serves in steady state.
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
        let directory = root.appending(path: sessionID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // The manifest is persisted verbatim FIRST: once every segment is
        // acked the device forgets the session, and this file is the only
        // remaining record of its hashes and timing guarantees.
        let (manifestData, manifest) = try await rawManifest(sessionID)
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

        // Refuse up front rather than after gigabytes: an unrecognized
        // segment cannot be acked, so nothing about it should be started.
        if let odd = manifest.segments.first(where: { $0.kind == nil }) {
            throw AbundanceError.decoding(
                "segment \(odd.index) of \(sessionID) lists an artifact set this SDK does not recognize; "
                + "update the SDK before offloading it"
            )
        }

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

        for segment in manifest.segments.sorted(by: { $0.index < $1.index }) {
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
            acked: true
        ))
    }
}
