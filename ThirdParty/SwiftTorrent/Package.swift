// swift-tools-version: 5.9
import PackageDescription

// Vendored from https://github.com/warppipe/swift-torrent
// commit 79ab342c50621d69bce0d6f61228fcaf70c4ae48 (source-only; README declares MIT).
// Local patches:
//   - pause() closes peer connections and clears scheduler state so paused tasks stop network I/O
//   - validate torrent paths to prevent path traversal on .torrent and BEP-9 metadata
//   - track verified downloaded bytes and rate for status/progress UI
//   - removeTorrent(deleteFiles:) only deletes the torrent's own files
// Pin exact versions of shared dependencies to match the root package.
let package = Package(
    name: "SwiftTorrent",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "SwiftTorrent", targets: ["SwiftTorrent"])
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
        .package(url: "https://github.com/apple/swift-nio-extras.git", exact: "1.32.1"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
    ],
    targets: [
        .target(
            name: "SwiftTorrent",
            dependencies: [
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOExtras", package: "swift-nio-extras"),
                .product(name: "Crypto", package: "swift-crypto"),
            ]
        )
    ]
)
