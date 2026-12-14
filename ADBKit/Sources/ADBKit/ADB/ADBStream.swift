import Foundation

protocol ADBMessageTransport: Sendable {
    func sendMessage(_ message: ADBMessage) async throws
    func receiveMessage(timeout: TimeInterval?) async throws -> ADBMessage
}

protocol ADBClientTransport: ADBMessageTransport {
    var isConnected: Bool { get }
    func connect(host: String, port: UInt16, timeout: TimeInterval) async throws
    func upgradeToTLS() async throws
    func disconnect()
    /// 整条连接握手成功后提交 TOFU 指纹；没有首次信任记录时为空操作。
    func commitServerCertificatePin() throws
    /// 本次连接是否首次记录了设备证书指纹，用于界面提示用户确认。
    func consumedFirstUseCertificateFingerprint() -> String?
}

extension ADBClientTransport {
    func commitServerCertificatePin() throws {}
    func consumedFirstUseCertificateFingerprint() -> String? { nil }
}

actor ADBStreamInbox {
    /// @unchecked Sendable：state 由 NSLock 保护，回调与取消路径竞争只允许一个赢家。
    private final class WaiterGate: @unchecked Sendable {
        enum State {
            case pending
            case delivered
            case cancelled
            case timedOut
        }

        private let lock = NSLock()
        private var value = State.pending

        var state: State { lock.withLock { value } }

        func claim(_ state: State) -> Bool {
            lock.withLock {
                guard value == .pending else { return false }
                value = state
                return true
            }
        }
    }

    private struct Waiter {
        let continuation: CheckedContinuation<ADBMessage, Error>
        let gate: WaiterGate
        let timeoutTask: Task<Void, Never>?
    }

    /// 单个流允许缓存的未消费消息数与字节数上限。
    ///
    /// 正常情况下调用方会及时调用 `next()` 取走数据，队列几乎是空的。但如果某个
    /// `ADBStream` 被创建后消费方提前返回（视图消失、上层提前 return、错误路径丢弃了
    /// stream），设备端仍会持续推送。没有上限时这块内存会一直涨到被系统杀掉，而且现场
    /// 没有任何线索。超过上限就把流置为终止错误，让问题以异常形式暴露。
    static let maximumQueuedMessages = 4096
    static let maximumQueuedBytes = 16 * 1024 * 1024

    private var messages: [ADBMessage] = []
    private var queuedBytes = 0
    private var waiters: [UUID: Waiter] = [:]
    private var terminalError: Error?

    func push(_ message: ADBMessage) {
        while let waiter = waiters.first {
            waiters.removeValue(forKey: waiter.key)
            waiter.value.timeoutTask?.cancel()
            if waiter.value.gate.claim(.delivered) {
                waiter.value.continuation.resume(returning: message)
                return
            }
            switch waiter.value.gate.state {
            case .cancelled:
                waiter.value.continuation.resume(throwing: CancellationError())
            case .timedOut:
                waiter.value.continuation.resume(throwing: ADBError.timeout)
            case .pending, .delivered:
                break
            }
        }
        if terminalError == nil {
            let nextBytes = queuedBytes + message.data.count
            guard messages.count < Self.maximumQueuedMessages,
                  nextBytes <= Self.maximumQueuedBytes else {
                finish(throwing: ADBError.protocolError(
                    "Stream buffer exceeded \(Self.maximumQueuedMessages) messages / \(Self.maximumQueuedBytes / 1_048_576) MiB; consumer stopped reading"
                ))
                return
            }
            messages.append(message)
            queuedBytes = nextBytes
        }
    }

    func next(timeout: TimeInterval? = nil) async throws -> ADBMessage {
        try Task.checkCancellation()
        if let timeout, timeout <= 0 { throw ADBError.timeout }

        if !messages.isEmpty {
            let message = messages.removeFirst()
            queuedBytes = max(0, queuedBytes - message.data.count)
            return message
        }
        if let terminalError {
            throw terminalError
        }

        let id = UUID()
        let gate = WaiterGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    _ = gate.claim(.cancelled)
                    continuation.resume(throwing: CancellationError())
                } else if !messages.isEmpty {
                    let message = messages.removeFirst()
                    queuedBytes = max(0, queuedBytes - message.data.count)
                    continuation.resume(returning: message)
                } else if let terminalError {
                    continuation.resume(throwing: terminalError)
                } else {
                    let timeoutTask: Task<Void, Never>? = timeout.map { duration in
                        Task { [weak self] in
                            // 延迟发送超时/重试用：任务取消时直接放弃本次延迟
                            try? await Task.sleep(for: .seconds(duration))
                            await self?.timeoutWaiter(id)
                        }
                    }
                    waiters[id] = Waiter(continuation: continuation, gate: gate, timeoutTask: timeoutTask)
                }
            }
        } onCancel: {
            if gate.claim(.cancelled) {
                Task { await self.cancelWaiter(id) }
            }
        }
    }

    func finish(throwing error: Error) {
        guard terminalError == nil else { return }
        terminalError = error
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending {
            waiter.timeoutTask?.cancel()
            waiter.continuation.resume(throwing: error)
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeoutTask?.cancel()
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func timeoutWaiter(_ id: UUID) {
        guard let waiter = waiters[id], waiter.gate.claim(.timedOut) else { return }
        waiters.removeValue(forKey: id)
        waiter.continuation.resume(throwing: ADBError.timeout)
    }
}

actor ADBMessageRouter {
    private let transport: any ADBMessageTransport
    private var inboxes: [UInt32: ADBStreamInbox] = [:]
    private var pumpTask: Task<Void, Never>?
    private var terminalError: Error?

    init(transport: any ADBMessageTransport) {
        self.transport = transport
    }

    func reset() async {
        let previousPump = pumpTask
        previousPump?.cancel()
        _ = await previousPump?.value
        pumpTask = nil
        terminalError = nil
        let oldInboxes = inboxes.values
        inboxes.removeAll()
        for inbox in oldInboxes {
            await inbox.finish(throwing: ADBError.connectionClosed)
        }
    }

    func register(localId: UInt32) async throws -> ADBStreamInbox {
        if let terminalError {
            throw terminalError
        }
        if let inbox = inboxes[localId] {
            return inbox
        }

        let inbox = ADBStreamInbox()
        inboxes[localId] = inbox
        if pumpTask == nil {
            pumpTask = Task { [weak self] in
                await self?.pumpMessages()
            }
        }
        return inbox
    }

    func unregister(localId: UInt32, error: Error = ADBError.connectionClosed) async {
        if let inbox = inboxes.removeValue(forKey: localId) {
            await inbox.finish(throwing: error)
        }
    }

    func shutdown(error: Error = ADBError.connectionClosed) async {
        let previousPump = pumpTask
        previousPump?.cancel()
        _ = await previousPump?.value
        pumpTask = nil
        terminalError = error
        let currentInboxes = inboxes.values
        inboxes.removeAll()
        for inbox in currentInboxes {
            await inbox.finish(throwing: error)
        }
    }

    private func pumpMessages() async {
        do {
            while !Task.isCancelled {
                let message = try await transport.receiveMessage(timeout: nil)
                if let inbox = inboxes[message.arg1] {
                    await inbox.push(message)
                }
                // 找不到 inbox 的消息必须丢掉，不能回 CLSE：
                // 流刚关掉时 adbd 还会有在途的 WRTE/OKAY 到达，这时回一条针对
                // 已关闭流的 CLSE，adbd 会把整条 socket 一起关掉。
                // 官方 adb 客户端（adb_connection.cpp）也是直接丢弃并打日志。
            }
        } catch {
            guard !Task.isCancelled else { return }
            terminalError = error
            let currentInboxes = inboxes.values
            inboxes.removeAll()
            for inbox in currentInboxes {
                await inbox.finish(throwing: error)
            }
        }
        pumpTask = nil
    }
}

/// ADB 单条连接上的逻辑双向流。
/// @unchecked Sendable：closed/deferredServiceMessages 由 stateLock 保护，
/// 收包状态交给 actor ADBStreamInbox，写路径通过 transport 自身串行化。
public final class ADBStream: @unchecked Sendable {
    let localId: UInt32
    let remoteId: UInt32

    private let transport: any ADBMessageTransport
    private let router: ADBMessageRouter
    private let inbox: ADBStreamInbox
    private let maxData: UInt32
    private let stateLock = NSLock()
    private var closed = false
    private var deferredServiceMessages: [ADBMessage] = []
    private var deferredServiceBytes = 0

    public var isClosed: Bool {
        stateLock.withLock { closed }
    }

    init(
        localId: UInt32,
        remoteId: UInt32,
        transport: any ADBMessageTransport,
        router: ADBMessageRouter,
        inbox: ADBStreamInbox,
        maxData: UInt32
    ) {
        self.localId = localId
        self.remoteId = remoteId
        self.transport = transport
        self.router = router
        self.inbox = inbox
        self.maxData = maxData
    }

    deinit {
        guard stateLock.withLock({ !closed }) else { return }
        let localId = localId
        let remoteId = remoteId
        let transport = transport
        let router = router
        Task {
            try? await transport.sendMessage(
                .closeMessage(localId: localId, remoteId: remoteId)
            )
            await router.unregister(localId: localId)
        }
    }

    /// 把数据写给远端。交互式 shell 的键盘输入走这里。
    public func write(_ data: Data) async throws {
        guard !isClosed else { throw ADBError.connectionClosed }
        try Task.checkCancellation()
        let payloadLimit = Int(min(maxData, ADBMessage.maxPayload))
        guard payloadLimit > 0 else {
            throw ADBError.protocolError("Invalid negotiated maxData: \(maxData)")
        }

        // OKAY 与并发读取共用 inbox，而 sendServiceBytes 自己消费 ACK；
    // 在这里等待需要独立的 ACK 路由和串行写者。
        var offset = data.startIndex
        repeat {
            guard !isClosed else { throw ADBError.connectionClosed }
            try Task.checkCancellation()
            let end = offset + min(payloadLimit, data.endIndex - offset)
            try await transport.sendMessage(
                ADBMessage.writeMessage(localId: localId, remoteId: remoteId, data: Data(data[offset..<end]))
            )
            offset = end
        } while offset < data.endIndex
    }

    /// 读取发往本流的下一批消息。
    public func readMessage(timeout: TimeInterval? = nil) async throws -> ADBMessage {
        guard !isClosed else { throw ADBError.connectionClosed }
        let message = try await inbox.next(timeout: timeout)
        guard message.arg0 == remoteId else {
            throw ADBError.protocolError(
                "Packet remote id \(message.arg0) does not match stream \(remoteId)"
            )
        }
        return message
    }

    func deferServiceMessage(_ message: ADBMessage) throws {
        try stateLock.withLock {
            guard deferredServiceMessages.count < 128,
                  message.data.count <= 8 * 1_024 * 1_024 - deferredServiceBytes else {
                throw ADBError.protocolError("Too many pending service bytes")
            }
            deferredServiceMessages.append(message)
            deferredServiceBytes += message.data.count
        }
    }

    func readServiceMessage() async throws -> (message: ADBMessage, needsAcknowledgement: Bool) {
        guard !isClosed else { throw ADBError.connectionClosed }
        if let deferred = stateLock.withLock({ () -> ADBMessage? in
            guard !deferredServiceMessages.isEmpty else { return nil }
            let message = deferredServiceMessages.removeFirst()
            deferredServiceBytes -= message.data.count
            return message
        }) {
            return (deferred, false)
        }
        return (try await readMessage(timeout: 30), true)
    }

    /// 发送关闭流并释放路由。
    public func close() async throws {
        guard markClosed() else { return }
        do {
            try await transport.sendMessage(
                ADBMessage.closeMessage(localId: localId, remoteId: remoteId)
            )
            await router.unregister(localId: localId)
        } catch {
            await router.unregister(localId: localId, error: error)
            throw error
        }
    }

    public func acknowledgeRemoteClose() async {
        guard markClosed() else { return }
        try? await transport.sendMessage(
            ADBMessage.closeMessage(localId: localId, remoteId: remoteId)
        )
        await router.unregister(localId: localId)
    }

    public func sendReady() async throws {
        guard !isClosed else { throw ADBError.connectionClosed }
        try await transport.sendMessage(
            ADBMessage.readyMessage(localId: localId, remoteId: remoteId)
        )
    }

    private func markClosed() -> Bool {
        stateLock.withLock {
            guard !closed else { return false }
            closed = true
            return true
        }
    }
}
