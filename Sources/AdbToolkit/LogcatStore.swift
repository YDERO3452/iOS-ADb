import ADBKit
import Foundation

@MainActor
final class LogcatStore: ObservableObject {
    unowned let model: AdbModel

    @Published var logcatOn = false
    @Published var logcatLines: [LogcatLine] = []
    @Published var logcatQuery = ""
    @Published var logcatLevel = "全部"
    @Published var logcatExportURL: URL?

    private var logcatSeq = 0
    private var logcatPending: [LogcatLine] = []
    private var logcatFlushTask: Task<Void, Never>?
    private var logcatSession = GenerationCounter()
    private var logcatStream: ADBStream?
    private var logcatTask: Task<Void, Never>?

    init(model: AdbModel) {
        self.model = model
    }

    var filteredLogcat: [LogcatLine] {
        var result = logcatLines
        if logcatLevel != "全部" {
            result = result.filter { $0.level.map(String.init) == logcatLevel }
        }
        return Self.filter(result, query: logcatQuery)
    }

    static func filter(_ lines: [LogcatLine], query: String) -> [LogcatLine] {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !terms.isEmpty else { return lines }

        return lines.filter { line in
            terms.allSatisfy { term in
                let parts = term.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: true)
                guard parts.count == 2 else {
                    return line.text.localizedCaseInsensitiveContains(term)
                }
                let key = parts[0].lowercased()
                let value = String(parts[1])
                switch key {
                case "tag":
                    return line.tag?.localizedCaseInsensitiveContains(value) == true
                case "pid":
                    return line.pid == value
                case "level", "优先级":
                    return line.level.map(String.init)?.localizedCaseInsensitiveCompare(value) == .orderedSame
                case "msg", "message", "消息":
                    return line.message.localizedCaseInsensitiveContains(value)
                default:
                    return line.text.localizedCaseInsensitiveContains(term)
                }
            }
        }
    }

    func toggleLogcat() async {
        if logcatOn {
            stopLogcat()
            return
        }
        guard let client = model.client else { model.append("先连接一台设备"); return }
        do {
            let stream = try await client.openLogcatStream()
            logcatStream = stream
            logcatOn = true
            let session = logcatSession.current
            logcatTask = Task { await readLogcat(stream, session: session) }
        } catch {
            model.append("日志打开失败：\(error.localizedDescription)")
        }
    }

    private func readLogcat(_ stream: ADBStream, session: Int) async {
        while !Task.isCancelled && !stream.isClosed {
            do {
                let message = try await stream.readMessage(timeout: 20)
                // readMessage 返回时任务可能已经被 stopLogcat 取消：这批数据属于旧会话
                guard logcatSession.isCurrent(session) else { break }
                if message.command == ADBCommand.write.rawValue {
                    try await stream.sendReady()
                    guard logcatSession.isCurrent(session) else { break }
                    let text = String(data: message.data, encoding: .utf8) ?? ""
                    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                        appendLogcat(String(line), session: session)
                    }
                } else if message.command == ADBCommand.close.rawValue {
                    await stream.acknowledgeRemoteClose()
                    break
                }
            } catch ADBError.timeout {
                // 设备安静 20 秒不等于日志结束；继续等下一批，不能自动把 logcat 关掉
                continue
            } catch {
                break
            }
        }
        // 这条流可能是被停掉之后才退出的（刚关又立刻重开的情况）。
        // 那时界面上的已经是新流，别把新流的状态一起清掉
        if logcatSession.isCurrent(session), logcatStream === stream {
            logcatStream = nil
            logcatOn = false
        }
    }

    func stopLogcat() {
        // 先推进代号：在途的 readMessage / flush 回来时会被下面两道 guard 丢掉
        logcatSession.invalidate()
        logcatTask?.cancel()
        logcatTask = nil
        resetLogcatBuffer()
        if let stream = logcatStream {
            logcatStream = nil
            // 停止日志后关闭流属于内部收尾，流已经断开时关闭失败无需打扰用户
            Task { try? await stream.close() }
        }
        logcatOn = false
    }

    func resetForDisconnect() {
        stopLogcat()
        logcatLines.removeAll()
    }

    func clearLogcat() {
        resetLogcatBuffer()
        logcatLines.removeAll()
        logcatExportURL = nil
    }

    private func appendLogcat(_ text: String, session: Int) {
        guard logcatSession.isCurrent(session) else { return }
        logcatSeq += 1
        logcatPending.append(LogcatLine(id: logcatSeq, text: text))
        if logcatFlushTask == nil {
            logcatFlushTask = Task { [weak self] in
                // 取消即停止刷新，丢弃未写入缓冲
                try? await Task.sleep(nanoseconds: 120_000_000)
                // stopLogcat 会 cancel 这个任务；取消后不能再碰新会话的 flush 指针
                guard let self, !Task.isCancelled else { return }
                self.flushLogcat(session: session)
            }
        }
    }

    private func flushLogcat(session: Int) {
        // resetLogcatBuffer 之后旧任务即使已经醒过来也不能再写列表
        guard logcatSession.isCurrent(session) else { return }
        logcatFlushTask = nil
        guard !logcatPending.isEmpty else { return }
        logcatLines.append(contentsOf: logcatPending)
        logcatPending.removeAll()
        // 淘汰后下标会整体前移，所以 id 必须自带、不能用下标
        if logcatLines.count > 300 { logcatLines.removeFirst(logcatLines.count - 300) }
    }

    /// 清空待写缓冲但不推进会话代号：clearLogcat 还要接着收当前流的日志
    private func resetLogcatBuffer() {
        logcatFlushTask?.cancel()
        logcatFlushTask = nil
        logcatPending.removeAll()
    }

    func exportLogcat() {
        exportLogcat(lines: filteredLogcat, suffix: "filtered")
    }

    /// 导出未经过滤的全量日志。
    func exportAllLogcat() {
        exportLogcat(lines: logcatLines, suffix: "all")
    }

    private func exportLogcat(lines: [LogcatLine], suffix: String) {
        let text = lines.map(\.text).joined(separator: "\n")
        let stamp = AdbModel.logStamp.string(from: Date())
        let dir = AppDirs.documents
        // 旧导出清理是附带维护；读目录失败不影响本次导出
        if let olds = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let same = olds
                .filter { $0.lastPathComponent.hasPrefix("logcat-\(suffix)-") }
                .sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return a > b
                }
            // 只保留最近两份历史导出，旧文件清理失败不影响本次导出
            for old in same.dropFirst(2) { try? FileManager.default.removeItem(at: old) }
        }
        // 同一秒里导两次会得到同一个文件名，后一次直接覆盖前一次；
        // 走 uniqueDestination 让重名自动加序号
        let url = model.fileStore.uniqueDestination(dir: dir, name: "logcat-\(suffix)-\(stamp).txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            logcatExportURL = url
            model.append("日志已导出：\(url.lastPathComponent)（\(lines.count) 行）")
        } catch {
            model.append("日志导出失败：\(error.localizedDescription)")
        }
    }
}
