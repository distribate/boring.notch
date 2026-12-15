// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "notch-cli",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "notch",
            path: "Sources/notch"
        )
    ]
)
