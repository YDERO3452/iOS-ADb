import SwiftUI

/// 关于页：版本、开源组件与许可。开源发布需要在这里能看到三方声明。
struct AboutView: View {
    @ObservedObject var adb: AdbModel
    @Environment(\.dismiss) private var dismiss
    @State private var confirmClear = false
    @State private var clearResult: String?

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

                    MDSection("开源组件", footer: "各组件协议不同，完整文本见仓库 THIRD_PARTY_NOTICES.md。") {
                        component("iadb-ios", source: "h33h/iadb-ios",
                                  use: "ADB 传输、配对、shell、文件传输",
                                  note: "本地补丁：版本位修正、CRC 校验")
                        MDDivider()
                        component("UPnPCast", source: "CreatureSurvive/UPnPCast",
                                  use: "设备描述、SOAP、DIDL、AVTransport",
                                  note: nil)
                        MDDivider()
                        component("FlyingFox", source: "swhitty/FlyingFox",
                                  use: "局域网 HTTP 文件服务（Range / 206）",
                                  note: nil)
                        MDDivider()
                        component("AMSMB2", source: "amosavian/AMSMB2",
                                  use: "SMB2/3 局域网文件访问（封装 libsmb2）",
                                  note: "libsmb2 为 LGPL-2.1+；版本锁定 4.0.3", license: "MIT")
                        MDDivider()
                        component("Citadel", source: "orlandos-nl/Citadel",
                                  use: "SSH 连接、认证、OpenSSH 私钥解析与 PTY",
                                  note: "底层 NIOSSH 来自 Wellz26 fork；锁定 Citadel 0.12.1", license: "MIT")
                        MDDivider()
                        component("SwiftNIO SSH / NIO / Crypto",
                                  source: "Wellz26/swift-nio-ssh · apple/swift-nio · apple/swift-crypto",
                                  use: "SSH 传输协议、事件循环与密码学",
                                  note: "锁定 0.3.8 / 2.106.1 / 3.15.1", license: "Apache 2.0")
                        MDDivider()
                        component("RoyalVNCKit", source: "royalapplications/royalvnc",
                                  use: "VNC/RFB 协议、编码、认证与剪贴板",
                                  note: "MIT；仓库已归档，vendored（commit 090b96ed）", license: "MIT")
                        MDDivider()
                        component("RDPKit", source: "steelbrain/RDPKit",
                                  use: "RDP 协议、CredSSP/NLA、图形解码与剪贴板",
                                  note: "锁定 0.10.0；SwiftNIO SSL / Certificates / ASN1 传递依赖", license: "MIT")
                        MDDivider()
                        component("scrcpy-mobile", source: "wsvn53/scrcpy-mobile",
                                  use: "实时镜像运行时、ADB 与 SDL 集成", note: nil, license: "MIT")
                        MDDivider()
                        component("scrcpy", source: "Genymobile/scrcpy",
                                  use: "设备端 server 与镜像核心", note: nil, license: "Apache 2.0")
                        MDDivider()
                        component("SDL3", source: "libsdl-org/SDL",
                                  use: "镜像窗口、触摸与事件", note: nil, license: "zlib")
                        MDDivider()
                        component("FFmpeg", source: "FFmpeg/FFmpeg",
                                  use: "视频流解析与 VideoToolbox 硬解",
                                  note: "静态链接，LGPL 2.1+ 条款见声明文件", license: "LGPL 2.1+")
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

    private func component(_ name: String, source: String, use: String, note: String?, license: String = "MIT") -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(name)
                    .font(MDType.bodyStrong)
                    .foregroundStyle(Color.md3OnSurface)
                Text(license)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3Primary)
            }
            Text(source)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color.md3OnSurfaceVariant)
            Text(use)
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
            if let note {
                Text(note)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
