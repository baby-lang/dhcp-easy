// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DHCPEasy",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "DHCPEasyCore",
            path: "Sources/DHCPEasyCore"
        ),
        .executableTarget(
            name: "DHCPEasy",
            dependencies: ["DHCPEasyCore"],
            path: "Sources/DHCPEasy"
        ),
        .testTarget(
            name: "DHCPEasyTests",
            dependencies: ["DHCPEasyCore"],
            path: "Tests/DHCPEasyTests"
        ),
    ]
)
