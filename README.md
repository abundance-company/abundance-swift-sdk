![Thumbnail](./thumbnail.png)
# Abundance Swift SDK

Swift client library for the Abundance device: pairing, recording control,
preview streaming, capture settings, session offload, and firmware updates.

Targets device firmware 1.2.x. Firmware 1.2 records capture profile 2 —
per-eye H.265 plus IMU and frame-timing CSVs per 120 s segment, and one
session-level PCM sidecar — and offers a session's sealed video pairs for
offload while it is still recording (`liveOffload`). Every published
session offloads; its `utc_fit` says whether the timestamps are UTC or
device-clock. Cards written by 1.0.x and 1.1.x are still readable (the
courier keeps the legacy `.ts` triple, the 1.1.x MCAP-beside-sources shape,
and retired MCAP-only sessions), but new recordings follow the 1.2 shape.
The preview decodes H.265 and H.264. The settings surface carries the
device's own accepted ranges (`DeviceSettings.accepted`); on 1.2 firmware
those are anti-flicker 50/60 Hz, video bitrate 2–10 Mbps per eye, PWM
mitigation (50 Hz only), and the nine AE knobs — unchanged since 1.1.19.
See `CHANGELOG.md` for the API deltas.

SDK reference: https://abundance.company/swift-sdk
Device API: https://abundance.company/api
Firmware changelog: https://abundance.company/firmware

## What's here

- `Sources/AbundanceDeviceKit` — the Swift library.
- `Examples/AbundanceSample` — a complete iPhone app built on the SDK.
