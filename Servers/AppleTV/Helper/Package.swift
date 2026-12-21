// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "atv-capture",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "atv-capture",
            path: "Sources/atv-capture",
            linkerSettings: [
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMediaIO"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ImageIO"),
            ]
        )
    ]
)
