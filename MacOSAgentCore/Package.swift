// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MacOSAgentCore",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "MacOSAgentCore",
            targets: ["MacOSAgentCore"]
        ),
        .executable(
            name: "MacOSAgentApp",
            targets: ["MacOSAgentApp"]
        )
    ],
    targets: [
        .target(
            name: "MacOSAgentCore",
            path: "Sources/MacOSAgentCore"
        ),
        .executableTarget(
            name: "MacOSAgentApp",
            dependencies: ["MacOSAgentCore"],
            path: "Sources/MacOSAgentApp"
        ),
        .testTarget(
            name: "MacOSAgentCoreTests",
            dependencies: ["MacOSAgentCore"],
            path: "Tests/MacOSAgentCoreTests"
        )
    ]
)
