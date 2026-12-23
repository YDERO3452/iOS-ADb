import ADBKit
import Citadel
import Crypto
import Darwin
import Foundation
import NIO
import NIOSSH
import Security
import SwiftTerm
import UIKit

// MARK: - SSH 模型

enum SSHAuthKind: String, Codable, CaseIterable, Hashable {
    case password
    case privateKey

    var title: String {
        switch self {
        case .password: return "密码"
        case .privateKey: return "私钥"
        }
    }
}

struct SSHConnectionRequest: Equatable {
    var host: String = ""
    var port: Int = 22
    var username: String = ""
    var auth: SSHAuthKind = .password
    var password: String = ""
    var privateKeyText: String = ""
    var keyPassphrase: String = ""
    var savePassword: Bool = true
    var saveKey: Bool = true

    static func credentialID(host: String, port: Int, username: String) -> String {
        let hostKey = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let userKey = username.trimmingCharacters(in: .whitespacesAndNewlines)
        return "\(hostKey)\u{1f}\(port)\u{1f}\(userKey)"
    }

    var credentialID: String {
        Self.credentialID(host: host, port: port, username: username)
    }
}

struct SSHHostRecord: Codable, Identifiable, Hashable {
    var host: String
    var port: Int
    var username: String
    var auth: SSHAuthKind
    var lastUsed: Date

    var id: String {
        "\(username)\u{1f}\(host.lowercased()):\(port)"
    }

    var credentialID: String {
        SSHConnectionRequest.credentialID(host: host, port: port, username: username)
    }

    var hostKeyID: String {
        SSHHostKeyStore.hostID(host: host, port: port)
    }

    var label: String {
        "\(username)@\(host)"
    }

    var endpoint: String {
        "\(host):\(port)"
    }
}

struct SSHErrorInfo: Identifiable, Error {
    let title: String
    let detail: String
    var id: String { title + "\n" + detail }
}

struct SSHHostKeyReview: Identifiable {
    let id = UUID()
    let host: String
    let port: Int
    let isChange: Bool
    let oldFingerprint: String?
    let newFingerprint: String
    let newOpenSSHKey: String
    let request: SSHConnectionRequest
}

enum SSHConnectFailure: Error, Equatable {
    case timeout
    case cancelled
}

enum SSHHostKeyFailure: Error {
    case reviewRequired
}

struct SSHStoredKey: Codable {
    var privateKey: String
    var passphrase: String
}

// MARK: - Keychain（密码 / 私钥）

/// 密码与私钥只存 Keychain，绝不进 UserDefaults / 日志。
enum SSHKeychain {
    private static let service = "adb.ssh"

    private static func account(_ prefix: String, _ id: String) -> String {
        "\(prefix)\u{1f}\(id)"
    }

    private static func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func savePassword(_ password: String, id: String) {
        save(data: Data(password.utf8), account: account("password", id))
    }

    static func loadPassword(id: String) -> String? {
        guard let data = loadData(account: account("password", id)) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func hasPassword(id: String) -> Bool {
        exists(account: account("password", id))
    }

    static func deletePassword(id: String) {
        delete(account: account("password", id))
    }

    static func saveKey(_ key: SSHStoredKey, id: String) {
        guard let data = try? JSONEncoder().encode(key) else { return }
        save(data: data, account: account("key", id))
    }

    static func loadKey(id: String) -> SSHStoredKey? {
        guard let data = loadData(account: account("key", id)) else { return nil }
        return try? JSONDecoder().decode(SSHStoredKey.self, from: data)
    }

    static func hasKey(id: String) -> Bool {
        exists(account: account("key", id))
    }

    static func deleteKey(id: String) {
        delete(account: account("key", id))
    }

    private static func save(data: Data, account: String) {
        var q = baseQuery(account: account)
        SecItemDelete(q as CFDictionary)
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }

    private static func loadData(account: String) -> Data? {
        var q = baseQuery(account: account)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return data
    }

    private static func exists(account: String) -> Bool {
        var q = baseQuery(account: account)
        q[kSecReturnData as String] = false
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }

    private static func delete(account: String) {
        SecItemDelete(baseQuery(account: account) as CFDictionary)
    }
}

// MARK: - 持久化（主机列表 / 主机指纹）

enum SSHHostsStore {
    private static let defaultsKey = "adb.ssh.hosts"

    static func load() -> [SSHHostRecord] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let records = try? JSONDecoder().decode([SSHHostRecord].self, from: data) else {
            return []
        }
        return records
    }

    static func save(_ records: [SSHHostRecord]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}

/// 已知主机公钥（canonical OpenSSH 字符串）。首次连接由用户确认后写入，之后变更会拦下并提示。
enum SSHHostKeyStore {
    private static let defaultsKey = "adb.ssh.trustedHostKeys"

    static func hostID(host: String, port: Int) -> String {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(normalized):\(port)"
    }

    static func load(id: String) -> String? {
        all()[id]
    }

    static func save(openSSH: String, id: String) {
        var keys = all()
        keys[id] = openSSH
        UserDefaults.standard.set(keys, forKey: defaultsKey)
    }

    static func remove(id: String) {
        var keys = all()
        guard keys.removeValue(forKey: id) != nil else { return }
        UserDefaults.standard.set(keys, forKey: defaultsKey)
    }

    private static func all() -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
    }
}

enum SSHFingerprint {
    static func fingerprint(openSSH: String) -> String {
        let parts = openSSH.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        let payload: Data
        if parts.count >= 2, let blob = Data(base64Encoded: String(parts[1])) {
            payload = blob
        } else {
            payload = Data(openSSH.utf8)
        }
        let digest = SHA256.hash(data: payload)
        let bytes = digest.withUnsafeBytes { Data($0) }
        let encoded = bytes.base64EncodedString()
            .trimmingCharacters(in: CharacterSet(charactersIn: "="))
        return "SHA256:\(encoded)"
    }
}

// MARK: - 主机指纹校验

fileprivate struct SSHHostKeySnapshot: Sendable {
    let canonical: String
    let fingerprint: String
}

fileprivate final class SSHHostKeyReviewBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: SSHHostKeySnapshot?

    func record(canonical: String, fingerprint: String) {
        lock.lock()
        if value == nil {
            value = SSHHostKeySnapshot(canonical: canonical, fingerprint: fingerprint)
        }
        lock.unlock()
    }

    func snapshot() -> SSHHostKeySnapshot? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

fileprivate final class SSHHostKeyValidatorDelegate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    private let expectedKey: String?
    private let review: SSHHostKeyReviewBox

    fileprivate init(expectedKey: String?, review: SSHHostKeyReviewBox) {
        self.expectedKey = expectedKey
        self.review = review
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let canonical = String(openSSHPublicKey: hostKey)
        if let expectedKey, expectedKey == canonical {
            validationCompletePromise.succeed(())
            return
        }
        review.record(canonical: canonical, fingerprint: SSHFingerprint.fingerprint(openSSH: canonical))
        validationCompletePromise.fail(SSHHostKeyFailure.reviewRequired)
    }
}

// MARK: - 连接超时/取消竞速

final class SSHCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

/// 连接结果、超时、取消三者先到先得；迟到的客户端会被 close 掉，避免泄漏。
private final class SSHConnectRaceBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var pending: Result<T, Error>?
    private var finished = false
    private var operation: Task<Void, Never>?

    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        if let pending {
            self.pending = nil
            lock.unlock()
            continuation.resume(with: pending)
        } else {
            self.continuation = continuation
            lock.unlock()
        }
    }

    func setOperation(_ task: Task<Void, Never>) {
        lock.lock()
        let done = finished
        if !done { operation = task }
        lock.unlock()
        if done { task.cancel() }
    }

    @discardableResult
    func succeed(_ value: T) -> Bool { finish(.success(value)) }

    @discardableResult
    func fail(_ error: Error) -> Bool { finish(.failure(error)) }

    func timeout() { _ = finish(.failure(SSHConnectFailure.timeout)) }
    func cancel() { _ = finish(.failure(SSHConnectFailure.cancelled)) }

    private func finish(_ result: Result<T, Error>) -> Bool {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return false
        }
        finished = true
        let cont = continuation
        continuation = nil
        let op = operation
        operation = nil
        if cont == nil { pending = result }
        lock.unlock()
        op?.cancel()
        cont?.resume(with: result)
        return true
    }
}

// MARK: - SSH Shell 会话（复用 SwiftTerm 终端面板）

private enum SSHSessionError: Error, LocalizedError {
    case unsupportedPlatform

    var errorDescription: String? {
        "当前系统版本不支持 SSH PTY 会话"
    }
}

private enum SSHAuthMaterial: @unchecked Sendable {
    case password(String)
    case ed25519(Crypto.Curve25519.Signing.PrivateKey)

    func makeMethod(username: String) -> SSHAuthenticationMethod {
        switch self {
        case .password(let password):
            return .passwordBased(username: username, password: password)
        case .ed25519(let key):
            return .ed25519(username: username, privateKey: key)
        }
    }
}

/// 一条真正的 SSH PTY 会话：Citadel 负责 SSH 传输/PTY 通道，输出喂给同一个 SwiftTerm 视图。
@MainActor
final class SSHSession: NSObject, ObservableObject, TerminalPaneSession {
    @Published private(set) var isConnected = false
    @Published private(set) var status = "未连接"

    weak var terminal: SwiftTerm.TerminalView?

    private var client: SSHClient?
    private var outbound: TTYStdinWriter?
    private var ptyTask: Task<Void, Never>?
    private var sessionID = 0
    private var hostLabel = ""

    private var lastCols = 0
    private var lastRows = 0
    private var desiredSize: (cols: Int, rows: Int)?
    private var sentSize: (cols: Int, rows: Int)?

    private enum Outgoing: Sendable {
        case bytes(Data)
        case resize(cols: Int, rows: Int)
    }

    /// 写链按顺序串起来：粘贴大段文本和窗口变化不能乱序，也不能并发写同一个 channel。
    private var writeTail: Task<Void, Never>?

    private var pendingInput = Data()
    private var inputFlush: DispatchWorkItem?

    /// 输出同样攒一帧再喂 SwiftTerm，避免每个 SSH 包都触发重绘
    private var pendingOutput = Data()
    private var outputFlush: DispatchWorkItem?

    func attach(_ view: SwiftTerm.TerminalView) {
        terminal = view
        view.terminalDelegate = self
        flushOutput()
        DispatchQueue.main.async { [weak view] in
            view?.becomeFirstResponder()
        }
        if lastCols > 0, lastRows > 0 {
            desiredSize = (lastCols, lastRows)
            applyDesiredSizeIfReady()
        }
    }

    func open(client: SSHClient, hostLabel: String) {
        if ptyTask != nil || self.client != nil { disconnect() }
        guard ptyTask == nil else { return }
        sessionID += 1
        let id = sessionID
        self.client = client
        self.hostLabel = hostLabel
        status = "正在打开 shell…"
        isConnected = false

        let initialCols = lastCols > 0 ? lastCols : 80
        let initialRows = lastRows > 0 ? lastRows : 24
        let ptyRequest = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: "xterm-256color",
            terminalCharacterWidth: initialCols,
            terminalRowHeight: initialRows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: .init([.ECHO: 1])
        )
        let environment = SSHChannelRequestEvent.EnvironmentRequest(
            wantReply: false,
            name: "LANG",
            value: "en_US.UTF-8"
        )

        ptyTask = Task { [weak self] in
            guard let self else { return }
            do {
                if #available(macOS 15.0, *) {
                    try await client.withPTY(ptyRequest, environment: [environment]) { inbound, outbound in
                        await self.ptyReady(id: id, writer: outbound,
                                            initialCols: initialCols, initialRows: initialRows)
                        for try await output in inbound {
                            if Task.isCancelled { break }
                            let data: Data
                            switch output {
                            case .stdout(let buffer), .stderr(let buffer):
                                data = Data(buffer.readableBytesView)
                            }
                            guard !data.isEmpty else { continue }
                            await self.enqueueOutput(data, id: id)
                        }
                    }
                } else {
                    throw SSHSessionError.unsupportedPlatform
                }
                await self.finishSession(id: id, status: "会话已结束 · 点“重连”", feed: nil)
            } catch is CancellationError {
                await self.finishSession(id: id, status: "已断开", feed: nil)
            } catch {
                await self.finishSession(
                    id: id,
                    status: "连接断开 · 点“重连”",
                    feed: "\r\n[连接断开] \(error.localizedDescription)\r\n"
                )
            }
        }
    }

    private func ptyReady(id: Int, writer: TTYStdinWriter, initialCols: Int, initialRows: Int) {
        guard sessionID == id else { return }
        outbound = writer
        isConnected = true
        status = hostLabel
        sentSize = (initialCols, initialRows)
        applyDesiredSizeIfReady()
    }

    private func finishSession(id: Int, status newStatus: String, feed: String?) {
        guard sessionID == id else { return }
        // 先作废旧会话代号，后面旧 Task 的收尾/写入回调不会再改状态
        sessionID += 1
        inputFlush?.cancel()
        inputFlush = nil
        pendingInput.removeAll()
        flushOutput()
        writeTail = nil
        outbound = nil
        isConnected = false
        status = newStatus
        if let feed { terminal?.feed(text: feed) }
        let closing = client
        client = nil
        ptyTask = nil
        if let closing {
            Task { try? await closing.close() }
        }
    }

    private func failSession(id: Int, error: Error) {
        guard sessionID == id else { return }
        finishSession(
            id: id,
            status: "连接断开 · 点“重连”",
            feed: "\r\n[写入失败] \(error.localizedDescription)\r\n"
        )
    }

    func send(bytes: ArraySlice<UInt8>) {
        guard isConnected, outbound != nil, !bytes.isEmpty else { return }
        pendingInput.append(contentsOf: bytes)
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
    }

    func send(text: String) {
        guard isConnected else { return }
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return }
        // 分片写入，避免一次塞进超大的 SSH channel data 帧
        let chunkSize = 32 * 1024
        var index = 0
        while index < bytes.count {
            let end = min(index + chunkSize, bytes.count)
            pendingInput.append(contentsOf: bytes[index..<end])
            flushInput()
            index = end
        }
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
        guard isConnected, outbound != nil, !pendingInput.isEmpty else { return }
        let data = pendingInput
        pendingInput.removeAll(keepingCapacity: true)
        enqueueWrite(.bytes(data))
    }

    private func enqueueWrite(_ item: Outgoing) {
        let previous = writeTail
        let id = sessionID
        writeTail = Task { [weak self] in
            await previous?.value
            guard let self, self.sessionID == id, let writer = self.outbound else { return }
            do {
                switch item {
                case .bytes(let data):
                    var buffer = ByteBufferAllocator().buffer(capacity: data.count)
                    buffer.writeBytes(data)
                    try await writer.write(buffer)
                case .resize(let cols, let rows):
                    try await writer.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
                }
            } catch {
                self.failSession(id: id, error: error)
            }
        }
    }

    private func applyDesiredSizeIfReady() {
        guard isConnected, outbound != nil, let size = desiredSize else { return }
        if let sentSize, sentSize == size {
            desiredSize = nil
            return
        }
        sentSize = size
        desiredSize = nil
        enqueueWrite(.resize(cols: size.cols, rows: size.rows))
    }

    private func enqueueOutput(_ data: Data, id: Int) {
        guard sessionID == id, !data.isEmpty else { return }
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
        guard terminal != nil, !pendingOutput.isEmpty else { return }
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

    func paste() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return }
        send(text: text)
    }

    func disconnect() {
        sessionID += 1
        inputFlush?.cancel()
        inputFlush = nil
        pendingInput.removeAll()
        flushOutput()
        writeTail = nil
        let closing = client
        client = nil
        outbound = nil
        ptyTask?.cancel()
        ptyTask = nil
        isConnected = false
        status = "已断开"
        if let closing {
            Task { try? await closing.close() }
        }
    }
}

extension SSHSession: @preconcurrency SwiftTerm.TerminalViewDelegate {
    func sizeChanged(source: SwiftTerm.TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0 else { return }
        guard newCols != lastCols || newRows != lastRows else { return }
        lastCols = newCols
        lastRows = newRows
        desiredSize = (newCols, newRows)
        applyDesiredSizeIfReady()
    }

    func setTerminalTitle(source: SwiftTerm.TerminalView, title: String) {}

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

// MARK: - Store

@MainActor
final class SSHStore: ObservableObject {
    static let connectTimeout: TimeInterval = 10
    private static let maxHosts = 30

    @Published private(set) var hosts: [SSHHostRecord] = []
    @Published private(set) var savedPasswordHosts: Set<String> = []
    @Published private(set) var savedKeyHosts: Set<String> = []
    @Published private(set) var session: SSHSession?
    @Published private(set) var connecting = false
    @Published private(set) var connectingHost: String?
    @Published var error: SSHErrorInfo?
    @Published var hostKeyReview: SSHHostKeyReview?

    private var connectGeneration = GenerationCounter()
    private var connectCancel: SSHCancelBox?
    /// 重连用的当次请求保持在内存里（可能含未保存的密码/私钥），断开/关闭后清空，不落盘。
    private var activeRequest: SSHConnectionRequest?

    init() {
        let loaded = SSHHostsStore.load()
        hosts = loaded
        refreshAllSavedFlags()
    }

    func hasSavedPassword(for record: SSHHostRecord) -> Bool {
        savedPasswordHosts.contains(record.credentialID)
    }

    func hasSavedKey(for record: SSHHostRecord) -> Bool {
        savedKeyHosts.contains(record.credentialID)
    }

    func hasSavedCredential(for record: SSHHostRecord) -> Bool {
        switch record.auth {
        case .password: return hasSavedPassword(for: record)
        case .privateKey: return hasSavedKey(for: record)
        }
    }

    func saveHost(_ request: SSHConnectionRequest) {
        let host = request.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = request.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty, (1...65535).contains(request.port), !username.isEmpty else {
            error = SSHErrorInfo(title: "主机信息不完整", detail: "请填写主机、有效端口和用户名。")
            return
        }
        remember(request)
    }

    private func refreshAllSavedFlags() {
        var passwords = Set<String>()
        var keys = Set<String>()
        for record in hosts {
            if SSHKeychain.hasPassword(id: record.credentialID) {
                passwords.insert(record.credentialID)
            }
            if SSHKeychain.hasKey(id: record.credentialID) {
                keys.insert(record.credentialID)
            }
        }
        savedPasswordHosts = passwords
        savedKeyHosts = keys
    }

    private func refreshSavedFlags(credentialID: String) {
        savedPasswordHosts.remove(credentialID)
        savedKeyHosts.remove(credentialID)
        if SSHKeychain.hasPassword(id: credentialID) {
            savedPasswordHosts.insert(credentialID)
        }
        if SSHKeychain.hasKey(id: credentialID) {
            savedKeyHosts.insert(credentialID)
        }
    }

    // MARK: 连接

    func connect(_ request: SSHConnectionRequest) async {
        guard !connecting else { return }
        let host = request.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let username = request.username.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            error = SSHErrorInfo(title: "主机为空", detail: "请输入 SSH 服务器 IP 或域名。")
            return
        }
        guard (1...65535).contains(request.port) else {
            error = SSHErrorInfo(title: "端口无效", detail: "SSH 端口必须在 1–65535 之间，默认 22。")
            return
        }
        guard !username.isEmpty else {
            error = SSHErrorInfo(title: "用户名为空", detail: "请输入登录用户名。")
            return
        }

        var normalized = request
        normalized.host = host
        normalized.username = username

        let material: SSHAuthMaterial
        do {
            material = try resolveAuth(normalized)
        } catch let info as SSHErrorInfo {
            error = info
            return
        } catch let caught {
            error = Self.classify(caught, host: host, port: normalized.port,
                                  username: username, auth: normalized.auth)
            return
        }

        let generation = connectGeneration.next()
        let cancel = SSHCancelBox()
        connectCancel = cancel
        connecting = true
        connectingHost = "\(username)@\(host):\(normalized.port)"
        error = nil
        defer {
            if connectGeneration.isCurrent(generation) {
                connecting = false
                connectingHost = nil
                connectCancel = nil
            }
        }

        let started = Date()
        let totalTimeout = Self.connectTimeout

        // IP 字面量先做 TCP 预检，把拒绝/不可达/超时在 SSH 握手前分开报清楚；域名会直接落到 SSH 解析。
        if let port16 = UInt16(exactly: normalized.port) {
            let outcome = await PortProbe.check(host: host, port: port16, timeout: totalTimeout)
            guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else { return }
            switch outcome {
            case .open, .failed:
                break
            case .refused:
                error = SSHErrorInfo(
                    title: "连接被拒绝",
                    detail: "\(host):\(normalized.port) 拒绝了连接。确认服务器 sshd 已启动、端口正确，且防火墙允许 SSH。")
                return
            case .timeout:
                error = SSHErrorInfo(
                    title: "连接超时",
                    detail: "\(host) 在 \(Int(totalTimeout)) 秒内没有响应。确认服务器在线，并与手机连接在同一个网络。")
                return
            case .unreachable:
                error = SSHErrorInfo(
                    title: "主机不可达",
                    detail: "无法访问 \(host)。确认 IP 没写错，手机和服务器在同一个局域网。")
                return
            }
        }

        let remaining = max(0.2, totalTimeout - Date().timeIntervalSince(started))
        let hostKeyID = SSHHostKeyStore.hostID(host: host, port: normalized.port)
        let expectedKey = SSHHostKeyStore.load(id: hostKeyID)
        let reviewBox = SSHHostKeyReviewBox()
        let validatorDelegate = SSHHostKeyValidatorDelegate(expectedKey: expectedKey, review: reviewBox)
        let validator = SSHHostKeyValidator.custom(validatorDelegate)

        do {
            let client = try await Self.connectClient(seconds: remaining, cancel: cancel) {
                let method = material.makeMethod(username: username)
                return try await SSHClient.connect(
                    host: host,
                    port: normalized.port,
                    authenticationMethod: method,
                    hostKeyValidator: validator,
                    reconnect: .never,
                    algorithms: .all,
                    connectTimeout: .seconds(10)
                )
            }
            guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else {
                try? await client.close()
                return
            }
            persistCredentials(for: normalized)
            remember(normalized)
            activeRequest = normalized
            let newSession = SSHSession()
            session = newSession
            newSession.open(client: client, hostLabel: "\(username)@\(host)")
        } catch {
            guard connectGeneration.isCurrent(generation), !cancel.isCancelled else { return }
            if let snapshot = reviewBox.snapshot() {
                hostKeyReview = SSHHostKeyReview(
                    host: host,
                    port: normalized.port,
                    isChange: expectedKey != nil,
                    oldFingerprint: expectedKey.map(SSHFingerprint.fingerprint(openSSH:)),
                    newFingerprint: snapshot.fingerprint,
                    newOpenSSHKey: snapshot.canonical,
                    request: normalized
                )
                return
            }
            if let failure = error as? SSHConnectFailure, failure == .cancelled { return }
            self.error = Self.classify(error, host: host, port: normalized.port,
                                       username: username, auth: normalized.auth)
        }
    }

    private static func connectClient(
        seconds: TimeInterval,
        cancel: SSHCancelBox,
        operation: @escaping @Sendable () async throws -> SSHClient
    ) async throws -> SSHClient {
        if cancel.isCancelled { throw SSHConnectFailure.cancelled }
        let box = SSHConnectRaceBox<SSHClient>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.install(continuation)
                let op = Task {
                    do {
                        let client = try await operation()
                        if !box.succeed(client) {
                            // 超时/取消后迟到的连接：没人要了，立刻关掉
                            try? await client.close()
                        }
                    } catch {
                        _ = box.fail(error)
                    }
                }
                box.setOperation(op)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(seconds, 0.05)) {
                    box.timeout()
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    private func resolveAuth(_ request: SSHConnectionRequest) throws -> SSHAuthMaterial {
        switch request.auth {
        case .password:
            let saved = SSHKeychain.loadPassword(id: request.credentialID)
            let password = request.password.isEmpty ? (saved ?? "") : request.password
            guard !password.isEmpty else {
                throw SSHErrorInfo(title: "缺少密码", detail: "请输入密码，或从已保存密码的主机进入。")
            }
            return .password(password)
        case .privateKey:
            let trimmed = request.privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
            let saved = trimmed.isEmpty ? SSHKeychain.loadKey(id: request.credentialID) : nil
            let keyText = trimmed.isEmpty ? (saved?.privateKey ?? "") : trimmed
            let passphrase = trimmed.isEmpty ? (saved?.passphrase ?? "") : request.keyPassphrase
            guard !keyText.isEmpty else {
                throw SSHErrorInfo(
                    title: "缺少私钥",
                    detail: "粘贴或导入 OpenSSH Ed25519 私钥（-----BEGIN OPENSSH PRIVATE KEY-----），或从已保存私钥的主机进入。")
            }
            do {
                let key = try Crypto.Curve25519.Signing.PrivateKey(
                    sshEd25519: keyText,
                    decryptionKey: passphrase.isEmpty ? nil : Data(passphrase.utf8)
                )
                return .ed25519(key)
            } catch {
                let raw = String(describing: error)
                if raw.contains("missingDecryptionKey") {
                    throw SSHErrorInfo(
                        title: "私钥需要口令",
                        detail: "这把私钥受口令保护，请填写私钥口令后再连接。")
                }
                if raw.contains("unsupportedCipher") || raw.contains("unsupportedKDF")
                    || raw.contains("unsupportedFeature") {
                    throw SSHErrorInfo(
                        title: "私钥格式不受支持",
                        detail: "仅支持 OpenSSH Ed25519 私钥，加密方式需为 none、aes128-ctr 或 aes256-ctr。可用 ssh-keygen -p 转换。")
                }
                if !passphrase.isEmpty {
                    throw SSHErrorInfo(
                        title: "私钥无法解析",
                        detail: "请确认私钥内容完整且口令正确。仅支持未加密或 aes-ctr 加密的 Ed25519 OpenSSH 私钥。")
                }
                throw SSHErrorInfo(
                    title: "私钥无法解析",
                    detail: "请确认粘贴的是完整的 OpenSSH Ed25519 私钥（-----BEGIN OPENSSH PRIVATE KEY-----）。ECDSA/RSA 或 PEM 旧格式暂不支持。")
            }
        }
    }

    private func persistCredentials(for request: SSHConnectionRequest) {
        let id = request.credentialID
        switch request.auth {
        case .password:
            if request.savePassword {
                if !request.password.isEmpty {
                    SSHKeychain.savePassword(request.password, id: id)
                }
            } else {
                SSHKeychain.deletePassword(id: id)
            }
            SSHKeychain.deleteKey(id: id)
        case .privateKey:
            if request.saveKey {
                let trimmed = request.privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    SSHKeychain.saveKey(
                        SSHStoredKey(privateKey: trimmed, passphrase: request.keyPassphrase),
                        id: id
                    )
                }
            } else {
                SSHKeychain.deleteKey(id: id)
            }
            SSHKeychain.deletePassword(id: id)
        }
        refreshSavedFlags(credentialID: id)
    }

    private func remember(_ request: SSHConnectionRequest) {
        let record = SSHHostRecord(
            host: request.host,
            port: request.port,
            username: request.username,
            auth: request.auth,
            lastUsed: Date()
        )
        hosts.removeAll { $0.id == record.id }
        hosts.insert(record, at: 0)
        if hosts.count > Self.maxHosts {
            hosts = Array(hosts.prefix(Self.maxHosts))
        }
        SSHHostsStore.save(hosts)
        refreshSavedFlags(credentialID: record.credentialID)
    }

    func forget(_ record: SSHHostRecord) {
        hosts.removeAll { $0.id == record.id }
        SSHHostsStore.save(hosts)
        SSHKeychain.deletePassword(id: record.credentialID)
        SSHKeychain.deleteKey(id: record.credentialID)
        SSHHostKeyStore.remove(id: record.hostKeyID)
        refreshSavedFlags(credentialID: record.credentialID)
        if let active = activeRequest,
           active.host.lowercased() == record.host.lowercased(),
           active.port == record.port,
           active.username == record.username {
            activeRequest = nil
        }
    }

    // MARK: 取消 / 主机指纹确认 / 断开

    func cancelConnect() {
        guard connecting else { return }
        connectGeneration.invalidate()
        connectCancel?.cancel()
        connectCancel = nil
        connecting = false
        connectingHost = nil
    }

    func dismissError() {
        error = nil
    }

    func cancelHostKeyReview() {
        hostKeyReview = nil
    }

    func trustPendingHostKey() {
        guard let review = hostKeyReview else { return }
        hostKeyReview = nil
        let hostKeyID = SSHHostKeyStore.hostID(host: review.host, port: review.port)
        SSHHostKeyStore.save(openSSH: review.newOpenSSHKey, id: hostKeyID)
        let request = review.request
        Task { await connect(request) }
    }

    var canReconnect: Bool {
        activeRequest != nil
    }

    /// 当前会话的 user@host:port，仅内存，用于终端底栏显示。
    var activeLabel: String? {
        activeRequest.map { "\($0.username)@\($0.host):\($0.port)" }
    }

    /// 终端里的「重连」：沿用本次会话的请求（含未保存凭据，仅内存）。
    func reconnect() {
        guard !connecting, let request = activeRequest else { return }
        Task { await connect(request) }
    }

    /// 主动断开连接但保留终端画面（可重连）。
    func disconnectSession() {
        session?.disconnect()
    }

    /// 返回主机列表 / 关闭页面：断开并清掉内存中的请求与弹窗状态。
    func closeSession() {
        cancelConnect()
        session?.disconnect()
        session = nil
        activeRequest = nil
        hostKeyReview = nil
        error = nil
    }

    func close() {
        closeSession()
    }

    // MARK: 错误分类

    static func classify(_ error: Error, host: String, port: Int,
                         username: String, auth: SSHAuthKind) -> SSHErrorInfo {
        if let failure = error as? SSHConnectFailure {
            switch failure {
            case .timeout:
                return timeoutInfo(host: host, port: port)
            case .cancelled:
                return SSHErrorInfo(title: "已取消", detail: "连接已取消。")
            }
        }
        if let unknown = error as? SocketAddressError.UnknownHost {
            return SSHErrorInfo(
                title: "无法解析主机名",
                detail: "找不到 \(unknown.host)（\(unknown.errorDescription)）。检查主机名拼写，或改用 IP。")
        }
        if let channel = error as? ChannelError, case .connectTimeout = channel {
            return timeoutInfo(host: host, port: port)
        }
        if let io = error as? IOError {
            switch io.errnoCode {
            case ECONNREFUSED:
                return SSHErrorInfo(
                    title: "连接被拒绝",
                    detail: "\(host):\(port) 拒绝了连接。确认服务器 sshd 已启动、端口正确，且防火墙允许 SSH。")
            case ETIMEDOUT:
                return timeoutInfo(host: host, port: port)
            case EHOSTUNREACH, ENETUNREACH:
                return SSHErrorInfo(
                    title: "主机不可达",
                    detail: "无法访问 \(host)。确认 IP 没写错，手机和服务器在同一个局域网。")
            case ECONNRESET, EPIPE:
                return SSHErrorInfo(
                    title: "连接被中断",
                    detail: "\(host):\(port) 在握手过程中断开了连接。确认中间没有防火墙/代理拦截，或服务器允许 SSH。")
            default:
                break
            }
        }
        if error is AuthenticationFailed {
            return authFailure(username: username, host: host, auth: auth)
        }
        if let sshError = error as? SSHClientError {
            switch sshError {
            case .allAuthenticationOptionsFailed,
                 .unsupportedPasswordAuthentication,
                 .unsupportedPrivateKeyAuthentication:
                return authFailure(username: username, host: host, auth: auth)
            case .unsupportedHostBasedAuthentication:
                return SSHErrorInfo(
                    title: "登录失败",
                    detail: "服务器只接受 hostbased 认证，当前不支持。")
            case .channelCreationFailed:
                return SSHErrorInfo(
                    title: "无法打开终端会话",
                    detail: "SSH 已连接，但服务器没有接受会话通道。确认服务器允许 shell/PTY。")
            }
        }
        if let citadel = error as? CitadelError {
            switch citadel {
            case .unauthorized:
                return authFailure(username: username, host: host, auth: auth)
            case .channelFailure, .channelCreationFailed:
                return SSHErrorInfo(
                    title: "无法打开终端会话",
                    detail: "SSH 已连接，但服务器拒绝了 PTY/shell 请求。确认服务器没有禁用 shell。")
            default:
                return SSHErrorInfo(title: "SSH 连接失败", detail: "\(citadel)")
            }
        }
        if let nio = error as? NIOSSHError {
            if nio.type == .unsupportedVersion {
                return SSHErrorInfo(
                    title: "服务器协议不兼容",
                    detail: "\(host):\(port) 返回的 SSH 协议版本不受支持。确认连接的是 SSH 服务而不是别的端口。")
            }
            if nio.type == .keyExchangeNegotiationFailure {
                return SSHErrorInfo(
                    title: "SSH 算法协商失败",
                    detail: "服务器与客户端没有共同支持的密钥交换/加密算法。尝试升级服务器 OpenSSH。")
            }
            if nio.type == .invalidExchangeHashSignature {
                return SSHErrorInfo(
                    title: "主机验证失败",
                    detail: "服务器主机密钥签名校验失败，连接已终止。")
            }
            return SSHErrorInfo(title: "SSH 握手失败", detail: "\(nio)")
        }

        let raw = error.localizedDescription
        let lower = String(describing: error).lowercased() + " " + raw.lowercased()
        if lower.contains("authentication") || lower.contains("userauth") || lower.contains("auth failed") {
            return authFailure(username: username, host: host, auth: auth)
        }
        if lower.contains("timeout") || lower.contains("timed out") {
            return timeoutInfo(host: host, port: port)
        }
        if lower.contains("refused") {
            return SSHErrorInfo(
                title: "连接被拒绝",
                detail: "\(host):\(port) 拒绝了连接。确认服务器 sshd 已启动、端口正确，且防火墙允许 SSH。")
        }
        if lower.contains("unreachable") || lower.contains("no route") {
            return SSHErrorInfo(
                title: "主机不可达",
                detail: "无法访问 \(host)。确认 IP 没写错，手机和服务器在同一个局域网。")
        }
        if lower.contains("resolve") || lower.contains("nodename") || lower.contains("hostname")
            || lower.contains("name or service") {
            return SSHErrorInfo(
                title: "无法解析主机名",
                detail: "找不到 \(host)。检查主机名拼写，或改用 IP。")
        }
        if lower.contains("disconnected") || lower.contains("clienthandshakehandler") {
            return SSHErrorInfo(
                title: "SSH 握手阶段断开",
                detail: "已连到 \(host):\(port)，但 SSH 握手未完成，服务器主动关闭了连接。此错误不能单独判断是密钥交换、主机密钥校验还是登录认证；请检查服务器 sshd 日志，并确认服务器允许密码认证及双方存在兼容的 SSH 算法。原始错误：\(raw)")
        }
        return SSHErrorInfo(
            title: "连接失败",
            detail: "\(raw)\n(\(String(describing: type(of: error))))")
    }

    private static func timeoutInfo(host: String, port: Int) -> SSHErrorInfo {
        SSHErrorInfo(
            title: "连接超时",
            detail: "\(Int(connectTimeout)) 秒内没有完成连接。确认 \(host):\(port) 在线、SSH 服务已启动，且手机与服务器在同一个网络。")
    }

    private static func authFailure(username: String, host: String, auth: SSHAuthKind) -> SSHErrorInfo {
        switch auth {
        case .password:
            return SSHErrorInfo(
                title: "登录失败",
                detail: "\(username)@\(host) 拒绝了密码登录。检查用户名和密码；若服务器只允许密钥登录，请改用私钥。")
        case .privateKey:
            return SSHErrorInfo(
                title: "登录失败",
                detail: "\(username)@\(host) 拒绝了私钥登录。确认对应公钥已加入服务器 ~/.ssh/authorized_keys，且用户名正确。")
        }
    }
}
