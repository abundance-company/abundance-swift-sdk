import SwiftUI
@preconcurrency import AVFoundation

/// Asks for a unit's camera secret once: typed, pasted, or scanned from a
/// QR code whose text is the secret. Saved to the Keychain
/// (`CameraSecretStore`) under the unit's `id8`.
///
/// The secret signs the Bluetooth commands that turn the unit's Wi-Fi on; it
/// is never sent over the air and is not the Wi-Fi password. How your
/// organization distributes secrets is up to you — a production app would
/// usually fetch them from its own backend instead of asking.
struct CameraSecretSheet: View {
    @Environment(\.abundanceTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let id8: String
    let onSaved: () -> Void

    @State private var secret = ""
    @State private var reveal = false
    @State private var scanning = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: AbundanceSpacing.lg) {
            Text("Camera secret for A4 \(id8.uppercased())")
                .font(AbundanceFont.titleMedium)
                .foregroundStyle(theme.textPrimary)
            Text("The secret signs the Bluetooth request that turns the A4's Wi-Fi on. It stays on this iPhone.")
                .font(AbundanceFont.caption)
                .foregroundStyle(theme.textTertiary)

            if scanning {
                QRScannerView { code in
                    secret = code.trimmingCharacters(in: .whitespacesAndNewlines)
                    scanning = false
                }
                .frame(height: 240)
                .clipShape(RoundedRectangle(cornerRadius: AbundanceRadius.lg, style: .continuous))
            } else {
                HStack {
                    Group {
                        if reveal {
                            TextField("Camera secret", text: $secret)
                        } else {
                            SecureField("Camera secret", text: $secret)
                        }
                    }
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(AbundanceFont.mono)
                    Button {
                        reveal.toggle()
                    } label: {
                        Image(systemName: reveal ? "eye.slash" : "eye")
                            .foregroundStyle(theme.textTertiary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(AbundanceSpacing.sm)
                .background(theme.surfaceOverlay, in: RoundedRectangle(cornerRadius: AbundanceRadius.sm, style: .continuous))
            }

            if let error {
                Text(error)
                    .font(AbundanceFont.caption)
                    .foregroundStyle(theme.textDanger)
            }

            Spacer(minLength: 0)
            VStack(spacing: AbundanceSpacing.sm) {
                Button("Save and connect") { save() }
                    .buttonStyle(AbundancePrimaryButtonStyle())
                    .disabled(secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(scanning ? "Type it instead" : "Scan QR code") { scanning.toggle() }
                    .buttonStyle(AbundanceQuietButtonStyle())
            }
        }
        .padding(AbundanceSpacing.lg)
        .presentationDetents([.large])
        .presentationBackground(theme.surfaceDefault)
        .onAppear {
            secret = CameraSecretStore.secret(forID8: id8) ?? ""
        }
    }

    private func save() {
        guard CameraSecretStore.save(secret, forID8: id8) else {
            error = "Couldn't save the secret to the Keychain."
            return
        }
        onSaved()
    }
}

// MARK: - QR scanner

/// A minimal AVFoundation QR reader that reports the first code it sees.
struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = onCode
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {
        controller.onCode = onCode
    }

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var reported = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            Task { await configure() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let session = session
            DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
        }

        private func configure() async {
            guard await AVCaptureDevice.requestAccess(for: .video) else {
                showMessage("Allow camera access in Settings to scan a QR code.")
                return
            }
            guard let camera = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: camera),
                  session.canAddInput(input) else {
                showMessage("No camera available. Type the secret instead.")
                return
            }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else {
                showMessage("This device can't read QR codes.")
                return
            }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            previewLayer = layer

            let session = session
            DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
        }

        nonisolated func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            let code = metadataObjects
                .compactMap { ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }
                .first
            guard let code else { return }
            // Delivered on the main queue (set above).
            MainActor.assumeIsolated {
                guard !reported else { return }
                reported = true
                onCode?(code)
            }
        }

        private func showMessage(_ text: String) {
            let label = UILabel()
            label.text = text
            label.textColor = .white
            label.numberOfLines = 0
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 16),
                label.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -16),
            ])
        }
    }
}
