// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "BismuthWire",
    platforms: [.macOS(.v14), .iOS("26.0")],
    products: [.library(name: "BismuthWire", targets: ["BismuthWire"])],
    targets: [
        .target(name: "BismuthWire"),
        .testTarget(name: "BismuthWireTests", dependencies: ["BismuthWire"]),
    ],
    swiftLanguageModes: [.v6]
)
