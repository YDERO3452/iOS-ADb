import SwiftUI

/// 终端页：SwiftTerm 渲染的真 shell。
/// 打开一条持续 shell 流，`cd`、`export` 这类状态能留住；ANSI 颜色、光标、清屏
/// 都由 SwiftTerm 处理，不是把输出按行贴到 Text 上。
struct TerminalView: View {
    @ObservedObject var adb: AdbModel

    @StateObject private var session = TerminalSession()

    var body: some View {
        VStack(spacing: 0) {
            sessionHeader
            TerminalPane(session: session)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 8)
            keyDock
        }
        .background(TerminalPalette.background.ignoresSafeArea(edges: .bottom))
        .environment(\.colorScheme, .dark)
        .onAppear { connectIfPossible() }
        .onChange(of: adb.connectedHost) { _, host in
            if host == nil {
                session.disconnect()
            } else {
                connectIfPossible()
            }
        }
        .onDisappear { session.disconnect() }
    }

    private var sessionHeader: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(session.isConnected ? TerminalPalette.connected : TerminalPalette.dim)
                        .frame(width: 7, height: 7)
                    Text("ADB · PTY")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                }
                Text(session.status)
                    .font(AppType.mono)
                    .foregroundStyle(TerminalPalette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 0)
            HStack(spacing: 0) {
                Menu {
                    ForEach(AdbModel.quickCommands, id: \.command) { item in
                        Button(item.label) { session.send(text: item.command + "\n") }
                    }
                } label: {
                    Label("命令", systemImage: "bolt.fill")
                        .font(AppType.bodyStrong)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                }
                .accessibilityLabel("常用命令")
                AppIconAction("doc.on.clipboard", "粘贴", tint: TerminalPalette.ink) { session.paste() }
                AppIconAction("keyboard", "键盘", tint: TerminalPalette.ink) { session.focus() }
            }
            .tint(TerminalPalette.ink)
            .disabled(!session.isConnected)
            .opacity(session.isConnected ? 1 : AppInteraction.disabledContent)
            .appGlassSurface(cornerRadius: 22, style: .interactive)
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .padding(.vertical, 6)
    }

    private var keyDock: some View {
        HStack(spacing: 0) {
            TerminalKeyBar(isConnected: session.isConnected, embedded: true) { sequence in
                session.send(text: sequence)
            }
            Divider().frame(height: 22)
            AppTextAction("清屏", tint: TerminalPalette.ink) { session.clearScreen() }
            if session.isConnected {
                AppTextAction("断开", tint: .appError) { session.disconnect() }
            } else if adb.connectedHost != nil {
                AppTextAction("重连", tint: TerminalPalette.connected) { connectIfPossible() }
            }
        }
        .padding(4)
        .appGlassSurface(cornerRadius: AppShape.extraLarge, style: .interactive)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func connectIfPossible() {
        guard let client = adb.client, let host = adb.connectedHost else { return }
        session.open(client: client, host: host)
    }
}
