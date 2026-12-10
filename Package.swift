// swift-tools-version: 6.2
import PackageDescription

// Swift 6 language mode (strict concurrency: data races are caught at compile time)
let package = Package(
    name: "build-queue",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "xq", targets: ["xq"]),
        .executable(name: "xq-menu", targets: ["XQMenu"]),
    ],
    dependencies: [
        // Runs external commands (instead of Foundation's Process)
        .package(url: "https://github.com/swiftlang/swift-subprocess.git", from: "1.0.3"),
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.5.0"),
        // The MCP server of `xq mcp`, for coding agents
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", from: "0.12.0"),
    ],
    targets: [
        .target(name: "XQCore", dependencies: [
            .product(name: "Subprocess", package: "swift-subprocess"),
            .product(name: "MCP", package: "swift-sdk"),
        ]),
        .executableTarget(name: "xq", dependencies: [
            "XQCore",
            .product(name: "Subprocess", package: "swift-subprocess"),
            .product(name: "ArgumentParser", package: "swift-argument-parser"),
        ]),
        .executableTarget(name: "XQMenu", dependencies: ["XQCore"]),
        // xq is a dependency so that it is built before the tests that start `xq mcp`
        .testTarget(name: "XQCoreTests", dependencies: [
            "XQCore", "xq",
            .product(name: "Subprocess", package: "swift-subprocess"),
            .product(name: "MCP", package: "swift-sdk"),
        ]),
    ],
    swiftLanguageModes: [.v6]
)
