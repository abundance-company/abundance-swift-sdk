import Foundation

/// Why a session's timestamps are device-clock instead of UTC: the machine
/// reading of `utc_fit.reason` on a listed session or manifest whose status
/// is not `ok`.
///
/// A `none` fit from firmware 1.3 carries one of the recorder's two codes.
/// A `failed` fit carries the fit error as free text, and manifests from
/// before the publisher stamped `utc_fit` read "recorded without phone time
/// anchors"; both read as `.other` with the text kept.
public enum UTCFitReason: Sendable, Equatable {
    /// No phone anchor reached the device on this boot before the session
    /// started (a button or boot start with no phone connected).
    case noPhoneTimeAnchors
    /// The device held anchors, but older than its freshness limit, from a
    /// phone that has since disconnected, and nothing vouched that this
    /// session continued one the phone dated.
    case stalePhoneTimeAnchors
    /// Any other explanation, verbatim.
    case other(String)

    public init(_ raw: String) {
        switch raw {
        case "no_phone_time_anchors": self = .noPhoneTimeAnchors
        case "stale_phone_time_anchors": self = .stalePhoneTimeAnchors
        default: self = .other(raw)
        }
    }

    public var rawValue: String {
        switch self {
        case .noPhoneTimeAnchors: "no_phone_time_anchors"
        case .stalePhoneTimeAnchors: "stale_phone_time_anchors"
        case .other(let raw): raw
        }
    }
}

public extension UTCFit {
    /// `reason` parsed; nil when the device gave none (an `ok` fit).
    var reasonCode: UTCFitReason? {
        reason.flatMap { $0.isEmpty ? nil : UTCFitReason($0) }
    }
}
