// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BrowLingoIndependent",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "BrowLingoCore", type: .static, targets: ["BrowLingoCore"]),
        .executable(name: "BrowLingoBench", targets: ["BrowLingoBench"])
    ],
    targets: [
        .target(name: "BrowLingoCore", exclude: ["Rules"]),
        .executableTarget(name: "BrowLingoBench", dependencies: ["BrowLingoCore"]),
        .testTarget(name: "BrowLingoCoreTests", dependencies: ["BrowLingoCore"])
    ]
)
