// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "Neatelle",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .target(
            name: "NeatelleCore",
            path: "Sources/NeatelleCore",
            publicHeadersPath: "include",
            cxxSettings: [
                .headerSearchPath("include"),
                .unsafeFlags(["-std=c++23"])
            ],
            linkerSettings: [
                .linkedFramework("CoreFoundation")
            ]
        ),
        .executableTarget(
            name: "Neatelle",
            dependencies: ["NeatelleCore"],
            path: "Sources/NeatelleUI",
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        ),
        .testTarget(
            name: "NeatelleCoreTests",
            dependencies: ["NeatelleCore"],
            path: "Tests/NeatelleCoreTests",
            swiftSettings: [
                .interoperabilityMode(.Cxx)
            ]
        )
    ],
    swiftLanguageModes: [.v6]
)
