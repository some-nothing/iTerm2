// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "it2cli",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "it2", targets: ["it2"])
    ],
    dependencies: [
        // Vendored (sources pinned: swift-argument-parser 1.8.2, Yams 6.2.2) so the
        // build needs no network.
        .package(path: "../ThirdParty/SwiftPM/swift-argument-parser"),
        .package(path: "../ThirdParty/SwiftPM/Yams")
    ],
    targets: [
        .target(
            name: "ProtobufRuntime",
            path: "Sources/ProtobufRuntime",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("include"),
                .unsafeFlags(["-fno-objc-arc"])
            ],
            linkerSettings: [
                .linkedFramework("Foundation")
            ]
        ),
        .target(
            name: "it2core",
            dependencies: [
                "ProtobufRuntime",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Yams", package: "Yams")
            ],
            path: "Sources/it2core"
        ),
        .executableTarget(
            name: "it2",
            dependencies: [
                "it2core"
            ],
            path: "Sources/it2"
        ),
        .testTarget(
            name: "it2coreTests",
            dependencies: [
                "it2core",
                "ProtobufRuntime"
            ],
            path: "Tests/it2coreTests",
            resources: [
                // Recorded hook payloads for AgentHookScenarioTests.
                .copy("Resources/agent-hooks")
            ]
        )
    ]
)
