import XCTest
@testable import AbundanceDeviceKit

final class FirmwareVersionTests: XCTestCase {
    func testNumericSegmentsCompareNumerically() {
        // String comparison would put "1.0.9" above "1.0.10".
        XCTAssertLessThan(FirmwareVersion("1.0.9"), FirmwareVersion("1.0.10"))
        XCTAssertGreaterThan(FirmwareVersion("1.0.10"), FirmwareVersion("1.0.9"))
        XCTAssertLessThan(FirmwareVersion("1.9.0"), FirmwareVersion("1.10.0"))
    }

    func testPreReleaseSortsBelowRelease() {
        XCTAssertLessThan(FirmwareVersion("1.0.20-dirty"), FirmwareVersion("1.0.20"))
        XCTAssertGreaterThan(FirmwareVersion("1.0.20"), FirmwareVersion("1.0.20-dirty"))
        // Build metadata after "+" reads the same way.
        XCTAssertLessThan(FirmwareVersion("1.0.20+bench"), FirmwareVersion("1.0.20"))
        // But a pre-release of a later version still wins.
        XCTAssertGreaterThan(FirmwareVersion("1.0.21-dirty"), FirmwareVersion("1.0.20"))
    }

    func testSuffixesCompareLexically() {
        XCTAssertLessThan(FirmwareVersion("1.0.20-alpha"), FirmwareVersion("1.0.20-beta"))
        XCTAssertEqual(FirmwareVersion("1.0.20-dirty"), FirmwareVersion("1.0.20-dirty"))
    }

    func testEqualVersions() {
        XCTAssertEqual(FirmwareVersion("1.0.20"), FirmwareVersion("1.0.20"))
        XCTAssertFalse(FirmwareVersion("1.0.20") < FirmwareVersion("1.0.20"))
        XCTAssertFalse(FirmwareVersion("1.0.20") > FirmwareVersion("1.0.20"))
        // A missing segment reads as 0.
        XCTAssertEqual(FirmwareVersion("1.0"), FirmwareVersion("1.0.0"))
    }

    func testMissingSegmentReadsAsZero() {
        XCTAssertLessThan(FirmwareVersion("1.0"), FirmwareVersion("1.0.1"))
        XCTAssertGreaterThan(FirmwareVersion("1.0.1"), FirmwareVersion("1.0"))
    }

    func testGarbageNeverCrashes() {
        // Non-numeric segments fall back to lexical ordering.
        XCTAssertLessThan(FirmwareVersion("apple"), FirmwareVersion("banana"))
        XCTAssertNotEqual(FirmwareVersion(""), FirmwareVersion("1.0"))
        XCTAssertEqual(FirmwareVersion("weird-build"), FirmwareVersion("weird-build"))
        // Pathological inputs order deterministically instead of trapping.
        _ = FirmwareVersion("....") < FirmwareVersion("1.-.3")
        _ = FirmwareVersion("v1.0.banana") < FirmwareVersion("1.0.20")
        _ = FirmwareVersion("+") < FirmwareVersion("-")
    }

    func testDescriptionKeepsRawString() {
        XCTAssertEqual(FirmwareVersion("1.0.20-dirty").description, "1.0.20-dirty")
        XCTAssertEqual(String(describing: FirmwareVersion("garbage")), "garbage")
    }
}
