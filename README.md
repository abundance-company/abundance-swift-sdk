![Thumbnail](./thumbnail.png)
# Abundance Swift SDK

Swift client library for the Abundance device: pairing, recording control,
preview streaming, capture settings, session offload, and firmware updates.

Targets device firmware 1.0.6 through 1.1.19. Firmware 1.1.x records
capture profile 2: per-eye H.265, a PCM sidecar, and one MCAP dataset per
segment, which is the only artifact left once the device retires its
sources. The offload courier handles every manifest shape, the preview
decodes H.265 and H.264, and the settings surface follows the 1.1.19 ranges.
A 1.0.x client model of a `.ts` triple per segment no longer matches what a
fielded device serves; see the changelog for the breaking changes.

SDK reference: https://abundance.company/swift-sdk
Device API: https://abundance.company/api
Firmware changelog: https://abundance.company/firmware

## What's here

- `Sources/AbundanceDeviceKit` — the Swift library.
- `Examples/AbundanceSample` — a complete iPhone app built on the SDK.
- `reference-broker/` — a small Go implementation of the Station upload
  broker contract (announce, artifact PUT, complete). Run it as-is to receive
  device uploads on your own machine or an S3-compatible store, or read it as
  the reference for implementing the three endpoints in your backend. See
  `reference-broker/deploy/README.md` for local, Fly.io, and S3 setups.
