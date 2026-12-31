// swift-tools-version:5.7
import PackageDescription

let package = Package(
    name: "ScrcpyCore",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "ScrcpyCore", targets: ["ScrcpyCore"])],
    targets: [
        .target(name: "ScrcpyCore"),
        .testTarget(name: "ScrcpyCoreTests", dependencies: ["ScrcpyCore"]),
    ]
)
