// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "motionblur",
    platforms: [.macOS("15.4")],
    products: [
        .library(name: "BlurEngine", type: .static, targets: ["BlurEngine"]),
    ],
    targets: [
        .target(name: "BlurEngine"),
        .executableTarget(name: "blurtest", dependencies: ["BlurEngine"]),
        .testTarget(name: "BlurEngineTests", dependencies: ["BlurEngine"]),
        .testTarget(name: "blurtestTests", dependencies: ["BlurEngine", "blurtest"]),
    ]
)
