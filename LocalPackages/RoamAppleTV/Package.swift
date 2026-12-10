// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RoamAppleTV",
    platforms: [
        .iOS(.v18),
        .macOS(.v15),
        .watchOS(.v11),
        .visionOS(.v2),
    ],
    products: [
        .library(name: "RoamAppleTV", targets: ["RoamAppleTV"]),
    ],
    targets: [
        .target(name: "RoamAppleTV"),
        .executableTarget(name: "atvctl", dependencies: ["RoamAppleTV"]),
        .testTarget(name: "RoamAppleTVTests", dependencies: ["RoamAppleTV"]),
    ]
)
