import Foundation

/// Failures specific to Abundance's cloud services. Transport, decoding and
/// hash failures still throw `AbundanceError`, as in the device SDK.
public enum AbundanceFleetError: Error, Sendable, Equatable {
    /// The fleet API refused the call: its error envelope's message, meant
    /// for display, or a synthesized one when the envelope was absent.
    case cloud(message: String)
    /// A firmware release offered for a different hardware target.
    case incompatibleFirmwareRelease(expectedBoard: String, actualBoard: String)
}

extension AbundanceFleetError: LocalizedError {
    /// `.cloud` carries server-authored display text.
    public var errorDescription: String? {
        switch self {
        case .cloud(let message): message
        case .incompatibleFirmwareRelease(let expected, let actual):
            "firmware release is for \(actual), not \(expected)"
        }
    }
}
