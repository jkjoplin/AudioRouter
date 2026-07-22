// swift-tools-version: 6.3
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "audio-router",
    platforms: [.macOS("14.2")],
    products: [
        .executable(name: "audio-router", targets: ["audio-router"])
    ],
    dependencies: [
        // The route-recording ring (issue #28) is a lock-free single-producer /
        // single-consumer buffer written from the real-time IO render thread and drained by
        // a non-RT writer thread. That cross-thread hand-off needs release/acquire atomics
        // on the head/tail indices, which must be allocation- and lock-free to be legal on
        // the RT thread. Swift's own `Synchronization.Atomic` is macOS 15+, but our
        // deployment target is 14.2, so we use Apple's `swift-atomics` — the one place a
        // real atomic primitive is unavoidable and the only external dependency in the tree.
        .package(url: "https://github.com/apple/swift-atomics.git", from: "1.2.0"),
    ],
    targets: [
        .executableTarget(
            name: "audio-router",
            dependencies: [
                .product(name: "Atomics", package: "swift-atomics"),
            ],
            linkerSettings: [
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Foundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Accelerate"),
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("AppIntents")
            ]
        ),
        .testTarget(
            name: "audio-routerTests",
            dependencies: ["audio-router"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
