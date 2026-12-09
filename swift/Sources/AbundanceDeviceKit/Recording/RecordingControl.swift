import Foundation

/// Start and stop capture. Recording runs on the device — the app can
/// disconnect mid-session and the capture continues. Requires `control`.
///
/// The clock is handled for you: `start()` sends fresh UTC anchors before
/// starting and keeps them topped up in the background while recording;
/// `stop()` sends the closing anchors that date the session's tail.
///
/// The device requires an anchor within the 30 s before `start()` (else
/// `412 time_not_synced`) and keeps every anchor of the session with it for
/// the UTC fit — so the app should stay connected and anchoring (every 15 s,
/// which `start()` arranges) for the whole recording. A session recorded
/// without usable anchors is still kept, with device-clock timestamps and
/// `utc_fit` reporting why (`UTCFitReason`).
public struct RecordingControl: Sendable {
    private let connection: DeviceConnection
    private let clock: RecordingClock

    init(connection: DeviceConnection, time: TimeSync) {
        self.connection = connection
        self.clock = RecordingClock(time: time)
    }

    /// The full prescribed flow in one call: a burst of three fresh time
    /// anchors, then `POST /v1/recording/start` (the gate requires an anchor
    /// ≤ 30 s old on the current boot). While recording, one anchor every
    /// 15 s keeps flowing so long sessions still get a tight clock fit.
    ///
    /// Idempotent: `changed: false` means the device was already recording —
    /// a result, not an error. The device checks its pre-gates in this
    /// order:
    ///
    /// - `.device(.rebootRequired)`: the boot applied a firmware update.
    ///   Not retryable; reboot first.
    /// - `.device(.updateCardInserted)`: an update card is in the slot. Not
    ///   retryable; insert a recording card.
    /// - `.device(.timeNotSynced)`: no fresh anchor. Retryable.
    /// - `.device(.cameraAbsent)` / `.device(.sdAbsent)`. Retryable.
    /// - `.device(.sdUnsupportedFilesystem)`: the card is FAT32. Not
    ///   retryable; reformat it as exFAT.
    /// - `.device(.recorderStopping)`: a previous stop is still tearing the
    ///   recorder down. Retry once `recording.state` is idle.
    ///
    /// `start()` does not check free space. On a card with under 4 GiB free
    /// it still returns `changed: true` and `.starting` (202). The recorder
    /// then opens no session and parks, which means it stays stopped until
    /// the card has space. `recording.state` reads `.idle`, `errorCode` is
    /// `storage_parked`, `haltReason` is `sd_budget`, and there is no
    /// session id. Free up space on the card, then start again.
    ///
    /// A client-side clock exchange failure throws `.clockSync`.
    @discardableResult
    public func start() async throws -> RecordingChange {
        try await clock.syncForStart()
        let wire: WireRecordingChange = try await connection.post("/v1/recording/start")
        await clock.beginMaintenance()
        return RecordingChange(changed: wire.changed, state: RecordingState(wire.state))
    }

    /// Closing anchors first (they close the clock fit that dates every
    /// timestamp in the session), then `POST /v1/recording/stop`. Returns
    /// with state `.stopping`: the recorder tears down in the background.
    /// A second stop sent during that teardown returns the same thing:
    /// `changed: true` and `.stopping` (202). It does not return
    /// `changed: false`.
    /// Watch for `recording.state` `.idle` (a `stateChanged` event); the
    /// session is then complete on the card and listed by
    /// `recordings.list()`. Only a staged-layout session is published on
    /// the device afterwards (`telemetry`, then `sessionPublished`).
    @discardableResult
    public func stop() async throws -> RecordingChange {
        await clock.endMaintenance()
        await clock.syncBestEffort()
        let wire: WireRecordingChange = try await connection.post("/v1/recording/stop")
        return RecordingChange(changed: wire.changed, state: RecordingState(wire.state))
    }

    /// Attaches your own annotation document to a session
    /// (`PUT /v1/recordings/{id}/logs/user_metadata.json`).
    ///
    /// `json` must be one JSON object, at most 1 MiB; its schema is between
    /// your app and your backend, the device stores it opaquely. Send it as
    /// often as you like while the session records or after it stops, the
    /// last write wins. The device keeps it with the session on the card
    /// beside `session-manifest.json`, so it travels with the session
    /// however the session is offloaded.
    ///
    /// The session id comes from `DeviceSnapshot.recording.sessionId` once
    /// the device reports it; before that the call is `.device(.notFound)`.
    /// A non-object body is `.device(.validation)`; over 1 MiB is
    /// `.device(.tooLarge)`.
    @discardableResult
    public func attachUserMetadata(to sessionID: String, json: Data) async throws -> LogArtifact {
        let escaped = sessionID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? sessionID
        return try await connection.upload(
            "/v1/recordings/\(escaped)/logs/user_metadata.json",
            payload: json,
            headers: ["Content-Type": "application/json"]
        )
    }
}

/// Both recording calls' result: `changed: true` means a transition began
/// (202), `false` means the device was already in that state (200).
public struct RecordingChange: Sendable, Equatable {
    public let changed: Bool
    public let state: RecordingState
}

struct WireRecordingChange: Decodable, Sendable {
    let changed: Bool
    let state: String
}

/// Owns the recording's clock plumbing: pre-start sync, the background
/// anchor cadence while recording, and the best-effort closing sync.
actor RecordingClock {
    private let time: TimeSync
    private var maintenance: Task<Void, Never>?

    init(time: TimeSync) {
        self.time = time
    }

    func syncForStart() async throws {
        do {
            try await time.sync()
        } catch let failure as TimeSynchronizationError {
            throw AbundanceError.clockSync(String(describing: failure))
        }
    }

    func syncBestEffort() async {
        // A failed closing anchor degrades the fit's tail; a blocked stop
        // loses the operator's control of the device. Stop always wins.
        _ = try? await time.sync()
    }

    func beginMaintenance() {
        guard maintenance == nil else { return }
        let time = time
        // Deliberately not tied to observed device state: extra anchors after
        // an external stop are harmless (per-boot, capped device-side), while
        // watching for one would couple recording control to the event stream.
        maintenance = Task { await time.maintainAnchors() }
    }

    func endMaintenance() {
        maintenance?.cancel()
        maintenance = nil
    }
}
