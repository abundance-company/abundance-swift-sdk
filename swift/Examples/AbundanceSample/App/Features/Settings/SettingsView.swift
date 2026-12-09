import SwiftUI
import AbundanceDeviceKit

/// Settings: the SDK context this sample runs on, the paired camera, and the
/// camera's own controls (capture settings, footage screener, firmware).
struct SettingsView: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.abundanceTheme) private var theme
    @State private var confirmUnpair = false
    @State private var showUpdates = false

    var body: some View {
        AbundanceBackground {
            ScrollView {
                VStack(spacing: AbundanceSpacing.md) {
                    sdkCard
                    if store.isPaired {
                        cameraCard
                        controlsCard
                    }
                    Text(versionLine)
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textTertiary)
                        .padding(.top, AbundanceSpacing.sm)
                }
                .padding(AbundanceSpacing.lg)
            }
        }
        .navigationDestination(isPresented: $showUpdates) { FirmwareUpdateView() }
        #if DEBUG
        // `-uiOpenUpdates` pushes the update screen once paired, so simulator
        // smoke tests can screenshot it without tapping.
        .task(id: store.isPaired) {
            guard store.isPaired else { return }
            if ProcessInfo.processInfo.arguments.contains("-uiOpenUpdates") { showUpdates = true }
        }
        #endif
        .navigationTitle("Settings")
    }

    private var sdkCard: some View {
        AbundanceCard {
            VStack(alignment: .leading, spacing: AbundanceSpacing.xs) {
                SectionHeader("SDK")
                Text("AbundanceDeviceKit")
                    .font(AbundanceFont.titleSmall)
                    .foregroundStyle(theme.textPrimary)
                Text(store.device.map { "Firmware " + $0.firmwareBuild.description } ?? "No A4 connected")
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The camera's own controls. Each needs a live connection.
    private var controlsCard: some View {
        AbundanceCard {
            VStack(alignment: .leading, spacing: AbundanceSpacing.sm) {
                SectionHeader("A4 controls")
                link("Capture settings", systemImage: "slider.horizontal.3") { CaptureSettingsView() }
                link("Footage screener", systemImage: "eye") { ScreenerMomentsView() }
                link("Firmware update", systemImage: "arrow.down.circle") { FirmwareUpdateView() }
                if !store.isConnected {
                    Text("Reconnect to the A4 to use these.")
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textTertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func link<Destination: View>(
        _ title: String,
        systemImage: String,
        @ViewBuilder destination: @escaping () -> Destination
    ) -> some View {
        NavigationLink {
            destination()
        } label: {
            HStack(spacing: AbundanceSpacing.xs) {
                Image(systemName: systemImage)
                    .frame(width: 20)
                Text(title)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
            }
        }
        .font(AbundanceFont.label)
        .foregroundStyle(store.isConnected ? theme.textAccentOcean : theme.textTertiary)
        .disabled(!store.isConnected)
    }

    private var cameraCard: some View {
        AbundanceCard {
            VStack(alignment: .leading, spacing: AbundanceSpacing.xs) {
                SectionHeader("A4")
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Abundance \(String(store.device?.deviceID.prefix(8) ?? ""))")
                            .font(AbundanceFont.titleSmall)
                            .foregroundStyle(theme.textPrimary)
                        Text(cameraDetail)
                            .font(AbundanceFont.caption)
                            .foregroundStyle(theme.textTertiary)
                    }
                    Spacer()
                    Image(systemName: "video.fill")
                        .foregroundStyle(theme.textAccentOcean)
                }
                HStack {
                    NavigationLink {
                        DeviceDetailsView()
                    } label: {
                        HStack(spacing: AbundanceSpacing.xxs) {
                            Text("A4 details")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                    }
                    .foregroundStyle(theme.textAccentOcean)
                    Spacer()
                    Button("Unpair A4") { confirmUnpair = true }
                        .foregroundStyle(theme.textDanger)
                }
                .font(AbundanceFont.label)
                .padding(.top, AbundanceSpacing.xxs)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .confirmationDialog(
            "Unpair this A4?",
            isPresented: $confirmUnpair,
            titleVisibility: .visible
        ) {
            Button("Unpair", role: .destructive) { store.unpair() }
        } message: {
            Text("Recordings saved on this iPhone stay, and so does the camera secret. To pair again, pick the A4 under Nearby A4s.")
        }
    }

    /// Storage headline when the camera is reachable, else the pairing note.
    /// Two 5 Mbps H.265 eyes plus AAC audio come to about 1.3 MB/s at the
    /// default bitrate.
    private var cameraDetail: String {
        guard store.isConnected,
              let volume = store.snapshot?.storage?.volumes?.first(where: { $0.mounted == true }),
              let free = volume.freeBytes else {
            return "Not connected"
        }
        let gb = Double(free) / 1_000_000_000
        let hours = Double(free) / 1_300_000 / 3600
        if hours >= 1 {
            return String(format: "%.0f GB free · ≈%.0f h of recording", gb, hours)
        }
        return String(format: "%.1f GB free", gb)
    }

    private var versionLine: String {
        let short = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        return "Abundance Sample · v\(short) (\(build))"
    }
}
