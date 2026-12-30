// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MetalDroid",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "MetalDroid", targets: ["MetalDroidApp"]),
        .library(name: "MetalDroidCore", targets: ["MetalDroidCore"]),
        .library(name: "MetalDroidRender", targets: ["MetalDroidRender"]),
    ],
    targets: [
        .systemLibrary(name: "CBZip2"),
        .target(name: "CFrameRing"),
        .target(name: "MetalDroidCore", dependencies: ["CBZip2", "CFrameRing"], resources: [.copy("Resources/Presets")]),
        .target(name: "MetalDroidRender", dependencies: ["MetalDroidCore"]),
        .executableTarget(name: "MetalDroidApp", dependencies: ["MetalDroidCore", "MetalDroidRender"], resources: [.copy("Resources")]),
        .testTarget(name: "MetalDroidCoreTests", dependencies: ["MetalDroidCore"], exclude: ["Fixtures"]),
        .testTarget(name: "MetalDroidRenderTests", dependencies: ["MetalDroidRender"]),
    ],
    swiftLanguageModes: [.v5]
)
