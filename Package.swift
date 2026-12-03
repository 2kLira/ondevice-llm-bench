// swift-tools-version: 6.2
// Toolchain: mlx-swift 0.33.0 declares swift-tools-version 6.3, so building
// needs Xcode with Swift 6.3 or newer (see docs/REPRODUCE.md).

import PackageDescription

let package = Package(
    name: "ondevice-llm-bench",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "BenchMLX", targets: ["BenchMLX"]),
        .executable(name: "bench", targets: ["bench"]),
    ],
    dependencies: [
        .package(path: "Packages/BenchCore"),
        // Every dependency is pinned to an exact release: a benchmark is only
        // reproducible against the same code. mlx-swift is listed directly
        // (it is also a dependency of mlx-swift-lm) so that its version is
        // pinned too. Package.resolved is committed, and every result row
        // records these versions (scripts/gen_buildinfo.py).
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.33.0"),
        // Default traits off: the FoundationModels bridge needs the 27 SDKs
        // and is not used here.
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.33.0", traits: []),
        // Versions that the ranges in mlx-swift-lm's README resolve to today.
        .package(url: "https://github.com/huggingface/swift-huggingface", exact: "0.13.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.4.0"),
    ],
    targets: [
        .target(
            name: "BenchMLX",
            dependencies: [
                .product(name: "BenchCore", package: "BenchCore"),
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "bench",
            dependencies: [
                "BenchMLX",
                .product(name: "BenchCore", package: "BenchCore"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
