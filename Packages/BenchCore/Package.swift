// swift-tools-version: 6.0
// BenchCore has no dependencies on purpose: everything that can be tested
// without a GPU lives here, so its tests run on any machine (CI included).

import PackageDescription

let package = Package(
    name: "BenchCore",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "BenchCore", targets: ["BenchCore"])
    ],
    targets: [
        .target(
            name: "BenchCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "BenchCoreTests",
            dependencies: ["BenchCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
