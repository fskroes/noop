// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "StrandImport",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [.library(name: "StrandImport", targets: ["StrandImport"])],
    dependencies: [
        .package(path: "../WhoopProtocol"),
        .package(path: "../WhoopStore"),
        // Supply-chain: pinned EXACT (not `from:`) so a clean resolve can't auto-pull a newer —
        // potentially compromised — upstream release. The exact versions MUST match the other
        // Packages/*/Package.swift and project.yml or SPM resolution fails. Bump deliberately.
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", exact: "0.9.20"),
        .package(url: "https://github.com/groue/GRDB.swift.git", exact: "6.29.3"),
    ],
    targets: [
        .target(name: "StrandImport", dependencies: [
            "WhoopProtocol", "WhoopStore",
            .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            // Read-only access to a *foreign* SQLite file (the Mi Fitness export);
            // never opens NOOP's own store. Already in the tree via WhoopStore.
            .product(name: "GRDB", package: "GRDB.swift"),
        ]),
        .testTarget(name: "StrandImportTests", dependencies: [
            "StrandImport",
            // The ImportCommitter tests (#3, Phase 1) drive a real in-memory WhoopStore through the
            // committer interface, and the ImportBatch tests build store-shaped rows (DailyMetric, …).
            "WhoopStore",
            .product(name: "GRDB", package: "GRDB.swift"),
        ], resources: [
            .copy("Resources"),
        ]),
    ]
)
