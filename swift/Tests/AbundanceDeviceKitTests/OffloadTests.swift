import CryptoKit
import XCTest
@testable import AbundanceDeviceKit

/// Offload against firmware 1.3: the listing's offload path, the
/// `card_only` refusal of live-layout sessions, and the courier for staged
/// sessions the device still serves. Fixtures follow the firmware's session
/// store.
final class OffloadTests: XCTestCase {
    override func tearDown() {
        OffloadURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    /// The device's 409 for a live-layout session (internal/httpapi/offload.go).
    private static let cardOnlyBody = Data("""
    { "error": { "code": "card_only",
                 "message": "this session is offloaded by card at a hub, not by phone",
                 "retryable": false } }
    """.utf8)

    private static let notFoundBody = Data("""
    { "error": { "code": "not_found", "message": "recording not found", "retryable": false } }
    """.utf8)

    /// A staged session's two-segment byte payloads; the manifest below
    /// carries their real hashes, so the download verifier runs for real.
    private static let stagedFiles: [String: Data] = [
        "s000005_stgabc_00000_left.ts": Data("left-0".utf8),
        "s000005_stgabc_00000_right.ts": Data("right-0".utf8),
        "s000005_stgabc_00000.csv": Data("imu-0".utf8),
        "s000005_stgabc_00000_frames.csv": Data("frames-0".utf8),
        "s000005_stgabc_00001_left.ts": Data("left-1".utf8),
        "s000005_stgabc_00001_right.ts": Data("right-1".utf8),
        "s000005_stgabc_00001.csv": Data("imu-1".utf8),
        "s000005_stgabc_00001_frames.csv": Data("frames-1".utf8),
    ]

    private static func ref(_ name: String) -> String {
        let bytes = stagedFiles[name]!
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return #"{"name":"\#(name)","size_bytes":\#(bytes.count),"sha256":"\#(hash)"}"#
    }

    private static func sha(_ name: String) -> String {
        hex(stagedFiles[name]!)
    }

    private static func hex(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// A published staged-layout manifest as firmware 1.3 writes it: version
    /// 2, per-eye video and the CSVs, no MCAP, no PCM sidecar.
    private static var stagedManifest: String {
        func segment(_ i: Int) -> String {
            let p = "s000005_stgabc_0000\(i)"
            return #"{"index":\#(i),"video_left":\#(ref(p + "_left.ts")),"video_right":\#(ref(p + "_right.ts")),"imu":\#(ref(p + ".csv")),"frames":\#(ref(p + "_frames.csv"))}"#
        }
        return #"{"version":2,"capture_profile":2,"state":"published","session_id":"s000005_stgabc","device_id":"device-test","factory_uuid":"LOT7.STATION-042","camera_firmware_version":"1.3.6","nanopi_firmware_version":"1.3.6","recovered":false,"dropped_segment_indices":null,"utc_accuracy_ns":4600000,"absolute_uvc_latency_calibrated":true,"imu_time_offset_ns":-5400000,"utc_fit":{"status":"ok"},"video_bitrate_mbps":8,"capture_health":"pass","segments":["#
            + segment(0) + "," + segment(1) + "]}"
    }

    // MARK: - Listing and offload path

    func testOffloadPathHintPinsTheFirmwareFormatStrings() {
        // internal/store/index.go: liveLayoutSession and describeUnpublished.
        let card = RecordingSession(
            id: "s1", segmentCount: 2, totalBytes: 1, state: .incomplete,
            reason: "recording in progress; 2 segments on the card", retryable: true
        )
        XCTAssertTrue(card.isRecording)
        XCTAssertEqual(card.offloadPath, .card)

        let phone = RecordingSession(
            id: "s2", segmentCount: 2, totalBytes: 1, state: .incomplete,
            reason: "recording in progress; 2 segments offerable", retryable: true
        )
        XCTAssertTrue(phone.isRecording)
        XCTAssertEqual(phone.offloadPath, .phone)

        // Firmware before build 37: a live session with segments lists with the staged
        // wording and N = 0, so N = 0 is not evidence of a phone path.
        let defect = RecordingSession(
            id: "s2b", segmentCount: 0, totalBytes: 1, state: .incomplete,
            reason: "recording in progress; 0 segments offerable", retryable: true
        )
        XCTAssertTrue(defect.isRecording)
        XCTAssertNil(defect.offloadPath)

        // A reworded tail reads as unknown, never as a guess.
        let reworded = RecordingSession(
            id: "s3", segmentCount: 2, totalBytes: 1, state: .incomplete,
            reason: "recording in progress; 2 pairs sealed", retryable: true
        )
        XCTAssertTrue(reworded.isRecording)
        XCTAssertNil(reworded.offloadPath)

        // Ready sessions list the same in both layouts: no hint.
        let ready = RecordingSession(id: "s4", segmentCount: 2, totalBytes: 1, state: .ready, utcFit: UTCFit(status: .ok))
        XCTAssertNil(ready.offloadPath)
        XCTAssertFalse(ready.isRecording)

        // An explicit path wins.
        XCTAssertEqual(
            RecordingSession(id: "s5", segmentCount: 0, totalBytes: 1, state: .ready, offloadPath: .card).offloadPath,
            .card
        )
    }

    func testListResolvesEachReadySessionsOffloadPath() async throws {
        let probes = Requests()
        OffloadURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            switch path {
            case "/v1/recordings":
                return (200, Data("""
                { "recordings": [
                    { "id": "s000010_livrec", "segment_count": 2, "total_bytes": 3966, "state": "incomplete",
                      "reason": "recording in progress; 2 segments on the card", "retryable": true },
                    { "id": "s000009_livdon", "segment_count": 3, "total_bytes": 9000, "state": "ready",
                      "utc_fit": { "status": "none", "reason": "stale_phone_time_anchors" } },
                    { "id": "s000005_stgabc", "segment_count": 2, "total_bytes": 60, "state": "ready",
                      "utc_fit": { "status": "ok" } },
                    { "id": "s000004_gonexx", "segment_count": 1, "total_bytes": 10, "state": "ready",
                      "utc_fit": { "status": "ok" } },
                    { "id": "s000003_failed", "segment_count": 0, "total_bytes": 5, "state": "incomplete",
                      "reason": "publication failed: see publish-failed.json", "retryable": false } ] }
                """.utf8))
            case "/v1/recordings/s000009_livdon/manifest":
                probes.record(path)
                return (409, Self.cardOnlyBody)
            case "/v1/recordings/s000005_stgabc/manifest":
                probes.record(path)
                return (200, Data(Self.stagedManifest.utf8))
            case "/v1/recordings/s000004_gonexx/manifest":
                // Acked or discarded between the listing and the probe.
                probes.record(path)
                return (404, Self.notFoundBody)
            default:
                XCTFail("unexpected request \(path)")
                return (500, Data())
            }
        }
        let sessions = try await SessionOffload(connection: testConnection()).list()

        XCTAssertEqual(sessions.map(\.offloadPath), [.card, .card, .phone, nil, nil])
        XCTAssertEqual(sessions[1].utcFit?.reasonCode, .stalePhoneTimeAnchors)
        XCTAssertTrue(sessions[1].isStandalone)
        // Only ready sessions without a hint are probed.
        XCTAssertEqual(probes.paths, [
            "/v1/recordings/s000009_livdon/manifest",
            "/v1/recordings/s000005_stgabc/manifest",
            "/v1/recordings/s000004_gonexx/manifest",
        ])
    }

    /// recordings.list.recorder-shaped-live.json: what builds before 37 list
    /// for live sessions whose manifests the device cannot parse; their
    /// manifests answer 500 internal.
    private static let internalBody = Data(#"{"error":{"code":"internal","message":"storage error","retryable":false}}"#.utf8)

    func testListResolvesFirmware136LiveSessionsAsCard() async throws {
        let probes = Requests()
        Self.serveRecorderShapedLive(probes)
        for firmware in [
            FirmwareBuild(version: "1.3.6", number: 36),
            FirmwareBuild(version: "1.3.5-dev.since1", number: nil),
            nil,
        ] {
            let sessions = try await SessionOffload(connection: testConnection(), firmware: firmware).list()
            XCTAssertEqual(sessions.map(\.offloadPath), [.card, .card], "\(String(describing: firmware))")
        }
        XCTAssertEqual(probes.paths.count, 6)
    }

    func testFixedFirmwareThrowsInternalOnManifestProbe() async throws {
        Self.serveRecorderShapedLive(Requests())
        let offload = SessionOffload(connection: testConnection(), firmware: FirmwareBuild(version: "1.3.7", number: 37))
        let sessions = try await offload.list()
        XCTAssertEqual(sessions.map(\.offloadPath), [nil, nil])
        do {
            _ = try await offload.offloadPath(for: "s000413_p8m2zt")
            XCTFail("expected internal")
        } catch let error as AbundanceError {
            XCTAssertEqual(error.deviceCode, .internalError)
        }
    }

    private static func serveRecorderShapedLive(_ probes: Requests) {
        OffloadURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            switch path {
            case "/v1/recordings":
                return (200, Data("""
                { "recordings": [
                    { "id": "s000414_w5c7nb", "segment_count": 0, "total_bytes": 50645, "state": "incomplete",
                      "reason": "recording in progress; 0 segments offerable", "retryable": true },
                    { "id": "s000413_p8m2zt", "segment_count": 0, "total_bytes": 75808, "state": "incomplete",
                      "reason": "recording ended without a stop; recovery pending", "retryable": true } ] }
                """.utf8))
            case "/v1/recordings/s000414_w5c7nb/manifest", "/v1/recordings/s000413_p8m2zt/manifest":
                probes.record(path)
                return (500, Self.internalBody)
            default:
                XCTFail("unexpected request \(path)")
                return (500, Data())
            }
        }
    }

    func testListWithoutResolvingSendsOneRequest() async throws {
        OffloadURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/v1/recordings")
            return (200, Data("""
            { "recordings": [
                { "id": "s000009_livdon", "segment_count": 3, "total_bytes": 9000, "state": "ready",
                  "utc_fit": { "status": "ok" } } ] }
            """.utf8))
        }
        let sessions = try await SessionOffload(connection: testConnection()).list(resolvingOffloadPath: false)
        XCTAssertEqual(sessions.count, 1)
        XCTAssertNil(sessions[0].offloadPath)
        XCTAssertEqual(sessions[0].utcFit, UTCFit(status: .ok))
    }

    func testOffloadPathForOneSession() async throws {
        OffloadURLProtocol.handler = { request in
            switch request.url?.path {
            case "/v1/recordings/s000009_livdon/manifest": return (409, Self.cardOnlyBody)
            case "/v1/recordings/s000005_stgabc/manifest": return (200, Data(Self.stagedManifest.utf8))
            default: return (404, Self.notFoundBody)
            }
        }
        let offload = SessionOffload(connection: testConnection())
        let card = try await offload.offloadPath(for: "s000009_livdon")
        let phone = try await offload.offloadPath(for: "s000005_stgabc")
        XCTAssertEqual(card, .card)
        XCTAssertEqual(phone, .phone)
        do {
            _ = try await offload.offloadPath(for: "s000001_nosuch")
            XCTFail("expected not_found")
        } catch let error as AbundanceError {
            XCTAssertEqual(error.deviceCode, .notFound)
        }
    }

    // MARK: - card_only

    func testManifestOfCardSessionThrowsCardOnly() async {
        OffloadURLProtocol.handler = { _ in (409, Self.cardOnlyBody) }
        do {
            _ = try await SessionOffload(connection: testConnection()).manifest("s000009_livdon")
            XCTFail("expected card_only")
        } catch let error as AbundanceError {
            XCTAssertTrue(error.isCardOnly)
            XCTAssertEqual(error.deviceCode, .cardOnly)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testOffloadRefusesCardSessionBeforeWritingAnything() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        OffloadURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/recordings/s000009_livdon/manifest")
            return (409, Self.cardOnlyBody)
        }
        do {
            for try await _ in SessionOffload(connection: testConnection()).offload("s000009_livdon", to: directory) {}
            XCTFail("expected card_only")
        } catch let error as AbundanceError {
            XCTAssertTrue(error.isCardOnly)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "s000009_livdon").path))
    }

    // MARK: - discard

    func testDiscardOfLiveSessionThrowsRecordingActive() async {
        OffloadURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.path, "/v1/recordings/s000009_livdon")
            return (409, Data("""
            { "error": { "code": "recording_active", "message": "stop the recording first", "retryable": true } }
            """.utf8))
        }
        do {
            try await SessionOffload(connection: testConnection()).discard("s000009_livdon")
            XCTFail("expected recording_active")
        } catch let error as AbundanceError {
            XCTAssertEqual(error.deviceCode, .recordingActive)
            guard case .device(let device) = error else { return XCTFail("not a device error: \(error)") }
            XCTAssertTrue(device.retryable)
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: - Manifests

    func testStagedManifestDecode() throws {
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(Self.stagedManifest.utf8))
        XCTAssertEqual(manifest.version, 2)
        XCTAssertEqual(manifest.state, .published)
        XCTAssertFalse(manifest.isPartial)
        XCTAssertEqual(manifest.captureProfile, 2)
        XCTAssertEqual(manifest.captureHealth, .pass)
        XCTAssertEqual(manifest.droppedSegmentIndices, [])
        XCTAssertEqual(manifest.utcFit, UTCFit(status: .ok))
        XCTAssertFalse(manifest.isStandalone)
        XCTAssertEqual(manifest.nanopiFirmwareVersion, "1.3.6")
        XCTAssertEqual(manifest.unsupportedArtifactNames, [])
        XCTAssertEqual(manifest.segments.map(\.kind), [.dual, .dual])
        let segment = manifest.segments[1]
        XCTAssertEqual(segment.artifacts.map(\.role), [.videoLeft, .videoRight, .imu, .frames])
        XCTAssertEqual(segment.totalBytes, 6 + 7 + 5 + 8)
        XCTAssertEqual(segment.unsupportedArtifactNames, [])
    }

    func testManifestNamesFilesTheSDKDoesNotOffload() throws {
        // What older firmware, AUDIO_PCM_SIDECAR=1, or another client's
        // mid-session release can leave on a staged card: a PCM sidecar, an
        // MCAP beside the sources, a delivered video pair, a v1 panorama.
        let json = """
        {"version":2,"capture_profile":2,"state":"published","session_id":"s000001_abcdef","utc_fit":{"status":"ok"},
         "audio":{"name":"s000001_abcdef_audio.pcm","size_bytes":400,"sha256":"a0"},
         "segments":[
          {"index":0,"video_left":{"name":"l0.ts","size_bytes":6,"sha256":"l0","delivered":true},
                     "video_right":{"name":"r0.ts","size_bytes":7,"sha256":"r0","delivered":true},
                     "imu":{"name":"i0.csv","size_bytes":1,"sha256":"i0"},"frames":{"name":"f0.csv","size_bytes":1,"sha256":"f0"}},
          {"index":1,"video_left":{"name":"l1.ts","size_bytes":6,"sha256":"l1"},"video_right":{"name":"r1.ts","size_bytes":7,"sha256":"r1"},
                     "mcap":{"name":"m1.mcap","size_bytes":9,"sha256":"m1"},
                     "imu":{"name":"i1.csv","size_bytes":1,"sha256":"i1"},"frames":{"name":"f1.csv","size_bytes":1,"sha256":"f1"}},
          {"index":2,"video":{"name":"v2.ts","size_bytes":9,"sha256":"v2"},
                     "imu":{"name":"i2.csv","size_bytes":1,"sha256":"i2"},"frames":{"name":"f2.csv","size_bytes":1,"sha256":"f2"}},
          {"index":3,"video_left":{"name":"l3.ts","size_bytes":6,"sha256":"l3"},"video_right":{"name":"r3.ts","size_bytes":7,"sha256":"r3"},
                     "imu":{"name":"i3.csv","size_bytes":1,"sha256":"i3"},"frames":{"name":"f3.csv","size_bytes":1,"sha256":"f3"}}]}
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.segments.map(\.kind), [nil, nil, nil, .dual])
        XCTAssertEqual(manifest.segments[0].unsupportedArtifactNames, ["l0.ts", "r0.ts"])
        XCTAssertEqual(manifest.segments[1].unsupportedArtifactNames, ["m1.mcap"])
        XCTAssertEqual(manifest.segments[2].unsupportedArtifactNames, ["v2.ts"])
        XCTAssertEqual(
            manifest.unsupportedArtifactNames,
            ["s000001_abcdef_audio.pcm", "l0.ts", "r0.ts", "m1.mcap", "v2.ts"]
        )
    }

    func testPartialManifestHasNoOffloadableSegments() throws {
        // A staged session still recording: sealed video pairs only.
        let json = """
        {"version":2,"state":"recording","session_id":"s000010_livesa","device_id":"","factory_uuid":"","camera_firmware_version":"","nanopi_firmware_version":"","recovered":false,"dropped_segment_indices":[],"utc_accuracy_ns":0,"absolute_uvc_latency_calibrated":false,"imu_time_offset_ns":0,"capture_profile":2,"segments":[{"index":0,"video_left":{"name":"l.ts","size_bytes":6,"sha256":"l"},"video_right":{"name":"r.ts","size_bytes":7,"sha256":"r"}}]}
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertTrue(manifest.isPartial)
        XCTAssertFalse(manifest.isStandalone)
        XCTAssertNil(manifest.utcFit)
        XCTAssertEqual(manifest.deviceId, "")
        XCTAssertEqual(manifest.segments.map(\.kind), [nil])
        XCTAssertEqual(manifest.unsupportedArtifactNames, [])
    }

    func testStandaloneManifestDecodesUTCFitNone() throws {
        let json = """
        { "version": 2, "capture_profile": 2, "state": "published", "session_id": "s000002_bcdefa",
          "recovered": false, "dropped_segment_indices": [], "absolute_uvc_latency_calibrated": false,
          "imu_time_offset_ns": 0, "standalone": true, "timestamp_semantics": "device_monotonic_nanoseconds",
          "utc_fit": { "status": "none", "reason": "no_phone_time_anchors" }, "segments": [] }
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.utcAccuracyNanoseconds, 0)
        XCTAssertEqual(manifest.standalone, true)
        XCTAssertEqual(manifest.timestampSemantics, "device_monotonic_nanoseconds")
        XCTAssertEqual(manifest.utcFit?.status, .noAnchors)
        XCTAssertEqual(manifest.utcFit?.reasonCode, .noPhoneTimeAnchors)
        XCTAssertTrue(manifest.isStandalone)
        XCTAssertEqual(manifest.deviceId, "")
    }

    func testUTCFitUnknownStatusDoesNotFailDecode() throws {
        let fit = try JSONDecoder.abundance.decode(UTCFit.self, from: Data(#"{"status":"partial","reason":"x"}"#.utf8))
        XCTAssertEqual(fit.status, .unknown)
        XCTAssertEqual(fit.reason, "x")
        XCTAssertFalse(fit.isUTC)
    }

    // MARK: - Ack

    func testAckSendsTheFourHashes() async throws {
        let segment = SegmentInfo(
            index: 3,
            videoLeft: ArtifactRef(name: "l.ts", sizeBytes: 1, sha256: "l3"),
            videoRight: ArtifactRef(name: "r.ts", sizeBytes: 1, sha256: "r3"),
            imu: ArtifactRef(name: "i.csv", sizeBytes: 1, sha256: "i3"),
            frames: ArtifactRef(name: "f.csv", sizeBytes: 1, sha256: "f3")
        )
        OffloadURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(
                request.url?.absoluteString,
                "http://device.test/v1/recordings/s000005_stgabc/segments/3?left_sha256=l3&right_sha256=r3&csv_sha256=i3&frames_sha256=f3"
            )
            return (200, Data(#"{"acked":true}"#.utf8))
        }
        try await SessionOffload(connection: testConnection()).ack("s000005_stgabc", segment: segment)
    }

    func testAckRefusesUnrecognizedSegment() async {
        OffloadURLProtocol.handler = { _ in
            XCTFail("no request should be sent for an unrecognized segment")
            return (500, Data())
        }
        let videoOnly = SegmentInfo(
            index: 3,
            videoLeft: ArtifactRef(name: "l", sizeBytes: 1, sha256: "l"),
            videoRight: ArtifactRef(name: "r", sizeBytes: 1, sha256: "r")
        )
        XCTAssertNil(videoOnly.kind)
        do {
            try await SessionOffload(connection: testConnection()).ack("s000005_stgabc", segment: videoOnly)
            XCTFail("expected a decoding error")
        } catch AbundanceError.decoding {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    // MARK: - Courier

    func testCourierOffloadsStagedSession() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let acks = Requests()
        OffloadURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? ""
            let base = "/v1/recordings/s000005_stgabc"
            switch (method, path) {
            case ("GET", base + "/manifest"):
                return (200, Data(Self.stagedManifest.utf8))
            case ("GET", base + "/logs"):
                return (200, Data(#"{"id":"s000005_stgabc","logs":null}"#.utf8))
            case ("GET", _) where path.hasPrefix(base + "/segments/"):
                // …/segments/{i}/{video/left|video/right|imu|frames}
                let tail = path.dropFirst((base + "/segments/").count).split(separator: "/")
                let stem = "s000005_stgabc_0000\(tail[0])"
                let name: String
                switch tail.dropFirst().joined(separator: "/") {
                case "video/left": name = stem + "_left.ts"
                case "video/right": name = stem + "_right.ts"
                case "imu": name = stem + ".csv"
                case "frames": name = stem + "_frames.csv"
                default: return (404, Self.notFoundBody)
                }
                return (200, Self.stagedFiles[name]!)
            case ("DELETE", _) where path.hasPrefix(base + "/segments/"):
                acks.record(request.url!.absoluteString)
                return (200, Data(#"{"acked":true}"#.utf8))
            default:
                XCTFail("unexpected \(method) \(path)")
                return (500, Data())
            }
        }

        var events: [OffloadProgress] = []
        for try await progress in SessionOffload(connection: testConnection()).offload("s000005_stgabc", to: directory) {
            events.append(progress)
        }

        XCTAssertEqual(events.first?.phase, .manifest)
        XCTAssertTrue(events.contains { $0.phase == .segment(0) && $0.acked })
        XCTAssertTrue(events.contains { $0.phase == .segment(1) && $0.acked })
        XCTAssertEqual(events.last?.phase, .done)
        XCTAssertEqual(events.last?.acked, true)
        XCTAssertEqual(acks.paths, (0...1).map { i in
            let p = "s000005_stgabc_0000\(i)"
            return "http://device.test/v1/recordings/s000005_stgabc/segments/\(i)"
                + "?left_sha256=\(Self.sha(p + "_left.ts"))&right_sha256=\(Self.sha(p + "_right.ts"))"
                + "&csv_sha256=\(Self.sha(p + ".csv"))&frames_sha256=\(Self.sha(p + "_frames.csv"))"
        })
        let session = directory.appending(path: "s000005_stgabc")
        XCTAssertEqual(try Data(contentsOf: session.appending(path: "session-manifest.json")), Data(Self.stagedManifest.utf8))
        for (name, bytes) in Self.stagedFiles {
            XCTAssertEqual(try Data(contentsOf: session.appending(path: name)), bytes, name)
        }
    }

    /// Right after a stop the device refuses log acks with a retryable 409
    /// while the recorder finishes stopping. The courier retries, and leaves
    /// a log that stays refused on the device instead of failing an offload
    /// whose segments are already acked.
    func testCourierRetriesRefusedLogAcksThenLeavesTheLog() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let uvc = Data("uvc lines".utf8)
        let wifi = Data("wifi lines".utf8)
        let refusal = Data(#"{"error":{"code":"recording_active","message":"the session is still being recorded","retryable":true}}"#.utf8)
        let logAcks = Requests()
        OffloadURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? ""
            let base = "/v1/recordings/s000005_stgabc"
            switch (method, path) {
            case ("GET", base + "/manifest"):
                return (200, Data(Self.stagedManifest.utf8))
            case ("GET", base + "/logs"):
                return (200, Data("""
                {"id":"s000005_stgabc","logs":[\
                {"name":"uvc.log","size_bytes":\(uvc.count),"sha256":"\(Self.hex(uvc))"},\
                {"name":"wifi.log","size_bytes":\(wifi.count),"sha256":"\(Self.hex(wifi))"}]}
                """.utf8))
            case ("GET", base + "/logs/uvc.log"):
                return (200, uvc)
            case ("GET", base + "/logs/wifi.log"):
                return (200, wifi)
            case ("GET", _) where path.hasPrefix(base + "/segments/"):
                let tail = path.dropFirst((base + "/segments/").count).split(separator: "/")
                let stem = "s000005_stgabc_0000\(tail[0])"
                let name: String
                switch tail.dropFirst().joined(separator: "/") {
                case "video/left": name = stem + "_left.ts"
                case "video/right": name = stem + "_right.ts"
                case "imu": name = stem + ".csv"
                case "frames": name = stem + "_frames.csv"
                default: return (404, Self.notFoundBody)
                }
                return (200, Self.stagedFiles[name]!)
            case ("DELETE", _) where path.hasPrefix(base + "/segments/"):
                return (200, Data(#"{"acked":true}"#.utf8))
            case ("DELETE", base + "/logs/uvc.log"):
                logAcks.record("uvc.log")
                let tries = logAcks.paths.filter { $0 == "uvc.log" }.count
                return tries < 3 ? (409, refusal) : (200, Data(#"{"acked":true}"#.utf8))
            case ("DELETE", base + "/logs/wifi.log"):
                logAcks.record("wifi.log")
                return (409, refusal)
            default:
                XCTFail("unexpected \(method) \(path)")
                return (500, Data())
            }
        }

        var offload = SessionOffload(connection: testConnection())
        offload.logAckRetryDelay = .zero
        var events: [OffloadProgress] = []
        for try await progress in offload.offload("s000005_stgabc", to: directory) {
            events.append(progress)
        }

        XCTAssertTrue(events.contains { $0.phase == .log("uvc.log") && $0.acked })
        XCTAssertTrue(events.contains { $0.phase == .log("wifi.log") && $0.artifactName == nil && !$0.acked })
        XCTAssertEqual(events.last?.phase, .done)
        XCTAssertEqual(logAcks.paths.filter { $0 == "uvc.log" }.count, 3)
        XCTAssertEqual(logAcks.paths.filter { $0 == "wifi.log" }.count, 10)
        let logs = directory.appending(path: "s000005_stgabc/logs")
        XCTAssertEqual(try Data(contentsOf: logs.appending(path: "uvc.log")), uvc)
        XCTAssertEqual(try Data(contentsOf: logs.appending(path: "wifi.log")), wifi)
    }

    func testCourierRefusesManifestWithUnsupportedArtifacts() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // The staged manifest plus an opt-in PCM sidecar: acking the last
        // segment would delete the PCM, which this SDK never fetches.
        let withAudio = Self.stagedManifest.replacingOccurrences(
            of: #""segments":["#,
            with: #""audio":{"name":"s000005_stgabc_audio.pcm","size_bytes":4,"sha256":"a0"},"segments":["#
        )
        OffloadURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET", "nothing may be acked")
            XCTAssertEqual(request.url?.path, "/v1/recordings/s000005_stgabc/manifest")
            return (200, Data(withAudio.utf8))
        }
        do {
            for try await _ in SessionOffload(connection: testConnection()).offload("s000005_stgabc", to: directory) {}
            XCTFail("expected a refusal")
        } catch AbundanceError.decoding(let message) {
            XCTAssertTrue(message.contains("s000005_stgabc_audio.pcm"), message)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appending(path: "s000005_stgabc").path))
    }

    func testCourierRefusesPartialManifestClientSide() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        OffloadURLProtocol.handler = { _ in
            (200, Data("""
            {"version":2,"state":"recording","session_id":"s000010_livesa","segments":[{"index":0,"video_left":{"name":"l.ts","size_bytes":6,"sha256":"l"},"video_right":{"name":"r.ts","size_bytes":7,"sha256":"r"}}]}
            """.utf8))
        }
        do {
            for try await _ in SessionOffload(connection: testConnection()).offload("s000010_livesa", to: directory) {}
            XCTFail("expected sessionStillRecording")
        } catch AbundanceError.sessionStillRecording(let sessionID) {
            XCTAssertEqual(sessionID, "s000010_livesa")
        }
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appending(path: "s000010_livesa/session-manifest.json").path
        ))
    }

    func testArtifactRoutesPerRole() {
        let offload = SessionOffload(connection: testConnection())
        XCTAssertEqual(offload.path(for: .videoLeft, session: "s1", index: 4), "/v1/recordings/s1/segments/4/video/left")
        XCTAssertEqual(offload.path(for: .videoRight, session: "s1", index: 4), "/v1/recordings/s1/segments/4/video/right")
        XCTAssertEqual(offload.path(for: .imu, session: "s1", index: 4), "/v1/recordings/s1/segments/4/imu")
        XCTAssertEqual(offload.path(for: .frames, session: "s1", index: 4), "/v1/recordings/s1/segments/4/frames")
        XCTAssertEqual(offload.manifestPath("s1"), "/v1/recordings/s1/manifest")
    }

    // MARK: - Resume

    private static let artifact = Data("artifact-bytes".utf8)

    /// Writes `partial` to `<dest>.partial`, then downloads `artifact`.
    /// `handler` gets each request's Range header, or nil when there is none.
    /// The returned `ranges` lists those headers in request order, with
    /// "none" for a request that had no Range header. `result` is the
    /// download's outcome.
    private func resume(
        partial: Data,
        handler: @escaping (String?) -> (Int, Data)
    ) async throws -> (dest: URL, ranges: Requests, result: Result<Void, Error>) {
        let directory = try scratchDirectory()
        let dest = directory.appending(path: "a.ts")
        try partial.write(to: dest.appendingPathExtension("partial"))
        let ranges = Requests()
        OffloadURLProtocol.handler = { request in
            let range = request.value(forHTTPHeaderField: "Range")
            ranges.record(range ?? "none")
            return handler(range)
        }
        do {
            try await testConnection().download("/v1/a", to: dest, expectedSHA256: Self.hex(Self.artifact))
            return (dest, ranges, .success(()))
        } catch {
            return (dest, ranges, .failure(error))
        }
    }

    private static let rangeNotSatisfiable = (416, Data("invalid range: failed to overlap\n".utf8))

    func testResumeWithFullPartialFinishesOn416() async throws {
        let run = try await resume(partial: Self.artifact) { range in
            XCTAssertNotNil(range, "a complete partial must not be refetched without a Range header")
            return range == nil ? (500, Data()) : Self.rangeNotSatisfiable
        }
        defer { try? FileManager.default.removeItem(at: run.dest.deletingLastPathComponent()) }
        try run.result.get()
        XCTAssertEqual(try Data(contentsOf: run.dest), Self.artifact)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.dest.appendingPathExtension("partial").path))
        XCTAssertEqual(run.ranges.paths, ["bytes=14-"])
    }

    func testResumeWithCorruptFullPartialRefetchesWithoutRange() async throws {
        let run = try await resume(partial: Data(repeating: UInt8(ascii: "X"), count: 14)) { range in
            range == nil ? (200, Self.artifact) : Self.rangeNotSatisfiable
        }
        defer { try? FileManager.default.removeItem(at: run.dest.deletingLastPathComponent()) }
        try run.result.get()
        XCTAssertEqual(try Data(contentsOf: run.dest), Self.artifact)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.dest.appendingPathExtension("partial").path))
        XCTAssertEqual(run.ranges.paths, ["bytes=14-", "none"])
    }

    func testResumeWithOversizedPartialRefetchesWithoutRange() async throws {
        let run = try await resume(partial: Self.artifact + Data("trailing".utf8)) { range in
            range == nil ? (200, Self.artifact) : Self.rangeNotSatisfiable
        }
        defer { try? FileManager.default.removeItem(at: run.dest.deletingLastPathComponent()) }
        try run.result.get()
        XCTAssertEqual(try Data(contentsOf: run.dest), Self.artifact)
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.dest.appendingPathExtension("partial").path))
        XCTAssertEqual(run.ranges.paths, ["bytes=22-", "none"])
    }

    func testResumeGivesUpAfterOneRefetch() async throws {
        let run = try await resume(partial: Data(repeating: UInt8(ascii: "X"), count: 14)) { _ in
            Self.rangeNotSatisfiable
        }
        defer { try? FileManager.default.removeItem(at: run.dest.deletingLastPathComponent()) }
        do {
            try run.result.get()
            XCTFail("expected unexpectedStatus(416)")
        } catch AbundanceError.unexpectedStatus(let status) {
            XCTAssertEqual(status, 416)
        }
        XCTAssertEqual(run.ranges.paths, ["bytes=14-", "none"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.dest.appendingPathExtension("partial").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: run.dest.path))
    }

    // MARK: - Logs

    func testLogsListingNullDecodesEmpty() async throws {
        OffloadURLProtocol.handler = { _ in (200, Data(#"{"id":"s000099_47p78o","logs":null}"#.utf8)) }
        let logs = try await SessionOffload(connection: testConnection()).logs("s000099_47p78o")
        XCTAssertEqual(logs, [])
    }

    func testLogsListingIncludesTimeAnchorSnapshots() async throws {
        OffloadURLProtocol.handler = { _ in
            (200, Data("""
            {"id":"s000001_abcdef","logs":[{"name":"clock-model.json","size_bytes":812,"sha256":"c1"},{"name":"start-time-anchors.json","size_bytes":240,"sha256":"a1"},{"name":"live-time-anchors.json","size_bytes":4120,"sha256":"a2"},{"name":"end-time-anchors.json","size_bytes":260,"sha256":"a3"}]}
            """.utf8))
        }
        let logs = try await SessionOffload(connection: testConnection()).logs("s000001_abcdef")
        XCTAssertEqual(
            logs.map(\.name),
            ["clock-model.json", "start-time-anchors.json", "live-time-anchors.json", "end-time-anchors.json"]
        )
        XCTAssertEqual(logs[2].sizeBytes, 4_120)
    }

    // MARK: - Plumbing

    private func testConnection() -> DeviceConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OffloadURLProtocol.self]
        return DeviceConnection(
            baseURL: URL(string: "http://device.test")!,
            token: "token",
            session: URLSession(configuration: configuration)
        )
    }

    private func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "AbundanceOffloadTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Request paths in arrival order, recorded from the URLProtocol thread.
    private final class Requests: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [String] = []
        func record(_ path: String) {
            lock.lock()
            recorded.append(path)
            lock.unlock()
        }
        var paths: [String] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }
}

private final class OffloadURLProtocol: URLProtocol {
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
