// swift-tools-version: 6.2
import PackageDescription

// The program that turns recordings into text with Cohere Transcribe Nano. scripts/build-transcriber.sh builds it.
let package = Package(
    name: "goblin-transcriber-nano",
    platforms: [.macOS("26.0")],
    dependencies: [.package(url: "https://github.com/BradleyFarquharson/cohere-metal.git", revision: "7751b76f18fb2db27aea3417a72740ee1e74e704")],
    targets: [
        .executableTarget(name: "goblin-transcriber-nano", dependencies: [.product(name: "CohereMetal", package: "cohere-metal")]),
        .testTarget(name: "TranscriberNanoTests", dependencies: ["goblin-transcriber-nano"], path: "Tests"),
    ]
)
