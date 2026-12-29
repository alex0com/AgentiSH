// swift-tools-version: 6.2
import PackageDescription

// On-device models for Local Agent Shell: MLX (open-weight models from Hugging Face). Apple platforms
// only: MLX needs Metal, so this package is kept apart from AgentKit, whose tests also run on
// Linux.
let package = Package(
    name: "AgentLocal",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "AgentLocal", targets: ["AgentLocal"]),
    ],
    dependencies: [
        .package(path: "../AgentKit"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", .upToNextMinor(from: "3.32.3")),
        .package(url: "https://github.com/huggingface/swift-huggingface", from: "0.9.0"),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
    ],
    targets: [
        .target(
            name: "AgentLocal",
            dependencies: [
                .product(name: "AgentCore", package: "AgentKit"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "MLXHuggingFace", package: "mlx-swift-lm"),
                .product(name: "HuggingFace", package: "swift-huggingface"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        .testTarget(
            name: "AgentLocalTests",
            dependencies: ["AgentLocal"]
        ),
    ]
)
