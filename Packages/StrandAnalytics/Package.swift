// swift-tools-version:5.9
import PackageDescription

// Opt into targeted strict-concurrency checking so data-race safety is
// compiler-enforced rather than maintained by hand.
let strictConcurrency: [SwiftSetting] = [
    .enableExperimentalFeature("StrictConcurrency=targeted"),
]

let package = Package(
    name: "StrandAnalytics",
    platforms: [.macOS(.v13), .iOS(.v16), .watchOS(.v10)],
    products: [.library(name: "StrandAnalytics", targets: ["StrandAnalytics"])],
    dependencies: [
        .package(path: "../WhoopProtocol"),
        .package(path: "../WhoopStore"),
    ],
    targets: [
        .target(name: "StrandAnalytics", dependencies: ["WhoopProtocol", "WhoopStore"],
                swiftSettings: strictConcurrency),
        .testTarget(name: "StrandAnalyticsTests", dependencies: ["StrandAnalytics"]),
    ]
)
