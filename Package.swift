// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "edrgen",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "edrgen",
            path: "Sources/edrgen"
        ),
    ]
)
