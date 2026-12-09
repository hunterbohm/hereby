// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "HerebyCore",
    platforms: [.iOS(.v26), .macOS(.v15)],
    products: [.library(name: "HerebyCore", targets: ["HerebyCore"])],
    targets: [
        .target(name: "HerebyCore"),
        .testTarget(name: "HerebyCoreTests", dependencies: ["HerebyCore"])
    ]
)
