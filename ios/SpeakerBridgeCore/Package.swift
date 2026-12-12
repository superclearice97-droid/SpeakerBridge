// swift-tools-version:5.9
// The parts of the iPhone app that need no Apple frameworks: wire formats, parsing, sync
// maths, click timing and the streaming logic. Builds and tests on macOS and Linux.
import PackageDescription

let package = Package(
    name: "SpeakerBridgeCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "SpeakerBridgeCore", targets: ["SpeakerBridgeCore"])],
    targets: [
        .target(name: "SpeakerBridgeCore"),
        .testTarget(name: "SpeakerBridgeCoreTests", dependencies: ["SpeakerBridgeCore"]),
    ]
)
