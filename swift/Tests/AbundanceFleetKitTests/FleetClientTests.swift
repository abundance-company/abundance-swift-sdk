import Foundation
import XCTest
import AbundanceDeviceKit
@testable import AbundanceFleetKit

final class FleetClientTests: XCTestCase {
    override func tearDown() {
        FleetAPIURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - Firmware check

    func testCheckFirmwareSendsBearerAndUnwrapsEnvelope() async throws {
        FleetAPIURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/fleet/firmware/latest")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer fleet-token")
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            XCTAssertEqual(components.queryItems?.first { $0.name == "device_id" }?.value, "dev-1")
            XCTAssertEqual(
                components.queryItems?.first { $0.name == "firmware_version" }?.value,
                "1.0.18"
            )
            return (200, self.firmwareCheckJSON(current: self.entryJSON(version: "1.0.18")), [:])
        }

        let check = try await makeClient().checkFirmware(deviceID: "dev-1", firmwareVersion: "1.0.18")

        XCTAssertEqual(check.board, "a4-nanopi")
        XCTAssertTrue(check.updateAvailable)
        XCTAssertEqual(check.current?.version, "1.0.18")
        XCTAssertEqual(check.latest.version, "1.0.20")
        // The wire carries no per-entry board; decoding injects the top-level one.
        XCTAssertEqual(check.current?.board, "a4-nanopi")
        XCTAssertEqual(check.latest.board, "a4-nanopi")
        XCTAssertEqual(check.latest.bundleSHA256, String(repeating: "a", count: 64))
        XCTAssertEqual(
            check.latest.bundleURL.absoluteString,
            "https://fleet.test/bundles/abundance-1.0.20.tar.gz"
        )
        XCTAssertTrue(check.latest.critical)
        XCTAssertEqual(check.latest.notes, "Fixes the row writer.")
    }

    func testCheckFirmwareAcceptsNullCurrent() async throws {
        FleetAPIURLProtocol.handler = { _ in
            (200, self.firmwareCheckJSON(current: "null"), [:])
        }

        let check = try await makeClient().checkFirmware(deviceID: "dev-1", firmwareVersion: "1.0.20-dirty")

        XCTAssertNil(check.current)
        XCTAssertEqual(check.latest.version, "1.0.20")
    }

    func testErrorEnvelopeThrowsCloudErrorWithMessage() async throws {
        FleetAPIURLProtocol.handler = { _ in
            (401, Data(#"{"success":false,"error":{"message":"invalid fleet token"}}"#.utf8), [:])
        }

        do {
            _ = try await makeClient().checkFirmware(deviceID: "dev-1", firmwareVersion: "1.0.18")
            XCTFail("error envelope was accepted")
        } catch AbundanceFleetError.cloud(let message) {
            XCTAssertEqual(message, "invalid fleet token")
        }
    }

    func testNonEnvelopeErrorBodyThrowsUnexpectedStatus() async throws {
        FleetAPIURLProtocol.handler = { _ in
            (502, Data("<html>bad gateway</html>".utf8), [:])
        }

        do {
            _ = try await makeClient().checkFirmware(deviceID: "dev-1", firmwareVersion: "1.0.18")
            XCTFail("non-envelope error body was accepted")
        } catch AbundanceError.unexpectedStatus(let status) {
            XCTAssertEqual(status, 502)
        }
    }

    // MARK: - checkForUpdate(using:)

    func testCheckForUpdateReadsPairedRecordAndReturnsNilWithoutOne() async throws {
        let suiteName = "abundance.tests.fleet-check-for-update"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = PairedDeviceStore(defaults: defaults)

        // No record: no request leaves the phone.
        FleetAPIURLProtocol.handler = { request in
            XCTFail("unexpected request without a paired record: \(request.url?.absoluteString ?? "nil")")
            return (500, Data(), [:])
        }
        let none = try await makeClient().checkForUpdate(using: store)
        XCTAssertNil(none)

        store.record(PairedDeviceRecord(
            deviceID: "dev-9",
            factoryUUID: nil,
            firmwareVersion: "1.0.18"
        ))
        FleetAPIURLProtocol.handler = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
            XCTAssertEqual(components.queryItems?.first { $0.name == "device_id" }?.value, "dev-9")
            XCTAssertEqual(
                components.queryItems?.first { $0.name == "firmware_version" }?.value,
                "1.0.18"
            )
            return (200, self.firmwareCheckJSON(current: "null"), [:])
        }
        let check = try await makeClient().checkForUpdate(using: store)
        XCTAssertEqual(check?.latest.version, "1.0.20")
    }

    // MARK: - Fixtures

    private func makeClient() -> AbundanceFleetClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FleetAPIURLProtocol.self]
        return AbundanceFleetClient(
            baseURL: URL(string: "https://fleet.test")!,
            token: "fleet-token",
            session: URLSession(configuration: configuration)
        )
    }

    private func entryJSON(version: String) -> String {
        #"{"version":"\#(version)","bundle_sha256":"\#(String(repeating: "a", count: 64))","bundle_bytes":1024,"bundle_url":"https://fleet.test/bundles/abundance-\#(version).tar.gz","signature_url":"https://fleet.test/bundles/abundance-\#(version).tar.gz.sig","notes":"Fixes the row writer.","critical":true,"released_at":"2026-08-01T00:00:00Z"}"#
    }

    private func firmwareCheckJSON(current: String) -> Data {
        let latest = entryJSON(version: "1.0.20")
        return Data(#"{"success":true,"data":{"board":"a4-nanopi","current":\#(current),"latest":\#(latest),"update_available":true}}"#.utf8)
    }
}

private final class FleetAPIURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data, [String: String]))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            XCTFail("missing HTTP handler")
            return
        }
        let (status, data, headers) = handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
