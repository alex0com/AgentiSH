// swift-tools-version: 6.2
import PackageDescription

// Linux for Local Agent Shell: 64-bit ARM Linux distributions in containers, run by SwiptermKit (a user-space
// emulator with a built-in kernel compiled to native code, or the distribution's own kernel). Kept
// apart from AgentKit because SwiptermKit ships Apple-only binary frameworks.
let package = Package(
    name: "AgentLinux",
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "AgentLinux", targets: ["AgentLinux"]),
    ],
    dependencies: [
        .package(path: "../AgentKit"),
        // Date-stamped pre-1.0 releases: pinned, and upgraded deliberately.
        .package(url: "https://github.com/swipt-automation/SwiptermKit", exact: "0.2.2026122903"),
    ],
    targets: [
        .target(
            name: "AgentLinux",
            dependencies: [
                .product(name: "AgentCore", package: "AgentKit"),
                .product(name: "AgentTools", package: "AgentKit"),
                .product(name: "SwiptermRuntime", package: "SwiptermKit"),
            ]
        ),
        .testTarget(
            name: "AgentLinuxTests",
            dependencies: ["AgentLinux"]
        ),
    ]
)
