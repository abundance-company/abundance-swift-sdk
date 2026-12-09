# Changelog

## 2.0.0 (2026-12-09)

Tracks device firmware 1.3.x (spec: 1.3.13, build 43). Firmware 1.0 to 1.2
is no longer supported, and the compatibility code for it is gone. The
SDK's main job is now controlling the A4: connecting, recording, preview,
status, settings, updates, and the screener. In the default live session
layout, footage leaves the A4 on its SD card, which you read in a card
reader. Phone offload remains only for sessions that a unit in the staged
layout still serves. The public API of AbundanceDeviceKit no longer depends
on any Abundance cloud service.

### Changed

- **Bluetooth start that answers ok without a recording state.**
  `A4BleClient.startRecording` throws `A4BleError.resultLost` for it and
  does not retry. Firmware 1.3.9 (build 39) and earlier answers that way when
  the start ran past its 45 s deadline and never began. Build 40 (1.3.10)
  and later answer `local_api`. The client retries that start and sends
  `time` again before each retry: the stall leaves the earlier anchor past
  the A4's 30 s limit, so a bare retry got 412 `time_not_synced`.
- **The live-manifest defect is handled per firmware build.**
  `SessionOffload` reads a `500 internal` on a manifest as
  `OffloadPath.card` only on firmware before build 37 (1.3.6 and earlier,
  or a build without a number). On those builds a live session with sealed
  segments answers with that 500. From build 37 the A4 answers
  `409 card_only`, and a 500 is an ordinary device error:
  `offloadPath(for:)` throws it, and `list()` leaves that session's
  `offloadPath` nil.
- **The event stream ends on 401 or 403.** It sends
  `AbundanceEvent.ended(AbundanceError)` and stops. Before, it
  reconnected forever with a token the A4 refused. An expired token
  cannot be refreshed. After a 401 or 403, pair again (a new pairing
  grants `metrics`), then subscribe on the device the pairing returns.
- **Event stream backoff and idle timeout.** Backoff resets to 1 s after
  any connect that got a 200. The idle timeout is 30 s (was 60 s).
- **`DeviceError.status`** is the HTTP status of the response. An error
  code the SDK does not know still has its status, so a client can fall
  back on the status class (4xx or 5xx). `status:` is now the first
  parameter of `DeviceError.init`, so existing calls need it added. A
  `not_found` error that the SDK raises on its own has status 404.
- **Resume works when the `.partial` file already has every byte.** The
  A4 answers `416` to the `Range` request. The SDK hashes the `.partial`
  file. If the hash equals the manifest's SHA-256, the download finishes.
  If not, the SDK deletes the partial and downloads once more without
  `Range`. Before, every retry failed the same way.

### Added

- **Bluetooth onboarding.** Wi-Fi has been off at boot since firmware 1.2.1.
  The SDK scans for the A4 advert, signs `ap_ensure` with the unit's camera
  secret, decrypts the per-boot Wi-Fi password, and joins `SAI4-<id8>`.
  New API: `AbundanceDevice.connectOverBluetooth(_:secrets:wifi:progress:)`,
  `A4Connector`, `A4Connection`, `A4Pairing`, `A4ConnectStep`,
  `A4ConnectError`, `A4BleClient`, `A4BleProtocol`, `A4Advert`,
  `A4AdvertFlags`, `A4ScreenerIssues`, `A4Sighting`, `A4BleInfo`,
  `A4BleError`, `CameraSecretProvider`, `CameraSecretLookup`.
- **Bluetooth commands.** `A4BleClient` sends the signed `time`,
  `record_start`, `record_stop`, and `stop_seen` commands, so an app can
  keep the clock and start or stop a recording without Wi-Fi.
- **Wi-Fi joining.** `WiFiJoiner` with `HotspotWiFiJoiner` (iOS),
  `CoreWLANWiFiJoiner` (macOS), `ManualWiFiJoiner`, and
  `defaultWiFiJoiner()`; `A4WiFiCredentials`.
- **Screener.** `device.screener` (`ScreenerManager`): `moments()` for
  `GET /v1/screener/moments`, `picture(of:)` and `image(of:)` for the JPEG
  of each moment; `ScreenerMoment`, `ScreenerProblem`.
- **Card-only sessions.** `ErrorCode.cardOnly` and
  `AbundanceError.isCardOnly` for `409 card_only`.
  `RecordingSession.offloadPath` (`OffloadPath.card` or `.phone`), resolved
  by `recordings.list()` (pass `resolvingOffloadPath: false` to skip the
  per-session probe) or by `recordings.offloadPath(for:)`.
- **Build numbers.** `firmware_number` from health, pair, and capabilities:
  `AbundanceDevice.firmwareNumber`, `AbundanceDevice.firmwareBuild`,
  `DeviceHealth.firmwareNumber`, `DeviceIdentity.firmwareNumber`, and
  `FirmwareBuild` with `isNewer(than:)`, `isSame(as:)`, and
  `isComparable(with:)`. Compare builds by build number, as the A4 does
  for an update card.
- **Update results.** `UpdateResult` gains `bundleNumber`,
  `previousNumber`, `installedNumber`, `attempts`, `confirmed`,
  `bundleReceivedUTC` (and `bundleReceivedDate`), plus `bundleBuild`,
  `previousBuild`, `installedBuild`, and `deviceRunsBundle`.
  `UpdateStatus.alreadyCurrent` and `.cardOlder` (update card receipts
  only; `lastUpdateResult()` never returns them).
  `maintenance.lastUpdateResult()` returns nil before any attempt.
  `SignedFirmwareBundle` and `sendFirmwareBundle(_:reportProgress:)` check
  the device's receipt against an expected SHA-256.
- **Time before updates.** `sendFirmwareBundle` posts the phone's time
  (`POST /v1/time`) before `PUT /v1/update/bundle`, so the device records
  `bundle_received_utc`. `device.recording` and `device.maintenance` send
  anchors through the same time sync, so every anchor the A4 receives
  belongs to one round-trip correction chain.
- **Status fields.** `DeviceSnapshot.ble`, `.thermal`, `.power`,
  `storage.sdCard`, `volumes[].filesystem`, `recording.stopReason`, with
  typed `StopReason`, `BLEState`, `stopReason`, `rebootRequired`, and
  `cardFilesystemSupported` accessors. `RecordingManifest.sdCard`.
- **UTC fit reasons.** `UTCFitReason` (`.noPhoneTimeAnchors`,
  `.stalePhoneTimeAnchors`) through `UTCFit.reasonCode`.
- **Error codes.** `updateCardInserted` (412) and `sdUnsupportedFilesystem`
  (412).
- **Contract tests.** `ContractSampleTests` decodes every wire sample in
  `sdk/api/samples/` into the SDK's own types and fails on missing
  required fields, unknown enum values, and keys the SDK never reads.

### Changed (API)

- `AbundanceDeviceFinder.ssidPrefix` is now `"SAI4-"`.
  `AbundanceDeviceFinder.ssid(forDeviceID:)` and `defaultPort` are new.
- `RecordingManifest.isLive` is renamed `isPartial`; `isLive` stays as an
  alias.
- `Maintenance.readLastUpdateResult()` is deprecated in favour of
  `lastUpdateResult()`.
- `DeviceWiFiError` is now a typealias of `WiFiJoinError`.
- `AbundanceError` no longer conforms to `LocalizedError`.
- The events and offload docs describe 1.3 behaviour:
  `sessionPublished`, `segmentReady`, and `telemetry` publication events
  fire for staged-layout sessions only.
- On build 38 (1.3.8) and later, `SessionOffload.discard(_:)` throws
  `.device(.recordingActive)` for the session being recorded or stopping.
  1.3.7 and older delete it.
- On build 39 (1.3.9) and later, `SessionOffload.ackLog(_:name:sha256:)`
  throws `.device(.segmentActive)` for a log written in the last 3 s, and
  `.device(.recordingActive)` for a log of the session being recorded or
  stopping. It throws with or without a hash. On 1.3.8 and older, only an
  ack with a hash got `.segmentActive` inside the 3 s window; any other
  ack deleted the log. `offload(_:to:)` retries these for ~10 s, then leaves the log on the
  A4 and reports it as `.log(name)` with `acked: false` instead of
  failing.
- **`ErrorCode.ackOutOfOrder`.** On build 40 (1.3.10) and later the A4
  answers a post-stop segment ack sent ahead of an unacked earlier segment
  with `409 ack_out_of_order`, `retryable: false`. 1.3.9 (39) and earlier
  answer `segment_active` with `retryable: true`, which never clears on
  retry. An exhaustive `switch` over `ErrorCode` needs the new case.
- On build 40 (1.3.10) and later, a firmware bundle upload's
  `.lengthRequired` (a chunked upload) is not retryable, and its
  `.validation` for a body cut short is retryable. 1.3.9 (39) and earlier
  send the opposite flags. An eMMC write failure during the upload is now
  `500 internal`. The upload also answers `.recordingActive` while the
  recorder is starting, not only while recording.
- **`storage()` with no card.** 1.3.9 (39) and earlier answer
  `/v1/storage` with the A4's own root filesystem when no card is mounted.
  On build 40 (1.3.10) and later the answer has zero bytes and no entries.
  The SDK decodes both; on older builds check `snapshot.storage` for a
  mounted volume before showing the result.
- On build 40 (1.3.10) and later, a state change first seen on the 20 s
  heartbeat also sends `stateChanged` (`.reconciled`) just before that
  `snapshot`. `EventCode.bufferWarn` fires once per fill, not again when
  usage falls back from 97 % to between 90 % and 97 %. A restart of the
  A4's daemon mid-recording no longer replays `recordingInterrupted` for
  pipeline restarts already counted.
- On build 40 (1.3.10) and later, a segment index in a path must be plain
  decimal digits with no sign or leading zero. The SDK always sends that
  form; `+1`, `01` or `-1` get `422 validation`.

### Removed

- **Fixed-passphrase Wi-Fi.** `AbundanceDeviceFinder` no longer joins
  `A4-Abundance-...` with a fixed passphrase.
  `joinDeviceNetwork(passphrase:)` is replaced by
  `joinDeviceNetwork(_: A4WiFiCredentials)` (iOS); the password comes from
  `ap_ensure`.
- **Station mode.** `StationControl` and `device.station` are gone, with
  `WifiScan`, `WifiNetwork`, and `WifiStatus`. Station mode is internal and
  `POST /v1/wifi` answers `409 station_disabled` on 1.3.x.
  `StationStatus` and `AccessPoint` remain because `DeviceSnapshot.network`
  uses them.
- **Live offload.** `liveOffload`, `liveManifest(_:)`, and
  `RecordingSession.offerableSegments` are gone. Live-layout sessions are
  card-only.
- **Old artifact shapes.** `SegmentKind.legacy`, `.retired`, and `.live`
  (only `.dual` remains), MCAP downloads and acks (`downloadMCAP`,
  `ack(_:index:mcap:)`, `SegmentInfo.mcap`), the single-video `dual_stream`
  v1 route (`downloadSegment`, `SegmentInfo.video`), the PCM audio sidecar
  (`downloadAudio`, `RecordingManifest.audio`; `GET .../audio` is 404 on
  1.3), and `RecordingManifest.artifactsRetired`. A manifest naming
  artifacts the SDK does not fetch reports them in
  `unsupportedArtifactNames`, and `offload(_:to:)` refuses it rather than
  ack files it did not download.
- **Error codes nothing emits.** `stationEnabled`, `pairingClosed`,
  `badProof`, `restartRequired`, and `rateLimited`. Those strings now
  decode as `.unknown`.
- **`DeviceSnapshot.Recording.currentSegment`** and its
  `CurrentSegment` type. No 1.3.x firmware sends `current_segment`.
- **The `no_softap_password` BLE result code.** No firmware sends it. If
  an A4 did send it, the SDK now treats it like any other unexpected
  code: the command fails.
- **Cloud clients.** `AbundanceFleetClient`, `FleetFirmwareCheck`,
  `FirmwareReleaseFeed`, `PairedDeviceStore`, and `PairedDeviceRecord`
  moved out of AbundanceDeviceKit into the separate, optional
  **AbundanceFleetKit** product. Their errors are
  `AbundanceFleetError.cloud` and `.incompatibleFirmwareRelease` instead of
  `AbundanceError.cloud` and `AbundanceError.incompatibleFirmwareRelease`.
  `FirmwareRelease` and `VerifiedFirmwareBundle` stay in
  AbundanceDeviceKit as plain models. `FirmwareRelease` is no longer
  `Decodable`: the release feed's JSON schema belongs to AbundanceFleetKit,
  which decodes it itself. Build one with its memberwise initializer.

### Known gaps

- Tested on two A4s: one on 1.3.3 development builds (HTTP, Mac
  CoreBluetooth signed commands, and `Examples/AbundanceSample` on an
  iPhone), and one on 1.3.7 from a Mac and an iPhone. On 1.3.10 (40),
  1.3.12 (42) and 1.3.13 (43) the SDK was run only from a Mac, with a
  command-line tool built on it.
- The preview picture on firmware before 1.3.11 (41) looks darker: those
  builds mark the H.265 stream limited range although the pixels are full
  range, and the SDK passes the stream's own colour flags to the decoder.
  From 1.3.11 the stream is marked full range and shows correctly.
- Not yet run: the in-app Wi-Fi join on iOS (`NEHotspotConfiguration`
  needs a paid Apple Developer team; the iPhone joined by hand), and the
  full `time` command on a Bluetooth link with an MTU above 185.

## 1.2.0 (not released)

Tracks device firmware 1.2.x. Firmware 1.2 records capture profile 2:
per-eye H.265 video plus IMU and frame-timing CSVs per 120 s segment, and
one session-level PCM sidecar (S16LE, 48 kHz, stereo). It also offers a
session's sealed video pairs for offload while it is still recording
(`liveOffload`). Every published session offloads; its `utc_fit` says
whether the timestamps are UTC or device-clock.

Cards written by 1.0.x and 1.1.x firmware are still readable: the courier
keeps the legacy `.ts` triple (one panoramic MPEG-TS plus IMU and frames
CSVs per segment, `SegmentKind.legacy`), the 1.1.x MCAP-beside-sources
shape (`.dual` with an `mcap` entry), and retired MCAP-only sessions
(`.retired`). New recordings follow the 1.2 shape.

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
- **`UTCFit`** (`utc_fit`: `status` ok / failed / none, `.noAnchors` in
  Swift, plus an optional `reason`) on every ready listing entry
  (`RecordingSession.utcFit`) and every published manifest
  (`RecordingManifest.utcFit`). `RecordingManifest` also decodes
  `standalone` and `timestampSemantics` (`device_monotonic_nanoseconds`)
  and tolerates `utc_accuracy_ns` 0 or absent (standalone sessions make no
  UTC claim); `isStandalone` reads them.
- **`RecordingSession.retryable`** on incomplete entries: true while the
  device is still working on the session, false once only a discard helps.
- **`RecordingState.stopping`**: the device reports it itself; `stop()`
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
- **Time anchors** send `previous_round_trip_ns`, the measured round trip
  of the previous anchor call, in the same exchange or the one before it,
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
  anti-flicker 50/60 Hz, video bitrate 2 to 10 Mbps per eye (default 5), PWM
  mitigation (50 Hz only), and the nine auto-exposure knobs, unchanged since
  firmware 1.1.19. (1.0.x took 4 to 20 Mbps for its single panorama.)

### Sample app

- The Station upload toggle, upload-progress rows, and "Station owns
  deletion" gating are gone; the Uplink screen scans, lists, and forgets.
- The synthesized `stopping` overlay is gone: `RecordPhase.stopping` now
  comes from the device.
- Recordings rows read `isRecording`, `retryable`, and `utcFit`.
- `DeviceStore.supportsLiveOffload` (firmware ≥ 1.2.0) sits beside the
  existing firmware gates; the sample does not drive `liveOffload` itself.
