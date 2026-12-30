// swift-tools-version: 6.0
import PackageDescription

// Warnings fail the build in the repository checks only, so a newer compiler with a new
// deprecation never blocks someone building from source. Dependencies are not affected.
let strict: [SwiftSetting] =
    Context.environment["CULPRIT_STRICT"] == nil ? [] : [.unsafeFlags(["-warnings-as-errors"])]

let package = Package(
    name: "Culprit",
    platforms: [.macOS(.v14)],
    dependencies: [
        // The attribution engine. Pinned to a revision: upstream has no tagged releases.
        .package(
            url: "https://github.com/mbrummerstedt/claude-top.git",
            revision: "d088212")
    ],
    targets: [
        .executableTarget(
            name: "Culprit",
            dependencies: [.product(name: "ClaudeTopKit", package: "claude-top")],
            swiftSettings: strict
        ),
        .testTarget(
            name: "CulpritTests",
            dependencies: ["Culprit", .product(name: "ClaudeTopKit", package: "claude-top")],
            swiftSettings: strict
        ),
    ]
)
