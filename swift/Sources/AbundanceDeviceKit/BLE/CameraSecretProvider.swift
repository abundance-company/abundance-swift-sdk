import Foundation

/// Supplies a unit's **camera secret**, the per-device key that signs
/// Bluetooth commands and seals the session Wi-Fi password. The SDK ships no
/// secret catalog: your app looks the secret up (your own backend, a
/// provisioning file, the Keychain) and hands it over here.
///
/// Called once per BLE call, after the Info read has told the SDK the full
/// device id, while the GATT link is open. The device drops an idle link
/// after about 20 s and a nonce expires after 2 minutes, so answer quickly:
/// fetch ahead of time and cache rather than making a slow network call.
///
/// The secret is used only in memory (HMAC key material); the SDK never
/// stores or logs it.
public protocol CameraSecretProvider: Sendable {
    /// The camera secret for `deviceID` (the full device UUID from Info).
    /// Throw when you have none; the call fails with
    /// `A4BleError.secretUnavailable`.
    func cameraSecret(forDeviceID deviceID: String) async throws -> String
}

/// A `CameraSecretProvider` backed by a closure.
public struct CameraSecretLookup: CameraSecretProvider {
    private let lookup: @Sendable (String) async throws -> String

    public init(_ lookup: @escaping @Sendable (_ deviceID: String) async throws -> String) {
        self.lookup = lookup
    }

    public func cameraSecret(forDeviceID deviceID: String) async throws -> String {
        try await lookup(deviceID)
    }
}
