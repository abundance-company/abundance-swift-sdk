import XCTest
@testable import AbundanceDeviceKit

/// The RTT-compensation algorithm, against injected clocks and exchanges.
final class TimeSyncTests: XCTestCase {

    /// Recorded exchange requests plus a scripted monotonic clock.
    private final class Harness: @unchecked Sendable {
        let lock = NSLock()
        var requests: [AnchorRequest] = []
        var monotonic: [UInt64] = []
        var nextMonotonic: UInt64 = 0

        func record(_ request: AnchorRequest) {
            lock.lock()
            requests.append(request)
            lock.unlock()
        }

        /// Each call advances by `step` — a constant round trip.
        func tick(step: UInt64) -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            let value = nextMonotonic
            nextMonotonic += step
            return value
        }
    }

    private func makeSync(
        harness: Harness,
        roundTripNanoseconds: UInt64,
        unixNanoseconds: Int64 = 1_000_000_000_000
    ) -> TimeSync {
        TimeSync(
            exchange: { request in
                harness.record(request)
                return TimeAnchor(
                    timeSynced: true,
                    bootID: "boot-1",
                    utcUnixNanoseconds: request.unixNs,
                    fpgaNanoseconds: 42,
                    uncertaintyNanoseconds: request.uncertaintyNs
                )
            },
            unixEpochNanoseconds: { unixNanoseconds },
            // Two ticks per sample (start + finish) → the tick step is half
            // the observed round trip... no: start and finish are one step
            // apart, so the round trip IS the step.
            monotonicNanoseconds: { harness.tick(step: roundTripNanoseconds) }
        )
    }

    func testFirstSampleMeasuresPathWithOneSecondUncertainty() async throws {
        let harness = Harness()
        let sync = makeSync(harness: harness, roundTripNanoseconds: 8_000_000)
        let result = try await sync.sync(samples: 1)

        XCTAssertEqual(harness.requests.count, 1)
        // No prior RTT: no adjustment, 1 s declared uncertainty.
        XCTAssertEqual(harness.requests[0].unixNs, 1_000_000_000_000)
        XCTAssertEqual(harness.requests[0].uncertaintyNs, 1_000_000_000)
        XCTAssertEqual(result.roundTripNanoseconds, 8_000_000)
        XCTAssertEqual(result.bestRoundTripNanoseconds, 8_000_000)
        XCTAssertEqual(result.appliedAdjustmentNanoseconds, 0)
    }

    func testLaterSamplesAddHalfBestRoundTrip() async throws {
        let harness = Harness()
        let sync = makeSync(harness: harness, roundTripNanoseconds: 8_000_000)
        let result = try await sync.sync(samples: 3)

        XCTAssertEqual(harness.requests.count, 3)
        // Samples 2 and 3 offset the clock by half the best RTT and declare
        // that same half as uncertainty.
        XCTAssertEqual(harness.requests[1].unixNs, 1_000_000_000_000 + 4_000_000)
        XCTAssertEqual(harness.requests[1].uncertaintyNs, 4_000_000)
        XCTAssertEqual(harness.requests[2].uncertaintyNs, 4_000_000)
        XCTAssertEqual(result.appliedAdjustmentNanoseconds, 4_000_000)
        XCTAssertEqual(result.uncertaintyNanoseconds, 4_000_000)
    }

    func testBestRoundTripIsRememberedAcrossSyncs() async throws {
        let harness = Harness()
        let sync = makeSync(harness: harness, roundTripNanoseconds: 8_000_000)
        _ = try await sync.sync(samples: 1)
        _ = try await sync.sync(samples: 1)

        // The second sync's FIRST sample already carries the adjustment
        // learned by the first sync.
        XCTAssertEqual(harness.requests[1].unixNs, 1_000_000_000_000 + 4_000_000)
        XCTAssertEqual(harness.requests[1].uncertaintyNs, 4_000_000)
    }

    func testLastRoundTripSeedsTheNextSync() async throws {
        // Single-anchor ticks (maintainAnchors) must still correct each
        // other: the first sample of a later sync reports the last round
        // trip the previous sync measured.
        let harness = Harness()
        let sync = makeSync(harness: harness, roundTripNanoseconds: 8_000_000)
        _ = try await sync.sync(samples: 1)
        _ = try await sync.sync(samples: 1)
        _ = try await sync.sync(samples: 2)

        XCTAssertNil(harness.requests[0].previousRoundTripNs)
        XCTAssertEqual(harness.requests[1].previousRoundTripNs, 8_000_000)
        XCTAssertEqual(harness.requests[2].previousRoundTripNs, 8_000_000)
        XCTAssertEqual(harness.requests[3].previousRoundTripNs, 8_000_000)
    }

    func testMaintainAnchorsPostsOneAnchorPerTick() async throws {
        let harness = Harness()
        let sync = makeSync(harness: harness, roundTripNanoseconds: 8_000_000)
        let ticker = Task { await sync.maintainAnchors(every: .milliseconds(5)) }
        // Enough wall time for several ticks; the assertions stay loose.
        try await Task.sleep(for: .milliseconds(120))
        ticker.cancel()
        await ticker.value

        let requests = harness.requests
        XCTAssertGreaterThanOrEqual(requests.count, 2)
        // Never a burst: with a constant 8 ms path, every request after the
        // first carries that measured round trip and the tight adjustment —
        // which a fresh three-sample burst per tick would also do, so the
        // count is the discriminator: ticks × 1, not ticks × 3.
        XCTAssertNil(requests[0].previousRoundTripNs)
        for request in requests.dropFirst() {
            XCTAssertEqual(request.previousRoundTripNs, 8_000_000)
            XCTAssertEqual(request.uncertaintyNs, 4_000_000)
        }
        // Ticks are 5 ms apart over ~120 ms: a 3-sample burst per tick
        // would have produced well over 24 requests.
        XCTAssertLessThanOrEqual(requests.count, 30)
    }

    func testPreviousAnchorVerdictIsSurfaced() async throws {
        // The device reports what it did to the previous anchor; the
        // synchronization value carries the drop verdict of the last
        // response (nil when the response had none).
        let harness = Harness()
        let sync = TimeSync(
            exchange: { request in
                harness.record(request)
                let previous = request.previousRoundTripNs.map {
                    PreviousAnchor(roundTripNanoseconds: $0, uncertaintyNanoseconds: $0 / 2, dropped: $0 > 1_000_000_000)
                }
                return TimeAnchor(
                    timeSynced: true,
                    bootID: "boot-1",
                    utcUnixNanoseconds: request.unixNs,
                    fpgaNanoseconds: 42,
                    uncertaintyNanoseconds: request.uncertaintyNs,
                    previousAnchor: previous
                )
            },
            unixEpochNanoseconds: { 1_000_000_000_000 },
            monotonicNanoseconds: { harness.tick(step: 1_500_000_000) }
        )
        let first = try await sync.sync(samples: 1)
        XCTAssertNil(first.previousAnchorDropped)
        // A 1.5 s path: the device drops the anchor the next request reports.
        let second = try await sync.sync(samples: 1)
        XCTAssertEqual(harness.requests[1].previousRoundTripNs, 1_500_000_000)
        XCTAssertEqual(second.previousAnchorDropped, true)
    }

    func testLaterSamplesReportThePreviousRoundTrip() async throws {
        let harness = Harness()
        let sync = makeSync(harness: harness, roundTripNanoseconds: 8_000_000)
        _ = try await sync.sync(samples: 3)

        // Firmware 1.2 corrects the anchor it just stored from the round
        // trip the NEXT request reports; the first sample has none.
        XCTAssertNil(harness.requests[0].previousRoundTripNs)
        XCTAssertEqual(harness.requests[1].previousRoundTripNs, 8_000_000)
        XCTAssertEqual(harness.requests[2].previousRoundTripNs, 8_000_000)
    }

    func testAnchorRequestWireOmitsPreviousRoundTripUntilMeasured() throws {
        let first = try JSONEncoder.abundance.encode(AnchorRequest(unixNs: 1, uncertaintyNs: 2))
        let firstObject = try XCTUnwrap(JSONSerialization.jsonObject(with: first) as? [String: Any])
        XCTAssertEqual(Set(firstObject.keys), ["unix_ns", "uncertainty_ns"])

        let later = try JSONEncoder.abundance.encode(
            AnchorRequest(unixNs: 1, uncertaintyNs: 2, previousRoundTripNs: 300_000_000)
        )
        let laterObject = try XCTUnwrap(JSONSerialization.jsonObject(with: later) as? [String: Any])
        XCTAssertEqual(laterObject["previous_round_trip_ns"] as? Int, 300_000_000)
    }

    func testRejectedAnchorThrows() async {
        let sync = TimeSync(
            exchange: { request in
                TimeAnchor(
                    timeSynced: false,
                    bootID: "b",
                    utcUnixNanoseconds: request.unixNs,
                    fpgaNanoseconds: 0,
                    uncertaintyNanoseconds: request.uncertaintyNs
                )
            },
            unixEpochNanoseconds: { 1 },
            monotonicNanoseconds: { 0 }
        )
        do {
            _ = try await sync.sync()
            XCTFail("expected rejection")
        } catch let error as TimeSynchronizationError {
            XCTAssertEqual(error, .rejected)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testInvalidSampleCountThrows() async {
        let sync = TimeSync(
            exchange: { _ in
                XCTFail("must not exchange")
                throw TimeSynchronizationError.rejected
            },
            unixEpochNanoseconds: { 1 },
            monotonicNanoseconds: { 0 }
        )
        do {
            _ = try await sync.sync(samples: 0)
            XCTFail("expected invalidSampleCount")
        } catch let error as TimeSynchronizationError {
            XCTAssertEqual(error, .invalidSampleCount)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }
}
