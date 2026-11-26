// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "EverythingMac",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "EverythingCore", targets: ["EverythingCore"]),
        .executable(name: "EverythingMac", targets: ["EverythingApp"]),
        .executable(name: "es", targets: ["es"]),
        .executable(name: "EverythingTests", targets: ["EverythingTests"])
    ],
    targets: [
        .target(
            name: "CFastScanner",
            publicHeadersPath: "include",
            cSettings: [
                .unsafeFlags(["-O3"])
            ]
        ),
        .target(
            name: "EverythingCore",
            dependencies: ["CFastScanner"],
            linkerSettings: [
                .linkedFramework("CoreServices"),
                .linkedFramework("Foundation")
            ]
        ),
        .executableTarget(
            name: "EverythingApp",
            dependencies: ["EverythingCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Quartz"),
                .linkedFramework("Carbon"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "es",
            dependencies: ["EverythingCore"]
        ),
        .executableTarget(
            name: "EverythingTests",
            dependencies: ["EverythingCore"],
            path: "Tests/EverythingCoreTests"
        )
    ]
)
