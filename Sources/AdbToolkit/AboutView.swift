import SwiftUI

/// 关于页：版本、开源组件与许可。开源发布需要在这里能看到三方声明。
struct AboutView: View {
    @ObservedObject var adb: AdbModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    @State private var clearResult: String?

    private struct Component: Identifiable {
        let id = UUID()
        let name: String
        let license: String
        let url: String
        let use: String
        let note: String?

        init(_ name: String, license: String, url: String, use: String, note: String? = nil) {
            self.name = name
            self.license = license
            self.url = url
            self.use = use
            self.note = note
        }
    }

    /// 与 Package.swift、ThirdParty/ 和 THIRD_PARTY_NOTICES.md 逐项对齐。
    /// 新增依赖时三处一起改，避免关于页漏列。
    private static let components: [Component] = [
        Component("iadb-ios", license: "MIT",
                  url: "https://github.com/h33h/iadb-ios",
                  use: "ADB 传输、配对、shell、文件传输",
                  note: "本地补丁：版本位修正、CRC 校验"),
        Component("SwiftTerm", license: "MIT",
                  url: "https://github.com/migueldeicaza/SwiftTerm",
                  use: "终端 VT100/xterm 引擎（ADB shell 与 SSH 终端）",
                  note: "锁定 1.2.0"),
        Component("UPnPCast", license: "MIT",
                  url: "https://github.com/CreatureSurvive/UPnPCast",
                  use: "设备描述解析、SOAP、DIDL、AVTransport",
                  note: "锁定 1.0.0"),
        Component("FlyingFox", license: "MIT",
                  url: "https://github.com/swhitty/FlyingFox",
                  use: "局域网 HTTP 文件服务（Range / 206）"),
        Component("AMSMB2", license: "MIT",
                  url: "https://github.com/amosavian/AMSMB2",
                  use: "SMB2/3 局域网文件访问",
                  note: "固定提交 8d8e19e（含匿名空密码修复）；封装 libsmb2"),
        Component("libsmb2", license: "LGPL-2.1+",
                  url: "https://github.com/sahlberg/libsmb2",
                  use: "AMSMB2 内置的 SMB2/3 协议实现",
                  note: "随 AMSMB2 传递引入"),
        Component("SwiftTorrent", license: "MIT",
                  url: "https://github.com/warppipe/swift-torrent",
                  use: "磁力 / 种子下载引擎（BEP-3/9/10/15，纯 Swift）",
                  note: "vendored 到 ThirdParty/SwiftTorrent（提交 79ab342c，README 声明 MIT）；本地补丁：暂停断 peer、路径穿越校验、速率统计、删除仅限任务文件；不注入 DHT 节点"),
        Component("SwiftNIO Extras", license: "Apache 2.0",
                  url: "https://github.com/apple/swift-nio-extras",
                  use: "SwiftTorrent 的字节流编解码辅助",
                  note: "锁定 1.32.1（SwiftTorrent 依赖）"),
        Component("Apple AirPrint", license: "系统框架",
                  url: "https://developer.apple.com/documentation/uikit/uiprintinteractioncontroller",
                  use: "打印文件：系统打印面板、打印机选择与输出",
                  note: "UIPrintInteractionController，无第三方依赖"),
        Component("Home Assistant API", license: "官方 API",
                  url: "https://developers.home-assistant.io/docs/api/rest/",
                  use: "智能家居实体状态、服务调用与 WebSocket 实时更新",
                  note: "直接使用 URLSession 对接官方 REST/WebSocket API，不引第三方库"),
        Component("Citadel", license: "MIT",
                  url: "https://github.com/orlandos-nl/Citadel",
                  use: "SSH 连接、认证、OpenSSH 私钥解析与 PTY",
                  note: "锁定 0.12.1；内置 CCitadelBcrypt（OpenBSD/ISC 风格）"),
        Component("Swift Atomics", license: "Apache 2.0",
                  url: "https://github.com/apple/swift-atomics",
                  use: "原子操作原语（SSH / NIO 传递依赖）"),
        Component("Swift Log", license: "Apache 2.0",
                  url: "https://github.com/apple/swift-log",
                  use: "日志接口（传递依赖）"),
        Component("BigInt", license: "MIT",
                  url: "https://github.com/attaswift/BigInt",
                  use: "大整数运算（SSH 传递依赖）"),
        Component("SwiftNIO SSH", license: "Apache 2.0",
                  url: "https://github.com/Wellz26/swift-nio-ssh",
                  use: "SSH 传输协议、密钥交换（Citadel 依赖）",
                  note: "Wellz26 fork，锁定 0.3.8"),
        Component("SwiftNIO", license: "Apache 2.0",
                  url: "https://github.com/apple/swift-nio",
                  use: "事件循环与网络抽象",
                  note: "锁定 2.106.1"),
        Component("Swift Crypto", license: "Apache 2.0",
                  url: "https://github.com/apple/swift-crypto",
                  use: "SSH / TLS 使用的密码学原语",
                  note: "锁定 3.15.1"),
        Component("RDPKit", license: "MIT",
                  url: "https://github.com/steelbrain/RDPKit",
                  use: "RDP 协议、CredSSP/NLA、图形解码与剪贴板",
                  note: "锁定 0.10.0"),
        Component("SwiftNIO SSL", license: "Apache 2.0",
                  url: "https://github.com/apple/swift-nio-ssl",
                  use: "RDP 的 TLS 传输（传递依赖）",
                  note: "锁定 2.37.5；内含 BoringSSL"),
        Component("BoringSSL", license: "Apache 2.0",
                  url: "https://github.com/google/boringssl",
                  use: "SwiftNIO SSL 内置的 TLS 实现",
                  note: "随 SwiftNIO SSL 传递引入"),
        Component("Swift Certificates", license: "Apache 2.0",
                  url: "https://github.com/apple/swift-certificates",
                  use: "证书解析（固定传递依赖版本）",
                  note: "锁定 1.19.4；保持与 swift-crypto 3.15.1 兼容"),
        Component("Swift ASN.1", license: "Apache 2.0",
                  url: "https://github.com/apple/swift-asn1",
                  use: "ASN.1 编解码（固定传递依赖版本）",
                  note: "锁定 1.6.0"),
        Component("RoyalVNCKit", license: "MIT",
                  url: "https://github.com/royalapplications/royalvnc",
                  use: "VNC/RFB 协议、编码、认证、帧缓冲与剪贴板",
                  note: "仓库已归档，vendored 到 ThirdParty/RoyalVNCKit（commit 090b96ed）；内含 D3DES（public domain）与系统 libz"),
        Component("CryptoSwift", license: "zlib",
                  url: "https://github.com/krzyzanowskim/CryptoSwift",
                  use: "RoyalVNCKit 的 AES 等加密实现",
                  note: "锁定 1.10.0"),
        Component("scrcpy-mobile", license: "MIT",
                  url: "https://github.com/wsvn53/scrcpy-mobile",
                  use: "实时镜像运行时、ADB 与 SDL 集成"),
        Component("scrcpy", license: "Apache 2.0",
                  url: "https://github.com/Genymobile/scrcpy",
                  use: "设备端 server 与镜像核心"),
        Component("adb-mobile", license: "Apache 2.0",
                  url: "https://github.com/wsvn53/adb-mobile",
                  use: "ADB 客户端、TLS 配对、mDNS 与设备传输（镜像）",
                  note: "含 Android Open Source Project 代码"),
        Component("SDL3", license: "zlib",
                  url: "https://github.com/libsdl-org/SDL",
                  use: "镜像窗口、触摸与事件"),
        Component("FFmpeg", license: "LGPL 2.1+",
                  url: "https://ffmpeg.org/",
                  use: "视频流解析、RTSP 拉流与 VideoToolbox 硬解",
                  note: "n8.1.1，静态链接；重建脚本与 LGPL 条款见仓库声明文件"),
    ]

    /// 只参考清单/思路、未复用代码的项目也要注明出处。
    private static let references: [Component] = [
        Component("mDNSShark", license: "Apache 2.0",
                  url: "https://github.com/Shapehaven-Innovations/mDNSShark",
                  use: "局域网扫描的按 IP 归并主机思路参考",
                  note: "未复用其代码，不作为依赖"),
        Component("KozBon", license: "MIT",
                  url: "https://github.com/kelvinkosbab/KozBon",
                  use: "Bonjour 服务类型清单与分组展示参考",
                  note: "未复用其代码，不作为依赖"),
    ]

    private var version: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "—"
        let commit = Bundle.main.infoDictionary?["GitCommit"] as? String
        return commit.map { "\(short) (\(build) · \($0))" } ?? "\(short) (\(build))"
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    header

                    MDSection("版本", footer: "未签名构建，需自行企业签名后安装。") {
                        MDRow("版本号") { Text(version).font(MDType.body).foregroundStyle(Color.md3OnSurfaceVariant) }
                        MDDivider()
                        MDRow("协议") { Text("MIT").font(MDType.body).foregroundStyle(Color.md3OnSurfaceVariant) }
                    }

                    MDSection("开源组件",
                              footer: "各组件协议不同；完整声明与许可文本见仓库 THIRD_PARTY_NOTICES.md。点按组件打开项目主页。") {
                        ForEach(Array(Self.components.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { MDDivider() }
                            componentRow(item)
                        }
                    }

                    MDSection("参考思路",
                              footer: "仅参考服务类型清单与按 IP 归并思路，未复制其代码，也未作为依赖引入。") {
                        ForEach(Array(Self.references.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { MDDivider() }
                            componentRow(item)
                        }
                    }

                    MDSection("配对数据") {
                        HStack(alignment: .top, spacing: 14) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("清除本机配对数据")
                                    .font(MDType.bodyStrong)
                                    .foregroundStyle(Color.md3OnSurface)
                                Text("删除 ADB 私钥、TLS 证书、镜像通道密钥和全部历史设备。设备端的配对记录需在安卓机上手动取消。")
                                    .font(MDType.labelSmall)
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 6)
                            MDButton(title: "清除", style: .destructive) { confirmClear = true }
                        }
                        .padding(16)
                    }

                    MDSection("本项目") {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("MIT License © 2026 Adb Toolkit contributors")
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurface)
                            Text("协议层来自开源，业务命令层（截图、录屏、安装、文件、遥控）为本项目实现。")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
            }
            .background(AppBackground())
            .md3Dialog(
                title: "清除配对数据",
                message: "将断开当前连接，并删除本机 ADB 私钥、TLS 证书、镜像通道密钥和全部历史设备。设备端已配对记录不受影响，需在安卓机上取消。此操作不能撤销。",
                isPresented: $confirmClear,
                actions: [
                    MDDialogAction(title: "取消") { confirmClear = false },
                    MDDialogAction(title: "清除", destructive: true) {
                        do {
                            try adb.clearPairingData()
                            clearResult = "本机配对数据已清除"
                        } catch {
                            clearResult = "清除失败：\(error.localizedDescription)"
                        }
                    }
                ]
            )
            .md3Dialog(
                title: "配对数据",
                message: clearResult ?? "",
                isPresented: Binding(
                    get: { clearResult != nil }, set: { if !$0 { clearResult = nil } }
                ),
                actions: [MDDialogAction(title: "好") { clearResult = nil }]
            )
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top) {
                HStack {
                    Text("关于")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(Color.md3OnSurface)
                    Spacer()
                    MDIconAction("xmark", "关闭") { dismiss() }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(AppBackground())
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Adb Toolkit")
                .font(.system(size: 26, weight: .semibold))
                .foregroundStyle(Color.md3OnSurface)
            Text("iOS 上的 ADB 控制台：设备信息、应用、文件、日志、遥控、终端，投屏为附属能力。")
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func componentRow(_ item: Component) -> some View {
        if let url = URL(string: item.url) {
            Link(destination: url) {
                componentContent(item)
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(item.name)，\(item.license)，\(item.use)")
            .accessibilityHint("打开项目主页")
        } else {
            componentContent(item)
        }
    }

    private func componentContent(_ item: Component) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(item.name)
                    .font(MDType.bodyStrong)
                    .foregroundStyle(Color.md3OnSurface)
                Text(item.license)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3Primary)
                Spacer(minLength: 4)
                Image(systemName: "arrow.up.right.square")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .accessibilityHidden(true)
            }
            Text(item.url.replacingOccurrences(of: "https://", with: ""))
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color.md3Primary)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(item.use)
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
            if let note = item.note {
                Text(note)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}
