// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenAGPatcher",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "OpenAGPatcher", targets: ["OpenAGPatcher"]),
        .library(name: "OpenAGCore", targets: ["OpenAGCore"]),
        .executable(name: "OpenAGSelfTest", targets: ["OpenAGSelfTest"])
    ],
    targets: [
        .target(
            name: "OpenAGCore",
            path: "Sources/OpenAGCore"
        ),
        .executableTarget(
            name: "OpenAGPatcher",
            dependencies: ["OpenAGCore"],
            path: "Sources/OpenAGPatcher"
        ),
        .executableTarget(
            name: "OpenAGSelfTest",
            dependencies: ["OpenAGCore"],
            path: "Sources/OpenAGSelfTest"
        )
    ]
)
