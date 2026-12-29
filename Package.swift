// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "Bismuth",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Bismuth", targets: ["Bismuth"]),
        .executable(name: "bismuth-engine", targets: ["bismuth-engine"]),
        .executable(name: "bismuth-engine-mlx", targets: ["bismuth-engine-mlx"]),
        .executable(name: "BismuthFakeEngine", targets: ["BismuthFakeEngine"]),
        .executable(name: "BismuthFakeMCP", targets: ["BismuthFakeMCP"]),
        .executable(name: "BismuthFakeAgent", targets: ["BismuthFakeAgent"]),
        .executable(name: "bismuth-bench", targets: ["bismuth-bench"]),
        .executable(name: "bismuth-cli", targets: ["bismuth-cli"]),
    ],
    dependencies: [
        .package(name: "MetalUI", path: "../MetalUI"),
        .package(name: "BismuthWire", path: "Packages/BismuthWire"),
        .package(url: "https://github.com/huggingface/swift-jinja", from: "3.3.0"),
        // MLX engine: only BismuthEngineMLX and bismuth-engine-mlx link these.
        .package(url: "https://github.com/ml-explore/mlx-swift", .upToNextMinor(from: "0.33.0")),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", .upToNextMinor(from: "3.33.0")),
        .package(url: "https://github.com/huggingface/swift-transformers", from: "1.3.0"),
        // Sparkle 2 updater (binary xcframework). Linked into BismuthKit only; the helpers never see it. Exact pin.
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        // When updating llama.cpp, re-check the TENSOR_READ_LAZY users and the 4 GiB lazy rule that GGUFReader.lazyArchitectures
        // mirrors, and bump ModelCatalog.lazyScanVersion if they change.
        // llama.cpp prebuilt XCFramework. Only BismuthEngine (and so bismuth-engine) links it.
        .binaryTarget(name: "llama", url: "https://github.com/ggml-org/llama.cpp/releases/download/b13468/llama-b13468-xcframework.zip", checksum: "e7f42256e21bedeb8d2a8f98c20147c274bcd1f35f97641eb7eef7ccf63a6152"),
        .target(name: "BismuthCore", dependencies: [.product(name: "BismuthWire", package: "BismuthWire")], linkerSettings: [.linkedFramework("Vision")]),
        .target(name: "BismuthEngineCommon", dependencies: ["BismuthCore", .product(name: "Jinja", package: "swift-jinja")]),
        .target(name: "BismuthEngine", dependencies: ["BismuthCore", "BismuthEngineCommon", "llama"]),
        // The hidden WebKit browser. Nothing in it is created until the first browse call.
        .target(
            name: "BismuthBrowse",
            dependencies: ["BismuthCore"],
            resources: [.copy("Scripts")],
            linkerSettings: [.linkedFramework("WebKit")]
        ),
        .executableTarget(name: "bismuth-engine", dependencies: ["BismuthEngine"]),
        // The MLX helper: loads MLX model folders. Never linked with llama.cpp.
        .target(
            name: "BismuthEngineMLX",
            dependencies: [
                "BismuthCore", "BismuthEngineCommon",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXVLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]
        ),
        .executableTarget(name: "bismuth-engine-mlx", dependencies: ["BismuthEngineMLX"]),
        .executableTarget(name: "BismuthFakeEngine", dependencies: ["BismuthCore"]),
        .executableTarget(name: "BismuthFakeMCP", dependencies: ["BismuthCore"]),
        // Chats with Claude and Codex: starts the programs the user installed and reads their answers. No interface code.
        .target(name: "BismuthAgents", dependencies: ["BismuthCore"]),
        .executableTarget(name: "BismuthFakeAgent", dependencies: ["BismuthCore"]),
        .target(
            name: "BismuthKit",
            dependencies: [
                "BismuthCore",
                "BismuthBrowse",
                "BismuthAgents",
                .product(name: "MetalUI", package: "MetalUI"),
                .product(name: "MetalUIMarkdown", package: "MetalUI"),
                .product(name: "Sparkle", package: "Sparkle"),
            ]
        ),
        // Sparkle.framework lives in Bismuth.app/Contents/Frameworks (scripts/bundle-macos.sh).
        .executableTarget(
            name: "Bismuth", dependencies: ["BismuthKit"],
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]
        ),
        // The terminal client's rendering. Depends on BismuthCore only: no UI libraries.
        .target(name: "BismuthTerminal", dependencies: ["BismuthCore"]),
        .executableTarget(name: "bismuth-cli", dependencies: ["BismuthTerminal", "BismuthCore"]),
        .executableTarget(name: "bismuth-bench", dependencies: ["BismuthCore", "BismuthBrowse"]),
        .testTarget(name: "BismuthCoreTests", dependencies: ["BismuthCore"], exclude: ["Serve/Fixtures", "Chat/Fixtures"]),
        .testTarget(name: "BismuthAgentsTests", dependencies: ["BismuthAgents"], exclude: ["Scripts"]),
        .testTarget(name: "BismuthTerminalTests", dependencies: ["BismuthTerminal"]),
        .testTarget(name: "BismuthEngineCommonTests", dependencies: ["BismuthEngineCommon"]),
        .testTarget(name: "BismuthEngineMLXTests", dependencies: ["BismuthEngineMLX"]),
        .testTarget(name: "BismuthEngineTests", dependencies: ["BismuthEngine", "BismuthEngineCommon"], exclude: ["Fixtures"]),
        .testTarget(
            name: "BismuthBrowseTests",
            dependencies: ["BismuthBrowse"],
            resources: [.copy("Pages")]
        ),
        .testTarget(
            name: "BismuthKitTests",
            dependencies: [
                "BismuthKit",
                "BismuthAgents",
                "BismuthTerminal",
                .product(name: "MetalUITesting", package: "MetalUI"),
            ]
        ),
    ],
    swiftLanguageModes: [.v6]
)
