import Foundation

/// The Info characteristic's JSON. Unauthenticated: it reveals only what the
/// advert and the SoftAP beacon already expose. Each read from offset 0
/// issues a fresh single-use `nonce` bound to the reading phone.
public struct A4BleInfo: Sendable, Equatable, Decodable {
    /// Schema version (`1`).
    public let v: Int
    /// The full device id (UUID).
    public let deviceID: String
    public let factoryUUID: String?
    /// Firmware version string, e.g. `1.3.6`.
    public let firmware: String?
    /// Firmware build number; updates are decided by it.
    public let firmwareNumber: Int?
    /// 32 hex characters; sign the next command with it.
    public let nonce: String
    /// The SoftAP. Info never carries `psk_enc`.
    public let accessPoint: A4BleAccessPoint?
    /// Recorder state (`idle`, `recording`, …).
    public let recording: String?
    /// Camera state (`ready`, …).
    public let camera: String?
    public let sdFreeGB: Int?
    public let timeSynced: Bool?
    /// Why the recorder refuses to record (advert flag `recorderHalted`).
    public let recorderHalt: String?
    /// The screener's detail behind advert byte 16; `nil` when it isn't
    /// running.
    public let screener: A4BleScreenerInfo?
    /// A recording that ended without a stop from a phone, until a phone
    /// confirms it with `stop_seen` (advert flag `stopReport`; 1.3.5+).
    public let lastStop: A4BleStopReport?

    enum CodingKeys: String, CodingKey {
        case v
        case deviceID = "device_id"
        case factoryUUID = "factory_uuid"
        case firmware
        case firmwareNumber = "firmware_number"
        case nonce
        case accessPoint = "ap"
        case recording, camera
        case sdFreeGB = "sd_free_gb"
        case timeSynced = "time_synced"
        case recorderHalt = "recorder_halt"
        case screener
        case lastStop = "last_stop"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        v = try c.decodeIfPresent(Int.self, forKey: .v) ?? 1
        deviceID = try c.decode(String.self, forKey: .deviceID)
        factoryUUID = try c.decodeIfPresent(String.self, forKey: .factoryUUID)
        firmware = try c.decodeIfPresent(String.self, forKey: .firmware)
        firmwareNumber = try c.decodeIfPresent(Int.self, forKey: .firmwareNumber)
        nonce = try c.decode(String.self, forKey: .nonce)
        accessPoint = try c.decodeIfPresent(A4BleAccessPoint.self, forKey: .accessPoint)
        recording = try c.decodeIfPresent(String.self, forKey: .recording)
        camera = try c.decodeIfPresent(String.self, forKey: .camera)
        sdFreeGB = try c.decodeIfPresent(Int.self, forKey: .sdFreeGB)
        timeSynced = try c.decodeIfPresent(Bool.self, forKey: .timeSynced)
        recorderHalt = try c.decodeIfPresent(String.self, forKey: .recorderHalt)
        screener = try c.decodeIfPresent(A4BleScreenerInfo.self, forKey: .screener)
        lastStop = try c.decodeIfPresent(A4BleStopReport.self, forKey: .lastStop)
    }

    static func decode(_ data: Data) throws -> A4BleInfo {
        do {
            return try JSONDecoder().decode(A4BleInfo.self, from: data)
        } catch {
            throw A4BleError.malformed("Info: \(error)")
        }
    }
}

/// The SoftAP as a phone needs it to join. Do not pin the BSSID when
/// joining (it fails on some handsets).
public struct A4BleAccessPoint: Sendable, Equatable, Decodable {
    public let ssid: String?
    public let bssid: String?
    public let channel: Int?
    public let up: Bool
    /// Sealed session password; only in an `ap_ensure` result.
    public let pskEnc: String?

    enum CodingKeys: String, CodingKey {
        case ssid, bssid, channel, up
        case pskEnc = "psk_enc"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ssid = try c.decodeIfPresent(String.self, forKey: .ssid)
        bssid = try c.decodeIfPresent(String.self, forKey: .bssid)
        channel = try c.decodeIfPresent(Int.self, forKey: .channel)
        up = try c.decodeIfPresent(Bool.self, forKey: .up) ?? false
        pskEnc = try c.decodeIfPresent(String.self, forKey: .pskEnc)
    }
}

/// The screener's live view of the last 30 s (Info `screener`).
public struct A4BleScreenerInfo: Sendable, Equatable, Decodable {
    /// Set after two flagged windows in a row: `off_head`, `static`.
    public let warning: String?
    /// Every rule firing: `off_head`, `static`, `covered`, `dark`, `blur`,
    /// `hands_out`.
    public let issues: [String]
    public let handsPercent: Int?
    /// Median change of the 8×16 grid, 0–255.
    public let picture: Double?
    /// Brightness, 0–255.
    public let luma: Double?
    /// Laplacian variance (low = blurred).
    public let laplacian: Double?
    /// Share of flat cells.
    public let flat: Double?
    /// Share of still seconds.
    public let a4Still: Double?
    /// Seconds since the screener last updated.
    public let ageSeconds: Int

    enum CodingKeys: String, CodingKey {
        case warning, issues
        case handsPercent = "hands_pct"
        case picture, luma
        case laplacian = "lap"
        case flat
        case a4Still = "a4_still"
        case ageSeconds = "age_s"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        warning = try c.decodeIfPresent(String.self, forKey: .warning)
        issues = try c.decodeIfPresent([String].self, forKey: .issues) ?? []
        handsPercent = try c.decodeIfPresent(Int.self, forKey: .handsPercent)
        picture = try c.decodeIfPresent(Double.self, forKey: .picture)
        luma = try c.decodeIfPresent(Double.self, forKey: .luma)
        laplacian = try c.decodeIfPresent(Double.self, forKey: .laplacian)
        flat = try c.decodeIfPresent(Double.self, forKey: .flat)
        a4Still = try c.decodeIfPresent(Double.self, forKey: .a4Still)
        ageSeconds = try c.decodeIfPresent(Int.self, forKey: .ageSeconds) ?? 0
    }
}

/// How the last recording ended when no phone stopped it (Info
/// `last_stop`, firmware 1.3.5+).
public struct A4BleStopReport: Sendable, Equatable, Decodable {
    /// What `stop_seen` confirms.
    public let seq: Int64
    /// The recording's session id.
    public let session: String
    /// `power`, `interrupted`, `camera_lost`, `recorder_error` or `storage`.
    public let reason: String
    /// RFC 3339 UTC; `nil` or empty for a standalone session.
    public let startedAt: String?
    /// Footage recorded, seconds.
    public let seconds: Int

    enum CodingKeys: String, CodingKey {
        case seq, session, reason
        case startedAt = "started_at"
        case seconds
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seq = try c.decode(Int64.self, forKey: .seq)
        session = try c.decodeIfPresent(String.self, forKey: .session) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt)
        seconds = try c.decodeIfPresent(Int.self, forKey: .seconds) ?? 0
    }
}

/// A command's result, read back from the Command characteristic.
public struct A4BleResult: Sendable, Equatable {
    public let op: String?
    /// `pending`, `ok`, `error` (or `none` before any command).
    public let state: String
    /// `bad_request`, `auth_failed`, `unknown_op`, `ap_failed[:busy]`,
    /// `local_api`, `refused`.
    public let error: String?
    public let accessPoint: A4BleAccessPoint?
    public let tookMs: Int64?
    /// A bridged op's HTTP status.
    public let code: Int?
    /// A bridged op's JSON response body, verbatim; `nil` when the device
    /// dropped it (over 600 bytes or not JSON).
    public let body: Data?

    /// The result's fixed fields; `body` is kept verbatim separately.
    struct Wire: Decodable {
        let op: String?
        let state: String
        let error: String?
        let ap: A4BleAccessPoint?
        let took_ms: Int64?
        let code: Int?
    }

    static func decode(_ data: Data) throws -> A4BleResult {
        let wire: Wire
        do {
            wire = try JSONDecoder().decode(Wire.self, from: data)
        } catch {
            throw A4BleError.malformed("command result: \(error)")
        }
        var body: Data?
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let raw = object["body"], !(raw is NSNull) {
            body = try? JSONSerialization.data(withJSONObject: raw, options: [.fragmentsAllowed])
        }
        return A4BleResult(
            op: wire.op, state: wire.state, error: wire.error, accessPoint: wire.ap,
            tookMs: wire.took_ms, code: wire.code, body: body
        )
    }

    /// The bridged handler's `changed` field (a stop that found the unit
    /// recording says `true`; an idle unit says `false`); `nil` when absent.
    public var changed: Bool? {
        guard let body,
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else { return nil }
        return object["changed"] as? Bool
    }
}

/// What `ap_ensure` hands back: the unit's identity and the Wi-Fi
/// credentials to join its SoftAP with.
public struct A4AccessPointGrant: Sendable, Equatable {
    /// The Info read on the link that sent `ap_ensure`.
    public let info: A4BleInfo
    public let accessPoint: A4BleAccessPoint
    public let wifi: A4WiFiCredentials
}

/// A clock anchor set over Bluetooth (`time` op).
public struct A4BleTimeAnchor: Sendable, Equatable {
    public let bootID: String?
    public let utcUnixNanoseconds: Int64?
    /// The uncertainty the device stored for the anchor.
    public let uncertaintyNanoseconds: Int64?
    /// The round trip of the Info read the claim was compensated with.
    public let estimateRoundTripNanoseconds: Int64
    /// The measured round trip of the command write itself (the anchor is
    /// taken inside it).
    public let writeRoundTripNanoseconds: Int64
}

/// What a Bluetooth `record_stop` found.
public enum A4BleStopOutcome: Sendable, Equatable {
    /// The unit was recording and is stopping now.
    case stopped
    /// The unit was already idle. A retried stop whose first answer was lost
    /// reads this once the first stop has finished; while it is still
    /// tearing down, the retry reads `.stopped`.
    case wasIdle
    /// The device dropped the handler body, so it is not known which.
    case unknown
}
