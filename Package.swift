// swift-tools-version: 6.4

import Foundation
import PackageDescription

/// AppKit picks Tahoe window chrome from `LC_BUILD_VERSION`'s SDK, not the
/// deployment target. SwiftPM records the platform version as the SDK unless
/// we stamp the SDK the compiler is actually using.
private let macOSSDKVersion: String = {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    process.arguments = ["--sdk", "macosx", "--show-sdk-version"]
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    try? process.run()
    process.waitUntilExit()
    let version = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return version.isEmpty ? "14.0" : version
}()

private let macOSBuildVersionLinkerSettings: [LinkerSetting] = [
    .unsafeFlags([
        "-Xlinker", "-platform_version",
        "-Xlinker", "macos",
        "-Xlinker", "14.0",
        "-Xlinker", macOSSDKVersion
    ]),
    .unsafeFlags([
        "-Xlinker", "-dead_strip"
    ], .when(configuration: .release))
]

let package = Package(
    name: "Neatelle",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .target(
            name: "NeatelleCore",
            path: "Sources/NeatelleCore",
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("include"),
                .unsafeFlags(["-std=c++23"]),
                .unsafeFlags(["-Os"], .when(configuration: .release))
            ]
        ),
        .executableTarget(
            name: "Neatelle",
            dependencies: ["NeatelleCore"],
            path: "Sources/NeatelleUI",
            swiftSettings: [
                .interoperabilityMode(.Cxx),
                .unsafeFlags(["-Osize"], .when(configuration: .release))
            ],
            linkerSettings: macOSBuildVersionLinkerSettings
        ),
        .testTarget(
            name: "NeatelleCoreTests",
            dependencies: ["NeatelleCore"],
            path: "Tests/NeatelleCoreTests",
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        ),
        .executableTarget(
            name: "NeatelleCoreCppTests",
            dependencies: ["NeatelleCore"],
            path: "Tests/NeatelleCoreCppTests",
            cxxSettings: [
                .unsafeFlags(["-std=c++23"])
            ],
            linkerSettings: [
                .linkedFramework("CoreFoundation", .when(platforms: [.macOS]))
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
