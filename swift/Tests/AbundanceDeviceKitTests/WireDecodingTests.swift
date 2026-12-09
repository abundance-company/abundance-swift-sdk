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

    func testStorageBreakdownWithNullEntries() throws {
        // internal/metrics/breakdown.go: Entries stays nil (JSON null) when the
        // mount directory is empty or unreadable, e.g. no card mounted.
        let json = """
        {"mountpoint":"/mnt/sdcard","total_bytes":0,"free_bytes":0,"used_bytes":0,
         "unaccounted_bytes":0,"entries":null,"scan_seconds":0,"cached_age_s":0}
        """
        let breakdown = try JSONDecoder.abundance.decode(StorageBreakdown.self, from: Data(json.utf8))
        XCTAssertEqual(breakdown.entries, [])
        XCTAssertEqual(breakdown.mountpoint, "/mnt/sdcard")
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
        XCTAssertEqual(device.status, 412)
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

    func testRetiredStatusTableCodesDecodeAsUnknown() throws {
        // No 1.3.x handler emits bad_proof, pairing_closed, restart_required
        // or rate_limited (build 40 dropped them from internal/httpx/errors.go);
        // they are not part of the SDK's enum.
        for raw in ["bad_proof", "pairing_closed", "restart_required", "rate_limited"] {
            XCTAssertEqual(ErrorCode(raw), .unknown(raw))
        }
    }

    func testPlainTextErrorFallsBackToStatus() {
        // Go's mux answers wrong method / unknown path outside the envelope.
        let error = DeviceConnection.error(status: 405, body: Data("Method Not Allowed\n".utf8))
        guard case .unexpectedStatus(405) = error else {
            return XCTFail("expected .unexpectedStatus(405), got \(error)")
        }
    }

    func testUnknownErrorCodeKeepsHTTPStatus() {
        let json = #"{"error":{"code":"flux_capacitor","message":"new in 9.9","retryable":false}}"#
        let error = DeviceConnection.error(status: 503, body: Data(json.utf8))
        guard case .device(let device) = error else { return XCTFail("expected .device, got \(error)") }
        XCTAssertEqual(device.code, .unknown("flux_capacitor"))
        XCTAssertEqual(device.status, 503)
    }

    func testUnknownErrorCodeIsPreserved() {
        XCTAssertEqual(ErrorCode("flux_capacitor"), .unknown("flux_capacitor"))
        XCTAssertEqual(ErrorCode("join_failed"), .joinFailed)
        // Codes no 1.3 handler emits decode as unknown, raw value kept.
        XCTAssertEqual(ErrorCode("station_enabled"), .unknown("station_enabled"))
        XCTAssertEqual(ErrorCode("internal"), .internalError)
        XCTAssertEqual(ErrorCode("update_already_attempted"), .updateAlreadyAttempted)
        XCTAssertEqual(ErrorCode.updateAlreadyAttempted.rawValue, "update_already_attempted")
        XCTAssertEqual(ErrorCode("station_enabled").rawValue, "station_enabled")
        XCTAssertEqual(ErrorCode.internalError.rawValue, "internal")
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
            ("ack_out_of_order", .ackOutOfOrder),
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

    // MARK: - Time anchor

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
