import Foundation
import XCTest
@testable import AbundanceDeviceKit

final class DeviceEventsTests: XCTestCase {
    private static let snapshotLine = #"data: {"v":1,"seq":1,"ts":1.0,"data":{"type":"snapshot","reason":"x","snapshot":{"meta":{"device_uptime_s":1,"time_synced":true},"thermal":{"zones":[],"max_c":40,"throttled":false,"sampled_uptime_s":1}}}}"#

    override func setUp() {
        super.setUp()
        EventsURLProtocol.reset()
    }

    func test401UnauthorizedEndsStreamWithoutRetry() async throws {
        EventsURLProtocol.script = [.status(401, Data(#"{"error":{"code":"unauthorized","message":"token expired","retryable":false}}"#.utf8))]
        let sleeps = Sleeps()
        let events = try await collectToEnd(DeviceEvents(broadcaster: broadcaster(sleeps)))

        XCTAssertEqual(events.count, 1)
        guard case .ended(let error)? = events.first else { return XCTFail("expected .ended, got \(events)") }
        XCTAssertEqual(error.deviceCode, .unauthorized)
        XCTAssertEqual(EventsURLProtocol.requests.count, 1)
        XCTAssertEqual(sleeps.recorded, [])
    }

    func test403CapabilityDeniedEndsStreamWithoutRetry() async throws {
        EventsURLProtocol.script = [.status(403, Data(#"{"error":{"code":"capability_denied","message":"needs metrics","retryable":false}}"#.utf8))]
        let sleeps = Sleeps()
        let events = try await collectToEnd(DeviceEvents(broadcaster: broadcaster(sleeps)))

        guard events.count == 1, case .ended(let error) = events[0] else { return XCTFail("expected one .ended, got \(events)") }
        XCTAssertEqual(error.deviceCode, .capabilityDenied)
        XCTAssertEqual(sleeps.recorded, [])
    }

    func test401WithoutErrorEnvelopeEndsStream() async throws {
        EventsURLProtocol.script = [.status(401, Data("unauthorized".utf8))]
        let events = try await collectToEnd(DeviceEvents(broadcaster: broadcaster(Sleeps())))

        guard events.count == 1, case .ended(.unexpectedStatus(401)) = events[0] else {
            return XCTFail("expected .ended(.unexpectedStatus(401)), got \(events)")
        }
    }

    func test401WithUnknownErrorCodeEndsStreamWithoutRetry() async throws {
        EventsURLProtocol.script = [.status(401, Data(#"{"error":{"code":"token_revoked","message":"x","retryable":false}}"#.utf8))]
        let sleeps = Sleeps()
        let events = try await collectToEnd(DeviceEvents(broadcaster: broadcaster(sleeps)))

        guard events.count == 1, case .ended(.device(let error)) = events[0] else {
            return XCTFail("expected one .ended, got \(events)")
        }
        XCTAssertEqual(error.status, 401)
        XCTAssertEqual(sleeps.recorded, [])
    }

    func testSubscribeAfterEndedReconnectsWithCurrentToken() async throws {
        EventsURLProtocol.script = [
            .status(401, Data(#"{"error":{"code":"unauthorized","message":"token expired","retryable":false}}"#.utf8)),
            .stream(lines: [Self.snapshotLine], fail: nil),
        ]
        let connection = Self.connection()
        let events = DeviceEvents(broadcaster: EventBroadcaster(connection: connection, sleep: Sleeps().sleep))

        _ = try await collectToEnd(events)
        await connection.setToken("fresh")
        let second = try await collect(events, count: 2)

        guard case .connected = second[0], case .snapshot = second[1] else { return XCTFail("got \(second)") }
        XCTAssertEqual(EventsURLProtocol.requests.map { $0.value(forHTTPHeaderField: "Authorization") }, ["Bearer token", "Bearer fresh"])
    }

    /// When a stream ends, its subscriber is removed asynchronously. A
    /// subscriber added to the broadcaster right after the end, whether or
    /// not that removal has run, starts a new connection.
    func testBroadcasterAddRightAfterEndedStartsNewConnection() async throws {
        EventsURLProtocol.script = [
            .status(401, Data(#"{"error":{"code":"unauthorized","message":"token expired","retryable":false}}"#.utf8)),
            .stream(lines: [Self.snapshotLine], fail: nil),
        ]
        let connection = Self.connection()
        let broadcaster = EventBroadcaster(connection: connection, sleep: Sleeps().sleep)

        let (first, firstContinuation) = AsyncStream<AbundanceEvent>.makeStream()
        await broadcaster.add(UUID(), firstContinuation)
        _ = try await withTimeout { for await _ in first {} }
        await connection.setToken("fresh")

        let (second, secondContinuation) = AsyncStream<AbundanceEvent>.makeStream()
        await broadcaster.add(UUID(), secondContinuation)
        let event = try await withTimeout {
            var iterator = second.makeAsyncIterator()
            return await iterator.next()
        }
        guard case .connected? = event else { return XCTFail("expected .connected, got \(String(describing: event))") }
    }

    func testBackoffResetsAfterSuccessfulConnect() async throws {
        EventsURLProtocol.script = [
            .fail, .fail,
            .stream(lines: [Self.snapshotLine], fail: URLError(.networkConnectionLost)),
            .fail,
        ]
        let sleeps = Sleeps(parkAfter: 4)
        let stream = DeviceEvents(broadcaster: broadcaster(sleeps)).subscribe()
        let task = Task { for await _ in stream {} }
        defer { task.cancel() }

        try await waitUntil { sleeps.recorded.count == 4 }
        XCTAssertEqual(sleeps.recorded, [.seconds(1), .seconds(2), .seconds(1), .seconds(2)])
    }

    func testTransportErrorAnd500And404KeepReconnecting() async throws {
        EventsURLProtocol.script = [.fail, .status(500, Data("boom".utf8)), .status(404, Data())]
        let sleeps = Sleeps(parkAfter: 3)
        let events = try await collect(DeviceEvents(broadcaster: broadcaster(sleeps)), count: 3)

        for event in events {
            guard case .disconnected(let reason) = event, reason != nil else { return XCTFail("got \(events)") }
        }
        try await waitUntil { sleeps.recorded.count == 3 }
        XCTAssertEqual(sleeps.recorded, [.seconds(1), .seconds(2), .seconds(4)])
    }

    // MARK: - Helpers

    private static func connection() -> DeviceConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [EventsURLProtocol.self]
        return DeviceConnection(
            baseURL: URL(string: "http://device.test")!,
            token: "token",
            session: URLSession(configuration: configuration)
        )
    }

    private func broadcaster(_ sleeps: Sleeps) -> EventBroadcaster {
        EventBroadcaster(connection: Self.connection(), sleep: sleeps.sleep)
    }

    /// Iterates until the stream finishes on its own; fails after 1 s.
    private func collectToEnd(_ events: DeviceEvents) async throws -> [AbundanceEvent] {
        try await withTimeout {
            var out: [AbundanceEvent] = []
            for await event in events.subscribe() { out.append(event) }
            return out
        }
    }

    private func collect(_ events: DeviceEvents, count: Int) async throws -> [AbundanceEvent] {
        try await withTimeout {
            var out: [AbundanceEvent] = []
            for await event in events.subscribe() {
                out.append(event)
                if out.count == count { break }
            }
            return out
        }
    }

    private func withTimeout<T: Sendable>(_ body: @escaping @Sendable () async -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { await body() }
            group.addTask {
                try await Task.sleep(for: .seconds(1))
                throw TimedOut()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func waitUntil(_ condition: @escaping @Sendable () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(1)
        while !condition() {
            if ContinuousClock.now > deadline { throw TimedOut() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private struct TimedOut: Error {}
}

/// Records each backoff duration. Sleeps before number `parkAfter`
/// return at once. Sleep number `parkAfter` and every later one (every
/// sleep when `parkAfter` is 0) suspends for an hour, which holds the
/// reconnect loop still until the test cancels it.
private final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var durations: [Duration] = []
    private let parkAfter: Int

    init(parkAfter: Int = 0) { self.parkAfter = parkAfter }

    var recorded: [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return durations
    }

    private func record(_ duration: Duration) -> Int {
        lock.withLock {
            durations.append(duration)
            return durations.count
        }
    }

    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in
            if record(duration) >= parkAfter { try await Task.sleep(for: .seconds(3600)) }
        }
    }
}

private final class EventsURLProtocol: URLProtocol {
    enum Step {
        case status(Int, Data)
        case stream(lines: [String], fail: URLError?)
        case fail
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var steps: [Step] = []
    nonisolated(unsafe) private static var seen: [URLRequest] = []

    static var script: [Step] {
        get { lock.lock(); defer { lock.unlock() }; return steps }
        set { lock.lock(); steps = newValue; lock.unlock() }
    }

    static var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }

    static func reset() {
        lock.lock()
        steps = []
        seen = []
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.seen.append(request)
        let step = Self.steps.isEmpty ? Step.fail : Self.steps.removeFirst()
        Self.lock.unlock()

        switch step {
        case .fail:
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
        case .status(let status, let body):
            respond(status)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        case .stream(let lines, let failure):
            respond(200)
            client?.urlProtocol(self, didLoad: Data(lines.map { $0 + "\n\n" }.joined().utf8))
            if let failure {
                client?.urlProtocol(self, didFailWithError: failure)
            } else {
                client?.urlProtocolDidFinishLoading(self)
            }
        }
    }

    private func respond(_ status: Int) {
        // Without a Content-Type, URLSession holds the response back to sniff
        // 512 bytes, and a short stream that then drops never reports its 200.
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": status == 200 ? "text/event-stream" : "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    }

    override func stopLoading() {}
}
