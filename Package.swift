// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "usage-meter",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "UsageMeter",
            path: "Sources/UsageMeter",
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    ]
)
