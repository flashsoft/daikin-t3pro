// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "AirTray",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AirTray", targets: ["AirTray"])
    ],
    targets: [
        .executableTarget(
            name: "AirTray",
            path: "Sources/AirTray",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "AirTrayTests",
            dependencies: ["AirTray"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
