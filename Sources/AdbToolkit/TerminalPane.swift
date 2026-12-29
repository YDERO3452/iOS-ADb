import SwiftUI
import UIKit
@preconcurrency import SwiftTerm
import ADBKit

/// SwiftTerm 终端面板认的会话接口：ADB shell 与 SSH shell 共用同一套渲染/输入管线。
@MainActor
protocol TerminalPaneSession: AnyObject {
    func attach(_ view: SwiftTerm.TerminalView)
}

/// 终端页暗色配色，ADB 与 SSH 终端共用，避免两处色值漂移。
enum TerminalPalette {
    static let background = Color(red: 0.035, green: 0.037, blue: 0.043)
    static let ink = Color(white: 0.86)
    static let dim = Color(white: 0.5)
    static let separator = Color.white.opacity(0.08)
    static let keyFill = Color.white.opacity(0.08)
    static let connected = Color(red: 0.45, green: 0.85, blue: 0.55)
}

/// 底部常用控制键条：ADB shell 与 SSH 终端共用。
struct TerminalKeyBar: View {
    let isConnected: Bool
    var embedded = false
    let onSend: (String) -> Void

    private struct KeyItem: Identifiable {
        let id: String
        let sequence: String
    }

    private let keys: [KeyItem] = [
        KeyItem(id: "Ctrl-C", sequence: "\u{03}"),
        KeyItem(id: "Ctrl-D", sequence: "\u{04}"),
        KeyItem(id: "Tab", sequence: "\t"),
        KeyItem(id: "Esc", sequence: "\u{1b}"),
        KeyItem(id: "←", sequence: "\u{1b}[D"),
        KeyItem(id: "↑", sequence: "\u{1b}[A"),
        KeyItem(id: "↓", sequence: "\u{1b}[B"),
        KeyItem(id: "→", sequence: "\u{1b}[C"),
    ]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(keys) { key in
                    Button {
                        onSend(key.sequence)
                    } label: {
                        Text(key.id)
                            .font(embedded ? AppType.mono : .system(size: 11, design: .monospaced))
                            .foregroundStyle(TerminalPalette.ink)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(minWidth: embedded ? 40 : nil, minHeight: embedded ? 40 : nil)
                            .background(RoundedRectangle(cornerRadius: embedded ? 20 : 6, style: .continuous)
                                .fill(TerminalPalette.keyFill))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!isConnected)
                    .opacity(isConnected ? 1 : 0.4)
                }
            }
            .padding(.horizontal, embedded ? 4 : 12)
            .padding(.vertical, embedded ? 0 : 6)
        }
        .background(embedded ? Color.clear : TerminalPalette.background)
    }
}

/// 一条真正的 adb shell PTY 会话：设备支持 shell_v2 时走 `shell,v2,pty`，
/// 键盘输入按 shell 协议包分帧，窗口变化发 WINCH 包；老设备回退裸 `shell:` PTY。
/// 设备输出喂给 SwiftTerm，光标、ANSI 颜色和键盘序列都由 SwiftTerm 处理。
@MainActor
final class TerminalSession: NSObject, ObservableObject, TerminalPaneSession {
    @Published private(set) var isConnected = false
    @Published private(set) var status = "未连接"

    private var pty: ADBPtySession?
    private var readTask: Task<Void, Never>?
    weak var terminal: SwiftTerm.TerminalView?
    private var lastCols = 0
    private var lastRows = 0
    private var usesShellV2 = true

    /// 命令行里已经敲了多少字符。只有 raw 回退模式才用 stty 兜底尺寸，空行时才发。
    private var lineLength = 0
    private var desiredSize: (cols: Int, rows: Int)?
    private var sentSize: (cols: Int, rows: Int)?

    private enum Outgoing {
        case bytes(Data)
        case resize(cols: Int, rows: Int)
    }
    /// 写队列：输入和 WINCH 控制包走同一条链，按顺序落地
    private var writeQueue: [Outgoing] = []
    private var writePumpRunning = false
    private var writePumpToken = 0
    /// 会话代号：换设备/断线时旧读循环的收尾不能动到新会话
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
        if lastCols > 0, lastRows > 0 {
            desiredSize = (lastCols, lastRows)
            applyDesiredSizeIfIdle()
        }
    }

    func open(client: ADBClient, host: String) {
        // 换设备或断线后重连：旧流、旧读循环必须先清掉，否则会一直复用一个死流
        if readTask != nil || pty != nil { disconnect() }
        guard readTask == nil else { return }
        sessionID += 1
        let id = sessionID
        let initialCols = lastCols > 0 ? lastCols : 80
        let initialRows = lastRows > 0 ? lastRows : 24
        status = "正在打开 shell…"
        readTask = Task { [weak self] in
            guard let self else { return }
            do {
                let session = try await client.openPtyShell(
                    term: "xterm-256color",
                    cols: initialCols,
                    rows: initialRows
                )
                guard self.sessionID == id else {
                    await session.close()
                    return
                }
                self.pty = session
                self.usesShellV2 = session.usesShellV2
                self.isConnected = true
                self.status = "shell@\(host)"
                let currentSize = (
                    cols: self.lastCols > 0 ? self.lastCols : initialCols,
                    rows: self.lastRows > 0 ? self.lastRows : initialRows
                )
                if session.usesShellV2 {
                    // openPtyShell 已经按初始尺寸发过一次 WINCH；打开期间视图若又变了，补发一次
                    self.sentSize = (initialCols, initialRows)
                    self.desiredSize = currentSize
                    self.applyDesiredSizeIfIdle()
                } else {
                    self.desiredSize = currentSize
                    self.applyDesiredSizeIfIdle()
                }

                while !Task.isCancelled {
                    guard let event = try await session.nextEvent() else {
                        await MainActor.run {
                            guard self.sessionID == id else { return }
                            self.clearPendingWork()
                            self.isConnected = false
                            self.status = "会话已关闭 · 点“重连”"
                            self.readTask = nil
                        }
                        return
                    }
                    switch event {
                    case .stdout(let data), .stderr(let data):
                        await MainActor.run {
                            guard self.sessionID == id else { return }
                            self.enqueueOutput(data)
                        }
                    case .exit(let code):
                        await MainActor.run {
                            guard self.sessionID == id else { return }
                            self.clearPendingWork()
                            self.isConnected = false
                            self.status = "会话已结束（\(code)）· 点“重连”"
                            self.terminal?.feed(text: "\r\n[进程已退出 \(code)]\r\n")
                            self.readTask = nil
                        }
                        await session.close()
                        return
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard self.sessionID == id else { return }
                    self.clearPendingWork()
                    self.isConnected = false
                    self.status = "已断开"
                    self.readTask = nil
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
        guard isConnected, pty != nil, !bytes.isEmpty else { return }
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
        guard isConnected, pty != nil, !pendingInput.isEmpty else { return }
        let data = pendingInput
        pendingInput.removeAll(keepingCapacity: true)
        enqueueWrite(.bytes(data))
    }

    private func enqueueWrite(_ item: Outgoing) {
        writeQueue.append(item)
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
        while sessionID == id, isConnected, let active = pty, !writeQueue.isEmpty {
            let item = writeQueue.removeFirst()
            do {
                switch item {
                case .bytes(let data):
                    try await active.write(data)
                case .resize(let cols, let rows):
                    try await active.resize(cols: cols, rows: rows)
                }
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

    /// 记录命令行的字符数，只为了 raw 回退模式判断「当前是不是空行」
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

    /// keyboard 弹出/旋转会触发 sizeChanged：v2 直接发 WINCH，不受输入状态影响；
    /// raw 回退模式沿用 stty，空行才发，避免插进正在输入的命令中间。
    private func applyDesiredSizeIfIdle() {
        guard isConnected, pty != nil, let size = desiredSize else { return }
        if usesShellV2 {
            if let sentSize, sentSize == size {
                desiredSize = nil
                return
            }
            sentSize = size
            desiredSize = nil
            enqueueWrite(.resize(cols: size.cols, rows: size.rows))
            return
        }
        guard lineLength == 0, pendingInput.isEmpty else { return }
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
        desiredSize = nil
        pty = nil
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
        let closing = pty
        pty = nil
        writeQueue.removeAll()
        writePumpToken += 1
        writePumpRunning = false
        lineLength = 0
        sentSize = nil
        desiredSize = nil
        isConnected = false
        status = "已断开"
        Task {
            if let closing { await closing.close() }
        }
    }
}

extension TerminalSession: @preconcurrency SwiftTerm.TerminalViewDelegate {
    /// 视图尺寸变化同步到设备 PTY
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

/// SwiftTerm 的 UIKit 视图包成 SwiftUI；ADB shell 与 SSH shell 共用。
struct TerminalPane: UIViewRepresentable {
    let session: any TerminalPaneSession

    final class Coordinator {
        var attached: ObjectIdentifier?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> SwiftTerm.TerminalView {
        let view = SwiftTerm.TerminalView(
            frame: .zero,
            font: UIFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        )
        view.nativeBackgroundColor = UIColor(red: 0.035, green: 0.037, blue: 0.043, alpha: 1)
        view.nativeForegroundColor = UIColor(white: 0.86, alpha: 1)
        context.coordinator.attached = ObjectIdentifier(session as AnyObject)
        session.attach(view)
        DispatchQueue.main.async { view.becomeFirstResponder() }
        return view
    }

    func updateUIView(_ uiView: SwiftTerm.TerminalView, context: Context) {
        // SSH 重连会换一个新的会话对象，复用同一个 SwiftTerm 视图时必须重新挂 delegate
        let id = ObjectIdentifier(session as AnyObject)
        guard context.coordinator.attached != id else { return }
        context.coordinator.attached = id
        session.attach(uiView)
    }
}
