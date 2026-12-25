// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "ByteHound",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ByteHoundCore", targets: ["ByteHoundCore"]),
        .executable(name: "ByteHound", targets: ["ByteHoundApp"])
    ],
    targets: [
        .target(
            name: "ByteHoundCore",
            path: "Sources/ByteHoundCore",
            resources: [
                .process("Localization/Resources")
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .executableTarget(
            name: "ByteHoundApp",
            dependencies: ["ByteHoundCore"],
            path: "Sources/ByteHoundApp",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "ByteHoundCoreTests",
            dependencies: ["ByteHoundCore"],
            path: "Tests/ByteHoundCoreTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
