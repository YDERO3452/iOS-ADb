import Foundation

/// shell v2 包编码：1 字节 id + 4 字节小端长度 + 负载。
/// 交互 PTY 的 stdin 和 WINCH（窗口大小变化）都走这套包格式，不能把裸字节直接写进流。
enum ShellV2Encoder {
    static func packet(id: ShellV2PacketID, payload: Data = Data()) -> Data {
        var data = Data(capacity: 5 + payload.count)
        data.append(id.rawValue)
        var length = UInt32(clamping: payload.count).littleEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    static func stdinPacket(_ payload: Data) -> Data {
        packet(id: .stdin, payload: payload)
    }

    /// adbd 的 ShellProtocol 用 `sscanf("%dx%d,%dx%d", &rows, &cols, &x_pixels, &y_pixels)` 解析。
    static func windowSizePayload(rows: Int, cols: Int,
                                  pixelWidth: Int = 0, pixelHeight: Int = 0) -> Data {
        Data("\(rows)x\(cols),\(pixelWidth)x\(pixelHeight)".utf8)
    }

    static func windowSizePacket(rows: Int, cols: Int,
                                 pixelWidth: Int = 0, pixelHeight: Int = 0) -> Data {
        packet(id: .windowSizeChange,
               payload: windowSizePayload(rows: rows, cols: cols,
                                          pixelWidth: pixelWidth, pixelHeight: pixelHeight))
    }
}

/// 一条交互式 shell PTY 会话。新设备走 `shell,v2,pty`（协议包 + WINCH），
/// 老设备回退 `shell:` 原始 PTY。调用方需串行写（一次只跑一个 write/resize）。
public actor ADBPtySession {
    private enum Mode {
        case shellV2
        case raw
    }

    private let stream: ADBStream
    private let mode: Mode
    private let decoder = ShellV2Decoder()
    private var pendingEvents: [ShellEvent] = []
    private var deliveredExit = false
    public nonisolated let usesShellV2: Bool

    init(stream: ADBStream, usesShellV2: Bool) {
        self.stream = stream
        self.mode = usesShellV2 ? .shellV2 : .raw
        self.usesShellV2 = usesShellV2
    }

    /// 发送键盘输入。v2 模式下按 stdin 包分帧；raw 模式原样写入。
    public func write(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        switch mode {
        case .raw:
            try await stream.write(data)
        case .shellV2:
            let chunkSize = 64 * 1024
            var offset = data.startIndex
            while offset < data.endIndex {
                try Task.checkCancellation()
                let end = min(offset + chunkSize, data.endIndex)
                try await stream.write(ShellV2Encoder.stdinPacket(Data(data[offset..<end])))
                offset = end
            }
        }
    }

    /// 窗口大小变化。v2 发 WINCH 包触发设备端 TIOCSWINSZ/SIGWINCH；
    /// raw 模式没有 shell 协议，由调用方用 stty 兜底。
    public func resize(cols: Int, rows: Int,
                       pixelWidth: Int = 0, pixelHeight: Int = 0) async throws {
        guard cols > 0, rows > 0 else { return }
        guard case .shellV2 = mode else { return }
        try await stream.write(
            ShellV2Encoder.windowSizePacket(rows: rows, cols: cols,
                                            pixelWidth: pixelWidth, pixelHeight: pixelHeight)
        )
    }

    /// 读下一个事件；远端关闭或会话已退出返回 nil。
    public func nextEvent() async throws -> ShellEvent? {
        if !pendingEvents.isEmpty {
            return pendingEvents.removeFirst()
        }
        if deliveredExit { return nil }

        switch mode {
        case .raw:
            while true {
                try Task.checkCancellation()
                let message = try await stream.readMessage()
                switch message.commandType {
                case .write:
                    try await stream.sendReady()
                    return .stdout(message.data)
                case .close:
                    await stream.acknowledgeRemoteClose()
                    return nil
                default:
                    continue
                }
            }
        case .shellV2:
            while true {
                try Task.checkCancellation()
                let message = try await stream.readMessage()
                switch message.commandType {
                case .write:
                    try await stream.sendReady()
                    decoder.append(message.data)
                    for packet in try decoder.takePackets() {
                        switch packet.id {
                        case .stdout:
                            pendingEvents.append(.stdout(packet.data))
                        case .stderr:
                            pendingEvents.append(.stderr(packet.data))
                        case .exit:
                            guard let code = packet.exitCode,
                                  let exitCode = Int32(exactly: code) else {
                                throw ADBError.protocolError("Malformed shell v2 EXIT packet")
                            }
                            deliveredExit = true
                            pendingEvents.append(.exit(exitCode))
                        default:
                            continue
                        }
                    }
                    if !pendingEvents.isEmpty {
                        return pendingEvents.removeFirst()
                    }
                case .close:
                    await stream.acknowledgeRemoteClose()
                    return nil
                default:
                    continue
                }
            }
        }
    }

    public func close() async {
        // 停止 PTY 会话时的清理关闭，流可能已被设备关闭
        try? await stream.close()
    }
}

extension ADBClient {
    /// 打开交互式 shell PTY。设备支持 shell_v2 时用 `shell,v2,pty,TERM=...:`，
    /// 支持真实 WINCH 和 stdin 分帧；否则退回裸 `shell:` PTY。
    public func openPtyShell(
        term: String = "xterm-256color",
        cols: Int = 80,
        rows: Int = 24
    ) async throws -> ADBPtySession {
        let cleanTerm = String(term.filter {
            $0.isASCII && $0 != "," && $0 != ":" && !$0.isWhitespace
        })
        let terminalType = cleanTerm.isEmpty ? "xterm-256color" : cleanTerm

        if supportsShellV2 {
            do {
                let stream = try await openStream(
                    destination: "shell,v2,pty,TERM=\(terminalType):"
                )
                let session = ADBPtySession(stream: stream, usesShellV2: true)
                do {
                    try await session.resize(cols: cols, rows: rows)
                    return session
                } catch {
                    await session.close()
                    if Task.isCancelled { throw CancellationError() }
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // 少数 ROM 可能拒绝 v2 pty 参数；尚未写入任何数据，可以安全回退 raw PTY
            }
        }
        let stream = try await openStream(destination: "shell:")
        return ADBPtySession(stream: stream, usesShellV2: false)
    }
}
