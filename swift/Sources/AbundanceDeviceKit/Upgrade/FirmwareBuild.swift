import Foundation

/// One firmware build as the device's updater sees it: a version string and
/// its build number.
///
/// Build numbers go up by one for every build and decide updates (firmware
/// `internal/update`, `buildNewer` / `buildSame`). Numbering started at 36,
/// after every build named 1.x, so a build with a number is newer than one
/// without. Only when neither side carries a number do the versions decide,
/// by their leading dotted numbers alone ("1.3.5-dev.a" and "1.3.5-dev.b"
/// are the same build to the updater).
///
/// Use these comparisons, not `FirmwareVersion`, to answer "is this bundle
/// an update for that device": they give the answer the device's updater
/// will give. `FirmwareVersion` remains for display ordering of version
/// strings.
public struct FirmwareBuild: Sendable, Hashable, CustomStringConvertible {
    /// The version string, e.g. "1.3.6".
    public let version: String
    /// The build number, e.g. 41; nil for a build from before numbers (the
    /// wire omits it, or sends 0).
    public let number: Int?

    public init(version: String, number: Int?) {
        self.version = version
        self.number = number.flatMap { $0 > 0 ? $0 : nil }
    }

    /// How people read a build: "1.3.12 (42)", or just the version for a
    /// build from before numbers. Matches the device's event log.
    public var description: String {
        if let number { return "\(version) (\(number))" }
        return version
    }

    /// Whether this build is newer than `running`, decided the way the
    /// device's updater decides it. Two unparseable versions with no numbers
    /// read as newer (the updater installs a shape it cannot compare); check
    /// `isComparable(with:)` when that matters.
    public func isNewer(than running: FirmwareBuild) -> Bool {
        switch (number, running.number) {
        case let (mine?, theirs?): return mine > theirs
        case (.some, nil): return true
        case (nil, .some): return false
        case (nil, nil): return Self.versionNewer(version, running.version)
        }
    }

    /// Whether this build is `running`: the same number, or with no number on
    /// either side, versions with the same leading dotted numbers.
    /// Unparseable versions are never the same build.
    public func isSame(as running: FirmwareBuild) -> Bool {
        switch (number, running.number) {
        case let (mine?, theirs?): return mine == theirs
        case (.some, nil), (nil, .some): return false
        case (nil, nil):
            return isComparable(with: running)
                && !Self.versionNewer(version, running.version)
                && !Self.versionNewer(running.version, version)
        }
    }

    /// Whether `isNewer(than:)` had anything to go on: a number on either
    /// side, or two versions that start with dotted numbers.
    public func isComparable(with other: FirmwareBuild) -> Bool {
        number != nil || other.number != nil
            || (Self.versionPrefix(version) != nil && Self.versionPrefix(other.version) != nil)
    }

    // MARK: - Version fallback (firmware versionNewer / parseVersionPrefix)

    private static func versionNewer(_ candidate: String, _ running: String) -> Bool {
        guard let left = versionPrefix(candidate), let right = versionPrefix(running) else {
            return true
        }
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l > r }
        }
        return false
    }

    /// The leading run of digits and dots, split on dots (empty pieces
    /// skipped); nil when it holds no number.
    static func versionPrefix(_ version: String) -> [Int]? {
        let trimmed = version.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = trimmed.prefix { $0 == "." || ($0.isASCII && $0.isNumber) }
        var numbers: [Int] = []
        for piece in prefix.split(separator: ".", omittingEmptySubsequences: true) {
            guard let value = Int(piece) else { return nil }
            numbers.append(value)
        }
        return numbers.isEmpty ? nil : numbers
    }
}
