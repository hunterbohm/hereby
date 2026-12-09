// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HerebyImport",
    platforms: [.macOS("26.0")],
    products: [.library(name: "ImportCore", targets: ["ImportCore"]), .executable(name: "hereby-import", targets: ["hereby-import"])],
    targets: [
        .target(name: "ImportCore"),
        .executableTarget(name: "hereby-import", dependencies: ["ImportCore"]),
        .testTarget(name: "ImportCoreTests", dependencies: ["ImportCore"])
    ]
)
