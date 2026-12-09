import XCTest
@testable import AbundanceDeviceKit

/// Firmware 1.3.6 wire shapes for identity, status, events, errors, and
/// time. Error bodies are the firmware's own strings (internal/httpapi and
/// tests/httpapi); snapshot groups follow internal/metrics/snapshot.go,
/// internal/ble/service.go (Health), and internal/sdcard/identity.go.
final class DeviceModelTests: XCTestCase {

    // MARK: - Identity

    func testCapabilitiesDecodeFirmwareNumber() throws {
        // internal/httpapi/firmware_number_test.go: 1.3.6 is build 36; a
        // build without a number leaves the key out.
        let json = """
        { "device_id": "7f3c1e2a", "factory_uuid": "abcdef0123456789",
          "firmware_version": "1.3.6", "firmware_number": 36,
          "capabilities": ["metrics", "control", "config", "offload"] }
        """
        let identity = DeviceIdentity(try JSONDecoder.abundance.decode(WireIdentity.self, from: Data(json.utf8)))
        XCTAssertEqual(identity.firmwareVersion, "1.3.6")
        XCTAssertEqual(identity.firmwareNumber, 36)
        XCTAssertEqual(identity.factoryUUID, "abcdef0123456789")

        let bare = #"{"device_id":"7f3c1e2a","firmware_version":"1.3.6","capabilities":["metrics"]}"#
        let unnumbered = DeviceIdentity(try JSONDecoder.abundance.decode(WireIdentity.self, from: Data(bare.utf8)))
        XCTAssertNil(unnumbered.firmwareNumber)
        XCTAssertNil(unnumbered.factoryUUID)
    }

    // MARK: - Status snapshot

    private static let fullSnapshot = """
    {
      "meta": { "boot_id": "c4a7e9d2-5b31-4f88-9a02-6e7d13c8b540", "device_uptime_s": 8123.4, "time_synced": true },
      "camera": { "state": "ready", "device_path": "/dev/video0", "uptime_s": 8042.7 },
      "storage": {
        "record_target": "/mnt/sdcard/recordings",
        "volumes": [
          { "mountpoint": "/mnt/sdcard", "mounted": true, "filesystem": "exfat", "uptime_s": 8109.2,
            "total_bytes": 127865454592, "free_bytes": 98123456512,
            "used_bytes": 29741998080, "used_pct": 23.3 }
        ],
        "sd_card": { "cid": "fe3432534400000020000002d901a77f", "manfid": "0x0000fe", "oemid": "0x3432",
                     "name": "SD128", "serial": "0x000002d9", "date": "07/2025",
                     "hwrev": "0x2", "fwrev": "0x0", "size_bytes": 127865454592 }
      },
      "recording": { "state": "idle", "available": true, "segment_seconds": 120, "segments_on_disk": 0,
                     "stop_reason": "max_duration" },
      "stream": { "state": "idle", "available": true, "port": 8443 },
      "network": {
        "station": { "state": "disconnected" },
        "ap": { "ssid": "SAI4-7f3c1e2a", "channel": 149, "width_mhz": 80 }
      },
      "ble": { "state": "advertising", "registered": true, "last_probe_ok_ago_s": 12, "probe_failures": 0,
               "recoveries": 1, "last_recovery": "adapter_reset", "info_reads": 40, "commands": 7,
               "auth_failures": 0, "ap_ensures": 3, "advert_updates": 55, "connected_peers": 1,
               "ghost_reaps": 0, "advert_rearms": 2, "hci_transport_errors": 0,
               "hci_force_disconnects": 0, "chip_faults": 0 },
      "thermal": { "zones": [ { "name": "soc-thermal", "type": "soc-thermal", "temp_c": 61.2 },
                              { "name": "gpu-thermal", "temp_c": 55.0 } ],
                   "max_c": 61.2, "session_max_c": 68.4, "throttled": false, "sampled_uptime_s": 8120.0 },
      "power": { "vin_mv": 5080, "vin_min_mv": 4920, "vin_mean_mv": 5040,
                 "undervoltage": false, "undervoltage_events": 2 }
    }
    """

    func testSnapshotDecodesEvery136Group() throws {
        let snapshot = try JSONDecoder.abundance.decode(DeviceSnapshot.self, from: Data(Self.fullSnapshot.utf8))

        XCTAssertEqual(snapshot.storage?.volumes?.first?.filesystem, "exfat")
        XCTAssertEqual(snapshot.cardFilesystem, "exfat")
        XCTAssertTrue(snapshot.cardFilesystemSupported)
        XCTAssertEqual(snapshot.storage?.sdCard?.cid, "fe3432534400000020000002d901a77f")
        XCTAssertEqual(snapshot.storage?.sdCard?.serial, "0x000002d9")
        XCTAssertEqual(snapshot.storage?.sdCard?.sizeBytes, 127_865_454_592)

        XCTAssertEqual(snapshot.recordingState, .idle)
        XCTAssertEqual(snapshot.recording?.stopReason, "max_duration")
        XCTAssertEqual(snapshot.stopReason, .maxDuration)
        XCTAssertNil(snapshot.haltReason)

        XCTAssertEqual(snapshot.network?.station?.state, "disconnected")
        XCTAssertEqual(snapshot.network?.ap?.ssid, "SAI4-7f3c1e2a")
        XCTAssertEqual(snapshot.network?.ap?.widthMhz, 80)

        XCTAssertEqual(snapshot.bleState, .advertising)
        XCTAssertEqual(snapshot.ble?.registered, true)
        XCTAssertEqual(snapshot.ble?.lastProbeOkAgoS, 12)
        XCTAssertEqual(snapshot.ble?.apEnsures, 3)
        XCTAssertEqual(snapshot.ble?.hciForceDisconnects, 0)
        XCTAssertEqual(snapshot.ble?.lastRecovery, "adapter_reset")

        XCTAssertEqual(snapshot.thermal?.zones?.count, 2)
        XCTAssertEqual(snapshot.thermal?.zones?.first?.tempC, 61.2)
        XCTAssertNil(snapshot.thermal?.zones?.last?.type)
        XCTAssertEqual(snapshot.thermal?.maxC, 61.2)
        XCTAssertEqual(snapshot.thermal?.sessionMaxC, 68.4)
        XCTAssertEqual(snapshot.thermal?.throttled, false)
        XCTAssertEqual(snapshot.thermal?.sampledUptimeS, 8120.0)

        XCTAssertEqual(snapshot.power?.vinMv, 5080)
        XCTAssertEqual(snapshot.power?.vinMinMv, 4920)
        XCTAssertEqual(snapshot.power?.vinMeanMv, 5040)
        XCTAssertEqual(snapshot.power?.undervoltage, false)
        XCTAssertEqual(snapshot.power?.undervoltageEvents, 2)

        XCTAssertNil(snapshot.publishing)
        XCTAssertNil(snapshot.publishingPhase)
        XCTAssertNil(snapshot.update)
    }

    func testSnapshotAdditiveGroupsAreOptional() throws {
        // BLE, thermal, and power are absent until sampled or off-platform.
        let json = #"{"meta":{"device_uptime_s":3.0,"time_synced":false}}"#
        let snapshot = try JSONDecoder.abundance.decode(DeviceSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(snapshot.ble)
        XCTAssertNil(snapshot.bleState)
        XCTAssertNil(snapshot.thermal)
        XCTAssertNil(snapshot.power)
        XCTAssertNil(snapshot.stopReason)
        XCTAssertNil(snapshot.cardFilesystem)
        XCTAssertTrue(snapshot.cardFilesystemSupported)
    }

    func testFAT32CardIsReportedUnsupported() throws {
        for fstype in ["vfat", "msdos"] {
            let json = """
            { "meta": { "device_uptime_s": 1, "time_synced": true },
              "storage": { "record_target": "/mnt/sdcard/recordings",
                           "volumes": [ { "mountpoint": "/mnt/sdcard", "mounted": true, "filesystem": "\(fstype)",
                                          "total_bytes": 1, "free_bytes": 1, "used_bytes": 0, "used_pct": 0 } ] } }
            """
            let snapshot = try JSONDecoder.abundance.decode(DeviceSnapshot.self, from: Data(json.utf8))
            XCTAssertEqual(snapshot.cardFilesystem, fstype)
            XCTAssertFalse(snapshot.cardFilesystemSupported, fstype)
        }
    }

    func testUnknownStateValuesDecodeToUnknown() {
        XCTAssertEqual(BLEState("degraded"), .degraded)
        XCTAssertEqual(BLEState("recovering"), .recovering)
        XCTAssertEqual(BLEState("warp"), .unknown)
        XCTAssertEqual(StopReason("max_duration"), .maxDuration)
        XCTAssertEqual(StopReason("clean"), .unknown)
    }

    // MARK: - Error envelopes (firmware strings)

    private func deviceError(_ status: Int, _ json: String) throws -> DeviceError {
        let error = DeviceConnection.error(status: status, body: Data(json.utf8))
        guard case .device(let device) = error else {
            XCTFail("expected .device, got \(error)")
            throw AbundanceError.decoding("not a device error")
        }
        XCTAssertEqual(device.status, status)
        return device
    }

    func testCardOnlyEnvelope() throws {
        // internal/httpapi/offload.go writeStoreError, store.ErrCardOnly.
        let json = #"{"error":{"code":"card_only","message":"this session is offloaded by card at a hub, not by phone","retryable":false}}"#
        let device = try deviceError(409, json)
        XCTAssertEqual(device.code, .cardOnly)
        XCTAssertFalse(device.retryable)
        let error = AbundanceError.device(device)
        XCTAssertTrue(error.isCardOnly)
        XCTAssertEqual(error.deviceCode, .cardOnly)
        XCTAssertFalse(AbundanceError.transport("x").isCardOnly)
        XCTAssertNil(AbundanceError.transport("x").deviceCode)
    }

    func testRecordingStartGateEnvelopes() throws {
        // internal/httpapi/recording.go, pinned by tests/httpapi/recording_test.go.
        let updateCard = try deviceError(412, #"{"error":{"code":"update_card_inserted","message":"an update card is in the slot; put a recording card in","retryable":false}}"#)
        XCTAssertEqual(updateCard.code, .updateCardInserted)
        XCTAssertFalse(updateCard.retryable)

        let fat32 = try deviceError(412, #"{"error":{"code":"sd_unsupported_filesystem","message":"The SD card must be formatted exFAT","retryable":false}}"#)
        XCTAssertEqual(fat32.code, .sdUnsupportedFilesystem)
        XCTAssertEqual(fat32.message, "The SD card must be formatted exFAT")

        let reboot = try deviceError(412, #"{"error":{"code":"reboot_required","message":"firmware update applied; reboot the device before recording","retryable":false}}"#)
        XCTAssertEqual(reboot.code, .rebootRequired)
    }

    func testEveryEmittedCodeRoundTrips() {
        // Every literal code at an httpx.Error{Code:} site in firmware 1.3.10
        // (40) internal/ (plus the computed hash-mismatch family).
        let emitted = [
            "unauthorized", "capability_denied", "not_found", "reboot_required",
            "update_card_inserted", "sd_unsupported_filesystem", "segment_active", "ack_out_of_order",
            "recording_active", "recorder_stopping", "sd_busy", "update_transfer_in_progress",
            "update_already_attempted", "signature_invalid", "length_required",
            "insufficient_space", "join_failed", "station_disabled", "card_only",
            "dual_stream", "sha_mismatch", "csv_sha_mismatch", "frames_sha_mismatch",
            "left_sha_mismatch", "right_sha_mismatch", "mcap_sha_mismatch",
            "pts_cache_missing", "too_large", "sd_absent", "camera_absent",
            "time_not_synced", "validation", "internal",
        ]
        for raw in emitted {
            let code = ErrorCode(raw)
            if case .unknown = code { XCTFail("\(raw) decodes as unknown") }
            XCTAssertEqual(code.rawValue, raw)
        }
    }

    // MARK: - Events

    func testStateFrameCarriesStopReasonAndSource() throws {
        let line = #"{"v":1,"seq":3,"ts":1784873304.2,"data":{"type":"state","source":"reconciled","snapshot":{"meta":{"device_uptime_s":9,"time_synced":true},"recording":{"state":"idle","available":true,"segment_seconds":120,"segments_on_disk":0,"stop_reason":"max_duration"}}}}"#
        let frame = try JSONDecoder.abundance.decode(Envelope<LiveFrame>.self, from: Data(line.utf8)).data
        XCTAssertEqual(frame.type, "state")
        XCTAssertEqual(StateSource(frame.source), .reconciled)
        XCTAssertEqual(frame.snapshot?.stopReason, .maxDuration)
    }

    func testBufferErrorFramesHaveNoSnapshot() throws {
        // internal/events/watcher.go checkBuffer: code + message only.
        for (code, expected) in [("buffer_warn", EventCode.bufferWarn), ("buffer_full", .bufferFull)] {
            let line = #"{"v":1,"seq":5,"ts":1.0,"data":{"type":"error","code":"\#(code)","message":"recording buffer filling"}}"#
            let frame = try JSONDecoder.abundance.decode(Envelope<LiveFrame>.self, from: Data(line.utf8)).data
            XCTAssertEqual(EventCode(frame.code ?? ""), expected)
            XCTAssertNil(frame.snapshot)
        }
    }

    func testFrameWithUnknownKeysStillDecodes() throws {
        // Frame.reason exists on the wire struct; unknown keys are ignored.
        let line = #"{"v":1,"seq":2,"ts":1.0,"data":{"type":"snapshot","reason":"x","snapshot":{"meta":{"device_uptime_s":1,"time_synced":true},"thermal":{"zones":[],"max_c":40,"throttled":false,"sampled_uptime_s":1}}}}"#
        let frame = try JSONDecoder.abundance.decode(Envelope<LiveFrame>.self, from: Data(line.utf8)).data
        XCTAssertEqual(frame.snapshot?.thermal?.maxC, 40)
    }

    // MARK: - Time

    func testTimeAnchorRequiresFpgaNs() {
        // Firmware 1.3 sends fpga_ns and uncertainty_ns on every anchor
        // (internal/httpapi/time.go); the 1.0.6 monotonic_ns spelling is gone.
        let legacy = #"{"time_synced":true,"boot_id":"b","utc_unix_ns":1,"monotonic_ns":2,"uncertainty_ns":3}"#
        XCTAssertThrowsError(try JSONDecoder.abundance.decode(TimeAnchor.self, from: Data(legacy.utf8)))
    }

    func testUTCFitReasonCodes() throws {
        let stale = try JSONDecoder.abundance.decode(
            UTCFit.self,
            from: Data(#"{"status":"none","reason":"stale_phone_time_anchors"}"#.utf8)
        )
        XCTAssertEqual(stale.reasonCode, .stalePhoneTimeAnchors)
        XCTAssertFalse(stale.isUTC)

        let never = try JSONDecoder.abundance.decode(
            UTCFit.self,
            from: Data(#"{"status":"none","reason":"no_phone_time_anchors"}"#.utf8)
        )
        XCTAssertEqual(never.reasonCode, .noPhoneTimeAnchors)
        XCTAssertEqual(never.reasonCode?.rawValue, "no_phone_time_anchors")

        let legacy = UTCFit(status: .noAnchors, reason: "recorded without phone time anchors")
        XCTAssertEqual(legacy.reasonCode, .other("recorded without phone time anchors"))

        XCTAssertNil(UTCFit(status: .ok).reasonCode)
    }
}
