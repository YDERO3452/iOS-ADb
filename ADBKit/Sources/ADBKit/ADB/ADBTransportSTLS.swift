import Foundation
import Security
import os

/// @unchecked Sendable：无自有可变状态，只弱引用 owner，回调在 URLSession 委托队列上执行。
private final class ADBURLSessionDelegateProxy: NSObject, @unchecked Sendable,
    URLSessionDelegate,
    URLSessionTaskDelegate,
    URLSessionStreamDelegate {
    weak var owner: ADBTransportSTLS?

    init(owner: ADBTransportSTLS) {
        self.owner = owner
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        owner?.handleChallenge(challenge, completionHandler: completionHandler)
            ?? completionHandler(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        owner?.handleChallenge(challenge, completionHandler: completionHandler)
            ?? completionHandler(.cancelAuthenticationChallenge, nil)
    }
}

/// 一次 readData 的挂起点。取消只放弃等待，不取消底层 URLSessionStreamTask；
/// 已经到达但没人要的字节照常回收到 transport 的缓冲里，消息边界不会被撕断。
/// @unchecked Sendable：continuation/abandoned 由 NSLock 保护，读回调与取消路径竞态收口。
private final class ADBPendingRead: @unchecked Sendable {
    typealias Value = (data: Data?, atEOF: Bool)

    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?
    private var abandoned = false

    func attach(_ continuation: CheckedContinuation<Value, Error>) {
        lock.withLock { self.continuation = continuation }
    }

    var isAbandoned: Bool { lock.withLock { abandoned } }

    @discardableResult
    func abandon() -> Bool {
        lock.withLock {
            guard !abandoned else { return false }
            abandoned = true
            guard let continuation else { return true }
            self.continuation = nil
            continuation.resume(throwing: CancellationError())
            return true
        }
    }

    func deliver(data: Data?, atEOF: Bool) {
        lock.withLock {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(returning: (data, atEOF))
        }
    }

    func fail(_ error: Error) {
        lock.withLock {
            guard let continuation else { return }
            self.continuation = nil
            continuation.resume(throwing: error)
        }
    }
}

actor ADBTransportWriteSerializer {
    private var tail: Task<Void, Never>?

    func run(_ operation: @escaping @Sendable () async throws -> Void) async throws {
        let previous = tail
        let task = Task<Void, Error> {
            _ = await previous?.value
            try Task.checkCancellation()
            try await operation()
        }
        // 串行队列的尾指针只用于衔接顺序，前一个写任务的错误由它自己的调用方处理
        tail = Task { _ = try? await task.value }
        try await withTaskCancellationHandler {
            try await task.value
            // 写操作本身不可中断；写完后再看取消标志。直接 cancel URLSessionStreamTask
            // 会杀掉整条 ADB 连接，取消一次上传不该把已连好的设备一起断掉。
            try Task.checkCancellation()
        } onCancel: {
            task.cancel()
        }
    }
}

/// 等待 TLS 握手走到证书校验完成；由 delegate 的 challenge 回调或任务取消/超时唤醒。
/// @unchecked Sendable：continuation/pendingResult/finished 均由 NSLock 保护。
private final class ADBTLSHandshakeWaiter: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?
    private var pendingResult: Result<Void, Error>?
    private var finished = false

    func wait(timeout: TimeInterval) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if finished {
                    let result = pendingResult
                    lock.unlock()
                    continuation.resume(with: result ?? .failure(ADBError.timeout))
                    return
                }
                self.continuation = continuation
                lock.unlock()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) { [weak self] in
                    self?.finish(.failure(ADBError.timeout))
                }
            }
        } onCancel: {
            finish(.failure(CancellationError()))
        }
    }

    func finish(_ result: Result<Void, Error>) {
        let continuation: CheckedContinuation<Void, Error>?
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        continuation = self.continuation
        self.continuation = nil
        if continuation == nil { pendingResult = result }
        lock.unlock()
        continuation?.resume(with: result)
    }
}

/// @unchecked Sendable：会话/连接与证书校验状态由 stateLock 保护，
/// 写操作由 writeSerializer 串行化，读缓冲只在 stateLock 内访问。
final class ADBTransportSTLS: NSObject, @unchecked Sendable, ADBClientTransport {
    static let log = Logger(subsystem: "com.iadb.adbcore", category: "stls")

    private var session: URLSession?
    private var task: URLSessionStreamTask?
    private let identity: SecIdentity
    private lazy var delegateProxy = ADBURLSessionDelegateProxy(owner: self)
    private let stateLock = NSLock()
    private let writeSerializer = ADBTransportWriteSerializer()
    private var receiveBuffer = Data()
    private var connectionAlive = false

    // 连接身份校验状态，统一由 stateLock 保护
    private var serverHostKey: String?
    private var expectedServerFingerprint: String?
    private var observedServerFingerprint: String?
    private var pendingFirstUseFingerprint: String?
    private var consumedFirstUseFingerprint: String?
    private var tlsFailure: Error?
    private var tlsWaiter: ADBTLSHandshakeWaiter?

    var isConnected: Bool {
        stateLock.withLock { connectionAlive && task?.state == .running }
    }

    init(identity: SecIdentity) {
        self.identity = identity
        super.init()
    }

    deinit {
        let resources = stateLock.withLock { (task, session) }
        resources.0?.cancel()
        resources.1?.invalidateAndCancel()
    }

    func connect(host: String, port: UInt16, timeout: TimeInterval = 15) async throws {
        disconnect()
        try Task.checkCancellation()

        // Keychain 读失败不能当成"没有 pin"继续走 TOFU，那样会绕过校验
        let expectedFingerprint = try ADBServerIdentityStore.fingerprint(for: host)

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        // ADB 是长连接会话，不是一次 HTTP 请求：timeoutIntervalForResource 是"整个请求
        // 生命周期的硬上限"，这里原来写成 max(timeout, 60)，等于连上 60 秒后系统直接掐掉
        // 这条 TCP —— 现象就是刷一会儿文件/看图突然 "Connection timed out" 然后整条断开。
        // 握手超时由 readData 的 timeout 单独控制，这里给一天。
        configuration.timeoutIntervalForResource = 86_400
        let session = URLSession(
            configuration: configuration,
            delegate: delegateProxy,
            delegateQueue: nil
        )
        let task = session.streamTask(withHostName: host, port: Int(port))
        stateLock.withLock {
            self.session = session
            self.task = task
            self.connectionAlive = true
            self.serverHostKey = host
            self.expectedServerFingerprint = expectedFingerprint
            self.observedServerFingerprint = nil
            self.pendingFirstUseFingerprint = nil
            self.consumedFirstUseFingerprint = nil
            self.tlsFailure = nil
            self.tlsWaiter = nil
        }
        task.resume()
        Self.log.info("STLS: TCP connect endpoint=\(host, privacy: .private(mask: .hash))")
    }

    func upgradeToTLS() async throws {
        guard let task = stateLock.withLock({ task }) else {
            throw ADBError.notConnected
        }
        try Task.checkCancellation()
        Self.log.info("STLS: starting TLS upgrade")

        let waiter = ADBTLSHandshakeWaiter()
        stateLock.withLock {
            tlsWaiter = waiter
            tlsFailure = nil
        }
        task.startSecureConnection()

        do {
            try await waiter.wait(timeout: 15)
        } catch {
            let failure = stateLock.withLock { () -> Error? in
                if tlsWaiter === waiter { tlsWaiter = nil }
                return tlsFailure
            }
            throw failure ?? error
        }

        let failure = stateLock.withLock { () -> Error? in
            if tlsWaiter === waiter { tlsWaiter = nil }
            return tlsFailure
        }
        if let failure { throw failure }

        stateLock.withLock {
            if expectedServerFingerprint == nil,
               let fingerprint = observedServerFingerprint {
                pendingFirstUseFingerprint = fingerprint
            }
        }
    }

    func commitServerCertificatePin() throws {
        let commit = stateLock.withLock {
            () -> (host: String, fingerprint: String)? in
            guard expectedServerFingerprint == nil,
                  let host = serverHostKey,
                  let fingerprint = pendingFirstUseFingerprint else { return nil }
            return (host, fingerprint)
        }
        guard let commit else { return }
        try ADBServerIdentityStore.save(fingerprint: commit.fingerprint, for: commit.host)
        stateLock.withLock {
            expectedServerFingerprint = commit.fingerprint
            consumedFirstUseFingerprint = commit.fingerprint
            pendingFirstUseFingerprint = nil
        }
        Self.log.info("STLS: recorded first-use server certificate pin")
    }

    func consumedFirstUseCertificateFingerprint() -> String? {
        stateLock.withLock { consumedFirstUseFingerprint }
    }

    func disconnect() {
        let resources = stateLock.withLock { () -> (URLSessionStreamTask?, URLSession?) in
            let resources = (task, session)
            task = nil
            session = nil
            receiveBuffer.removeAll(keepingCapacity: false)
            connectionAlive = false
            tlsWaiter = nil
            return resources
        }
        resources.0?.cancel()
        resources.1?.invalidateAndCancel()
    }

    func send(_ data: Data) async throws {
        guard let task = stateLock.withLock({ task }) else {
            throw ADBError.notConnected
        }

        try await writeSerializer.run {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                task.write(data, timeout: 30) { error in
                    if let error {
                        self.markConnectionFailed(ifCurrent: task)
                        if (error as NSError).code == NSURLErrorCancelled {
                            continuation.resume(throwing: CancellationError())
                        } else {
                            continuation.resume(throwing: ADBError.sendFailed(error.localizedDescription))
                        }
                    } else {
                        continuation.resume()
                    }
                }
            }
        }
        guard isCurrent(task) else { throw ADBError.connectionClosed }
    }

    func sendMessage(_ message: ADBMessage) async throws {
        try await send(message.serialized)
    }

    func receiveMessage(timeout: TimeInterval? = nil) async throws -> ADBMessage {
        if let failure = stateLock.withLock({ tlsFailure }) { throw failure }
        guard let currentTask = stateLock.withLock({ task }) else {
            throw ADBError.notConnected
        }
        do {
            if let timeout {
                return try await withTimeout(timeout) {
                    try await self.receiveMessageWithoutTimeout(on: currentTask)
                }
            }
            return try await receiveMessageWithoutTimeout(on: currentTask)
        } catch {
            if !(error is CancellationError) {

                markConnectionFailed(ifCurrent: currentTask)
            }
            throw error
        }
    }

    private func receiveMessageWithoutTimeout(on currentTask: URLSessionStreamTask) async throws -> ADBMessage {
        let headerData = try await receive(exactly: ADBMessage.headerSize, on: currentTask)

        guard let header = ADBMessage.parseHeader(from: headerData) else {
            throw ADBError.protocolError("Invalid message header")
        }

        let commandName = String(bytes: [
            UInt8(header.command & 0xFF),
            UInt8((header.command >> 8) & 0xFF),
            UInt8((header.command >> 16) & 0xFF),
            UInt8((header.command >> 24) & 0xFF)
        ], encoding: .ascii) ?? "?"
        Self.log.debug(
            "STLS header command=\(commandName, privacy: .private) length=\(header.dataLength, privacy: .private)"
        )

        guard header.command ^ header.magic == 0xFFFFFFFF else {
            Self.log.error("STLS received a header with invalid magic")
            throw ADBError.protocolError(
                "Bad header magic: cmd=\(String(format: "0x%08X", header.command)) "
                    + "magic=\(String(format: "0x%08X", header.magic))"
            )
        }

        var payload = Data()
        if header.dataLength > 0 {
            guard header.dataLength <= ADBMessage.maxPayload else {
                Self.log.error("STLS payload exceeds negotiated maximum")
                throw ADBError.protocolError("Payload too large: \(header.dataLength)")
            }
            payload = try await receive(exactly: Int(header.dataLength), on: currentTask)
        }

        let message = ADBMessage(
            command: header.command,
            arg0: header.arg0,
            arg1: header.arg1,
            dataLength: header.dataLength,
            dataCRC32: header.dataCRC32,
            magic: header.magic,
            data: payload
        )

        guard isCurrent(currentTask) else { throw ADBError.connectionClosed }
        guard message.isValid else {
            throw ADBError.protocolError("Message validation failed")
        }
        return message
    }

    private func receive(exactly count: Int, on currentTask: URLSessionStreamTask) async throws -> Data {
        guard count >= 0 else {
            throw ADBError.protocolError("Negative receive length")
        }

        while true {
            try Task.checkCancellation()
            guard isCurrent(currentTask) else { throw ADBError.connectionClosed }
            if let buffered = stateLock.withLock({ () -> Data? in
                guard task === currentTask else { return nil }
                guard receiveBuffer.count >= count else { return nil }
                let result = Data(receiveBuffer.prefix(count))
                receiveBuffer.removeFirst(count)
                return result
            }) {
                return buffered
            }

            let pending = ADBPendingRead()
            let result: (data: Data?, atEOF: Bool) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(data: Data?, atEOF: Bool), Error>) in
                    pending.attach(continuation)
                    currentTask.readData(ofMinLength: 1, maxLength: 65_536, timeout: 0) { data, atEOF, error in
                        self.completeRead(pending, task: currentTask, data: data, atEOF: atEOF, error: error)
                    }
                }
            } onCancel: {
                // 取消只代表"这次不等了"，绝不能 cancel currentTask：
                // URLSessionStreamTask.cancel() 会连整条 TCP 一起关掉，一次读取超时
                // 就把整个 ADB 会话废掉，之后的命令全是 Connection closed by remote
                pending.abandon()
            }

            guard isCurrent(currentTask) else { throw ADBError.connectionClosed }
            if let data = result.data, !data.isEmpty {
                stateLock.withLock {
                    if task === currentTask { receiveBuffer.append(data) }
                }
            }
            if result.atEOF {
                let hasEnoughData = stateLock.withLock { receiveBuffer.count >= count }
                if !hasEnoughData {
                    markConnectionFailed(ifCurrent: currentTask)
                    throw ADBError.connectionClosed
                }
            }
        }
    }

    /// readData 回调统一收口：区分"真断了"和"我们不等了"。
    private func completeRead(
        _ pending: ADBPendingRead,
        task: URLSessionStreamTask,
        data: Data?,
        atEOF: Bool,
        error: Error?
    ) {
        if pending.isAbandoned {
            // 调用方已经走了，但字节到了就得收回缓冲：丢掉的话下一次会从消息中间开始读，
            // header 与 payload 错位，整条连接后面全部解析失败
            if let data, !data.isEmpty, isCurrent(task) {
                stateLock.withLock { receiveBuffer.append(data) }
            }
            return
        }
        if let error {
            markConnectionFailed(ifCurrent: task)
            if (error as NSError).code == NSURLErrorCancelled {
                pending.fail(ADBError.connectionClosed)
            } else {
                pending.fail(ADBError.receiveFailed(error.localizedDescription))
            }
            return
        }
        pending.deliver(data: data ?? Data(), atEOF: atEOF)
    }

    private func isCurrent(_ expected: URLSessionStreamTask) -> Bool {
        stateLock.withLock { task === expected }
    }

    private func markConnectionFailed(ifCurrent expected: URLSessionStreamTask) {
        stateLock.withLock {
            if task === expected { connectionAlive = false }
        }
    }

    private func withTimeout<T: Sendable>(
        _ timeout: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        guard timeout > 0 else { throw ADBError.timeout }
        return try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw ADBError.timeout
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else {
                throw ADBError.timeout
            }
            return result
        }
    }

    /// ADB 设备用自签名证书，靠配对时记录的指纹校验服务端身份（TOFU）。
    fileprivate func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        Self.log.debug("STLS authentication challenge: \(method, privacy: .private)")

        switch method {
        case NSURLAuthenticationMethodServerTrust:
            guard let trust = challenge.protectionSpace.serverTrust,
                  let fingerprint = ADBCertificatePin.sha256Fingerprint(of: trust) else {
                let failure = ADBError.cryptoError("无法读取设备证书指纹")
                failTLS(failure)
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let (expected, waiter) = stateLock.withLock { () -> (String?, ADBTLSHandshakeWaiter?) in
                (expectedServerFingerprint, tlsWaiter)
            }
            if let expected, expected != fingerprint {
                let failure = ADBError.serverCertificateMismatch
                Self.log.error("STLS: server certificate fingerprint mismatch")
                failTLS(failure)
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            stateLock.withLock {
                if observedServerFingerprint == nil {
                    observedServerFingerprint = fingerprint
                }
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
            waiter?.finish(.success(()))
        case NSURLAuthenticationMethodClientCertificate:
            var certificate: SecCertificate?
            SecIdentityCopyCertificate(identity, &certificate)
            guard let certificate else {
                failTLS(ADBError.cryptoError("本机 TLS 证书缺失"))
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            completionHandler(
                .useCredential,
                URLCredential(identity: identity, certificates: [certificate], persistence: .none)
            )
        default:
            completionHandler(.performDefaultHandling, nil)
        }
    }

    private func failTLS(_ error: Error) {
        stateLock.withLock {
            tlsFailure = error
        }
        let waiter = stateLock.withLock { () -> ADBTLSHandshakeWaiter? in
            let waiter = tlsWaiter
            tlsWaiter = nil
            return waiter
        }
        waiter?.finish(.failure(error))
    }
}
