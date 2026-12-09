import Foundation
import UIKit
import AbundanceDeviceKit

/// The connected camera and everything the UI derives from it, built entirely
/// on `AbundanceDeviceKit`.
///
/// Getting in (firmware 1.3.x keeps Wi-Fi off at boot): `A4BleClient`
/// lists nearby units from their Bluetooth adverts, then `A4Connector` signs
/// `ap_ensure` with the unit's camera secret, joins `SAI4-<id8>` with the
/// per-boot password, and pairs (first run) or reconnects (stored
/// credentials). After that `AbundanceDevice` is the handle, `device.events`
/// is the single source of live truth, and the store projects the latest
/// `DeviceSnapshot` (plus a short-lived optimistic overlay around start)
/// into observable state every tab shares.
@MainActor
@Observable
final class DeviceStore {
    private(set) var device: AbundanceDevice?
    private(set) var snapshot: DeviceSnapshot?
    private(set) var isConnected = false
    /// Why the A4 refused this app's token, after the event stream ended on
    /// 401 or 403. Nil otherwise. The next Bluetooth connect pairs again.
    private(set) var tokenRefusal: String?
    var tokenRefused: Bool { tokenRefusal != nil }
    /// One-line, non-sticky condition worth telling the operator about
    /// (a failed command, storage past its thresholds).
    private(set) var note: String?
    /// When the device was first observed recording, for the elapsed-time UI.
    /// The device reports no start timestamp, so this anchors on the observed
    /// transition; joining mid-recording leaves it nil (a wrong number would
    /// be worse than none). Only a non-recording snapshot clears it.
    private(set) var recordingSince: Date?
    /// A mid-recording pipeline interruption (`recordingInterrupted` event):
    /// the capture silently split into a new session. Sticky — cleared only by
    /// the next start() or an explicit dismissal.
    private(set) var interruption: RecordingInterruption?

    /// Bumped whenever what `recordings.list()` returns has likely changed:
    /// the recorder went back to idle (live layout: the session is complete
    /// on the card at that moment) or a staged session finished publishing.
    private(set) var recordingsGeneration = 0

    /// Phone-offload courier for the sessions the device still serves.
    let downloads: OffloadStore

    // MARK: - Onboarding state

    /// The Bluetooth client: the scan list reads `sightings()` from it, and
    /// the connector runs on it.
    let ble: A4BleClient
    private let connector: A4Connector
    /// Where onboarding is while `connect` runs; nil when idle.
    private(set) var connectStep: A4ConnectStep?
    /// Why the last onboarding failed; cleared when a new one starts.
    private(set) var connectError: String?
    var isConnecting: Bool { connectTask != nil }
    private var connectTask: Task<Bool, Never>?

    struct RecordingInterruption: Equatable {
        let message: String
        /// Restart count reported by the device (1 = first split this take).
        let restarts: Int
    }

    // MARK: - Record phase (device truth + optimistic overlay)

    /// Every phase is the device's own `RecordingState`. The one overlay is
    /// `starting` while the start command is in flight — the gap before the
    /// pushed state lands — transiently ahead of truth, never contradicting a
    /// reported terminal state.
    enum RecordPhase: Equatable {
        case idle, starting, recording, stopping, error, unknown
    }

    private struct PendingStart {
        let deadline: Date
    }

    private var pendingStart: PendingStart?

    var recordPhase: RecordPhase {
        if let pendingStart, pendingStart.deadline > Date() {
            return .starting
        }
        switch snapshot?.recordingState {
        case .idle: return .idle
        case .starting: return .starting
        case .recording: return .recording
        case .stopping: return .stopping
        case .error: return .error
        case .unknown, nil: return .unknown
        }
    }

    var isPaired: Bool { device != nil }

    /// The id8 of the unit this install last paired with, so the scan list
    /// can mark it and reconnect without asking.
    var pairedID8: String? {
        storedCredentials().map { A4BleProtocol.id8(ofDeviceID: $0.deviceID) }
    }

    /// The SDK supports firmware 1.3.x only; older units need an update
    /// card first.
    var firmwareUnsupported: Bool {
        guard let device else { return false }
        return FirmwareVersion(device.firmwareVersion) < FirmwareVersion("1.3.0")
    }

    /// The boot that applied a firmware bundle refuses to record until the
    /// camera reboots once more.
    var rebootRequired: Bool { snapshot?.rebootRequired ?? false }

    /// The recorder is parked on storage (watchdog stop or start check);
    /// clears on the next start, which parks it again if space is still short.
    var storageParked: Bool { snapshot?.recordingErrorCode == .storageParked }

    private var eventTask: Task<Void, Never>?
    private var stopInFlight = false
    private let defaults: UserDefaults
    private var lastRecordingState: RecordingState?

    // Sample-app simplicity: credentials live in UserDefaults. They grant
    // control of the camera, so a production app should use the Keychain —
    // `AbundanceCredentials` is Codable either way.
    private static let credentialsKey = "abundance.credentials"
    private static let clientIDKey = "abundance.clientID"

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
        self.downloads = OffloadStore(directory: dir)
        let ble = A4BleClient(secrets: CameraSecretStore.provider)
        self.ble = ble
        // `defaultWiFiJoiner()` is `HotspotWiFiJoiner` on iOS: it needs the
        // Hotspot Configuration entitlement (App/AbundanceSample.entitlements).
        self.connector = A4Connector(ble: ble, wifi: defaultWiFiJoiner())
    }

    // MARK: - Connecting over Bluetooth

    /// Onboards `sighting`: Info read, signed `ap_ensure`, Wi-Fi join, then
    /// pair or reconnect. Returns true once a device handle is adopted.
    /// Progress lands in `connectStep`, failure in `connectError`.
    @discardableResult
    func connect(to sighting: A4Sighting) async -> Bool {
        await runConnect(target: .id8(sighting.id8), saved: storedCredentials().flatMap {
            sighting.matches(deviceID: $0.deviceID) ? $0 : nil
        })
    }

    /// Brings the paired unit back after its Wi-Fi went away (it rebooted,
    /// so the SoftAP is off and the password changed): the same flow,
    /// targeted at that unit, reconnecting with the stored token.
    @discardableResult
    func reconnectOverBluetooth() async -> Bool {
        guard let saved = storedCredentials() else { return false }
        return await runConnect(target: .deviceID(saved.deviceID), saved: saved)
    }

    func cancelConnect() {
        connectTask?.cancel()
    }

    /// Clears a finished onboarding's error so the UI can dismiss it.
    func clearConnectError() {
        connectError = nil
    }

    private func runConnect(target: A4BleClient.Target, saved: AbundanceCredentials?) async -> Bool {
        if let connectTask { return await connectTask.value }
        connectError = nil
        connectStep = .scanning
        let task = Task<Bool, Never> {
            defer {
                connectTask = nil
                connectStep = nil
            }
            let pairing: A4Pairing = saved.map { .reconnect($0) }
                ?? .pair(clientID: clientID(), clientName: UIDevice.current.name)
            do {
                let connection: A4Connection
                do {
                    connection = try await onboard(pairing, target: target)
                } catch A4ConnectError.pairFailed(let error)
                    where saved != nil && (error.deviceCode == .unauthorized || error.deviceCode == .capabilityDenied) {
                    // The A4 refused the stored token: it expired, another
                    // pairing replaced it, or it lacks `metrics`. The SoftAP
                    // is already up, so pairing again is quick, and a new
                    // pairing gets every capability. The stored token stays
                    // until the new one replaces it, so a failed pairing can
                    // be retried.
                    connection = try await onboard(
                        .pair(clientID: clientID(), clientName: UIDevice.current.name),
                        target: target
                    )
                }
                persist(connection.credentials)
                close()
                adopt(connection.device)
                return true
            } catch is CancellationError {
                return false
            } catch {
                connectError = Self.describe(error)
                return false
            }
        }
        connectTask = task
        return await task.value
    }

    /// `A4Connector.connectionEvents`: progress steps in order on the main
    /// actor, then the connection.
    private func onboard(_ pairing: A4Pairing, target: A4BleClient.Target) async throws -> A4Connection {
        for try await event in connector.connectionEvents(pairing, target: target) {
            switch event {
            case .step(let step):
                connectStep = step
            case .connected(let connection):
                return connection
            }
        }
        try Task.checkCancellation()
        throw A4ConnectError.apFailed("Onboarding ended without a connection.")
    }

    // MARK: - Already on the unit's Wi-Fi

    /// Fast path when the phone is still on the paired unit's SoftAP (the app
    /// was relaunched, the unit did not reboot): `GET /v1/health` on the
    /// gateway, then `AbundanceDevice.connect` with the stored credentials.
    /// No Bluetooth needed.
    func reconnectIfOnDeviceWiFi() async -> Bool {
        guard let saved = storedCredentials(),
              let health = await AbundanceDeviceFinder.probe(attempts: 1),
              health.deviceID == saved.deviceID else { return false }
        do {
            let device = try await AbundanceDevice.connect(credentials: saved)
            persist(try await device.refreshTokenIfNeeded())
            close()
            adopt(device)
            return true
        } catch let error as AbundanceError {
            // Only an authoritative rejection burns the stored token.
            if error.deviceCode == .unauthorized {
                defaults.removeObject(forKey: Self.credentialsKey)
            }
            return false
        } catch {
            return false
        }
    }

    #if DEBUG
    /// Debug-only: pair with a unit already reachable at `host` (the
    /// simulator has no Bluetooth), skipping the BLE onboarding.
    func pair(host: String) async {
        connectError = nil
        do {
            let device = try await AbundanceDevice.pair(
                host: host,
                clientID: clientID(),
                clientName: UIDevice.current.name
            )
            persist(await device.credentials)
            adopt(device)
        } catch {
            connectError = Self.describe(error)
        }
    }
    #endif

    func unpair() {
        close()
        downloads.detach()
        device = nil
        snapshot = nil
        note = nil
        interruption = nil
        recordingSince = nil
        connectError = nil
        tokenRefusal = nil
        defaults.removeObject(forKey: Self.credentialsKey)
    }

    private func adopt(_ device: AbundanceDevice) {
        self.device = device
        note = nil
        tokenRefusal = nil
        downloads.attach(device.recordings)
        open()
    }

    // MARK: - Event stream lifecycle

    /// Opens the shared event stream. The SDK reconnects on its own with
    /// backoff; ending the loop (close) releases the connection.
    func open() {
        // A refused token gets refused again; wait for a new pairing.
        guard eventTask == nil, !tokenRefused, let device else { return }
        eventTask = Task {
            for await event in device.events.subscribe() {
                handle(event)
            }
        }
    }

    func close() {
        eventTask?.cancel()
        eventTask = nil
        isConnected = false
    }

    private func handle(_ event: AbundanceEvent) {
        switch event {
        case .connected:
            isConnected = true
            // The listing is authoritative and the stream has no resume:
            // re-read it on every (re)connect.
            recordingsGeneration += 1
            downloads.drain()

        case .snapshot(let snap), .telemetry(let snap):
            apply(snap)

        case .stateChanged(let snap, source: _):
            apply(snap)

        case .sessionPublished, .segmentReady:
            // Staged layout only: a session became phone-offloadable. Live
            // layout (the 1.3 default) never sends these; `apply` catches
            // the recorder returning to idle instead.
            recordingsGeneration += 1
            downloads.drain()

        case .deviceError(let code, let message, let snap):
            switch code {
            case .recordingInterrupted:
                interruption = RecordingInterruption(
                    message: message.isEmpty
                        ? "No detail from the A4." : message,
                    restarts: snap?.recording?.gstRestarts
                        ?? (interruption.map { $0.restarts + 1 } ?? 1)
                )
            case .bufferWarn:
                note = "The A4's storage is 90% full."
            case .bufferFull:
                note = "The A4's storage is 97% full. Stop and save soon."
            case .unknown:
                note = message
            }
            if let snap { apply(snap) }

        case .disconnected:
            isConnected = false

        case .ended(let error):
            // The stream has finished. open() subscribes again after the
            // user pairs again.
            isConnected = false
            eventTask = nil
            tokenRefusal = error.deviceCode == .capabilityDenied
                ? "This app's token can't read live status."
                : "The token expired or another pairing replaced it."
        }
    }

    private func apply(_ snap: DeviceSnapshot) {
        snapshot = snap
        let state = snap.recordingState
        if state == .idle, let last = lastRecordingState, last != .idle {
            // A take just ended. In the live layout the session is complete
            // on the card now; `recordings.list()` shows it.
            recordingsGeneration += 1
            if snap.stopReason == .maxDuration {
                note = "The recording reached its maximum length and stopped."
            }
        }
        lastRecordingState = state
        updateRecordingAnchor()
        reconcile()
    }

    private func updateRecordingAnchor() {
        switch snapshot?.recordingState {
        case .recording, .starting:
            // `starting` counts: the app-initiated transition is pushed
            // instantly, and the first seconds of footage belong to the take.
            if recordingSince == nil { recordingSince = Date() }
        case .idle, .error:
            recordingSince = nil
        case .stopping, .unknown, nil:
            break
        }
    }

    // MARK: - Recording

    /// `recording.start()` runs the whole prescribed flow — fresh UTC anchors,
    /// then start, then background anchors every 15 s. Nothing to schedule.
    func start() async {
        guard let device else { return }
        note = nil
        interruption = nil
        pendingStart = PendingStart(deadline: Date().addingTimeInterval(8))
        scheduleExpiry()
        do {
            try await device.recording.start()
        } catch {
            pendingStart = nil
            note = Self.describe(error)
        }
    }

    /// `recording.stop()` sends the closing anchors itself; an anchor failure
    /// never blocks the stop. It returns with the device reporting
    /// `stopping`; the `stateChanged` to idle says the session is done.
    func stop() async {
        guard !stopInFlight, let device else { return }
        stopInFlight = true
        defer { stopInFlight = false }
        note = nil
        do {
            try await device.recording.stop()
        } catch {
            note = Self.describe(error)
        }
    }

    /// `maintenance.reboot()`; the reply lands before the reboot fires. The
    /// unit comes back with Wi-Fi off, so the way back is
    /// `reconnectOverBluetooth()`.
    func reboot() async {
        guard let device else { return }
        note = nil
        do {
            try await device.maintenance.reboot()
        } catch {
            note = Self.describe(error)
        }
    }

    func dismissInterruption() { interruption = nil }

    private func reconcile() {
        guard pendingStart != nil else { return }
        switch snapshot?.recordingState ?? .unknown {
        case .recording, .starting:
            pendingStart = nil
        case .error:
            pendingStart = nil
            note = "Recording didn't start."
        default:
            break
        }
    }

    private func scheduleExpiry() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(8.5))
            guard let self, let p = self.pendingStart, p.deadline <= Date() else { return }
            self.pendingStart = nil
        }
    }

    // MARK: - Credentials

    private func storedCredentials() -> AbundanceCredentials? {
        guard let data = defaults.data(forKey: Self.credentialsKey) else { return nil }
        return try? JSONDecoder().decode(AbundanceCredentials.self, from: data)
    }

    private func persist(_ credentials: AbundanceCredentials) {
        guard let data = try? JSONEncoder().encode(credentials) else { return }
        defaults.set(data, forKey: Self.credentialsKey)
    }

    /// A stable per-install client id — the device keys the paired peer by it,
    /// so re-pairing replaces this install's token instead of evicting peers.
    private func clientID() -> String {
        if let existing = defaults.string(forKey: Self.clientIDKey) { return existing }
        let id = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
        defaults.set(id, forKey: Self.clientIDKey)
        return id
    }

    // MARK: - Errors

    /// The one place SDK errors become user-facing text. HTTP calls throw
    /// `AbundanceError` (device-reported failures carry a `message` meant for
    /// display); onboarding throws `A4ConnectError`.
    static func describe(_ error: Error) -> String {
        if let connect = error as? A4ConnectError {
            return describe(connect)
        }
        guard let sdkError = error as? AbundanceError else { return error.localizedDescription }
        switch sdkError {
        case .device(let e):
            switch e.code {
            case .rebootRequired:
                return "The A4 finished a firmware update and needs one reboot before it can record."
            case .recorderStopping:
                return "The A4 is still stopping the previous recording. Try again in a moment."
            case .cardOnly:
                return "This session is offloaded from the SD card, not over Wi-Fi."
            case .updateCardInserted:
                return "An update card is in the slot. Insert a recording card to record."
            case .sdUnsupportedFilesystem:
                return "The SD card is FAT32. Reformat it as exFAT (or use another card) to record."
            case .sdAbsent:
                return "No SD card is inserted."
            case .cameraAbsent:
                return "The camera module isn't connected."
            default:
                return e.message
            }
        case .transport:
            return "Couldn't reach the A4 over Wi-Fi. Reconnect over Bluetooth."
        case .unexpectedStatus(let status):
            return "The A4 sent an unexpected response (HTTP \(status))."
        case .decoding:
            return "The A4 sent a response this app doesn't understand."
        case .hashMismatch(let artifact, _, _):
            return "\(artifact) failed hash verification. Try again."
        case .previewProtocolViolation:
            return "Preview protocol error. Update the app or the A4 firmware."
        case .clockSync:
            return "UTC time synchronization failed. Check the connection and try again."
        case .sessionStillRecording:
            return "This session is still recording. It can be offloaded once it stops."
        }
    }

    private static func describe(_ error: A4ConnectError) -> String {
        switch error {
        case .bleUnavailable(let reason):
            return reason
        case .notFound:
            return "The A4 wasn't heard over Bluetooth. Move closer and make sure it's powered on."
        case .authFailed(let reason):
            return "Couldn't pair with the camera secret. \(reason) Check the secret and try again."
        case .apFailed(let reason):
            return "The A4 couldn't turn its Wi-Fi on: \(reason)"
        case .joinFailed(let reason):
            return "Couldn't join the A4's Wi-Fi: \(reason)"
        case .pairFailed(let error):
            return "Joined the A4's Wi-Fi but pairing failed: \(describe(error))"
        }
    }
}

extension A4ConnectStep {
    /// The progress list the connect sheet shows, in order.
    enum Stage: Int, CaseIterable, Comparable {
        case scanning, readingInfo, enablingAccessPoint, joiningWiFi, probing, pairing, connected

        var title: String {
            switch self {
            case .scanning: "Finding the A4"
            case .readingInfo: "Reading its identity over Bluetooth"
            case .enablingAccessPoint: "Turning on its Wi-Fi (signed with the camera secret)"
            case .joiningWiFi: "Joining its Wi-Fi"
            case .probing: "Checking it answers on Wi-Fi"
            case .pairing: "Pairing"
            case .connected: "Connected"
            }
        }

        static func < (a: Stage, b: Stage) -> Bool { a.rawValue < b.rawValue }
    }

    var stage: Stage {
        switch self {
        case .scanning, .found: .scanning
        case .readingInfo: .readingInfo
        case .enablingAccessPoint: .enablingAccessPoint
        case .joiningWiFi: .joiningWiFi
        case .probing: .probing
        case .pairing: .pairing
        case .connected: .connected
        }
    }

    /// Extra detail for the current step, when the SDK gives any.
    var detail: String? {
        switch self {
        case .found(let sighting): "Heard \(sighting.ssid) at \(sighting.rssi) dBm"
        case .enablingAccessPoint: "This can take up to 45 seconds."
        case .joiningWiFi(let ssid, let attempt): attempt > 1 ? "\(ssid), attempt \(attempt)" : ssid
        default: nil
        }
    }
}
