# Changelog

## 1.2.0 (unreleased)

Tracks device firmware 1.2.x. Firmware 1.2 records capture profile 2 —
per-eye H.265 video plus IMU and frame-timing CSVs per 120 s segment, and
one session-level PCM sidecar (S16LE, 48 kHz, stereo) — and offers a
session's sealed video pairs for offload while it is still recording
(`liveOffload`). Every published session offloads; its `utc_fit` says
whether the timestamps are UTC or device-clock.

Cards written by 1.0.x and 1.1.x firmware are still readable: the courier
keeps the legacy `.ts` triple (one panoramic MPEG-TS plus IMU and frames
CSVs per segment, `SegmentKind.legacy`), the 1.1.x MCAP-beside-sources
shape (`.dual` with an `mcap` entry), and retired MCAP-only sessions
(`.retired`). New recordings follow the 1.2 shape. Everything below is
SDK-visible; see the firmware changelog for the on-device story.

### Breaking

- **Station upload is gone.** `StationControl.uploadStatus()`,
  `setUploadTarget(_:)`, `setUploadEnabled(_:)`, and the `UploadTarget`,
  `UploadTargetStatus`, and `UploadStatus` models are removed, as are the
  `AbundanceBroker` contract types and the `reference-broker/` Go
  implementation. Firmware 1.2 has no `PUT/GET /v1/upload` (404) and never
  answers `409 station_enabled`. `ErrorCode.stationEnabled` stays so 1.1.x
  envelopes still decode. The Wi-Fi calls (`scanNetworks`, `join`,
  `savedNetworksAndUplink`, `forget`) remain; `join` stays refused with
  `.device(.stationDisabled)` since 1.1.11.
- **`RecordingSession`** loses `segmentsDrained`, `drainedBytes`, and
  `isDraining` (the eMMC staging drain no longer exists). `isStandalone` is
  now derived from `utcFit` instead of a reason string; the old
  "standalone device-clock session; not offloadable" reason is gone because
  **standalone sessions now list as `.ready` and offload like any other**.
- **`DeviceSnapshot.Storage.staging`** and its `Staging` struct are removed,
  and `HaltReason.stagingLow` is gone: `recording.halt_reason` is only ever
  `sd_budget`.
- **`SegmentKind.dual` no longer requires an MCAP.** A 1.2 segment is
  `video_left` + `video_right` + `imu` + `frames`; a 1.1.x card may still
  list an `mcap` beside them (kept, and still required in that ack) or a
  retired MCAP-only segment (`.retired`, kept).
- **`OffloadProgress.Phase` gains `.skipped(Int)`.** An unrecognized
  segment is reported and left on the device instead of failing the whole
  offload before the first byte; after stop the courier stops walking
  segments there (later acks would be out of order) and `.done` carries
  `acked: false`. Exhaustive switches over `Phase` need the new case.
- **`offload(_:to:)` refuses a session that is still recording** with the
  new client-side `AbundanceError.sessionStillRecording(sessionID:)` rather
  than persisting its partial manifest; use `liveOffload(_:to:)` for that.
  Exhaustive switches over `AbundanceError` need the new case.
- **`DeviceSnapshot.factoryUUID` and `Meta.factoryUuid` are removed**:
  `GET /v1/status` never carried `factory_uuid`. It lives on
  `GET /v1/capabilities` and is now `DeviceIdentity.factoryUUID` (nil until
  the line provisions it); `PairedDeviceStore.record(from:)` reads it from
  `identity()` instead of `status()`.

### Added

- **Live offload (firmware 1.2.0+).** A session still recording lists as
  `.incomplete` with `RecordingSession.isRecording` true and
  `offerableSegments` sealed video pairs. `manifest(_:)` returns its partial
  manifest (`RecordingManifest.isLive`, `state == .recording`, segments of
  `SegmentKind.live` carrying only `videoLeft`/`videoRight`; identity
  fields empty; 404 while nothing is sealed). `liveManifest(_:)` wraps that
  (nil when there is nothing to drain), and `liveOffload(_:to:)` downloads
  each pair, verifies it, and acks it with `ack(_:index:left:right:)`.
  After stop those segments carry `ArtifactRef.delivered == true` on both
  video entries (`SegmentInfo.isDelivered`), `SegmentInfo.artifacts` omits
  them (their routes 404), and the courier acks them with
  `ack(_:index:imu:frames:)`. A pair the device refuses to release
  (`pts_cache_missing`) is reported as `.skipped` and the drain continues
  (mid-session acks are order-free); it offloads after stop.
  `offerableSegments` is parsed from the device's reason string, not
  `segmentCount` (a 1.1.x rolling-manifest card lists a count with
  "0 segments offerable").
- **`UTCFit`** (`utc_fit`: `status` ok / failed / none — `.noAnchors` in
  Swift — plus an optional `reason`) on every ready listing entry
  (`RecordingSession.utcFit`) and every published manifest
  (`RecordingManifest.utcFit`). `RecordingManifest` also decodes
  `standalone` and `timestampSemantics` (`device_monotonic_nanoseconds`)
  and tolerates `utc_accuracy_ns` 0 or absent (standalone sessions make no
  UTC claim); `isStandalone` reads them.
- **`RecordingSession.retryable`** on incomplete entries: true while the
  device is still working on the session, false once only a discard helps.
- **`RecordingState.stopping`** — the device reports it itself; `stop()`
  returns with it and the recorder tears down in the background.
- **`ErrorCode.recorderStopping`** (409, retryable, on `start()` while a
  stop is in flight), **`ErrorCode.ptsCacheMissing`** (409, on a live ack
  the device cannot release yet; offload that segment after stop), and
  **`ErrorCode.badProof`** (403, in the device's status table; reserved).
- `RecordingManifest` tolerates absent identity fields (`device_id`,
  `factory_uuid`, `camera_firmware_version`, `nanopi_firmware_version`
  decode as `""`), and `ack(_:segment:)` throws the "unrecognized segment"
  decoding error instead of trapping if a kind's implied entries are
  missing.
- `RecordingState.error` is documented as 1.1.x-only: firmware 1.2 reports
  a failed recorder unit as `.idle` with `error_code` `unit_failed`.
- **Ack overloads:** `ack(_:index:left:right:imu:frames:)` (dual without an
  MCAP), `ack(_:index:left:right:)` (live), `ack(_:index:imu:frames:)`
  (delivered). `ack(_:segment:)` picks the right one from the manifest
  entry, including the five-hash form when a 1.1.x card lists an MCAP.
- **Time anchors** send `previous_round_trip_ns` — the measured round trip
  of the previous anchor call, in the same exchange or the one before it —
  so the device can widen or drop a slow anchor, and decode the response's
  `previous_anchor` verdict (`{round_trip_ns, uncertainty_ns, dropped}`;
  `TimeSynchronization.previousAnchorDropped`). Cadence: one anchor every
  15 s during recording, a burst of three before start (and at stop).
  `RecordingControl` and `TimeSync` document the 1.2 rules: an anchor
  within 30 s before start, and anchors flowing for the whole recording or
  the session publishes with device-clock timestamps.
- **Session logs** may now list `start-time-anchors.json`,
  `live-time-anchors.json`, and `end-time-anchors.json` beside
  `clock-model.json`; `logs(_:)` and the courier take them like any other
  log.
- `ArtifactRef` gains `delivered` (default false; omitted from the wire
  unless true).

### Unchanged from 1.1.x

- **Preview** decodes H.265 (firmware 1.1.x and later: left eye only,
  1920x1200) and H.264 (firmware 1.0.x: the 3840x1200 side-by-side pair);
  `PreviewSampleBufferAssembler` follows the codec each NAL unit carries.
- **Settings** carry the device's own accepted ranges in
  `DeviceSettings.accepted` (`AcceptedSettings`). On 1.2 firmware those are
  anti-flicker 50/60 Hz, video bitrate 2–10 Mbps per eye (default 5), PWM
  mitigation (50 Hz only), and the nine auto-exposure knobs — unchanged since
  firmware 1.1.19. (1.0.x took 4–20 Mbps for its single panorama.)

### Sample app

- The Station upload toggle, upload-progress rows, and "Station owns
  deletion" gating are gone; the Uplink screen scans, lists, and forgets.
- The synthesized `stopping` overlay is gone: `RecordPhase.stopping` now
  comes from the device.
- Recordings rows read `isRecording`, `retryable`, and `utcFit`.
- `DeviceStore.supportsLiveOffload` (firmware ≥ 1.2.0) sits beside the
  existing firmware gates; the sample does not drive `liveOffload` itself.
