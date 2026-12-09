import XCTest
@testable import AbundanceSample

final class FirmwareUpdateStateTests: XCTestCase {
    func testStartsByChoosingFiles() {
        XCTAssertEqual(
            selectFirmwareUpdateAction(hasBundle: false, hasSignature: false, awaitsResult: false, isBusy: false),
            .chooseFiles
        )
    }

    func testBundleWithoutSignatureStillNeedsFiles() {
        XCTAssertEqual(
            selectFirmwareUpdateAction(hasBundle: true, hasSignature: false, awaitsResult: false, isBusy: false),
            .chooseFiles
        )
    }

    func testBundleAndSignatureOfferSend() {
        XCTAssertEqual(
            selectFirmwareUpdateAction(hasBundle: true, hasSignature: true, awaitsResult: false, isBusy: false),
            .send
        )
    }

    func testAfterSendOffersResultCheck() {
        XCTAssertEqual(
            selectFirmwareUpdateAction(hasBundle: true, hasSignature: true, awaitsResult: true, isBusy: false),
            .checkResult
        )
    }

    func testBusyHidesActions() {
        XCTAssertEqual(
            selectFirmwareUpdateAction(hasBundle: true, hasSignature: true, awaitsResult: true, isBusy: true),
            .none
        )
        XCTAssertEqual(
            selectFirmwareUpdateAction(hasBundle: true, hasSignature: true, awaitsResult: false, isBusy: true),
            .none
        )
    }
}
