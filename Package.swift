// swift-tools-version: 6.0
import Foundation
import PackageDescription

let packageRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path

let package = Package(
    name: "AudioSwitchHarness",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "AudioSwitchHarness", targets: ["AudioSwitchHarness"])
    ],
    dependencies: [],
    targets: [
        .systemLibrary(
            name: "RealtimeCore",
            path: "include"
        ),
        .target(
            name: "AudioSwitchHarness",
            dependencies: [
                "RealtimeCore",
            ],
            path: ".",
            exclude: [
                ".github",
                "App/AppEntry.swift",
                "App/音频切换App.swift",
                "CHANGELOG.md",
                "CONTRIBUTING.md",
                "Configuration",
                "LICENSE",
                "PRIVACY.md",
                "Package.swift",
                "README.md",
                "Resources",
                "SECURITY.md",
                "THIRD_PARTY_NOTICES.md",
                "Tests",
                "dist",
                "include",
                "out",
                "project.yml",
                "rust",
                "scripts",
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ],
            linkerSettings: [
                .unsafeFlags(
                    ["-L\(packageRoot)/rust/target/debug"],
                    .when(configuration: .debug)
                ),
                .unsafeFlags(
                    ["-L\(packageRoot)/rust/target/release"],
                    .when(configuration: .release)
                ),
                .linkedLibrary("rt_ffi"),
            ]
        ),
        .testTarget(
            name: "AudioSwitchHarnessTests",
            dependencies: ["AudioSwitchHarness", "RealtimeCore"],
            path: "Tests/AudioSwitchHarnessTests",
            swiftSettings: [
                .swiftLanguageMode(.v5),
            ]
        ),
    ]
)
