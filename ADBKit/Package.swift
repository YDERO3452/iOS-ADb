// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "ADBKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(name: "ADBKit", targets: ["ADBKit"]),
    ],
    targets: [
        .target(
            name: "ADBKit",
            exclude: ["LICENSE"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .testTarget(
            name: "ADBKitTests",
            dependencies: ["ADBKit"]
        ),
    ]
)
