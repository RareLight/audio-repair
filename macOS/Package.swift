// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AudioRepair",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AudioRepairCore", targets: ["AudioRepairCore"]),
        .executable(name: "audio-repair-worker", targets: ["AudioRepairWorker"])
    ],
    targets: [
        .target(name: "AudioRepairCore"),
        .executableTarget(name: "AudioRepairWorker", dependencies: ["AudioRepairCore"]),
        .testTarget(name: "AudioRepairCoreTests", dependencies: ["AudioRepairCore"])
    ]
)
