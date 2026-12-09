import Foundation
import XCTest
import AbundanceDeviceKit
@testable import AbundanceFleetKit

final class PairedDeviceStoreTests: XCTestCase {
    private let suiteName = "abundance.tests.paired-device-store"

    private var defaults: UserDefaults {
        UserDefaults(suiteName: suiteName)!
    }

    override func setUp() {
        super.setUp()
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testRoundTrip() {
        let store = PairedDeviceStore(defaults: defaults)
        XCTAssertNil(store.load())

        let record = PairedDeviceRecord(
            deviceID: "dev-1",
            factoryUUID: "abcdef0123456789",
            firmwareVersion: "1.0.20",
            recordedAt: Date()
        )
        store.record(record)
        XCTAssertEqual(store.load(), record)

        // A second store over the same suite sees the same record.
        XCTAssertEqual(PairedDeviceStore(defaults: defaults).load(), record)

        store.clear()
        XCTAssertNil(store.load())
    }

    func testNilFactoryUUIDRoundTrips() {
        let store = PairedDeviceStore(defaults: defaults)
        store.record(PairedDeviceRecord(
            deviceID: "dev-2",
            factoryUUID: nil,
            firmwareVersion: "1.0.18-dirty"
        ))

        let loaded = store.load()
        XCTAssertEqual(loaded?.deviceID, "dev-2")
        XCTAssertNil(loaded?.factoryUUID)
        XCTAssertEqual(loaded?.firmwareVersion, "1.0.18-dirty")
    }

    func testRecordReplacesPreviousRecord() {
        let store = PairedDeviceStore(defaults: defaults)
        store.record(PairedDeviceRecord(deviceID: "dev-1", factoryUUID: nil, firmwareVersion: "1.0.18"))
        store.record(PairedDeviceRecord(deviceID: "dev-1", factoryUUID: nil, firmwareVersion: "1.0.20"))
        XCTAssertEqual(store.load()?.firmwareVersion, "1.0.20")
    }
}
