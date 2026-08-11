import SwiftUI
import AbundanceDeviceKit

@main
struct AbundanceSampleApp: App {
    @State private var env = AppEnvironment()

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environment(env.device)
                .environment(env.library)
                .abundanceTheme(.dark)
                .preferredColorScheme(.dark)
        }
    }
}

/// Composition root: the device store (everything `AbundanceDeviceKit`) and
/// the phone-side library, wired so every offloaded segment shows up in the
/// library as soon as it lands.
@MainActor
@Observable
final class AppEnvironment {
    let device: DeviceStore
    let library: LocalLibraryStore

    init() {
        self.device = DeviceStore()
        self.library = LocalLibraryStore()

        let library = library
        device.downloads.onSaved = { library.refresh() }

        // Launch-time fleet check: runs on the internet against the last
        // recorded pairing, so it needs no camera connection. Skipped when
        // fleet access is not configured.
        if let fleet = Self.fleetClient() {
            let device = device
            Task { await device.checkCloudUpdate(using: fleet) }
        }
    }

    /// Fleet access is opt-in: both Info.plist keys must be non-empty. The
    /// sample ships FleetAPIToken empty, which disables the feature.
    private static func fleetClient() -> AbundanceFleetClient? {
        guard let rawURL = Bundle.main.object(forInfoDictionaryKey: "FleetAPIBaseURL") as? String,
              !rawURL.isEmpty,
              let baseURL = URL(string: rawURL),
              let token = Bundle.main.object(forInfoDictionaryKey: "FleetAPIToken") as? String,
              !token.isEmpty
        else { return nil }
        return AbundanceFleetClient(baseURL: baseURL, token: token)
    }
}
