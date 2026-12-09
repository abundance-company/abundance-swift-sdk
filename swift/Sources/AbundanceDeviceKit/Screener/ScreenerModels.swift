import Foundation

/// A footage problem the device's live screener flags while it records
/// (firmware `docs/screener.md`). A flag means "likely problem" for the
/// footage's quality review; it is a coaching signal, never a verdict.
///
/// Future firmware may add rules, so unrecognized names decode as
/// `.unknown` instead of failing.
public enum ScreenerProblem: Sendable, Hashable, Decodable, CustomStringConvertible {
    /// The device has stayed still (gyro), as when it is set down, whether
    /// or not hands are in view (`off_head`).
    case offHead
    /// The lens is covered: most of the picture is flat (`covered`).
    case covered
    /// The picture is too dark (`dark`).
    case dark
    /// The picture is blurred (`blur`).
    case blurred
    /// No hands in view (`hands_out`).
    case handsOut
    /// The picture does not change (`static`).
    case pictureStill
    case unknown(String)

    /// Problems from worst to least, the order a moment's problems are
    /// best shown in.
    public static let severityOrder: [ScreenerProblem] = [
        .offHead, .covered, .dark, .blurred, .handsOut, .pictureStill,
    ]

    public init(_ raw: String) {
        switch raw {
        case "off_head": self = .offHead
        case "covered": self = .covered
        case "dark": self = .dark
        case "blur": self = .blurred
        case "hands_out": self = .handsOut
        case "static": self = .pictureStill
        default: self = .unknown(raw)
        }
    }

    public init(from decoder: Decoder) throws {
        self.init(try decoder.singleValueContainer().decode(String.self))
    }

    /// The rule name on the wire.
    public var rawValue: String {
        switch self {
        case .offHead: "off_head"
        case .covered: "covered"
        case .dark: "dark"
        case .blurred: "blur"
        case .handsOut: "hands_out"
        case .pictureStill: "static"
        case .unknown(let raw): raw
        }
    }

    public var description: String { rawValue }
}

/// One footage moment (`GET /v1/screener/moments`): a picture the screener
/// kept when its live check flagged a problem, so an operator can see what
/// the camera saw. The device keeps up to 3 in a row for the same problem,
/// 10 s apart (the count starts again when the problem changes or clears),
/// and the last 20 of the current recording, in RAM only — they never reach the
/// card, and a new recording starts with none.
public struct ScreenerMoment: Sendable, Equatable, Identifiable {
    /// Opaque id; pass it to `ScreenerManager.picture(of:)`.
    public let id: String
    /// What the live check found on this frame, as the device sent them.
    public let problems: [ScreenerProblem]
    /// The hand model's score for this frame, 0–1; nil when the model was
    /// not running.
    public let handsScore: Double?
    /// Picture size in pixels (the left eye scaled down, 384x240 today).
    public let width: Int
    public let height: Int
    /// How long before the listing the frame was taken, by the device's
    /// monotonic clock; nil when the device could not read that clock.
    public let age: Duration?
    /// When the frame was taken on this phone's clock: the moment the
    /// listing arrived minus `age`. The device's wall clock is never
    /// trusted, so this is the date to show. Nil when `age` is.
    public let takenAt: Date?

    /// The worst of `problems` by `ScreenerProblem.severityOrder`, else the
    /// first one.
    public var worstProblem: ScreenerProblem? {
        ScreenerProblem.severityOrder.first(where: problems.contains) ?? problems.first
    }

    public init(
        id: String,
        problems: [ScreenerProblem],
        handsScore: Double?,
        width: Int,
        height: Int,
        age: Duration?,
        takenAt: Date?
    ) {
        self.id = id
        self.problems = problems
        self.handsScore = handsScore
        self.width = width
        self.height = height
        self.age = age
        self.takenAt = takenAt
    }
}

/// Wire shape of `GET /v1/screener/moments` (firmware
/// `internal/httpapi/moments.go`), decoded through `.convertFromSnakeCase`.
struct WireScreenerMoments: Decodable, Sendable {
    let moments: [Moment]

    struct Moment: Decodable, Sendable {
        let id: String
        let ageMs: Int64?
        let problems: [ScreenerProblem]?
        let hands: Double?
        let width: Int
        let height: Int
    }

    /// Dates each moment from `receivedAt`, the phone time the listing
    /// arrived.
    func moments(receivedAt: Date) -> [ScreenerMoment] {
        moments.map { wire in
            let age = wire.ageMs.map { Duration.milliseconds($0) }
            return ScreenerMoment(
                id: wire.id,
                problems: wire.problems ?? [],
                handsScore: wire.hands,
                width: wire.width,
                height: wire.height,
                age: age,
                takenAt: wire.ageMs.map { receivedAt.addingTimeInterval(-Double($0) / 1000) }
            )
        }
    }
}
