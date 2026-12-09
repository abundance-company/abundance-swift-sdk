import Foundation

/// The live event stream (`GET /v1/events`, SSE). Requires `metrics`.
///
/// Multi-observer: every `subscribe()` gets its own stream fed from one
/// shared connection, which opens with the first subscriber and closes after
/// the last one cancels. Reconnects automatically with 1 s → 60 s backoff;
/// every (re)connect starts with a fresh full snapshot. On 401 or 403 it
/// stops instead. Every subscriber gets `.ended`, then that subscriber's
/// stream finishes.
public struct DeviceEvents: Sendable {
    private let broadcaster: EventBroadcaster

    init(broadcaster: EventBroadcaster) {
        self.broadcaster = broadcaster
    }

    /// Subscribe by iterating; cancel by ending the loop.
    public func subscribe() -> AsyncStream<AbundanceEvent> {
        AsyncStream(bufferingPolicy: .bufferingNewest(256)) { continuation in
            let id = UUID()
            let broadcaster = broadcaster
            continuation.onTermination = { _ in
                Task { await broadcaster.remove(id) }
            }
            Task { await broadcaster.add(id, continuation) }
        }
    }

    /// The most recent snapshot seen on the stream, from any frame kind.
    public func latestSnapshot() async -> DeviceSnapshot? {
        await broadcaster.latest
    }
}

/// One shared SSE connection fanned out to every subscriber.
actor EventBroadcaster {
    private let connection: DeviceConnection
    private var continuations: [UUID: AsyncStream<AbundanceEvent>.Continuation] = [:]
    private var pump: Task<Void, Never>?
    private(set) var latest: DeviceSnapshot?
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
        connection: DeviceConnection,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.connection = connection
        self.sleep = sleep
    }

    func add(_ id: UUID, _ continuation: AsyncStream<AbundanceEvent>.Continuation) {
        continuations[id] = continuation
        if pump == nil {
            pump = Task { await run() }
        }
    }

    func remove(_ id: UUID) {
        continuations.removeValue(forKey: id)
        if continuations.isEmpty {
            pump?.cancel()
            pump = nil
        }
    }

    private func broadcast(_ event: AbundanceEvent) {
        for continuation in continuations.values {
            continuation.yield(event)
        }
    }

    private func run() async {
        var backoff: Duration = .seconds(1)
        while !Task.isCancelled, !continuations.isEmpty {
            // Kept local instead of on the actor, because a cancelled older
            // loop can still be running when a newer one starts.
            var connected = false
            do {
                try await streamOnce(connected: &connected)
                // The device closed the response cleanly. Reconnect after the
                // 1 s base delay. The stream has no resume, so the new
                // connection starts with a full snapshot.
                broadcast(.disconnected(reason: nil))
            } catch let error as AbundanceError where Self.isTerminal(error) {
                // A cancelled loop must not end the subscribers of a newer one.
                if Task.isCancelled { return }
                // The same token will fail again, so stop here. Finishing each
                // stream queues its remove(id), which then finds nothing to
                // remove. Clearing pump lets a later subscribe() start a new
                // loop with the current token.
                broadcast(.ended(error))
                for continuation in continuations.values { continuation.finish() }
                continuations.removeAll()
                pump = nil
                return
            } catch {
                if Task.isCancelled { return }
                broadcast(.disconnected(reason: describe(error)))
            }
            if connected { backoff = .seconds(1) }
            if Task.isCancelled || continuations.isEmpty { return }
            try? await sleep(backoff)
            backoff = min(backoff * 2, .seconds(60))
        }
    }

    static func isTerminal(_ error: AbundanceError) -> Bool {
        switch error {
        case .device(let deviceError):
            return deviceError.status == 401 || deviceError.status == 403
        case .unexpectedStatus(let status):
            return status == 401 || status == 403
        default:
            return false
        }
    }

    private func streamOnce(connected: inout Bool) async throws {
        let config = connection.session.configuration
        config.waitsForConnectivity = false
        // Idle-data timeout. The device sends a ": ping" comment every 15 s,
        // so 30 s of silence is two missed pings and the connection is dead.
        config.timeoutIntervalForRequest = 30
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: connection.url(for: "/v1/events"))
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        if let token = await connection.bearerToken() {
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
        }

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AbundanceError.transport("non-HTTP response")
        }
        guard http.statusCode == 200 else {
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                if body.count >= 4096 { break }
            }
            throw DeviceConnection.error(status: http.statusCode, body: body)
        }

        connected = true
        broadcast(.connected)
        for try await line in bytes.lines {
            if Task.isCancelled { break }
            guard line.hasPrefix("data: ") else { continue } // ": ping" keep-alives, blanks
            // Forward compatibility: a frame shape this build has never seen
            // must not kill the stream for the frames it does understand.
            guard let data = line.dropFirst(6).data(using: .utf8),
                  let envelope = try? JSONDecoder.abundance.decode(Envelope<LiveFrame>.self, from: data)
            else { continue }
            handle(envelope.data)
        }
    }

    private func handle(_ frame: LiveFrame) {
        if let snapshot = frame.snapshot {
            latest = snapshot
        }
        if let event = frame.event {
            broadcast(event)
        }
    }

    private func describe(_ error: Error) -> String {
        if case AbundanceError.device(let deviceError) = error {
            return deviceError.message
        }
        return String(describing: error)
    }
}
