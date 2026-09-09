# Abundance Sample

A complete iPhone app built on the public `AbundanceDeviceKit` SDK: radar
pairing, live viewfinder, one-button recording, automatic offload into an
on-phone library, and device diagnostics. Every screen is a worked example
of the SDK call behind it.

## Build and run

```
brew install xcodegen
cd Examples/AbundanceSample
xcodegen
open AbundanceSample.xcodeproj
```

- iOS 17+. A physical iPhone must be joined to the camera's `A4-Abundance-…`
  Wi-Fi.
- The simulator can browse the UI without a camera. Debug launch flags:
  `-uiPairFound` renders the radar's found state, `-uiTab recordings|settings`
  opens on a tab, `-uiOpenUplink` / `-uiOpenUpdates` push those detail screens
  once paired, and `-uiPairHost <ip>` pairs with a real camera over the LAN.

## Where each SDK call is used

| SDK | In this app |
|---|---|
| `AbundanceDeviceFinder.probe()` | `PairDeviceView` polls it every 2 s while the radar spins. |
| `AbundanceDevice.pair` / `.connect` / `refreshTokenIfNeeded` | `DeviceStore.pair` on first tap; `DeviceStore.reconnect` re-attaches silently with stored `AbundanceCredentials`. |
| `device.events.subscribe()` | `DeviceStore.handle(_:)` — one `for await` loop drives connection state, snapshots, the interruption banner, storage warnings, and offload nudges. |
| `device.recording.start()` / `stop()` | The record button. All UTC anchoring happens inside the SDK calls. |
| `device.preview.nalUnits()` + `PreviewSampleBufferAssembler` + `SampleBufferVideoView` | `PreviewModel` — the raw path, so the viewfinder can show connecting / stalled / error states. `PreviewVideoView(preview:)` is the one-line alternative. |
| `snapshot.rebootRequired` + `device.maintenance.reboot()` | `CameraTabView` shows a Reboot banner after a firmware update; the camera refuses `recording.start()` until then. |
| `device.recordings.offload(_:to:)` | `OffloadStore` — the whole-session courier (manifest, verified downloads, ordered acks, logs) shown as per-session progress. |
| `device.recordings.list()` / `discard` | The "On the camera" list. A session still recording or recovering shows a spinner (`isRecording`, `retryable`); a ready one shows its `utcFit`; one the camera gave up on offers Discard. |
| `device.deviceLog(lines:)` | Settings > Device details — the camera's event log. |
| `AbundanceError` | `DeviceStore.describe(_:)` — the one place wire errors become user-facing text. |

Not exercised: `device.recordings.liveOffload(_:to:)`, the mid-recording
drain. The sample waits for a session to publish and offloads it whole;
`DeviceStore.supportsLiveOffload` (firmware 1.2.0+) is the gate an app would
put in front of it. `device.station` is used only to scan, list, and forget
Wi-Fi networks; the phone is the only offload path.

## Notes for production apps

- Credentials live in `UserDefaults` here for brevity. They grant control of
  the camera: store them in the Keychain (`AbundanceCredentials` is `Codable`).
- The pairing screen sends the user to iOS Settings to join the camera's
  Wi-Fi. With the Hotspot Configuration entitlement,
  `AbundanceDeviceFinder.joinDeviceNetwork(passphrase:)` does it in-app.
- Playback is app-side; the SDK stops at verified files. Downloaded `.ts`
  segments play through a local HLS playlist served from a loopback HTTP
  server (`LocalMediaServer`), because AVPlayer accepts neither bare `.ts`
  files nor `file://` playlists.
- A card recorded by 1.1.x firmware may hold a session as one MCAP dataset
  per segment. The sample saves and lists those but has no MCAP reader, so
  they show as datasets and do not play; the files are in
  Files > Abundance Sample for any MCAP tool.
