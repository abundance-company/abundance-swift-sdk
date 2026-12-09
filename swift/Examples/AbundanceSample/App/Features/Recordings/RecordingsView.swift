import SwiftUI
import AbundanceDeviceKit

/// Recordings: what is on the A4's card (`recordings.list()`) above the
/// phone's own library.
///
/// Every listed session carries its `offloadPath`. Firmware 1.3 records in
/// the live layout by default, so most sessions are `.card`: they leave the
/// device on its SD card and the app only lists them. A `.phone` session
/// (a unit configured for the staged layout) gets a Save button that runs
/// the whole-session courier into the library. A session the camera is
/// still working on waits, and one it gave up on can only be discarded.
struct RecordingsView: View {
    @Environment(DeviceStore.self) private var store
    @Environment(LocalLibraryStore.self) private var library
    @Environment(\.abundanceTheme) private var theme

    @State private var deviceSessions: [RecordingSession] = []
    @State private var playing: LocalRecording?

    var body: some View {
        AbundanceBackground {
            ScrollView {
                VStack(alignment: .leading, spacing: AbundanceSpacing.xl) {
                    if showsCameraSection {
                        cameraSection
                    }
                    librarySection
                }
                .padding(AbundanceSpacing.lg)
            }
        }
        .navigationTitle("Recordings")
        .task {
            library.refresh()
            await refreshDeviceList()
        }
        .refreshable {
            library.refresh()
            await refreshDeviceList()
        }
        // Downloads empty the camera as they finish; keep the list in step.
        .onChange(of: store.downloads.phases) {
            Task { await refreshDeviceList() }
        }
        // Staged layout only: a session is listed ready once publishing
        // finishes — refetch when the publishing group appears or clears.
        .onChange(of: store.snapshot?.publishing?.sessionId) {
            Task { await refreshDeviceList() }
        }
        // The recorder went idle (live layout: the session is complete on
        // the card now), a staged session published, or the stream
        // reconnected.
        .onChange(of: store.recordingsGeneration) {
            Task { await refreshDeviceList() }
        }
        .fullScreenCover(item: $playing) { recording in
            RecordingPlayerView(recording: recording)
        }
    }

    // MARK: - on the camera

    /// The camera section also appears while a stopped staged-layout session
    /// is still being published on the device.
    private var showsCameraSection: Bool {
        store.isPaired && (!deviceSessions.isEmpty || store.snapshot?.publishing?.sessionId != nil)
    }

    private var cameraSection: some View {
        VStack(alignment: .leading, spacing: AbundanceSpacing.sm) {
            SectionHeader("On the A4")
            if deviceSessions.contains(where: { $0.offloadPath == .card }) {
                Text("Sessions marked SD card are offloaded by reading the A4's card, not over Wi-Fi.")
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
            }
            if let publishing = store.snapshot?.publishing, let id = publishing.sessionId {
                processingRow(publishing, id: id)
            }
            ForEach(deviceSessions) { session in
                deviceRow(session)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Staged layout only: a just-stopped session mid-publication, with
    /// phase and percent from the snapshot's `publishing` group (pushed via
    /// telemetry events). Done is signalled by `sessionPublished`; the row
    /// then becomes a normal phone session below.
    private func processingRow(_ publishing: DeviceSnapshot.Publishing, id: String) -> some View {
        HStack(spacing: AbundanceSpacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                Text(SessionDisplay.title(forID: id))
                    .font(AbundanceFont.body)
                    .foregroundStyle(theme.textPrimary)
                Text(processingCaption(publishing))
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
            }
            Spacer()
            HStack(spacing: AbundanceSpacing.xs) {
                if let percent = publishing.percent {
                    Text("\(Int(percent))%")
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textAccentOcean)
                        .monospacedDigit()
                }
                ProgressView().controlSize(.small)
            }
        }
        .padding(.vertical, AbundanceSpacing.xxs)
    }

    private func processingCaption(_ publishing: DeviceSnapshot.Publishing) -> String {
        if let phase = publishing.phase, !phase.isEmpty {
            return "Processing on the A4 · \(phase)"
        }
        return "Processing on the A4"
    }

    private func deviceRow(_ session: RecordingSession) -> some View {
        VStack(alignment: .leading, spacing: AbundanceSpacing.xxs) {
            HStack(spacing: AbundanceSpacing.sm) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(SessionDisplay.title(forID: session.id))
                        .font(AbundanceFont.body)
                        .foregroundStyle(theme.textPrimary)
                    HStack(spacing: AbundanceSpacing.xxs) {
                        pathBadge(session)
                        Text(subtitle(for: session))
                            .font(AbundanceFont.caption)
                            .foregroundStyle(theme.textTertiary)
                    }
                }
                Spacer()
                deviceRowControl(session)
            }
            if case .failed(let message)? = store.downloads.phase(for: session.id) {
                Text(message)
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textDanger)
            }
        }
        .padding(.vertical, AbundanceSpacing.xxs)
    }

    /// `offloadPath`: how the session leaves the device.
    @ViewBuilder private func pathBadge(_ session: RecordingSession) -> some View {
        switch session.offloadPath {
        case .card:
            badge("SD card", systemImage: "sdcard", color: theme.textTertiary)
        case .phone:
            badge("Wi-Fi", systemImage: "iphone.and.arrow.forward", color: theme.textAccentOcean)
        case nil:
            EmptyView()
        }
    }

    private func badge(_ text: String, systemImage: String, color: Color) -> some View {
        Label(text, systemImage: systemImage)
            .font(AbundanceFont.label)
            .foregroundStyle(color)
            .padding(.horizontal, AbundanceSpacing.xxs + 2)
            .padding(.vertical, 1)
            .background(color.opacity(0.12), in: Capsule())
    }

    private func subtitle(for session: RecordingSession) -> String {
        let base = "\(session.segmentCount) segment\(session.segmentCount == 1 ? "" : "s") · \(format(bytes: session.totalBytes))"
        if session.isRecording {
            return base + " · recording"
        }
        if session.state == .incomplete {
            if session.retryable == true {
                // Recovering or publishing: it lists as ready by itself.
                return base + " · waiting on the A4"
            }
            return base + " · incomplete"
        }
        if let fit = session.utcFit, !fit.isUTC {
            // Device-clock timestamps (no usable phone anchors); it
            // offloads like any other session.
            return base + " · device-clock timestamps"
        }
        return base
    }

    @ViewBuilder private func deviceRowControl(_ session: RecordingSession) -> some View {
        if session.isRecording || (session.state == .incomplete && session.retryable == true) {
            // The camera is still working on it; a discard would throw away
            // data that is about to become downloadable.
            ProgressView().controlSize(.small)
        } else if session.state == .incomplete {
            Button("Discard") {
                Task {
                    _ = await store.downloads.discard(session.id)
                    await refreshDeviceList()
                }
            }
            .font(AbundanceFont.label)
            .foregroundStyle(theme.textDanger)
        } else if session.offloadPath != .phone {
            // `.card`: the device answers its manifest and artifacts with
            // `card_only`, so there is nothing to save over Wi-Fi. Nil: the
            // device did not say (it refused the manifest some other way).
            Text(session.offloadPath == .card ? "Read the card" : "Not offered")
                .font(AbundanceFont.label)
                .foregroundStyle(theme.textTertiary)
        } else {
            switch store.downloads.phase(for: session.id) {
            case .preparing:
                ProgressView().controlSize(.small)
            case .downloading(let done, let total):
                HStack(spacing: AbundanceSpacing.xs) {
                    Text("\(done)/\(total)")
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textAccentOcean)
                        .monospacedDigit()
                    ProgressView(value: Double(done), total: Double(max(total, 1)))
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                    Button {
                        store.downloads.cancel(session.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(theme.textTertiary)
                    }
                }
            case .finished:
                Label("Saved", systemImage: "checkmark.circle.fill")
                    .font(AbundanceFont.label)
                    .foregroundStyle(theme.textAccentOcean)
            case .failed, nil:
                Button {
                    store.downloads.download(session)
                } label: {
                    Text(store.downloads.phase(for: session.id) == nil ? "Save" : "Retry")
                        .font(AbundanceFont.label)
                        .foregroundStyle(theme.textInverse)
                        .padding(.horizontal, AbundanceSpacing.sm)
                        .padding(.vertical, AbundanceSpacing.xxs + 2)
                        .background(theme.bgPrimary, in: Capsule())
                }
            }
        }
    }

    // MARK: - on this phone

    @ViewBuilder private var librarySection: some View {
        if library.recordings.isEmpty {
            VStack(spacing: AbundanceSpacing.xs) {
                Image(systemName: "film.stack")
                    .font(.system(size: 34))
                    .foregroundStyle(theme.textTertiary)
                Text("No recordings yet")
                    .font(AbundanceFont.titleSmall)
                    .foregroundStyle(theme.textPrimary)
                Text("Sessions you save from the A4 appear here.")
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, AbundanceSpacing.xl * 2)
        } else {
            VStack(alignment: .leading, spacing: AbundanceSpacing.sm) {
                if showsCameraSection {
                    SectionHeader("On this iPhone")
                }
                ForEach(library.recordings) { recording in
                    libraryRow(recording)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func libraryRow(_ recording: LocalRecording) -> some View {
        Button {
            // MCAP-only sessions have nothing this sample can play; the
            // files are in Files ▸ Abundance Sample for an MCAP reader.
            guard recording.isPlayable else { return }
            playing = recording
        } label: {
            HStack(spacing: AbundanceSpacing.sm) {
                thumbnail(recording)
                VStack(alignment: .leading, spacing: AbundanceSpacing.xxs) {
                    Text(recording.title)
                        .font(AbundanceFont.body)
                        .foregroundStyle(theme.textPrimary)
                    Text(librarySubtitle(recording))
                        .font(AbundanceFont.caption)
                        .foregroundStyle(theme.textTertiary)
                }
                Spacer()
            }
            .padding(.vertical, AbundanceSpacing.xxs)
        }
        .buttonStyle(.plain)
        .task { library.requestThumbnail(for: recording) }
        .contextMenu {
            Button(role: .destructive) {
                library.delete(recording)
            } label: {
                Label("Delete from iPhone", systemImage: "trash")
            }
        }
    }

    private func librarySubtitle(_ recording: LocalRecording) -> String {
        let size = format(bytes: recording.totalBytes)
        if recording.isPlayable {
            return "\(recording.clipCount) clip\(recording.clipCount == 1 ? "" : "s") · \(size)"
        }
        return "\(recording.datasetCount) MCAP dataset\(recording.datasetCount == 1 ? "" : "s") · \(size) · not playable here"
    }

    private func thumbnail(_ recording: LocalRecording) -> some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let image = library.thumbnails[recording.id] {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    ZStack {
                        theme.surfaceOverlay
                        Image(systemName: recording.isPlayable ? "film" : "shippingbox")
                            .font(.system(size: 20))
                            .foregroundStyle(theme.textTertiary)
                    }
                }
            }
            .frame(width: 112, height: 70)
            .clipShape(RoundedRectangle(cornerRadius: AbundanceRadius.sm, style: .continuous))

            if let seconds = recording.durationSeconds {
                Text(RecordingTimerText.format(seconds))
                    .font(AbundanceFont.label)
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, AbundanceSpacing.xxs + 2)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.65), in: Capsule())
                    .padding(AbundanceSpacing.xxs)
            }
        }
    }

    // MARK: - helpers

    private func refreshDeviceList() async {
        guard let device = store.device else {
            deviceSessions = []
            return
        }
        // `list()` resolves each ready session's `offloadPath` (one manifest
        // probe per session). Off the camera's Wi-Fi this fails fast and the
        // section simply hides.
        deviceSessions = (try? await device.recordings.list()) ?? []
    }

    private func format(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
