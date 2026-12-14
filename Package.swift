// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Bismuth",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Bismuth", targets: ["Bismuth"]),
        .executable(name: "bismuth-engine", targets: ["bismuth-engine"]),
        .executable(name: "BismuthFakeEngine", targets: ["BismuthFakeEngine"]),
        .executable(name: "BismuthFakeMCP", targets: ["BismuthFakeMCP"]),
        .executable(name: "bismuth-bench", targets: ["bismuth-bench"]),
        .executable(name: "bismuth-cli", targets: ["bismuth-cli"]),
    ],
    dependencies: [
        .package(name: "MetalUI", path: "../MetalUI"),
        .package(url: "https://github.com/huggingface/swift-jinja", from: "3.3.0"),
    ],
    targets: [
        // llama.cpp prebuilt XCFramework. Only BismuthEngine (and so bismuth-engine) links it.
        .binaryTarget(name: "llama", url: "https://github.com/ggml-org/llama.cpp/releases/download/b13046/llama-b13046-xcframework.zip", checksum: "a97905460981c8dabbccda748a7d121e72bbea1d42517f687e5129e5db7fcc5d"),
        .target(name: "BismuthCore", linkerSettings: [.linkedFramework("Vision")]),
        .target(name: "BismuthEngine", dependencies: ["BismuthCore", "llama", .product(name: "Jinja", package: "swift-jinja")]),
        // The hidden WebKit browser. Nothing in it is created until the first browse call.
        .target(
            name: "BismuthBrowse",
            dependencies: ["BismuthCore"],
            resources: [.copy("Scripts")],
            linkerSettings: [.linkedFramework("WebKit")]
        ),
        .executableTarget(name: "bismuth-engine", dependencies: ["BismuthEngine"]),
        .executableTarget(name: "BismuthFakeEngine", dependencies: ["BismuthCore"]),
        .executableTarget(name: "BismuthFakeMCP", dependencies: ["BismuthCore"]),
        .target(
            name: "BismuthKit",
            dependencies: [
                "BismuthCore",
                "BismuthBrowse",
                .product(name: "MetalUI", package: "MetalUI"),
                .product(name: "MetalUIMarkdown", package: "MetalUI"),
            ]
        ),
        .executableTarget(name: "Bismuth", dependencies: ["BismuthKit"]),
        // The terminal client's rendering. Depends on BismuthCore only: no UI libraries.
        .target(name: "BismuthTerminal", dependencies: ["BismuthCore"]),
        .executableTarget(name: "bismuth-cli", dependencies: ["BismuthTerminal", "BismuthCore"]),
        .executableTarget(name: "bismuth-bench", dependencies: ["BismuthCore", "BismuthBrowse"]),
        .testTarget(name: "BismuthCoreTests", dependencies: ["BismuthCore"], exclude: ["Serve/Fixtures"]),
        .testTarget(name: "BismuthTerminalTests", dependencies: ["BismuthTerminal"]),
        .testTarget(name: "BismuthEngineTests", dependencies: ["BismuthEngine"], exclude: ["Fixtures"]),
        .testTarget(
            name: "BismuthBrowseTests",
            dependencies: ["BismuthBrowse"],
            resources: [.copy("Pages")]
        ),
        .testTarget(
            name: "BismuthKitTests",
            dependencies: [
                "BismuthKit",
                "BismuthTerminal",
                .product(name: "MetalUITesting", package: "MetalUI"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
