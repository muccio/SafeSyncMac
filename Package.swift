// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SafeSyncMac",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "SafeSyncMac", targets: ["SafeSyncMac"])
    ],
    targets: [
        .executableTarget(
            name: "SafeSyncMac",
            path: "Sources/SafeSyncMac",
            linkerSettings: [
                .linkedLibrary("sqlite3")
            ]
        ),
        .testTarget(
            name: "SafeSyncMacTests",
            dependencies: ["SafeSyncMac"],
            path: "Tests/SafeSyncMacTests"
        )
    ]
)
