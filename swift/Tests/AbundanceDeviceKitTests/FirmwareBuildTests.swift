import XCTest
@testable import AbundanceDeviceKit

/// Mirrors firmware internal/update/numbers_test.go TestBuildNewerAndSame
/// case for case, so the SDK answers "is this an update" as the device does.
final class FirmwareBuildTests: XCTestCase {
    private struct Case {
        let name: String
        let version: String
        let number: Int
        let runningVersion: String
        let runningNumber: Int
        let newer: Bool
        let same: Bool
        let comparable: Bool
    }

    private let cases: [Case] = [
        Case(name: "numbers decide over versions", version: "1.3.6", number: 37, runningVersion: "1.3.6", runningNumber: 36, newer: true, same: false, comparable: true),
        Case(name: "lower number is older", version: "1.3.6", number: 36, runningVersion: "1.3.6", runningNumber: 37, newer: false, same: false, comparable: true),
        Case(name: "same number is the same build", version: "1.3.6", number: 36, runningVersion: "1.3.6", runningNumber: 36, newer: false, same: true, comparable: true),
        Case(name: "a number beats a device from before numbers", version: "1.3.6", number: 36, runningVersion: "1.3.5-dev.since1", runningNumber: 0, newer: true, same: false, comparable: true),
        Case(name: "a number beats even a higher version from before numbers", version: "1.3.6", number: 36, runningVersion: "1.4.0", runningNumber: 0, newer: true, same: false, comparable: true),
        Case(name: "a bundle from before numbers is older than a numbered device", version: "1.3.5-dev.since1", number: 0, runningVersion: "1.3.6", runningNumber: 36, newer: false, same: false, comparable: true),
        Case(name: "no numbers: versions decide", version: "1.3.5", number: 0, runningVersion: "1.3.4", runningNumber: 0, newer: true, same: false, comparable: true),
        Case(name: "no numbers: same version", version: "1.3.5-dev.since1", number: 0, runningVersion: "1.3.5-dev.stopreport1", runningNumber: 0, newer: false, same: true, comparable: true),
        Case(name: "no numbers, unparseable", version: "dev", number: 0, runningVersion: "dev", runningNumber: 0, newer: true, same: false, comparable: false),
    ]

    func testMatchesFirmwareUpdater() {
        for c in cases {
            let bundle = FirmwareBuild(version: c.version, number: c.number)
            let running = FirmwareBuild(version: c.runningVersion, number: c.runningNumber)
            XCTAssertEqual(bundle.isNewer(than: running), c.newer, "isNewer: \(c.name)")
            XCTAssertEqual(bundle.isSame(as: running), c.same, "isSame: \(c.name)")
            XCTAssertEqual(bundle.isComparable(with: running), c.comparable, "isComparable: \(c.name)")
        }
    }

    func testZeroOrNegativeNumberMeansNone() {
        XCTAssertNil(FirmwareBuild(version: "1.3.5", number: 0).number)
        XCTAssertNil(FirmwareBuild(version: "1.3.5", number: -1).number)
        XCTAssertNil(FirmwareBuild(version: "1.3.5", number: nil).number)
        XCTAssertEqual(FirmwareBuild(version: "1.3.6", number: 41).number, 41)
    }

    func testDescriptionMatchesDeviceLabel() {
        XCTAssertEqual(FirmwareBuild(version: "1.3.6", number: 36).description, "1.3.6 (36)")
        XCTAssertEqual(FirmwareBuild(version: "1.3.5-dev.since1", number: nil).description, "1.3.5-dev.since1")
    }

    func testVersionFallbackIgnoresSuffixAndPadsZeros() {
        let a = FirmwareBuild(version: "1.3", number: nil)
        let b = FirmwareBuild(version: "1.3.0-rc1", number: nil)
        XCTAssertTrue(a.isSame(as: b))
        XCTAssertFalse(a.isNewer(than: b))
        XCTAssertTrue(FirmwareBuild(version: "1.10.0", number: nil).isNewer(than: FirmwareBuild(version: "1.9.9", number: nil)))
        XCTAssertEqual(FirmwareBuild.versionPrefix(" 1.3.6 "), [1, 3, 6])
        XCTAssertNil(FirmwareBuild.versionPrefix("v1.3.6"))
        XCTAssertNil(FirmwareBuild.versionPrefix("..."))
    }
}
