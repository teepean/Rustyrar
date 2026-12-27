// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RustyRAR",
    platforms: [.macOS(.v13)],
    targets: [
        // Shared by the app and its sandboxed Finder extension.
        .target(name: "FinderShared"),
        .testTarget(name: "FinderSharedTests", dependencies: ["FinderShared"]),
    ],
    swiftLanguageModes: [.v5]
)
