// swift-tools-version: 6.0

import PackageDescription

let packageDir = Context.packageDirectory
let scrcpyLibDir = "\(packageDir)/Vendor/scrcpy-mobile/libs/iphoneos/arm64"

let package = Package(
    name: "PingTou",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "PingTou",
            targets: ["PingTou"]
        ),
    ],
    dependencies: [
        // 投屏协议层（设备描述 / SOAP / DIDL / MediaRenderer）直接用成熟开源实现
        .package(url: "https://github.com/CreatureSurvive/UPnPCast.git", from: "1.0.0"),
        // 本地文件服务（Range/206/HEAD）用成熟实现，不自研 HTTP 服务
        .package(url: "https://github.com/swhitty/FlyingFox.git", from: "0.27.0"),
    ],
    targets: [
        // ADB 协议 / 配对加密 / 传输层。只依赖系统框架，不链接任何 Vendor 里的
        // 预编译静态库，因此可以在 macOS 或模拟器上用 `swift test` 单独验证。
        .target(
            name: "ADBKit",
            path: "Sources/PingTou/ADBCore",
            exclude: ["LICENSE"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        ),
        .target(
            name: "ScrcpyBridge",
            path: "Sources/ScrcpyBridge",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("../../Vendor/scrcpy-mobile/include"),
                .define("SDL_USE_BUILTIN_OPENGL_DEFINITIONS"),
            ],
            linkerSettings: [
                .linkedLibrary("c++"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("GameController"),
                .linkedFramework("CoreHaptics"),
                .linkedFramework("CoreMotion"),
                .linkedFramework("CoreBluetooth"),
                .linkedFramework("UniformTypeIdentifiers"),
            ]
        ),
        .target(
            name: "PingTou",
            dependencies: [
                "ADBKit",
                "ScrcpyBridge",
                .product(name: "UPnPCast", package: "UPnPCast"),
                .product(name: "FlyingFox", package: "FlyingFox"),
            ],
            path: "Sources/PingTou",
            exclude: ["ADBCore"],
            resources: [
                .copy("Resources/scrcpy-server"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .unsafeFlags([
                    "-L\(scrcpyLibDir)",
                    "-lscrcpy", "-lSDL3",
                    // adb-mobile：scrcpy 的 ADB 连接/配对/通道实现，原样链接
                    "-ladb", "-lbase", "-lzip", "-lfmtd", "-lfmt",
                    "-lprotobuf", "-lcrypto", "-lssl", "-ldecrepit",
                    "-llz4", "-lzstd",
                    "-lbrotlienc-static", "-lbrotlidec-static", "-lbrotlicommon-static",
                    "-lavformat", "-lavcodec", "-lavfilter", "-lavdevice",
                    "-lswscale", "-lswresample", "-lavutil",
                    "-lz", "-lbz2", "-liconv", "-llzma", "-lxml2",
                ]),
            ]
        ),
        .testTarget(
            name: "ADBKitTests",
            dependencies: ["ADBKit"],
            path: "Tests/ADBKitTests"
        ),
    ]
)
