// swift-tools-version: 5.9
import PackageDescription

// Opt into targeted strict-concurrency checking so data-race safety is
// compiler-enforced rather than maintained by hand.
let strictConcurrency: [SwiftSetting] = [
    .enableExperimentalFeature("StrictConcurrency=targeted"),
]

let package = Package(
    name: "WhoopProtocol",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "WhoopProtocol", targets: ["WhoopProtocol"]),
        .executable(name: "whoop-decode", targets: ["whoop-decode"]),
    ],
    targets: [
        .target(
            name: "WhoopProtocol",
            resources: [.process("Resources/whoop_protocol.json")],
            swiftSettings: strictConcurrency
        ),
        .executableTarget(
            name: "whoop-decode",
            dependencies: ["WhoopProtocol"],
            swiftSettings: strictConcurrency
        ),
        .testTarget(
            name: "WhoopProtocolTests",
            dependencies: ["WhoopProtocol"],
            resources: [.process("Resources")]
        ),
    ]
)
