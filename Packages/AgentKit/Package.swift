// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "AgentKit",
    // The app targets iOS 27; the package declares iOS 26 because swift-tools 6.2 has no `.v27`.
    // macOS is listed so `swift test` runs on a Mac.
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "AgentCore", targets: ["AgentCore"]),
        // The prompt library: built-in full and compact prompt sets, user edits on top.
        .library(name: "AgentPrompt", targets: ["AgentPrompt"]),
        .library(name: "AgentMarkdown", targets: ["AgentMarkdown"]),
        .library(name: "AgentMCP", targets: ["AgentMCP"]),
        .library(name: "AgentTranscript", targets: ["AgentTranscript"]),
        // The agent's built-in tools and prompt; the runtime boundary (`CommandRunner`) AgentLinux implements.
        .library(name: "AgentTools", targets: ["AgentTools"]),
        // Test helpers: a scripted provider and a host-shell `CommandRunner` (macOS).
        .library(name: "AgentTesting", targets: ["AgentTesting"]),
    ],
    dependencies: [
        .package(url: "https://github.com/swiftlang/swift-markdown.git", from: "0.7.3"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.10.0"),
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/huggingface/swift-jinja.git", from: "2.5.0"),
    ],
    targets: [
        .target(
            name: "AgentPrompt",
            dependencies: [
                .product(name: "Jinja", package: "swift-jinja"),
            ]
        ),
        .target(
            name: "AgentCore",
            dependencies: [
                "AgentPrompt",
                .product(name: "GRDB", package: "GRDB.swift"),
                .product(name: "Jinja", package: "swift-jinja"),
            ]
        ),
        .target(
            name: "AgentMarkdown",
            dependencies: [
                .product(name: "Markdown", package: "swift-markdown"),
            ]
        ),
        .target(
            name: "AgentMCP",
            dependencies: [
                "AgentCore",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .target(
            name: "AgentTranscript",
            dependencies: ["AgentCore", "AgentMarkdown"]
        ),
        .target(
            name: "AgentTools",
            dependencies: ["AgentCore", "AgentPrompt"]
        ),
        .target(
            name: "AgentTesting",
            dependencies: ["AgentCore", "AgentTools"]
        ),
        .testTarget(
            name: "AgentToolsTests",
            dependencies: ["AgentTools", "AgentTesting", "AgentCore"]
        ),
        .testTarget(
            name: "AgentPromptTests",
            dependencies: ["AgentPrompt"]
        ),
        .testTarget(
            name: "AgentTranscriptTests",
            dependencies: ["AgentTranscript"]
        ),
        .testTarget(
            name: "AgentCoreTests",
            dependencies: ["AgentCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "AgentMarkdownTests",
            dependencies: ["AgentMarkdown"]
        ),
        .testTarget(
            name: "AgentMCPTests",
            dependencies: ["AgentMCP", "AgentCore"]
        ),
    ]
)
