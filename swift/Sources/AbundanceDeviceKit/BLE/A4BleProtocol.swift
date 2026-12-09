import Foundation
import CryptoKit

/// The A4's Bluetooth LE wire contract (firmware 1.3.x), free of
/// CoreBluetooth so every byte of it is unit-testable.
///
/// Since firmware 1.2 the A4's Wi-Fi is off at boot. A phone that knows the
/// unit's **camera secret** reads a single-use nonce from the Info
/// characteristic, writes an `ap_ensure` command signed with
/// HMAC-SHA256(camera secret, …), and reads back the per-boot Wi-Fi password
/// sealed with AES-256-GCM under a key derived from the secret and that
/// nonce. The camera secret never crosses the air and is never the Wi-Fi
/// password. The same signed command path sets the clock and starts or
/// stops a recording without joining Wi-Fi.
public enum A4BleProtocol {
    // MARK: - Identifiers

    /// GATT service. Not carried in the advertisement (the advert holds only
    /// manufacturer data; the local name rides in the scan response), so a
    /// scan cannot filter on it.
    public static let serviceUUID = "a4b1e000-0000-4000-8000-00000000a4a4"
    /// Info characteristic (read). Reading it from offset 0 issues a fresh
    /// single-use nonce bound to the reading phone.
    public static let infoUUID = "a4b1e010-0000-4000-8000-00000000a4a4"
    /// Command characteristic (write with response, then read the result).
    public static let commandUUID = "a4b1e011-0000-4000-8000-00000000a4a4"

    /// Company identifier the advert's manufacturer data sits under: the
    /// Bluetooth SIG test ID, until a registered one ships.
    public static let manufacturerID: UInt16 = 0xFFFF
    /// Local name (and SoftAP SSID) prefix: the name is `SAI4-<8 hex of the
    /// device id>`.
    public static let localNamePrefix = "SAI4-"
    /// The device accepts one write of at most this many bytes; long
    /// (prepared) writes are not reassembled.
    public static let maximumCommandBytes = 244
    /// A nonce is consumed on first use and expires this long after the
    /// Info read that issued it.
    public static let nonceLifetime: Duration = .seconds(120)

    /// The SoftAP SSID / BLE local name for a device id: `SAI4-` + its first
    /// 8 hex characters, lowercase.
    public static func ssid(forDeviceID deviceID: String) -> String {
        localNamePrefix + id8(ofDeviceID: deviceID)
    }

    /// The first 8 hex characters of a device id, lowercase (dashes and other
    /// non-hex characters dropped) — the advert's id prefix.
    public static func id8(ofDeviceID deviceID: String) -> String {
        String(deviceID.lowercased().filter(\.isHexDigit).prefix(8))
    }

    // MARK: - Signing

    /// The exact bytes the command MAC covers:
    /// `a4ble-v1|<device_id>|<nonce>|<op>[|<args>]`, where `args` is the
    /// command's `args` JSON exactly as sent (omitted when there are none).
    public static func signedMessage(deviceID: String, nonce: String, op: String, args: String? = nil) -> Data {
        var message = "a4ble-v1|\(deviceID)|\(nonce)|\(op)"
        if let args, !args.isEmpty { message += "|\(args)" }
        return Data(message.utf8)
    }

    /// Lowercase hex HMAC-SHA256 over `signedMessage`, keyed with the UTF-8
    /// bytes of the camera secret.
    public static func mac(secret: String, deviceID: String, nonce: String, op: String, args: String? = nil) -> String {
        hex(hmac(secret: secret, message: signedMessage(deviceID: deviceID, nonce: nonce, op: op, args: args)))
    }

    /// The Command write: `{"op":…,"nonce":…[,"args":<args>],"mac":…}`.
    /// `args` is inserted verbatim, never re-encoded, because the MAC covers
    /// those exact bytes.
    public static func command(op: String, nonce: String, mac: String, args: String? = nil) -> Data {
        var json = "{\"op\":\(jsonString(op)),\"nonce\":\(jsonString(nonce))"
        if let args, !args.isEmpty { json += ",\"args\":\(args)" }
        json += ",\"mac\":\(jsonString(mac))}"
        return Data(json.utf8)
    }

    /// A complete signed command for `op`, ready to write.
    public static func signedCommand(secret: String, deviceID: String, nonce: String, op: A4BleOp, args: String? = nil) -> Data {
        command(
            op: op.rawValue,
            nonce: nonce,
            mac: mac(secret: secret, deviceID: deviceID, nonce: nonce, op: op.rawValue, args: args),
            args: args
        )
    }

    // MARK: - Session Wi-Fi password (`ap_ensure`)

    /// The per-command AES-256 key:
    /// HMAC-SHA256(camera secret, `a4ble-v1|psk-key|<device_id>|<nonce>`).
    public static func pskKey(secret: String, deviceID: String, nonce: String) -> Data {
        hmac(secret: secret, message: Data("a4ble-v1|psk-key|\(deviceID)|\(nonce)".utf8))
    }

    /// Opens an `ap_ensure` result's `psk_enc`
    /// (`base64(IV(12) || ciphertext || tag(16))`, AAD
    /// `a4ble-v1|<device_id>|<nonce>|ap_ensure`) into the session Wi-Fi
    /// password. `nonce` is the command's nonce hex exactly as sent.
    public static func decryptPSK(secret: String, deviceID: String, nonce: String, pskEnc: String) throws -> String {
        guard let raw = Data(base64Encoded: pskEnc), raw.count >= 12 + 16 else {
            throw A4BleError.malformed("psk_enc is not base64 of IV + ciphertext + tag")
        }
        let key = SymmetricKey(data: pskKey(secret: secret, deviceID: deviceID, nonce: nonce))
        let aad = Data("a4ble-v1|\(deviceID)|\(nonce)|\(A4BleOp.apEnsure.rawValue)".utf8)
        do {
            let box = try AES.GCM.SealedBox(
                nonce: AES.GCM.Nonce(data: raw.prefix(12)),
                ciphertext: raw.dropFirst(12).dropLast(16),
                tag: raw.suffix(16)
            )
            let plain = try AES.GCM.open(box, using: key, authenticating: aad)
            guard let password = String(data: plain, encoding: .utf8) else {
                throw A4BleError.malformed("session password is not UTF-8")
            }
            return password
        } catch let error as A4BleError {
            throw error
        } catch {
            throw A4BleError.malformed("psk_enc did not open with this secret and nonce")
        }
    }

    // MARK: - Helpers

    static func hmac(secret: String, message: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: Data(secret.utf8))))
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    /// Minimal JSON string literal (the values here are ASCII op names and
    /// hex, but escape anyway).
    static func jsonString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20: out += String(format: "\\u%04x", scalar.value)
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out + "\""
    }
}

/// A signed command the device accepts.
public enum A4BleOp: String, Sendable, CaseIterable {
    /// Turns the SoftAP on (it stays on until reboot); the result carries the
    /// access point and the sealed session Wi-Fi password.
    case apEnsure = "ap_ensure"
    /// Clock anchor; args are a `POST /v1/time` body. Runs inside the write.
    case time
    /// `POST /v1/recording/start`, run by the device's own handler.
    case recordStart = "record_start"
    /// `POST /v1/recording/stop` (can take minutes). Idempotent.
    case recordStop = "record_stop"
    /// Confirms Info `last_stop`; args `{"seq":N}`. Idempotent (1.3.5+).
    case stopSeen = "stop_seen"
}

/// Errors from the BLE layer.
public enum A4BleError: Error, Sendable, Equatable {
    /// Bluetooth is off, unauthorized for this app, or unsupported here.
    case bluetoothUnavailable(String)
    /// No A4 matching the request was heard before the timeout.
    case notFound
    /// The GATT link failed before the command was written (connect, service
    /// discovery, Info read). Safe to retry.
    case link(String)
    /// The command was written but its result was lost (link dropped, or
    /// still pending at the deadline). Whether it ran is unknown.
    case resultLost(op: String, String)
    /// The Info read came from a different unit than the one asked for.
    case wrongDevice(expected: String, actual: String)
    /// The app's `CameraSecretProvider` had no secret for this device.
    case secretUnavailable(deviceID: String, String)
    /// The device rejected the MAC: wrong camera secret, or the nonce was
    /// used, expired or issued to another phone.
    case authFailed
    /// `ap_ensure` could not bring the SoftAP up (`ap_failed`,
    /// `ap_failed:busy`).
    case apFailed(String)
    /// A bridged op (`time`, `record_start`, `record_stop`) reached the
    /// device's HTTP handler, which answered non-2xx. `error` is that
    /// handler's error, mapped exactly like the Wi-Fi API's.
    case refused(op: String, status: Int, error: AbundanceError?)
    /// Any other device error code (`bad_request`, `unknown_op`,
    /// `local_api`).
    case commandFailed(op: String, code: String)
    /// The signed command does not fit one ATT write on this link.
    case commandTooLong(bytes: Int, limit: Int)
    /// The device's answer could not be decoded or decrypted.
    case malformed(String)

    public static func == (lhs: A4BleError, rhs: A4BleError) -> Bool {
        switch (lhs, rhs) {
        case let (.bluetoothUnavailable(a), .bluetoothUnavailable(b)): a == b
        case (.notFound, .notFound), (.authFailed, .authFailed): true
        case let (.link(a), .link(b)): a == b
        case let (.resultLost(a1, a2), .resultLost(b1, b2)): a1 == b1 && a2 == b2
        case let (.wrongDevice(a1, a2), .wrongDevice(b1, b2)): a1 == b1 && a2 == b2
        case let (.secretUnavailable(a1, a2), .secretUnavailable(b1, b2)): a1 == b1 && a2 == b2
        case let (.apFailed(a), .apFailed(b)): a == b
        case let (.refused(a1, a2, _), .refused(b1, b2, _)): a1 == b1 && a2 == b2
        case let (.commandFailed(a1, a2), .commandFailed(b1, b2)): a1 == b1 && a2 == b2
        case let (.commandTooLong(a1, a2), .commandTooLong(b1, b2)): a1 == b1 && a2 == b2
        case let (.malformed(a), .malformed(b)): a == b
        default: false
        }
    }
}
