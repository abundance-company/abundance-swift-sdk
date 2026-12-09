import Foundation

/// Everything the device knows about itself, in one object: returned by
/// `GET /v1/status` and carried in event-stream frames (firmware 1.3.x,
/// `metrics.DeviceSnapshot`).
///
/// Every group except `meta` is optional: a group the device cannot read is
/// omitted or null, never a fabricated zero.
public struct DeviceSnapshot: Decodable, Sendable, Equatable {
    public var meta: Meta?
    public var camera: Camera?
    public var storage: Storage?
    public var recording: Recording?
    /// Post-stop publication progress. Only a session recorded in the staged
    /// layout (the `SESSION_LAYOUT=staged` rollback) is published on the
    /// device; under the default live layout this group never appears.
    public var publishing: Publishing?
    public var stream: Stream?
    public var network: Network?
    /// Present only on the boot that applied a firmware bundle: recording is
    /// refused until the device reboots.
    public var update: Update?
    /// The Bluetooth LE subsystem's health; present where BLE runs.
    public var ble: BLE?
    /// SoC temperatures as of the last health sample; absent until the first
    /// sample and on hardware that exposes no thermal zones.
    public var thermal: Thermal?
    /// The board's input rail as of the last health sample; absent until the
    /// first sample and on hardware that exposes no voltage reading.
    public var power: Power?

    public init(
        meta: Meta? = nil,
        camera: Camera? = nil,
        storage: Storage? = nil,
        recording: Recording? = nil,
        publishing: Publishing? = nil,
        stream: Stream? = nil,
        network: Network? = nil,
        update: Update? = nil,
        ble: BLE? = nil,
        thermal: Thermal? = nil,
        power: Power? = nil
    ) {
        self.meta = meta
        self.camera = camera
        self.storage = storage
        self.recording = recording
        self.publishing = publishing
        self.stream = stream
        self.network = network
        self.update = update
        self.ble = ble
        self.thermal = thermal
        self.power = power
    }

    /// `meta` carries boot and clock state only; the factory-assigned
    /// identity lives on `GET /v1/capabilities` (`DeviceIdentity.factoryUUID`).
    public struct Meta: Decodable, Sendable, Equatable {
        public var bootId: String?
        public var deviceUptimeS: Double?
        /// A phone time anchor has been accepted on this boot.
        public var timeSynced: Bool?
    }

    public struct Camera: Decodable, Sendable, Equatable {
        public var state: String?
        public var devicePath: String?
        /// Daemon-observed presence; resets when the device's service restarts.
        public var uptimeS: Double?
    }

    /// The SD card is the only recording volume.
    public struct Storage: Decodable, Sendable, Equatable {
        public var recordTarget: String?
        public var volumes: [Volume]?
        /// The mounted card's own identity, read from its CID register; nil
        /// when no card is mounted or the CID is unreadable.
        public var sdCard: SDCard?

        public struct Volume: Decodable, Sendable, Equatable {
            public var mountpoint: String?
            public var mounted: Bool?
            /// The kernel's name for the mounted card's filesystem (`exfat`,
            /// `vfat`); nil when unmounted or unknown. The device refuses to
            /// record onto `vfat` (`.device(.sdUnsupportedFilesystem)`).
            public var filesystem: String?
            public var uptimeS: Double?
            public var totalBytes: Int64?
            public var freeBytes: Int64?
            public var usedBytes: Int64?
            public var usedPct: Double?
        }

        /// SD card identity (`storage.sd_card`). Every field but `cid` is
        /// decoded from it and may be missing.
        public struct SDCard: Decodable, Sendable, Equatable {
            /// The raw 128-bit CID register, hex.
            public var cid: String?
            public var manfid: String?
            public var oemid: String?
            /// The product name the card reports.
            public var name: String?
            public var serial: String?
            /// Manufacture date as the kernel prints it (`MM/YYYY`).
            public var date: String?
            public var hwrev: String?
            public var fwrev: String?
            public var sizeBytes: Int64?
        }
    }

    public struct Recording: Decodable, Sendable, Equatable {
        public var state: String?
        /// The recorder is installed — not that it can start right now. The
        /// real start conditions come back as errors from `recording.start()`.
        public var available: Bool?
        public var segmentSeconds: Int?
        public var segmentsOnDisk: Int?
        /// Reserved; firmware 1.3.x never sets it (the field is declared but
        /// never filled). Who caused a `state` event travels on the frame:
        /// read `source` from `AbundanceEvent.stateChanged(_:source:)`.
        @available(*, deprecated, message: "Never sent by the firmware; use the source of AbundanceEvent.stateChanged(_:source:)")
        public var source: String?
        public var errorCode: String?
        public var errorMsg: String?
        public var sessionId: String?
        /// Seconds since this session's recording began.
        public var uptimeS: Double?
        /// Mid-recording pipeline restarts; each one split the capture into a
        /// new session.
        public var gstRestarts: Int?
        public var lastError: String?
        /// Why the storage watchdog parked the recorder: `sd_budget`. Present
        /// only while parked, together with `error_code` `storage_parked`.
        /// Clears once the recorder next starts.
        public var haltReason: String?
        /// Why the recorder ended the last session on its own while not
        /// parked: `max_duration`. The session stopped normally and the next
        /// start records at once. Clears once the recorder next starts.
        public var stopReason: String?
    }

    /// The boot that applied a firmware bundle runs mixed old and new code,
    /// so the device refuses to record until it reboots.
    public struct Update: Decodable, Sendable, Equatable {
        public var rebootRequired: Bool?
        public var previousVersion: String?
        public var installedVersion: String?
    }

    /// Staged layout only: present while a stopped session is being
    /// published; completion arrives as the `sessionPublished` event, never
    /// as 100%.
    public struct Publishing: Decodable, Sendable, Equatable {
        public var sessionId: String?
        public var phase: String?
        public var percent: Double?
    }

    public struct Stream: Decodable, Sendable, Equatable {
        public var state: String?
        public var available: Bool?
        /// The control port; the preview shares it.
        public var port: Int?
    }

    /// Wi-Fi state: the uplink (always `disconnected` on fielded firmware,
    /// which only hosts its own network) and the hosted SoftAP. The SoftAP
    /// is off until a phone enables it over Bluetooth.
    public struct Network: Decodable, Sendable, Equatable {
        public var station: StationStatus?
        public var ap: AccessPoint?
    }

    /// The Bluetooth LE subsystem's health (`ble`). `state` and `registered`
    /// are stable; the counters (since boot) are diagnostic: display them,
    /// but do not build behaviour on their exact meaning.
    public struct BLE: Decodable, Sendable, Equatable {
        /// `starting`, `advertising`, `recovering`, or `degraded`; see
        /// `DeviceSnapshot.bleState`.
        public var state: String?
        /// The GATT service is registered with the Bluetooth stack.
        public var registered: Bool?
        /// Seconds since the last successful self-probe; -1 means never.
        public var lastProbeOkAgoS: Int64?
        /// Consecutive failed self-probes.
        public var probeFailures: Int?
        /// Recovery ladders run since boot.
        public var recoveries: Int?
        public var lastRecovery: String?
        public var infoReads: Int?
        public var commands: Int?
        /// Signed commands rejected for a bad MAC or nonce.
        public var authFailures: Int?
        /// Accepted `ap_ensure` commands (SoftAP enable requests).
        public var apEnsures: Int?
        public var advertUpdates: Int?
        public var connectedPeers: Int?
        public var ghostReaps: Int?
        public var advertRearms: Int?
        public var hciTransportErrors: Int?
        public var hciForceDisconnects: Int?
        public var chipFaults: Int?
    }

    /// SoC temperatures (`thermal`).
    public struct Thermal: Decodable, Sendable, Equatable {
        public var zones: [Zone]?
        /// The hottest zone at the last health sample (every 10 s; see
        /// `sampledUptimeS`), °C.
        public var maxC: Double?
        /// The hottest reading since the current recording began, °C; nil
        /// while idle.
        public var sessionMaxC: Double?
        /// A kernel cooling device was engaged at the last health sample.
        public var throttled: Bool?
        /// Device uptime of the sample, seconds (`sampled_uptime_s`).
        public var sampledUptimeS: Double?

        public struct Zone: Decodable, Sendable, Equatable {
            public var name: String?
            public var type: String?
            public var tempC: Double?
        }
    }

    /// The board input rail after the USB-C connector (`power`).
    public struct Power: Decodable, Sendable, Equatable {
        /// Newest reading, millivolts.
        public var vinMv: Int?
        /// Minimum over the sample window, millivolts.
        public var vinMinMv: Int?
        /// Mean over the sample window, millivolts.
        public var vinMeanMv: Int?
        /// The rail was in an undervoltage episode at the last health sample:
        /// it fell below the warning threshold and had not yet stayed above
        /// it for ~1 s.
        public var undervoltage: Bool?
        /// Undervoltage episodes since the device's service started.
        public var undervoltageEvents: Int?
    }
}

public extension DeviceSnapshot {
    var cameraState: CameraState { CameraState(camera?.state) }
    var recordingState: RecordingState { RecordingState(recording?.state) }
    var streamState: StreamState { StreamState(stream?.state) }
    /// Staged layout only; nil while nothing is publishing.
    var publishingPhase: PublishingPhase? { publishing.map { PublishingPhase($0.phase) } }
    /// Why the recorder is unavailable; nil unless it reports one.
    var recordingErrorCode: RecordingErrorCode? { recording?.errorCode.map { RecordingErrorCode($0) } }
    /// Why the storage watchdog parked the recorder; nil unless parked.
    var haltReason: HaltReason? { recording?.haltReason.map { HaltReason($0) } }
    /// Why the recorder ended the last session on its own; nil unless it did.
    var stopReason: StopReason? { recording?.stopReason.map { StopReason($0) } }
    /// True on the boot that applied a firmware bundle: `recording.start()`
    /// answers `.device(.rebootRequired)` until `maintenance.reboot()`.
    var rebootRequired: Bool { update?.rebootRequired ?? false }
    /// The BLE subsystem's state; nil where BLE does not run.
    var bleState: BLEState? { ble.map { BLEState($0.state) } }
    /// The recording card's filesystem as the kernel names it; nil when no
    /// card is mounted or the type is unknown.
    var cardFilesystem: String? {
        storage?.volumes?.first.flatMap { $0.mounted == true ? $0.filesystem : nil }
            .flatMap { $0.isEmpty ? nil : $0 }
    }
    /// False when the mounted card is FAT32, which the device refuses to
    /// record onto (`.device(.sdUnsupportedFilesystem)`). True otherwise,
    /// including when the filesystem is unknown, as the device itself does.
    var cardFilesystemSupported: Bool {
        switch cardFilesystem {
        case "vfat", "msdos": false
        default: true
        }
    }
}

/// `GET /v1/capabilities` — the compatibility gate: identity, firmware, and
/// the capability set the device grants at pairing.
///
/// `capabilities` is the device's fixed default set (all four on 1.3.x),
/// not read from the calling token. A token's own capabilities come back in
/// the pair and refresh responses (`AbundanceCredentials.capabilities` after
/// `pair` or `refreshToken`).
public struct DeviceIdentity: Sendable, Equatable {
    public let deviceID: String
    /// Factory-assigned production-line identifier (`factory_uuid`); nil
    /// until the line sets it.
    public let factoryUUID: String?
    public let firmwareVersion: String
    /// The firmware's build number (`firmware_number`, 42 on 1.3.12). Update
    /// decisions compare build numbers, not version strings. Nil for a
    /// build without one.
    public let firmwareNumber: Int?
    public let capabilities: Set<Capability>

    public init(
        deviceID: String,
        factoryUUID: String?,
        firmwareVersion: String,
        firmwareNumber: Int? = nil,
        capabilities: Set<Capability>
    ) {
        self.deviceID = deviceID
        self.factoryUUID = factoryUUID
        self.firmwareVersion = firmwareVersion
        self.firmwareNumber = firmwareNumber
        self.capabilities = capabilities
    }

    init(_ wire: WireIdentity) {
        self.init(
            deviceID: wire.deviceId,
            // An empty string never reaches the wire (omitempty), but read
            // it the same as absent rather than keying a lookup on "".
            factoryUUID: wire.factoryUuid.flatMap { $0.isEmpty ? nil : $0 },
            firmwareVersion: wire.firmwareVersion,
            firmwareNumber: wire.firmwareNumber.flatMap { $0 > 0 ? $0 : nil },
            capabilities: Set(wire.capabilities.map(Capability.init))
        )
    }
}

/// Wire shape of `GET /v1/capabilities` (`metrics.StaticSnapshot`).
struct WireIdentity: Decodable {
    let deviceId: String
    let factoryUuid: String?
    let firmwareVersion: String
    let firmwareNumber: Int?
    let capabilities: [String]
}

extension JSONDecoder {
    /// Decoder configured for the device's snake_case wire format.
    static var abundance: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }
}

extension JSONEncoder {
    /// Encoder matching `JSONDecoder.abundance`.
    static var abundance: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        return encoder
    }
}
