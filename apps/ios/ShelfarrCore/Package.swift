// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "ShelfarrCore",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "ShelfarrCore", targets: ["ShelfarrCore"])],
    targets: [
        .target(name: "ShelfarrCore"),
        .testTarget(name: "ShelfarrCoreTests", dependencies: ["ShelfarrCore"]),
    ]
)
