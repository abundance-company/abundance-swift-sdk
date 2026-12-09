import XCTest
@testable import AbundanceDeviceKit

/// Found on hardware 2026-11-16: the A4's wall clock ran ~3 months behind
/// (no RTC, no NTP), so `token_expires_at` (device now + 720 h) landed in the
/// past on the phone's clock and every token looked expired.
final class DeviceClockTests: XCTestCase {
    func testHTTPDateHeaderParses() throws {
        let d = try XCTUnwrap(DeviceConnection.httpDateFormatter.date(from: "Sat, 15 Aug 2026 01:36:41 GMT"))
        XCTAssertEqual(d.timeIntervalSince1970, 1_786_757_801, accuracy: 0.5)
    }

    func testExpiryIsRebasedOntoLocalClock() throws {
        let deviceNow = try XCTUnwrap(DeviceConnection.httpDateFormatter.date(from: "Sat, 15 Aug 2026 01:36:41 GMT"))
        let localNow = Date(timeIntervalSince1970: 1_794_800_000) // 2026-11-16, the phone's real time
        let expiresOnDevice = Int64(deviceNow.timeIntervalSince1970) + 720 * 3600
        let local = DeviceConnection.localDate(forDeviceUnixSeconds: expiresOnDevice, deviceNow: deviceNow, localNow: localNow)
        XCTAssertEqual(local.timeIntervalSince(localNow), 720 * 3600, accuracy: 1)
        XCTAssertGreaterThan(local, localNow)
    }

    func testWithoutDeviceClockTheValueIsKept() {
        let local = DeviceConnection.localDate(forDeviceUnixSeconds: 1_789_349_790, deviceNow: nil, localNow: Date())
        XCTAssertEqual(local.timeIntervalSince1970, 1_789_349_790)
    }
}
