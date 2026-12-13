// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Needle",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(name: "Needle", path: "Sources/Needle")
    ]
)
