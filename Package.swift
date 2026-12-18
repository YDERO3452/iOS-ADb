// swift-tools-version: 6.0

import PackageDescription

let packageDir = Context.packageDirectory
let scrcpyLibDir = "\(packageDir)/Vendor/scrcpy-mobile/libs/iphoneos/arm64"

let package = Package(
    name: "AdbToolkit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "AdbToolkit",
            targets: ["AdbToolkit"]
        ),
    ],
    dependencies: [
        // ADB 协议层抽成独立包，好处是 `swift test` 只构建它，不会连带构建 iOS App
        .package(path: "ADBKit"),
        // 终端用 SwiftTerm：VT100/xterm 引擎 + iOS UIKit 前端，MIT
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.2.0"),
        // 投屏协议层（设备描述 / SOAP / DIDL / MediaRenderer）直接用成熟开源实现
        .package(url: "https://github.com/CreatureSurvive/UPnPCast.git", from: "1.0.0"),
        // 本地文件服务（Range/206/HEAD）用成熟实现，不自研 HTTP 服务
        .package(url: "https://github.com/swhitty/FlyingFox.git", from: "0.27.0"),
        // SMB2/3 客户端：包装 libsmb2（LGPL-2.1），不自研 SMB 协议；锁定当前稳定版 4.0.3
        .package(url: "https://github.com/amosavian/AMSMB2.git", exact: "4.0.3"),
    ],
    targets: [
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
            name: "AdbToolkit",
            dependencies: [
                .product(name: "ADBKit", package: "ADBKit"),
                .product(name: "SwiftTerm", package: "SwiftTerm"),
                "ScrcpyBridge",
                .product(name: "UPnPCast", package: "UPnPCast"),
                .product(name: "FlyingFox", package: "FlyingFox"),
                .product(name: "AMSMB2", package: "AMSMB2"),
            ],
            path: "Sources/AdbToolkit",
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
    ]
)
