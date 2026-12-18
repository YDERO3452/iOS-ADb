// swift-tools-version: 6.0

import PackageDescription

// Vendored from https://github.com/royalapplications/royalvnc
// commit 090b96eddeee183e9fec293c5cd881d302a4349d (MIT, upstream archived).
//
// Only this manifest differs from upstream:
// - CryptoSwift is upstream 1.10.0 instead of the royalapplications fork's
//   `foundationessentials` branch. Upstream 1.10.0 already contains the same
//   FoundationEssentials changes, and a version requirement avoids the branch
//   dependency that xtool cannot resolve in its generated .xtool-tmp package.
// - Non-Apple-only stb_image / Cstb dependency and the demo executables are
//   omitted; this repository builds Apple platforms only.

let package = Package(
    name: "RoyalVNCKit",

    platforms: [
        .macOS(.v11),
        .iOS(.v15),
        .macCatalyst(.v15),
        .tvOS(.v15),
        .visionOS(.v1),
    ],

    products: [
        .library(
            name: "RoyalVNCKit",
            type: .dynamic,
            targets: ["RoyalVNCKit"],
        ),
    ],

    dependencies: [
        .package(url: "https://github.com/krzyzanowskim/CryptoSwift.git", exact: "1.10.0"),
    ],

    targets: [
        .target(
            name: "RoyalVNCKitC"
        ),

        .target(
            name: "RoyalVNCKit",
            dependencies: [
                "RoyalVNCKitC",
                "d3des",
                "Z",
                .product(name: "CryptoSwift", package: "CryptoSwift"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .unsafeFlags([
                    "-enable-library-evolution",
                ]),
            ]
        ),

        .target(name: "d3des"),

        .target(
            name: "Z",
            linkerSettings: [
                .linkedLibrary("z"),
            ]
        ),
    ]
)
