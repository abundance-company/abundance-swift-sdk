![Thumbnail](./thumbnail.png)
# Abundance Swift SDK

A Swift package for talking to the Abundance A4 stereo recorder over its
SoftAP HTTP API: pair, record, preview, offload sessions, update firmware.

## Requirements

- iOS 17 / macOS 14, Swift 6 tools (Xcode 16 or later).
- Device firmware 1.2.x. Cards recorded by 1.0.x and 1.1.x firmware still
  offload; see `CHANGELOG.md` for what changed.
- The phone joins the camera's Wi-Fi (`A4-Abundance-…`). The camera is
  always `192.168.42.1`, port 8443.

## Install

```swift
// Package.swift
.package(url: "https://github.com/abundance-company/abundance-swift-sdk.git", from: "1.2.0"),

// target dependencies
.product(name: "AbundanceDeviceKit", package: "abundance-swift-sdk"),
```

## Quick start

```swift
import AbundanceDeviceKit

// 1. Pair. Being on the camera's Wi-Fi is the credential; keep clientID stable.
guard let found = await AbundanceDeviceFinder.probe() else { return }
let device = try await AbundanceDevice.pair(
    host: found.host, clientID: "my-app-install-id", clientName: "My App")
let credentials = await device.credentials  // persist; later runs use AbundanceDevice.connect(credentials:)

// 2. Record. start() syncs the clock first (three UTC anchors) and keeps
//    anchoring every 15 s while recording; stop() sends the closing anchors.
try await device.recording.start()
try await Task.sleep(for: .seconds(60))

// 3. Stop, then offload once the camera has published the session
//    (it finishes writing in the background after stop).
let events = device.events.subscribe()
try await device.recording.stop()
for await event in events {
    guard case .sessionPublished(let sessionID, _) = event else { continue }
    let folder = URL.documentsDirectory.appending(path: sessionID)
    for try await progress in device.recordings.offload(sessionID, to: folder) {
        print(progress.phase, progress.bytesReceived, "/", progress.totalBytes)
    }
    break
}
```

`offload` downloads every file, verifies its hash, and acks it so the camera
frees the space. It is resumable: run it again after an interruption.

## Concepts

- **Sessions and segments.** One recording is a session. The camera writes it
  as ~120 s segments, each with per-eye H.265 video plus IMU and frame-timing
  CSVs, and one PCM audio file for the whole session.
- **Time anchors and `utcFit`.** The camera has no clock of its own. The SDK
  posts UTC anchors before start, every 15 s while recording, and at stop; the
  camera fits UTC from them when the session ends. `RecordingSession.utcFit`
  says whether the timestamps are UTC or device-clock. Either way the session
  offloads.
- **Offload is fetch, then ack-then-delete.** Nothing is deleted until you ack
  a segment with the hashes of what you downloaded; after stop, acks go in
  segment order. `recordings.offload(_:to:)` does all of this.
- **Live drain.** While a session is still recording, the camera offers its
  sealed video pairs. `recordings.liveOffload(_:to:)` pulls and acks them
  early; `offload` fetches the rest after stop.
- **Reboot after a firmware update.** On the boot that applied an update, the
  camera refuses `recording.start()` with `.device(.rebootRequired)` until
  `maintenance.reboot()`. Watch `snapshot.rebootRequired` on the event stream.

## Sample app

`Examples/AbundanceSample` is a complete iPhone app built on the SDK: pairing
radar, live viewfinder, one-button recording, automatic offload. Build it with
`xcodegen`; the simulator can browse the UI with launch flags. See its
`README.md`.

## Where to look next

- `CHANGELOG.md` — what changed for firmware 1.2 (API deltas, legacy card
  shapes, preview codecs, settings ranges).
- SDK reference: https://abundance.company/swift-sdk
- Device HTTP API: https://abundance.company/api
- Firmware changelog: https://abundance.company/firmware
- Firmware repo: https://github.com/abundance-company/a4-firmware (see its
  `README.md`).
