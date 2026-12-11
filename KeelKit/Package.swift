// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KeelKit",
    platforms: [.iOS(.v18), .macOS(.v15)],
    products: [
        .library(name: "JMAP", targets: ["JMAP"]),
        .library(name: "KeelCore", targets: ["KeelCore"]),
        .library(name: "KeelAdmin", targets: ["KeelAdmin"]),
    ],
    targets: [
        .target(name: "JMAP"),
        .target(name: "KeelCore", dependencies: ["JMAP"]),
        .target(name: "KeelAdmin", dependencies: ["JMAP"], resources: [.copy("Resources/admin-zh.json")]),
        .testTarget(
            name: "KeelKitTests",
            dependencies: ["JMAP", "KeelCore", "KeelAdmin"],
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "IntegrationTests",
            dependencies: ["JMAP", "KeelCore", "KeelAdmin"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
