// swift-tools-version:6.0
// RelayPonyKit — the platform-independent core of RelayPony for iOS.
// Wire protocol, control-message types, and frame-chunk bridges, sitting on top of
// the age crypto core from AgePony and the PonyDirect peer-to-peer transport, both
// consumed as local Swift packages (mirroring how the Android app consumes them as
// Gradle composite builds).
//
// AgePony and PonyDirect are referenced by relative path. With the standard layout this
// package lives at ~/Apps/RelayPony/RelayPonyKit, AgePony at ~/Apps/AgePony (../../AgePony),
// and PonyDirect at ~/Apps/PonyDirect (../../PonyDirect). AgePony's product is referenced with
// package "AgePony" (the directory name / path-dependency identity) since that differs from its
// manifest name AgePonyCore.

import PackageDescription

let package = Package(
    name: "RelayPonyKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)  // so `swift test` runs from the terminal during dev
    ],
    products: [
        .library(
            name: "RelayPonyKit",
            targets: ["RelayPonyKit"]
        ),
    ],
    dependencies: [
        .package(path: "../../AgePony"),
        .package(path: "../../PonyDirect")
    ],
    targets: [
        // RelayPonyPake (word-code pairing, Rust via UniFFI). Both pieces are produced by
        // scripts/build-pake.sh at the repo root; run it once after cloning and whenever
        // RelayPonyPake changes. The binary target is named after the C module UniFFI emits.
        .binaryTarget(
            name: "relaypony_pake_ffiFFI",
            path: "Vendor/relaypony_pake_ffiFFI.xcframework"
        ),
        .target(
            name: "RelayPonyPake",
            dependencies: ["relaypony_pake_ffiFFI"],
            path: "Sources/RelayPonyPake",
            // Generated code; keep it on the Swift 5 language mode it is written for.
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "RelayPonyKit",
            dependencies: [
                .product(name: "AgePonyCore", package: "AgePony"),
                .product(name: "PonyDirect", package: "PonyDirect"),
                "RelayPonyPake"
            ],
            path: "Sources/RelayPonyKit"
        ),
        .testTarget(
            name: "RelayPonyKitTests",
            dependencies: [
                "RelayPonyKit",
                .product(name: "AgePonyCore", package: "AgePony"),
                .product(name: "PonyDirect", package: "PonyDirect")
            ],
            path: "Tests/RelayPonyKitTests"
        ),
    ]
)
