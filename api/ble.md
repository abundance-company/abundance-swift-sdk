# A4 Bluetooth LE reference

Firmware 1.3.13 (build number 43); unchanged since 1.3.10 (build 40). The Bluetooth LE interface is how a client finds an A4, reads its status, and turns its Wi-Fi on. It can also set the clock and start or stop a recording without joining Wi-Fi.

Since firmware 1.2.1 the A4's Wi-Fi access point is off at boot. A client has to send a signed `ap_ensure` command over BLE to turn it on, and the reply carries the Wi-Fi password, encrypted. There is no other way to learn that password. See [README.md](README.md) for the full connection flow.

We checked everything here against the firmware's code and against a second client written independently. Where the two could be read differently, this page follows the firmware's code. [Behaviour details](#behaviour-details) lists the less obvious consequences.

Contents:

1. [Overview](#overview)
2. [Advertisement](#advertisement)
3. [GATT service](#gatt-service)
4. [Info characteristic](#info-characteristic)
5. [Command characteristic](#command-characteristic)
6. [Signing commands](#signing-commands)
7. [Operations](#operations)
8. [Results and errors](#results-and-errors)
9. [Decrypting the Wi-Fi password (`psk_enc`)](#decrypting-the-wi-fi-password-psk_enc)
10. [Test vectors](#test-vectors)
11. [Link etiquette and radio quirks](#link-etiquette-and-radio-quirks)
12. [Security notes](#security-notes)
13. [Internal and not part of the public API](#internal-and-not-part-of-the-public-api)
14. [Behaviour details](#behaviour-details)

---

## Overview

| Item | Value |
|---|---|
| Role | A4 = peripheral, client = central. No bonding or pairing at the BLE layer. |
| Advert | Legacy advertising, connectable, every 150 to 250 ms, with manufacturer data under company ID `0xFFFF` |
| Local name (scan response) | `SAI4-<id8>`, where id8 is the first 8 hex chars of `device_id`. The same string is the Wi-Fi SSID. |
| GATT service | `a4b1e000-0000-4000-8000-00000000a4a4` |
| Info characteristic | `a4b1e010-0000-4000-8000-00000000a4a4`: read |
| Command characteristic | `a4b1e011-0000-4000-8000-00000000a4a4`: write (with response) and read |
| Notifications | None. Clients poll by reading. |
| Authentication | HMAC-SHA256 with the per-device **camera secret** over a single-use nonce |
| Links | One at a time. The A4 stops advertising while a client is connected. |

**The camera secret** is a per-device shared secret. On the device it is stored as `softap.psk`. It is the key for the command MACs and for encrypting the Wi-Fi password. It is never the Wi-Fi password itself, and it never goes over the air. How customers receive the secret for their units is still being decided (see [README.md](README.md#the-camera-secret)).

The **device id** is the A4's UUID in its canonical lowercase 8-4-4-4-12 form, for example `12345678-90ab-4cde-8f01-23456789abcd`. It is the `device_id` field in Info, and the same value appears as `device_id` in `GET /v1/health`. Signed messages use the full string with its hyphens.

---

## Advertisement

### Manufacturer data

The data sits under company ID **`0xFFFF`**. That is the Bluetooth SIG's reserved test ID, not one registered to Abundance. It is not unique to the A4, so **always check the `"A4"` magic** in bytes 0 and 1 before trusting the payload. A registered company ID will replace `0xFFFF` before volume shipping. We will announce that as a change to the wire format, so keep the company ID easy to change in your scanner.

The payload is 20 bytes. All multi-byte integers are little-endian.

| Byte | Field | Encoding |
|---|---|---|
| 0-1 | Magic | ASCII `"A4"` (`0x41 0x34`) |
| 2 | Advert version | `1` |
| 3-6 | Device id prefix | The first 4 bytes of the device id, from its first 8 hex chars, so `12345678…` gives `12 34 56 78`. Lowercase hex of these bytes is the SSID suffix. |
| 7 | Flags | Bit field, see below |
| 8-9 | SD free space | u16, in decimal GB (10⁹ bytes), rounded down, from the first mounted card volume. 0 when no card is mounted. Clamped to 65535. |
| 10-12 | Firmware version | major, minor, patch as u8 each, from the leading `X.Y.Z` of the firmware name. A pre-release suffix such as `-dev.3` is dropped. Each part is clamped to 255. `0.0.0` means unknown. |
| 13-14 | Recording minutes | u16, whole minutes into the current recording. 0 when idle. |
| 15 | Clock anchor age | u8, whole minutes since the last phone time anchor (a clock value a phone sent with `time` or `POST /v1/time`) this boot, clamped to 254. `255` means no anchor this boot. |
| 16 | Screener issues | Bit field, see below. The screener is the A4's live check of the last 30 s of footage. |
| 17 | Hands in view | u8, 0 to 100: the hand model's average over the last 30 s. `255` means unknown (model off, or not recording). |
| 18-19 | Worst issue start | u16: Unix seconds mod 65536, on the phone-anchored clock, of when the worst current screener issue began. `0xFFFF` means no issue, or no anchor this boot to date it. A real value that would land on `0xFFFF` is sent as `0xFFFE`. |

Older firmware sent 13, 16 or 18 bytes. Fields were appended without changing the version byte, so parse by length. Treat a field as absent when the payload is too short to hold it. Only firmware 1.3.x is supported, and every 1.3.x build sends all 20 bytes. A version byte other than `1` means an incompatible layout: ignore the advert, as the firmware's own parser does.

#### Byte 7: flags

| Bit | Mask | Meaning |
|---|---|---|
| 0 | `0x01` | Recording. Set while the recorder state is `recording` or `starting`. `starting` also covers the recorder retrying its pipeline in the middle of a session. |
| 1 | `0x02` | Camera module ready (camera state `ready`) |
| 2 | `0x04` | Wi-Fi access point up (beaconing). Clear from boot until the first successful `ap_ensure`. |
| 3 | `0x08` | Time synced: at least one phone time anchor this boot |
| 4 | `0x10` | BLE degraded: the controller watchdog is recovering the Bluetooth chip, or its recovery steps have not brought it back yet (it keeps retrying) |
| 5 | `0x20` | Recorder halted: it refuses to record. Info `recorder_halt` gives the reason: `sd_budget` (parked for card space) or `unit_failed`. The A4 accepts a start with 202 before the recorder checks storage, so a recorder that halts for card space right after a start shows up in this bit. |
| 6 | `0x40` | Screener warning: two flagged 30 s windows in a row while recording, cleared by the first clean window. Info `screener.warning` names it (`off_head`, `static`). |
| 7 | `0x80` | Stop report: the last recording ended without a stop from a phone, and no phone has confirmed it yet. Set only while the recorder is idle. Details are in Info `last_stop`. Clear it with `stop_seen`. Firmware 1.3.5 and later. |

#### Byte 16: screener issues

These bits describe the last 30 s of footage while recording. They are live feedback for the people wearing the A4, not a quality verdict. The table gives the meaning of each check; `GET /v1/screener/moments` in [openapi.yaml](openapi.yaml) serves the frames behind them.

| Mask | Rule name | Meaning |
|---|---|---|
| `0x80` | (live) | The screener is running and this byte is current. **Without this bit, ignore the rest of the byte and bytes 17 to 19.** |
| `0x01` | `off_head` | The A4 is set down (gyro still) |
| `0x02` | `static` | The picture barely changes |
| `0x04` | `covered` | Most of the picture is flat: the lens is covered or blocked |
| `0x08` | `dark` | Almost black |
| `0x10` | `blur` | Blurred or featureless |
| `0x20` | `hands_out` | No hands in view: the hand model's average over the last 30 s (byte 17) is under 30 (0.30 on the model's 0 to 1 score), with at least 3 frames scored |

"Worst issue" (bytes 18 and 19) uses this order: `off_head`, `covered`, `dark`, `blur`, `hands_out`, `static`. Because bytes 18 and 19 carry a start time rather than an age, they stay fixed while the problem lasts. A client that hears the advert late can still recover the start:

```
start_unix = now_unix - ((now_unix - value) mod 65536)
```

If a different phone set the A4's clock, the start can be a few seconds ahead of your own clock. The formula then wraps and gives a start ~18 h in the past (65536 s). Treat that result as "just now". Allow for up to 600 s of clock difference.

### When the advert changes

The A4 rebuilds the payload every second and re-sends it only when the content has changed:

- A change to the flags or screener bytes goes out at once.
- A move of 10 or more points in hands-in-view goes out once 5 s have passed since the last rewrite.
- Changes to the counters alone (SD free space, recording minutes, anchor age, a hands-in-view move under 10 points) wait until 30 s have passed since the last rewrite.

So the counters can be up to ~30 s old. The flags are never more than ~1 s old.

### Scan response: local name

The local name is `SAI4-` followed by the first 8 hex characters of the device id, in lowercase, for example `SAI4-12345678`. It is exactly the SSID the access point uses once it is on.

### Scanning tips

- Filter on manufacturer data with company ID `0xFFFF` and prefix `41 34` (`"A4"`). On Android this keeps a scan running with the screen off.
- On iOS, scan with `nil` services (foreground only) and match on the manufacturer data (company ID `0xFFFF`, prefix `41 34`) or the `SAI4-` local name. Filtering on the service UUID finds nothing, because the advert does not carry it.
- While a client is connected, the A4 does not advertise. A unit that drops off your list may simply be talking to another phone.

---

## GATT service

Primary service **`a4b1e000-0000-4000-8000-00000000a4a4`**

| Characteristic | UUID | Properties | Value |
|---|---|---|---|
| Info | `a4b1e010-0000-4000-8000-00000000a4a4` | read | UTF-8 JSON (see [Info](#info-characteristic)). Each read from offset 0 issues a new nonce. |
| Command | `a4b1e011-0000-4000-8000-00000000a4a4` | write (with response), read | Write: a signed command. Read: this client's latest result. |

There are no descriptors, no notify or indicate properties, and no write-without-response. Values can be longer than one ATT packet, so reads may need long reads (Read Blob). Most stacks, including CoreBluetooth and Android's, do this for you.

Per-client state (the nonce, the cached Info value, the latest result) is keyed by the client's Bluetooth address as the A4's Bluetooth stack sees it. Phones usually rotate that address ~every 15 minutes, so do the whole exchange on one connection.

---

## Info characteristic

A read at **offset 0** creates a fresh 16-byte random nonce for this client and returns the JSON below. Any nonce issued to this client earlier is replaced. Reads at a non-zero offset (the continuation of a long read) are served from the same cached bytes, so the nonce does not change partway through a value. An offset past the end returns ATT "Invalid Offset".

Info is not authenticated. Anyone in range can read it.

```json
{
  "v": 1,
  "device_id": "12345678-90ab-4cde-8f01-23456789abcd",
  "factory_uuid": "…",
  "firmware": "1.3.13",
  "firmware_number": 43,
  "nonce": "00112233445566778899aabbccddeeff",
  "ap": { "ssid": "SAI4-12345678", "bssid": "56:31:23:…", "channel": 6, "up": false },
  "recording": "idle",
  "camera": "ready",
  "sd_free_gb": 31,
  "time_synced": false
}
```

| Field | Type | Notes |
|---|---|---|
| `v` | int | Info format version, `1` |
| `device_id` | string | The canonical device UUID. **Check that it is the unit you meant to reach**, and use this exact string in signed messages. |
| `factory_uuid` | string, optional | Factory identity. Left out when unknown. |
| `firmware` | string | Firmware name, for example `1.3.7` |
| `firmware_number` | int, optional | Firmware build number (43 for 1.3.13). Updates are ordered by this number. Left out only by builds from before build numbers existed. |
| `nonce` | string | 32 lowercase hex characters, single use (see [Nonce lifecycle](#nonce-lifecycle)) |
| `ap.ssid` | string | Access point SSID, `SAI4-<id8>` |
| `ap.bssid` | string | Access point MAC. **Do not pin it** when joining: some handsets fail to join when the BSSID is pinned. |
| `ap.channel` | int | 2.4 GHz channel |
| `ap.up` | bool | Whether the access point is beaconing. Same as advert flag `0x04`. |
| `recording` | string | `idle`, `starting` or `recording`. Can be empty while the A4's main service (the daemon) is starting up. |
| `camera` | string | `absent`, `detected` or `ready` |
| `sd_free_gb` | int | Same as advert bytes 8 and 9 |
| `time_synced` | bool | Same as advert flag `0x08` |
| `recorder_halt` | string, optional | `sd_budget` or `unit_failed`. Present exactly when advert flag `0x20` is set. |
| `screener` | object, optional | Present only while recording with the screener live. See below. |
| `last_stop` | object, optional | Present exactly when advert flag `0x80` is set. See below. Firmware 1.3.5 and later. |

Info never contains `ap.psk_enc`. Only an `ap_ensure` result carries it.

### `screener`

This is the detail behind advert byte 16, covering the last 30 s:

```json
"screener": {
  "warning": "off_head",
  "issues": ["off_head", "static", "hands_out"],
  "hands_pct": 3,
  "picture": 0.14, "luma": 14.8, "lap": 10.6, "flat": 1.0, "a4_still": 1.0,
  "age_s": 2
}
```

| Field | Type | Meaning |
|---|---|---|
| `warning` | string, optional | Set after two flagged windows in a row (advert flag `0x40`): `off_head` or `static` |
| `issues` | string[] | Every rule firing on the last 30 s: `off_head`, `static`, `covered`, `dark`, `blur`, `hands_out` |
| `hands_pct` | int, optional | Hand model average, 0 to 100. Left out when the model isn't running. |
| `picture` | number, optional | Median change of the 8×16 grid, 0 to 255. Low means a still picture. |
| `luma` | number, optional | Brightness, 0 to 255 |
| `lap` | number, optional | Laplacian variance. Low means blurred. |
| `flat` | number, optional | Share of flat cells, 0 to 1 |
| `a4_still` | number, optional | Share of seconds the gyro was still, 0 to 1 |
| `age_s` | int | Seconds since the screener last updated. The A4 treats a state older than 20 s as not live and leaves this object out. |

### `last_stop`

```json
"last_stop": { "seq": 41, "session": "s000023_7tmc9q", "reason": "power",
               "started_at": "2026-10-22T12:22:10Z", "seconds": 975 }
```

| Field | Meaning |
|---|---|
| `seq` | Sequence number of the stop in the A4's stop ledger (its record of recording stops). Pass it to `stop_seen` to confirm the report. |
| `session` | The session id of the recording that stopped |
| `reason` | `power` (the A4 lost power; logged at the next boot), `interrupted` (the recorder died this boot), `camera_lost` (the camera module disappeared and the recorder gave up), `recorder_error`, or `storage` (card full or parked) |
| `started_at` | RFC 3339 UTC. Empty for a session with no UTC start. |
| `seconds` | Footage recorded, so the stop happened at ~`started_at + seconds` |

Starting a new recording clears the report without a confirmation.

---

## Command characteristic

### Writing a command

Send one write with response. The value is UTF-8 JSON:

```json
{"op":"<op>","nonce":"<from Info>","args":<op arguments, optional>,"mac":"<64 hex>"}
```

| Field | Required | Notes |
|---|---|---|
| `op` | yes | Operation name, see [Operations](#operations) |
| `nonce` | yes | The nonce from this client's latest Info read, exactly as given |
| `args` | no | A JSON value. **The MAC covers its exact bytes as they appear in the write**, so build the string once, sign it, and put the same string into the JSON. Do not let a serializer re-encode it, because key order or spacing can change. Leave the key out entirely when there are no arguments. If you do send `"args":null` or `"args":{}`, sign it too: the message then ends in `\|null` or `\|{}`. |
| `mac` | yes | Lowercase or uppercase hex of the HMAC-SHA256 (see [Signing commands](#signing-commands)) |

**The A4 does not reassemble long (prepared) writes.** The whole command must fit in one ATT Write Request, so its length must be at most ATT_MTU − 3 bytes:

- Ask for a large MTU after connecting. Android: `requestMtu(517)`. The A4 accepts large MTUs.
- **iOS / CoreBluetooth:** `maximumWriteValueLength(for: .withResponse)` returns 512 even when the MTU is smaller, because CoreBluetooth silently switches to a prepared write when needed. Use `maximumWriteValueLength(for: .withoutResponse)` (which equals ATT_MTU − 3) as the real limit, and refuse to send a longer command.
- Sizes for reference: `ap_ensure` is 134 bytes, a `time` command with `unix_ns` and `uncertainty_ns` is ~194 bytes with this page's example values, and `stop_seen` is ~152 bytes. All current commands fit in 244 bytes (MTU 247). The A4 sets no limit beyond ATT_MTU − 3, but the Swift SDK refuses any command over 244 bytes even on a larger MTU, so keep commands at or under 244.
- **Apple devices usually get less.** Macs and most iPhones negotiate ATT_MTU 185, so the limit is 182 bytes, and a `time` command that carries `uncertainty_ns` does not fit (measured on hardware 2026-11-16: 195 bytes against a 182-byte limit). `uncertainty_ns` is optional: send `{"unix_ns":…}` alone when the full form is too long, and the A4 records its default uncertainty of 1 s. The Swift SDK tries the full form first and falls back automatically. A later `POST /v1/time` over Wi-Fi tightens the anchor.

The write itself succeeds at the ATT level even when the command is rejected. The outcome is always in the result.

### Reading the result

Read the same characteristic to get this client's latest result:

```json
{"op":"ap_ensure","state":"pending"}
```

Keep reading, ~every 400 ms, until `state` is no longer `pending`. Polling also keeps the link counted as active (see [Link etiquette](#link-etiquette-and-radio-quirks)). The result fields are in [Results and errors](#results-and-errors).

A read before this client has sent any command returns `{"op":"","state":"none"}`.

### Nonce lifecycle

- **Issued on every Info read.** Each Info read at offset 0 issues a nonce. It is 16 random bytes, sent as 32 lowercase hex characters.
- **One per client.** A new Info read replaces the old nonce, which then fails as `auth_failed`.
- **Single use.** The first command that parses as JSON with a non-empty `op` uses up the nonce, **whether it succeeds or fails**. To send another command, read Info again. (A write that is not valid JSON, or has no `op`, is answered `bad_request` and does not use up the nonce.)
- **Expiry.** A nonce expires 2 minutes after the A4 issued it.
- **Bound to one client.** A nonce is tied to the client address that read it. A nonce read by one phone fails when another phone uses it.
- The device id is part of every signed message, so a MAC computed for one unit cannot be replayed on another unit even with the same nonce.

So each operation is: read Info, sign, write, then poll the result. Two operations on one connection need two Info reads.

---

## Signing commands

```
message = "a4ble-v1|" + device_id + "|" + nonce + "|" + op            (no args)
message = "a4ble-v1|" + device_id + "|" + nonce + "|" + op + "|" + args (with args)

mac = lowercase_hex( HMAC-SHA256( key = UTF-8(camera_secret), message = UTF-8(message) ) )
```

- `device_id`: the `device_id` from Info, as given (lowercase, with hyphens).
- `nonce`: the hex string from Info, as given.
- `args`: the exact bytes of the `args` value in the write. Whitespace around the value is not part of it; whitespace inside it is. When the write has no `args` key, leave out both the `|` and the args, so the MAC covers only `a4ble-v1|<device_id>|<nonce>|<op>`. When the key is present, sign its value as written: `"args":null` adds `|null` and `"args":{}` adds `|{}`.
- The A4 compares the MAC in constant time. Both lowercase and uppercase hex are accepted.

---

## Operations

| `op` | `args` | What it does | When the result is ready |
|---|---|---|---|
| `ap_ensure` | none | Turns the Wi-Fi access point on if it is off, and returns the AP details with `psk_enc` | Asynchronous: `pending` and then `ok` or `error`. Allow up to ~50 s. The A4 waits up to 15 s for the AP and gives the whole step 45 s. |
| `time` | the body of `POST /v1/time` | Records a phone time anchor | **Inside the write.** The result is final as soon as the write response arrives. |
| `record_start` | none (anything sent is signed but ignored) | Runs `POST /v1/recording/start` | Asynchronous. The A4 allows the handler 45 s. Past that the result is `error` with `local_api`, and no recording started. |
| `record_stop` | none (anything sent is signed but ignored) | Runs `POST /v1/recording/stop` | Asynchronous. The A4 allows the handler up to 3 min. |
| `stop_seen` | `{"seq":<last_stop.seq>}` | Confirms the stop report. The A4 stores the seq on its internal flash and clears advert flag `0x80` from the next advert. Idempotent. | Inside the write. Firmware 1.3.5 and later. |

Any other `op` that passes authentication returns `unknown_op`.

### `ap_ensure`

- If the access point is off, the A4 makes a new 20-character Wi-Fi password from `[A-Za-z0-9]` using a cryptographic random source and applies it. It then turns on beaconing on `SAI4-<id8>`. Normally it does this without restarting the access point service (hostapd). It restarts hostapd in three cases: hostapd is not running, hostapd is still starting, or the attempt without a restart fails (a hostapd_cli step errors, or the access point is not up within 15 s). Each try waits up to 15 s for the access point. The A4 caps the whole command at 45 s.
- If the access point is already up and the A4 knows its password, it returns the same password, so several phones can share one access point.
- If the access point is up but the A4 no longer knows the password (its daemon restarted), it switches the access point off and on again with a new password. Clients already connected are dropped.
- The password exists only in the daemon's memory. It is never written to disk or logged. A reboot turns the access point off again.
- Once on, the access point **stays on until the next reboot**. There is no idle timeout.
- Only one `ap_ensure` runs at a time. A second one that arrives meanwhile returns `"error":"ap_failed:busy"`. Wait ~2 s and retry with a fresh nonce.

Successful result:

```json
{"op":"ap_ensure","state":"ok",
 "ap":{"ssid":"SAI4-12345678","bssid":"56:31:23:…","channel":6,"up":true,
       "psk_enc":"<base64>"},
 "took_ms":2140}
```

Every successful `ap_ensure` includes `psk_enc`. If the A4 cannot produce a password it returns `ap_failed` rather than `ok`. See [Decrypting the Wi-Fi password](#decrypting-the-wi-fi-password-psk_enc).

### Bridged operations (`time`, `record_start`, `record_stop`)

The A4 runs these through its own HTTP handlers. It calls the handlers as a built-in paired client named `ble-bridge`, which has the `control` capability. The bridge pairs on its first bridged op and then counts as one of the A4's 8 paired clients. Preconditions, status codes and error bodies are therefore **identical to the HTTP API** (see [openapi.yaml](openapi.yaml)). For example, a start with no SD card is refused with 412 `sd_absent`, and a start with a FAT32 card is refused with 412 `sd_unsupported_filesystem`.

- `time`: `args` is the JSON body of `POST /v1/time`, for example `{"unix_ns":1790000000000000000,"uncertainty_ns":20000000}`. It may also include `previous_round_trip_ns`. The handler runs while the write is open, so the write's round trip brackets the moment the anchor is taken. Measure that round trip and report it as `previous_round_trip_ns` on the next sync.
- `record_start` / `record_stop`: the A4 always sends the handler the body `{}`. On success the result `body` is the handler's response, for example `{"changed":true,"state":"starting"}` (HTTP 202). A result is `ok` only when the handler answered 2xx before its deadline, so an `ok` for `record_start` always carries `body`. `record_stop` on a unit that is already idle answers `ok` with `{"changed":false,"state":"idle"}` (200), so a retry after a lost answer is safe.
- **Affects 1.3.9 (build 39) and earlier.** On those builds a `record_start` that ran past its 45 s deadline answered `ok` with `code` 200 and no `body`, though nothing started. Treat an `ok` without `body` as unknown and read the recording state before starting again. Fixed in 1.3.10 (build 40): such a start answers `error` `local_api`.

Example of a refusal:

```json
{"op":"record_start","state":"error","error":"refused","code":412,
 "body":{"error":{"code":"sd_absent","message":"…","retryable":false}},"took_ms":40}
```

`body` holds the HTTP error envelope unchanged, `{"error":{"code","message","details"?,"retryable"}}`, the same shape the HTTP API returns.

---

## Results and errors

```json
{"op":"…","state":"pending|ok|error|none","error":"…","ap":{…},"took_ms":…,"code":…,"body":{…}}
```

| Field | Notes |
|---|---|
| `op` | The op the result belongs to. May be empty for `bad_request`. |
| `state` | `pending`, `ok`, `error`, or `none` (no command yet) |
| `error` | Set when `state` is `error`, see below |
| `ap` | Only on a successful `ap_ensure` |
| `took_ms` | How long the op ran on the A4 (`ap_ensure` and bridged ops) |
| `code` | Bridged ops: the handler's HTTP status. Left out when 0. |
| `body` | Bridged ops: the handler's JSON response. Left out when it is longer than 600 bytes or is not valid JSON. It is never cut short. |

| `error` | Meaning | What a client should do |
|---|---|---|
| `bad_request` | The write was not valid JSON, `op` was missing, or `stop_seen` args were not `{"seq":N}` with N > 0. The first two keep the nonce; the `stop_seen` case uses it up. | Fix the client |
| `auth_failed` | The MAC is wrong. Or the nonce was never issued, was already used, was replaced, or is older than 2 min. Or the unit has no camera secret. | Read Info again and retry once. If it fails again, the secret is wrong for this unit. The Swift SDK does not retry this itself: it returns `authFailed` to the caller. |
| `unknown_op` | An op this firmware does not know, or one that is unavailable on this build | Check the firmware version |
| `ap_failed` | The access point could not be turned on, or no password could be produced | Retry with a fresh nonce after ~2 s |
| `ap_failed:busy` | Another `ap_ensure` is already running | Retry with a fresh nonce after ~2 s |
| `local_api` | A bridged op never reached its handler, or its handler gave up without answering (internal error or timeout), or `stop_seen` could not be stored | Retry. Before retrying `record_start`, send `time` again: a start must come within 30 s of an anchor, and a handler timeout takes 45 s. |
| `refused` | A bridged op's handler answered with a non-2xx status. See `code` and `body` for the HTTP error. | Handle it like the matching HTTP error |

The A4 never says *why* authentication failed: the MAC and nonce cases all look the same to the client. The A4 records the reason in its own log and in its internal BLE event ring: `no_nonce`, `nonce_mismatch`, `nonce_expired`, `no_secret`, `bad_mac`.

---

## Decrypting the Wi-Fi password (`psk_enc`)

```
key   = HMAC-SHA256( key = UTF-8(camera_secret),
                     message = UTF-8("a4ble-v1|psk-key|" + device_id + "|" + nonce) )   // 32 bytes → AES-256 key
aad   = UTF-8("a4ble-v1|" + device_id + "|" + nonce + "|ap_ensure")
raw   = base64_standard_decode(psk_enc)          // padded, RFC 4648 §4 alphabet
iv    = raw[0..12)                                // 12-byte GCM nonce
ct    = raw[12 .. len-16)                         // ciphertext, same length as the password
tag   = raw[len-16 .. len)                        // 16-byte GCM tag
password = UTF-8 decode( AES-256-GCM-Open(key, iv, ct || tag, aad) )
```

- `nonce` is the nonce of the `ap_ensure` command, as the hex string sent. This is the nonce from the Info read before that command, not from a later one.
- A 20-character password makes `raw` 48 bytes long, so `psk_enc` is 64 base64 characters. Do not assume the length: check `raw.count >= 28`.
- If the tag does not verify, the secret or nonce is wrong. Do not fall back to anything else: there is no other Wi-Fi password.
- With CryptoKit: `AES.GCM.SealedBox(combined: raw)` takes this exact `iv || ct || tag` layout. Open it with `authenticating: aad`.
- With JCA: `Cipher.getInstance("AES/GCM/NoPadding")`, `GCMParameterSpec(128, raw, 0, 12)`, `updateAAD(aad)`, then `doFinal(raw, 12, raw.size - 12)`.

Then join `SAI4-<id8>` (WPA2-PSK) with the password. The MAC for `ap_ensure` is computed the normal way; encryption does not change it.

---

## Test vectors

Every row below, and the `psk_enc` vector, is in [samples/ble.vectors.json](samples/ble.vectors.json) (`commands` and `psk`). That file is generated from the firmware and checked by its tests (`tests/ble` `TestCommandMACVectors` and `TestPSKEncCrossPlatformVector`) and by the Swift SDK's tests.

Inputs:

| Input | Value |
|---|---|
| camera secret | `Ab12Cd34Ef56Gh78` |
| device_id | `12345678-90ab-4cde-8f01-23456789abcd` |
| nonce | `00112233445566778899aabbccddeeff` |

Command MACs:

| op | args (exact bytes) | mac |
|---|---|---|
| `ap_ensure` | (none) | `c82e3d63174f6659b4aedc6aed705bac038ba445d305f44156a44d110969ccd5` |
| `record_start` | (none) | `fa00829325b473281932be7bdb94cd221d81ee57fe2ddcc1521e6e86fab353af` |
| `record_stop` | (none) | `133b28e37be16154d3c16c2e98d226293a64e4d5a06388b12cf4ef83f94df5b5` |
| `time` | `{"unix_ns":1790000000000000000,"uncertainty_ns":20000000}` | `94b1a21c099b93814d0c6445819645b5d2ef3561197092066eadd19d75eb7a37` |
| `stop_seen` | `{"seq":41}` | `025af862923455b0bf9d06fe72ebdf194a412694513209867ab9cd33c64894ba` |

Signed message for the `time` example:

```
a4ble-v1|12345678-90ab-4cde-8f01-23456789abcd|00112233445566778899aabbccddeeff|time|{"unix_ns":1790000000000000000,"uncertainty_ns":20000000}
```

`ap_ensure` command as written (134 bytes):

```json
{"op":"ap_ensure","nonce":"00112233445566778899aabbccddeeff","mac":"c82e3d63174f6659b4aedc6aed705bac038ba445d305f44156a44d110969ccd5"}
```

`psk_enc` (IV fixed to bytes `00 01 … 0b` for the vector; real IVs are random):

| Item | Value |
|---|---|
| AES key | `5b62aa1da209845d4ecb6a4ea43f5aba0dd07dc90baceaff7c2a0a4bb8aeb1bd` |
| AAD | `a4ble-v1\|12345678-90ab-4cde-8f01-23456789abcd\|00112233445566778899aabbccddeeff\|ap_ensure` |
| `psk_enc` | `AAECAwQFBgcICQoL3bYBKB2taN14bT8DwTY3egyPlyB8eC4bl0rMBJ6m+c1XqA0K` |
| IV | `000102030405060708090a0b` |
| ciphertext | `ddb601281dad68dd786d3f03c136377a0c8f9720` |
| tag | `7c782e1b974acc049ea6f9cd57a80d0a` |
| password | `q7Rk2Vx9Lm4Tb8Wc3Nz6` |

As a negative check, decrypting the same `psk_enc` with nonce `ffeeddccbbaa99887766554433221100` must fail tag verification.

Advert example (20 bytes, firmware 1.3.13): `41 34 01 12 34 56 78 0e bb 00 01 03 0d 00 00 01 00 ff ff ff`. It decodes to id8 `12345678`, 187 GB free and firmware `1.3.13`. The flags byte sets camera ready, access point up and time synced. The A4 is not recording, the time anchor is 1 min old, and the screener is not live, so bytes 16 to 19 carry nothing. The same advert is in [samples/ble.advert.idle-ap-up-synced.json](samples/ble.advert.idle-ap-up-synced.json).

---

## Link etiquette and radio quirks

The A4's Wi-Fi and Bluetooth share one radio chip (Realtek RTL8822CS) on a UART link that sometimes drops packets. The rules below come from field failures. Clients that ignore them will find the A4 hard to reach.

- **Connect, do the exchange, disconnect.** The A4 serves one link at a time and does not advertise while connected. A typical connection lasts ~3 s.
- **Do something on the link right away.** The A4 drops any client that makes no GATT read or write within ~8 s of connecting (the `never_active` rule). It also drops a client that has been connected for 20 s or more and has made no read or write for 20 s (the `idle` rule). Polling the result every ~400 ms during a long op keeps you connected. These checks run every 5 s, so actual cut-off times vary by up to 5 s.
- **Retry the BLE exchange.** The first command after the A4 boots sometimes fails with ATT error `0x0E`, and Android connects sometimes fail with status 133. Retry the whole exchange (connect, Info, command) with a fresh nonce. A schedule that works: 3 tries ~1 s apart, then every 4 s for up to 60 s (the Swift SDK's default). A Bluetooth chip crash on the A4 takes ~10 to 20 s to recover from.
- **Retry the Wi-Fi join.** Right after the BLE link closes, the first association attempts can be rejected (seen as `ASSOC-REJECT status_code=16`). Ask the OS for the network **at least 3 times, ~1.5 s apart**, and show the user that you are retrying.
- **Do not pin the BSSID** when joining.
- **Keep scans fresh (Android).** Android throttles long-running scans and limits how many scans an app can start in 30 s (at most 5). Restart a scan every few minutes rather than every few seconds.
- On iOS, join with `NEHotspotConfiguration(ssid:passphrase:isWEP:false)` and the Hotspot Configuration entitlement. The A4 network has no internet, so send device traffic to `http://192.168.42.1:8443` directly.

---

## Security notes

- **The camera secret never goes over the air.** The MAC proves the client knows it, and the Wi-Fi password travels only encrypted with a key derived from the secret and a single-use nonce. Someone who records the radio traffic cannot recover the Wi-Fi password without the secret.
- **The Wi-Fi password is per boot.** It changes whenever the access point is turned on from off, which happens at least once every boot. A client that has the Wi-Fi password can call `POST /v1/pair`, so anyone who knows the camera secret can take control of the unit.
- **Info is public.** It shows the SSID, BSSID, channel, firmware and status, which the advert and the Wi-Fi beacon already expose.
- **Anyone who knows the secret can use the BLE commands.** There is no per-phone identity on BLE. Bridged ops run as the built-in `ble-bridge` client.
- **Not yet in place:** a registered Bluetooth company ID, LE Secure Connections or bonding, rate limiting of authentication failures per client, and per-phone credentials. Treat the camera secret like a device password: store it in the platform keychain and never log it.
- The A4 never logs the camera secret, the Wi-Fi password, `psk_enc`, nonces or MACs.

---

## Internal and not part of the public API

These exist on the device but are not part of the supported contract:

- `GET /v1/debug/ble` (HTTP): an in-memory ring of recent BLE events used for field debugging. Its shape can change without notice. It is marked internal in [openapi.yaml](openapi.yaml).
- The meaning of the counters in the `ble` object of `GET /v1/status` (`connected_peers`, `ghost_reaps`, `advert_rearms`, …). The object itself is public and `state` and `registered` are stable, but the counters are diagnostic.
- `BLE_SECRET_FILE`, `BLE_ADVERT_MIN_INTERVAL_S`, `BLE_WATCHDOG_INTERVAL_S` and `BLE_ADVERT_HOLD_S`: device configuration for test benches. With `BLE_SECRET_FILE` set, a unit can use a different secret from the one it shipped with. `BLE_ADVERT_HOLD_S` (off by default) keeps the advert withdrawn for a while after a link closes, to work around a chip crash.
- The A4's recovery mechanisms: the controller watchdog (reported as advert flag `0x10`) and the cleanup of stale ("ghost") connections. Clients see their effects only as the rules in [Link etiquette](#link-etiquette-and-radio-quirks).

---

## Behaviour details

Points that follow from the firmware's code and are easy to miss:

- **Nonce use on failure.** Every command that parses uses up the nonce, even when it then fails. A write that is not valid JSON, or has an empty `op`, gets `bad_request` without using up the nonce. A `stop_seen` with bad args also gets `bad_request`, but only after authentication, so its nonce is used up.
- **Errors.** A second `ap_ensure` sent while one is running gets `ap_failed:busy`. The other error strings are `bad_request`, `auth_failed`, `unknown_op`, `ap_failed`, `local_api` and `refused`.
- **Result before any command.** A read returns `{"op":"","state":"none"}`. The result always has `op`. It is an empty string when there is no command yet, when the write was not valid JSON, or when the write had no `op`.
- **Info** carries `firmware_number` (int) next to `firmware`. `recorder_halt` is `sd_budget` or `unit_failed`.
- **Advert byte 15** is clamped to 254 for real values (255 means none). **Bytes 18 and 19:** a real start that would land on `0xFFFF` is sent as `0xFFFE`.
- **Command size.** The A4 sets no fixed limit, but it ignores write offsets, so a command must fit in one ATT write, which holds ATT_MTU − 3 bytes. The Swift SDK also caps commands at 244 bytes.
- **`record_start` / `record_stop` args** are ignored: the handler always gets `{}`. The MAC still covers any args sent.
- **Refusal `body`** is the handler's error envelope: `"body":{"error":{"code":"sd_absent","message":…,"retryable":…}}`.
- **Bridged `body`** is left out (not cut) when it is longer than 600 bytes or not valid JSON.
- **Nonce binding.** Nonces are keyed by the client's Bluetooth address as the A4's Bluetooth stack sees it: one outstanding nonce per address, and a new Info read replaces the old nonce.
- **Screener refresh.** The advert is rebuilt every second from the screener's state, which the screener rewrites ~every second. Expect changes within ~1 to 3 s.
- **Long result reads.** Continuation reads of a result are served from the current result, not a snapshot. If a result changes between packets of a long read (for example `pending` becoming `ok`), the joined bytes may not be valid JSON. If parsing fails, read again.
