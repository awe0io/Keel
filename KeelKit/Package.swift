// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KeelKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "JMAP", targets: ["JMAP"]),
        .library(name: "KeelCore", targets: ["KeelCore"]),
    ],
    targets: [
        .target(name: "JMAP"),
        .target(name: "KeelCore", dependencies: ["JMAP"]),
        .testTarget(
            name: "KeelKitTests",
            dependencies: ["JMAP", "KeelCore"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "IntegrationTests",
            dependencies: ["JMAP", "KeelCore"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
