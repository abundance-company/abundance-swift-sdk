# A4 wire samples

Real request and response bodies from A4 firmware **1.3.13 (build number 43)**, taken from
the A4 firmware's source. They were produced by running the firmware's own
code, not typed by hand. Use them as fixtures for client tests and as examples next to
`../openapi.yaml` and `../ble.md`.

## How they were made

The generator lives in `tools/` in Abundance's main repository, next to the firmware, and is not
part of the published package. `tools/generate.sh` copies the firmware
module to a scratch directory. The module is
self-contained (`go.mod` has no `replace` directives). The script then puts two generator tests
into the copy and runs them. The firmware tree itself is never changed.

- `tools/httpapi_wire_samples_test.go` is copied to `tests/httpapi/zz_wire_samples_test.go`
  (package `httpapitest`). It starts the real `internal/httpapi` mux behind a loopback
  `httptest` server, with the same stack as the firmware's own API tests: the real pairing
  store and handshaker, segment and log stores, metrics collector, settings store, event bus,
  and `events.Watcher`. Fakes stand in only where the code touches the OS: a `systemctl` stub
  on `PATH`, the camera probe, the SD mount, filesystem and CID probes, `iw`/`nmcli` output,
  and the reboot/shutdown/eject actions. On-card session folders are laid out the way the
  recorder leaves them.
- `tools/ble_wire_samples_test.go` is copied to `tests/ble/zz_wire_samples_test.go`
  (package `bletest`). It drives the real `ble.Service`, with fakes for BlueZ, hostapd and the
  local HTTP bridge, and calls the real advert encoder and decoders and the MAC and PSK
  functions.

Both tests skip themselves unless `A4_SAMPLES_OUT` is set. To regenerate the samples:

```sh
sdk/api/samples/tools/generate.sh            # scratch dir from mktemp
sdk/api/samples/tools/generate.sh /tmp/fw    # or pick one
```

The script replaces every file here except `README.md` and `tools/`. The output is the same,
byte for byte, on every run and on macOS and Linux: the HTTP handlers see a fixed clock
(1794400000.25, so every SSE `ts` is that value and every latency in the device log is 0ms),
`crypto/rand` is seeded (tokens, BLE nonces, `psk_enc`), and the script pins Go 1.27.3 through
`GOTOOLCHAIN` because the seeded stream can change between Go releases.

`INDEX.http.json` and `INDEX.ble.json` list each file with the exact request, the HTTP status,
and its provenance. Those two files are the machine-readable version of the tables below.
`generate.sh` rewrites them on every run but leaves this README alone, so trust the INDEX files
over the tables. The firmware fields in the tables are from 1.3.7 (37). Nonces and tokens quoted in them are the fixed values every run writes.

## Provenance

| Provenance | Meaning |
|---|---|
| `handler` | The body exactly as the firmware handler wrote it. Only the JSON indentation was changed. |
| `handler+hostfill` | The handler's body, with a few named fields replaced because the test host cannot produce them. Each body was decoded into the firmware's own Go struct (`metrics.DeviceSnapshot`, `metrics.StorageBreakdown`, `events.Envelope`), the fields were set, and the struct was encoded again. All other fields are untouched. |
| `struct` | Built with `json.Marshal` from the firmware's real Go struct or literal, filled with realistic values, because the code that writes it needs hardware. Where a handler serves the result, the real handler served it. |
| `service` / `encoder` | BLE: the bytes the real `ble.Service` returned, or the output of the real encoder functions. |

**Host fill** (status, `/v1/storage` and the SSE snapshots). The fields replaced are
`meta.boot_id` and `meta.device_uptime_s` (read from `/proc`), `storage.record_target` and
`volumes[].mountpoint` (a temp directory on the host), and `volumes[].total_bytes`,
`free_bytes`, `used_bytes`, `used_pct` and `uptime_s` (statfs is a stub when not running on the
device). Also `camera.uptime_s`, and `recording.uptime_s` (the handler's wall-clock
`since_unix` diff, set to the intended value so a second boundary cannot move it). For
`/v1/storage` the sizes were scaled to a 256 GB card that is about 54 GB full. In
`wifi-scan.ok.json` `scanned_uptime_s` is set (from `/proc/uptime`). In `storage.no-card.json`
only `mountpoint` is replaced.

`device-log.ok.json` is not host-filled: the generator gives the firmware's event log a fixed
uptime (5412) and boot id through `eventlog.SetClockForTest`.

**Built from structs** (and why):

- `update-card-result.*`: the receipt the updater writes to the update card
  (`upgrade/results/<device_id>.json`) for outcomes that change nothing on the device
  (`already_current`, `card_older`). These go to the card only, so `GET /v1/update/last-result`
  never returns them. Each file is an `update.Result` written with the real `update.WriteResult`.
- `update-last-result.*`: `last-update-result.json` is written by the updater after a real
  install on the next boot. Each file is an `update.Result` written with the real
  `update.WriteLastResult` and served by the real `GET /v1/update/last-result`. In
  `update-last-result.success.json`, `bundle_received_utc` is the receipt that the real
  `PUT /v1/update/bundle` handler wrote after a `POST /v1/time` in the same run.
- `event.error.buffer-warn.json` and `event.error.buffer-full.json`: the watcher sends these
  only when `used_pct` from statfs is at least 90 or 97, and statfs is a stub on the host. The
  watcher's exact `events.Frame` literals were broadcast and went through the real SSE handler.
- `ble.command.*`: the client writes these. They are built from `ble.CommandJSON` with
  `ble.ComputeMAC`, and the device accepted each of them in the same run.
- `PUT /v1/update/bundle`: the signature verifier was stubbed because there is no signing key.
  The response shape and the update-marker refusal are the real handler's.

The BLE samples use the firmware test suite's published device id
`12345678-90ab-4cde-8f01-23456789abcd` and camera secret `Ab12Cd34Ef56Gh78`, so every `mac`
and `psk_enc` can be derived again. `psk_enc` IVs are fixed at `00 01 .. 0b`. The session Wi-Fi
password in `ble.result.ap-ensure.ok.json` decrypts to `Fk3SessionPw9Abc7Xyz`. The HTTP samples
use the same device id.

## Things these samples show (read before writing a client)

1. **Live-layout sessions (the 1.3 default) are card-only.** Every manifest, segment or
   artifact read returns `409 {"code":"card_only"}` (`error.card-only.json`). The listing
   **does not mark them**. A finished live session lists as `"state":"ready"` with `utc_fit`,
   exactly like a staged session that a phone can offload (compare `s000413_p8m2zt` and
   `s000412_k3f9qa` in `recordings.list.json`). A session still being recorded says
   `"recording in progress; N segments on the card"`. The only way to tell is to read the
   manifest and check for the 409.
2. **Fixed in 1.3.7 (build 37): live manifests as the recorder writes them.** The live seal
   (`abundance-publish-session.py` `_live_segment_entry`, and `docs/live-manifest.md`) writes
   a per-segment integer `"frames"`. Build 37 reads it. `recordings.list.recorder-shaped-live.json`
   and `manifest.error.card-only.recorder-shaped-live.json` use manifests shaped that way: the
   live sessions list as `ready` with `utc_fit` once ended, or `incomplete` with
   `"recording in progress; N segments on the card"` while recording, with their real segment
   counts, and manifest reads return `409 card_only`.
   Firmware before build 37 expects an object there, so `json.Unmarshal` fails on every live
   manifest with at least one segment. On those units the listing shows live sessions as
   `incomplete`, `segment_count: 0`, with the reasons
   `"recording in progress; 0 segments offerable"` and
   `"recording ended without a stop; recovery pending"`, and manifest reads return
   `500 internal` instead of `409 card_only`. These samples do not show that. Compare
   `firmware_number` (below 37 means the defect) rather than guess.
3. `session_published`, `segment_ready` and publish `telemetry` come only from staged-layout
   sessions. A live session appearing on the card produced none of them (the run checks this).
   In `segment_ready` for a capture-profile v2 segment, `video` is empty: the watcher fills only
   the old single-video field, and the per-eye names are in the manifest.
4. `/audio` returns 404 (the PCM sidecar is off and AAC is in the left `.ts`). `/mcap` returns
   404 (1.3 builds no MCAP files). The old single-video segment route returns
   `409 dual_stream` on a v2 segment.
5. `POST /v1/wifi` returns `409 station_disabled` because station mode is off in production.
   No 1.3.x handler emits `pairing_closed`, `bad_proof`, `rate_limited` or
   `restart_required`. Build 40 removed them from `httpx`'s code-to-status table.
6. `PUT /v1/settings` limits `video_bitrate_mbps` to 2 to 10 (default 5). The device's
   `accepted` block in `settings.get.json` gives the ranges.

## Files

### HTTP (`INDEX.http.json`)

| File | Request | Status | Provenance | Note |
|---|---|---|---|---|
| `ack.error.out-of-order.json` | `DELETE /v1/recordings/s000412_k3f9qa/segments/1?left_sha256=ff573565bc3dd5f7d78340f4772b2138960119cec1a145f612907818851704cb&right_sha256=60fb43eb7c9a7f5c2384d20f3d2d100b5992ae93d29be390d6b5e8315db3089b&csv_sha256=510d04218667c83edf108d4734a7721871166dacb4678eb78ce92de6309f120d&frames_sha256=4b83aafcccc1d7cbbbf060ce79c8ff304d66c64585465a8f02783715e7ab8575` | 409 | handler | segment 0 not acked yet (build 40 and later) |
| `ack.error.sha-mismatch.json` | `DELETE /v1/recordings/s000412_k3f9qa/segments/0?left_sha256=00&right_sha256=00&csv_sha256=00&frames_sha256=00` | 409 | handler |  |
| `ack.error.validation.json` | `DELETE /v1/recordings/s000412_k3f9qa/segments/0` | 422 | handler | no hashes |
| `ack.ok.json` | `DELETE /v1/recordings/s000412_k3f9qa/segments/0?left_sha256=031ca5928b19979dc122d4c7a4311d86bd2b3229a13cb264d8f765139451719c&right_sha256=83b43a3b8d7cd3408124a198f8290ac383e0848dcdaae4e7c9014a19fd3dfc1d&csv_sha256=510d04218667c83edf108d4734a7721871166dacb4678eb78ce92de6309f120d&frames_sha256=4b83aafcccc1d7cbbbf060ce79c8ff304d66c64585465a8f02783715e7ab8575` | 200 | handler |  |
| `audio.error.not-found.json` | `GET /v1/recordings/s000412_k3f9qa/audio` | 404 | handler | PCM sidecar is off in 1.3; AAC rides in the left .ts |
| `capabilities.ok.json` | `GET /v1/capabilities` | 200 | handler |  |
| `device-log.error.validation.json` | `GET /v1/device-log?n=0` | 422 | handler |  |
| `device-log.ok.json` | `GET /v1/device-log?n=5` | 200 | handler | durable device event log (diagnostic) |
| `device-reboot.accepted.json` | `POST /v1/device/reboot` | 202 | handler |  |
| `device-reboot.error.recording-active.json` | `POST /v1/device/reboot` | 409 | handler |  |
| `device-shutdown.accepted.json` | `POST /v1/device/shutdown` | 202 | handler |  |
| `discard.ok.json` | `DELETE /v1/recordings/s000411_d4h6rx` | 200 | handler |  |
| `error.camera-absent.json` | `POST /v1/recording/start` | 412 | handler |  |
| `error.capability-denied.json` | `GET /v1/status` | 403 | handler | token granted only offload |
| `error.card-only.json` | `GET /v1/recordings/s000413_p8m2zt/manifest` | 409 | handler | every manifest/segment/artifact read of a live-layout session |
| `error.sd-absent.json` | `POST /v1/recording/start` | 412 | handler |  |
| `error.sd-unsupported-filesystem.json` | `POST /v1/recording/start` | 412 | handler |  |
| `error.time-not-synced.json` | `POST /v1/recording/start` | 412 | handler | newest phone anchor older than 30 s |
| `error.unauthorized.bad-token.json` | `GET /v1/status` | 401 | handler |  |
| `error.unauthorized.json` | `GET /v1/status` | 401 | handler | no Authorization header |
| `error.update-card-inserted.json` | `POST /v1/recording/start` | 412 | handler |  |
| `event.error.buffer-full.json` | `GET /v1/events (one `data:` line)` | 200 | struct | watcher literal broadcast through the real SSE handler (needs used_pct >= 97 from statfs) |
| `event.error.buffer-warn.json` | `GET /v1/events (one `data:` line)` | 200 | struct | watcher literal broadcast through the real SSE handler (needs used_pct >= 90 from statfs) |
| `event.error.recording-interrupted.json` | `GET /v1/events (one `data:` line)` | 200 | handler+hostfill | watcher saw gst_restarts increase. host fill (see above) |
| `event.segment-ready.json` | `GET /v1/events (one `data:` line)` | 200 | handler | staged layout only; never sent for live-layout sessions. For a capture-profile v2 segment video is empty (the watcher fills only the v1 single-video field) |
| `event.session-published.json` | `GET /v1/events (one `data:` line)` | 200 | handler | staged layout only; never sent for live-layout (1.3 default) sessions |
| `event.snapshot.json` | `GET /v1/events (one `data:` line)` | 200 | handler+hostfill | first frame on connect (seq 1); same shape as the 20 s heartbeat. host fill (see above) |
| `event.state.app.json` | `GET /v1/events (one `data:` line)` | 200 | handler+hostfill | broadcast by POST /v1/recording/start before it answers. host fill (see above) |
| `event.state.reconciled.json` | `GET /v1/events (one `data:` line)` | 200 | handler+hostfill | watcher saw camera/recording/stream state change. host fill (see above) |
| `event.telemetry.publishing.json` | `GET /v1/events (one `data:` line)` | 200 | handler+hostfill | staged layout only: publish progress; never sent for live-layout sessions. host fill (see above) |
| `health.ok.json` | `GET /v1/health` | 200 | handler |  |
| `logs.list.json` | `GET /v1/recordings/s000412_k3f9qa/logs` | 200 | handler |  |
| `manifest.error.card-only.recorder-shaped-live.json` | `GET /v1/recordings/s000413_p8m2zt/manifest` | 409 | handler | live manifests as the recorder writes them (per-segment integer "frames"); live sessions offload from the card |
| `manifest.error.not-found.json` | `GET /v1/recordings/s000999_zzzzzz/manifest` | 404 | handler |  |
| `manifest.error.validation.json` | `GET /v1/recordings/not-a-session/manifest` | 422 | handler |  |
| `manifest.staged.json` | `GET /v1/recordings/s000412_k3f9qa/manifest` | 200 | handler | SESSION_LAYOUT=staged only |
| `pair.error.validation.json` | `POST /v1/pair` | 422 | handler |  |
| `pair.ok.json` | `POST /v1/pair {"client_id":"9e1c0a52-31f4-4c2b-8d7e-5a6b7c8d9e0f","client_name":"Pixel 8 (Field)"}` | 200 | handler |  |
| `preview.error.validation.json` | `GET /v1/preview?quality=ultra` | 422 | handler |  |
| `recording-start.accepted.json` | `POST /v1/recording/start` | 202 | handler | 202: start enqueued |
| `recording-start.already-recording.json` | `POST /v1/recording/start` | 200 | handler | 200: nothing changed, current state echoed |
| `recording-start.error.reboot-required.json` | `POST /v1/recording/start` | 412 | handler |  |
| `recording-start.error.recorder-stopping.json` | `POST /v1/recording/start` | 409 | handler |  |
| `recording-stop.accepted.json` | `POST /v1/recording/stop` | 202 | handler | 202: stop enqueued; state is the transitional 'stopping' |
| `recording-stop.idle.json` | `POST /v1/recording/stop` | 200 | handler | 200: nothing was recording, current state echoed |
| `recordings.list.json` | `GET /v1/recordings` | 200 | handler | s000412_k3f9qa staged (phone-offloadable), s000413_p8m2zt + s000411_d4h6rx live ended (card_only), s000414_w5c7nb live being recorded |
| `recordings.list.recorder-shaped-live.json` | `GET /v1/recordings` | 200 | handler | live manifests as the recorder writes them (per-segment integer "frames") |
| `screener-moment.error.not-found.json` | `GET /v1/screener/moments/5e0c71a2-1` | 404 | handler |  |
| `screener-moment.ok.jpg` | `GET /v1/screener/moments/5e0c71a2-5409870000000` | 200 | handler | Content-Type: image/jpeg; synthetic gradient pixels |
| `screener-moments.empty.json` | `GET /v1/screener/moments` | 200 | handler |  |
| `screener-moments.list.json` | `GET /v1/screener/moments` | 200 | handler |  |
| `sd-eject.ok.json` | `POST /v1/sd/eject` | 200 | handler |  |
| `segment-mcap.error.not-found.json` | `GET /v1/recordings/s000412_k3f9qa/segments/0/mcap` | 404 | handler | 1.3 builds no MCAPs |
| `segment-video.error.card-only.json` | `GET /v1/recordings/s000413_p8m2zt/segments/0/video/left` | 409 | handler |  |
| `segment.error.dual-stream.json` | `GET /v1/recordings/s000412_k3f9qa/segments/0` | 409 | handler | v1 single-video route on a capture-profile v2 segment |
| `settings.error.validation.json` | `PUT /v1/settings` | 422 | handler |  |
| `settings.get.json` | `GET /v1/settings` | 200 | handler | firmware defaults |
| `settings.put.error.recording-active.json` | `PUT /v1/settings` | 409 | handler |  |
| `settings.put.json` | `PUT /v1/settings` | 200 | handler | request {"anti_flicker_hz":60,"video_bitrate_mbps":8} |
| `status.idle.json` | `GET /v1/status` | 200 | handler+hostfill | host fill (see above) |
| `status.idle.no-card.json` | `GET /v1/status` | 200 | handler+hostfill | host fill (see above) |
| `status.idle.parked-sd-budget.json` | `GET /v1/status` | 200 | handler+hostfill | host fill (see above) |
| `status.idle.reboot-required.json` | `GET /v1/status` | 200 | handler+hostfill | host fill (see above) |
| `status.idle.stop-reason-max-duration.json` | `GET /v1/status` | 200 | handler+hostfill | host fill (see above) |
| `status.idle.unit-failed.json` | `GET /v1/status` | 200 | handler+hostfill | host fill (see above) |
| `status.idle.vfat-card.json` | `GET /v1/status` | 200 | handler+hostfill | host fill (see above) |
| `status.recording.json` | `GET /v1/status` | 200 | handler+hostfill | host fill (see above) |
| `storage.no-card.json` | `GET /v1/storage?refresh=1` | 200 | handler+hostfill | no card mounted (build 40 and later). host-filled: mountpoint |
| `storage.ok.json` | `GET /v1/storage?refresh=1` | 200 | handler+hostfill | host-filled: mountpoint, total/free/used bytes (statfs stub off-device), recordings entry bytes and unaccounted_bytes scaled to a ~54 GB card, scan_seconds; one extra .Spotlight-V100 entry appended to show known:false |
| `time.error.validation.json` | `POST /v1/time` | 422 | handler |  |
| `time.ok.json` | `POST /v1/time` | 200 | handler | request {"unix_ns":1794400000000000000,"uncertainty_ns":8000000} |
| `time.with-previous-round-trip.json` | `POST /v1/time` | 200 | handler | request {"unix_ns":1794400001500000000,"uncertainty_ns":8000000,"previous_round_trip_ns":21000000} |
| `token-refresh.ok.json` | `POST /v1/token/refresh` | 200 | handler |  |
| `update-bundle.error.already-attempted.json` | `PUT /v1/update/bundle (same bytes again)` | 409 | handler | same bundle again after the updater recorded its attempt (update marker written with update.SaveMarker) |
| `update-bundle.error.recording-active.json` | `PUT /v1/update/bundle` | 409 | handler |  |
| `update-bundle.error.signature-invalid.json` | `PUT /v1/update/bundle` | 400 | handler | no X-Bundle-Signature header |
| `update-bundle.ok.json` | `PUT /v1/update/bundle (X-Bundle-Signature, after POST /v1/time)` | 200 | handler | signature verifier stubbed (test key); response shape is the real handler's |
| `update-card-result.already-current.json` | update card file `upgrade/results/<device_id>.json` | n/a | struct | update card whose bundle the device already runs (confirmed); never returned by `GET /v1/update/last-result` |
| `update-card-result.card-older.json` | update card file `upgrade/results/<device_id>.json` | n/a | struct | card older than running firmware, no force file; never returned by `GET /v1/update/last-result` |
| `update-last-result.error.not-found.json` | `GET /v1/update/last-result` | 404 | handler | no update attempted on this device |
| `update-last-result.signature-invalid.json` | `GET /v1/update/last-result` | 200 | struct |  |
| `update-last-result.success.json` | `GET /v1/update/last-result` | 200 | struct | API-pushed bundle; bundle_received_utc from the receipt PUT /v1/update/bundle wrote |
| `user-metadata.put.json` | `PUT /v1/recordings/s000412_k3f9qa/logs/user_metadata.json` | 200 | handler |  |
| `wifi-forget.error.not-found.json` | `DELETE /v1/wifi/SiteOffice` | 404 | handler | SSID not in the saved list |
| `wifi-scan.error.recording-active.json` | `GET /v1/wifi/scan` | 409 | handler |  |
| `wifi-scan.ok.json` | `GET /v1/wifi/scan` | 200 | handler+hostfill | host-filled: scanned_uptime_s (/proc/uptime) |
| `wifi.get.json` | `GET /v1/wifi` | 200 | handler |  |
| `wifi.post.error.station-disabled.json` | `POST /v1/wifi` | 409 | handler | station mode is off in production (Deps.StationModeEnabled false) |

Each `event.*.json` file is the JSON of one `data:` line from `GET /v1/events`, which is an envelope `{v, seq, ts, data}`. Frames are separated by a blank line, and `: ping` comment lines are sent every 15 s.

### BLE (`INDEX.ble.json`)

| File | Source | Provenance | Note |
|---|---|---|---|
| `ble.advert.halted-stop-report.json` | ble.AdvertPayload (manufacturer data) + ble.Parse* decoders | encoder | recorder parked + unconfirmed stop report; anchor_age_min 255 = never, hands_pct 255 = unknown, problem_since 65535 = none |
| `ble.advert.idle-ap-down.json` | ble.AdvertPayload (manufacturer data) + ble.Parse* decoders | encoder | fresh boot: idle, camera ready, Wi-Fi off, no clock anchor; anchor_age_min 255 = never, hands_pct 255 = unknown, problem_since 65535 = none |
| `ble.advert.idle-ap-up-synced.json` | ble.AdvertPayload (manufacturer data) + ble.Parse* decoders | encoder | after ap_ensure and POST /v1/time; anchor_age_min 255 = never, hands_pct 255 = unknown, problem_since 65535 = none |
| `ble.advert.recording-screener.json` | ble.AdvertPayload (manufacturer data) + ble.Parse* decoders | encoder | recording 12 min, screener live: off_head + static + hands_out; anchor_age_min 255 = never, hands_pct 255 = unknown, problem_since 65535 = none |
| `ble.command.ap-ensure.json` | Command characteristic a4b1e011-... write | struct | mac = hex HMAC-SHA256(secret, "a4ble-v1\|12345678-90ab-4cde-8f01-23456789abcd\|211f5ea940db5e343dda291fd9d4d948\|ap_ensure"), secret = test secret Ab12Cd34Ef56Gh78 |
| `ble.command.stop-seen.json` | Command characteristic write | struct |  |
| `ble.command.time.json` | Command characteristic write | struct | mac covers the exact args bytes: "a4ble-v1\|<device_id>\|<nonce>\|time\|<args>" |
| `ble.info.idle-ap-down.json` | Info characteristic a4b1e010-... read (offset 0) | service | fresh boot: Wi-Fi off until a signed ap_ensure; nonce is single-use, bound to this connection |
| `ble.info.last-stop.json` | Info characteristic read | service | a recording ended without a stop from a phone; confirm with signed stop_seen {seq} |
| `ble.info.recorder-halt.json` | Info characteristic read | service | recorder parked by the card free-space gate |
| `ble.info.recording-screener.json` | Info characteristic read | service | recording, screener live and flagging off_head |
| `ble.result.ap-ensure.ok.json` | Command characteristic read after the write | service | psk_enc decrypts (key HMAC-SHA256(secret, "a4ble-v1\|psk-key\|<device_id>\|<nonce>"), AES-256-GCM, iv = first 12 bytes, aad "a4ble-v1\|<device_id>\|<nonce>\|ap_ensure") to the session Wi-Fi password "Fk3SessionPw9Abc7Xyz" with nonce 211f5ea940db5e343dda291fd9d4d948 |
| `ble.result.auth-failed.json` | Command characteristic read after a write with a wrong MAC | service |  |
| `ble.result.bad-request.json` | Command characteristic read after a malformed write | service |  |
| `ble.result.record-start.ok.json` | Command characteristic read | service | body is POST /v1/recording/start's response |
| `ble.result.record-start.refused.json` | Command characteristic read | service | code/body are the HTTP handler's refusal |
| `ble.result.time.ok.json` | Command characteristic read | service | body is POST /v1/time's response (bridge stubbed with the HTTP sample body) |
| `ble.vectors.json` | ble.SignedMessage / ComputeMAC / PSKKey / EncryptPSK | encoder | every row of ble.md's command-MAC table (commands) and psk_enc; checked by tests/ble TestCommandMACVectors and TestPSKEncCrossPlatformVector |

Advert files show the 20-byte manufacturer data (company id `0xFFFF`) as hex, decoded with the firmware's own `ble.Parse*` functions. The local name in the scan response is `SAI4-<first 8 hex digits of the device id>`, the same as the SoftAP SSID.
