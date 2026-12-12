// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LokalhostManager",
    platforms: [.macOS(.v14)],
    dependencies: [.package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.21.0")],
    targets: [
        .target(name: "ManagedLogCapture"),
        .executableTarget(name: "LokalhostManager", dependencies: ["SwiftTerm", "ManagedLogCapture"], resources: [
            .copy("Resources/ddev-typo3-deployer-pull-v3.0.1")
        ]),
        .testTarget(name: "LokalhostManagerTests", dependencies: ["LokalhostManager"])
    ]
)
