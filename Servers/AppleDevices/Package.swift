// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "apple-device-mcp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "apple-device-mcp", targets: ["apple-device-mcp"]),
    ],
    targets: [
        // Transport-agnostic MCP (JSON-RPC over stdio) plumbing. Foundation only.
        .target(name: "MCPKit"),
        // Touch-screen control (iPhone, iPad): CoreDevice input, WebDriverAgent, QuickTime-style
        // capture, devicectl, OCR, and the per-device tool set.
        .target(name: "IPhoneKit", dependencies: ["MCPKit"]),
        // The multi-device server: device routing, every CoreDevice (Device Hub) service, the
        // Apple TV Remote-protocol helper, and fallbacks per platform.
        .target(name: "DeviceHubKit", dependencies: ["IPhoneKit", "MCPKit"]),
        .executableTarget(name: "apple-device-mcp", dependencies: ["DeviceHubKit", "IPhoneKit", "MCPKit"]),
        .testTarget(name: "MCPKitTests", dependencies: ["MCPKit"]),
        .testTarget(name: "IPhoneKitTests", dependencies: ["IPhoneKit", "MCPKit"]),
        .testTarget(name: "DeviceHubKitTests", dependencies: ["DeviceHubKit", "IPhoneKit", "MCPKit"]),
    ]
)
