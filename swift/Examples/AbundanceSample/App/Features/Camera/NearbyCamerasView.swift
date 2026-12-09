import SwiftUI
import AbundanceDeviceKit

/// The way in on firmware 1.3.x, where a unit's Wi-Fi is off until a phone
/// asks for it over Bluetooth.
///
/// 1. `A4BleClient.sightings()` lists every unit in range from its status
///    advert alone, without connecting: recording, SD free space, the
///    on-device screener's flags.
/// 2. Tapping a unit asks for its camera secret once (typed or scanned; kept
///    in the Keychain by `CameraSecretStore`).
/// 3. `A4Connector` then runs the onboarding — Info read, signed
///    `ap_ensure`, Wi-Fi join, pair — and `ConnectProgressSheet` shows each
///    step.
///
/// A unit this install paired before reconnects on sight, as long as its
/// secret is saved.
struct NearbyCamerasView: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.abundanceTheme) private var theme

    @State private var sightings: [String: A4Sighting] = [:]
    @State private var scanError: String?
    @State private var scanGeneration = 0
    @State private var askSecretFor: A4Sighting?
    @State private var connecting: A4Sighting?
    @State private var triedAutoConnect = false

    var body: some View {
        AbundanceBackground {
            ScrollView {
                VStack(spacing: AbundanceSpacing.md) {
                    if sorted.isEmpty {
                        emptyState
                    } else {
                        HStack {
                            SectionHeader("Nearby A4s")
                            Spacer()
                            if scanError == nil {
                                ProgressView().controlSize(.small)
                            }
                        }
                        ForEach(sorted) { sighting in
                            Button { select(sighting) } label: {
                                SightingRow(sighting: sighting, isPaired: sighting.id8 == store.pairedID8)
                            }
                            .buttonStyle(.plain)
                            .contextMenu { secretMenu(sighting) }
                        }
                    }
                    if let scanError {
                        VStack(spacing: AbundanceSpacing.xs) {
                            Text(scanError)
                                .font(AbundanceFont.caption)
                                .foregroundStyle(theme.textDanger)
                                .multilineTextAlignment(.center)
                            Button("Scan again") { scanGeneration += 1 }
                                .buttonStyle(AbundanceQuietButtonStyle())
                        }
                    }
                    // Pairing started with -uiPairHost skips the connect sheet, so its
                    // error shows here.
                    if connecting == nil, let connectError = store.connectError {
                        Text(connectError)
                            .font(AbundanceFont.caption)
                            .foregroundStyle(theme.textDanger)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(AbundanceSpacing.lg)
            }
        }
        .navigationTitle("Nearby A4s")
        // The connector scans for its target itself; stop listing while it
        // runs so the two scans don't compete.
        .task(id: ScanKey(generation: scanGeneration, paused: connecting != nil)) {
            guard connecting == nil else { return }
            await scan()
        }
        .task {
            // Still on the paired unit's Wi-Fi (app relaunch, no reboot)?
            // Then no Bluetooth is needed at all.
            _ = await store.reconnectIfOnDeviceWiFi()
        }
        .sheet(item: $askSecretFor) { sighting in
            CameraSecretSheet(id8: sighting.id8) {
                askSecretFor = nil
                connecting = sighting
            }
        }
        .sheet(item: $connecting, onDismiss: { store.clearConnectError() }) { sighting in
            ConnectProgressSheet(
                sighting: sighting,
                onClose: {
                    connecting = nil
                    store.clearConnectError()
                },
                onChangeSecret: {
                    connecting = nil
                    Task {
                        // Let the first sheet finish dismissing.
                        try? await Task.sleep(for: .milliseconds(450))
                        askSecretFor = sighting
                    }
                }
            )
            .interactiveDismissDisabled(store.isConnecting)
        }
    }

    private struct ScanKey: Hashable {
        let generation: Int
        let paused: Bool
    }

    /// Strongest first; the paired unit always on top.
    private var sorted: [A4Sighting] {
        sightings.values.sorted { a, b in
            let pa = a.id8 == store.pairedID8, pb = b.id8 == store.pairedID8
            if pa != pb { return pa }
            return a.rssi > b.rssi
        }
    }

    private var emptyState: some View {
        VStack(spacing: AbundanceSpacing.lg) {
            RadarSearchView(found: false, searching: scanError == nil)
                .id(scanError == nil)  // a new identity restarts the ripples when scanning resumes
                .padding(.top, AbundanceSpacing.xl)
            VStack(spacing: AbundanceSpacing.xs) {
                Text(scanError == nil ? "Looking for A4s…" : "Scan stopped")
                    .font(AbundanceFont.titleLarge)
                    .foregroundStyle(theme.textPrimary)
                if scanError == nil {
                    Text("Keep Bluetooth on and stay near a powered-on A4.\nIts Wi-Fi turns on when you connect.")
                        .font(AbundanceFont.bodyMedium)
                        .foregroundStyle(theme.textTertiary)
                        .multilineTextAlignment(.center)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder private func secretMenu(_ sighting: A4Sighting) -> some View {
        Button {
            askSecretFor = sighting
        } label: {
            Label(CameraSecretStore.hasSecret(forID8: sighting.id8) ? "Change camera secret" : "Enter camera secret",
                  systemImage: "key")
        }
        if CameraSecretStore.hasSecret(forID8: sighting.id8) {
            Button(role: .destructive) {
                CameraSecretStore.remove(forID8: sighting.id8)
            } label: {
                Label("Forget camera secret", systemImage: "trash")
            }
        }
    }

    private func select(_ sighting: A4Sighting) {
        guard !store.isConnecting else { return }
        if CameraSecretStore.hasSecret(forID8: sighting.id8) {
            connecting = sighting
        } else {
            askSecretFor = sighting
        }
    }

    /// Adverts arrive several times a second per unit. Keep the latest per
    /// `id8`, carrying the advert over when only a scan response (local name,
    /// no manufacturer data) was heard, and drop units unheard for 15 s.
    private func scan() async {
        scanError = nil
        do {
            for try await sighting in store.ble.sightings() {
                var merged = sighting
                if sighting.advert == nil, let previous = sightings[sighting.id8], let advert = previous.advert {
                    merged = A4Sighting(
                        peripheralID: sighting.peripheralID,
                        id8: sighting.id8,
                        advert: advert,
                        localName: sighting.localName ?? previous.localName,
                        rssi: sighting.rssi,
                        seenAt: sighting.seenAt
                    )
                }
                sightings[sighting.id8] = merged
                let cutoff = Date().addingTimeInterval(-15)
                sightings = sightings.filter { $0.value.seenAt >= cutoff }

                if !triedAutoConnect, connecting == nil, askSecretFor == nil,
                   merged.id8 == store.pairedID8,
                   CameraSecretStore.hasSecret(forID8: merged.id8) {
                    triedAutoConnect = true
                    connecting = merged
                }
            }
        } catch is CancellationError {
        } catch let error as A4BleError {
            if case .bluetoothUnavailable(let reason) = error {
                scanError = "\(reason) If Bluetooth is off or not allowed for this app, change that in Settings."
            } else {
                scanError = String(describing: error)
            }
        } catch {
            scanError = error.localizedDescription
        }
    }
}

// MARK: - One unit, from its advert

/// Everything the status advert says, without connecting.
private struct SightingRow: View {
    @Environment(\.abundanceTheme) private var theme
    let sighting: A4Sighting
    let isPaired: Bool

    var body: some View {
        AbundanceCard {
            VStack(alignment: .leading, spacing: AbundanceSpacing.xs) {
                HStack(spacing: AbundanceSpacing.xs) {
                    Text("A4 \(sighting.id8.uppercased())")
                        .font(AbundanceFont.titleSmall)
                        .foregroundStyle(theme.textPrimary)
                    if isPaired {
                        chip("Paired", color: theme.textAccentOcean)
                    }
                    Spacer()
                    Image(systemName: "cellularbars", variableValue: signalLevel)
                        .foregroundStyle(theme.textTertiary)
                    Text("\(sighting.rssi) dBm")
                        .font(AbundanceFont.label)
                        .foregroundStyle(theme.textTertiary)
                        .monospacedDigit()
                }
                Text(summary)
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
                if let advert = sighting.advert {
                    flagChips(advert)
                    if let screener = screenerLine(advert) {
                        Text(screener)
                            .font(AbundanceFont.caption)
                            .foregroundStyle(advert.screener?.isEmpty == false ? theme.textWarning : theme.textTertiary)
                    }
                    if let firmware = advert.firmware, FirmwareVersion(firmware) < FirmwareVersion("1.3.0") {
                        Text("Firmware \(firmware) isn't supported by this app; update it with an update card.")
                            .font(AbundanceFont.caption)
                            .foregroundStyle(theme.textDanger)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var summary: String {
        guard let advert = sighting.advert else { return sighting.ssid }
        var parts: [String] = []
        if let firmware = advert.firmware { parts.append("v\(firmware)") }
        parts.append("\(advert.sdFreeGB) GB free")
        if let minutes = advert.minutesSinceClockAnchor {
            parts.append("clock anchored \(minutes) min ago")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func flagChips(_ advert: A4Advert) -> some View {
        let flags = advert.flags
        HStack(spacing: AbundanceSpacing.xxs) {
            if flags.contains(.recording) {
                chip(advert.recordingMinutes.map { "Recording \($0) min" } ?? "Recording", color: theme.textDanger)
            } else {
                chip("Idle", color: theme.textTertiary)
            }
            if !flags.contains(.cameraReady) {
                chip("Camera module not ready", color: theme.textWarning)
            }
            if flags.contains(.accessPointUp) {
                chip("Wi-Fi on", color: theme.textAccentOcean)
            }
            if flags.contains(.recorderHalted) {
                chip("Recorder halted", color: theme.textDanger)
            }
            if flags.contains(.stopReport) {
                chip("Stopped on its own", color: theme.textWarning)
            }
            if flags.contains(.bleRecovering) {
                chip("Bluetooth recovering", color: theme.textWarning)
            }
        }
    }

    /// The screener's verdict on the last 30 s of footage: only meaningful
    /// while recording (the advert carries no screener byte otherwise).
    private func screenerLine(_ advert: A4Advert) -> String? {
        guard let issues = advert.screener else { return nil }
        var parts: [String] = []
        if issues.isEmpty {
            parts.append("Screener: no problems")
        } else {
            let names = A4ScreenerIssues.worstFirst.filter { issues.contains($0) }.map(Self.name)
            var line = "Screener: " + names.joined(separator: ", ")
            if let since = advert.problemStart(heardAt: sighting.seenAt) {
                line += " since " + since.formatted(date: .omitted, time: .shortened)
            }
            parts.append(line)
        }
        if let hands = advert.handsInViewPercent {
            parts.append("hands in view \(hands)%")
        }
        if advert.flags.contains(.screenerWarning) {
            parts.append("flagged twice in a row")
        }
        return parts.joined(separator: " · ")
    }

    private static func name(_ issue: A4ScreenerIssues) -> String {
        switch issue {
        case .setDown: "set down"
        case .pictureStill: "picture still"
        case .lensCovered: "lens covered"
        case .tooDark: "too dark"
        case .blurred: "blurred"
        case .noHands: "no hands"
        default: "unknown"
        }
    }

    /// Bluetooth signal bars from RSSI: full at -55 dBm, empty at -95.
    private var signalLevel: Double {
        min(max(Double(sighting.rssi + 95) / 40, 0), 1)
    }

    private func chip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(AbundanceFont.label)
            .foregroundStyle(color)
            .padding(.horizontal, AbundanceSpacing.xs)
            .padding(.vertical, 2)
            .background(color.opacity(0.12), in: Capsule())
    }
}

// MARK: - Onboarding progress

/// Shows `A4Connector`'s steps as a checklist while `DeviceStore.connect`
/// runs, and what to do when one fails.
struct ConnectProgressSheet: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.abundanceTheme) private var theme

    let sighting: A4Sighting
    let onClose: () -> Void
    let onChangeSecret: () -> Void

    @State private var furthest: A4ConnectStep.Stage = .scanning
    @State private var failure: String?
    @State private var attempt = 0

    private let stages = A4ConnectStep.Stage.allCases.filter { $0 != .connected }

    var body: some View {
        VStack(alignment: .leading, spacing: AbundanceSpacing.lg) {
            Text("Connecting to A4 \(sighting.id8.uppercased())")
                .font(AbundanceFont.titleMedium)
                .foregroundStyle(theme.textPrimary)
            VStack(alignment: .leading, spacing: AbundanceSpacing.sm) {
                ForEach(stages, id: \.self) { stage in
                    stageRow(stage)
                }
            }
            if let failure {
                Text(failure)
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textDanger)
            }
            Spacer(minLength: 0)
            buttons
        }
        .padding(AbundanceSpacing.lg)
        .presentationDetents([.medium, .large])
        .presentationBackground(theme.surfaceDefault)
        .task(id: attempt) { await run() }
        .onChange(of: store.connectStep) { _, step in
            if let stage = step?.stage, stage > furthest { furthest = stage }
        }
    }

    private func stageRow(_ stage: A4ConnectStep.Stage) -> some View {
        let done = stage < furthest
        let current = stage == furthest
        return HStack(alignment: .top, spacing: AbundanceSpacing.sm) {
            Group {
                if done {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(theme.textAccentOcean)
                } else if current && failure != nil {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(theme.textDanger)
                } else if current {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "circle").foregroundStyle(theme.textTertiary)
                }
            }
            .frame(width: 20, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(stage.title)
                    .font(AbundanceFont.body)
                    .foregroundStyle(done || current ? theme.textPrimary : theme.textTertiary)
                if current, failure == nil, let detail = store.connectStep?.detail {
                    Text(detail)
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textTertiary)
                }
            }
        }
    }

    @ViewBuilder private var buttons: some View {
        if failure != nil {
            VStack(spacing: AbundanceSpacing.sm) {
                Button("Try again") { attempt += 1 }
                    .buttonStyle(AbundancePrimaryButtonStyle())
                HStack {
                    Button("Change camera secret") { onChangeSecret() }
                    Spacer()
                    Button("Close") { onClose() }
                }
                .buttonStyle(AbundanceQuietButtonStyle())
            }
        } else {
            Button("Cancel") {
                store.cancelConnect()
                onClose()
            }
            .buttonStyle(AbundanceQuietButtonStyle())
            .frame(maxWidth: .infinity)
        }
    }

    private func run() async {
        failure = nil
        furthest = .scanning
        if await store.connect(to: sighting) {
            onClose()
        } else if !Task.isCancelled {
            failure = store.connectError ?? "Connecting was cancelled."
        }
    }
}
