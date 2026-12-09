import SwiftUI
import AbundanceDeviceKit

/// Device-wide capture settings: `device.settings.current()` to read (with
/// the ranges this firmware accepts) and `update(_:)` with a patch of only
/// the fields that changed. The device refuses changes while recording
/// (`.recordingActive`). Bitrate applies at the next recording; anti-flicker
/// and PWM mitigation at the next pipeline start.
struct CaptureSettingsView: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.abundanceTheme) private var theme

    @State private var settings: DeviceSettings?
    @State private var antiFlickerHz = 60
    @State private var bitrate = 5
    @State private var pwm = false
    @State private var isSaving = false
    @State private var message: String?

    var body: some View {
        AbundanceBackground {
            ScrollView {
                VStack(spacing: AbundanceSpacing.md) {
                    if let settings {
                        form(settings)
                    } else if message == nil {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, AbundanceSpacing.xl)
                    }
                    if let message {
                        Text(message)
                            .font(AbundanceFont.caption)
                            .foregroundStyle(theme.textWarning)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(AbundanceSpacing.lg)
            }
        }
        .navigationTitle("Capture settings")
        .task { await load() }
        .refreshable { await load() }
    }

    private func form(_ current: DeviceSettings) -> some View {
        let accepted = current.accepted
        let bitrateRange = accepted.map { Int($0.videoBitrateMbps.min)...Int($0.videoBitrateMbps.max) } ?? 1...20
        let flickerOptions = (accepted?.antiFlickerHz ?? [50, 60]).filter { Self.antiFlicker(hertz: $0) != nil }
        let pwmNeeds = accepted?.pwmMitigationRequiresAntiFlickerHz
        let pwmAllowed = pwmNeeds.map { $0 == antiFlickerHz } ?? true
        let recording = store.recordPhase != .idle && store.recordPhase != .unknown

        return VStack(spacing: AbundanceSpacing.md) {
            AbundanceCard {
                VStack(alignment: .leading, spacing: AbundanceSpacing.sm) {
                    SectionHeader("Video")
                    Picker("Anti-flicker", selection: $antiFlickerHz) {
                        ForEach(flickerOptions, id: \.self) { hz in
                            Text("\(hz) Hz").tag(hz)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text("Match the mains frequency where you record.")
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textTertiary)
                    Stepper(value: $bitrate, in: bitrateRange) {
                        Text("Bitrate \(bitrate) Mbps per eye")
                            .font(AbundanceFont.body)
                            .foregroundStyle(theme.textPrimary)
                    }
                    Toggle(isOn: $pwm) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("PWM light mitigation")
                                .font(AbundanceFont.body)
                                .foregroundStyle(theme.textPrimary)
                            if let pwmNeeds, !pwmAllowed {
                                Text("Needs \(pwmNeeds) Hz anti-flicker.")
                                    .font(AbundanceFont.caption)
                                    .foregroundStyle(theme.textTertiary)
                            }
                        }
                    }
                    .disabled(!pwmAllowed)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            AbundanceCard {
                VStack(alignment: .leading, spacing: AbundanceSpacing.xs) {
                    SectionHeader("Auto-exposure")
                    Text(current.aePinned.isEmpty
                         ? "Every knob tracks the firmware default."
                         : "Pinned: " + current.aePinned.map(\.rawValue).joined(separator: ", "))
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textTertiary)
                    if !current.aePinned.isEmpty {
                        Button("Reset to firmware defaults") {
                            Task { await resetAutoExposure(current.aePinned) }
                        }
                        .font(AbundanceFont.label)
                        .foregroundStyle(theme.textAccentOcean)
                        .disabled(recording || isSaving)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button(isSaving ? "Saving…" : "Save") { Task { await save(current) } }
                .buttonStyle(AbundancePrimaryButtonStyle())
                .disabled(recording || isSaving || !hasChanges(current))
            if recording {
                Text("Stop recording to change settings.")
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
            }
        }
    }

    private func hasChanges(_ current: DeviceSettings) -> Bool {
        current.antiFlickerHz.hertz != antiFlickerHz || current.videoBitrateMbps != bitrate || current.pwmMitigation != pwm
    }

    private func load() async {
        guard let device = store.device else {
            message = "Not connected to the A4."
            return
        }
        do {
            adopt(try await device.settings.current())
            message = nil
        } catch {
            message = DeviceStore.describe(error)
        }
    }

    /// Sends only what changed, so knobs you did not touch stay unpinned.
    private func save(_ current: DeviceSettings) async {
        guard let device = store.device else { return }
        var patch = DeviceSettingsPatch()
        if current.antiFlickerHz.hertz != antiFlickerHz { patch.antiFlickerHz = Self.antiFlicker(hertz: antiFlickerHz) }
        if current.videoBitrateMbps != bitrate { patch.videoBitrateMbps = bitrate }
        if current.pwmMitigation != pwm { patch.pwmMitigation = pwm }
        isSaving = true
        defer { isSaving = false }
        do {
            adopt(try await device.settings.update(patch))
            message = "Saved. Bitrate applies at the next recording."
        } catch {
            message = DeviceStore.describe(error)
        }
    }

    private func resetAutoExposure(_ knobs: [AutoExposureKnob]) async {
        guard let device = store.device else { return }
        isSaving = true
        defer { isSaving = false }
        do {
            adopt(try await device.settings.resetAutoExposure(knobs))
            message = nil
        } catch {
            message = DeviceStore.describe(error)
        }
    }

    private static func antiFlicker(hertz: Int) -> AntiFlicker? {
        switch hertz {
        case 50: .hz50
        case 60: .hz60
        default: nil
        }
    }

    private func adopt(_ new: DeviceSettings) {
        settings = new
        antiFlickerHz = new.antiFlickerHz.hertz
        bitrate = new.videoBitrateMbps
        pwm = new.pwmMitigation
    }
}
