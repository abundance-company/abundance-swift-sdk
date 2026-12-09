# Changelog

All notable changes to AbundanceDeviceKit. Releases follow semantic versioning, and each one is a tag in this repository.

## 2.0.0 (2026-12-09)

A major release, rebuilt for A4 firmware 1.3. Requires iOS 17 or macOS 14, Swift 6, and A4 firmware 1.3.x. The SDK talks to the A4 directly and needs no Abundance cloud service.

### Added

- **Bluetooth onboarding.** The A4's Wi-Fi is off at boot. `AbundanceDevice.connectOverBluetooth(_:secrets:wifi:progress:)` finds the A4 by its Bluetooth advert, turns on its Wi-Fi with a command signed with the unit's camera secret, decrypts that boot's password, joins `SAI4-<id8>` and pairs. `A4Connector` runs the same steps one at a time, and `A4Advert` reads the A4's state from the advert without connecting.
- **Wi-Fi joiners.** `HotspotWiFiJoiner` on iOS, `CoreWLANWiFiJoiner` on macOS, and `ManualWiFiJoiner` to show the network name and password to the user.
- **Bluetooth commands.** `A4BleClient` sends signed `time`, `record_start`, `record_stop` and `stop_seen` commands, so an app can set the clock and start or stop a recording without joining Wi-Fi. A start that fails because the A4 stalled is retried with a fresh time anchor.
- **Screener.** `device.screener` lists the moments the A4 flags in its own footage (set down, covered, dark, blurred, picture not changing, no hands in view). `picture(of:)` and `image(of:)` return each moment's 384x240 JPEG.
- **Card-only sessions.** `RecordingSession.offloadPath` is `.card` or `.phone`, and `AbundanceError.isCardOnly` marks the `409 card_only` refusal for sessions that leave the A4 on its SD card.
- **Firmware builds.** `AbundanceDevice.firmwareBuild` and `FirmwareBuild` compare builds by build number, the way the A4 does. `UpdateResult` adds the bundle, previous and installed builds, the number of attempts, and when the bundle arrived. `sendFirmwareBundle` sends the phone's time first, so the A4 records that arrival time.
- **Device status.** `DeviceSnapshot` adds Bluetooth, thermal, power, the SD card's identity and filesystem, why the last recording stopped, and whether a reboot is needed.
- **UTC fit reasons.** `UTCFit.reasonCode` says why a session's timestamps are device clock instead of UTC: no phone time anchor, or only stale ones.
- **Error codes.** `.cardOnly`, `.updateCardInserted`, `.sdUnsupportedFilesystem` and `.ackOutOfOrder`.

### Changed

- Footage leaves the A4 on its SD card by default. Phone offload works only for sessions in the older staged layout.
- The event stream ends with `AbundanceEvent.ended(_:)` when the A4 answers 401 or 403, instead of reconnecting forever. Pair again, then subscribe on the device the pairing returns.
- The event stream's backoff resets to 1 s after a successful connect, and its idle timeout is 30 s (was 60 s).
- `DeviceError.status` is the HTTP status, so an error code the SDK does not know can still be handled by its status. `DeviceError.init` takes `status:` first.
- A download resumes correctly when the `.partial` file already has every byte.
- `AbundanceDeviceFinder.ssidPrefix` is `"SAI4-"`.
- `RecordingManifest.isLive` is renamed `isPartial`. `isLive` stays as an alias.
- `Maintenance.readLastUpdateResult()` is deprecated in favour of `lastUpdateResult()`, which returns nil before any update attempt.
- `AbundanceError` no longer conforms to `LocalizedError`.

### Removed

- Support for A4 firmware 1.0 to 1.2.
- The fixed-passphrase Wi-Fi join (`joinDeviceNetwork(passphrase:)`). Connect with `connectOverBluetooth`.
- Live offload: `liveOffload`, `liveManifest(_:)` and `RecordingSession.offerableSegments`.
- MCAP downloads, the single-video segment route and the PCM audio sidecar.
- Station mode: `device.station` and its Wi-Fi scan types.
- Error codes no firmware sends: `stationEnabled`, `pairingClosed`, `badProof`, `restartRequired` and `rateLimited`.
- The cloud clients (`AbundanceFleetClient`, `FirmwareReleaseFeed`, `PairedDeviceStore`). They moved to the optional `AbundanceFleetKit` product.

## 1.x

Earlier versions supported A4 firmware 1.0 to 1.2 and are no longer maintained.
