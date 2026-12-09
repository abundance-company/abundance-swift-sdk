import Foundation
import XCTest
@testable import AbundanceDeviceKit

final class UpgradeTransportTests: XCTestCase {
    override func tearDown() {
        UpgradeURLProtocol.handler = nil
        super.tearDown()
    }

    /// The device's `POST /v1/time` confirmation.
    private static let anchorReply = Data(#"{"time_synced":true,"boot_id":"b","utc_unix_ns":1,"fpga_ns":2,"uncertainty_ns":1000000000}"#.utf8)

    func testSendFirmwareBundleSendsTimeThenReturnsReceipt() async throws {
        let bundleData = Data("bundle bytes".utf8)
        let log = RequestLog()

        UpgradeURLProtocol.handler = { request in
            log.append("\(request.httpMethod ?? "") \(request.url?.path ?? "")")
            if request.url?.path == "/v1/time" {
                XCTAssertEqual(request.httpMethod, "POST")
                return (200, Self.anchorReply)
            }
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.path, "/v1/update/bundle")
            XCTAssertNil(request.value(forHTTPHeaderField: "Content-Type"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Bundle-Signature"), "base64-signature")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), "12")
            return (200, Data(#"{"sha256":"abc","size":12}"#.utf8))
        }

        let progressRecorder = UpgradeProgressRecorder()
        let maintenance = Maintenance(connection: testConnection())
        let receipt = try await maintenance.sendFirmwareBundle(
            bundleData: bundleData,
            signature: "base64-signature",
            reportProgress: progressRecorder.record
        )

        XCTAssertEqual(receipt, FirmwareBundleReceipt(sha256: "abc", size: 12))
        // The time goes first so the device can date the bundle's arrival.
        let calls = log.snapshot()
        XCTAssertEqual(calls.last, "PUT /v1/update/bundle")
        XCTAssertTrue(calls.dropLast().allSatisfy { $0 == "POST /v1/time" })
        XCTAssertFalse(calls.dropLast().isEmpty)
        let progress = progressRecorder.snapshot()
        XCTAssertEqual(progress.first?.sentBytes, 0)
        XCTAssertEqual(progress.first?.totalBytes, 12)
        XCTAssertEqual(progress.last?.sentBytes, 12)
        XCTAssertEqual(progress.last?.totalBytes, 12)
    }

    func testSendFirmwareBundleStillUploadsWhenTimeFails() async throws {
        UpgradeURLProtocol.handler = { request in
            if request.url?.path == "/v1/time" {
                return (500, Data(#"{"error":{"code":"internal","message":"x","retryable":false}}"#.utf8))
            }
            return (200, Data(#"{"sha256":"abc","size":12}"#.utf8))
        }
        let maintenance = Maintenance(connection: testConnection())
        let receipt = try await maintenance.sendFirmwareBundle(bundleData: Data("bundle bytes".utf8), signature: "s")
        XCTAssertEqual(receipt.sha256, "abc")
    }

    func testAlreadyAttemptedCarriesPreviousAttempt() async throws {
        UpgradeURLProtocol.handler = { request in
            if request.url?.path == "/v1/time" { return (200, Self.anchorReply) }
            return (409, Data(#"{"error":{"code":"update_already_attempted","message":"this exact upgrade bundle was already attempted","retryable":false,"details":{"bundle_sha256":"abc","bundle_version":"1.3.6","status":"install_failed"}}}"#.utf8))
        }
        let maintenance = Maintenance(connection: testConnection())
        do {
            _ = try await maintenance.sendFirmwareBundle(bundleData: Data("x".utf8), signature: "s")
            XCTFail("expected update_already_attempted")
        } catch AbundanceError.device(let error) {
            XCTAssertEqual(error.code, .updateAlreadyAttempted)
            let previous = try XCTUnwrap(PreviousUpdateAttempt(error))
            XCTAssertEqual(previous.bundleSHA256, "abc")
            XCTAssertEqual(previous.bundleVersion, "1.3.6")
            XCTAssertEqual(previous.status, .installFailed)
        }
        XCTAssertNil(PreviousUpdateAttempt(DeviceError(status: 409, code: .recordingActive, message: "", retryable: true)))
    }

    func testLastUpdateResultDecodesFullVerdict() async throws {
        UpgradeURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/update/last-result")
            return (200, Data(#"""
            {"device_id":"0a1b2c3d","factory_uuid":"fu","hostname":"a4-0a1b","status":"success",
             "bundle_sha256":"bundle","bundle_version":"1.3.6","previous_version":"1.3.5","installed_version":"1.3.6",
             "bundle_number":41,"previous_number":40,"installed_number":41,"error":"",
             "attempts":1,"bundle_received_utc":"2026-11-14T09:30:00Z",
             "updater_version":"1.3.5","uptime_seconds":12.5,"wallclock":"1970-01-01T00:00:12Z"}
            """#.utf8))
        }

        let fetched = try await Maintenance(connection: testConnection()).lastUpdateResult()
        let result = try XCTUnwrap(fetched)
        XCTAssertEqual(result.deviceID, "0a1b2c3d")
        XCTAssertEqual(result.factoryUUID, "fu")
        XCTAssertEqual(result.status, .success)
        XCTAssertTrue(result.deviceRunsBundle)
        XCTAssertEqual(result.bundleBuild, FirmwareBuild(version: "1.3.6", number: 41))
        XCTAssertEqual(result.previousBuild.number, 40)
        XCTAssertEqual(result.installedBuild.description, "1.3.6 (41)")
        XCTAssertEqual(result.attempts, 1)
        XCTAssertFalse(result.confirmed)
        XCTAssertEqual(result.bundleReceivedUTC, "2026-11-14T09:30:00Z")
        XCTAssertEqual(result.bundleReceivedDate, Date(timeIntervalSince1970: 1_794_648_600))
        XCTAssertEqual(result.uptimeSeconds, 12.5)
    }

    func testLastUpdateResultDecodesSparseCardVerdict() throws {
        // Card verdicts omit numbers for builds from before numbering, and
        // the receipt date; the firmware's own test serves just two fields.
        let sparse = try JSONDecoder.abundance.decode(
            UpdateResult.self,
            from: Data(#"{"status":"install_failed","bundle_sha256":"abc"}"#.utf8)
        )
        XCTAssertEqual(sparse.status, .installFailed)
        XCTAssertEqual(sparse.bundleSHA256, "abc")
        XCTAssertNil(sparse.bundleNumber)
        XCTAssertNil(sparse.bundleReceivedUTC)
        XCTAssertNil(sparse.bundleReceivedDate)
        XCTAssertNil(sparse.factoryUUID)
        XCTAssertFalse(sparse.deviceRunsBundle)

        let confirmed = try JSONDecoder.abundance.decode(
            UpdateResult.self,
            from: Data(#"{"status":"already_current","bundle_version":"1.3.6","bundle_number":0,"confirmed":true,"attempts":2}"#.utf8)
        )
        XCTAssertEqual(confirmed.status, .alreadyCurrent)
        XCTAssertTrue(confirmed.confirmed)
        XCTAssertTrue(confirmed.deviceRunsBundle)
        XCTAssertNil(confirmed.bundleNumber, "0 means no number")
        XCTAssertEqual(confirmed.attempts, 2)
    }

    func testLastUpdateResultIsNilBeforeAnyAttempt() async throws {
        UpgradeURLProtocol.handler = { _ in
            (404, Data(#"{"error":{"code":"not_found","message":"no update attempt result","retryable":false}}"#.utf8))
        }
        let result = try await Maintenance(connection: testConnection()).lastUpdateResult()
        XCTAssertNil(result)
    }

    func testUpdateStatusDecodesEveryValue() throws {
        let all: [String: UpdateStatus] = [
            "success": .success, "multiple_bundles": .multipleBundles,
            "missing_signature": .missingSignature, "signature_invalid": .signatureInvalid,
            "ingest_failed": .ingestFailed, "manifest_invalid": .manifestInvalid,
            "extract_failed": .extractFailed, "install_failed": .installFailed,
            "already_current": .alreadyCurrent, "card_older": .cardOlder,
        ]
        for (raw, status) in all {
            XCTAssertEqual(UpdateStatus(raw), status)
            XCTAssertEqual(status.rawValue, raw)
        }
        let unknown = try JSONDecoder.abundance.decode(UpdateStatus.self, from: Data(#""rollback_pending""#.utf8))
        XCTAssertEqual(unknown, .unknown("rollback_pending"))
        XCTAssertEqual(unknown.rawValue, "rollback_pending")
    }

    func testSignedBundleChecksExpectedHash() async throws {
        UpgradeURLProtocol.handler = { request in
            if request.url?.path == "/v1/time" { return (200, Self.anchorReply) }
            return (200, Data(#"{"sha256":"deadbeef","size":12}"#.utf8))
        }
        let maintenance = Maintenance(connection: testConnection())
        let unchecked = SignedFirmwareBundle(bundleData: Data("bundle bytes".utf8), signature: "s")
        let receipt = try await maintenance.sendFirmwareBundle(unchecked)
        XCTAssertEqual(receipt.sha256, "deadbeef")

        let checked = SignedFirmwareBundle(bundleData: Data("bundle bytes".utf8), signature: "s", expectedSHA256: "abc")
        do {
            _ = try await maintenance.sendFirmwareBundle(checked)
            XCTFail("expected hashMismatch")
        } catch let AbundanceError.hashMismatch(_, expected, computed) {
            XCTAssertTrue(expected.contains("abc"))
            XCTAssertTrue(computed.contains("deadbeef"))
        }

        let matching = SignedFirmwareBundle(bundleData: Data("bundle bytes".utf8), signature: "s", expectedSHA256: "DEADBEEF")
        _ = try await maintenance.sendFirmwareBundle(matching)
    }

    func testSendFirmwareBundleThrowsHashMismatchOnReceiptDivergence() async throws {
        UpgradeURLProtocol.handler = { request in
            if request.url?.path == "/v1/time" { return (200, Self.anchorReply) }
            return (200, Data(#"{"sha256":"deadbeef","size":12}"#.utf8))
        }

        let bundle = try verifiedBundle()
        let maintenance = Maintenance(connection: testConnection())
        do {
            try await maintenance.sendFirmwareBundle(bundle)
            XCTFail("expected hashMismatch")
        } catch let AbundanceError.hashMismatch(artifact, expected, computed) {
            XCTAssertEqual(artifact, "abundance-1.0.1.tar.gz")
            XCTAssertTrue(expected.contains("abc"))
            XCTAssertTrue(computed.contains("deadbeef"))
        }
    }

    func testSendFirmwareBundleAcceptsMatchingReceipt() async throws {
        UpgradeURLProtocol.handler = { request in
            if request.url?.path == "/v1/time" { return (200, Self.anchorReply) }
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Bundle-Signature"), "base64-signature")
            return (200, Data(#"{"sha256":"ABC","size":12}"#.utf8))
        }
        let maintenance = Maintenance(connection: testConnection())
        try await maintenance.sendFirmwareBundle(try verifiedBundle())
    }

    private func verifiedBundle() throws -> VerifiedFirmwareBundle {
        let release = FirmwareRelease(
            board: "a4-nanopi",
            version: "1.0.1",
            bundleSHA256: "abc",
            bundleBytes: 12,
            bundleURL: try XCTUnwrap(URL(string: "https://releases.test/abundance-1.0.1.tar.gz")),
            signatureURL: try XCTUnwrap(URL(string: "https://releases.test/abundance-1.0.1.tar.gz.sig")),
            releasedAt: "2026-08-03T00:00:00Z"
        )
        return VerifiedFirmwareBundle(
            release: release,
            bundleData: Data("bundle bytes".utf8),
            signature: "base64-signature"
        )
    }

    private func testConnection() -> DeviceConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UpgradeURLProtocol.self]
        return DeviceConnection(
            baseURL: URL(string: "http://device.test")!,
            token: "token",
            session: URLSession(configuration: configuration)
        )
    }
}

private final class RequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []

    func append(_ value: String) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }

    func snapshot() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private final class UpgradeProgressRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(sentBytes: Int64, totalBytes: Int64)] = []

    func record(sentBytes: Int64, totalBytes: Int64) {
        lock.lock()
        values.append((sentBytes, totalBytes))
        lock.unlock()
    }

    func snapshot() -> [(sentBytes: Int64, totalBytes: Int64)] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }
}

private final class UpgradeURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            XCTFail("missing HTTP handler")
            return
        }
        let (status, data) = handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
