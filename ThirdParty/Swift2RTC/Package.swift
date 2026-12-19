// swift-tools-version: 6.0
import PackageDescription

// Vendored from https://github.com/baby-zzz/swift2rtc
// commit 1d7d8b87b3731d6cf6f00627f81858e94ab8b5c8 (ISC, Copyright (c) 2026 Baby Zzz's LLC).
// Only Swift2RTCCore + Swift2RTCOnvif are kept; the upstream Swift2RTCRTSP player is not used
// because Adb Toolkit already plays RTSP through Vendor FFmpeg.
// Local changes:
//   - Upstream requires swift-tools-version 6.2 and Swift 6.2 features
//     (`@concurrent`, upcoming NonisolatedNonsendingByDefault / InferIsolatedConformances).
//     This manifest targets tools 6.0 and Swift 5 language mode so it builds with the rest of
//     the app (tools 6.0, Swift 5 mode) and xtool's toolchain.
//   - `package` access modifiers -> internal (only one module per target).
//   - `@concurrent` on NetworkCameraProbe.unicastDiscoveryOffActor replaced with a detached task.
//   - Added `WSDiscovery.discoverUnicast(targets:timeout:accept:isCancelled:)`: one socket sweep
//     using the upstream Probe builder/parser, so subnet-wide unicast discovery does not block one
//     thread per address. Also made InterfaceSubnets.ipAddress public for the Onvif target.
let package = Package(
    name: "Swift2RTC",
    platforms: [
        .macOS(.v14),
        .iOS(.v17),
    ],
    products: [
        .library(name: "Swift2RTCOnvif", targets: ["Swift2RTCOnvif"]),
    ],
    targets: [
        .target(
            name: "Swift2RTCCore",
            path: "Sources/Swift2RTCCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "Swift2RTCOnvif",
            dependencies: ["Swift2RTCCore"],
            path: "Sources/Swift2RTCOnvif",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
