// swift-tools-version: 5.9
import Foundation
import PackageDescription

let bridgingHeader = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent()
    .appendingPathComponent("Sources/sidecarctl/Bridging.h")
    .path

let package = Package(
    name: "sidecar-auto",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "sidecarctl", targets: ["sidecarctl"]),
    ],
    targets: [
        .executableTarget(
            name: "sidecarctl",
            path: "Sources/sidecarctl",
            exclude: ["Bridging.h"],
            swiftSettings: [
                .unsafeFlags(["-import-objc-header", bridgingHeader]),
            ]
        ),
    ]
)
