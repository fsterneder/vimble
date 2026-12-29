// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "vimble",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "vimble", targets: ["Vimble"])],
    targets: [
        .executableTarget(name: "Vimble"),
        .testTarget(name: "VimbleTests", dependencies: ["Vimble"])
    ]
)
