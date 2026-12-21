// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "iphone-mcp",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "iphone-mcp", targets: ["iphone-mcp"]),
    ],
    targets: [
        // Transport-agnostic MCP (JSON-RPC over stdio) plumbing. Foundation only.
        .target(name: "MCPKit"),
        // iPhone control: drivers (iPhone Mirroring, WebDriverAgent), devicectl, OCR, tools.
        .target(name: "IPhoneKit", dependencies: ["MCPKit"]),
        .executableTarget(name: "iphone-mcp", dependencies: ["IPhoneKit", "MCPKit"]),
        .testTarget(name: "MCPKitTests", dependencies: ["MCPKit"]),
        .testTarget(name: "IPhoneKitTests", dependencies: ["IPhoneKit", "MCPKit"]),
    ]
)
