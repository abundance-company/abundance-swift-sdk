import Foundation
import Security
import AbundanceDeviceKit

/// The app's camera secrets, kept in the Keychain and keyed by the unit's
/// `id8` (the 8 hex in its advert and in `SAI4-<id8>`).
///
/// The SDK ships no secret catalog: a camera secret signs the Bluetooth
/// `ap_ensure` that turns a unit's Wi-Fi on, so whoever onboards a unit must
/// supply it. This sample asks the operator to type it or scan it once per
/// unit; a production app would usually fetch it from its own backend ahead
/// of time and cache it here, because the SDK asks for it while the GATT
/// link is open (the unit drops an idle link after about 20 s).
enum CameraSecretStore {
    private static let service = "com.abundance.sample.camera-secret"

    /// The `CameraSecretProvider` handed to `A4Connector`. It is called with
    /// the full device id read from the unit's Info characteristic.
    static let provider = CameraSecretLookup { deviceID in
        let id8 = A4BleProtocol.id8(ofDeviceID: deviceID)
        guard let secret = secret(forID8: id8) else {
            throw MissingSecret(id8: id8)
        }
        return secret
    }

    struct MissingSecret: Error, CustomStringConvertible {
        let id8: String
        var description: String { "No camera secret saved for \(id8.uppercased())." }
    }

    static func hasSecret(forID8 id8: String) -> Bool {
        secret(forID8: id8) != nil
    }

    static func secret(forID8 id8: String) -> String? {
        var query = baseQuery(id8)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let secret = String(data: data, encoding: .utf8),
              !secret.isEmpty else { return nil }
        return secret
    }

    /// Saves (or replaces) the secret for `id8`. Whitespace around a pasted
    /// or scanned value is dropped.
    @discardableResult
    static func save(_ secret: String, forID8 id8: String) -> Bool {
        let trimmed = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        remove(forID8: id8)
        var item = baseQuery(id8)
        item[kSecValueData as String] = Data(trimmed.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func remove(forID8 id8: String) {
        SecItemDelete(baseQuery(id8) as CFDictionary)
    }

    private static func baseQuery(_ id8: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id8.lowercased(),
        ]
    }
}
