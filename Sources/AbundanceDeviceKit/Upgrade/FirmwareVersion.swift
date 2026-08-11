import Foundation

/// Dotted numeric firmware version with an optional pre-release suffix:
/// "1.0.20", "1.0.20-dirty", "1.1.0+bench".
///
/// Ordering: numeric segments compare numerically (a missing segment reads as
/// 0, so 1.0 == 1.0.0), then a plain release outranks the same version with a
/// suffix, then suffixes compare lexically. Parsing never fails — a segment
/// that is not a number falls back to lexical comparison — so garbage input
/// orders arbitrarily but deterministically instead of crashing.
public struct FirmwareVersion: Comparable, CustomStringConvertible, Sendable {
    /// The string this version was parsed from, unchanged.
    public let rawValue: String

    private let segments: [Segment]
    private let suffix: String?

    private enum Segment: Sendable {
        case number(Int)
        case text(String)

        var lexical: String {
            switch self {
            case .number(let value): String(value)
            case .text(let value): value
            }
        }
    }

    public init(_ rawValue: String) {
        self.rawValue = rawValue
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let core: Substring
        if let separator = trimmed.firstIndex(where: { $0 == "-" || $0 == "+" }) {
            core = trimmed[..<separator]
            suffix = String(trimmed[trimmed.index(after: separator)...])
        } else {
            core = trimmed[...]
            suffix = nil
        }
        segments = core.split(separator: ".", omittingEmptySubsequences: false).map { piece in
            if let number = Int(piece) { .number(number) } else { .text(String(piece)) }
        }
    }

    public var description: String { rawValue }

    // `==` comes from the same comparison as `<` so that padding with zeros
    // stays a strict total order (1.0 and 1.0.0 are the same version, not an
    // unordered pair).
    public static func == (lhs: Self, rhs: Self) -> Bool {
        compare(lhs, rhs) == .orderedSame
    }

    public static func < (lhs: Self, rhs: Self) -> Bool {
        compare(lhs, rhs) == .orderedAscending
    }

    private static func compare(_ lhs: Self, _ rhs: Self) -> ComparisonResult {
        for index in 0..<max(lhs.segments.count, rhs.segments.count) {
            let left = index < lhs.segments.count ? lhs.segments[index] : .number(0)
            let right = index < rhs.segments.count ? rhs.segments[index] : .number(0)
            let ordering = compare(left, right)
            if ordering != .orderedSame { return ordering }
        }
        switch (lhs.suffix, rhs.suffix) {
        case (nil, nil):
            return .orderedSame
        case (nil, _):
            return .orderedDescending // release > pre-release
        case (_, nil):
            return .orderedAscending
        case (let left?, let right?):
            return order(left, right)
        }
    }

    private static func compare(_ lhs: Segment, _ rhs: Segment) -> ComparisonResult {
        if case .number(let left) = lhs, case .number(let right) = rhs {
            if left == right { return .orderedSame }
            return left < right ? .orderedAscending : .orderedDescending
        }
        return order(lhs.lexical, rhs.lexical)
    }

    private static func order(_ lhs: String, _ rhs: String) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }
}
