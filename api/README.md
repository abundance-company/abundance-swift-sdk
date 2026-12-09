# A4 device API

The A4 is Abundance's head-mounted stereo recorder. This folder describes how a client app talks to one directly. The client can be a phone app, a laptop tool, or your own backend agent on the local network. It needs no Abundance cloud service.

This spec covers firmware 1.3.13 (build 43). The HTTP, event and Bluetooth wire is unchanged since 1.3.10 (build 40). Only firmware 1.3.x is supported.

| File | What it covers |
|---|---|
| [ble.md](ble.md) | Bluetooth LE: the status advert, the GATT service, signed commands (`ap_ensure`, `time`, `record_start`, `record_stop`, `stop_seen`), decrypting the Wi-Fi password, and test vectors |
| [openapi.yaml](openapi.yaml) | The HTTP API on the A4's Wi-Fi: pairing, time, status, settings, recording, preview, screener moments, updates, recordings. The screener is the A4's on-device footage check. A screener moment is a frame it flagged as off the head, covered, dark, blurred, unchanging (`static`) or with no hands in view (`hands_out`). |
| [events.md](events.md) | The live event stream (`GET /v1/events`, Server-Sent Events): frame types and when each fires |
| [samples/](samples/) | Real request and response bodies captured from firmware tests. Check a client against them. |

The reference Swift client is in [`../swift`](../swift) (AbundanceDeviceKit).

---

## The two interfaces

| | Bluetooth LE | Wi-Fi HTTP |
|---|---|---|
| Always on | Yes, from boot | No. Off until a client turns it on over BLE. It then stays on until reboot. |
| What it does | Discover units nearby, read status without connecting, turn Wi-Fi on, set the clock, start or stop recording | Everything: pairing, live status and events, settings, live preview, screener moments, firmware updates, recordings list |
| Auth | HMAC over a single-use nonce, keyed by the per-device [camera secret](#the-camera-secret) | Joining the Wi-Fi uses a per-boot password obtained over BLE. After that, a bearer token from `POST /v1/pair`. |
| Address | GATT service `a4b1e000-0000-4000-8000-00000000a4a4` | `http://192.168.42.1:8443` on the network `SAI4-<id8>`, where `id8` is the first 8 hex characters of the device id. This is plain HTTP, not HTTPS, even though the port is 8443. It is served on the A4's own access point. |

---

## Connecting, end to end

```
 Client                                          A4
   │  1. BLE scan: manufacturer data "A4…"           │  advertising (Wi-Fi off)
   │◀────────────────────────────────────────────────│
   │  2. connect, read Info → device_id, nonce       │
   │────────────────────────────────────────────────▶│
   │  3. write {"op":"ap_ensure",nonce,mac}          │
   │────────────────────────────────────────────────▶│  turns access point on
   │     poll result → ap.psk_enc                    │
   │◀────────────────────────────────────────────────│
   │  4. decrypt psk_enc → Wi-Fi password; disconnect│
   │  5. join Wi-Fi "SAI4-<id8>" (retry ≥3×)         │
   │  6. POST /v1/pair → session_token               │
   │  7. POST /v1/time (phone clock anchor)          │
   │  8. status / events / preview / record / …      │
```

1. **Scan.** Look for manufacturer data under company ID `0xFFFF` that starts with ASCII `"A4"`. Bytes 3 to 6 give the first 8 hex characters of the device id, and the local name is `SAI4-<id8>`. The advert already carries recording state, the camera-ready flag, card free space, firmware version, clock state and screener issues, so a list of nearby units needs no connections. See [ble.md › Advertisement](ble.md#advertisement).
2. **Read Info.** Connect, ask for a large MTU (see [ble.md](ble.md) for sizes), and read the Info characteristic. Check that `device_id` is the unit you expect. Keep the `nonce`. It is single use and expires after 2 min.
3. **Ask for Wi-Fi.** Write `ap_ensure` signed with `HMAC-SHA256(camera secret, "a4ble-v1|<device_id>|<nonce>|ap_ensure")`, then read the Command characteristic until `state` is no longer `pending`. Allow up to ~50 s.
4. **Decrypt the password.** `ap.psk_enc` is AES-256-GCM, with a key derived from the camera secret and the same nonce. See [ble.md › Decrypting the Wi-Fi password](ble.md#decrypting-the-wi-fi-password-psk_enc). Disconnect from BLE as soon as you have it, because the A4 serves one BLE link at a time.
5. **Join Wi-Fi.** Join SSID `SAI4-<id8>` (WPA2-PSK) with that password. Retry the join at least 3 times, ~1.5 s apart. The first attempts right after the BLE link closes can be rejected, because Wi-Fi and Bluetooth share one radio. Do not pin the BSSID (the access point's MAC address). The password stays the same until the A4 reboots. Several phones can share it.
6. **Pair.** `POST /v1/pair` with `{"client_id":"<stable id for this app install>","client_name":"<a name for this app>"}`. Pairing needs no other proof, because being on the A4's Wi-Fi is the credential. The response gives `session_token` (send it as `Authorization: Bearer <token>`), `token_expires_at` (Unix seconds, 30 days by default), `capabilities` (`metrics`, `control`, `config`, `offload`), `device_id`, `firmware_version` and `firmware_number`. Renew the token with `POST /v1/token/refresh`.
7. **Set the clock.** `POST /v1/time` with `{"unix_ns":…,"uncertainty_ns":…}`. The A4 has no battery-backed clock. Each call stores a time anchor, a phone clock reading the A4 keeps for this boot. Anchors are how the A4's footage gets UTC timestamps. Sync after every pairing, before starting a recording (start needs an anchor younger than 30 s), before uploading a firmware bundle (so the update result has `bundle_received_utc`), and periodically while connected. Without anchors, recordings report `utc_fit.reason` `no_phone_time_anchors` (none at all) or `stale_phone_time_anchors` (only old ones).
8. **Use it.** `GET /v1/status` and `GET /v1/events` for live state, `GET /v1/preview` for the live preview stream, `POST /v1/recording/start` and `/stop`, `GET/PUT /v1/settings`, `GET /v1/screener/moments` for flagged frames, and `PUT /v1/update/bundle` for firmware updates. See [openapi.yaml](openapi.yaml) and [events.md](events.md).

**Without Wi-Fi.** A client that only needs to start or stop recording and keep the clock right can stay on BLE: send the signed `time`, `record_start` and `record_stop` commands. They run through the same handlers as the HTTP routes, so they have the same preconditions and errors. The advert shows the result with no connection needed.

### The camera secret

Each A4 has its own camera secret, a short ASCII string. It is stored on the device and used only as BLE key material. It is not the Wi-Fi password and it never goes over the air.

- Each secret belongs to one unit and is looked up by device id. Abundance has not yet settled how it delivers secrets to customers (for example a per-unit card, or a file per purchase order). Until then, ask your Abundance contact for the secrets for your units.
- Anyone who has a unit's secret can turn on its Wi-Fi, pair with it, and control it. Store it like a password, in the platform keychain, and never log it.
- A firmware update does not change the secret. Update bundles never touch device identity, and the secret is part of it.

---

## Versioning

- Each firmware release has a **name** (`firmware_version` / `firmware`, for example `1.3.13`) and a **build number** (`firmware_number`, for example `43`). Build numbers only ever go up. **Compare build numbers, not names**, to order releases. An [update card](#update-cards) is checked by build number. A card with the same build gives `already_current` and an older one gives `card_older`; neither is installed, and both outcomes are recorded on the card only. A bundle pushed over the API installs whatever its number, so compare numbers yourself before pushing.
- The build number is in `GET /v1/health` (no auth), in the `POST /v1/pair` response, in `GET /v1/capabilities`, and in BLE Info. The advert carries only major.minor.patch.
- This spec documents **firmware 1.3.13, build 43**. Wire changes that add fields are backward compatible. Clients must ignore unknown JSON fields and unknown enum values. A breaking change gets a new route, a new BLE op or advert version, or a new major firmware line.
- Firmware 1.0 to 1.2 is not supported. 1.0, 1.1 and the first 1.2.0 build used an always-on access point named `A4-Abundance-…` and did not use BLE to turn Wi-Fi on by default. Wi-Fi has been off at boot, behind the BLE `ap_ensure`, since 1.2.1.

---

## How footage leaves the device

Recordings go onto the A4's microSD card (exFAT; FAT32 cards are refused with `sd_unsupported_filesystem`).

- **By default (firmware 1.3, `live` session layout), footage leaves the A4 on the SD card.** Stop the recording, take the card out, put it in any SD card reader that reads exFAT, and copy `recordings/<session>/`. A hub, Abundance's station that reads and copies A4 cards, does the same. If a card is pulled mid-recording, the segments already listed in the manifest are still complete (see [Card layout](#card-layout-live-sessions)). The HTTP API controls recording but does not carry the video for these sessions:
  - `GET /v1/recordings` still lists them, with their segments and `utc_fit`, which says whether the session's timestamps are UTC. Read it before trusting them.
  - Manifest, segment and artifact reads return **409 `card_only`** ("this session is offloaded by card at a hub, not by phone").
  - **Firmware before 1.3.7 (build 37) reports live sessions wrongly.** On those builds, once a live session had one sealed (finished) segment, the A4 could not read the session's manifest. The listing shows the session as `incomplete`, first with `recording in progress; 0 segments offerable` and then permanently with `recording ended without a stop; recovery pending`. Manifest reads answer `500 internal` instead of `409 card_only`. Builds 37 and later behave as described above. Check `firmware_number`: below 37 has the defect. See "Fixed in 1.3.7" in [openapi.yaml](openapi.yaml).
  - The `session_published` and `segment_ready` events do not fire for them.
  - Audio is the AAC track inside each left-eye `.ts`. There is no separate PCM file, so `/audio` returns 404 for sessions in the older `staged` layout (below) and `409 card_only` for live ones.
- **Phone offload exists only for sessions in the older `staged` layout**, which a unit uses only if Abundance configured it that way. Apps can't change the layout. For those sessions, the recordings listing, manifest, segment download and acknowledge-to-delete routes work as documented in [openapi.yaml](openapi.yaml). The listing has no layout field. To tell the two apart, request the session's manifest: `409 card_only` means the session leaves by card only. Never assume phone offload.
- The card layout is summarised under [Card layout](#card-layout-live-sessions) below.

---

## Card layout (live sessions)

A card reader (for example a hub) reads live-layout sessions straight off the card:

```
recordings/<session>/
  session-manifest.json                  exists before the first frame; rewritten at every segment seal and at the end
  <session>_<NNNNN>_left.ts              left eye, H.265 MPEG-TS, carries the AAC audio
  <session>_<NNNNN>_right.ts             right eye
  <session>_<NNNNN>_frame-times.csv      raw frame clock rows of this segment
  <session>_<NNNNN>_exposure.csv         raw exposure rows of this segment
  <session>_<NNNNN>_imu-samples.csv      raw IMU rows of this segment
  <session>_<NNNNN>_video-pts.csv        left-eye PTS list (optional)
  <session>_<NNNNN>_screen.csv           screener: one row per 30 s window (when the screener ran)
  <session>_<NNNNN>_samples.csv          screener: one row per 1 s sample (when the screener ran)
  time-anchors.json                      this boot's phone time anchors, when there are any
  user_metadata.json                     the app's document (`PUT .../logs/user_metadata.json`); not hashed
  .tmp-segment/                          the recorder's working files; gone once the session ends
```

`NNNNN` is the zero-based segment index, five digits; each segment is 120 s.

`session-manifest.json` (version 3, `"layout":"live"`) is complete at every moment for the segments it lists, so a card can be pulled at any time. Top-level fields include:

- `session_id`, `device_id`, `factory_uuid`, `nanopi_firmware_version`, `boot_id`, `segment_seconds`, `video`, `audio`
- `capture_profile`: a number that names the file set each segment holds. It is 2 here.
- `streams`: `["left","right"]`
- `time`: the clock domain. It is `phone_utc` when a phone anchor from this boot gives frame zero a UTC time. Otherwise it is `device_monotonic`, with a `standalone_reason` of `no_phone_time_anchors` or `stale_phone_time_anchors`.
- `segments`: one entry per sealed left and right pair, in index order with no gaps
- `ended`: null while the session is open

Each segment entry lists its files with `name`, `bytes` and `sha256`, plus the integer counts `frames` and `imu_rows`. The two screener files, when present, are listed under `screen` and `samples`, each with `name`, `bytes`, `rows` and `sha256`. A segment listed after a crash, by boot recovery, has neither. `_samples.csv` starts with a version line; from 1.3.12 (42) it is `#version=2`, which adds the columns `clip`, `gain`, `ae_luma`, `ae_p90` and `ae` after the version 1 columns.

The video in both `.ts` files and the preview is H.265 with full-range pixels. From 1.3.11 (41) the stream says so (full range, BT.601 matrix, BT.709 primaries and transfer). Earlier builds mark it limited range, so a player that trusts the flag shows their footage darker; treat it as full range.

Timestamps in the raw CSVs are device clocks; converting them to UTC uses the phone anchors and happens off the device.

## Update cards

An update card is a separate SD card whose partition label is `UPDATE`. The A4 installs only from a card with that label, and only at power-on; a bundle on a recording card is ignored. On the card:

```
upgrade/<bundle>.tar.gz              one signed bundle
upgrade/<bundle>.tar.gz.sig
upgrade/results/<device_id>.json     one receipt per A4, written by the A4 (the UpdateResult shape)
```

- Power off, swap in the update card, power on, and watch the two green LEDs.
  - Fast blink: the A4 is working.
  - Two solid greens: the A4 runs the card's build. It was just installed, or the A4 already had it.
  - One slow-blinking green: the A4 was not updated. The install failed, or the card is older than the A4.
- The card's build number decides: same build is `already_current`, older is `card_older` and is not installed. These outcomes go to the card's receipt only, never to `GET /v1/update/last-result`.
- The A4 does not restart itself after an install. Until the next power cycle it refuses to record (`reboot_required`), and it never records onto an update card (`update_card_inserted`).

---

## What is internal

Some things on the A4 are not part of the supported API. They can change without notice, and the SDKs do not expose them:

- `GET /v1/debug/ble` (BLE event ring, for field debugging). The `ble` block in `/v1/status` is public: its `state` and `registered` are stable, and its counters are diagnostic (`x-stability: diagnostic`).
- Device configuration keys (`/etc/abundance/abundanced.env`), including `BLE_SECRET_FILE` and the advert and watchdog timings.
- Anything that talks to Abundance's own cloud: fleet management, firmware release feeds, and the device catalog. A client needs none of these to use an A4. Firmware updates are files you upload with `PUT /v1/update/bundle`, or put on an update card (see [Update cards](#update-cards)).
- Station mode, where the A4 joins another Wi-Fi network. It has been disabled since firmware 1.1.11. `POST /v1/wifi` answers 409 `station_disabled`, and the other `/v1/wifi*` routes are leftovers with no public use.

[openapi.yaml](openapi.yaml) marks each internal route with `x-internal: true`.

---

## How this spec is kept current

The firmware is the source of truth; this folder documents it, and the SDKs implement this folder.

- Any firmware change to the wire (an HTTP route, request or response field, error code, event frame, BLE advert byte, GATT characteristic, op, or signing or encryption rule) updates [openapi.yaml](openapi.yaml), [events.md](events.md), [ble.md](ble.md) and [samples/](samples/) in the same release. Update the firmware version at the top of this file and of ble.md with it.
- Where the firmware's code and its own written description could be read differently, this spec follows the code and records the less obvious consequences in [ble.md › Behaviour details](ble.md#behaviour-details).
- The cryptographic test vectors in ble.md match the firmware's own tests and the Swift SDK's unit tests. Change all three together.
- A wire change is not finished until the Swift SDK ([`../swift`](../swift)) handles it, or the change is noted as unsupported there.
