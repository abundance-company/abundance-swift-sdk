import XCTest
@testable import AbundanceDeviceKit

/// Wire fixtures lifted verbatim from the device API reference — if these
/// decode, the SDK matches the published contract.
final class WireDecodingTests: XCTestCase {
    override func tearDown() {
        StationURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - DeviceSnapshot

    func testSnapshotWhileRecording() throws {
        let json = """
        {
          "meta": { "boot_id": "c4a7e9d2-5b31-4f88-9a02-6e7d13c8b540", "device_uptime_s": 8123.4, "time_synced": true },
          "camera": { "state": "ready", "device_path": "/dev/video0", "uptime_s": 8042.7 },
          "storage": {
            "record_target": "/mnt/sdcard/recordings",
            "volumes": [
              { "mountpoint": "/mnt/sdcard", "mounted": true, "uptime_s": 8109.2,
                "total_bytes": 127865454592, "free_bytes": 98123456512,
                "used_bytes": 29741998080, "used_pct": 23.3 }
            ]
          },
          "recording": {
            "state": "recording", "available": true, "segment_seconds": 120, "segments_on_disk": 3,
            "current_segment": { "name": "s000042_k3x9qz_00003.ts", "index": 3, "size_bytes": 58720256 },
            "session_id": "s000042_k3x9qz", "uptime_s": 421.3
          },
          "stream": { "state": "idle", "available": true, "port": 8443 }
        }
        """
        let snapshot = try JSONDecoder.abundance.decode(DeviceSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.cameraState, .ready)
        XCTAssertEqual(snapshot.recordingState, .recording)
        XCTAssertEqual(snapshot.streamState, .idle)
        XCTAssertEqual(snapshot.recording?.sessionId, "s000042_k3x9qz")
        XCTAssertEqual(snapshot.recording?.currentSegment?.sizeBytes, 58_720_256)
        XCTAssertEqual(snapshot.storage?.volumes?.first?.freeBytes, 98_123_456_512)
        XCTAssertEqual(snapshot.meta?.timeSynced, true)
        XCTAssertNil(snapshot.publishing)
        XCTAssertNil(snapshot.network)
    }

    func testIdentityDecodesFactoryUUIDFromCapabilities() throws {
        // factory_uuid rides on GET /v1/capabilities (metrics.StaticSnapshot,
        // omitempty), never on /v1/status.
        let provisioned = """
        { "device_id": "7f3c1e2a", "factory_uuid": "abcdef0123456789",
          "firmware_version": "1.2.0", "capabilities": ["metrics", "control", "config", "offload"] }
        """
        let identity = DeviceIdentity(
            try JSONDecoder.abundance.decode(WireIdentity.self, from: Data(provisioned.utf8))
        )
        XCTAssertEqual(identity.deviceID, "7f3c1e2a")
        XCTAssertEqual(identity.factoryUUID, "abcdef0123456789")
        XCTAssertEqual(identity.firmwareVersion, "1.2.0")
        XCTAssertEqual(identity.capabilities, [.metrics, .control, .config, .offload])

        let unprovisioned = """
        { "device_id": "7f3c1e2a", "firmware_version": "1.2.0", "capabilities": ["metrics"] }
        """
        let bare = DeviceIdentity(
            try JSONDecoder.abundance.decode(WireIdentity.self, from: Data(unprovisioned.utf8))
        )
        XCTAssertNil(bare.factoryUUID)
    }

    func testSnapshotWithAbsentGroupsAndUnknownState() throws {
        let json = """
        {
          "meta": { "boot_id": "b", "device_uptime_s": 84.9, "time_synced": false },
          "camera": { "state": "hyperspace" },
          "recording": { "state": "idle", "available": true, "segment_seconds": 120, "segments_on_disk": 0 }
        }
        """
        let snapshot = try JSONDecoder.abundance.decode(DeviceSnapshot.self, from: Data(json.utf8))
        // Future firmware states decode to .unknown, never fail the parse.
        XCTAssertEqual(snapshot.cameraState, .unknown)
        XCTAssertNil(snapshot.storage)
        XCTAssertNil(snapshot.stream)
    }

    func testPublishingSnapshot() throws {
        let json = """
        { "meta": { "boot_id": "b", "device_uptime_s": 1, "time_synced": true },
          "publishing": { "session_id": "s000042_k3x9qz", "phase": "converting", "percent": 72.5 } }
        """
        let snapshot = try JSONDecoder.abundance.decode(DeviceSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.publishingPhase, .converting)
        XCTAssertEqual(snapshot.publishing?.percent, 72.5)
    }

    func testSnapshotStoppingState() throws {
        // Firmware 1.2.0: stop returns at once and the recorder reports the
        // teardown itself instead of the pre-stop "recording".
        let json = """
        { "meta": { "boot_id": "b", "device_uptime_s": 9001.2, "time_synced": true },
          "recording": { "state": "stopping", "available": true, "segment_seconds": 120, "segments_on_disk": 5,
                         "session_id": "s000042_k3x9qz", "uptime_s": 610.2 } }
        """
        let snapshot = try JSONDecoder.abundance.decode(DeviceSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.recordingState, .stopping)
        XCTAssertEqual(RecordingState("stopping"), .stopping)
        XCTAssertEqual(RecordingState.stopping.rawValue, "stopping")
    }

    // MARK: - Error envelope

    func testErrorEnvelope() throws {
        let json = """
        { "error": { "code": "time_not_synced",
                     "message": "synchronize UTC time immediately before recording",
                     "retryable": true } }
        """
        let error = DeviceConnection.error(status: 412, body: Data(json.utf8))
        guard case .device(let device) = error else {
            return XCTFail("expected .device, got \(error)")
        }
        XCTAssertEqual(device.code, .timeNotSynced)
        XCTAssertTrue(device.retryable)
    }

    func testErrorEnvelopeWithDetails() throws {
        let json = """
        { "error": { "code": "sha_mismatch", "message": "segment hash does not match",
                     "details": { "expected": "aa", "got": "bb" }, "retryable": false } }
        """
        let error = DeviceConnection.error(status: 409, body: Data(json.utf8))
        guard case .device(let device) = error else {
            return XCTFail("expected .device, got \(error)")
        }
        XCTAssertEqual(device.code, .shaMismatch)
        XCTAssertEqual(device.details["expected"], "aa")
        XCTAssertEqual(device.details["got"], "bb")
    }

    func testRecorderStoppingEnvelope() throws {
        // POST /v1/recording/start while a previous stop is still tearing
        // the recorder down (internal/httpapi/recording.go).
        let json = """
        { "error": { "code": "recorder_stopping",
                     "message": "the recorder is stopping; retry once it is idle",
                     "retryable": true } }
        """
        let error = DeviceConnection.error(status: 409, body: Data(json.utf8))
        guard case .device(let device) = error else {
            return XCTFail("expected .device, got \(error)")
        }
        XCTAssertEqual(device.code, .recorderStopping)
        XCTAssertTrue(device.retryable)
        XCTAssertFalse(device.code.isHashMismatch)
    }

    func testPTSCacheMissingEnvelope() throws {
        // A mid-session ack the device cannot honor (internal/httpapi/offload.go).
        let json = """
        { "error": { "code": "pts_cache_missing",
                     "message": "segment cannot be released mid-session: its frame-time cache is missing; offload it after stop",
                     "retryable": false } }
        """
        let error = DeviceConnection.error(status: 409, body: Data(json.utf8))
        guard case .device(let device) = error else {
            return XCTFail("expected .device, got \(error)")
        }
        XCTAssertEqual(device.code, .ptsCacheMissing)
        XCTAssertFalse(device.retryable)
        XCTAssertFalse(device.code.isHashMismatch)
    }

    func testBadProofEnvelope() throws {
        // In the device's status table (internal/httpx/errors.go, 403); no
        // shipped handler emits it, but it must not decode as .unknown.
        let json = """
        { "error": { "code": "bad_proof", "message": "proof rejected", "retryable": false } }
        """
        let error = DeviceConnection.error(status: 403, body: Data(json.utf8))
        guard case .device(let device) = error else {
            return XCTFail("expected .device, got \(error)")
        }
        XCTAssertEqual(device.code, .badProof)
        XCTAssertEqual(device.code.rawValue, "bad_proof")
        XCTAssertFalse(device.code.isHashMismatch)
    }

    func testPlainTextErrorFallsBackToStatus() {
        // Go's mux answers wrong method / unknown path outside the envelope.
        let error = DeviceConnection.error(status: 405, body: Data("Method Not Allowed\n".utf8))
        guard case .unexpectedStatus(405) = error else {
            return XCTFail("expected .unexpectedStatus(405), got \(error)")
        }
    }

    func testUnknownErrorCodeIsPreserved() {
        XCTAssertEqual(ErrorCode("flux_capacitor"), .unknown("flux_capacitor"))
        XCTAssertEqual(ErrorCode("join_failed"), .joinFailed)
        XCTAssertEqual(ErrorCode("station_enabled"), .stationEnabled)
        XCTAssertEqual(ErrorCode("internal"), .internalError)
        XCTAssertEqual(ErrorCode("update_already_attempted"), .updateAlreadyAttempted)
        XCTAssertEqual(ErrorCode.updateAlreadyAttempted.rawValue, "update_already_attempted")
        XCTAssertEqual(ErrorCode.stationEnabled.rawValue, "station_enabled")
        XCTAssertEqual(ErrorCode.internalError.rawValue, "internal")
    }

    // MARK: - Manifest

    func testManifestDecode() throws {
        let json = """
        {
          "version": 1, "state": "published", "session_id": "s000042_k3x9qz",
          "device_id": "7f3c1e2a-9b4d-4c6e-8a15-2d9f0b7c4e21",
          "factory_uuid": "2f2a8be7-2e39-41ce-b5d7-d771b9f1be91",
          "camera_firmware_version": "NORI-CAM-0001",
          "nanopi_firmware_version": "1.0.15",
          "recovered": false, "dropped_segment_indices": [],
          "utc_accuracy_ns": 2213000,
          "absolute_uvc_latency_calibrated": true,
          "imu_time_offset_ns": -5400000,
          "video_bitrate_mbps": 16,
          "segments": [
            { "index": 0,
              "video":  { "name": "s000042_k3x9qz_00000.ts", "size_bytes": 241594368, "sha256": "3b7f" },
              "imu":    { "name": "s000042_k3x9qz_00000.csv", "size_bytes": 3962144, "sha256": "9d4c" },
              "frames": { "name": "s000042_k3x9qz_00000_frames.csv", "size_bytes": 148262, "sha256": "5e2d" } }
          ]
        }
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.state, .published)
        XCTAssertEqual(manifest.sessionID, "s000042_k3x9qz")
        XCTAssertEqual(manifest.utcAccuracyNanoseconds, 2_213_000)
        XCTAssertTrue(manifest.absoluteUVCLatencyCalibrated)
        XCTAssertEqual(manifest.imuTimeOffsetNanoseconds, -5_400_000)
        XCTAssertEqual(manifest.deviceId, "7f3c1e2a-9b4d-4c6e-8a15-2d9f0b7c4e21")
        XCTAssertEqual(manifest.factoryUuid, "2f2a8be7-2e39-41ce-b5d7-d771b9f1be91")
        XCTAssertEqual(manifest.cameraFirmwareVersion, "NORI-CAM-0001")
        XCTAssertEqual(manifest.nanopiFirmwareVersion, "1.0.15")
        XCTAssertEqual(manifest.videoBitrateMbps, 16)
        XCTAssertEqual(manifest.segments.count, 1)
        XCTAssertEqual(manifest.segments[0].video?.sizeBytes, 241_594_368)
        XCTAssertEqual(manifest.segments[0].frames?.sha256, "5e2d")
        XCTAssertEqual(manifest.segments[0].kind, .legacy)
        XCTAssertNil(manifest.captureProfile)
        XCTAssertFalse(manifest.artifactsRetired)
        XCTAssertNil(manifest.audio)
        XCTAssertEqual(manifest.captureHealth, .unknown)
    }

    func testManifestV2DualDecode() throws {
        let json = """
        {
          "version": 2, "capture_profile": 2, "state": "published", "session_id": "s000099_47p78o",
          "device_id": "7f3c1e2a-9b4d-4c6e-8a15-2d9f0b7c4e21", "factory_uuid": "abcdef0123456789",
          "camera_firmware_version": "NORI-CAM-0001", "nanopi_firmware_version": "1.1.19",
          "recovered": false, "dropped_segment_indices": null,
          "utc_accuracy_ns": 2213000, "absolute_uvc_latency_calibrated": true, "imu_time_offset_ns": -5400000,
          "video_bitrate_mbps": 5, "capture_health": "pass",
          "audio": { "name": "s000099_47p78o_audio.pcm", "size_bytes": 23040000, "sha256": "a0" },
          "segments": [
            { "index": 0,
              "video_left":  { "name": "s000099_47p78o_00000_left.ts",  "size_bytes": 75000000, "sha256": "l0" },
              "video_right": { "name": "s000099_47p78o_00000_right.ts", "size_bytes": 74000000, "sha256": "r0" },
              "mcap":        { "name": "s000099_47p78o_00000.mcap",     "size_bytes": 172000000, "sha256": "m0" },
              "imu":         { "name": "s000099_47p78o_00000.csv",      "size_bytes": 3962144, "sha256": "i0" },
              "frames":      { "name": "s000099_47p78o_00000_frames.csv", "size_bytes": 148262, "sha256": "f0" } }
          ]
        }
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.version, 2)
        XCTAssertEqual(manifest.captureProfile, 2)
        XCTAssertEqual(manifest.captureHealth, .pass)
        XCTAssertEqual(manifest.droppedSegmentIndices, [])
        XCTAssertEqual(manifest.audio?.name, "s000099_47p78o_audio.pcm")
        XCTAssertFalse(manifest.artifactsRetired)
        let segment = manifest.segments[0]
        XCTAssertEqual(segment.kind, .dual)
        XCTAssertNil(segment.video)
        XCTAssertEqual(segment.mcap?.sha256, "m0")
        XCTAssertEqual(segment.artifacts.map(\.role), [.videoLeft, .videoRight, .mcap, .imu, .frames])
        XCTAssertEqual(segment.totalBytes, 75_000_000 + 74_000_000 + 172_000_000 + 3_962_144 + 148_262)
    }

    func testManifestV2RetiredDecode() throws {
        // What a fielded 1.1.x device serves in steady state: one MCAP per
        // segment and nothing else.
        let json = """
        {
          "version": 2, "capture_profile": 2, "artifacts_retired": true, "state": "published",
          "session_id": "s000099_47p78o",
          "device_id": "7f3c1e2a", "factory_uuid": "abcdef0123456789",
          "camera_firmware_version": "NORI-CAM-0001", "nanopi_firmware_version": "1.1.19",
          "recovered": true, "dropped_segment_indices": [2],
          "utc_accuracy_ns": 2213000, "absolute_uvc_latency_calibrated": true, "imu_time_offset_ns": -5400000,
          "video_bitrate_mbps": 5, "capture_health": "fail",
          "segments": [
            { "index": 0, "mcap": { "name": "s000099_47p78o_00000.mcap", "size_bytes": 172000000, "sha256": "m0" } },
            { "index": 1, "mcap": { "name": "s000099_47p78o_00001.mcap", "size_bytes": 171000000, "sha256": "m1" } }
          ]
        }
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertTrue(manifest.artifactsRetired)
        XCTAssertTrue(manifest.recovered)
        XCTAssertEqual(manifest.droppedSegmentIndices, [2])
        XCTAssertEqual(manifest.captureHealth, .fail)
        XCTAssertNil(manifest.audio)
        XCTAssertEqual(manifest.segments.map(\.kind), [.retired, .retired])
        XCTAssertEqual(manifest.segments[1].artifacts.map(\.role), [.mcap])
        XCTAssertNil(manifest.segments[0].imu)
    }

    func testManifestVideoBitrateOptionalOnOldFirmware() throws {
        let json = """
        { "version": 1, "state": "published", "session_id": "s000001_aaaaaa",
          "device_id": "d", "factory_uuid": "f", "camera_firmware_version": "c", "nanopi_firmware_version": "1.0.6",
          "recovered": false, "dropped_segment_indices": [], "utc_accuracy_ns": 1,
          "absolute_uvc_latency_calibrated": false, "imu_time_offset_ns": 0, "segments": [] }
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertNil(manifest.videoBitrateMbps)
    }

    func testManifestIdentityFieldsDefaultToEmptyWhenAbsent() throws {
        // Identity is informational; a manifest that omits it still offloads.
        let json = """
        { "version": 2, "capture_profile": 2, "state": "published", "session_id": "s000003_cdefab",
          "recovered": false, "dropped_segment_indices": [], "utc_accuracy_ns": 1,
          "absolute_uvc_latency_calibrated": true, "imu_time_offset_ns": 0, "segments": [] }
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.deviceId, "")
        XCTAssertEqual(manifest.factoryUuid, "")
        XCTAssertEqual(manifest.cameraFirmwareVersion, "")
        XCTAssertEqual(manifest.nanopiFirmwareVersion, "")
    }

    func testUnrecognizedSegmentShapeHasNoKind() {
        // A future combination must not be guessed into an ack proof.
        let odd = SegmentInfo(index: 3, mcap: ArtifactRef(name: "m", sizeBytes: 1, sha256: "m"),
                              imu: ArtifactRef(name: "i", sizeBytes: 1, sha256: "i"))
        XCTAssertNil(odd.kind)
    }

    // MARK: - Firmware 1.2 manifests

    func testPartialManifestWhileRecording() throws {
        // GET /v1/recordings/{id}/manifest on a still-recording session
        // (tests/store/live_test.go): state "recording", the two sealed
        // pairs as video-only segments, identity fields empty, no audio,
        // CSVs, or utc_fit.
        let json = """
        {"version":2,"state":"recording","session_id":"s000010_livesa","device_id":"","factory_uuid":"","camera_firmware_version":"","nanopi_firmware_version":"","recovered":false,"dropped_segment_indices":[],"utc_accuracy_ns":0,"absolute_uvc_latency_calibrated":false,"imu_time_offset_ns":0,"capture_profile":2,"segments":[{"index":0,"video_left":{"name":"s000010_livesa_00000_left.ts","size_bytes":600,"sha256":"51ceb265c7d314ccb07f48a0d0fdd0d5f2a81d7178573866338177b9e4813d76"},"video_right":{"name":"s000010_livesa_00000_right.ts","size_bytes":700,"sha256":"036376b949970ede66ebabd5993787648a7f724c019e99c901864929975afe79"}},{"index":1,"video_left":{"name":"s000010_livesa_00001_left.ts","size_bytes":600,"sha256":"934d8eb4a995aae815113396ed6a4046e8bf84158639242afa82ecbad5a3ca0d"},"video_right":{"name":"s000010_livesa_00001_right.ts","size_bytes":700,"sha256":"fca8c78afa721f31aee8fbe7a26adc2d220d12c7935c4929e3110089a5529f2a"}}]}
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.state, .recording)
        XCTAssertTrue(manifest.isLive)
        XCTAssertFalse(manifest.isStandalone)
        XCTAssertEqual(manifest.sessionID, "s000010_livesa")
        XCTAssertEqual(manifest.deviceId, "")
        XCTAssertEqual(manifest.captureProfile, 2)
        XCTAssertEqual(manifest.utcAccuracyNanoseconds, 0)
        XCTAssertNil(manifest.utcFit)
        XCTAssertNil(manifest.standalone)
        XCTAssertNil(manifest.audio)
        XCTAssertEqual(manifest.captureHealth, .unknown)
        XCTAssertEqual(manifest.segments.map(\.kind), [.live, .live])
        let segment = manifest.segments[1]
        XCTAssertNil(segment.imu)
        XCTAssertNil(segment.frames)
        XCTAssertNil(segment.mcap)
        XCTAssertFalse(segment.isDelivered)
        XCTAssertEqual(segment.videoLeft?.delivered, false)
        XCTAssertEqual(segment.artifacts.map(\.role), [.videoLeft, .videoRight])
        XCTAssertEqual(segment.totalBytes, 1_300)
    }

    func testPublishedManifestWithDeliveredSegment() throws {
        // After stop, a pair acked mid-session keeps its entries flagged
        // delivered with the acked hashes (tests/store/live_test.go,
        // writeDeliveredDualSession); segment 1 is a normal 1.2 group with
        // no MCAP. utc_fit is always present on a published manifest.
        let json = """
        {"version":2,"state":"published","session_id":"s000001_abcdef","device_id":"device-test","factory_uuid":"LOT7.STATION-042","camera_firmware_version":"camera-test","nanopi_firmware_version":"1.2.0","recovered":false,"dropped_segment_indices":[],"utc_accuracy_ns":4600000,"absolute_uvc_latency_calibrated":true,"imu_time_offset_ns":-5400000,"utc_fit":{"status":"ok"},"capture_profile":2,"audio":{"name":"s000001_abcdef_audio.pcm","size_bytes":400,"sha256":"4164d7eb03b778c5fb093c129a1dcfb9dd1205974bed2514dbabe1c784e2bcad"},"segments":[{"index":0,"video_left":{"name":"s000001_abcdef_00000_left.ts","size_bytes":600,"sha256":"51ceb265c7d314ccb07f48a0d0fdd0d5f2a81d7178573866338177b9e4813d76","delivered":true},"video_right":{"name":"s000001_abcdef_00000_right.ts","size_bytes":700,"sha256":"036376b949970ede66ebabd5993787648a7f724c019e99c901864929975afe79","delivered":true},"imu":{"name":"s000001_abcdef_00000.csv","size_bytes":8,"sha256":"ee9b78e607c5fddf87455952173c622a464332df8262266b50756ffb50a741fb"},"frames":{"name":"s000001_abcdef_00000_frames.csv","size_bytes":11,"sha256":"aa9d6a51103fe6abbf3269eed0eb66e4ce6c368674566327560645f291b62161"}},{"index":1,"video_left":{"name":"s000001_abcdef_00001_left.ts","size_bytes":600,"sha256":"934d8eb4a995aae815113396ed6a4046e8bf84158639242afa82ecbad5a3ca0d"},"video_right":{"name":"s000001_abcdef_00001_right.ts","size_bytes":700,"sha256":"fca8c78afa721f31aee8fbe7a26adc2d220d12c7935c4929e3110089a5529f2a"},"imu":{"name":"s000001_abcdef_00001.csv","size_bytes":7,"sha256":"f07b04c1794641d03883ae7181883ecf2f069ad04bb8266d7343606b830d6717"},"frames":{"name":"s000001_abcdef_00001_frames.csv","size_bytes":10,"sha256":"c01ac5a4704be7bca242e7c9f23b3b46c4ebd26d6c6744dbf8c472ac895b30df"}}]}
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.state, .published)
        XCTAssertFalse(manifest.isLive)
        XCTAssertEqual(manifest.utcFit, UTCFit(status: .ok))
        XCTAssertEqual(manifest.utcFit?.isUTC, true)
        XCTAssertFalse(manifest.isStandalone)
        XCTAssertNil(manifest.standalone)
        XCTAssertNil(manifest.timestampSemantics)
        XCTAssertEqual(manifest.utcAccuracyNanoseconds, 4_600_000)
        XCTAssertEqual(manifest.nanopiFirmwareVersion, "1.2.0")
        XCTAssertEqual(manifest.audio?.sizeBytes, 400)

        let delivered = manifest.segments[0]
        XCTAssertEqual(delivered.kind, .dual)
        XCTAssertTrue(delivered.isDelivered)
        XCTAssertEqual(delivered.videoLeft?.delivered, true)
        XCTAssertEqual(delivered.videoLeft?.sha256, "51ceb265c7d314ccb07f48a0d0fdd0d5f2a81d7178573866338177b9e4813d76")
        // Nothing of the video is left to fetch; only the CSVs are.
        XCTAssertEqual(delivered.artifacts.map(\.role), [.imu, .frames])
        XCTAssertEqual(delivered.totalBytes, 8 + 11)

        let plain = manifest.segments[1]
        XCTAssertEqual(plain.kind, .dual)
        XCTAssertFalse(plain.isDelivered)
        XCTAssertNil(plain.mcap)
        XCTAssertEqual(plain.artifacts.map(\.role), [.videoLeft, .videoRight, .imu, .frames])
        XCTAssertEqual(plain.totalBytes, 600 + 700 + 7 + 10)
    }

    func testStandaloneManifestDecodesUTCFitNone() throws {
        // A device-clock session (tests/store/index_test.go,
        // seedStandaloneSession): both standalone fields, utc_accuracy_ns 0,
        // and the store-derived utc_fit for a manifest that predates the key.
        let json = """
        {"version":1,"state":"published","session_id":"s000002_bcdefa","device_id":"device-test","factory_uuid":"LOT7.STATION-042","camera_firmware_version":"camera-test","nanopi_firmware_version":"1.0.15","recovered":false,"dropped_segment_indices":[],"utc_accuracy_ns":0,"absolute_uvc_latency_calibrated":false,"imu_time_offset_ns":-5400000,"standalone":true,"timestamp_semantics":"device_monotonic_nanoseconds","utc_fit":{"status":"none","reason":"recorded without phone time anchors"},"segments":[{"index":0,"video":{"name":"s000002_bcdefa_00000.ts","size_bytes":23,"sha256":"21848b5bbf21191d70d4e8978191167b2c17fe7b86c2a891327d9de50bd88a26"},"imu":{"name":"s000002_bcdefa_00000.csv","size_bytes":3,"sha256":"d7c6d2a2b81e3cca189128dc349302595b37a633d56b15a1b0b6360cfc905ba8"},"frames":{"name":"s000002_bcdefa_00000_frames.csv","size_bytes":6,"sha256":"594cfd2607d4f09e1ce6241203e418cacfed545063792bc5eab7afaadbf0c4e0"}}]}
        """
        let manifest = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(json.utf8))
        XCTAssertEqual(manifest.utcAccuracyNanoseconds, 0)
        XCTAssertEqual(manifest.standalone, true)
        XCTAssertEqual(manifest.timestampSemantics, "device_monotonic_nanoseconds")
        XCTAssertEqual(manifest.utcFit, UTCFit(status: .noAnchors, reason: "recorded without phone time anchors"))
        XCTAssertEqual(manifest.utcFit?.status.rawValue, "none")
        XCTAssertEqual(manifest.utcFit?.isUTC, false)
        XCTAssertTrue(manifest.isStandalone)
        // The session offloads like any other: a legacy triple.
        XCTAssertEqual(manifest.segments.map(\.kind), [.legacy])

        // An absent utc_accuracy_ns reads as the same "no claim".
        let sparse = """
        { "version": 1, "state": "published", "session_id": "s000002_bcdefa",
          "device_id": "d", "factory_uuid": "f", "camera_firmware_version": "c", "nanopi_firmware_version": "1.2.0",
          "recovered": false, "dropped_segment_indices": [], "absolute_uvc_latency_calibrated": false,
          "imu_time_offset_ns": 0, "standalone": true, "timestamp_semantics": "device_monotonic_nanoseconds",
          "utc_fit": { "status": "failed", "reason": "too few anchors after filtering" }, "segments": [] }
        """
        let decoded = try JSONDecoder.abundance.decode(RecordingManifest.self, from: Data(sparse.utf8))
        XCTAssertEqual(decoded.utcAccuracyNanoseconds, 0)
        XCTAssertEqual(decoded.utcFit?.status, .failed)
        XCTAssertTrue(decoded.isStandalone)
    }

    func testUTCFitUnknownStatusDoesNotFailDecode() throws {
        let fit = try JSONDecoder.abundance.decode(UTCFit.self, from: Data(#"{"status":"partial","reason":"x"}"#.utf8))
        XCTAssertEqual(fit.status, .unknown)
        XCTAssertEqual(fit.reason, "x")
        XCTAssertFalse(fit.isUTC)
    }

    // MARK: - 1.1.x snapshot additions

    func testSnapshotRebootRequiredAndStorageParked() throws {
        let json = """
        {
          "meta": { "boot_id": "b", "device_uptime_s": 120.5, "time_synced": true },
          "storage": {
            "record_target": "/mnt/sdcard/recordings",
            "volumes": [ { "mountpoint": "/mnt/sdcard", "mounted": true, "total_bytes": 1, "free_bytes": 1, "used_bytes": 0, "used_pct": 0 } ]
          },
          "recording": { "state": "idle", "available": false, "segment_seconds": 120, "segments_on_disk": 0,
                         "error_code": "storage_parked", "error_msg": "recording parked until storage frees up: sd_budget",
                         "halt_reason": "sd_budget" },
          "update": { "reboot_required": true, "previous_version": "1.1.25", "installed_version": "1.2.0" }
        }
        """
        let snapshot = try JSONDecoder.abundance.decode(DeviceSnapshot.self, from: Data(json.utf8))
        XCTAssertTrue(snapshot.rebootRequired)
        XCTAssertEqual(snapshot.update?.installedVersion, "1.2.0")
        XCTAssertEqual(snapshot.storage?.volumes?.count, 1)
        XCTAssertEqual(snapshot.recordingErrorCode, .storageParked)
        XCTAssertEqual(snapshot.haltReason, .sdBudget)
        // 1.1.x's staging_low is no longer a known reason.
        XCTAssertEqual(HaltReason("staging_low"), .unknown)

        let plain = try JSONDecoder.abundance.decode(
            DeviceSnapshot.self,
            from: Data(#"{"meta":{"boot_id":"b","device_uptime_s":1,"time_synced":true}}"#.utf8)
        )
        XCTAssertFalse(plain.rebootRequired)
        XCTAssertNil(plain.haltReason)
        XCTAssertNil(plain.recordingErrorCode)
    }

    func testNewErrorCodesRoundtrip() {
        let pairs: [(String, ErrorCode)] = [
            ("reboot_required", .rebootRequired), ("station_disabled", .stationDisabled),
            ("dual_stream", .dualStream), ("left_sha_mismatch", .leftShaMismatch),
            ("right_sha_mismatch", .rightShaMismatch), ("mcap_sha_mismatch", .mcapShaMismatch),
            ("too_large", .tooLarge),
            ("recorder_stopping", .recorderStopping), ("pts_cache_missing", .ptsCacheMissing),
            ("bad_proof", .badProof),
        ]
        for (raw, code) in pairs {
            XCTAssertEqual(ErrorCode(raw), code)
            XCTAssertEqual(code.rawValue, raw)
        }
        XCTAssertTrue(ErrorCode.mcapShaMismatch.isHashMismatch)
        XCTAssertFalse(ErrorCode.rebootRequired.isHashMismatch)
        XCTAssertFalse(ErrorCode.ptsCacheMissing.isHashMismatch)
    }

    func testSegmentReadyNudgeOnV2Segment() throws {
        let line = #"{"v":1,"seq":9,"ts":1.0,"data":{"type":"segment_ready","segment":{"session":"s000099_47p78o","index":4,"video":{"name":"","size_bytes":0,"sha256":""},"imu":{"name":"s000099_47p78o_00004.csv","size_bytes":2,"sha256":"bb"},"frames":{"name":"s000099_47p78o_00004_frames.csv","size_bytes":3,"sha256":"cc"}}}}"#
        let frame = try JSONDecoder.abundance.decode(Envelope<LiveFrame>.self, from: Data(line.utf8)).data
        XCTAssertEqual(frame.segment?.isNudgeOnly, true)
    }

    // MARK: - Time anchor (fpga_ns vs monotonic_ns)

    func testTimeAnchorDecodesFinalizedFieldName() throws {
        let json = """
        { "time_synced": true, "boot_id": "b", "utc_unix_ns": 1784873042123456789,
          "fpga_ns": 8123456789012, "uncertainty_ns": 3500000 }
        """
        let anchor = try JSONDecoder.abundance.decode(TimeAnchor.self, from: Data(json.utf8))
        XCTAssertEqual(anchor.fpgaNanoseconds, 8_123_456_789_012)
        XCTAssertEqual(anchor.uncertaintyNanoseconds, 3_500_000)
    }

    func testTimeAnchorDecodesPreviousAnchorVerdict() throws {
        // internal/httpapi/time.go: present only when the request carried
        // previous_round_trip_ns; {round_trip_ns, uncertainty_ns, dropped}.
        let corrected = """
        { "time_synced": true, "boot_id": "b", "utc_unix_ns": 1784873042123456789,
          "fpga_ns": 8123456789012, "uncertainty_ns": 3500000,
          "previous_anchor": { "round_trip_ns": 9000000, "uncertainty_ns": 4500000, "dropped": false } }
        """
        let anchor = try JSONDecoder.abundance.decode(TimeAnchor.self, from: Data(corrected.utf8))
        XCTAssertEqual(
            anchor.previousAnchor,
            PreviousAnchor(roundTripNanoseconds: 9_000_000, uncertaintyNanoseconds: 4_500_000, dropped: false)
        )

        let dropped = """
        { "time_synced": true, "boot_id": "b", "utc_unix_ns": 1784873042123456789,
          "fpga_ns": 8123456789012, "uncertainty_ns": 3500000,
          "previous_anchor": { "round_trip_ns": 1200000000, "uncertainty_ns": 3500000, "dropped": true } }
        """
        let droppedAnchor = try JSONDecoder.abundance.decode(TimeAnchor.self, from: Data(dropped.utf8))
        XCTAssertEqual(droppedAnchor.previousAnchor?.dropped, true)
        XCTAssertEqual(droppedAnchor.previousAnchor?.roundTripNanoseconds, 1_200_000_000)

        // Absent on the first anchor of a boot and on older firmware.
        let plain = """
        { "time_synced": true, "boot_id": "b", "utc_unix_ns": 1, "fpga_ns": 2, "uncertainty_ns": 3 }
        """
        XCTAssertNil(try JSONDecoder.abundance.decode(TimeAnchor.self, from: Data(plain.utf8)).previousAnchor)
    }

    func testTimeAnchorDecodesFirmware106FieldName() throws {
        let json = """
        { "time_synced": true, "boot_id": "b", "utc_unix_ns": 1784873042123456789,
          "monotonic_ns": 8123456789012 }
        """
        let anchor = try JSONDecoder.abundance.decode(TimeAnchor.self, from: Data(json.utf8))
        XCTAssertEqual(anchor.fpgaNanoseconds, 8_123_456_789_012)
        // uncertainty defaults when the wire omits it
        XCTAssertEqual(anchor.uncertaintyNanoseconds, 1_000_000_000)
    }

    // MARK: - SSE frames

    func testSSEFrameDecoding() throws {
        let lines = [
            #"{"v":1,"seq":8,"ts":1784873304.201,"data":{"type":"session_published","session":"s000042_k3x9qz","segment_count":2}}"#,
            #"{"v":1,"seq":9,"ts":1784873304.412,"data":{"type":"segment_ready","segment":{"session":"s000042_k3x9qz","index":0,"video":{"name":"a.ts","size_bytes":1,"sha256":"aa"},"imu":{"name":"a.csv","size_bytes":2,"sha256":"bb"},"frames":{"name":"a_frames.csv","size_bytes":3,"sha256":"cc"}}}}"#,
            #"{"v":1,"seq":14,"ts":1784873891.032,"data":{"type":"error","code":"recording_interrupted","message":"gst-launch exited","snapshot":{"meta":{"boot_id":"b","device_uptime_s":1,"time_synced":true},"recording":{"state":"recording","available":true,"segment_seconds":120,"segments_on_disk":7,"session_id":"s000043_mv2rte","gst_restarts":1}}}}"#,
        ]
        let frames = try lines.map {
            try JSONDecoder.abundance.decode(Envelope<LiveFrame>.self, from: Data($0.utf8)).data
        }

        XCTAssertEqual(frames[0].type, "session_published")
        XCTAssertEqual(frames[0].session, "s000042_k3x9qz")
        XCTAssertEqual(frames[0].segmentCount, 2)

        XCTAssertEqual(frames[1].segment?.index, 0)
        XCTAssertEqual(frames[1].segment?.frames.sha256, "cc")

        XCTAssertEqual(EventCode(frames[2].code ?? ""), .recordingInterrupted)
        XCTAssertEqual(frames[2].snapshot?.recording?.gstRestarts, 1)
    }

    // MARK: - Listings

    func testRecordingsListShapes() throws {
        let json = """
        { "recordings": [
            { "id": "s000042_k3x9qz", "segment_count": 2, "total_bytes": 486842032, "state": "ready" },
            { "id": "s000041_ve7wp2", "segment_count": 0, "total_bytes": 241742398,
              "state": "incomplete", "reason": "session has no publishable segments" } ] }
        """
        struct Response: Decodable {
            let recordings: [Wire]
            struct Wire: Decodable {
                let id: String
                let segmentCount: Int
                let totalBytes: Int64
                let state: String
                let reason: String?
            }
        }
        let response = try JSONDecoder.abundance.decode(Response.self, from: Data(json.utf8))
        XCTAssertEqual(SessionState(response.recordings[0].state), .ready)
        XCTAssertEqual(SessionState(response.recordings[1].state), .incomplete)
        XCTAssertEqual(response.recordings[1].reason, "session has no publishable segments")
    }

    func testRecordingsListLiveStandaloneAndFailedShapes() async throws {
        // Firmware 1.2 (tests/store/live_test.go, index_test.go): a session
        // still recording lists incomplete with its offerable pair count; a
        // device-clock session is ready with a failed utc_fit; a UTC one is
        // ready with utc_fit ok; a quarantined one is incomplete and not
        // retryable.
        StationURLProtocol.handler = { _ in
            (200, Data("""
            { "recordings": [
                { "id": "s000010_livesa", "segment_count": 2, "total_bytes": 3966, "state": "incomplete",
                  "reason": "recording in progress; 2 segments offerable", "retryable": true },
                { "id": "s000001_abcdef", "segment_count": 1, "total_bytes": 32, "state": "ready",
                  "utc_fit": { "status": "failed", "reason": "too few anchors after filtering" } },
                { "id": "s000097_yyyyyy", "segment_count": 2, "total_bytes": 340000000, "state": "ready",
                  "utc_fit": { "status": "ok" } },
                { "id": "s000098_zzzzzz", "segment_count": 0, "total_bytes": 5, "state": "incomplete",
                  "reason": "publication failed: see publish-failed.json", "retryable": false } ] }
            """.utf8))
        }
        let sessions = try await SessionOffload(connection: testConnection()).list()

        let live = sessions[0]
        XCTAssertEqual(live.state, .incomplete)
        XCTAssertTrue(live.isRecording)
        XCTAssertEqual(live.offerableSegments, 2)
        XCTAssertEqual(live.retryable, true)
        XCTAssertNil(live.utcFit)
        XCTAssertFalse(live.isStandalone)

        let standalone = sessions[1]
        XCTAssertEqual(standalone.state, .ready)
        XCTAssertFalse(standalone.isRecording)
        XCTAssertEqual(standalone.offerableSegments, 0)
        XCTAssertEqual(standalone.utcFit, UTCFit(status: .failed, reason: "too few anchors after filtering"))
        XCTAssertTrue(standalone.isStandalone)
        XCTAssertNil(standalone.retryable)

        let utc = sessions[2]
        XCTAssertEqual(utc.utcFit, UTCFit(status: .ok))
        XCTAssertFalse(utc.isStandalone)

        let failed = sessions[3]
        XCTAssertEqual(failed.state, .incomplete)
        XCTAssertEqual(failed.retryable, false)
        XCTAssertFalse(failed.isRecording)
        XCTAssertFalse(failed.isStandalone)
    }

    func testLiveReasonPinsTheFirmwareFormatString() {
        // internal/store/index.go, describeUnpublished:
        //   fmt.Sprintf("recording in progress; %d segments offerable", offerable)
        // isRecording keys off the prefix and offerableSegments off the
        // tail; a reword on the firmware side must fail here, not in the
        // field.
        for count in [0, 1, 2, 12] {
            let session = RecordingSession(
                id: "s000010_livesa", segmentCount: count, totalBytes: 1, state: .incomplete,
                reason: "recording in progress; \(count) segments offerable", retryable: true
            )
            XCTAssertTrue(session.isRecording, "count \(count)")
            XCTAssertEqual(session.offerableSegments, count)
        }
        XCTAssertEqual(RecordingSession.offerableMarker, " segments offerable")

        // A reworded tail reads as "nothing offerable", never as segmentCount.
        let reworded = RecordingSession(
            id: "s", segmentCount: 4, totalBytes: 1, state: .incomplete,
            reason: "recording in progress; 4 pairs sealed", retryable: true
        )
        XCTAssertTrue(reworded.isRecording)
        XCTAssertEqual(reworded.offerableSegments, 0)

        // A ready session never offers live pairs, whatever its reason.
        let ready = RecordingSession(
            id: "s", segmentCount: 4, totalBytes: 1, state: .ready,
            reason: "recording in progress; 4 segments offerable"
        )
        XCTAssertFalse(ready.isRecording)
        XCTAssertEqual(ready.offerableSegments, 0)
    }

    func testOfferableSegmentsIgnoresSegmentCountOnRollingManifestCard() async throws {
        // A 1.1.x card the device is still writing carries a rolling
        // manifest: stagedSegmentCount falls back to its segment count for
        // the listing while the ledger offers nothing.
        StationURLProtocol.handler = { _ in
            (200, Data("""
            { "recordings": [
                { "id": "s000099_47p78o", "segment_count": 3, "total_bytes": 700000000, "state": "incomplete",
                  "reason": "recording in progress; 0 segments offerable", "retryable": true } ] }
            """.utf8))
        }
        let sessions = try await SessionOffload(connection: testConnection()).list()
        XCTAssertTrue(sessions[0].isRecording)
        XCTAssertEqual(sessions[0].segmentCount, 3)
        XCTAssertEqual(sessions[0].offerableSegments, 0)
    }

    func testRecordingsListOlderFirmwareShapesStillDecode() async throws {
        // A 1.1.x card with a rolling manifest, and a 1.1.x-era entry with
        // neither utc_fit nor retryable.
        StationURLProtocol.handler = { _ in
            (200, Data("""
            { "recordings": [
                { "id": "s000099_47p78o", "segment_count": 3, "total_bytes": 700000000, "state": "incomplete",
                  "reason": "session is still recording; retry shortly" },
                { "id": "s000097_yyyyyy", "segment_count": 2, "total_bytes": 340000000, "state": "ready" } ] }
            """.utf8))
        }
        let sessions = try await SessionOffload(connection: testConnection()).list()
        XCTAssertFalse(sessions[0].isRecording)
        XCTAssertNil(sessions[0].retryable)
        XCTAssertEqual(sessions[1].state, .ready)
        XCTAssertNil(sessions[1].utcFit)
        XCTAssertFalse(sessions[1].isStandalone)
    }

    func testLogsListingNullDecodesEmpty() async throws {
        StationURLProtocol.handler = { _ in (200, Data(#"{"id":"s000099_47p78o","logs":null}"#.utf8)) }
        let logs = try await SessionOffload(connection: testConnection()).logs("s000099_47p78o")
        XCTAssertEqual(logs, [])
    }

    func testLogsListingIncludesTimeAnchorSnapshots() async throws {
        // internal/store/logs.go: the anchor snapshots ride beside
        // clock-model.json with the same {name, size_bytes, sha256} shape.
        StationURLProtocol.handler = { _ in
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
        XCTAssertEqual(logs[3].sha256, "a3")
    }

    // MARK: - Ack proofs on the wire

    func testAckSendsProofForEachSegmentKind() async throws {
        let mcap = ArtifactRef(name: "m.mcap", sizeBytes: 1, sha256: "m0")
        let cases: [(SegmentInfo, String)] = [
            (SegmentInfo(index: 0,
                         video: ArtifactRef(name: "v.ts", sizeBytes: 1, sha256: "v0"),
                         imu: ArtifactRef(name: "i.csv", sizeBytes: 1, sha256: "i0"),
                         frames: ArtifactRef(name: "f.csv", sizeBytes: 1, sha256: "f0")),
             "/v1/recordings/s000042_k3x9qz/segments/0?sha256=v0&csv_sha256=i0&frames_sha256=f0"),
            (SegmentInfo(index: 1,
                         videoLeft: ArtifactRef(name: "l.ts", sizeBytes: 1, sha256: "l1"),
                         videoRight: ArtifactRef(name: "r.ts", sizeBytes: 1, sha256: "r1"),
                         mcap: mcap,
                         imu: ArtifactRef(name: "i.csv", sizeBytes: 1, sha256: "i1"),
                         frames: ArtifactRef(name: "f.csv", sizeBytes: 1, sha256: "f1")),
             "/v1/recordings/s000042_k3x9qz/segments/1?left_sha256=l1&right_sha256=r1&mcap_sha256=m0&csv_sha256=i1&frames_sha256=f1"),
            (SegmentInfo(index: 2, mcap: mcap),
             "/v1/recordings/s000042_k3x9qz/segments/2?mcap_sha256=m0"),
            // Firmware 1.2: a dual segment without an MCAP — four hashes.
            (SegmentInfo(index: 3,
                         videoLeft: ArtifactRef(name: "l.ts", sizeBytes: 1, sha256: "l3"),
                         videoRight: ArtifactRef(name: "r.ts", sizeBytes: 1, sha256: "r3"),
                         imu: ArtifactRef(name: "i.csv", sizeBytes: 1, sha256: "i3"),
                         frames: ArtifactRef(name: "f.csv", sizeBytes: 1, sha256: "f3")),
             "/v1/recordings/s000042_k3x9qz/segments/3?left_sha256=l3&right_sha256=r3&csv_sha256=i3&frames_sha256=f3"),
            // Live pair on a partial manifest — both video hashes only.
            (SegmentInfo(index: 4,
                         videoLeft: ArtifactRef(name: "l.ts", sizeBytes: 1, sha256: "l4"),
                         videoRight: ArtifactRef(name: "r.ts", sizeBytes: 1, sha256: "r4")),
             "/v1/recordings/s000042_k3x9qz/segments/4?left_sha256=l4&right_sha256=r4"),
            // Delivered pair after stop — the CSV hashes only.
            (SegmentInfo(index: 5,
                         videoLeft: ArtifactRef(name: "l.ts", sizeBytes: 1, sha256: "l5", delivered: true),
                         videoRight: ArtifactRef(name: "r.ts", sizeBytes: 1, sha256: "r5", delivered: true),
                         imu: ArtifactRef(name: "i.csv", sizeBytes: 1, sha256: "i5"),
                         frames: ArtifactRef(name: "f.csv", sizeBytes: 1, sha256: "f5")),
             "/v1/recordings/s000042_k3x9qz/segments/5?csv_sha256=i5&frames_sha256=f5"),
        ]
        for (segment, expectedPath) in cases {
            StationURLProtocol.handler = { request in
                XCTAssertEqual(request.httpMethod, "DELETE")
                XCTAssertEqual(request.url?.absoluteString, "http://device.test" + expectedPath)
                return (200, Data(#"{"acked":true}"#.utf8))
            }
            try await SessionOffload(connection: testConnection()).ack("s000042_k3x9qz", segment: segment)
        }
    }

    func testAckRefusesUnrecognizedSegment() async {
        StationURLProtocol.handler = { _ in
            XCTFail("no request should be sent for an unrecognized segment")
            return (500, Data())
        }
        let odd = SegmentInfo(index: 3, mcap: ArtifactRef(name: "m", sizeBytes: 1, sha256: "m"),
                              frames: ArtifactRef(name: "f", sizeBytes: 1, sha256: "f"))
        do {
            try await SessionOffload(connection: testConnection()).ack("s000042_k3x9qz", segment: odd)
            XCTFail("expected a decoding error")
        } catch AbundanceError.decoding {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    // MARK: - Courier against a stubbed device

    /// A partial manifest whose two pairs are tiny known byte strings, so
    /// the download verifier is exercised for real.
    private static let liveVideos: [String: Data] = [
        "s000010_livesa_00000_left.ts": Data("left-0".utf8),
        "s000010_livesa_00000_right.ts": Data("right-0".utf8),
        "s000010_livesa_00001_left.ts": Data("left-1".utf8),
        "s000010_livesa_00001_right.ts": Data("right-1".utf8),
    ]
    private static let livePartialManifest = """
    {"version":2,"state":"recording","session_id":"s000010_livesa","device_id":"","factory_uuid":"","camera_firmware_version":"","nanopi_firmware_version":"","recovered":false,"dropped_segment_indices":[],"utc_accuracy_ns":0,"absolute_uvc_latency_calibrated":false,"imu_time_offset_ns":0,"capture_profile":2,"segments":[{"index":0,"video_left":{"name":"s000010_livesa_00000_left.ts","size_bytes":6,"sha256":"6357027065860dad97ff27ed7f8c2358cf462dca0c6d70c059b3f8a67d3a0fe7"},"video_right":{"name":"s000010_livesa_00000_right.ts","size_bytes":7,"sha256":"a74c4477017c3affb7005d364b87fe9e1dc8a329322d66b7e69200e6254b7fd2"}},{"index":1,"video_left":{"name":"s000010_livesa_00001_left.ts","size_bytes":6,"sha256":"22e50bb65158a5bb78bf8e76ee5680332f6e27784b39325ed9943a6e81cd0f4b"},"video_right":{"name":"s000010_livesa_00001_right.ts","size_bytes":7,"sha256":"71fb77dd8ea71a7e791a396cc3ca76ba42e3c5de879700e1b674e2b299aad5e0"}}]}
    """

    private func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appending(path: "AbundanceDeviceKitTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func testLiveDrainSkipsPTSCacheMissingPairAndContinues() async throws {
        // docs/per-segment-release.md §2.3: mid-session acks are order-free,
        // so a pair the device refuses (pts_cache_missing) is skipped and
        // the next one still acks. Its videos stay on disk for the post-stop run.
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let acks = Acks()
        StationURLProtocol.handler = { request in
            let path = request.url?.path ?? ""
            let method = request.httpMethod ?? ""
            switch (method, path) {
            case ("GET", "/v1/recordings/s000010_livesa/manifest"):
                return (200, Data(Self.livePartialManifest.utf8))
            case ("GET", _) where path.hasSuffix("/video/left") || path.hasSuffix("/video/right"):
                // …/segments/{i}/video/{eye} → the fixture's file name.
                let parts = path.split(separator: "/")
                let index = parts[parts.count - 3]
                let eye = parts[parts.count - 1]
                let name = "s000010_livesa_\(String(repeating: "0", count: 5 - index.count))\(index)_\(eye).ts"
                guard let bytes = Self.liveVideos[name] else { return (404, Data()) }
                return (200, bytes)
            case ("DELETE", "/v1/recordings/s000010_livesa/segments/0"):
                acks.record(path)
                return (409, Data("""
                { "error": { "code": "pts_cache_missing",
                             "message": "segment cannot be released mid-session: its frame-time cache is missing; offload it after stop",
                             "retryable": false } }
                """.utf8))
            case ("DELETE", "/v1/recordings/s000010_livesa/segments/1"):
                acks.record(path)
                return (200, Data(#"{"acked":true}"#.utf8))
            default:
                XCTFail("unexpected \(method) \(path)")
                return (500, Data())
            }
        }

        var phases: [OffloadProgress] = []
        for try await progress in SessionOffload(connection: testConnection()).liveOffload("s000010_livesa", to: directory) {
            phases.append(progress)
        }

        XCTAssertTrue(phases.contains { $0.phase == .skipped(0) && !$0.acked })
        XCTAssertTrue(phases.contains { $0.phase == .segment(1) && $0.acked })
        XCTAssertFalse(phases.contains { $0.phase == .segment(0) && $0.acked })
        XCTAssertEqual(phases.last?.phase, .done)
        XCTAssertEqual(phases.last?.acked, false)
        XCTAssertEqual(acks.paths, [
            "/v1/recordings/s000010_livesa/segments/0",
            "/v1/recordings/s000010_livesa/segments/1",
        ])
        // Both pairs were downloaded and verified before their acks.
        let session = directory.appending(path: "s000010_livesa")
        for (name, bytes) in Self.liveVideos {
            XCTAssertEqual(try Data(contentsOf: session.appending(path: name)), bytes, name)
        }
    }

    func testOffloadRefusesLiveManifestClientSide() async throws {
        let directory = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        StationURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.path, "/v1/recordings/s000010_livesa/manifest")
            return (200, Data(Self.livePartialManifest.utf8))
        }
        do {
            for try await _ in SessionOffload(connection: testConnection()).offload("s000010_livesa", to: directory) {}
            XCTFail("expected sessionStillRecording")
        } catch AbundanceError.sessionStillRecording(let sessionID) {
            XCTAssertEqual(sessionID, "s000010_livesa")
        } catch {
            XCTFail("unexpected \(error)")
        }
        // Nothing was persisted for the refused session.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: directory.appending(path: "s000010_livesa/session-manifest.json").path
        ))
    }

    /// Ack paths in arrival order, recorded from the URLProtocol thread.
    private final class Acks: @unchecked Sendable {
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

    func testArtifactRoutesPerRole() {
        let offload = SessionOffload(connection: testConnection())
        XCTAssertEqual(offload.path(for: .video, session: "s1", index: 4), "/v1/recordings/s1/segments/4")
        XCTAssertEqual(offload.path(for: .videoLeft, session: "s1", index: 4), "/v1/recordings/s1/segments/4/video/left")
        XCTAssertEqual(offload.path(for: .videoRight, session: "s1", index: 4), "/v1/recordings/s1/segments/4/video/right")
        XCTAssertEqual(offload.path(for: .mcap, session: "s1", index: 4), "/v1/recordings/s1/segments/4/mcap")
        XCTAssertEqual(offload.path(for: .imu, session: "s1", index: 4), "/v1/recordings/s1/segments/4/imu")
        XCTAssertEqual(offload.path(for: .frames, session: "s1", index: 4), "/v1/recordings/s1/segments/4/frames")
        XCTAssertEqual(offload.path(for: .audio, session: "s1", index: 4), "/v1/recordings/s1/audio")
    }

    // MARK: - User metadata

    func testAttachUserMetadataPutsJSONWithLength() async throws {
        let document = Data(#"{"version":1,"operator_id":"op-7"}"#.utf8)
        StationURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "PUT")
            XCTAssertEqual(request.url?.absoluteString, "http://device.test/v1/recordings/s000042_k3x9qz/logs/user_metadata.json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Length"), String(document.count))
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Bundle-Signature"), nil)
            return (200, Data(#"{"name":"user_metadata.json","size_bytes":34,"sha256":"ab"}"#.utf8))
        }
        let connection = testConnection()
        let control = RecordingControl(connection: connection, time: TimeSync(connection: connection))
        let receipt = try await control.attachUserMetadata(to: "s000042_k3x9qz", json: document)
        XCTAssertEqual(receipt.name, "user_metadata.json")
        XCTAssertEqual(receipt.sizeBytes, 34)
    }

    private func testConnection() -> DeviceConnection {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StationURLProtocol.self]
        return DeviceConnection(
            baseURL: URL(string: "http://device.test")!,
            token: "token",
            session: URLSession(configuration: configuration)
        )
    }

    func testStorageBreakdown() throws {
        let json = """
        { "mountpoint": "/mnt/sdcard", "total_bytes": 63860375552, "free_bytes": 41203445760,
          "used_bytes": 22656929792, "unaccounted_bytes": 184549376,
          "entries": [ { "name": "recordings", "bytes": 21903261696, "known": true },
                       { "name": "$RECYCLE.BIN", "bytes": 562036736, "known": false } ],
          "scan_seconds": 0.08, "cached_age_s": 0 }
        """
        let breakdown = try JSONDecoder.abundance.decode(StorageBreakdown.self, from: Data(json.utf8))
        XCTAssertEqual(breakdown.entries.count, 2)
        XCTAssertFalse(breakdown.entries[1].known)
        XCTAssertEqual(breakdown.unaccountedBytes, 184_549_376)
        XCTAssertEqual(breakdown.scanSeconds, 0.08)
        XCTAssertEqual(breakdown.cachedAgeS, 0)
    }

    // MARK: - Station models

    func testWifiScanAndStatus() throws {
        let scan = """
        { "networks": [ { "ssid": "HomeNet", "rssi_dbm": -47, "channel": 36, "band": "5",
                          "security": "wpa2", "saved": true } ], "scanned_uptime_s": 8123.4 }
        """
        let decoded = try JSONDecoder.abundance.decode(WifiScan.self, from: Data(scan.utf8))
        XCTAssertEqual(decoded.networks.first?.rssiDbm, -47)
        XCTAssertEqual(decoded.networks.first?.saved, true)
        XCTAssertEqual(decoded.scannedUptimeS, 8_123.4)
        let wifi = """
        { "saved": ["HomeNet"],
          "station": { "ssid": "HomeNet", "state": "connected", "rssi_dbm": -47,
                       "channel": 36, "has_internet": true },
          "ap": { "ssid": "A4-Abundance-1234", "channel": 36, "width_mhz": 20 } }
        """
        let wifiStatus = try JSONDecoder.abundance.decode(WifiStatus.self, from: Data(wifi.utf8))
        XCTAssertEqual(wifiStatus.saved, ["HomeNet"])
        XCTAssertEqual(wifiStatus.station?.state, "connected")
        XCTAssertEqual(wifiStatus.ap.channel, 36)
        XCTAssertEqual(wifiStatus.ap.ssid, "A4-Abundance-1234")
        XCTAssertEqual(wifiStatus.ap.widthMhz, 20)

        // No uplink: the firmware omits ssid/rssi/channel entirely
        // (api.html StationState: those keys are present when connected).
        let disconnected = """
        { "saved": [],
          "station": { "state": "disconnected" },
          "ap": { "ssid": "A4-Abundance-1234", "channel": 6, "width_mhz": 20 } }
        """
        let idle = try JSONDecoder.abundance.decode(WifiStatus.self, from: Data(disconnected.utf8))
        XCTAssertEqual(idle.station?.state, "disconnected")
        XCTAssertNil(idle.station?.ssid)
    }

    func testForgetPercentEncodesSlashInSSID() async throws {
        StationURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "DELETE")
            XCTAssertEqual(request.url?.absoluteString, "http://device.test/v1/wifi/Floor%2FLab")
            return (200, Data(#"{"forgotten":true}"#.utf8))
        }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StationURLProtocol.self]
        let connection = DeviceConnection(
            baseURL: URL(string: "http://device.test")!,
            token: "token",
            session: URLSession(configuration: configuration)
        )

        try await StationControl(connection: connection).forget(ssid: "Floor/Lab")
    }

    // MARK: - Capabilities

    func testCapabilityRoundtrip() throws {
        let wire = ["metrics", "control", "config", "offload", "teleport"]
        let capabilities = Set(wire.map(Capability.init))
        XCTAssertTrue(capabilities.contains(.metrics))
        XCTAssertTrue(capabilities.contains(.unknown("teleport")))

        let encoded = try JSONEncoder().encode(capabilities.sorted { $0.rawValue < $1.rawValue })
        let decoded = try JSONDecoder().decode([Capability].self, from: encoded)
        XCTAssertEqual(Set(decoded), capabilities)
    }

    func testCredentialsRoundtrip() throws {
        let credentials = AbundanceCredentials(
            deviceID: "7f3c1e2a",
            host: "192.168.42.1",
            sessionToken: "tok",
            tokenExpiresAt: Date(timeIntervalSince1970: 1_787_465_042),
            capabilities: [.metrics, .control]
        )
        let decoded = try JSONDecoder().decode(
            AbundanceCredentials.self,
            from: JSONEncoder().encode(credentials)
        )
        XCTAssertEqual(decoded, credentials)
        XCTAssertEqual(decoded.baseURL.absoluteString, "http://192.168.42.1:8443")
    }

    // MARK: - Capture settings

    func testDeviceSettingsDecodeEarly110Shape() throws {
        // The first 1.1.0 builds: no PWM, no AE knobs, the old ranges.
        let json = """
        {
          "anti_flicker_hz": 50,
          "video_bitrate_mbps": 16,
          "accepted": {
            "anti_flicker_hz": [50, 60],
            "video_bitrate_mbps": { "min": 4, "max": 20 }
          }
        }
        """
        let settings = try JSONDecoder.abundance.decode(
            DeviceSettings.self,
            from: Data(json.utf8)
        )
        XCTAssertEqual(settings.antiFlickerHz, .hz50)
        XCTAssertEqual(settings.videoBitrateMbps, 16)
        XCTAssertFalse(settings.pwmMitigation)
        XCTAssertNil(settings.autoExposure)
        XCTAssertEqual(settings.aePinned, [])
        XCTAssertEqual(settings.accepted?.videoBitrateMbps, AcceptedRange(min: 4, max: 20))
        XCTAssertNil(settings.accepted?.pwmMitigationRequiresAntiFlickerHz)
    }

    func testDeviceSettingsDecode1119Shape() throws {
        let json = """
        {
          "anti_flicker_hz": 50, "video_bitrate_mbps": 5, "pwm_mitigation": true,
          "ae_pinned": ["ae_target_luma", "ae_future_knob"],
          "ae_target_luma": 95, "ae_deadband": 4, "ae_damping": 0.7, "ae_full_jump_ratio": 2,
          "ae_full_jump_rest_s": 2, "ae_apply_latency_s": 0.35, "ae_min_actuation_gap_s": 0.35,
          "ae_hold_reapply_s": 2, "ae_highlight_trim": 0.1,
          "accepted": {
            "anti_flicker_hz": [50, 60],
            "video_bitrate_mbps": { "min": 2, "max": 10 },
            "pwm_mitigation": { "values": [false, true], "requires_anti_flicker_hz": 50 },
            "ae_target_luma": { "min": 16, "max": 235 }, "ae_deadband": { "min": 0.5, "max": 60 },
            "ae_damping": { "min": 0.05, "max": 1 }, "ae_full_jump_ratio": { "min": 1, "max": 50 },
            "ae_full_jump_rest_s": { "min": 0, "max": 60 }, "ae_apply_latency_s": { "min": 0, "max": 10 },
            "ae_min_actuation_gap_s": { "min": 0, "max": 10 }, "ae_hold_reapply_s": { "min": 0, "max": 600 },
            "ae_highlight_trim": { "min": 0, "max": 0.9 }
          }
        }
        """
        let settings = try JSONDecoder.abundance.decode(DeviceSettings.self, from: Data(json.utf8))
        XCTAssertEqual(settings.videoBitrateMbps, 5)
        XCTAssertTrue(settings.pwmMitigation)
        // An unknown pinned name is dropped, not fatal.
        XCTAssertEqual(settings.aePinned, [.targetLuma])
        XCTAssertEqual(settings.autoExposure?.targetLuma, 95)
        XCTAssertEqual(settings.autoExposure?[.holdReapplySeconds], 2)
        XCTAssertEqual(settings.accepted?.videoBitrateMbps, AcceptedRange(min: 2, max: 10))
        XCTAssertEqual(settings.accepted?.pwmMitigationRequiresAntiFlickerHz, 50)
        XCTAssertEqual(settings.accepted?.autoExposure[.highlightTrim], AcceptedRange(min: 0, max: 0.9))
        XCTAssertEqual(settings.accepted?.autoExposure.count, 9)
    }

    func testDeviceSettingsPatchEncodesOnlyWhatIsSet() throws {
        var patch = DeviceSettingsPatch(antiFlickerHz: .hz60, videoBitrateMbps: 8)
        patch.set(.fullJumpRestSeconds, to: 3)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder.abundance.encode(patch)) as? [String: Any]
        )
        XCTAssertEqual(object["anti_flicker_hz"] as? Int, 60)
        XCTAssertEqual(object["video_bitrate_mbps"] as? Int, 8)
        XCTAssertEqual(object["ae_full_jump_rest_s"] as? Double, 3)
        XCTAssertEqual(Set(object.keys), ["anti_flicker_hz", "video_bitrate_mbps", "ae_full_jump_rest_s"])

        let reset = DeviceSettingsPatch(aeReset: [.targetLuma, .damping])
        let resetObject = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder.abundance.encode(reset)) as? [String: Any]
        )
        XCTAssertEqual(resetObject["ae_reset"] as? [String], ["ae_target_luma", "ae_damping"])
        XCTAssertEqual(resetObject.count, 1)
    }
}

private final class StationURLProtocol: URLProtocol {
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
