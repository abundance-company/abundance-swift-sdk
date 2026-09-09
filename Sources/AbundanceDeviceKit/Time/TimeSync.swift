import Foundation

/// UTC anchoring (`POST /v1/time`), internal plumbing behind
/// `RecordingControl`. The device has no battery-backed clock; these anchors
/// are what date every timestamp in a published session. The SDK runs the
/// prescribed exchange itself — customers never operate the clock.
///
/// The device's rules (firmware 1.2.0): `recording.start()` is refused with
/// `time_not_synced` unless an anchor arrived within the last 30 s, and the
/// UTC fit runs once at stop over every anchor of the session, so anchors
/// must keep flowing for the whole recording (`maintainAnchors`) or the
/// session publishes with device-clock timestamps (`utc_fit` failed).
struct TimeSync: Sendable {
    typealias Exchange = @Sendable (AnchorRequest) async throws -> TimeAnchor

    private let exchange: Exchange
    private let unixEpochNanoseconds: @Sendable () -> Int64
    private let monotonicNanoseconds: @Sendable () -> UInt64
    private let rttCache: RTTCache

    init(connection: DeviceConnection) {
        self.init(
            exchange: { request in
                try await connection.send("POST", "/v1/time", body: request)
            },
            unixEpochNanoseconds: {
                var realtime = timespec()
                precondition(clock_gettime(CLOCK_REALTIME, &realtime) == 0)
                return Int64(realtime.tv_sec) * 1_000_000_000 + Int64(realtime.tv_nsec)
            },
            monotonicNanoseconds: { DispatchTime.now().uptimeNanoseconds }
        )
    }

    /// Test seam: injected exchange and clocks.
    init(
        exchange: @escaping Exchange,
        unixEpochNanoseconds: @escaping @Sendable () -> Int64,
        monotonicNanoseconds: @escaping @Sendable () -> UInt64
    ) {
        self.exchange = exchange
        self.unixEpochNanoseconds = unixEpochNanoseconds
        self.monotonicNanoseconds = monotonicNanoseconds
        self.rttCache = RTTCache()
    }

    /// The prescribed exchange: `samples` anchors back to back, each
    /// RTT-compensated — the clock value is offset by half the best observed
    /// round trip, and that same half is reported as the anchor's
    /// uncertainty. The first exchange (1 s uncertainty) measures the path.
    ///
    /// Every anchor except the very first also reports the previous
    /// anchor's measured round trip (`previous_round_trip_ns`, firmware
    /// 1.2.0+) — the last one of this call, or of the previous call when
    /// this is the first sample, so the single anchors `maintainAnchors`
    /// posts correct each other across calls. The device widens that
    /// anchor's uncertainty to what the path actually cost and drops it
    /// outright when the round trip exceeded 1 s, so a stalled request never
    /// dates the session; its verdict comes back as `previous_anchor` and
    /// is surfaced as `previousAnchorDropped`. Older firmware ignores the
    /// field.
    ///
    /// The best and the last round trip are remembered across calls, so
    /// later syncs start tight and the correction chain never breaks.
    @discardableResult
    func sync(samples: Int = 3) async throws -> TimeSynchronization {
        guard samples > 0 else { throw TimeSynchronizationError.invalidSampleCount }

        var bestRoundTrip = await rttCache.best
        var previousRoundTrip = await rttCache.last
        var final: TimeSynchronization?

        for _ in 0..<samples {
            let adjustment = bestRoundTrip.map { $0 / 2 } ?? 0
            guard adjustment <= UInt64(Int64.max) else {
                throw TimeSynchronizationError.timestampOverflow
            }
            let (unixNanoseconds, overflow) = unixEpochNanoseconds()
                .addingReportingOverflow(Int64(adjustment))
            guard !overflow else { throw TimeSynchronizationError.timestampOverflow }

            let uncertainty = bestRoundTrip == nil
                ? Self.initialUncertaintyNanoseconds
                : max(adjustment, 1)

            let started = monotonicNanoseconds()
            let anchor = try await exchange(AnchorRequest(
                unixNs: unixNanoseconds,
                uncertaintyNs: Int64(uncertainty),
                previousRoundTripNs: previousRoundTrip.map { Int64(min($0, UInt64(Int64.max))) }
            ))
            let finished = monotonicNanoseconds()

            guard anchor.timeSynced else { throw TimeSynchronizationError.rejected }
            guard finished >= started else { throw TimeSynchronizationError.nonMonotonicClock }

            let roundTrip = finished - started
            previousRoundTrip = roundTrip
            bestRoundTrip = min(bestRoundTrip ?? roundTrip, roundTrip)
            final = TimeSynchronization(
                bootID: anchor.bootID,
                utcUnixNanoseconds: anchor.utcUnixNanoseconds,
                deviceFPGANanoseconds: anchor.fpgaNanoseconds,
                roundTripNanoseconds: Int64(roundTrip),
                bestRoundTripNanoseconds: Int64(bestRoundTrip ?? roundTrip),
                appliedAdjustmentNanoseconds: Int64(adjustment),
                uncertaintyNanoseconds: anchor.uncertaintyNanoseconds,
                previousAnchorDropped: anchor.previousAnchor?.dropped
            )
        }

        // samples is validated above; finishing without an exchange is an
        // internal invariant violation, not a recoverable state.
        guard let final else { throw TimeSynchronizationError.invalidSampleCount }
        if let bestRoundTrip, let previousRoundTrip {
            await rttCache.update(best: bestRoundTrip, last: previousRoundTrip)
        }
        return final
    }

    /// Cadence while recording — the device fits the whole session's anchors
    /// once at stop, so they must keep arriving (one every 15 s) for the
    /// session to publish with UTC timestamps at all. Each tick posts ONE
    /// anchor (the three-sample burst is for the pre-start sync); it carries
    /// the previous tick's round trip, so the chain of corrections holds
    /// across ticks. Runs until the surrounding task is cancelled.
    ///
    /// A failed tick is skipped, not surfaced: start/stop still fail loudly
    /// on their own sync, and a gap costs fit quality, not the recording.
    func maintainAnchors(every interval: Duration = .seconds(15)) async {
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
            _ = try? await sync(samples: 1)
        }
    }

    private static let initialUncertaintyNanoseconds: UInt64 = 1_000_000_000
}

/// One stored anchor, as the device confirms it.
struct TimeAnchor: Sendable, Equatable, Decodable {
    let timeSynced: Bool
    let bootID: String
    let utcUnixNanoseconds: Int64
    let fpgaNanoseconds: Int64
    let uncertaintyNanoseconds: Int64
    /// What the device did to the anchor before this one, present only when
    /// the request carried `previous_round_trip_ns` (firmware 1.2.0+).
    let previousAnchor: PreviousAnchor?

    private enum CodingKeys: String, CodingKey {
        case timeSynced
        case bootId
        case utcUnixNs
        case fpgaNs
        case monotonicNs
        case uncertaintyNs
        case previousAnchor
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        timeSynced = try container.decode(Bool.self, forKey: .timeSynced)
        bootID = try container.decode(String.self, forKey: .bootId)
        utcUnixNanoseconds = try container.decode(Int64.self, forKey: .utcUnixNs)
        // Firmware 1.0.6 named this counter `monotonic_ns`; the finalized API
        // calls it `fpga_ns`. Same value, one field — accept either spelling
        // until the fleet is past the rename.
        if let fpga = try container.decodeIfPresent(Int64.self, forKey: .fpgaNs) {
            fpgaNanoseconds = fpga
        } else {
            fpgaNanoseconds = try container.decode(Int64.self, forKey: .monotonicNs)
        }
        uncertaintyNanoseconds = try container.decodeIfPresent(Int64.self, forKey: .uncertaintyNs)
            ?? 1_000_000_000
        previousAnchor = try container.decodeIfPresent(PreviousAnchor.self, forKey: .previousAnchor)
    }

    init(
        timeSynced: Bool,
        bootID: String,
        utcUnixNanoseconds: Int64,
        fpgaNanoseconds: Int64,
        uncertaintyNanoseconds: Int64,
        previousAnchor: PreviousAnchor? = nil
    ) {
        self.timeSynced = timeSynced
        self.bootID = bootID
        self.utcUnixNanoseconds = utcUnixNanoseconds
        self.fpgaNanoseconds = fpgaNanoseconds
        self.uncertaintyNanoseconds = uncertaintyNanoseconds
        self.previousAnchor = previousAnchor
    }
}

/// The device's correction of the previous anchor (`previous_anchor` on the
/// `POST /v1/time` response, firmware 1.2.0+, internal/httpapi/time.go):
/// the round trip it was told, the uncertainty the anchor now carries (at
/// least half that round trip), and whether the anchor was dropped instead
/// because the round trip exceeded 1 s.
struct PreviousAnchor: Sendable, Equatable, Decodable {
    let roundTripNanoseconds: Int64
    let uncertaintyNanoseconds: Int64
    let dropped: Bool

    private enum CodingKeys: String, CodingKey {
        case roundTripNs
        case uncertaintyNs
        case dropped
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        roundTripNanoseconds = try container.decode(Int64.self, forKey: .roundTripNs)
        uncertaintyNanoseconds = try container.decodeIfPresent(Int64.self, forKey: .uncertaintyNs) ?? 0
        dropped = try container.decodeIfPresent(Bool.self, forKey: .dropped) ?? false
    }

    init(roundTripNanoseconds: Int64, uncertaintyNanoseconds: Int64, dropped: Bool) {
        self.roundTripNanoseconds = roundTripNanoseconds
        self.uncertaintyNanoseconds = uncertaintyNanoseconds
        self.dropped = dropped
    }
}

/// The result of one `sync()` — the last anchor plus the measured path.
struct TimeSynchronization: Sendable, Equatable {
    let bootID: String
    let utcUnixNanoseconds: Int64
    let deviceFPGANanoseconds: Int64
    let roundTripNanoseconds: Int64
    let bestRoundTripNanoseconds: Int64
    let appliedAdjustmentNanoseconds: Int64
    let uncertaintyNanoseconds: Int64
    /// The device dropped the anchor before the last one of this call (its
    /// reported round trip exceeded 1 s). Nil when the last response carried
    /// no `previous_anchor`: nothing was reported, or firmware before 1.2.
    let previousAnchorDropped: Bool?
}

/// Client-side synchronization failures. Surfaced to customers as
/// `AbundanceError.clockSync` by `RecordingControl`.
enum TimeSynchronizationError: Error, Sendable, Equatable {
    case invalidSampleCount
    case nonMonotonicClock
    case rejected
    case timestampOverflow
}

struct AnchorRequest: Encodable, Sendable, Equatable {
    let unixNs: Int64
    let uncertaintyNs: Int64
    /// Measured round trip of the previous anchor call — earlier in this
    /// exchange, or the last of the previous one (`previous_round_trip_ns`,
    /// firmware 1.2.0+); omitted from the wire until one was measured.
    var previousRoundTripNs: Int64? = nil
}

/// Remembers the best observed round trip across syncs, so every later
/// exchange starts with a tight adjustment, and the last one, so the next
/// exchange's first anchor can still report it.
actor RTTCache {
    private(set) var best: UInt64?
    private(set) var last: UInt64?

    func update(best newBest: UInt64, last newLast: UInt64) {
        best = min(best ?? newBest, newBest)
        last = newLast
    }
}
