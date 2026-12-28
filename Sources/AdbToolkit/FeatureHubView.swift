import SwiftUI

struct FeatureHubView: View {
    @ObservedObject var adb: AdbModel
    let openADB: () -> Void
    let openCast: () -> Void
    let openRemote: (RemoteProtocolKind) -> Void

    @State private var selectedGroup: ToolGroup = .remote

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            welcomeCard
            quickActions
            toolGroups
            networkHint
        }
    }

    private var welcomeCard: some View {
        ZStack(alignment: .bottomLeading) {
            LinearGradient(
                colors: [Color(red: 0.07, green: 0.12, blue: 0.27),
                         Color(red: 0.16, green: 0.08, blue: 0.28),
                         Color(red: 0.04, green: 0.19, blue: 0.25)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )

            Circle()
                .fill(.white.opacity(0.08))
                .frame(width: 190, height: 190)
                .blur(radius: 1)
                .offset(x: 205, y: -66)
            Circle()
                .stroke(.white.opacity(0.12), lineWidth: 1)
                .frame(width: 130, height: 130)
                .offset(x: 232, y: -30)

            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Label("ADB TOOLKIT", systemImage: "sparkles")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                        .tracking(1.5)
                        .foregroundStyle(.white.opacity(0.68))
                    Spacer()
                    connectionPill
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("把局域网，变成你的工作台。")
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("连接设备、远程控制、传输文件，一处完成。")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                }
            }
            .padding(20)
        }
        .frame(maxWidth: .infinity, minHeight: 188, alignment: .bottomLeading)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .shadow(color: Color.black.opacity(0.14), radius: 18, y: 8)
    }

    private var connectionPill: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(adb.connectedHost == nil ? .white.opacity(0.52) : Color.green)
                .frame(width: 7, height: 7)
            Text(adb.connectedHost == nil ? "未连接" : "设备在线")
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundStyle(.white.opacity(0.82))
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.white.opacity(0.12), in: Capsule())
    }

    private var quickActions: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("开始工作", eyebrow: "QUICK START")
            HStack(spacing: 12) {
                quickAction("配对 Android", symbol: "link", tint: .blue, action: openADB)
                quickAction("开始投屏", symbol: "rectangle.on.rectangle", tint: .orange, action: openCast)
            }
        }
    }

    private func quickAction(_ title: String, symbol: String, tint: Color,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: symbol)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 36, height: 36)
                    .background(tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.appLabel)
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color.appSecondaryLabel)
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.appCard, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 17, style: .continuous).stroke(Color.appStroke.opacity(0.35), lineWidth: 0.7))
        }
        .buttonStyle(PressScaleStyle())
    }

    private var toolGroups: some View {
        VStack(alignment: .leading, spacing: 14) {
            sectionTitle("所有工具", eyebrow: "WORKSPACE")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ToolGroup.all) { group in
                        Button(group.title) { selectedGroup = group }
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(selectedGroup == group ? .white : Color.appSecondaryLabel)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(selectedGroup == group ? Color.appLabel : Color.appCard,
                                        in: Capsule())
                    }
                }
            }

            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(tools(for: selectedGroup)) { tool in
                    toolCard(tool)
                }
            }
        }
    }

    private func toolCard(_ tool: Tool) -> some View {
        Button(action: tool.action) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: tool.symbol)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(tool.tint)
                        .frame(width: 38, height: 38)
                        .background(tool.tint.opacity(0.13), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.appStroke)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(tool.title)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.appLabel)
                    Text(tool.subtitle)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(2)
                }
            }
            .padding(15)
            .frame(maxWidth: .infinity, minHeight: 126, alignment: .topLeading)
            .background(Color.appCard, in: RoundedRectangle(cornerRadius: 19, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 19, style: .continuous).stroke(Color.appStroke.opacity(0.32), lineWidth: 0.7))
        }
        .buttonStyle(PressScaleStyle())
    }

    private var networkHint: some View {
        Button { adb.showLANScanner = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Color.appAccent)
                    .frame(width: 38, height: 38)
                    .background(Color.appAccentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                VStack(alignment: .leading, spacing: 3) {
                    Text("不知道从哪里开始？")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(Color.appLabel)
                    Text("扫描当前 Wi-Fi，看看附近有哪些设备。")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.appSecondaryLabel)
                }
                Spacer()
                Image(systemName: "arrow.right")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(Color.appAccent)
            }
            .padding(14)
            .background(Color.appAccentSoft.opacity(0.5), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(PressScaleStyle())
    }

    private func sectionTitle(_ title: String, eyebrow: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(eyebrow)
                .font(.system(size: 10, weight: .bold, design: .rounded))
                .tracking(1.4)
                .foregroundStyle(Color.appAccent)
            Text(title)
                .font(.system(size: 22, weight: .bold, design: .rounded))
                .foregroundStyle(Color.appLabel)
        }
    }

    private func tools(for group: ToolGroup) -> [Tool] {
        switch group {
        case .remote:
            return [
                Tool("SSH 终端", "连接远程主机", "terminal", .green) { adb.showSSH = true },
                Tool("VNC 桌面", "远程图形控制", "display.2", .purple) { openRemote(.vnc) },
                Tool("RDP 桌面", "Windows 远程桌面", "desktopcomputer", .indigo) { openRemote(.rdp) },
                Tool("家庭自动化", "Home Assistant", "house", .yellow) { adb.showHomeAssistant = true }
            ]
        case .transfer:
            return [
                Tool("SMB 共享", "访问电脑共享文件夹", "externaldrive.connected.to.line.below", .teal) { adb.showSmb = true },
                Tool("本机文件", "下载与分享", "folder", .mint) { adb.showLocalFiles = true },
                Tool("种子下载", "磁力与 torrent", "arrow.down.circle", .red) { adb.showTorrents = true },
                Tool("打印", "网络打印机", "printer", .brown) { adb.showPrint = true }
            ]
        case .discover:
            return [
                Tool("局域网扫描", "发现设备与服务", "dot.radiowaves.left.and.right", .cyan) { adb.showLANScanner = true },
                Tool("摄像头", "RTSP / ONVIF", "video", .pink) { adb.showCameras = true },
                Tool("投屏", "电视与网络媒体", "rectangle.on.rectangle", .orange) { openCast() }
            ]
        }
    }
}

private struct Tool: Identifiable {
    let title: String
    let subtitle: String
    let symbol: String
    let tint: Color
    let action: () -> Void

    var id: String { title }

    init(_ title: String, _ subtitle: String, _ symbol: String, _ tint: Color, action: @escaping () -> Void) {
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.tint = tint
        self.action = action
    }
}

private enum ToolGroup: String, CaseIterable, Identifiable {
    case remote
    case transfer
    case discover

    static let all: [ToolGroup] = [.remote, .transfer, .discover]
    var id: String { rawValue }
    var title: String {
        switch self {
        case .remote: return "远程控制"
        case .transfer: return "文件与媒体"
        case .discover: return "发现与连接"
        }
    }
}
