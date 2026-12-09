# A4 event stream (`GET /v1/events`)

Firmware 1.3.13 (build 43); the event stream is unchanged since 1.3.10 (build 40). Read it alongside `openapi.yaml`.

`GET /v1/events` is a [server-sent events](https://html.spec.whatwg.org/multipage/server-sent-events.html)
stream of device state. It is how a client follows the recorder without
polling `GET /v1/status`.

## Connecting

```http
GET /v1/events HTTP/1.1
Host: 192.168.42.1:8443
Authorization: Bearer <session_token>
Accept: text/event-stream
```

- The request needs the `metrics` capability and a valid token. Without the
  capability it gets `403 capability_denied`; without a valid token,
  `401 unauthorized`. Both come back as the usual JSON error envelope before
  the stream starts.
- Response headers: `Content-Type: text/event-stream`, `Cache-Control: no-cache`,
  `Connection: keep-alive`.
- The stream is plain HTTP over the A4's Wi-Fi access point (SoftAP), like
  the rest of the API.

## Wire format

Every frame is one `data:` line holding a JSON envelope, then a blank line.
The device sends no `event:`, `id:` or `retry:` fields.

```text
data: {"v":1,"seq":1,"ts":1763200000.512,"data":{"type":"snapshot","snapshot":{...}}}

: ping

data: {"v":1,"seq":2,"ts":1763200003.004,"data":{"type":"state","source":"app","snapshot":{...}}}

```

A line starting with `:` is an SSE comment. The device sends `: ping` every
**15 s** as a keep-alive. It carries no seq. Ignore it, but treat a long
silence (no ping and no frame for more than ~30 s) as a dead connection.

### Envelope

| Field | Type | Meaning |
|---|---|---|
| `v` | integer | Envelope version, always `1`. |
| `seq` | integer | Frame counter for **this connection**, starting at 1. Increases by 1 per frame. Pings are not counted. |
| `ts` | number | The device's wall clock when the frame was written, Unix seconds with millisecond precision. The A4's wall clock is not trusted, so use this for ordering only, never as a real time. |
| `data` | object | The frame. `data.type` says which kind. |

### Frame fields

Every frame has `type`. The other fields appear only on the types listed
below, and are left out otherwise.

| Field | On | Meaning |
|---|---|---|
| `type` | all | `snapshot`, `state`, `telemetry`, `segment_ready`, `session_published` or `error`. |
| `snapshot` | `snapshot`, `state`, `telemetry`; on `error` only with `recording_interrupted` | A **full** `DeviceSnapshot`, the same object `GET /v1/status` returns (schema in `openapi.yaml`). |
| `source` | `state` | `app` (a client's start or stop request caused it) or `reconciled` (the device noticed the change itself). |
| `code` | `error` | `recording_interrupted`, `buffer_warn` or `buffer_full`. |
| `message` | `error` | Text for people. It can change between builds. |
| `segment` | `segment_ready` | See below. |
| `session` | `session_published` | Session id. |
| `segment_count` | `session_published` | Segments still on the card for that session. |
| `reason` | none | Defined in the frame struct but never set by 1.3.x. Ignore it. |

A client must ignore unknown `type` values and unknown fields.

## Event types

### `snapshot`

A full device snapshot. Sent:

- as the **first frame of every connection** (seq 1), so a client is in sync
  as soon as it connects;
- every **20 s** after that, as a heartbeat. The whole device shares one
  heartbeat clock; a connection does not start its own. So the first
  heartbeat can come anywhere from 0 to 20 s after seq 1.

Apply it by replacing your state wholesale. Treat every snapshot as the
current state, including the fields that trigger a `state` frame (the state
key, defined below). On 1.3.9 (39) and earlier a transition could reach you in
a heartbeat snapshot with no `state` frame before it. From build 40 every
state-key change the A4 sees also sends a `state` frame. The first `snapshot`
after a reconnect can still be the only frame that shows a change made while
you were disconnected.

### `state`

A full snapshot sent when the device's *state key* changes. The state key is:

- `camera.state`;
- `recording.state`, `recording.session_id` and `recording.gst_restarts`;
- `stream.state` and `stream.available`;
- `mounted` for each storage volume (a card inserted, removed or ejected).

Storage byte counts, thermal and power readings do **not** trigger `state`.
They change every poll, so you see them at the next `snapshot` heartbeat (or
by polling `GET /v1/status`).

From build 40, a change first seen on the 20 s heartbeat sends a `state` frame
(`source: "reconciled"`) just before that `snapshot`. On 1.3.9 (39) and earlier
it went out in the `snapshot` only (see [`snapshot`](#snapshot)).

Two sources:

- `source: "app"`: the A4 sends this frame right away when it accepts
  `POST /v1/recording/start` or `POST /v1/recording/stop`, even when the
  request changed nothing. The frame carries a fresh read of the device, so
  its `recording.state` is whatever the recorder reports at that moment, and
  that can still be the old state. The HTTP response can differ from the
  frame. When `changed` is true, the response's `state` is the transitional
  value (`starting` or `stopping`). When `changed` is false, it is the
  recorder's current state.
- `source: "reconciled"`: the device polls itself every **2 s** (and, from
  build 40, on each 20 s heartbeat) and sends a `state` frame when the key
  differs from the last one it sent. This catches
  everything that was not a client request: the recorder reaching
  `recording`, finishing `stopping`, a camera module unplug, a card pull, a session
  split, and the duration cap (`recording.stop_reason: "max_duration"`).

### `telemetry`

A full snapshot sent when the stop-time publish progress
(`snapshot.publishing`: `session_id`, `phase`, `percent`) changes. The A4 sends
at most one per 2 s poll. Publish completion is signalled by `session_published`,
never by a 100 % telemetry frame.

It fires only in the staged layout (the rollback layout, where a stop-time
publish step makes a session downloadable over the API; see "Session
layouts" below). Live-layout sessions have no publish step, so
`publishing` is never present and **`telemetry` never fires** on default
1.3.x firmware.

### `segment_ready`

A hint that one segment of a published (staged-layout) session can be
downloaded. It exists so a client pulls new segments within ~2 s
instead of waiting for its next listing. It is only a hint: the authoritative
source is `GET /v1/recordings` plus each manifest, so a missed
`segment_ready` loses nothing.

```json
{"type":"segment_ready","segment":{
  "session":"s000097_q8w2er","index":3,
  "video":{"name":"","size_bytes":0,"sha256":""},
  "imu":{"name":"s000097_q8w2er_00003.csv","size_bytes":3120044,"sha256":"…"},
  "frames":{"name":"s000097_q8w2er_00003_frames.csv","size_bytes":210331,"sha256":"…"}}}
```

`segment.video` describes the legacy single-panorama file. Every session
1.3.x records has two eyes, so on those segments `video` comes back as
`{"name":"","size_bytes":0,"sha256":""}`, and the frame does not carry the
left and right videos. Get their names and hashes from
`GET /v1/recordings/{id}/manifest`. `imu` and `frames` are filled in.

The A4 sends it once per segment per run of its main service (the daemon),
oldest session first and in index order within a session. Segments still
being recorded in the staged layout (per-segment release, where sealed
segments can be pulled before the stop) do not produce `segment_ready`. Read the partial
manifest for those.

### `session_published`

Sent when a staged-layout session passes the publish gate: its UTC
conversion is done and every segment can be offloaded. It always comes
**before** that session's `segment_ready` frames, so a client can set up the
session first.

```json
{"type":"session_published","session":"s000097_q8w2er","segment_count":30}
```

The A4 delivers it at least once. After a daemon restart, sessions still on the card
are announced again, with `segment_count` counting only the segments not yet
acked.

### `error`

An alert. It does not mean the stream has failed.

| `code` | Carries `snapshot` | When |
|---|---|---|
| `recording_interrupted` | yes | `recording.gst_restarts` went up: the camera module's pipeline restarted mid-recording and the capture split into a new session. The snapshot carries the new `recording.session_id`. `message` is the pipeline's last error, or a generic sentence. From build 40 it fires only for a rise the A4's daemon sees while it runs: when the daemon restarts mid-recording it does not alert for restarts already counted (read `recording.gst_restarts` in the first snapshot). 1.3.9 (39) and earlier alerted on the daemon's first poll whenever `gst_restarts` was above 0. |
| `buffer_warn` | no | Card usage (`storage.volumes[0].used_pct`) reached 90 %. |
| `buffer_full` | no | Card usage reached 97 %. |

Each buffer alert fires once per fill: `buffer_warn` when usage first reaches
90 %, `buffer_full` when it reaches 97 %. Usage dropping back below 90 % resets
both, so a later fill alerts again. On 1.3.9 (39) and earlier, usage falling
from 97 % or more back to between 90 % and 97 % sent `buffer_warn` a second
time; from build 40 it sends nothing. Neither alert stops the
recording: the recorder parks itself when the card runs out of room
(`recording.error_code: "storage_parked"`, `halt_reason: "sd_budget"`), and
that change arrives as a `state` frame.

## Session layouts: what does not fire

Firmware 1.3.x records in the **live** layout by default (see "Session
layouts and card_only" in `openapi.yaml`). You offload live-layout sessions from
the SD card, with any exFAT card reader or at a hub (a field base where A4s
charge and cards are collected), never over the API. For them:

| Event | Live layout (default) | Staged layout |
|---|---|---|
| `snapshot`, `state`, `error` | fires | fires |
| `telemetry` | **never**: there is no publish step | during the stop-time publish |
| `session_published` | **never** | once per published session |
| `segment_ready` | **never** | once per published segment |

To follow a live-layout session, watch `recording.state` and
`recording.session_id` in both `state` and `snapshot` frames. Use
`GET /v1/recordings` to see the session on the card: it shows `incomplete` with reason
`recording in progress; N segments on the card` while recording, then
`ready` once it has ended.

**Before 1.3.7 (build 37): live sessions list wrongly.** Firmware before
build 37 cannot read the integer `frames` the recorder writes for each live
segment (see "Fixed in 1.3.7" in `openapi.yaml`). While recording, a live
session with at least one sealed segment lists as `incomplete` with reason
`recording in progress; 0 segments offerable`. Once it has ended, it lists
as `recording ended without a stop; recovery pending` (`retryable: true`)
and stays that way. Its manifest answers `500 internal` instead of
`409 card_only`. Check `firmware_number`: below 37 means this behaviour. The events above are the same on every build: live sessions
never produce `telemetry`, `session_published` or `segment_ready`.

## Ordering, delivery and reconnecting

- **One connection, one order.** Frames on a connection arrive in the order
  the device produced them, and `seq` goes up by exactly 1 each time. A gap
  can only mean a client-side bug, because the device never skips frames on a
  connection it keeps open (see "slow subscribers" below).
- **`app` frame first, `reconciled` frame after.** A client's start or stop
  request produces a `state` frame with `source: "app"` at once. The
  `reconciled` frame with the settled state follows within ~2 s.
- **Idempotent.** `snapshot`, `state` and `telemetry` each carry a full
  snapshot, so applying any one of them is a full replace. Applying the same
  frame twice, or an older one after a newer one, does no lasting harm: the
  next frame corrects it.
- **No resume.** There is no `Last-Event-ID` support and no replay. `seq`
  restarts at 1 on every connection. Each new connection begins with a full
  `snapshot`, so to recover after a reconnect, apply that snapshot and list
  `GET /v1/recordings` again if you offload (copy sessions off the A4).
- **Slow subscribers are dropped.** Each connection has a 16-frame buffer.
  If a client reads too slowly and the buffer fills, the device closes that
  connection instead of blocking or skipping frames. The stream ends with no
  error frame.
  Reconnect (with backoff); the new connection starts with a fresh snapshot.
- **The stream also ends** when the client disconnects, when the daemon
  restarts, and when the device reboots or shuts down. On reboot the SoftAP
  comes back **off** (Wi-Fi is off at boot), so a client has to turn it on
  again over BLE with `ap_ensure` before reconnecting.
- **Multiple clients** each get their own stream with their own `seq`. A
  `state` frame with `source: "app"` goes to every subscriber, whichever
  client sent the request.

## Timing summary

| What | Interval |
|---|---|
| Device self-poll (`state`, `segment_ready`, `session_published`, `telemetry`, `error`) | 2 s |
| `snapshot` heartbeat | 20 s |
| `: ping` comment | 15 s |
| Per-connection buffer before a drop | 16 frames |

## Minimal client loop

```text
connect GET /v1/events with the bearer token
for each line:
  ": ..."  -> keep-alive; reset the idle timer
  "data: " -> parse the envelope
              snapshot | state | telemetry -> replace device state with data.snapshot
              segment_ready | session_published -> (staged only) schedule a manifest read
              error -> show data.code / data.message; if data.snapshot is present, apply it
              anything else -> ignore
  ""       -> end of frame
on end of stream or idle timeout: back off, reconnect
on 401: stop; pair again and subscribe with the new token (an expired token cannot be refreshed)
on 403: stop; the token lacks the metrics capability, and a new pairing grants it
```
