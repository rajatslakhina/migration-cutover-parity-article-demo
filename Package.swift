// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CutoverKit",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [
        .library(name: "CutoverKit", targets: ["CutoverKit"]),
        .library(name: "CutoverSample", targets: ["CutoverSample"])
    ],
    targets: [
        .target(name: "CutoverKit"),
        .target(name: "CutoverSample", dependencies: ["CutoverKit"]),
        .testTarget(name: "CutoverKitTests", dependencies: ["CutoverKit"]),
        .testTarget(name: "CutoverSampleTests", dependencies: ["CutoverKit", "CutoverSample"])
    ]
)
