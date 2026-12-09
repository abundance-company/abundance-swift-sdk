import SwiftUI
import CryptoKit
import UniformTypeIdentifiers
import AbundanceDeviceKit

/// Over-the-air firmware update from a signed bundle you already have: pick
/// the bundle (`*.tar.gz`) and its detached signature (`.sig`) in Files,
/// send them with `maintenance.sendFirmwareBundle(_:)`, reboot, then read
/// the updater's verdict with `maintenance.lastUpdateResult()`.
///
/// The device trusts only the signature, so where the bundle comes from is
/// up to you. The SDK sends the phone's time first, so the verdict carries
/// `bundleReceivedUTC`. The unit reboots with Wi-Fi off, so checking the
/// result goes through the Bluetooth reconnect.
struct FirmwareUpdateView: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.abundanceTheme) private var theme

    private struct PickedFile {
        let name: String
        let data: Data
    }

    private enum Picking { case bundle, signature }

    @State private var bundle: PickedFile?
    @State private var signature: String?
    @State private var signatureName: String?
    @State private var picking: Picking?
    @State private var isSending = false
    @State private var isChecking = false
    @State private var uploadProgress: Double?
    @State private var receipt: FirmwareBundleReceipt?
    @State private var awaitsResult = false
    @State private var lastResult: UpdateResult?
    @State private var message: String?

    var body: some View {
        AbundanceBackground {
            ScrollView {
                VStack(alignment: .leading, spacing: AbundanceSpacing.md) {
                    updateCard
                    if let lastResult {
                        resultCard(lastResult)
                    }
                }
                .padding(AbundanceSpacing.lg)
            }
        }
        .navigationTitle("Firmware update")
        .fileImporter(
            isPresented: Binding(get: { picking != nil }, set: { if !$0 { picking = nil } }),
            allowedContentTypes: picking == .signature ? [.data, .plainText] : [.gzip, .archive, .data]
        ) { result in
            handlePick(result)
        }
        .task { await loadLastResult() }
    }

    // MARK: - Cards

    private var updateCard: some View {
        AbundanceCard {
            VStack(alignment: .leading, spacing: AbundanceSpacing.xs) {
                HStack {
                    SectionHeader("Firmware")
                    Spacer()
                    headerAction
                }
                row("A4 firmware", store.device.map { "\($0.firmwareBuild)" } ?? "—")
                row("Bundle", bundle.map { "\($0.name) · \(ByteCountFormatter.string(fromByteCount: Int64($0.data.count), countStyle: .file))" } ?? "—")
                row("Signature", signatureName ?? "—")
                HStack {
                    Button("Choose bundle") { picking = .bundle }
                    Spacer()
                    Button("Choose signature") { picking = .signature }
                }
                .font(AbundanceFont.label)
                .foregroundStyle(theme.textAccentOcean)
                .disabled(isSending || isChecking)
                .padding(.vertical, AbundanceSpacing.xxs)
                if let uploadProgress {
                    ProgressView(value: uploadProgress)
                        .tint(theme.textAccentOcean)
                    Text("\(Int(uploadProgress * 100))% sent")
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textTertiary)
                        .monospacedDigit()
                }
                if let instructions {
                    Text(instructions)
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textTertiary)
                }
                if let message {
                    Text(message)
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textWarning)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// The updater's last verdict, as the camera reports it after a boot.
    private func resultCard(_ result: UpdateResult) -> some View {
        AbundanceCard {
            VStack(alignment: .leading, spacing: AbundanceSpacing.xs) {
                SectionHeader("Last update")
                row("Result", result.status.rawValue, danger: !result.deviceRunsBundle)
                row("Bundle", "\(result.bundleBuild)")
                row("Before", "\(result.previousBuild)")
                row("Installed", "\(result.installedBuild)")
                if let attempts = result.attempts {
                    row("Attempts", "\(attempts)")
                }
                if let received = result.bundleReceivedDate {
                    row("Received", received.formatted(date: .abbreviated, time: .shortened))
                }
                if let receipt {
                    row("Matches sent bundle", receipt.sha256.lowercased() == result.bundleSHA256.lowercased() ? "Yes" : "No")
                }
                if !result.error.isEmpty {
                    Text(result.error)
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textDanger)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ label: String, _ value: String, danger: Bool = false) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .font(AbundanceFont.caption)
                .foregroundStyle(theme.textTertiary)
            Spacer()
            Text(value)
                .font(AbundanceFont.label)
                .foregroundStyle(danger ? theme.textDanger : theme.textPrimary)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
        }
    }

    private var instructions: String? {
        if awaitsResult {
            return "The A4 is installing and rebooting. This takes about a minute. Its Wi-Fi is off after the reboot, so Reconnect and check goes through Bluetooth."
        }
        if bundle != nil, signature != nil {
            return "Send and reboot copies the bundle to the A4 and reboots it. The A4 installs the bundle during that reboot. Stop recording first and keep the A4 powered."
        }
        return "Choose a signed firmware bundle and its .sig file from Files."
    }

    // MARK: - Actions

    @ViewBuilder private var headerAction: some View {
        switch selectFirmwareUpdateAction(
            hasBundle: bundle != nil,
            hasSignature: signature != nil,
            awaitsResult: awaitsResult,
            isBusy: isSending || isChecking
        ) {
        case .chooseFiles:
            EmptyView()
        case .send:
            Button("Send and reboot") { Task { await sendAndReboot() } }
                .font(AbundanceFont.label)
                .foregroundStyle(theme.textAccentOcean)
                .disabled(store.recordPhase != .idle || !store.isConnected)
        case .checkResult:
            Button("Reconnect and check") { Task { await checkResult() } }
                .font(AbundanceFont.label)
                .foregroundStyle(theme.textAccentOcean)
        case .none:
            ProgressView().tint(theme.textAccentOcean)
        }
    }

    private func handlePick(_ result: Result<URL, Error>) {
        let target = picking
        picking = nil
        guard case .success(let url) = result else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            switch target {
            case .bundle:
                bundle = PickedFile(name: url.lastPathComponent, data: data)
            case .signature:
                guard let text = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
                    message = "That signature file is empty or not text."
                    return
                }
                signature = text
                signatureName = url.lastPathComponent
            case nil:
                return
            }
            message = nil
        } catch {
            message = "Couldn't read \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    /// `sendFirmwareBundle` with the bundle's own SHA-256 as the expected
    /// hash, so the send throws `.hashMismatch` unless the device armed
    /// exactly these bytes; then `reboot()`.
    private func sendAndReboot() async {
        guard let device = store.device, let bundle, let signature else { return }
        isSending = true
        uploadProgress = 0
        message = nil
        defer {
            isSending = false
            uploadProgress = nil
        }
        let sha = SHA256.hash(data: bundle.data).map { String(format: "%02x", $0) }.joined()
        do {
            receipt = try await device.maintenance.sendFirmwareBundle(
                SignedFirmwareBundle(bundleData: bundle.data, signature: signature, expectedSHA256: sha),
                reportProgress: { sent, total in
                    guard total > 0 else { return }
                    let fraction = min(max(Double(sent) / Double(total), 0), 1)
                    Task { @MainActor in uploadProgress = fraction }
                }
            )
            try await device.maintenance.reboot()
            awaitsResult = true
        } catch AbundanceError.device(let error) where error.code == .updateAlreadyAttempted {
            if let previous = PreviousUpdateAttempt(error) {
                message = "This A4 already tried this exact bundle and won't install it again. Result: \(previous.status.rawValue)."
            } else {
                message = "This exact bundle was already tried on this A4."
            }
        } catch AbundanceError.hashMismatch {
            message = "The A4 received a file that doesn't match this bundle, so it was not rebooted. Send the bundle again."
        } catch {
            message = "Send failed: \(DeviceStore.describe(error))"
        }
    }

    /// After the reboot: reconnect over Bluetooth (new boot, new Wi-Fi
    /// password), then read the verdict and compare it with the receipt.
    private func checkResult() async {
        isChecking = true
        message = nil
        defer { isChecking = false }
        guard await store.reconnectOverBluetooth() else {
            message = store.connectError ?? "Couldn't reconnect yet. Wait for the reboot to finish and try again."
            return
        }
        await loadLastResult()
        if let lastResult, let receipt,
           lastResult.bundleSHA256.lowercased() == receipt.sha256.lowercased() {
            awaitsResult = false
            message = lastResult.deviceRunsBundle
                ? "Installed \(lastResult.installedBuild). The A4 needs one more reboot before it records."
                : "The update did not install: \(lastResult.status.rawValue)."
        } else {
            message = "The A4 hasn't reported on this bundle yet. Check again in a moment."
        }
    }

    private func loadLastResult() async {
        guard let device = store.device else { return }
        do {
            lastResult = try await device.maintenance.lastUpdateResult()
        } catch {
            message = DeviceStore.describe(error)
        }
    }
}
