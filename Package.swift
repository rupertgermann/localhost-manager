// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LokalhostManager",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.21.0")],
    targets: [
        .executableTarget(name: "LokalhostManager", dependencies: ["SwiftTerm"]),
        .testTarget(name: "LokalhostManagerTests", dependencies: ["LokalhostManager"])
    ]
)
