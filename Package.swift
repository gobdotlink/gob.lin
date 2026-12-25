// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Goblin",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [
        .library(name: "GoblinCore", targets: ["GoblinCore"]),
        .library(name: "GoblinEngines", targets: ["GoblinEngines"]),
        .library(name: "GoblinMeetings", targets: ["GoblinMeetings"]),
        .executable(name: "GoblinApp", targets: ["GoblinApp"]),
        .executable(name: "goblin", targets: ["GoblinCLI"]),
    ],
    // Off by default: fetching and copying its binary framework takes about 330 MB in every checkout.
    traits: [.trait(name: "Moonshine", description: "The CLI's Moonshine dictionary-biasing diagnostic")],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.7", traits: []),
        .package(url: "https://github.com/argmaxinc/argmax-oss-swift.git", exact: "1.1.1"),
        // 0.1.5, for the trait above only. Pinned here because Package.resolved leaves out what the default build doesn't fetch.
        .package(url: "https://github.com/moonshine-ai/moonshine-swift.git", revision: "45a14f9edf1f2a6913d3aff38c1fd4e72d5b7daa"),
    ],
    targets: [
        .plugin(name: "BuildIdentity", capability: .buildTool()),
        .systemLibrary(name: "CSQLite", providers: [.apt(["libsqlite3-dev"])]),
        .target(name: "GoblinCore", dependencies: ["CSQLite"], plugins: [.plugin(name: "BuildIdentity")]),
        .target(name: "GoblinEngines", dependencies: ["GoblinCore", .product(name: "FluidAudio", package: "FluidAudio"),
            .product(name: "WhisperKit", package: "argmax-oss-swift")], resources: [.process("Resources"), .copy("Notices")]),
        .executableTarget(name: "GoblinApp", dependencies: ["GoblinCore", "GoblinEngines", "GoblinMeetings"], resources: [.copy("Assets")]),
        .target(name: "GoblinMeetings", dependencies: ["GoblinCore", "GoblinEngines", .product(name: "FluidAudio", package: "FluidAudio")]),
        .executableTarget(name: "GoblinCLI", dependencies: ["GoblinCore", "GoblinEngines", "GoblinMeetings", .product(name: "FluidAudio", package: "FluidAudio"),
            .product(name: "MoonshineVoice", package: "moonshine-swift", condition: .when(traits: ["Moonshine"]))]),
        .testTarget(name: "GoblinCoreTests", dependencies: ["GoblinCore"]),
        .testTarget(name: "GoblinEnginesTests", dependencies: ["GoblinEngines"]),
        .testTarget(name: "GoblinMeetingsTests", dependencies: ["GoblinMeetings", "GoblinEngines"]),
        .executableTarget(name: "HistorySmoke", dependencies: ["GoblinCore", "CSQLite"], path: "Tests/HistorySmoke"),
        .executableTarget(name: "DiagnosticsSmoke", dependencies: ["GoblinCore"], path: "Tests/DiagnosticsSmoke"),
        .executableTarget(name: "EvaluationSmoke", dependencies: ["GoblinCore", "GoblinEngines"], path: "Tests/EvaluationSmoke", exclude: ["fixtures"]),
    ]
)
