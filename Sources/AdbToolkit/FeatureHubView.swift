import SwiftUI

/// 独立功能入口。各功能沿用自己的页面和 Store，主机记录也因此保持原有存储位置。
/// 入口只触发原有 sheet / fullScreenCover 呈现，不用 NavigationLink 推送：
/// 这些页面自带 NavigationStack 和「关闭」按钮（dismiss），推送后关闭会失效，
/// SSH / 远程桌面原本还是全屏呈现。
struct FeatureHubView: View {
    @ObservedObject var adb: AdbModel
    let openADB: () -> Void
    let openCast: () -> Void
    let openRemote: (RemoteProtocolKind) -> Void

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("功能中心")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("选择一个独立工具，主机记录会在各页面自动保留")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            LazyVGrid(columns: columns, spacing: 12) {
                feature("SSH", "终端与主机", "terminal") { adb.showSSH = true }
                feature("VNC", "远程桌面", "display") { openRemote(.vnc) }
                feature("RDP", "Windows 桌面", "desktopcomputer") { openRemote(.rdp) }
                feature("SMB", "局域网共享", "externaldrive.connected.to.line.below") { adb.showSmb = true }
                feature("投屏", "DLNA / 网络媒体", "rectangle.on.rectangle", action: openCast)
                feature("本机文件", "下载与分享", "folder") { adb.showLocalFiles = true }
                feature("ADB 设备", "配对与设备控制", "iphone.gen3", action: openADB)
                feature("局域网扫描", "发现网络主机", "wifi") { adb.showLANScanner = true }
                feature("打印", "网络打印机", "printer") { adb.showPrint = true }
                feature("摄像头", "RTSP / ONVIF", "video") { adb.showCameras = true }
                feature("Home Assistant", "家庭自动化", "house") { adb.showHomeAssistant = true }
                feature("种子下载", "磁力与 torrent", "arrow.down.circle") { adb.showTorrents = true }
            }
        }
    }

    private func feature(_ title: String, _ subtitle: String,
                         _ symbol: String, action: @escaping () -> Void) -> some View {
        let cardShape = RoundedRectangle(cornerRadius: 18, style: .continuous)

        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 42, height: 42)
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 13, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 13, style: .continuous)
                            .stroke(Color.white.opacity(0.34), lineWidth: 0.7)
                    }
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 14)
            .frame(minHeight: 64)
            .background {
                ZStack {
                    cardShape.fill(.ultraThinMaterial)
                    cardShape.fill(
                        LinearGradient(
                            colors: [Color.white.opacity(0.18), Color.white.opacity(0.04)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                }
            }
            .overlay {
                cardShape.stroke(
                    LinearGradient(
                        colors: [Color.white.opacity(0.58), Color.white.opacity(0.12)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 0.8
                )
            }
            .shadow(color: .black.opacity(0.1), radius: 12, y: 6)
        }
        .buttonStyle(.plain)
        .contentShape(cardShape)
    }
}
