// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BandCore",
    platforms: [.iOS(.v17), .macOS(.v13)],
    products: [.library(name: "BandCore", targets: ["BandCore"])],
    targets: [.target(name: "BandCore"), .testTarget(name: "BandCoreTests", dependencies: ["BandCore"])]
)
