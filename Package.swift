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
        // SMB2/3 客户端：包装 libsmb2（LGPL-2.1），不自研 SMB 协议。
        // 上游 8d8e19e（含 fix: empty password handling）把空密码一律转成 NULL，
        // 只能发匿名会话；Windows 免密共享需要 Guest 账号 + 空密码（非 NULL），
        // 且 Guest/匿名会话不能签名、不能用要求签名的 SMB 3.1.1。
        // 因此按提交 8d8e19e + libsmb2 aedafb2 vendored 到 ThirdParty/AMSMB2：
        // 保留 NULL/空密码语义、区分 Guest 与匿名、免密连接最高协商到 SMB 3.0.2、
        // Guest/匿名会话关闭签名（参考 libsmb2 PR #563）。LGPL 要求动态链接。
        .package(path: "ThirdParty/AMSMB2"),
        // SSH 终端：Citadel（MIT）封装 NIOSSH，提供密码/密钥认证、PTY 与 OpenSSH 私钥解析；
        // 不手写 SSH 协议。锁定 0.12.1，其 Manifest 指定 Wellz26/swift-nio-ssh fork，这里一并锁版本。
        .package(url: "https://github.com/orlandos-nl/Citadel.git", exact: "0.12.1"),
        .package(url: "https://github.com/Wellz26/swift-nio-ssh.git", exact: "0.3.8"),
        // Citadel 公开 API 暴露 NIO / Crypto 类型，App 直接用类型需显式声明并锁版本
        .package(url: "https://github.com/apple/swift-nio.git", exact: "2.106.1"),
        .package(url: "https://github.com/apple/swift-crypto.git", exact: "3.15.1"),
        // 远程桌面 RDP：RDPKit（MIT）纯 Swift 实现 RDP / CredSSP(NLA) / RDPGFX，不自研协议；锁定 0.10.0。
        // 同时锁定其 SwiftNIO SSL 传递依赖及仅测试使用的 Certificates/ASN1，避免解析到要求 Swift 6.2
        // 或 swift-crypto 4 的新版本，与现有 swift-crypto 3.15.1 冲突。
        .package(url: "https://github.com/steelbrain/RDPKit.git", exact: "0.10.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", exact: "2.37.5"),
        .package(url: "https://github.com/apple/swift-certificates.git", exact: "1.19.4"),
        .package(url: "https://github.com/apple/swift-asn1.git", exact: "1.6.0"),
        // 远程桌面 VNC：RoyalVNCKit（MIT）实现 VNC/RFB 编解码、认证、帧缓冲与输入，不自研协议。
        // 上游已归档且清单把 CryptoSwift 指向 fork 的 foundationessentials 分支；xtool 生成的
        // .xtool-tmp 构建包不写 Package.resolved，branch 检查在 SwiftPM 预计算阶段会报
        // different revision-based requirement。因此源码按 commit 090b96ed vendored 到
        // ThirdParty/RoyalVNCKit，仅把清单改为 CryptoSwift exact 1.10.0（上游已合入同样的
        // FoundationEssentials 改动），保持 iOS 17 与 VNCSession 现有行为不变。
        .package(path: "ThirdParty/RoyalVNCKit"),
        // 仅用于固定 vendored RoyalVNCKit 的传递依赖版本
        .package(url: "https://github.com/krzyzanowskim/CryptoSwift.git", exact: "1.10.0"),
        // 磁力/种子下载：libtorrent 目前没有可用的 iOS 17 SwiftPM 包（tryAGI 最低 iOS 26.1，
        // XITRIX/LibTorrent-Swift 是 Xcode 工程且要自编 Boost/OpenSSL，danylokos 只有 1.2.17
        // 静态库 121MB/无 modulemap），改用纯 Swift 的 SwiftTorrent（README 声明 MIT），
        // 源码按 main 提交 79ab342c vendored 到 ThirdParty/SwiftTorrent 并打了 4 处本地补丁
        // （暂停断开 peer、路径穿越校验、下载速率统计、deleteFiles 只删任务文件）。
        // 该包的清单固定 swift-nio 2.106.1 / swift-nio-extras 1.32.1 / swift-crypto 3.15.1，
        // 与本清单其他依赖版本一致。
        .package(path: "ThirdParty/SwiftTorrent"),
        // ONVIF 发现与流地址解析：swift2rtc（ISC）的 Core + Onvif，按提交 1d7d8b87
        // vendored 到 ThirdParty/Swift2RTC（上游要求 Swift 6.2，本工程保持 tools 6.0 /
        // Swift 5 语言模式，仅适配清单与 @concurrent；不引入其 RTSP 播放器，播放仍走 FFmpeg）。
        .package(path: "ThirdParty/Swift2RTC"),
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
                .product(name: "Citadel", package: "Citadel"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "Crypto", package: "swift-crypto"),
                .product(name: "RDPKit", package: "RDPKit"),
                // 仅用于固定 RDPKit 传递依赖版本，App 不直接调用 NIOSSL
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "RoyalVNCKit", package: "RoyalVNCKit"),
                .product(name: "SwiftTorrent", package: "SwiftTorrent"),
                .product(name: "Swift2RTCOnvif", package: "Swift2RTC"),
            ],
            path: "Sources/AdbToolkit",
            resources: [
                .copy("Resources/scrcpy-server"),
                // IEEE MA-L OUI 前缀表（BSD-2-Clause，见 LICENSE-OUI.txt）
                .copy("Resources/oui.txt"),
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
