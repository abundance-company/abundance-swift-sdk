# Abundance Sample

An iPhone app built on the public `AbundanceDeviceKit` SDK for A4 firmware
1.3.x: a Bluetooth list of nearby A4s, onboarding with the camera
secret, a live viewfinder, one-button recording, capture settings, the
footage screener, firmware updates from a bundle file, and the A4's
recordings. Every screen is a worked example of the SDK call behind it. It
uses `AbundanceDeviceKit` only, not `AbundanceFleetKit`.

## Build and run

From the Swift package folder (`swift/`):

```
cd Examples/AbundanceSample
open AbundanceSample.xcodeproj
```

The checked-in project builds as is. After you edit `project.yml`,
regenerate the project: install XcodeGen once with `brew install xcodegen`,
then run `xcodegen` in this folder. XcodeGen rewrites the project file with
new object ids, so expect a diff in `AbundanceSample.xcodeproj`.

- iOS 17+, Swift 6. Onboarding needs a physical iPhone, because the
  simulator has no Bluetooth.
- To run on an iPhone, set your team and your own bundle id in
  `project.yml`. Don't set them in Xcode's Signing tab, because the next
  `xcodegen` overwrites it. Under `targets.AbundanceSample.settings.base`,
  add `DEVELOPMENT_TEAM: <your team id>` and change
  `PRODUCT_BUNDLE_IDENTIFIER` from `com.abundance.sample`, which is
  Abundance's. Then run `xcodegen`. Enable **Hotspot Configuration** on the
  App ID for your bundle id. The app's
  `App/AbundanceSample.entitlements` already sets
  `com.apple.developer.networking.HotspotConfiguration`, which lets
  `HotspotWiFiJoiner` join the A4's `SAI4-<id8>` network in-app.
- `Info.plist` declares `NSBluetoothAlwaysUsageDescription` (scanning and
  the signed `ap_ensure`), `NSLocalNetworkUsageDescription` (the device API
  on the A4's Wi-Fi), `NSAllowsLocalNetworking` under
  `NSAppTransportSecurity` (plain HTTP to the A4), and
  `NSCameraUsageDescription` (scanning a camera secret from a QR code).
- You need each unit's **camera secret**. The app asks for it once per unit,
  typed or scanned from a QR code whose text is the secret, and keeps it in
  the Keychain. A production app would usually fetch secrets from its own
  backend instead.
- Debug launch flags: `-uiTab recordings|settings` opens on a tab,
  `-uiOpenUpdates` pushes the update screen once paired, and
  `-uiPairHost <ip>` pairs over HTTP with a unit already reachable at that
  address, skipping Bluetooth. The address has to be on the local network,
  such as the A4's own 192.168.42.1, because `NSAllowsLocalNetworking`
  allows plain HTTP only there. A failed pair shows its error under the
  list of nearby A4s.

## The flow

1. **Nearby A4s.** `A4BleClient.sightings()` lists every A4 in range
   from its advert alone, without connecting. Each row shows whether the
   unit is recording and for how long, its free SD space, its firmware,
   and whether its Wi-Fi is up. It also shows a recorder halt (the
   recorder refuses to record) and a stop without a phone (the last
   recording ended without a stop from a phone). While the unit records,
   the row adds the screener's flags (set down, lens covered, dark,
   blurred, no hands, picture still) and the share of time hands were in
   view.
2. **Camera secret.** The first tap on a unit asks for its secret.
3. **Connect.** `A4Connector.connectionEvents` runs the onboarding. It
   reads Info, sends a signed `ap_ensure` (the unit turns its Wi-Fi on and
   returns this boot's password, sealed with the secret), joins
   `SAI4-<id8>`, probes `GET /v1/health`, then pairs or reconnects with
   stored credentials. The connect sheet shows each `A4ConnectStep`. The
   app reconnects to a unit it has paired before as soon as that unit
   appears in the scan.
4. **A4 tab.** Live preview, record start/stop, and banners for anything
   that blocks recording. When the unit drops off Wi-Fi after a reboot
   (its Wi-Fi is off again and the password changed), the banner offers
   **Reconnect over Bluetooth**.
5. **Recordings.** Each session on the card shows its `offloadPath`. Under
   the 1.3 default, the live layout, sessions are labelled **SD card**.
   They leave the unit on its card, and the app only lists them or
   discards a broken one. A **Wi-Fi** session comes from a unit that
   Abundance set to the staged layout, where the A4 serves sessions to the
   phone. It gets a Save button, which calls `offload(_:to:)` to download,
   verify and ack the session into the on-phone library. On firmware
   before build 37 (1.3.6 and earlier), a live session with a sealed
   segment stays `.incomplete` and retryable permanently, so its row keeps
   a spinner. Read that session from the card in a card reader as usual.

## Where each SDK call is used

| SDK | In this app |
|---|---|
| `A4BleClient.sightings()`, `A4Advert`, `A4ScreenerIssues` | `NearbyCamerasView`: the scan list and its rows. |
| `CameraSecretProvider` / `CameraSecretLookup` | `CameraSecretStore.provider`: a Keychain lookup by `id8`, the first 8 hex digits of the device id. The app asks for a secret on the first tap on a scan row. It has not connected yet, so the advert's `id8` is all it knows. The SDK passes the provider the full device id, so key your store by the full id if your secrets are delivered with one. |
| `A4Connector.connectionEvents(_:target:)`, `A4Pairing`, `A4ConnectStep`, `A4ConnectError` | `DeviceStore.connect(to:)` and `reconnectOverBluetooth()`; `ConnectProgressSheet` shows the steps. |
| `AbundanceDeviceFinder.probe()` + `AbundanceDevice.connect` | `DeviceStore.reconnectIfOnDeviceWiFi()`: when the phone is still on the unit's Wi-Fi, no Bluetooth is needed. |
| `device.events.subscribe()` | `DeviceStore.handle(_:)`: one `for await` loop drives connection state, snapshots, the interruption banner, storage warnings, and list refreshes when the recorder returns to idle. On `.ended` (401 or 403) the store stops listening. The Camera tab then shows "The A4 refused this app's token" with a "Pair again over Bluetooth" button. |
| `device.recording.start()` / `stop()` | The record button. The SDK calls send every time anchor. |
| `device.preview.nalUnits()` + `PreviewSampleBufferAssembler` + `SampleBufferVideoView` | `PreviewModel`. `PreviewVideoView(preview:)` is the one-line alternative. |
| `snapshot.rebootRequired`, `cardFilesystemSupported`, `stopReason`, `haltReason` | `CameraTabView` banners; `DeviceDetailsView`. |
| `device.settings.current()` / `update(_:)` / `resetAutoExposure(_:)` | `CaptureSettingsView`: anti-flicker, bitrate, PWM mitigation (against flicker from PWM-dimmed LED lights), auto-exposure pins. |
| `device.screener.moments()` / `image(of:)` | `ScreenerMomentsView`: flagged moments with their pictures, polled every 30 s. |
| `device.maintenance.sendFirmwareBundle(_:)`, `reboot()`, `lastUpdateResult()` | `FirmwareUpdateView`: a signed bundle and `.sig` picked in Files, sent with its SHA-256 as the expected hash, then the update result after the Bluetooth reconnect. |
| `device.recordings.list()` / `offloadPath` / `discard` | `RecordingsView`: SD card vs Wi-Fi per session. |
| `device.recordings.offload(_:to:)` | `OffloadStore`: Wi-Fi (`.phone`) sessions only. |
| `device.deviceLog(lines:)` | Settings > Device details: the A4's event log. |
| `AbundanceError`, `A4ConnectError` | `DeviceStore.describe(_:)`: the one place errors become user-facing text. |

## Notes for production apps

- Credentials live in `UserDefaults` here for brevity. They grant control of
  the A4, so store them in the Keychain (`AbundanceCredentials` is
  `Codable`).
- The SDK asks for the camera secret while the Bluetooth link is open, and
  the unit drops an idle link after ~20 s. Fetch secrets ahead of time
  and answer from a cache.
- The Wi-Fi password changes on every boot. Don't store it; reconnect over
  Bluetooth instead.
- The SDK does not play footage. It hands the app verified files, and the
  app plays them. Downloaded `.ts` segments play through a local HLS playlist served from a loopback HTTP
  server (`LocalMediaServer`), because AVPlayer accepts neither bare `.ts`
  files nor `file://` playlists.
