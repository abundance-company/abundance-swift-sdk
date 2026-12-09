# Maintaining the A4 SDK

This page describes how Abundance keeps `sdk/` in step with the A4 firmware
and publishes it. You don't need any of it to build an app. Start at
[README.md](README.md).

## Keeping the spec and SDKs in step with the firmware

The firmware is the source of truth, the spec documents it, and each SDK
implements the spec.

1. When a firmware change alters the wire, meaning what goes between a
   client and the A4 (an HTTP route or field, an error code, an event, the
   BLE advert, the GATT service, or a signed command), update `api/` in the
   same change, or before the release that ships it.
2. Regenerate the samples in `api/samples/` with
   `api/samples/tools/generate.sh` whenever the wire changes. The script
   captures them from firmware tests. Never edit them by hand.
   `api/samples/README.md` records the firmware commit they came from.
   The script needs the firmware source next to `sdk/`, so it runs only in
   Abundance's main repository, not in the public mirror.
3. Each SDK is checked against the samples. The Swift package's tests read
   `api/samples/` from the checkout, and
   `ContractSampleTests` fails when a sample has no mapped type, a required
   field is missing, an enum value is unknown, or the SDK ignores a field.
   A new or changed sample therefore fails the SDK's tests until the SDK
   maps it.
4. Field additions are backward compatible, because clients ignore unknown
   fields and map unknown enum values to an "unknown" case. A breaking change
   gets one of a new route, a new BLE op or advert version, or a new major
   firmware line. It always gets a new major SDK version too.
5. The spec marks routes the firmware keeps for Abundance's own tools as
   internal, and the SDKs do not wrap them (for example `GET /v1/debug/ble`,
   and the `/v1/wifi*` routes for station mode, where the A4 joins another
   Wi-Fi network).

## Releasing

`sdk/` lives inside Abundance's main repository, next to the firmware, and
all SDK work happens there. Outside developers get it from the public
repository https://github.com/abundance-company/abundance-swift-sdk, which
holds one commit per release.

1. Every change that affects the SDK adds a line under `## Unreleased` at
   the top of `swift/CHANGELOG.md`.
2. To release, rename that heading to the version and date, for example
   `## 2.0.1 (2026-12-20)`, and merge.
3. Run `scripts/release-sdk.sh 2.0.1` from the main repository. It copies
   `sdk/` into a clone of the public repository as one commit
   ("AbundanceDeviceKit 2.0.1"), leaves out `api/samples/tools/`, checks for
   internal names and broken links, builds and tests the package from the
   root `Package.swift`, tags it, and checks that an app can resolve the
   tag. It pushes nothing.
4. Review the commit, then run the push and `gh release create` commands
   the script prints. The release notes are the version's CHANGELOG entry.

A released tag is never moved or reused. A bad release is fixed with the
next version.

The public repository's root is this folder. `Package.swift` here describes
the same package as `swift/Package.swift`, with paths into `swift/`, because
Swift Package Manager reads the manifest at a repository's root. The script
refuses to publish when the two differ. The Swift tests still find
`api/samples/` next to `swift/`.

Files in this folder must not link to paths outside it, and must not name
internal tickets, people or units: they are published as they are.
