import Foundation

// Small response bodies the managers decode, kept at file scope (not as
// function-local structs) so the contract tests can decode the published
// wire samples in sdk/api/samples/ into the exact types the SDK uses.
// Keys are snake_case on the wire; `JSONDecoder.abundance` converts them.

/// `POST /v1/pair` → 200.
struct WirePairResponse: Decodable, Sendable {
    let deviceId: String
    let firmwareVersion: String
    let sessionToken: String
    let tokenExpiresAt: Int64
    let capabilities: [String]
    /// Absent on a build without a number.
    let firmwareNumber: Int?
}

/// `POST /v1/token/refresh` → 200.
struct WireTokenRefresh: Decodable, Sendable {
    let sessionToken: String
    let tokenExpiresAt: Int64
    let capabilities: [String]
}

/// `GET /v1/device-log` → 200.
struct WireDeviceLog: Decodable, Sendable {
    let lines: [String]
}

/// `POST /v1/device/reboot` and `/v1/device/shutdown` → 202.
struct WireAccepted: Decodable, Sendable {
    let accepted: Bool
}

/// `POST /v1/sd/eject` → 200.
struct WireChanged: Decodable, Sendable {
    let changed: Bool
}

/// Segment and log acks (`DELETE …/segments/{i}`, `DELETE …/logs/{name}`).
struct WireAcked: Decodable, Sendable {
    let acked: Bool
}

/// `DELETE /v1/recordings/{id}` → 200.
struct WireDiscarded: Decodable, Sendable {
    let discarded: Bool
}

/// `GET /v1/recordings` → 200.
struct WireRecordingList: Decodable, Sendable {
    let recordings: [WireRecordingSession]
}

/// One entry of the recordings listing (internal/store `Session`).
struct WireRecordingSession: Decodable, Sendable {
    let id: String
    let segmentCount: Int
    let totalBytes: Int64
    let state: String
    let reason: String?
    let retryable: Bool?
    let utcFit: UTCFit?
}

/// `GET /v1/recordings/{id}/logs` → 200.
struct WireLogList: Decodable, Sendable {
    let id: String
    /// Serialized as JSON null when the session has no finalized log.
    let logs: [LogArtifact]?
}
