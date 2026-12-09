// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AbundanceDeviceKit",
    platforms: [
        .iOS(.v17),
        // macOS keeps the whole non-UI stack host-testable.
        .macOS(.v14),
    ],
    products: [
        // The public SDK: everything that talks to the A4 itself.
        .library(name: "AbundanceDeviceKit", targets: ["AbundanceDeviceKit"]),
        // Abundance's own cloud services (fleet API, firmware release feed,
        // last-paired-device record). Not part of the device SDK; link it
        // only if you use those services.
        .library(name: "AbundanceFleetKit", targets: ["AbundanceFleetKit"]),
    ],
    targets: [
        .target(name: "AbundanceDeviceKit"),
        .target(
            name: "AbundanceFleetKit",
            dependencies: ["AbundanceDeviceKit"]
        ),
        .testTarget(
            name: "AbundanceDeviceKitTests",
            dependencies: ["AbundanceDeviceKit"]
        ),
        .testTarget(
            name: "AbundanceFleetKitTests",
            dependencies: ["AbundanceFleetKit", "AbundanceDeviceKit"]
        ),
    ]
)
