import Foundation

/// Whole-device actions, storage accounting, and firmware updates. Reboot,
/// shutdown, eject, and bundle upload all refuse with
/// `.device(.recordingActive)` while a capture runs — stop it explicitly
/// first. Requires `control` (`metrics` for storage and the update verdict).
public struct Maintenance: Sendable {
    private let connection: DeviceConnection
    private let time: TimeSync

    /// `time` should be the same `TimeSync` the device's `RecordingControl`
    /// uses, so every anchor this device receives belongs to one
    /// round-trip correction chain. Defaults to a fresh one.
    init(connection: DeviceConnection, time: TimeSync? = nil) {
        self.connection = connection
        self.time = time ?? TimeSync(connection: connection)
    }

    /// What is using space on the recording volume (`GET /v1/storage`):
    /// top-level entries, largest first, including everything the device did
    /// not write itself. Diagnostic, not contract — display entry names,
    /// don't build logic on them.
    ///
    /// Results are cached for 60 s; pass `refresh: true` after freeing space
    /// (a rescan is real SD I/O).
    ///
    /// With no card mounted every byte count is 0 and `entries` is empty
    /// (firmware build 40 and later). 1.3.9 (39) and earlier describe the
    /// A4's own root filesystem instead, so check `snapshot.storage` for a
    /// mounted volume first.
    public func storage(refresh: Bool = false) async throws -> StorageBreakdown {
        try await connection.get(refresh ? "/v1/storage?refresh=1" : "/v1/storage")
    }

    /// Reboots the device (`POST /v1/device/reboot`). The response returns
    /// before the reboot fires (~1.5 s later); treat what follows as any
    /// reconnect. A recorder wedged in `.starting` or `.error` can always be
    /// rebooted out of it.
    public func reboot() async throws {
        let _: WireAccepted = try await connection.post("/v1/device/reboot")
    }

    /// Powers the device off cleanly (`POST /v1/device/shutdown`). It has to
    /// be powered back on by hand; halting and then pulling the card is
    /// always a safe eject.
    public func shutdown() async throws {
        let _: WireAccepted = try await connection.post("/v1/device/shutdown")
    }

    /// Flushes writes and unmounts the card so it can be pulled safely
    /// (`POST /v1/sd/eject`). Anything not yet acked leaves with the card.
    /// Returns `false` when the card was already unmounted. Re-insertion is
    /// picked up automatically.
    ///
    /// Throws `.device(.sdBusy)` while card files are still in use, e.g. an
    /// in-flight segment download — retryable.
    @discardableResult
    public func ejectSDCard() async throws -> Bool {
        let response: WireChanged = try await connection.post("/v1/sd/eject")
        return response.changed
    }

    // MARK: - Firmware update

    /// Streams a signed bundle from memory to the device's eMMC upgrade
    /// directory (`PUT /v1/update/bundle`, `control`). The device verifies
    /// the signature before it arms the bundle; the next boot installs it.
    /// Stop recording first, then call `reboot()`. Any validly signed bundle
    /// applies over the air, older builds included (only update cards refuse
    /// older builds, `.cardOlder`).
    ///
    /// Before the upload this sends the phone's time (`POST /v1/time`), so
    /// the device can stamp the bundle's arrival and the next
    /// `lastUpdateResult()` carries `bundleReceivedUTC`. That step is best
    /// effort: if it fails the upload still goes, undated.
    ///
    /// After the reboot the device runs the new firmware but refuses
    /// `recording.start()` with `.device(.rebootRequired)` until it is
    /// rebooted once more: the boot that applied the bundle runs mixed code.
    /// `DeviceSnapshot.rebootRequired` says when that applies.
    ///
    /// Device refusals, as `AbundanceError.device(error)` by `error.code`:
    /// - `.recordingActive` (409, retryable): stop the recording first.
    ///   From build 40 also while the recorder is starting.
    /// - `.lengthRequired` (411): chunked upload, no Content-Length. This SDK
    ///   always sends one.
    /// - `.signatureInvalid` (400): signature missing or does not verify.
    /// - `.updateTransferInProgress` (409, retryable): another upload runs.
    /// - `.insufficientSpace` (507, retryable): not enough eMMC space.
    /// - `.updateAlreadyAttempted` (409): this exact bundle (same SHA-256)
    ///   was already attempted on this device, successfully or not;
    ///   `PreviousUpdateAttempt(error)` says how it went. Rebooting will not
    ///   retry it.
    /// - `.validation` (422): the body arrived cut short; resend.
    ///   `retryable` is true from build 40, false on 1.3.9 (39) and earlier.
    public func sendFirmwareBundle(
        bundleData: Data,
        signature: String,
        reportProgress: (@Sendable (_ sentBytes: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) async throws -> FirmwareBundleReceipt {
        await stampTime()
        return try await connection.upload(
            "/v1/update/bundle",
            payload: bundleData,
            headers: ["X-Bundle-Signature": signature],
            reportProgress: reportProgress
        )
    }

    /// Sends `bundle` (see `sendFirmwareBundle(bundleData:signature:)`) and,
    /// when it names an `expectedSHA256`, checks the device's receipt
    /// against it and the byte count. Throws `.hashMismatch` when the device
    /// armed different bytes — do not reboot after that throw.
    @discardableResult
    public func sendFirmwareBundle(
        _ bundle: SignedFirmwareBundle,
        reportProgress: (@Sendable (_ sentBytes: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) async throws -> FirmwareBundleReceipt {
        let receipt = try await sendFirmwareBundle(
            bundleData: bundle.bundleData,
            signature: bundle.signature,
            reportProgress: reportProgress
        )
        try Self.check(
            receipt,
            artifact: "firmware bundle",
            expectedSHA256: bundle.expectedSHA256,
            expectedBytes: Int64(bundle.bundleData.count)
        )
        return receipt
    }

    /// Streams a downloaded, verified release (`VerifiedFirmwareBundle`) to
    /// the device and checks the device's receipt against the release: the
    /// received hash and byte count must match the release's.
    /// Returns normally only when the device holds the exact release bytes;
    /// throws `.hashMismatch` otherwise — do not reboot after that throw.
    /// Stop recording first, then call `reboot()`.
    public func sendFirmwareBundle(
        _ bundle: VerifiedFirmwareBundle,
        reportProgress: (@Sendable (_ sentBytes: Int64, _ totalBytes: Int64) -> Void)? = nil
    ) async throws {
        let receipt = try await sendFirmwareBundle(
            bundleData: bundle.bundleData,
            signature: bundle.signature,
            reportProgress: reportProgress
        )
        let release = bundle.release
        try Self.check(
            receipt,
            artifact: release.bundleURL.lastPathComponent,
            expectedSHA256: release.bundleSHA256,
            expectedBytes: release.bundleBytes
        )
    }

    /// The last update verdict (`GET /v1/update/last-result`, `metrics`), or
    /// nil when this device has never attempted an update. Read it after the
    /// reboot that follows `sendFirmwareBundle`: `deviceRunsBundle` and
    /// `installedBuild` say whether the bundle took, and `bundleSHA256`
    /// against your receipt says the verdict is about your bundle.
    public func lastUpdateResult() async throws -> UpdateResult? {
        do {
            let result: UpdateResult = try await connection.get("/v1/update/last-result")
            return result
        } catch AbundanceError.device(let error) where error.code == .notFound {
            return nil
        }
    }

    /// Returns the last boot-time update verdict
    /// (`GET /v1/update/last-result`). Throws `.device(.notFound)` when the
    /// device has never attempted an update.
    @available(*, deprecated, renamed: "lastUpdateResult()")
    public func readLastUpdateResult() async throws -> UpdateResult {
        try await connection.get("/v1/update/last-result")
    }

    /// Best-effort `POST /v1/time` ahead of a bundle upload, so the device
    /// can date the bundle's arrival (`bundle_received_utc`). A failure costs
    /// only that date.
    private func stampTime() async {
        _ = try? await time.sync()
    }

    private static func check(
        _ receipt: FirmwareBundleReceipt,
        artifact: String,
        expectedSHA256: String?,
        expectedBytes: Int64
    ) throws {
        guard let expectedSHA256 else { return }
        guard receipt.sha256.lowercased() == expectedSHA256.lowercased(),
              receipt.size == expectedBytes else {
            throw AbundanceError.hashMismatch(
                artifact: artifact,
                expected: "\(expectedSHA256) (\(expectedBytes) bytes)",
                computed: "\(receipt.sha256) (\(receipt.size) bytes)"
            )
        }
    }
}


/// `GET /v1/storage` — byte attribution for the recording volume.
public struct StorageBreakdown: Decodable, Sendable, Equatable {
    public struct Entry: Decodable, Sendable, Equatable {
        public let name: String
        public let bytes: Int64
        /// False marks an entry the device has no model for, such as a
        /// directory left by a desktop that mounted the card.
        public let known: Bool
    }

    public let mountpoint: String
    public let totalBytes: Int64
    public let freeBytes: Int64
    public let usedBytes: Int64
    /// Used space no entry explains — filesystem overhead, files still held
    /// open after deletion.
    public let unaccountedBytes: Int64
    /// Top-level entries of the card, largest first. Empty when no card is
    /// mounted (build 40 and later) or the card's top level is empty or
    /// unreadable; the device sends `null` then.
    public let entries: [Entry]
    public let scanSeconds: Double
    public let cachedAgeS: Double

    private enum CodingKeys: String, CodingKey {
        case mountpoint, totalBytes, freeBytes, usedBytes, unaccountedBytes, entries, scanSeconds, cachedAgeS
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mountpoint = try container.decode(String.self, forKey: .mountpoint)
        totalBytes = try container.decode(Int64.self, forKey: .totalBytes)
        freeBytes = try container.decode(Int64.self, forKey: .freeBytes)
        usedBytes = try container.decode(Int64.self, forKey: .usedBytes)
        unaccountedBytes = try container.decode(Int64.self, forKey: .unaccountedBytes)
        // internal/metrics/breakdown.go leaves Entries nil (JSON null) when
        // no card is mounted, or the card's top level is empty or cannot be read.
        entries = try container.decodeIfPresent([Entry].self, forKey: .entries) ?? []
        scanSeconds = try container.decode(Double.self, forKey: .scanSeconds)
        cachedAgeS = try container.decode(Double.self, forKey: .cachedAgeS)
    }
}
