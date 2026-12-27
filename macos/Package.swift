// swift-tools-version: 6.0
import PackageDescription

// The engine is built by cargo, see `Sources/CRustyRAR/library.c`. For an app for both
// architectures, RUSTYRAR_LIB_DIR names the folder of a library with both.
let libraryFolder = Context.environment["RUSTYRAR_LIB_DIR"] ?? Context.packageDirectory + "/../target/release"
let library = libraryFolder + "/librustyrar_ffi.a"

let package = Package(
    name: "RustyRAR",
    platforms: [.macOS(.v13)],
    targets: [
        // Shared by the app and its sandboxed Finder extension.
        .target(name: "FinderShared"),
        .testTarget(name: "FinderSharedTests", dependencies: ["FinderShared"]),

        // `include` is a link to the header and module map of `crates/rustyrar-ffi`.
        .target(
            name: "CRustyRAR",
            cSettings: [.define("RUSTYRAR_LIBRARY", to: "\"\(library)\"")],
            linkerSettings: [
                .unsafeFlags([library]),
                .linkedLibrary("archive"), .linkedLibrary("c++"), .linkedLibrary("iconv"),
                .linkedFramework("CoreFoundation"),
            ]
        ),
        // Everything of the app that is not a window.
        .target(name: "RustyRARKit", dependencies: ["CRustyRAR", "FinderShared"]),
        .testTarget(name: "RustyRARKitTests", dependencies: ["RustyRARKit"]),
    ],
    swiftLanguageModes: [.v5]
)
