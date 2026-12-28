// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "CFSpeedPool",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "CFSpeedPoolCore",
            targets: ["CFSpeedPoolCore"]
        ),
        .executable(
            name: "CFSpeedPool",
            targets: ["CFSpeedPool"]
        )
    ],
    targets: [
        .target(
            name: "CFSpeedPoolCore",
            resources: [
                .process("Resources/default_ips.txt")
            ]
        ),
        .executableTarget(
            name: "CFSpeedPool",
            dependencies: ["CFSpeedPoolCore"]
        ),
        .testTarget(
            name: "CFSpeedPoolCoreTests",
            dependencies: ["CFSpeedPoolCore"]
        )
    ]
)
