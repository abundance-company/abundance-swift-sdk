import Foundation

/// The A4's status advertisement: enough to list nearby units and their
/// state without connecting.
///
/// Manufacturer data under company ID `0xFFFF`, 20 bytes on firmware 1.3.x
/// (fields were appended without a version bump; shorter adverts parse with
/// the later fields `nil`):
///
/// | bytes | field |
/// |---|---|
/// | 0–1 | `"A4"` |
/// | 2 | version (`1`) |
/// | 3–6 | first 4 bytes of the device id |
/// | 7 | flags (`A4AdvertFlags`) |
/// | 8–9 | SD free, GB (u16 LE) |
/// | 10–12 | firmware major, minor, patch |
/// | 13–14 | minutes into the current recording (u16 LE) |
/// | 15 | minutes since the last clock anchor this boot (255 = none) |
/// | 16 | screener issues (`A4ScreenerIssues`, `0x80` = live) |
/// | 17 | hands in view, % of the last 30 s (255 = unknown) |
/// | 18–19 | when the worst issue began, Unix s mod 65536 (u16 LE, `0xFFFF` = none) |
public struct A4Advert: Sendable, Equatable {
    /// Byte 2.
    public let version: UInt8
    /// First 8 hex of the device id, lowercase: the `SAI4-<id8>` suffix.
    public let id8: String
    public let flags: A4AdvertFlags
    /// Free space on the SD card, GB.
    public let sdFreeGB: Int
    /// `major.minor.patch`; `nil` when the bytes are all zero (unknown).
    public let firmware: String?
    /// Minutes into the current recording (0 when idle); `nil` on adverts
    /// shorter than 16 bytes.
    public let recordingMinutes: Int?
    /// Minutes since the last clock anchor this boot; `nil` when there has
    /// been none (or a short advert).
    public let minutesSinceClockAnchor: Int?
    /// What the on-device screener sees in the last 30 s of footage; `nil`
    /// when it isn't running (not recording, screener off) — without the
    /// live bit the byte means nothing.
    public let screener: A4ScreenerIssues?
    /// Hands in view, the hand model's average over the last 30 s, 0–100;
    /// `nil` when unknown.
    public let handsInViewPercent: Int?
    /// When the worst screener issue began, Unix seconds mod 65536 on the
    /// phones' clock; `nil` when there is none or the unit can't date it.
    /// Use `problemStart(heardAt:)` to turn it into a date.
    public let problemSince16: UInt16?
    /// The manufacturer data as received (without the company ID).
    public let raw: Data

    /// Parses manufacturer data. Accepts the payload with or without the
    /// leading little-endian company ID (`FF FF`), as CoreBluetooth hands it
    /// over with it. Returns `nil` for anything that isn't an A4 advert.
    public init?(manufacturerData data: Data) {
        var bytes = [UInt8](data)
        if bytes.count >= 2 + 13, bytes[0] == 0xFF, bytes[1] == 0xFF, bytes[2] == 0x41, bytes[3] == 0x34 {
            bytes.removeFirst(2)
        }
        // Version 1 only, like the firmware's own parser (protocol.go): fields
        // were appended without a bump, so length decides the rest, and any
        // other version byte is an incompatible layout.
        guard bytes.count >= 13, bytes[0] == 0x41, bytes[1] == 0x34, bytes[2] == 1 else { return nil }
        version = bytes[2]
        id8 = bytes[3...6].map { String(format: "%02x", $0) }.joined()
        flags = A4AdvertFlags(rawValue: bytes[7])
        sdFreeGB = Int(bytes[8]) | Int(bytes[9]) << 8
        let fw = bytes[10...12]
        firmware = fw.allSatisfy { $0 == 0 } ? nil : fw.map(String.init).joined(separator: ".")
        if bytes.count >= 16 {
            recordingMinutes = Int(bytes[13]) | Int(bytes[14]) << 8
            minutesSinceClockAnchor = bytes[15] == 255 ? nil : Int(bytes[15])
        } else {
            recordingMinutes = nil
            minutesSinceClockAnchor = nil
        }
        if bytes.count >= 18 {
            screener = bytes[16] & A4ScreenerIssues.liveBit != 0
                ? A4ScreenerIssues(rawValue: bytes[16] & 0x7F)
                : nil
            handsInViewPercent = bytes[17] <= 100 ? Int(bytes[17]) : nil
        } else {
            screener = nil
            handsInViewPercent = nil
        }
        if bytes.count >= 20 {
            let since = UInt16(bytes[18]) | UInt16(bytes[19]) << 8
            problemSince16 = since == 0xFFFF ? nil : since
        } else {
            problemSince16 = nil
        }
        raw = Data(bytes)
    }

    /// When the worst screener issue began, given when this advert was
    /// heard. A start up to 10 minutes ahead of this phone's clock (another
    /// phone set the unit's) reads as the moment it was heard.
    public func problemStart(heardAt: Date) -> Date? {
        guard let since = problemSince16 else { return nil }
        return Self.problemStart(since16: since, heardAt: heardAt)
    }

    static func problemStart(since16: UInt16, heardAt: Date) -> Date {
        let heard = Int64(floor(heardAt.timeIntervalSince1970))
        var age = (heard - Int64(since16)) % 65536
        if age < 0 { age += 65536 }
        if age > 65536 - 600 { age = 0 }
        return heardAt.addingTimeInterval(-TimeInterval(age))
    }
}

/// Advert byte 7.
public struct A4AdvertFlags: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Recording, including starting and retrying.
    public static let recording = A4AdvertFlags(rawValue: 0x01)
    public static let cameraReady = A4AdvertFlags(rawValue: 0x02)
    /// The SoftAP is up (beaconing). Clear until a signed `ap_ensure`.
    public static let accessPointUp = A4AdvertFlags(rawValue: 0x04)
    public static let timeSynced = A4AdvertFlags(rawValue: 0x08)
    /// The Bluetooth controller watchdog is recovering.
    public static let bleRecovering = A4AdvertFlags(rawValue: 0x10)
    /// The recorder refuses to record (storage park or failed unit); reason
    /// in Info `recorder_halt`.
    public static let recorderHalted = A4AdvertFlags(rawValue: 0x20)
    /// The screener flagged two 30 s windows in a row while recording;
    /// reason in Info `screener.warning`.
    public static let screenerWarning = A4AdvertFlags(rawValue: 0x40)
    /// The last recording ended without a stop from a phone and no phone has
    /// confirmed it (Info `last_stop`; firmware 1.3.5+).
    public static let stopReport = A4AdvertFlags(rawValue: 0x80)
}

/// Advert byte 16 without its live bit: the screener's verdict on the last
/// 30 s of footage. A likely problem for the operator to fix, not a verdict
/// on the data.
public struct A4ScreenerIssues: OptionSet, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }

    /// Gyro still: the A4 is set down, not on a head (`off_head`).
    public static let setDown = A4ScreenerIssues(rawValue: 0x01)
    /// The picture barely changes (`static`).
    public static let pictureStill = A4ScreenerIssues(rawValue: 0x02)
    /// Most of the picture is flat: lens covered (`covered`).
    public static let lensCovered = A4ScreenerIssues(rawValue: 0x04)
    /// Almost black (`dark`).
    public static let tooDark = A4ScreenerIssues(rawValue: 0x08)
    /// Blurred or featureless (`blur`).
    public static let blurred = A4ScreenerIssues(rawValue: 0x10)
    /// No hands in view (`hands_out`).
    public static let noHands = A4ScreenerIssues(rawValue: 0x20)

    static let liveBit: UInt8 = 0x80

    /// Worst first, the order the device dates `problemSince16` by.
    public static let worstFirst: [A4ScreenerIssues] = [.setDown, .lensCovered, .tooDark, .blurred, .noHands, .pictureStill]

    /// The single worst issue present, if any.
    public var worst: A4ScreenerIssues? {
        Self.worstFirst.first { contains($0) }
    }
}

/// One A4 heard over Bluetooth.
public struct A4Sighting: Sendable, Equatable, Identifiable {
    /// CoreBluetooth's per-phone identifier for the peripheral. Opaque, not
    /// the device id.
    public let peripheralID: UUID
    /// First 8 hex of the device id, from the advert or the local name.
    public let id8: String
    /// `nil` when only the local name was heard (scan response without
    /// manufacturer data).
    public let advert: A4Advert?
    /// `SAI4-<id8>` when the scan response was heard.
    public let localName: String?
    /// Signal strength, dBm.
    public let rssi: Int
    public let seenAt: Date

    public var id: String { id8 }

    public init(peripheralID: UUID, id8: String, advert: A4Advert?, localName: String?, rssi: Int, seenAt: Date) {
        self.peripheralID = peripheralID
        self.id8 = id8
        self.advert = advert
        self.localName = localName
        self.rssi = rssi
        self.seenAt = seenAt
    }

    /// Builds a sighting from raw scan data; `nil` when it is not an A4.
    public init?(peripheralID: UUID, manufacturerData: Data?, localName: String?, rssi: Int, seenAt: Date = .now) {
        let advert = manufacturerData.flatMap(A4Advert.init(manufacturerData:))
        let nameID: String? = localName.flatMap { name in
            guard name.hasPrefix(A4BleProtocol.localNamePrefix) else { return nil }
            let suffix = String(name.dropFirst(A4BleProtocol.localNamePrefix.count)).lowercased()
            return suffix.count == 8 && suffix.allSatisfy(\.isHexDigit) ? suffix : nil
        }
        guard let id8 = advert?.id8 ?? nameID else { return nil }
        self.init(
            peripheralID: peripheralID,
            id8: id8,
            advert: advert,
            localName: nameID == nil ? nil : localName,
            rssi: rssi,
            seenAt: seenAt
        )
    }

    /// The SoftAP SSID this unit beacons once `ap_ensure` has turned it on.
    public var ssid: String { A4BleProtocol.localNamePrefix + id8 }

    /// Whether this sighting is the unit with `deviceID`.
    public func matches(deviceID: String) -> Bool {
        A4BleProtocol.id8(ofDeviceID: deviceID) == id8
    }
}
