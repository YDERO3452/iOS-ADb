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
        Component("swift2rtc", license: "ISC",
                  url: "https://github.com/baby-zzz/swift2rtc",
                  use: "ONVIF 发现（WS-Discovery 单播/组播）、设备信息与 RTSP 流地址解析",
                  note: "vendored 到 ThirdParty/Swift2RTC（提交 1d7d8b87，仅取 Core + Onvif，未引入其 RTSP 播放器；清单改为 Swift 6.0 / Swift 5 语言模式）"),
        Component("FlyingFox", license: "MIT",
                  url: "https://github.com/swhitty/FlyingFox",
                  use: "局域网 HTTP 文件服务（Range / 206）"),
        Component("AMSMB2", license: "MIT",
                  url: "https://github.com/amosavian/AMSMB2",
                  use: "SMB2/3 局域网文件访问",
                  note: "vendored 到 ThirdParty/AMSMB2（上游 8d8e19e + libsmb2 aedafb2）；本地补丁：区分 Guest 空密码与匿名、免密最高协商 SMB 3.0.2、Guest/匿名关闭签名、暴露共享类型筛选 SMB 打印队列"),
        Component("libsmb2", license: "LGPL-2.1+",
                  url: "https://github.com/sahlberg/libsmb2",
                  use: "AMSMB2 内置的 SMB2/3 协议实现（5.3.3 评估后继续使用）",
                  note: "随 AMSMB2 vendored；本地补丁：Guest/匿名会话不签名（参考上游 PR #563）、3.0.2 上限；替代库对比见 docs/5.3.3-research.md"),
        Component("IEEE OUI 数据 (silverwind/oui-data)", license: "BSD-2-Clause",
                  url: "https://github.com/silverwind/oui-data",
                  use: "NetBIOS 返回的 MAC 厂商识别（MA-L 6 位前缀表）",
                  note: "生成到 Sources/AdbToolkit/Resources/oui.txt（见 scripts/update-oui.py 与 LICENSE-OUI.txt）"),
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
                  note: "锁定 0.10.0；CredSSP 低于 v5 默认拒绝，用户确认后仅本次允许"),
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
        Component("Shiny.Net.Discovery (.NET)", license: "MIT",
                  url: "https://github.com/shinyorg/shiny",
                  use: "WS-Discovery / 局域网发现方案调研",
                  note: "是 .NET 库，不能在 iOS Swift 项目直接使用；未复用代码，不作为依赖"),
        Component("flutter_local_device_discovery", license: "MIT",
                  url: "https://github.com/amirsaleemahmad/flutter_local_device_discovery",
                  use: "局域网设备发现方案调研",
                  note: "是 Flutter 插件，不能直接接入原生 Swift iOS 项目；未复用代码，不作为依赖"),
        Component("TOSMBClient / libDSM", license: "MIT / LGPL-2.1",
                  url: "https://github.com/TimOliver/TOSMBClient",
                  use: "SMB / 打印机与局域网发现方案调研",
                  note: "项目老旧，且 SMB 本体已用 AMSMB2（libsmb2）；未复用代码，不作为依赖"),
        Component("kishikawakatsumi/SMBClient", license: "MIT",
                  url: "https://github.com/kishikawakatsumi/SMBClient",
                  use: "SMB 替代库对比评估",
                  note: "纯 Swift，默认仅协商 SMB 2.0.2/2.1、无 SMB3 加密；未替换 libsmb2，详见 docs/5.3.3-research.md"),
        Component("mDNSShark", license: "Apache 2.0",
                  url: "https://github.com/Shapehaven-Innovations/mDNSShark",
                  use: "局域网扫描按 IP 归并主机思路参考",
                  note: "不覆盖 WS-Discovery / NetBIOS；未复用其代码，不作为依赖"),
        Component("Network Scanner (Android)", license: "GPL-3.0",
                  url: "https://github.com/usamaiqb/network-scanner",
                  use: "多路发现归并与名称优先级逻辑参考",
                  note: "只借鉴思路，未复制代码，不作为依赖（GPL-3.0 代码未引入本仓库）"),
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

                    MDSection("局域网发现与打印",
                              footer: "以上均为调研结论与思路参考；未复制参考项目代码。摄像头 ONVIF 发现/取流使用上方开源组件 swift2rtc（vendored），SMB / 打印机 / 局域网扫描未新增第三方代码依赖（OUI 前缀表为 BSD-2 数据）。详细调研见 docs/5.3.3-research.md。") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("为什么用系统网络接口实现")
                                .font(MDType.bodyStrong)
                                .foregroundStyle(Color.md3OnSurface)
                            Text("调研结论：Swift / iOS 没有成熟的 WS-Discovery / NetBIOS 现成库。Shiny.Net.Discovery 是 .NET 库；flutter_local_device_discovery 是 Flutter 插件；TOSMBClient / libDSM 老旧，且 SMB 本体已用 AMSMB2；mDNSShark 不包含 WS-Discovery / NetBIOS。因此 WS-Discovery、NetBIOS 名称服务（UDP 137）、LLMNR（UDP 5355）按公开规范用系统 BSD socket 实现，不引入新依赖。")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("多路发现与名称优先级")
                                .font(MDType.bodyStrong)
                                .foregroundStyle(Color.md3OnSurface)
                            Text("借鉴 Android 版 Network Scanner（GPL-3.0）的多路发现归并与名称优先级思路：扫描页合并 Bonjour（读取 TXT 补型号/类型）、SSDP、WSD 单播 Probe、LLMNR TCP 单播 PTR 与子网端口扫描；NetBIOS NBSTAT 保留网卡 MAC 并按 IEEE MA-L OUI 表识别厂商。打印机页合并 Bonjour、WSD 单播 Probe（wprt:PrintDeviceType）、631/9100/515 端口扫描和 SMB 共享打印队列（MS-SRVS 共享类型），按 IP 归并，名称优先级 WSD 元数据 > Bonjour > 反向 DNS > IP。只借思路不抄代码，不引入其 GPL 代码。")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("组播权限与兜底")
                                .font(MDType.bodyStrong)
                                .foregroundStyle(Color.md3OnSurface)
                            Text("iOS 组播需要 Apple 签发的 multicast entitlement，自签安装大概率没有，所以以单播探测 + mDNS（Bonjour）+ TCP 端口扫描兜底，组播只作 best-effort。")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("ONVIF 摄像头发现与取流")
                                .font(MDType.bodyStrong)
                                .foregroundStyle(Color.md3OnSurface)
                            Text("摄像头页以本机网段逐 IP 并发单播 WS-Discovery Probe（UDP 3702）为主，组播试发为辅（没有 multicast entitlement 时不报错），554/88 端口扫描兜底；点选后填账号密码，由 swift2rtc 的 OnvifClient 自动取 Profile 和 rtsp:// 地址，播放仍复用现有 FFmpeg。小米/米家现行机型没有 ONVIF/RTSP，无法自动发现或播放。")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Windows 共享打印机与 SMB 库评估")
                                .font(MDType.bodyStrong)
                                .foregroundStyle(Color.md3OnSurface)
                            Text("SMB 共享枚举已保留 MS-SRVS 共享类型（磁盘/打印队列/IPC）：打印页对 445 开放主机按 Guest 空密码→匿名枚举，筛出 Printer 打印队列列出。iOS 系统打印面板不能直接向 SMB 队列出纸，因此只展示并提示改用 AirPrint 队列。SMB 替代库对比后继续使用 libsmb2（AMSMB2 封装），不换纯 Swift SMB2-only 实现；详见 docs/5.3.3-research.md。")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("SMB 免密与 RDP 旧版 CredSSP")
                                .font(MDType.bodyStrong)
                                .foregroundStyle(Color.md3OnSurface)
                            Text("点电脑先试 Guest 空密码、再试匿名，免密连接最高用 SMB 3.0.2 且不签名；需要账号才展开表单。RDP 服务器 CredSSP 低于 v5 时先确认，仅本次允许连接。")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("SMB 大文件流式下载（5.3.4）")
                                .font(MDType.bodyStrong)
                                .foregroundStyle(Color.md3OnSurface)
                            Text("单文件下载改用 AMSMB2 的 contents(atPath:offset:fetchedData:) 分块流式读，落盘到 Application Support 的 .part，不把 929MB 这类大文件整块放进内存；进度条显示百分比、已下载/总大小与断点续传标记。取消或失败会保留 .part，下次点同一文件按大小和修改时间校验后从断点继续；传输阶段把单个 SMB 请求超时从 10 秒放宽到 120 秒，完成后原子移入 Documents。后台用 beginBackgroundTask 争取系统宽限期并暂停自动锁屏；宽限期用完会暂停并保留断点，回到前台重新点下载继续（iOS 不允许第三方 SMB socket 长时间后台常驻，不承诺无限后台跑完）。")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    MDSection("开源组件",
                              footer: "各组件协议不同；完整声明与许可文本见仓库 THIRD_PARTY_NOTICES.md。点按组件打开项目主页。") {
                        ForEach(Array(Self.components.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { MDDivider() }
                            componentRow(item)
                        }
                    }

                    MDSection("调研与参考",
                              footer: "名称与许可证可点击跳转；仅作调研结论或思路参考，未复制代码，也未作为依赖引入。") {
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
