// swift-tools-version: 5.9
import PackageDescription

// Opt into targeted strict-concurrency checking so data-race safety is
// compiler-enforced rather than maintained by hand.
let strictConcurrency: [SwiftSetting] = [
    .enableExperimentalFeature("StrictConcurrency=targeted"),
]

let package = Package(
    name: "NoopLocalAccess",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "NoopLocalAccessCore", targets: ["NoopLocalAccessCore"]),
        .executable(name: "noop-local-access", targets: ["noop-local-access"]),
    ],
    dependencies: [
        // Supply-chain: pinned EXACT (not `from:`) so a clean resolve can't auto-pull a newer —
        // potentially compromised — upstream release. Must match the same exact version in the
        // other Packages/*/Package.swift and project.yml, or SPM resolution fails. Bump deliberately.
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "6.29.3"),
    ],
    targets: [
        .target(
            name: "NoopLocalAccessCore",
            dependencies: [
                .product(name: "GRDB", package: "GRDB.swift"),
            ],
            swiftSettings: strictConcurrency
        ),
        .executableTarget(
            name: "noop-local-access",
            dependencies: ["NoopLocalAccessCore"],
            swiftSettings: strictConcurrency
        ),
        .testTarget(
            name: "NoopLocalAccessCoreTests",
            dependencies: [
                "NoopLocalAccessCore",
                .product(name: "GRDB", package: "GRDB.swift"),
            ]
        ),
    ]
)
