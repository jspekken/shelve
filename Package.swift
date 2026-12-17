// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Shelve",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "Shelve", path: "Sources/Shelve"),
        .testTarget(name: "ShelveTests", dependencies: ["Shelve"])
    ]
)
