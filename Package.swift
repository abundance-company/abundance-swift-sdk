// swift-tools-version: 6.0
// The manifest Swift Package Manager reads when an app depends on the public
// repository, whose root is this folder. It describes the same package as
// swift/Package.swift, with paths into swift/. Keep the two in step:
// scripts/release-sdk.sh refuses to publish when they differ.
import PackageDescription

let package = Package(
    name: "AbundanceDeviceKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "AbundanceDeviceKit", targets: ["AbundanceDeviceKit"]),
        .library(name: "AbundanceFleetKit", targets: ["AbundanceFleetKit"]),
    ],
    targets: [
        .target(name: "AbundanceDeviceKit", path: "swift/Sources/AbundanceDeviceKit"),
        .target(
            name: "AbundanceFleetKit",
            dependencies: ["AbundanceDeviceKit"],
            path: "swift/Sources/AbundanceFleetKit"
        ),
        .testTarget(
            name: "AbundanceDeviceKitTests",
            dependencies: ["AbundanceDeviceKit"],
            path: "swift/Tests/AbundanceDeviceKitTests"
        ),
        .testTarget(
            name: "AbundanceFleetKitTests",
            dependencies: ["AbundanceFleetKit", "AbundanceDeviceKit"],
            path: "swift/Tests/AbundanceFleetKitTests"
        ),
    ]
)
