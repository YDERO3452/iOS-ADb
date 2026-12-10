import SwiftUI
import UIKit
import SwiftTerm

/// 终端页：SwiftTerm 渲染的真 shell。
/// 打开一条持续 shell 流，`cd`、`export` 这类状态能留住；ANSI 颜色、光标、清屏
/// 都由 SwiftTerm 处理，不是把输出按行贴到 Text 上。
struct TerminalView: View {
    @ObservedObject var adb: AdbModel

    @StateObject private var session = TerminalSession()
    @State private var showQuick = false

    private let bg = Color(red: 0.035, green: 0.037, blue: 0.043)
    private let ink = Color(white: 0.86)
    private let dim = Color(white: 0.5)

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Circle()
                    .fill(session.isConnected ? Color(red: 0.45, green: 0.85, blue: 0.55) : dim)
                    .frame(width: 6, height: 6)
                Text(session.status)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(dim)
                    .lineLimit(1)
                Spacer(minLength: 8)
                tool(showQuick ? "隐藏命令" : "常用命令") { showQuick.toggle() }
                tool("清空") { session.clearScreen() }
                tool("粘贴") { session.paste() }
                tool("键盘") { session.focus() }
                if session.isConnected {
                    tool("断开") { session.disconnect() }
                } else if adb.connectedHost != nil {
                    tool("重连") { connectIfPossible() }
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(bg)

            if showQuick {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(AdbModel.quickCommands, id: \.command) { item in
                            Button {
                                session.send(text: item.command + "\n")
                            } label: {
                                Text(item.label)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(ink)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(Color.white.opacity(0.08)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                }
                .frame(height: 40)
                .background(bg)
            }

            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)

            TerminalPane(session: session)

            Rectangle().fill(Color.white.opacity(0.08)).frame(height: 1)

            HStack(spacing: 8) {
                Text(adb.connectedHost.map { "adb shell @ \($0)" } ?? "先在上面连接一台设备")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(dim)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    session.send(text: "\u{03}")   // Ctrl-C
                } label: {
                    Text("Ctrl-C")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(ink)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.white.opacity(0.08)))
                }
                .buttonStyle(.plain)
                .disabled(!session.isConnected)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(bg)
        }
        .background(bg)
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

    private func tool(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(dim)
        }
        .buttonStyle(.plain)
    }

    private func connectIfPossible() {
        guard let client = adb.client, let host = adb.connectedHost else { return }
        session.open(client: client, host: host)
    }
}
