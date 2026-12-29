// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Vimble",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(name: "Vimble"),
        .testTarget(name: "VimbleTests", dependencies: ["Vimble"])
    ]
)
