import SwiftUI
import AbundanceDeviceKit

/// The on-device footage screener's kept moments: `device.screener.moments()`
/// (newest first) and one JPEG per moment from `picture(of:)`.
///
/// The screener flags likely problems while recording — the A4 set down, the
/// lens covered, a dark, blurred, or unchanging picture, no hands in view. It
/// is a coaching signal for the operator, not a verdict on the data. The
/// moments are gone once a new recording starts or the unit reboots, so this
/// view polls every 30 s while open and caches pictures by id (the bytes for
/// an id never change).
struct ScreenerMomentsView: View {
    @Environment(DeviceStore.self) private var store
    @Environment(\.abundanceTheme) private var theme

    @State private var moments: [ScreenerMoment]?
    @State private var pictures: [ScreenerMoment.ID: UIImage] = [:]
    @State private var message: String?

    var body: some View {
        AbundanceBackground {
            ScrollView {
                VStack(alignment: .leading, spacing: AbundanceSpacing.md) {
                    if let message {
                        Text(message)
                            .font(AbundanceFont.caption)
                            .foregroundStyle(theme.textWarning)
                    }
                    if let moments {
                        if moments.isEmpty {
                            Text("No flagged moments. The screener keeps them only for the current recording on this boot.")
                                .font(AbundanceFont.caption)
                                .foregroundStyle(theme.textTertiary)
                        }
                        ForEach(moments) { moment in
                            momentCard(moment)
                                .task { await loadPicture(moment) }
                        }
                    } else if message == nil {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, AbundanceSpacing.xl)
                    }
                }
                .padding(AbundanceSpacing.lg)
            }
        }
        .navigationTitle("Footage screener")
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(30))
            }
        }
        .refreshable { await refresh() }
    }

    private func momentCard(_ moment: ScreenerMoment) -> some View {
        AbundanceCard {
            VStack(alignment: .leading, spacing: AbundanceSpacing.xs) {
                ZStack {
                    theme.surfaceOverlay
                    if let image = pictures[moment.id] {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        ProgressView()
                    }
                }
                .aspectRatio(CGFloat(max(moment.width, 1)) / CGFloat(max(moment.height, 1)), contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: AbundanceRadius.sm, style: .continuous))
                Text(moment.problems.map(Self.label).joined(separator: ", "))
                    .font(AbundanceFont.body)
                    .foregroundStyle(theme.textPrimary)
                Text(caption(moment))
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func caption(_ moment: ScreenerMoment) -> String {
        var parts: [String] = []
        if let takenAt = moment.takenAt {
            parts.append(takenAt.formatted(date: .omitted, time: .standard))
        } else if let age = moment.age {
            parts.append("\(Int(age.components.seconds / 60)) min ago")
        }
        if let hands = moment.handsScore {
            parts.append("hands \(Int((hands * 100).rounded()))%")
        }
        return parts.joined(separator: " · ")
    }

    private static func label(_ problem: ScreenerProblem) -> String {
        switch problem {
        case .offHead: "Set down"
        case .covered: "Lens covered"
        case .dark: "Too dark"
        case .blurred: "Blurred"
        case .handsOut: "No hands in view"
        case .pictureStill: "Picture not changing"
        case .unknown(let raw): raw
        }
    }

    private func refresh() async {
        guard let device = store.device else {
            message = "Not connected to the A4."
            return
        }
        do {
            let fresh = try await device.screener.moments()
            moments = fresh
            // Drop pictures of moments the device no longer keeps.
            let ids = Set(fresh.map(\.id))
            pictures = pictures.filter { ids.contains($0.key) }
            message = nil
        } catch {
            message = DeviceStore.describe(error)
        }
    }

    private func loadPicture(_ moment: ScreenerMoment) async {
        guard pictures[moment.id] == nil, let device = store.device else { return }
        guard let image = try? await device.screener.image(of: moment.id) else { return }
        pictures[moment.id] = UIImage(cgImage: image)
    }
}
