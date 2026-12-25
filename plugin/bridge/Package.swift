// swift-tools-version:6.0
// The Swift side of the Fast Motion Blur plugin: C-callable entry points (FMBBridge) on top of the
// BlurEngine of the root package. Built by plugin/build.sh (swift build -c release, scratch path under out/).
import PackageDescription

let package = Package(
    name: "FMBBridge",
    platforms: [.macOS("15.4")],
    products: [
        .library(name: "FMBBridge", type: .static, targets: ["FMBBridge"])
    ],
    dependencies: [
        // Named here, so that the build does not depend on the name of the checkout's folder.
        .package(name: "motionblur", path: "../.."),
    ],
    targets: [
        // Only exposes include/fmb_bridge.h to Swift.
        .target(name: "CFMB", path: "Sources/CFMB"),
        .target(name: "FMBBridge",
                dependencies: [
                    "CFMB",
                    .product(name: "BlurEngine", package: "motionblur"),
                ],
                path: "Sources/FMBBridge"),
        // Test tool (benchmarks and golden hashes). Not part of the plugin: plugin/build.sh builds only --product FMBBridge.
        .executableTarget(name: "fmbbench",
                          dependencies: ["FMBBridge", "CFMB", .product(name: "BlurEngine", package: "motionblur")],
                          path: "Sources/fmbbench"),
        .testTarget(name: "FMBBridgeTests", dependencies: ["FMBBridge", "CFMB"], path: "Tests/FMBBridgeTests"),
    ]
)
