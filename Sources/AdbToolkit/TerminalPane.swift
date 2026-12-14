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

    /// 命令行里已经敲了多少字符。stty 只在空行时发，绝不插进用户正在输入的命令。
    private var lineLength = 0
    private var desiredSize: (cols: Int, rows: Int)?
    private var sentSize: (cols: Int, rows: Int)?
    /// 写队列：保证合并后的包按顺序落地；不用 Task 链，避免每个按键都留一个任务节点
    private var writeQueue: [Data] = []
    private var writePumpRunning = false
    private var writePumpToken = 0
    /// 会话代号：换设备时旧读循环的收尾不能动到新会话
    private var sessionID = 0

    /// 键盘输入先攒 10ms 再发，一次按键不再单独占一个 ADB 包
    private var pendingInput = Data()
    private var inputFlush: DispatchWorkItem?
    /// 设备回显同样攒一帧再喂给终端，避免每个字节触发一次重绘
    private var pendingOutput = Data()
    private var outputFlush: DispatchWorkItem?

    func attach(_ view: SwiftTerm.TerminalView) {
        terminal = view
        view.terminalDelegate = self
    }

    /// destination 用裸 `shell:`：这个模式下设备端给的是一份持续 shell，
    /// 不是每条命令 exec 一次，`cd`、`export` 这类状态能留住。
    func open(client: ADBClient, host: String) {
        // 换设备或断线后重连：旧流、旧读循环必须先清掉，否则会一直复用一个死流
        if readTask != nil || stream != nil { disconnect() }
        guard readTask == nil else { return }
        sessionID += 1
        let id = sessionID
        status = "正在打开 shell…"
        readTask = Task { [weak self] in
            guard let self else { return }
            do {
                let stream = try await client.openStream(destination: "shell:")
                guard self.sessionID == id else {
                    try? await stream.close()
                    return
                }
                self.stream = stream
                self.isConnected = true
                self.status = "shell@\(host)"
                // 重连时视图尺寸没变，SwiftTerm 不会再发 sizeChanged；
                // 用上次记下的行列补一次 stty，别让新 PTY 停在 80x24
                if self.lastCols > 0, self.lastRows > 0, self.desiredSize == nil {
                    self.desiredSize = (self.lastCols, self.lastRows)
                }
                self.applyDesiredSizeIfIdle()

                while !Task.isCancelled {
                    let message = try await stream.readMessage()
                    switch message.commandType {
                    case .write:
                        try await stream.sendReady()
                        await MainActor.run {
                            guard self.sessionID == id else { return }
                            self.enqueueOutput(message.data)
                        }
                    case .close:
                        await MainActor.run {
                            guard self.sessionID == id else { return }
                            self.clearPendingWork()
                            self.isConnected = false
                            self.status = "会话已关闭 · 点“重连”"
                            self.readTask = nil
                        }
                        return
                    default:
                        continue
                    }
                }
            } catch {
                await MainActor.run {
                    guard self.sessionID == id else { return }
                    self.clearPendingWork()
                    self.isConnected = false
                    self.status = "连接断开 · 点“重连”"
                    self.readTask = nil
                    self.terminal?.feed(text: "\r\n[已断开] \(error.localizedDescription)\r\n")
                }
            }
        }
    }

    func send(bytes: ArraySlice<UInt8>) {
        guard isConnected, stream != nil, !bytes.isEmpty else { return }
        updateLineState(bytes)
        pendingInput.append(contentsOf: bytes)

        // 回车、Tab、Ctrl-C、退格这类要立刻到位，不等批处理
        let resetsLine = bytes.contains { b in
            b == 0x0D || b == 0x0A || b == 0x03 || b == 0x15
        }
        let immediate = resetsLine || bytes.contains { b in
            b == 0x09 || b == 0x04 || b == 0x1B || b == 0x7F
        }
        if immediate || pendingInput.count >= 256 {
            flushInput()
        } else {
            scheduleInputFlush()
        }
        if resetsLine { applyDesiredSizeIfIdle() }
    }

    func send(text: String) {
        guard isConnected else { return }
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return }
        updateLineState(bytes[...])

        // 超过 256KB 必须分片：ADB 单包上限 1MB，整段粘进去会被设备拒掉甚至断流
        let chunkSize = 256 * 1024
        var index = 0
        while index < bytes.count {
            let end = min(index + chunkSize, bytes.count)
            pendingInput.append(contentsOf: bytes[index..<end])
            flushInput()
            index = end
        }
        if lineLength == 0 { applyDesiredSizeIfIdle() }
    }

    private func scheduleInputFlush() {
        guard inputFlush == nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.flushInput() }
        inputFlush = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.010, execute: item)
    }

    private func flushInput() {
        inputFlush?.cancel()
        inputFlush = nil
        guard isConnected, let stream, !pendingInput.isEmpty else { return }
        let data = pendingInput
        pendingInput.removeAll(keepingCapacity: true)
        // 串成一条链按序写：粘贴分片、stty、普通按键都不会互相插队
        writeQueue.append(data)
        startWritePump()
    }

    private func startWritePump() {
        guard !writePumpRunning else { return }
        writePumpRunning = true
        writePumpToken += 1
        let token = writePumpToken
        let id = sessionID
        Task { [weak self] in
            await self?.drainWrites(sessionID: id, token: token)
        }
    }

    private func drainWrites(sessionID id: Int, token: Int) async {
        // 旧会话的泵退出时不能把新会话的泵标记一起清掉
        defer {
            if writePumpToken == token { writePumpRunning = false }
        }
        while sessionID == id, isConnected, let activeStream = stream, !writeQueue.isEmpty {
            let data = writeQueue.removeFirst()
            do {
                try await activeStream.write(data)
            } catch {
                // 半死连接上继续吞按键只会让用户以为输入没生效；直接转入断开状态
                guard sessionID == id else { return }
                terminal?.feed(text: "\r\n[写入失败] \(error.localizedDescription)\r\n")
                disconnect()
                status = "连接断开 · 点“重连”"
                return
            }
        }
    }

    /// 记录命令行的字符数，只为了判断「当前是不是空行」
    private func updateLineState(_ bytes: ArraySlice<UInt8>) {
        for b in bytes {
            switch b {
            case 0x0D, 0x0A, 0x03, 0x15:
                lineLength = 0
            case 0x7F, 0x08:
                lineLength = max(0, lineLength - 1)
            default:
                if b >= 0x20 { lineLength += 1 }
            }
        }
    }

    /// 键盘弹出/旋转会触发 sizeChanged；空行才发 stty，有输入就等这一行提交后再发
    private func applyDesiredSizeIfIdle() {
        guard isConnected, lineLength == 0, pendingInput.isEmpty,
              let size = desiredSize else { return }
        if let sentSize, sentSize == size {
            desiredSize = nil
            return
        }
        sentSize = size
        desiredSize = nil
        pendingInput.append(contentsOf: Array("stty rows \(size.rows) cols \(size.cols) 2>/dev/null\n".utf8))
        flushInput()
    }

    /// 会话终止时把输入/输出缓冲、写链、行状态一起清干净
    private func clearPendingWork() {
        inputFlush?.cancel()
        inputFlush = nil
        outputFlush?.cancel()
        outputFlush = nil
        pendingInput.removeAll()
        pendingOutput.removeAll()
        writeQueue.removeAll()
        writePumpToken += 1
        writePumpRunning = false
        lineLength = 0
        sentSize = nil
        stream = nil
    }

    private func enqueueOutput(_ data: Data) {
        guard !data.isEmpty else { return }
        pendingOutput.append(data)
        if pendingOutput.count >= 16_384 {
            flushOutput()
            return
        }
        guard outputFlush == nil else { return }
        let item = DispatchWorkItem { [weak self] in self?.flushOutput() }
        outputFlush = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.008, execute: item)
    }

    private func flushOutput() {
        outputFlush?.cancel()
        outputFlush = nil
        guard !pendingOutput.isEmpty else { return }
        let data = pendingOutput
        pendingOutput.removeAll(keepingCapacity: true)
        terminal?.feed(byteArray: Array(data)[...])
    }

    func clearScreen() {
        flushOutput()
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
        sessionID += 1
        // 主动断开时还没发出去的按键没有意义，直接丢弃，避免写到已关闭的流上
        inputFlush?.cancel()
        inputFlush = nil
        pendingInput.removeAll()
        flushOutput()
        readTask?.cancel()
        readTask = nil
        let closing = stream
        stream = nil
        writeQueue.removeAll()
        writePumpToken += 1
        writePumpRunning = false
        lineLength = 0
        sentSize = nil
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
        desiredSize = (newCols, newRows)
        applyDesiredSizeIfIdle()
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
