// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "XrealControl",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "XrealControl", targets: ["MenuBar"]),
        .executable(name: "xreal", targets: ["xreal"]),
    ],
    targets: [
        .target(name: "XrealControl"),
        .executableTarget(name: "MenuBar", dependencies: ["XrealControl"]),
        .executableTarget(name: "xreal", dependencies: ["XrealControl"]),
        .testTarget(name: "XrealControlTests", dependencies: ["XrealControl"], path: "tests/XrealControlTests"),
    ]
)
