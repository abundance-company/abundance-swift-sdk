![Thumbnail](./thumbnail.png)
# AbundanceDeviceKit

A Swift package for controlling the Abundance A4 stereo recorder from an
iPhone or Mac. It finds the unit over Bluetooth, turns on its Wi-Fi, pairs,
records, shows the live preview, reads status and settings, lists the
screener's flagged moments, and installs firmware updates.

The device API has a language-independent spec in
[`../api/`](../api/README.md): HTTP in `openapi.yaml`, the event stream in
`events.md`, Bluetooth in `ble.md`, and real wire captures in `samples/`.
This package implements that spec. When the two disagree, the spec (and the
firmware behind it) is right and the SDK has a bug.

## Requirements

- iOS 17 or macOS 14, Swift 6 tools (the package builds under strict
  concurrency).
- Device firmware 1.3.x. The spec and this SDK track 1.3.13, build 43.
  Firmware 1.0 to 1.2 is not supported. A unit's Bluetooth advert carries
  its firmware version (`A4Advert.firmware`), so you can check it before
  you connect.
- The camera secret of each unit you onboard. It signs the Bluetooth
  commands and seals the per-boot Wi-Fi password. The SDK ships no secrets.
  Ask your Abundance contact how secrets are delivered for your units, and
  store them like passwords (keychain, never logged).
- App setup:
  - `NSBluetoothAlwaysUsageDescription` in Info.plist.
  - `NSLocalNetworkUsageDescription`, and `NSAllowsLocalNetworking` under
    `NSAppTransportSecurity`, so the app can reach the A4 over its Wi-Fi.
  - iOS: the `com.apple.developer.networking.HotspotConfiguration`
    entitlement, also enabled on the App ID.
  - macOS: `NSLocationWhenInUseUsageDescription`, which CoreWLAN needs to
    join a network.
  - Bluetooth discovery works in the foreground only. The A4 advert carries
    no service UUID, so iOS cannot scan for it in the background.

## Install

Add the package with Swift Package Manager:

```swift
// Package.swift
.package(url: "https://github.com/abundance-company/abundance-swift-sdk", from: "2.0.0"),

// Target dependency
.product(name: "AbundanceDeviceKit", package: "abundance-swift-sdk"),
```

In Xcode, use File > Add Package Dependencies with the same URL. Each
release is a tag (`2.0.0`), and `CHANGELOG.md` lists what changed.

The package has two products:

- **AbundanceDeviceKit**: everything that talks to the A4 over Bluetooth
  and HTTP. This is the SDK.
- **AbundanceFleetKit**: optional clients for Abundance's own cloud
  services (fleet API, firmware release feed, last paired device record).
  AbundanceDeviceKit never depends on it, and you do not need it to use an
  A4.

## How a phone reaches the A4

Wi-Fi is off at boot. A phone:

1. scans for the A4's Bluetooth advert (manufacturer data starting with
   ASCII `"A4"`, local name `SAI4-<first 8 hex of the device id>`);
2. connects and reads the Info characteristic: device id and a single-use
   nonce;
3. writes a signed `ap_ensure` command (HMAC-SHA256 keyed by the camera
   secret). The A4 turns on its access point and returns the per-boot
   Wi-Fi password, sealed with AES-GCM;
4. joins `SAI4-<id8>` with that password;
5. checks that `GET /v1/health` answers with the same device id, so it never
   pairs with another unit's network;
6. talks to `http://192.168.42.1:8443`, which is plain HTTP despite the
   port number. It calls `POST /v1/pair` once and sends a bearer token on
   every request after that.

`AbundanceDevice.connectOverBluetooth` does all six steps. It tries the
join 3 times, 1.5 s apart (`A4Connector.Options`), and allows `ap_ensure`
up to 50 s. `A4Connector` does the same with more control (a specific
unit, scan and join options, a stream of progress events), and
`A4BleClient` gives direct access to the Bluetooth commands.

## Quick start

### 1. Provide camera secrets

```swift
import AbundanceDeviceKit

let secrets = CameraSecretLookup { deviceID in
    try await mySecretStore.cameraSecret(for: deviceID)  // your code
}
```

The closure gets the unit's full device id and returns its camera secret
as a `String`, exactly as delivered. The SDK asks while the Bluetooth link
is open, and the A4 drops an idle link after ~20 s, so answer from a
cache, not a slow network call. `CameraSecretLookup` wraps a closure;
conform your own type to `CameraSecretProvider` if you prefer.

### 2. Connect

```swift
// First run: onboard and pair. Keep clientID stable across launches;
// pairing again with the same id replaces this client's older token.
let connection = try await AbundanceDevice.connectOverBluetooth(
    .pair(clientID: "my-app-install-id", clientName: "My App"),
    secrets: secrets
) { step in print(step) }
let device = connection.device

// Persist connection.credentials. Later runs pass
// .reconnect(credentials) instead of .pair(...).
```

`AbundanceCredentials` is `Codable`. It grants control of the unit, so
keep it in the Keychain. Generate `clientID` once per install and store it
too. Each new id adds a client. The A4 keeps 8 clients and drops the oldest
when another is added. Its own Bluetooth bridge (`ble-bridge`) is one of the
8 once a Bluetooth `time`, `record_start` or `record_stop` has run.

The `wifi:` argument picks how the phone joins the A4's network:
`HotspotWiFiJoiner` (the iOS default; shows a system prompt and needs the
Hotspot entitlement), `CoreWLANWiFiJoiner` (the macOS default), or
`ManualWiFiJoiner { credentials in … }`, which hands your app the network
name and password to show the person. The password changes on every A4
boot, so don't store it.

If the phone is already on the unit's Wi-Fi, `AbundanceDevice.pair(host:
clientID:clientName:)` and `AbundanceDevice.connect(credentials:)` skip the
Bluetooth steps. Tokens last 30 days by default. Call
`refreshTokenIfNeeded()` on every launch and persist what it returns:

```swift
let credentials = try await device.refreshTokenIfNeeded()
// save credentials; `await device.credentials` reads the same value later
```

### 3. Time

The A4 has no battery-backed clock. It dates its footage in UTC from time
anchors: readings of the phone's clock that your app sends to it. The SDK
sends them for you:

- `recording.start()` sends a burst of anchors first (the A4 refuses to
  start without one from the last 30 s), then one every 15 s while the
  recording runs. Stay connected during a recording so the SDK can keep
  sending anchors.
- `recording.stop()` sends closing anchors before it stops.
- `maintenance.sendFirmwareBundle` sends one before the upload, so the
  update result records when the bundle arrived.

When you control the A4 over Bluetooth alone, send the anchor yourself:
`A4BleClient.setTime(_:)` sends a signed `time` command (example under
step 4).

### 4. Record

```swift
try await device.recording.start()
try await Task.sleep(for: .seconds(60))
try await device.recording.stop()
```

Both calls are idempotent: `RecordingChange.changed == false` means the
A4 was already in that state. `stop()` returns with state `.stopping`;
the recorder tears down in the background, and the session is complete on
the card once `recordingState` is back to `.idle`.

For Bluetooth-only control, `A4BleClient` works on a sighting
(`A4Sighting`), one unit seen in a scan. Get it from `find(_:)` or
`sightings()`. A start needs a recent time anchor, so call `setTime` right
before it:

```swift
let ble = A4BleClient(secrets: secrets)
let unit = try await ble.find(.deviceID(device.deviceID))
try await ble.setTime(unit)
do {
    try await ble.startRecording(unit)
} catch A4BleError.resultLost {
    // Not known whether it started: check readInfo(unit).recording first.
}
// later
let outcome = try await ble.stopRecording(unit)  // .stopped, .wasIdle or .unknown
```

The SDK does not retry `startRecording` after `A4BleError.resultLost`,
which it throws in two cases: the answer was lost, or the A4 answered ok
without a recording state. Firmware 1.3.9 (build 39) and earlier gives that second
answer when the start ran past its 45 s deadline and never began. Build
40 (1.3.10) and later answer `local_api` instead. The SDK retries that start
and sends `time` again before each retry, because the stall leaves the
earlier anchor past the A4's 30 s limit. After
`resultLost`, read `readInfo(unit).recording` before you start again.

### 5. Status and preview

```swift
let snapshot = try await device.status()
print(snapshot.recordingState, snapshot.cameraState)
print(snapshot.storage?.sdCard?.name ?? "no card", snapshot.cardFilesystemSupported)

for await event in device.events.subscribe() {
    switch event {
    case .snapshot(let snapshot), .stateChanged(let snapshot, _):
        print("now", snapshot.recordingState)
    default:
        break
    }
}
```

`device.events.subscribe()` opens the live event stream (`GET /v1/events`);
every subscriber shares one connection. On 401 or 403 the stream sends
`.ended(error)` and finishes. After a 401 or 403, pair again: a new
pairing grants every capability, `metrics` included, and replaces this
client's earlier tokens. Save the new credentials, then call `subscribe()`
on the device the pairing returns. The old device keeps the refused token,
so subscribing on it ends again at once. An expired token cannot be
refreshed, so refresh it before it expires. For the viewfinder, drop
`PreviewVideoView(preview: device.preview)` into a SwiftUI view on iOS, or
consume `device.preview.nalUnits()` and decode the raw H.265 yourself.
From firmware 1.3.11 (41) the stream marks itself full range (BT.601
matrix, BT.709 primaries and transfer). Earlier builds mark it limited
range although the pixels are full range, so their preview looks darker
unless your decoder treats it as full range.
Opening the preview while idle starts a preview-only pipeline that writes
nothing to the card.

Settings live on `device.settings` (`current()`, `update(_:)`,
`resetAutoExposure(_:)`).

## Offload model

Footage leaves the A4 by SD card. A unit writes sessions in one of two
layouts. Since firmware 1.3.0 the default is the *live* layout: a stopped
session is complete on the card, and the A4 does not send it over Wi-Fi. Take the card out, put it in any SD card reader that
reads exFAT, and copy `recordings/<session>/` (see
[the card layout](../api/README.md#card-layout-live-sessions)). A hub,
Abundance's station that reads and copies A4 cards, does the same.

- `recordings.list()` lists every session on the card. For each session
  that is ready or may still complete, it also sets `offloadPath`: `.card`
  (read the card) or `.phone` (the A4 serves it over Wi-Fi). The listing
  has no layout field, so the SDK probes each session's manifest. To skip
  the probes and make a single request, pass
  `resolvingOffloadPath: false`, then call
  `recordings.offloadPath(for: session.id)` when you need a session's path.
- Manifest, segment and artifact reads of a card-only session answer
  `409 card_only`. The SDK throws `AbundanceError.device` with code
  `.cardOnly`; test for it with `error.isCardOnly`.
- Firmware before build 37 (1.3.6 and earlier) has a known defect. Once a
  live session has a sealed segment (a segment the recorder has finished
  writing), its manifest answers `500 internal` (`.internalError`) instead
  of `409 card_only`. The listing shows that session as `.incomplete`,
  first with "recording in progress; 0 segments offerable", then
  permanently with "recording ended without a stop; recovery pending". On
  those builds the SDK probes such incomplete sessions too and reads the
  500 as `.card`, so their `offloadPath` is still `.card`. From build 37
  (1.3.7) the A4 answers `409 card_only` and lists an ended session as
  `.ready`. A 500 on those builds is a real error, and `offloadPath(for:)`
  throws it.
- `recordings.offload(_:to:)` downloads and verifies a session the A4
  still serves to phones, then acks it. An ack tells the A4 the phone holds
  a verified copy, and the A4 deletes its own. Only a unit in the *staged*
  layout serves sessions that way. Abundance sets the layout per unit, and
  apps can't change it. `offload(_:to:)` refuses a `.card` session before
  writing anything. It takes the session id and returns a stream of
  progress. The transfer runs while you consume the stream:

  ```swift
  for session in try await device.recordings.list() where session.offloadPath == .phone {
      for try await progress in device.recordings.offload(session.id, to: dir) {
          print(progress.phase, progress.bytesReceived, progress.totalBytes)
      }
  }
  ```
- `offload(_:to:)` handles a staged session after it stops. The SDK
  doesn't do the API's mid-session release (pulling and acking sealed
  video pairs while recording), and can't ack a segment whose video was
  already released that way. Use the HTTP routes for those.
- `recordings.logs(_:)` and `downloadLog(_:name:to:)` read a session's
  diagnostic logs for `.card` and `.phone` sessions alike.
  `ackLog(_:name:sha256:)` deletes a log on the A4, so never call it for a
  `.card` session. From build 39 the A4 refuses an ack for a log it may
  still be writing. It answers `.segmentActive` for a log written in the
  last 3 s, and `.recordingActive` while the log's session is being
  recorded or stopping. Both are retryable. `offload(_:to:)` retries them
  for ~10 s, then leaves the log on the A4 and reports it as `.log(name)`
  with `acked: false`.
- `sessionPublished` and `segmentReady` events fire only for staged
  sessions. To learn that a recording ended, watch both `stateChanged`
  and `snapshot` for the recorder returning to idle. You need both: a
  change made while you were disconnected arrives only in the first
  `snapshot`, and on firmware 1.3.9 (39) and earlier a change that lands on
  the 20 s heartbeat arrives only as a `snapshot`.
- `RecordingSession.utcFit` says whether a ready session's timestamps are
  UTC. It is nil on an incomplete session. When the timestamps are not UTC,
  `utcFit?.reasonCode` says why: `.noPhoneTimeAnchors` (no anchors at
  all), `.stalePhoneTimeAnchors` (only old ones), or `.other(text)` from
  older cards and staged sessions.

## Firmware updates

Compare builds by build number, not by version name. An update card
installs only if its build number is newer than the running one. Over the
API the A4 installs any validly signed bundle, older builds included, so
your app has to compare `FirmwareBuild` numbers before it sends one, to
avoid a downgrade.

```swift
// From wherever you get signed bundles:
let candidate = FirmwareBuild(version: "1.3.13", number: 43)  // the bundle's build
let data = try Data(contentsOf: bundleURL)                    // the bundle file
let sig = try String(contentsOf: sigURL, encoding: .utf8)     // its .sig file, as text
    .trimmingCharacters(in: .whitespacesAndNewlines)
let sha: String? = bundleSHA256Hex                            // hex SHA-256, or nil to skip the check

let running = device.firmwareBuild                            // version + build number
if candidate.isNewer(than: running) {
    let receipt: FirmwareBundleReceipt
    do {
        receipt = try await device.maintenance.sendFirmwareBundle(
            SignedFirmwareBundle(bundleData: data, signature: sig, expectedSHA256: sha)
        )
    } catch AbundanceError.hashMismatch {
        return  // the A4 received other bytes: don't reboot
    }
    try await device.maintenance.reboot()

    // Run this after the unit comes back and you reconnect. An older
    // result stays until the next attempt, so match the result to this
    // upload:
    let result = try await device.maintenance.lastUpdateResult()  // nil before any attempt
    guard let result, result.status == .success,
          result.bundleSHA256 == receipt.sha256 else {
        return  // not updated; result?.error says why
    }
}
```

- Stop recording first. The A4 refuses an upload during a recording with
  `.recordingActive`.
- `sendFirmwareBundle` posts the phone's time, uploads the signed bundle
  (`PUT /v1/update/bundle`), and checks the A4's receipt against
  `expectedSHA256`. Do not reboot after a `.hashMismatch`.
- `UpdateResult` carries the status, the bundle, previous and installed
  builds, `attempts`, and `bundleReceivedDate`. `.alreadyCurrent`,
  `.cardOlder` and `confirmed` appear only in the receipt on an update card
  (an SD card holding an update bundle), never in `lastUpdateResult()`.
- On the boot that applied an update, `recording.start()` answers
  `.rebootRequired` until `maintenance.reboot()` is called once more.
  `snapshot.rebootRequired` says when that applies.
- A card holding an update bundle blocks recording with
  `.updateCardInserted` until a recording card is inserted.

How you obtain signed bundles depends on your agreement with Abundance.

## Screener

The screener runs on the A4 and flags moments when the A4 is off the head,
the lens is covered, the picture is dark, blurred or frozen, or the hands
are out of view.

```swift
for moment in try await device.screener.moments() {
    print(moment.id, moment.problems, moment.takenAt ?? .distantPast)
    let jpeg = try await device.screener.picture(of: moment)
}
```

The Bluetooth advert carries a summary of the same issues
(`A4Advert.screener`), so a list of nearby units can show them without
connecting.

## Errors

Every HTTP call throws `AbundanceError`:

- `.device(DeviceError)`: the A4 answered with its error envelope.
  Switch on `error.code` (`ErrorCode`), and check `retryable`. Codes the
  SDK does not know decode as `.unknown(String)` rather than failing;
  `error.status` still holds the HTTP status.
- `.transport`, `.unexpectedStatus`, `.decoding`: the request did not get a
  usable answer.
- `.hashMismatch`: downloaded or uploaded bytes did not match their hash.
- `.clockSync`: the time exchange before a recording failed.
- `.previewProtocolViolation`: the preview stream broke its framing; do not
  retry.
- `.sessionStillRecording`: an offload was asked for a session that is
  still recording.

Codes worth handling explicitly: `.timeNotSynced`, `.cameraAbsent`,
`.sdAbsent`, `.sdUnsupportedFilesystem` (a FAT32 card; reformat as exFAT),
`.updateCardInserted`, `.rebootRequired`, `.recorderStopping`,
`.recordingActive`, `.cardOnly`, `.unauthorized` (pair again with the same
client id), and `.capabilityDenied`.

Onboarding throws `A4ConnectError` (`.bleUnavailable`, `.notFound`,
`.authFailed` for a wrong camera secret, `.apFailed`, `.joinFailed`,
`.pairFailed`). Direct Bluetooth calls throw `A4BleError`.

## Firmware compatibility

| SDK | Firmware |
|---|---|
| 2.0.x | 1.3.x (spec: 1.3.13, build 43) |
| 1.2 and earlier | 1.0 to 1.2, no longer supported |

New firmware fields are additive. The SDK ignores unknown JSON fields and
maps unknown enum values to `.unknown`, so the SDK keeps working with a
newer 1.3.x build.

## Tests

`swift test` runs the unit tests and `ContractSampleTests`, which decodes
every wire sample in `../api/samples/` into the type the SDK uses. It fails
on a missing required field, an unknown enum value, or a field the SDK
silently drops. If you copy the package elsewhere, keep `../api/samples/`
beside it.

## Sample app

`Examples/AbundanceSample` is an iPhone app for firmware 1.3.x built on
this package (AbundanceDeviceKit only): nearby A4s over Bluetooth,
onboarding with the camera secret, preview, recording, settings, the
screener, firmware updates, and the recordings list. It compiles against
the current SDK (`xcodebuild` for the iOS simulator); onboarding needs a
physical iPhone. See its [README](Examples/AbundanceSample/README.md).
