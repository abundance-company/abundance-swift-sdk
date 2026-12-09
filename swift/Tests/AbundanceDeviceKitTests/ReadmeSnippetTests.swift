import Foundation
import AbundanceDeviceKit

// Compile-only: the README quick start, against the public API (no
// @testable). If this stops compiling, the README is wrong.
#if canImport(CoreBluetooth)
@available(*, unavailable, message: "compile-only check of README.md")
func readmeQuickStart() async throws {
    let secrets = CameraSecretLookup { deviceID in deviceID }
    let connection = try await AbundanceDevice.connectOverBluetooth(
        .pair(clientID: "my-app-install-id", clientName: "My App"),
        secrets: secrets
    ) { step in print(step) }
    let device = connection.device
    _ = connection.credentials
    try await device.recording.start()
    try await device.recording.stop()
    for session in try await device.recordings.list() {
        print(session.id, session.state, session.offloadPath.map(\.rawValue) ?? "unresolved")
    }
    _ = device.firmwareBuild.isNewer(than: device.firmwareBuild)
    _ = try await device.screener.moments()
    _ = try await device.maintenance.lastUpdateResult()
}
#endif
