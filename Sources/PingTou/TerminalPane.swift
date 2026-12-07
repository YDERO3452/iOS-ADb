import SwiftUI
import UIKit
import SwiftTerm
import ADBKit

/// 一条真正的 adb shell 会话：打开 raw shell 流，设备输出原样喂给 SwiftTerm，
/// 键盘输入原样写回。终端渲染、光标、ANSI 颜色全部交给 SwiftTerm，不再自己画。
@MainActor
final class TerminalSession: NSObject, ObservableObject {
    @Published private(set) var isConnected = false
    @Published private(set) var status = "未连接"

    private var stream: ADBStream?
    private var readTask: Task<Void, Never>?
    weak var terminal: SwiftTerm.TerminalView?
    private var lastCols = 0
    private var lastRows = 0

    func attach(_ view: SwiftTerm.TerminalView) {
        terminal = view
        view.terminalDelegate = self
    }

    /// destination 用裸 `shell:`：这个模式下设备端给的是一份持续 shell，
    /// 不是每条命令 exec 一次，`cd`、`export` 这类状态能留住。
    func open(client: ADBClient, host: String) {
        guard readTask == nil else { return }
        status = "正在打开 shell…"
        readTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = try await client.openStream(destination: "shell:")
                self.stream = stream
                self.isConnected = true
                self.status = "shell@\(host)"

                while !Task.isCancelled {
                    let message = try await stream.readMessage()
                    switch message.commandType {
                    case .write:
                        try await stream.sendReady()
                        let bytes = Array(message.data)
                        await MainActor.run {
                            self.terminal?.feed(byteArray: bytes[...])
                        }
                    case .close:
                        await MainActor.run {
                            self.isConnected = false
                            self.status = "会话已关闭"
                            self.readTask = nil
                        }
                        return
                    default:
                        continue
                    }
                }
            } catch {
                await MainActor.run {
                    self.isConnected = false
                    self.status = "连接断开"
                    self.readTask = nil
                    self.terminal?.feed(text: "\r\n[已断开] \(error.localizedDescription)\r\n")
                }
            }
        }
    }

    func send(bytes: ArraySlice<UInt8>) {
        guard let stream, !bytes.isEmpty else { return }
        Task { try? await stream.write(Data(bytes)) }
    }

    func send(text: String) {
        send(bytes: Array(text.utf8)[...])
    }

    func clearScreen() {
        terminal?.feed(text: "\u{1B}[2J\u{1B}[H")
    }

    func focus() {
        terminal?.becomeFirstResponder()
    }

    /// 1.2.0 没有 clipboardRead，粘贴自己取剪贴板塞进流里
    func paste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        send(text: text)
    }

    func disconnect() {
        readTask?.cancel()
        readTask = nil
        let closing = stream
        stream = nil
        isConnected = false
        status = "已断开"
        Task { try? await closing?.close() }
    }
}

extension TerminalSession: SwiftTerm.TerminalViewDelegate {
    /// 设备端 PTY 默认 80x24，跟视图算出来的行列对不上，top/vim 会折行。
    /// 尺寸一变就把 stty 发过去，只在真的变了才发，避免刷屏。
    func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0 else { return }
        guard newCols != lastCols || newRows != lastRows else { return }
        lastCols = newCols
        lastRows = newRows
        guard isConnected else { return }
        send(text: "stty rows \(newRows) cols \(newCols) 2>/dev/null\n")
    }

    func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {
        status = title
    }

    func hostCurrentDirectoryUpdate(source: SwiftTerm.TerminalView, directory: String?) {}

    func send(source: SwiftTerm.TerminalView, data: ArraySlice<UInt8>) {
        send(bytes: data)
    }

    func scrolled(source: SwiftTerm.TerminalView, position: Double) {}

    func requestOpenLink(source: SwiftTerm.TerminalView, link: String, params: [String: String]) {}

    func bell(source: SwiftTerm.TerminalView) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func clipboardCopy(source: SwiftTerm.TerminalView, content: Data) {
        UIPasteboard.general.string = String(data: content, encoding: .utf8)
    }

    func iTermContent(source: SwiftTerm.TerminalView, content: ArraySlice<UInt8>) {}

    func rangeChanged(source: SwiftTerm.TerminalView, startY: Int, endY: Int) {}
}

/// SwiftTerm 的 UIKit 视图包成 SwiftUI
struct TerminalPane: UIViewRepresentable {
    let session: TerminalSession

    func makeUIView(context: Context) -> SwiftTerm.TerminalView {
        let view = SwiftTerm.TerminalView(
            frame: .zero,
            font: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        )
        view.nativeBackgroundColor = UIColor(red: 0.035, green: 0.037, blue: 0.043, alpha: 1)
        view.nativeForegroundColor = UIColor(white: 0.86, alpha: 1)
        session.attach(view)
        DispatchQueue.main.async { view.becomeFirstResponder() }
        return view
    }

    func updateUIView(_ uiView: SwiftTerm.TerminalView, context: Context) {}
}
