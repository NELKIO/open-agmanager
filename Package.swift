// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenAGManager",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "OpenAGManager", targets: ["OpenAGManager"]),
        .library(name: "OpenAGCore", targets: ["OpenAGCore"]),
        .executable(name: "OpenAGSelfTest", targets: ["OpenAGSelfTest"])
    ],
    targets: [
        .target(
            name: "OpenAGCore",
            path: "Sources/OpenAGCore"
        ),
        .executableTarget(
            name: "OpenAGManager",
            dependencies: ["OpenAGCore"],
            path: "Sources/OpenAGManager"
        ),
        .executableTarget(
            name: "OpenAGSelfTest",
            dependencies: ["OpenAGCore"],
            path: "Sources/OpenAGSelfTest"
        ),
        .testTarget(
            name: "OpenAGCoreTests",
            dependencies: ["OpenAGCore"],
            path: "Tests/OpenAGCoreTests"
        )
    ]
)
