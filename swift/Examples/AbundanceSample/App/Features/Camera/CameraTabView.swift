import SwiftUI
import UIKit
import AbundanceDeviceKit

/// Camera tab: the nearby-cameras list (Bluetooth scan, then onboarding)
/// when no device is connected, else the live camera screen.
struct CameraTabView: View {
    @Environment(DeviceStore.self) private var store

    var body: some View {
        Group {
            if store.isPaired {
                CameraView()
            } else {
                NearbyCamerasView()
            }
        }
    }
}

// MARK: - Camera (paired)

/// The live camera screen, GoPro-style: the viewfinder is the hero in the
/// middle, the elapsed-time readout floats large above it, and one big record
/// control sits at the bottom. Text appears only when something needs
/// explaining; device details live in Settings.
struct CameraView: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.abundanceTheme) private var theme
    @State private var previewModel: PreviewModel?

    var body: some View {
        AbundanceBackground {
            VStack(spacing: AbundanceSpacing.lg) {
                statusRow
                Spacer(minLength: 0)
                timerReadout
                if let previewModel {
                    LivePreviewView(model: previewModel, store: store)
                }
                if store.recordPhase == .recording, let line = sessionLine {
                    Text(line)
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textTertiary)
                }
                if let interruption = store.interruption {
                    interruptionBanner(interruption)
                }
                if let issue {
                    issueBanner(issue)
                }
                if let note = store.note {
                    Text(note)
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textWarning)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, AbundanceSpacing.md)
                }
                Spacer(minLength: 0)
                recordControl
            }
            .padding(AbundanceSpacing.lg)
            .animation(.easeInOut(duration: 0.25), value: store.recordPhase)
        }
        .navigationTitle("A4")
        .toolbar(.hidden, for: .navigationBar)
        .onAppear {
            if previewModel == nil {
                let store = store
                previewModel = PreviewModel { store.device?.preview }
            }
        }
        .onChange(of: store.interruption) { old, new in
            // The split just happened on the device: the operator is filming,
            // not watching the phone — buzz so they look down.
            if new != nil, new != old {
                UINotificationFeedbackGenerator().notificationOccurred(.error)
            }
        }
    }

    // MARK: top chrome

    /// Slim glass chips: the screener's flagged moments on the left, free
    /// space on the right. Everything else about the device lives in
    /// Settings.
    private var statusRow: some View {
        HStack {
            NavigationLink {
                ScreenerMomentsView()
            } label: {
                Label("Screener", systemImage: "eye")
                    .font(AbundanceFont.label)
                    .foregroundStyle(theme.textTertiary)
                    .padding(.horizontal, AbundanceSpacing.sm)
                    .padding(.vertical, AbundanceSpacing.xs)
                    .abundanceGlassCapsule()
            }
            .disabled(!store.isConnected)
            Spacer()
            if let free = freeSpaceLine {
                Text(free)
                    .font(AbundanceFont.label)
                    .foregroundStyle(theme.textTertiary)
                    .padding(.horizontal, AbundanceSpacing.sm)
                    .padding(.vertical, AbundanceSpacing.xs)
                    .abundanceGlassCapsule()
            }
        }
    }

    private var freeSpaceLine: String? {
        guard let volume = store.snapshot?.storage?.volumes?.first(where: { $0.mounted == true }),
              let free = volume.freeBytes else { return nil }
        return ByteCountFormatter.string(fromByteCount: free, countStyle: .file) + " free"
    }

    /// The big elapsed-time readout above the viewfinder while a take runs.
    @ViewBuilder private var timerReadout: some View {
        if store.recordPhase == .recording, let since = store.recordingSince {
            RecordingTimerText(since: since)
                .font(.system(size: 44, weight: .semibold, design: .rounded))
                .foregroundStyle(theme.textPrimary)
                .transition(.opacity)
        }
    }

    // MARK: recording interrupted (loud, sticky)

    private func interruptionBanner(_ interruption: DeviceStore.RecordingInterruption) -> some View {
        HStack(alignment: .top, spacing: AbundanceSpacing.sm) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.textDanger)
                .frame(width: 36, height: 36)
                .background(theme.bgAccentSubtle, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(interruption.restarts > 1
                     ? "Recording interrupted \(interruption.restarts)×"
                     : "Recording interrupted")
                    .font(AbundanceFont.body)
                    .foregroundStyle(theme.textDanger)
                Text("The A4 restarted the recording. The footage is now split, and the part before the interruption cannot get UTC timestamps.")
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textPrimary)
                Text(interruption.message)
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer(minLength: 0)
            Button {
                store.dismissInterruption()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(theme.textTertiary)
            }
            .buttonStyle(.plain)
        }
        .padding(AbundanceSpacing.sm)
        .abundanceGlass(cornerRadius: AbundanceRadius.lg)
        .overlay(
            RoundedRectangle(cornerRadius: AbundanceRadius.lg, style: .continuous)
                .strokeBorder(theme.textDanger.opacity(0.5), lineWidth: 1)
        )
    }

    // MARK: device issues

    /// The one condition currently blocking recording, worst first. The device
    /// reports these in every snapshot; the app's job is to say them plainly.
    private enum Issue {
        /// The event stream is down: usually the A4 rebooted (Wi-Fi is
        /// off again and the password changed) or the phone left its
        /// network. The way back is the Bluetooth onboarding.
        case unreachable
        /// The SDK supports firmware 1.3.x only.
        case unsupportedFirmware(String)
        /// The boot that applied an update refuses to record until the
        /// A4 reboots once more.
        case rebootRequired(installed: String?)
        case noCamera
        case noSD
        /// The mounted card is FAT32; the device refuses to record onto it.
        case unsupportedCard(String)
        /// The storage watchdog or the start check parked the recorder; it
        /// clears on the next start.
        case storageParked(String)
        case recordingError(String)
    }

    private var issue: Issue? {
        guard store.isConnected else { return .unreachable }
        if store.firmwareUnsupported { return .unsupportedFirmware(store.device?.firmwareVersion ?? "?") }
        if store.rebootRequired { return .rebootRequired(installed: store.snapshot?.update?.installedVersion) }
        if store.snapshot?.cameraState == .absent { return .noCamera }
        if sdMissing { return .noSD }
        if let snap = store.snapshot, !snap.cardFilesystemSupported {
            return .unsupportedCard(snap.cardFilesystem ?? "FAT32")
        }
        if store.storageParked {
            return .storageParked(store.snapshot?.recording?.errorMsg ?? "The A4 is out of recording space.")
        }
        if store.snapshot?.recordingState == .error {
            return .recordingError(store.snapshot?.recording?.errorMsg ?? "The A4 reported a recording error.")
        }
        return nil
    }

    /// True when the device reports its storage but no mounted volume — the
    /// recorder can start yet will sit waiting for a card forever.
    private var sdMissing: Bool {
        guard let volumes = store.snapshot?.storage?.volumes else { return false }
        return !volumes.contains { $0.mounted == true }
    }

    private func issueBanner(_ issue: Issue) -> some View {
        let (icon, title, detail): (String, String, String) = {
            switch issue {
            case .unreachable:
                if let refusal = store.tokenRefusal {
                    return ("lock.slash", "The A4 refused this app's token",
                            store.isConnecting
                                ? (store.connectStep?.stage.title ?? "Pairing again…")
                                : (store.connectError ?? "\(refusal) Pair again over Bluetooth."))
                }
                return ("wifi.exclamationmark", "A4 isn't reachable",
                        store.isConnecting
                            ? (store.connectStep?.stage.title ?? "Reconnecting…")
                            : (store.connectError ?? "If the A4 rebooted, its Wi-Fi is off again. Reconnect over Bluetooth."))
            case .unsupportedFirmware(let version):
                return ("exclamationmark.triangle.fill", "Firmware \(version) isn't supported",
                        "This app needs A4 firmware 1.3 or later. Update the A4 with an update card.")
            case .rebootRequired(let installed):
                return ("arrow.triangle.2.circlepath", "Reboot to finish the update",
                        "Firmware \(installed ?? "update") is installed, but the A4 is still running parts of the old version. It won't record until you reboot it once.")
            case .noCamera:
                return ("video.slash.fill", "Camera module isn't connected",
                        "Plug the camera module into the A4.")
            case .noSD:
                return ("sdcard", "SD card isn't inserted",
                        "Insert an SD card into the A4 to record.")
            case .unsupportedCard(let filesystem):
                return ("sdcard", "SD card format isn't supported",
                        "The card is \(filesystem), which caps files at 4 GB. Reformat it as exFAT or use another card.")
            case .storageParked(let message):
                return ("externaldrive.badge.exclamationmark", "Out of recording space", message)
            case .recordingError(let message):
                return ("exclamationmark.triangle.fill", "Recording error", message)
            }
        }()
        let offersReboot: Bool = { if case .rebootRequired = issue { return true } else { return false } }()
        let offersReconnect: Bool = { if case .unreachable = issue { return true } else { return false } }()
        return HStack(alignment: .top, spacing: AbundanceSpacing.sm) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(theme.iconWarning)
                .frame(width: 36, height: 36)
                .background(theme.bgAccentSubtle, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(AbundanceFont.body)
                    .foregroundStyle(theme.textPrimary)
                Text(detail)
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
                if offersReboot {
                    // `maintenance.reboot()` answers before the reboot fires;
                    // the A4 comes back with Wi-Fi off, so reconnect over
                    // Bluetooth afterwards.
                    Button("Reboot A4") { Task { await store.reboot() } }
                        .font(AbundanceFont.label)
                        .foregroundStyle(theme.textAccentOcean)
                        .padding(.top, AbundanceSpacing.xxs)
                }
                if offersReconnect && !store.isConnecting {
                    // The same BLE onboarding as the first time, targeted at
                    // the paired A4 and reusing its stored token. If the A4
                    // refuses that token, the store pairs again.
                    Button(store.tokenRefused ? "Pair again over Bluetooth" : "Reconnect over Bluetooth") {
                        Task { await store.reconnectOverBluetooth() }
                    }
                        .font(AbundanceFont.label)
                        .foregroundStyle(theme.textAccentOcean)
                        .padding(.top, AbundanceSpacing.xxs)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(AbundanceSpacing.sm)
        .abundanceGlass(cornerRadius: AbundanceRadius.lg)
    }

    // MARK: record control

    private var recordControl: some View {
        let phase = store.recordPhase
        let active = (phase == .recording || phase == .starting || phase == .stopping)
        return VStack(spacing: AbundanceSpacing.sm) {
            Button {
                Task {
                    if active { await store.stop() } else { await store.start() }
                }
            } label: {
                RecordButtonShape(recording: active)
            }
            .buttonStyle(.plain)
            .disabled(recordDisabled(phase))
            .opacity(recordDisabled(phase) ? 0.4 : 1)
            if let reason = hint(phase) {
                Text(reason)
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// "s000058 · 3 segments" (+ restart count when the take has split) so the
    /// operator can see exactly which session is being written.
    private var sessionLine: String? {
        guard let recording = store.snapshot?.recording,
              let session = recording.sessionId, !session.isEmpty else { return nil }
        var parts = [String(session.prefix(7))]
        if let segments = recording.segmentsOnDisk {
            parts.append("\(segments) segment\(segments == 1 ? "" : "s")")
        }
        if let restarts = recording.gstRestarts, restarts > 0 {
            parts.append("\(restarts) restart\(restarts == 1 ? "" : "s")")
        }
        return parts.joined(separator: " · ")
    }

    private func recordDisabled(_ phase: DeviceStore.RecordPhase) -> Bool {
        guard store.isConnected else { return true }
        if phase == .recording { return false } // nothing may ever prevent stopping
        guard !sdMissing, store.snapshot?.cardFilesystemSupported != false else { return true }
        // The device would answer 412 reboot_required; the banner says why.
        if store.rebootRequired, phase != .recording { return true }
        switch phase {
        case .starting, .stopping: return true
        case .idle, .error, .unknown:
            return store.snapshot?.cameraState != .ready
        case .recording:
            return false // nothing may ever prevent stopping
        }
    }

    /// Only the transient states — everything else is the issue banner's job.
    private func hint(_ phase: DeviceStore.RecordPhase) -> String? {
        switch phase {
        case .starting: return "Starting…"
        case .stopping: return "Stopping…"
        default: return nil
        }
    }
}

/// Camera-app idiom: red circle to start, red square to stop, with a slow
/// pulse ring while a take is running.
private struct RecordButtonShape: View {
    @Environment(\.abundanceTheme) private var theme
    let recording: Bool
    @State private var pulsing = false

    var body: some View {
        ZStack {
            if recording {
                Circle()
                    .stroke(theme.bgRecord.opacity(pulsing ? 0 : 0.5), lineWidth: 2)
                    .frame(width: 78, height: 78)
                    .scaleEffect(pulsing ? 1.35 : 1)
                    .animation(.easeOut(duration: 1.4).repeatForever(autoreverses: false), value: pulsing)
                    .onAppear { pulsing = true }
                    .onDisappear { pulsing = false }
            }
            Circle()
                .strokeBorder(theme.textPrimary.opacity(0.9), lineWidth: 4)
                .frame(width: 78, height: 78)
            if recording {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(theme.bgRecord)
                    .frame(width: 32, height: 32)
            } else {
                Circle()
                    .fill(theme.bgRecord)
                    .frame(width: 62, height: 62)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: recording)
    }
}
