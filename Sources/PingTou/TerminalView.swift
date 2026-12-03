import SwiftUI

/// 终端页：一块真的命令行。
/// 整屏黑底等宽输出，命令回显是绿色、结果是灰白色、错误是红色；
/// 底部输入条跟着键盘走，↑↓ 翻历史，常用命令收成一排横滑 chip。
struct TerminalView: View {
    @ObservedObject var adb: AdbModel
    @State private var input = ""
    @State private var historyIndex: Int?
    @State private var showQuick = false
    @FocusState private var focused: Bool

    /// 终端配色不跟着 MD3 卡片走，按终端惯例来
    private let bg = Color(red: 0.035, green: 0.037, blue: 0.043)
    private let ink = Color(white: 0.86)
    private let dim = Color(white: 0.5)
    private let green = Color(red: 0.45, green: 0.85, blue: 0.55)
    private let red = Color(red: 0.95, green: 0.45, blue: 0.42)

    private var prompt: String {
        let host = adb.connectedHost ?? "device"
        return "shell@\(host):/ $ "
    }

    private var canRun: Bool {
        !input.trimmingCharacters(in: .whitespaces).isEmpty && !adb.busy
    }

    private func color(of line: String) -> Color {
        if line.hasPrefix("$ ") { return green }
        if line.hasPrefix("失败") || line.hasPrefix("错误") { return red }
        if line.hasPrefix("(") { return dim }
        return ink
    }

    var body: some View {
        VStack(spacing: 0) {
            // 工具条：只留真正有用的，别把命令行挤成半屏
            HStack(spacing: 12) {
                Text(adb.busy ? "running…" : "bash · adb shell")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(dim)
                    .lineLimit(1)
                Spacer(minLength: 8)
                terminalTool(showQuick ? "隐藏命令" : "常用命令") { showQuick.toggle() }
                terminalTool("清空") { adb.clearConsole() }
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background(bg)

            if showQuick {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(AdbModel.quickCommands, id: \.command) { item in
                            Button {
                                input = item.command
                                focused = true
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

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if adb.lines.isEmpty {
                            Text("Adb Toolkit shell\n输入命令后回车执行，例如 getprop ro.product.model\n输入 clear 清屏，↑ 翻上一条命令")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(dim)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(adb.lines) { line in
                            Text(line.text.isEmpty ? " " : line.text)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(color(of: line.text))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        if adb.busy {
                            Text("…")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(dim)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Color.clear.frame(height: 1).id("terminal.bottom")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .background(bg)
                .onChange(of: adb.lines.last?.id) { _, _ in
                    // 不能用 lines.count 触发：缓冲区满 1000 行后每次都是 +1 再 -1，
                    // count 一直不变，自动滚动就永远不触发了
                    proxy.scrollTo("terminal.bottom", anchor: .bottom)
                }
                .onTapGesture { focused = false }
            }
        }
        .background(bg)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Rectangle().fill(Color.white.opacity(0.10)).frame(height: 1)
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                        .foregroundStyle(green)

                    TextField(prompt, text: $input)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(ink)
                        .tint(green)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                        .submitLabel(.go)
                        .focused($focused)
                        .onSubmit { send() }

                    Button { stepHistory(-1) } label: {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(dim)
                            .frame(width: 30, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("上一条命令")

                    Button { stepHistory(1) } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(dim)
                            .frame(width: 30, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("下一条命令")

                    Button(action: send) {
                        Image(systemName: "return")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(canRun ? Color.black : dim)
                            .frame(width: 38, height: 32)
                            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(canRun ? green : Color.white.opacity(0.08)))
                    }
                    .buttonStyle(.plain)
                    .disabled(!canRun)
                    .accessibilityLabel("执行")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(bg)
            }
        }
    }

    private func terminalTool(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(dim)
        }
        .buttonStyle(.plain)
    }

    private func send() {
        guard canRun else { return }
        let command = input
        input = ""
        historyIndex = nil
        focused = true
        Task { await adb.run(command) }
    }

    /// ↑ 往旧翻，↓ 往新翻；翻过最新一条就清空输入
    private func stepHistory(_ direction: Int) {
        let history = adb.shellHistory
        guard !history.isEmpty else { return }
        if direction < 0 {
            let next = (historyIndex ?? history.count) - 1
            guard next >= 0 else { return }
            historyIndex = next
            input = history[next]
        } else {
            guard let current = historyIndex else { return }
            let next = current + 1
            if next >= history.count {
                historyIndex = nil
                input = ""
            } else {
                historyIndex = next
                input = history[next]
            }
        }
    }
}
