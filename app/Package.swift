// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NowPlayingAMZ",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "NowPlayingAMZ", targets: ["NowPlayingAMZ"])
    ],
    targets: [
        .executableTarget(
            name: "NowPlayingAMZ",
            path: "Sources/NowPlayingAMZ"
        ),
        .testTarget(
            name: "NowPlayingAMZTests",
            dependencies: ["NowPlayingAMZ"],
            path: "Tests/NowPlayingAMZTests"
        )
    ]
)
