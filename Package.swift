// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DHCPEasy",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "DHCPEasy",
            path: "Sources/DHCPEasy",
            resources: [
                .copy("../../Resources/Info.plist")
            ]
        ),
    ]
)
