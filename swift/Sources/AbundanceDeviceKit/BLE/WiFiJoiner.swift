import Foundation
#if canImport(NetworkExtension) && os(iOS)
import NetworkExtension
#endif
#if canImport(CoreWLAN) && os(macOS)
import CoreWLAN
#endif

/// Credentials for an A4's SoftAP, as `ap_ensure` returns them. The
/// passphrase is a per-boot session password: it changes when the unit
/// reboots, so don't persist it. `description` redacts it.
public struct A4WiFiCredentials: Sendable, Equatable, CustomStringConvertible {
    /// `SAI4-<8 hex of the device id>`.
    public let ssid: String
    /// 20 characters `[A-Za-z0-9]`.
    public let passphrase: String
    /// Informational only: do not pin it when joining.
    public let bssid: String?
    public let channel: Int?

    public init(ssid: String, passphrase: String, bssid: String? = nil, channel: Int? = nil) {
        self.ssid = ssid
        self.passphrase = passphrase
        self.bssid = bssid
        self.channel = channel
    }

    public var description: String { "A4WiFiCredentials(ssid: \(ssid), passphrase: <redacted>)" }
}

public enum WiFiJoinError: Error, Sendable, Equatable {
    /// No joiner works on this platform; join manually.
    case unsupportedPlatform
    /// The user cancelled the system join prompt. Not retried.
    case userDenied
    case joinFailed(String)
}

@available(*, deprecated, renamed: "WiFiJoinError")
public typealias DeviceWiFiError = WiFiJoinError

/// Puts this phone or computer on an A4's SoftAP. `A4Connector` calls it
/// after `ap_ensure` and retries it (the A4's Wi-Fi and Bluetooth share one
/// radio, and the first association right after the BLE link closes is
/// sometimes rejected), probing `GET /v1/health` after each attempt, so an
/// implementation need not verify the association itself.
public protocol WiFiJoiner: Sendable {
    func join(_ credentials: A4WiFiCredentials) async throws
}

/// Asks the app to join the network itself (show the SSID and password, or
/// open Settings) and resumes when `prompt` returns. Works everywhere; the
/// fallback on macOS and in apps without the Hotspot entitlement.
public struct ManualWiFiJoiner: WiFiJoiner {
    private let prompt: @Sendable (A4WiFiCredentials) async throws -> Void

    public init(prompt: @escaping @Sendable (A4WiFiCredentials) async throws -> Void) {
        self.prompt = prompt
    }

    public func join(_ credentials: A4WiFiCredentials) async throws {
        try await prompt(credentials)
    }
}

#if canImport(NetworkExtension) && os(iOS)
/// Joins with `NEHotspotConfiguration`. iOS asks the user to confirm on
/// each join, because the configuration is removed and added again every
/// time.
///
/// Requires the **Hotspot Configuration** capability: the
/// `com.apple.developer.networking.HotspotConfiguration` entitlement set to
/// `true` in the app's entitlements file (enable it on the App ID too). The
/// app must be in the foreground. The SSID is matched exactly and the BSSID
/// is never pinned.
public struct HotspotWiFiJoiner: WiFiJoiner {
    /// `false` (default) keeps the phone on the A4's Wi-Fi while the app is
    /// in the background (a recording outlives the screen). `true` lets iOS
    /// drop the network once the app leaves the foreground. Either way the
    /// configuration from an earlier boot is removed before each join, since
    /// the session password changes every boot.
    public var joinOnce: Bool

    public init(joinOnce: Bool = false) {
        self.joinOnce = joinOnce
    }

    public func join(_ credentials: A4WiFiCredentials) async throws {
        // A configuration left from an earlier boot carries a dead password.
        NEHotspotConfigurationManager.shared.removeConfiguration(forSSID: credentials.ssid)
        let config = NEHotspotConfiguration(ssid: credentials.ssid, passphrase: credentials.passphrase, isWEP: false)
        config.joinOnce = joinOnce
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            NEHotspotConfigurationManager.shared.apply(config) { error in
                guard let error else {
                    continuation.resume()
                    return
                }
                let ns = error as NSError
                guard ns.domain == NEHotspotConfigurationErrorDomain,
                      let code = NEHotspotConfigurationError(rawValue: ns.code) else {
                    continuation.resume(throwing: WiFiJoinError.joinFailed(ns.localizedDescription))
                    return
                }
                switch code {
                case .alreadyAssociated:
                    continuation.resume()
                case .userDenied:
                    continuation.resume(throwing: WiFiJoinError.userDenied)
                case .applicationIsNotInForeground:
                    continuation.resume(throwing: WiFiJoinError.joinFailed("Bring the app to the foreground and try again."))
                case .systemConfiguration:
                    continuation.resume(throwing: WiFiJoinError.joinFailed("This network is managed by iOS Settings; forget it there first."))
                default:
                    continuation.resume(throwing: WiFiJoinError.joinFailed("Couldn't join \(credentials.ssid) (\(ns.localizedDescription))."))
                }
            }
        }
    }
}
#endif

#if canImport(CoreWLAN) && os(macOS)
/// Joins with CoreWLAN on macOS. Scanning for an SSID needs Location
/// Services permission for the app on macOS 14+ (add
/// `NSLocationWhenInUseUsageDescription` and request authorization first);
/// without it the network is not found and the join fails, so fall back to
/// `ManualWiFiJoiner`. Not available to sandboxed App Store apps without the
/// `com.apple.security.network.client` entitlement plus location access.
public struct CoreWLANWiFiJoiner: WiFiJoiner {
    public init() {}

    public func join(_ credentials: A4WiFiCredentials) async throws {
        try await Task.detached(priority: .userInitiated) {
            guard let interface = CWWiFiClient.shared().interface() else {
                throw WiFiJoinError.joinFailed("No Wi-Fi interface.")
            }
            if interface.ssid() == credentials.ssid { return }
            let networks: Set<CWNetwork>
            do {
                networks = try interface.scanForNetworks(withName: credentials.ssid)
            } catch {
                throw WiFiJoinError.joinFailed("Scan failed: \(error.localizedDescription)")
            }
            guard let network = networks.first(where: { $0.ssid == credentials.ssid }) else {
                throw WiFiJoinError.joinFailed("\(credentials.ssid) not in range (or Location access not granted).")
            }
            do {
                try interface.associate(to: network, password: credentials.passphrase)
            } catch {
                throw WiFiJoinError.joinFailed(error.localizedDescription)
            }
        }.value
    }
}
#endif

/// The platform's default joiner: `HotspotWiFiJoiner` on iOS,
/// `CoreWLANWiFiJoiner` on macOS, otherwise one that throws
/// `unsupportedPlatform`.
public func defaultWiFiJoiner() -> any WiFiJoiner {
    #if canImport(NetworkExtension) && os(iOS)
    return HotspotWiFiJoiner()
    #elseif canImport(CoreWLAN) && os(macOS)
    return CoreWLANWiFiJoiner()
    #else
    return ManualWiFiJoiner { _ in throw WiFiJoinError.unsupportedPlatform }
    #endif
}
