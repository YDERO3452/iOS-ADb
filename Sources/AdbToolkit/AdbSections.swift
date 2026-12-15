import ADBKit
import Foundation
import SwiftUI
import UIKit

enum PendingAppAction: Identifiable {
    case suspend(String)
    case clearCache(String)
    case clearData(String)
    case uninstall(String)
    case uninstallBatch([String])

    var id: String {
        switch self {
        case .suspend(let package): return "suspend-\(package)"
        case .clearCache(let package): return "cache-\(package)"
        case .clearData(let package): return "data-\(package)"
        case .uninstall(let package): return "uninstall-\(package)"
        case .uninstallBatch(let packages): return "batch-\(packages.sorted().joined(separator: ","))"
        }
    }

    var title: String {
        switch self {
        case .suspend: return "挂起应用"
        case .clearCache: return "清除缓存"
        case .clearData: return "清除数据"
        case .uninstall, .uninstallBatch: return "卸载应用"
        }
    }

    var message: String {
        switch self {
        case .suspend(let package):
            return "挂起 \(package) 后它会从桌面隐藏、不能启动，数据保留。\n恢复需要设备仍能连上 ADB。"
        case .clearCache(let package):
            return "只清理 \(package) 的缓存文件，保留登录状态与应用数据。\n设备不支持 --cache-only 时会提示，不会自动清除全部数据。"
        case .clearData(let package):
            return "清除 \(package) 的全部应用数据，包括登录状态、设置与本地文件；此操作不可恢复。"
        case .uninstall(let package):
            return "卸载 \(package) 会删除该应用及其数据；系统应用或受管应用可能失败。"
        case .uninstallBatch(let packages):
            let preview = packages.sorted().prefix(10).joined(separator: "\n")
            let more = packages.count > 10 ? "\n…另有 \(packages.count - 10) 个" : ""
            return "将卸载以下 \(packages.count) 个应用：\n\(preview)\(more)\n\n会删除应用及数据，不可恢复。"
        }
    }

    var confirmTitle: String {
        switch self {
        case .suspend: return "挂起"
        case .clearCache: return "清除缓存"
        case .clearData: return "清除数据"
        case .uninstall, .uninstallBatch: return "卸载"
        }
    }

    var destructive: Bool {
        switch self {
        case .suspend, .clearCache, .clearData, .uninstall, .uninstallBatch:
            return true
        }
    }
}

enum TerminalPageMode: String, CaseIterable, Identifiable {
    case shell
    case command

    var id: String { rawValue }
    var title: String {
        switch self {
        case .shell: return "交互 Shell"
        case .command: return "命令"
        }
    }
}

struct AdbPairingSheet: View {
    @ObservedObject var adb: AdbModel
    @Binding var showQRPairing: Bool
    @State private var pairHost = ""
    @State private var pairPort = ""
    @State private var pairCode = ""

    var body: some View {

        VStack(spacing: 0) {
            HStack {
                Text("配对设备")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.md3OnSurface)
                Spacer()
                MDIconAction("xmark", "关闭") { adb.showPairing = false }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    MDSection(footer: "手机：开发者选项 › 无线调试 › 使用二维码配对设备，扫这个码。") {
                        Button {
                            // 二维码 sheet 与配对 sheet 平级，都挂在 AdbView 根上。
                            // 注意不能在同一帧里"关配对 + 开二维码"：UIKit 正在 dismiss 时收到
                            // present 请求会直接吞掉，表现就是点一下配对页闪一下又回来。
                            // 先关，等 dismiss 动画走完再弹。
                            adb.showPairing = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                showQRPairing = true
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "qrcode")
                                    .font(.system(size: 16))
                                    .foregroundStyle(Color.md3Primary)
                                    .frame(width: 24)
                                Text("二维码配对")
                                    .font(MDType.body)
                                    .foregroundStyle(Color.md3OnSurface)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScaleStyle())
                    }

                    let candidates = adb.discovered.filter { $0.pairingPort != nil }
                    if !candidates.isEmpty {
                        MDSection("广播里发现") {
                            ForEach(Array(candidates.enumerated()), id: \.element.id) { index, device in
                                if index > 0 { MDDivider() }
                                Button {
                                    pairHost = device.host
                                    pairPort = String(device.pairingPort ?? 0)
                                } label: {
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(device.name)
                                                .font(MDType.body)
                                                .foregroundStyle(Color.md3OnSurface)
                                            Text(verbatim: device.pairingPort.map { "\(device.host):\($0)" } ?? device.host)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                        }
                                        Spacer(minLength: 8)
                                        if pairHost == device.host,
                                           pairPort == String(device.pairingPort ?? 0) {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(Color.md3Primary)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(PressScaleStyle())
                            }
                        }
                    }

                    MDSection("手动配对", footer: "电视上打开无线调试后会显示配对端口和 6 位配对码。") {
                        mdField("设备 IP", text: $pairHost, keyboard: .numbersAndPunctuation)
                        MDDivider()
                        mdField("配对端口", text: $pairPort, keyboard: .numberPad)
                        MDDivider()
                        mdField("配对码", text: $pairCode, keyboard: .numberPad)
                    }

                    MDButton(title: adb.busy ? "配对中…" : "开始配对",
                             symbol: "link",
                             style: .filled) {
                        guard let port = UInt16(pairPort), port > 0 else {
                            adb.append("配对端口填错了：应该是电视上显示的 5 位数字")
                            return
                        }
                        Task { await adb.pair(host: pairHost, port: port, code: pairCode) }
                    }
                    .disabled(adb.busy || pairHost.isEmpty || pairCode.isEmpty || UInt16(pairPort) == nil)

                    if let notice = adb.pairingNotice {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: notice.hasPrefix("已配对")
                                  ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .font(.system(size: 14))
                                .foregroundStyle(notice.hasPrefix("已配对") ? Color.md3Primary : Color.md3Error)
                            Text(notice)
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurface)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(notice.hasPrefix("已配对")
                                      ? Color.md3PrimaryContainer : Color.md3Error.opacity(0.08))
                        }
                    }

                    AdbHistoryList(adb: adb, autoReconnect: $adb.autoReconnect) { record in
                        adb.showPairing = false
                        var host = record.host
                        var port = record.port
                        if let live = adb.discovered.first(where: { $0.host == record.host }) {
                            port = live.port
                        } else if let mdns = record.mdnsName, !mdns.isEmpty,
                                  let live = adb.discovered.first(where: { $0.name == mdns }) {
                            host = live.host
                            port = live.port
                        } else if let serial = record.serial, !serial.isEmpty,
                                  let live = adb.discovered.first(where: { $0.name == serial }) {
                            host = live.host
                            port = live.port
                        }
                        Task { await adb.connect(host: host, port: port) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .presentationDetents([.large])
    }

    private func mdField(_ label: String, text: Binding<String>,
                         keyboard: UIKeyboardType = .default) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(MDType.body)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 96, alignment: .leading)
            TextField("", text: text)
                .font(MDType.body)
                .foregroundStyle(Color.md3OnSurface)
                .keyboardType(keyboard)
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

}

// MARK: - 通用提示

/// 带标题的一次性提示，替代原来标题写死「相册」的共用弹窗。
/// 需要给用户一个直接处理入口时（例如清除旧配对并重新配对），填 primaryAction。
struct AppNotice: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var primaryActionTitle: String? = nil
    var primaryAction: (() -> Void)? = nil
}

// MARK: - 分页定义

enum AdbPage: String, CaseIterable, Identifiable {
    case info, apps, files, logs, remote, terminal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .info: return "信息"
        case .apps: return "应用"
        case .files: return "文件"
        case .logs: return "日志"
        case .remote: return "遥控"
        case .terminal: return "终端"
        }
    }

    var symbol: String {
        switch self {
        case .info: return "info.circle"
        case .apps: return "square.grid.2x2"
        case .files: return "folder"
        case .logs: return "doc.text"
        case .remote: return "circle.grid.cross"
        case .terminal: return "chevron.left.forwardslash.chevron.right"
        }
    }
}


/// 系统分享面板包装：下载完成后让用户决定文件去向
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
