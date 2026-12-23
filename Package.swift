// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Suo",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(name: "SuoCore", targets: ["SuoCore"]),
        .executable(name: "Suo", targets: ["Suo"])
    ],
    targets: [
        .target(
            name: "SuoCore",
            path: "Sources/SuoCore"
        ),
        .executableTarget(
            name: "Suo",
            dependencies: ["SuoCore"],
            path: "Sources/SuoApp",
            linkerSettings: [
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "SuoCoreTests",
            dependencies: ["SuoCore"],
            path: "Tests/SuoCoreTests"
        )
    ]
)
