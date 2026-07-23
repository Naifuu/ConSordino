// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ConSordino",
    // String form, not .v15: that enum case needs swift-tools-version 6.0,
    // which would switch the whole package to Swift 6 strict concurrency.
    platforms: [.macOS("15.0")],
    targets: [
        // Vendored xiph/rnnoise. Builds with plain clang — no autotools, no
        // CMake, and the default model is compiled into rnn_data.c so there is
        // no model file to ship.
        .target(
            name: "CRNNoise",
            path: "Sources/CRNNoise",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-O3", "-Wno-null-dereference"])]
        ),
        .executableTarget(
            name: "ConSordino",
            dependencies: ["CRNNoise"],
            path: "Sources/ConSordino"
        ),
    ]
)
