import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import AbundanceDeviceKit

final class ScreenerTests: XCTestCase {
    override func tearDown() {
        ScreenerURLProtocol.handler = nil
        super.tearDown()
    }

    func testMomentsDecodeAndDateFromPhoneClock() async throws {
        // Shape from firmware tests/httpapi/moments_test.go.
        ScreenerURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/screener/moments")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token")
            return (200, "application/json", Data(#"""
            {"moments":[
              {"id":"0a1b2c3d-95000","age_ms":5000,"problems":["off_head","hands_out"],"hands":0.02,"width":384,"height":240},
              {"id":"0a1b2c3d-90000","age_ms":10000,"problems":["hands_out","sparkle"],"width":384,"height":240},
              {"id":"0a1b2c3d-1","problems":[],"width":8,"height":4}
            ]}
            """#.utf8))
        }
        let listedAt = Date(timeIntervalSince1970: 1_000_000)
        let screener = ScreenerManager(connection: testConnection(), now: { listedAt })

        let moments = try await screener.moments()

        XCTAssertEqual(moments.map(\.id), ["0a1b2c3d-95000", "0a1b2c3d-90000", "0a1b2c3d-1"])
        let first = moments[0]
        XCTAssertEqual(first.problems, [.offHead, .handsOut])
        XCTAssertEqual(first.worstProblem, .offHead)
        XCTAssertEqual(first.handsScore, 0.02)
        XCTAssertEqual(first.width, 384)
        XCTAssertEqual(first.height, 240)
        XCTAssertEqual(first.age, .milliseconds(5000))
        XCTAssertEqual(first.takenAt, listedAt.addingTimeInterval(-5))

        XCTAssertEqual(moments[1].problems, [.handsOut, .unknown("sparkle")])
        XCTAssertNil(moments[1].handsScore)
        XCTAssertEqual(moments[1].worstProblem, .handsOut)

        XCTAssertNil(moments[2].age)
        XCTAssertNil(moments[2].takenAt)
        XCTAssertNil(moments[2].worstProblem)
    }

    func testEmptyMoments() async throws {
        ScreenerURLProtocol.handler = { _ in (200, "application/json", Data(#"{"moments":[]}"#.utf8)) }
        let moments = try await ScreenerManager(connection: testConnection()).moments()
        XCTAssertTrue(moments.isEmpty)
    }

    func testProblemNamesRoundTrip() {
        let names = ["off_head", "covered", "dark", "blur", "hands_out", "static"]
        XCTAssertEqual(ScreenerProblem.severityOrder.map(\.rawValue), names)
        for name in names {
            XCTAssertEqual(ScreenerProblem(name).rawValue, name)
        }
        XCTAssertEqual(ScreenerProblem("blur"), .blurred)
        XCTAssertEqual(ScreenerProblem("static"), .pictureStill)
    }

    func testPictureFetchesJPEGAndDecodes() async throws {
        let jpeg = try Self.tinyJPEG()
        ScreenerURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/screener/moments/0a1b2c3d-95000")
            return (200, "image/jpeg", jpeg)
        }
        let screener = ScreenerManager(connection: testConnection())
        let data = try await screener.picture(of: "0a1b2c3d-95000")
        XCTAssertEqual(data, jpeg)
        let image = try await screener.image(of: "0a1b2c3d-95000")
        XCTAssertEqual(image.width, 8)
        XCTAssertEqual(image.height, 4)
    }

    func testGoneMomentIsNotFound() async throws {
        ScreenerURLProtocol.handler = { _ in
            (404, "application/json", Data(#"{"error":{"code":"not_found","message":"no such moment","retryable":false}}"#.utf8))
        }
        do {
            _ = try await ScreenerManager(connection: testConnection()).picture(of: "0a1b2c3d-1")
            XCTFail("expected not_found")
        } catch AbundanceError.device(let error) {
            XCTAssertEqual(error.code, .notFound)
            XCTAssertEqual(error.status, 404)
        }
    }

    func testMalformedIDRefusedWithoutRequest() async throws {
        ScreenerURLProtocol.handler = { request in
            XCTFail("unexpected request \(request)")
            return (500, "text/plain", Data())
        }
        let screener = ScreenerManager(connection: testConnection())
        for id in ["nope", "../peers", "0A1B2C3D-1", "0a1b2c3d-", "0a1b2c3d-1-2", "0a1b2c3-1", "0a1b2c3d-123456789012345678901"] {
            do {
                _ = try await screener.picture(of: id)
                XCTFail("expected not_found for \(id)")
            } catch AbundanceError.device(let error) {
                XCTAssertEqual(error.code, .notFound)
                XCTAssertEqual(error.status, 404)
            }
        }
        XCTAssertTrue(ScreenerManager.isValidID("0a1b2c3d-12345678901234567890"))
    }

    func testDecodeImageRejectsGarbage() {
        XCTAssertThrowsError(try ScreenerManager.decodeImage(Data("not a jpeg".utf8)))
    }

    // MARK: - Helpers

    private static func tinyJPEG() throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 8, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 4))
        let image = try XCTUnwrap(context.makeImage())
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func testConnection() -> DeviceConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScreenerURLProtocol.self]
        return DeviceConnection(
            baseURL: URL(string: "http://device.test")!,
            token: "token",
            session: URLSession(configuration: configuration)
        )
    }
}

private final class ScreenerURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, String, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            XCTFail("missing HTTP handler")
            return
        }
        let (status, contentType, data) = handler(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": contentType]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
