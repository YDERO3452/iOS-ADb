import ADBKit
import AMSMB2
import Crypto
import Darwin
import Foundation
import Network
import Security
import UIKit

// MARK: - SMB 局域网文件（AMSMB2 / libsmb2）
//
// 手机访问内网电脑 SMB 共享，找贴片机配置文件：预览、下载、分享导出。
// 密码只存 Keychain，绝不进 UserDefaults / 日志。

struct SmbDiscoveredHost: Identifiable, Hashable {
    var name: String
    var address: String = ""
    var isBonjour: Bool = false

    var id: String { address.isEmpty ? "name:\(name.lowercased())" : address }
    var connectHost: String { address.isEmpty ? name : address }
    var hasName: Bool { !name.isEmpty && name != address }
    var displayName: String {
        if !name.isEmpty && name != address { return name }
        if !address.isEmpty { return address }
        return name.isEmpty ? "未命名设备" : name
    }
    var subtitle: String {
        if hasName, !address.isEmpty { return address }
        return isBonjour ? "Bonjour 发现" : "文件共享"
    }
}

/// 浏览 mDNS 的 _smb._tcp / _workstation._tcp 并解析 IPv4，
/// 用来和 WS-Discovery / NetBIOS / 445 扫描结果按 IP 合并去重。
final class SmbBonjourScan: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private static let serviceTypes = ["_smb._tcp.", "_workstation._tcp."]
    private var browsers: [NetServiceBrowser] = []
    private var services: [String: NetService] = [:]
    private var found: [String: (name: String, address: String)] = [:]
    private var stopped = false
    private let onUpdate: ([SmbDiscoveredHost]) -> Void
    /// 本地网络权限被拒（-65570）时通知列表页给明确失败提示。
    var onDenied: (() -> Void)?

    init(onUpdate: @escaping ([SmbDiscoveredHost]) -> Void) {
        self.onUpdate = onUpdate
        super.init()
    }

    func start() {
        for type in Self.serviceTypes {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browser.searchForServices(ofType: type, inDomain: "local.")
            browsers.append(browser)
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        browsers.forEach { $0.stop() }
        browsers.forEach { $0.delegate = nil }
        browsers.removeAll()
        services.values.forEach { $0.stop() }
        services.removeAll()
        found.removeAll()
    }

    private static func normalizedType(_ raw: String) -> String {
        var value = raw.lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        return value
    }

    private static func key(for service: NetService) -> String {
        "\(normalizedType(service.type))|\(service.name.lowercased())"
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService,
                           moreComing: Bool) {
        guard !stopped else { return }
        let key = Self.key(for: service)
        if found[key] == nil {
            found[key] = (service.name, "")
            service.delegate = self
            services[key] = service
            service.resolve(withTimeout: 1.6)
            emit()
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService,
                           moreComing: Bool) {
        guard !stopped else { return }
        let key = Self.key(for: service)
        if found.removeValue(forKey: key) != nil {
            services[key]?.stop()
            services.removeValue(forKey: key)
            emit()
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        // 本地网络权限被拒或广播失败：其他发现方式仍会继续，不在这里中断。
        if let code = errorDict[NetService.errorCode]?.intValue, code == -65570 {
            onDenied?()
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard !stopped, let dataList = sender.addresses else { return }
        guard let ip = dataList.compactMap({ BonjourHarvest.ipv4(from: $0) }).first else { return }
        let key = Self.key(for: sender)
        guard var entry = found[key] else { return }
        entry.address = ip
        found[key] = entry
        emit()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        // 解析失败保留服务名，仍可手动点选。
    }

    private func emit() {
        guard !stopped else { return }
        let hosts = found.values.map {
            SmbDiscoveredHost(name: $0.name, address: $0.address, isBonjour: true)
        }
        onUpdate(hosts)
    }
}

struct SmbRecent: Codable, Identifiable, Hashable {
    var host: String
    var port: Int
    var username: String
    var domain: String
    var anonymous: Bool
    /// 用户直接填写的共享名（服务器不允许枚举共享或隐藏共享时用）；nil 表示走共享列表。
    var share: String? = nil
    var id: String { "\(host):\(port)/\(username)/\(share ?? "")" }
    var label: String {
        let base = anonymous ? "\(host)（匿名）" : "\(username)@\(host)"
        if let share, !share.isEmpty { return "\(base)/\(share)" }
        return base
    }
}

struct SmbShare: Identifiable, Hashable {
    var name: String
    var comment: String
    var id: String { name }
}

struct SmbEntry: Identifiable, Hashable {
    var name: String
    var isDirectory: Bool
    var size: Int64
    var modified: Date?
    var id: String { name }

    var ext: String { (name as NSString).pathExtension.lowercased() }
    var isConfigFile: Bool { SmbStore.configExtensions.contains(ext) }
    var isTextFile: Bool { SmbStore.textExtensions.contains(ext) }
}

struct SmbErrorInfo: Identifiable {
    var title: String
    var detail: String
    /// 免密进不去、确实需要账号时才展开账号表单。
    var requiresCredentials: Bool = false
    var id: String { title + detail }
}

enum SmbSort: String, CaseIterable {
    case name = "名称"
    case modified = "时间"
    case size = "大小"
}

enum SmbConnectFailure: Error, Equatable {
    case timeout
    case cancelled
}

/// 一次性完成的异步竞速盒：连接结果、超时、取消三者先到先得，避免回调重复 resume。
final class SmbConnectRaceBox<T>: @unchecked Sendable {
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

    func succeed(_ value: T) { finish(.success(value)) }
    func fail(_ error: Error) { finish(.failure(error)) }
    func timeout() { finish(.failure(SmbConnectFailure.timeout)) }
    func cancel() { finish(.failure(SmbConnectFailure.cancelled)) }

    private func finish(_ result: Result<T, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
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
    }
}

/// 下载取消标记：progress 回调在 AMSMB2 的队列上跑，不能碰 MainActor 状态。
final class SmbCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var pausedForBackground = false
    func cancel() {
        lock.lock()
        cancelled = true
        pausedForBackground = false
        lock.unlock()
    }
    /// 后台宽限期用完：停止读取但保留 .part，回到前台后可续传。
    func pauseForBackground() {
        lock.lock()
        cancelled = true
        pausedForBackground = true
        lock.unlock()
    }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    var wasPausedForBackground: Bool {
        lock.lock(); defer { lock.unlock() }; return pausedForBackground
    }
}

/// 大文件下载/续传的本地错误，和远端 SMB 错误分开提示。
enum SmbDownloadError: LocalizedError {
    case incomplete(received: Int64, expected: Int64)
    case localIO(String)

    var errorDescription: String? {
        switch self {
        case let .incomplete(received, expected):
            let got = ByteCountFormatter.string(fromByteCount: received, countStyle: .file)
            let want = ByteCountFormatter.string(fromByteCount: expected, countStyle: .file)
            return "连接提前结束：收到 \(got) / \(want)，重新点「下载」可继续。"
        case let .localIO(message):
            return "写入本机存储失败：\(message)"
        }
    }
}

/// 断点续传元数据：远端大小/修改时间对不上就丢弃旧 .part，避免把旧内容拼进新文件。
private struct SmbPartialMeta: Codable {
    var size: Int64
    var modified: TimeInterval?

    func matches(_ entry: SmbEntry) -> Bool {
        guard size == entry.size else { return false }
        switch (modified, entry.modified) {
        case let (a?, b?):
            return abs(a - b.timeIntervalSince1970) < 1
        case (nil, nil):
            return true
        default:
            return false
        }
    }
}

/// 半成品存放目录：藏 Application Support，不进「文件」App；完成后原子移动到 Documents。
enum SmbPartialStore {
    private static let folderName = "SmbDownloads"

    static func directory() throws -> URL {
        let fm = FileManager.default
        let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.temporaryDirectory
        let dir = base.appendingPathComponent(folderName, isDirectory: true)
        var isDirectory: ObjCBool = false
        if !fm.fileExists(atPath: dir.path, isDirectory: &isDirectory) {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    /// 按连接身份 + 远端路径生成稳定键；SHA256 跨启动稳定（不能用 Hasher）。
    static func identityKey(host: String, port: Int, domain: String,
                            username: String, anonymous: Bool,
                            share: String, path: String) -> String {
        let raw = [
            host, String(port), domain, username, String(anonymous), share, path,
        ].joined(separator: "\u{1f}")
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", Int($0)) }.joined()
    }

    /// 校验旧半成品并返回起始偏移；元数据不符/文件损坏时清理后从 0 开始。
    static func preparePartial(key: String, entry: SmbEntry) throws
        -> (partURL: URL, metaURL: URL, startOffset: Int64)
    {
        let fm = FileManager.default
        let dir = try directory()
        let partURL = dir.appendingPathComponent(key + ".part")
        let metaURL = dir.appendingPathComponent(key + ".json")
        let newMeta = SmbPartialMeta(
            size: entry.size, modified: entry.modified?.timeIntervalSince1970)

        var start: Int64 = 0
        if let data = try? Data(contentsOf: metaURL),
           let existing = try? JSONDecoder().decode(SmbPartialMeta.self, from: data),
           existing.matches(entry),
           let attrs = try? fm.attributesOfItem(atPath: partURL.path),
           let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
           fileSize >= 0, fileSize <= entry.size {
            start = fileSize
        } else {
            // 内部清理：旧半成品已无法安全续传，删掉重下。
            try? fm.removeItem(at: partURL)
            try? fm.removeItem(at: metaURL)
        }

        let metaData = try JSONEncoder().encode(newMeta)
        try metaData.write(to: metaURL, options: .atomic)
        if !fm.fileExists(atPath: partURL.path) {
            guard fm.createFile(atPath: partURL.path, contents: nil) else {
                throw SmbDownloadError.localIO("无法创建临时下载文件")
            }
        }
        return (partURL, metaURL, start)
    }
}

/// AMSMB2 `contents(atPath:offset:fetchedData:)` 的写盘回调目标。
/// 回调在 AMSMB2 队列上串行执行，仍然加锁方便主线程读字节数/错误。
final class SmbPartSink: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?
    private var _bytes: Int64
    private var _total: Int64 = 0
    private var _error: Error?

    init(url: URL, startOffset: Int64) throws {
        let handle = try FileHandle(forWritingTo: url)
        try handle.seek(toOffset: UInt64(startOffset))
        self.handle = handle
        self._bytes = startOffset
    }

    var bytes: Int64 {
        lock.lock(); defer { lock.unlock() }; return _bytes
    }

    var total: Int64 {
        lock.lock(); defer { lock.unlock() }; return _total
    }

    var error: Error? {
        lock.lock(); defer { lock.unlock() }; return _error
    }

    func noteTotal(_ value: Int64) {
        guard value > 0 else { return }
        lock.lock()
        if _total != value { _total = value }
        lock.unlock()
    }

    func append(_ data: Data) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let handle else {
            throw SmbDownloadError.localIO("临时下载文件已关闭")
        }
        try handle.write(contentsOf: data)
        _bytes += Int64(data.count)
    }

    func fail(_ error: Error) {
        lock.lock()
        if _error == nil { _error = error }
        lock.unlock()
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if let handle {
            try? handle.close()
            self.handle = nil
        }
    }
}

/// 用 AMSMB2 的块回调流式读远端文件，从指定 offset 续读，不把整个文件放进内存。
enum SmbStreamReader {
    static func read(
        manager: SMB2Manager,
        path: String,
        offset: Int64,
        sink: SmbPartSink,
        cancel: SmbCancelBox,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            manager.contents(
                atPath: path,
                offset: offset,
                fetchedData: { _, total, data in
                    if cancel.isCancelled { return false }
                    sink.noteTotal(total)
                    do {
                        try sink.append(data)
                    } catch {
                        sink.fail(SmbDownloadError.localIO(error.localizedDescription))
                        return false
                    }
                    onProgress(sink.bytes, total)
                    return !cancel.isCancelled
                },
                completionHandler: { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let writeError = sink.error {
                        continuation.resume(throwing: writeError)
                    } else {
                        continuation.resume(returning: ())
                    }
                }
            )
        }
    }
}

/// 进度回调节流：避免大文件下载时高频回调刷爆 MainActor。
final class SmbThrottleBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lastEmit: TimeInterval = 0
    func shouldEmit(interval: TimeInterval = 0.1) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSinceReferenceDate
        guard now - lastEmit >= interval else { return false }
        lastEmit = now
        return true
    }
}

struct SmbPackItem: Sendable {
    let remotePath: String
    let relativePath: String
    let size: Int64
}

private struct SmbPackScanNode {
    let remote: String
    let relative: String
    let isDirectory: Bool
    let size: Int64
    var depth: Int = 0
}

struct SmbPackPlan: Identifiable, Sendable {
    let id = UUID()
    let title: String
    let rootPath: String
    let items: [SmbPackItem]
    /// zip 内要保留的空目录（相对路径），否则空子目录结构会丢。
    let directories: [String]
    let totalBytes: Int64

    /// 超过任一阈值先弹确认，避免误点大目录把流量和存储跑满。
    static let largeFileCount = 100
    static let largeByteLimit: Int64 = 100 * 1024 * 1024

    var isLarge: Bool {
        items.count >= Self.largeFileCount || totalBytes >= Self.largeByteLimit
    }

    var summary: String {
        let size = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
        return "共 \(items.count) 个文件，约 \(size)"
    }
}

struct SmbPackProgress: Equatable {
    enum Phase: Equatable { case scanning, downloading, zipping }
    var title: String
    var phase: Phase
    var currentItem: String = ""
    var filesDone: Int = 0
    var filesTotal: Int = 0
    var bytesDone: Int64 = 0
    var bytesTotal: Int64 = 0

    var fraction: Double {
        if bytesTotal > 0 { return min(1, Double(bytesDone) / Double(bytesTotal)) }
        if filesTotal > 0 { return min(1, Double(filesDone) / Double(filesTotal)) }
        return 0
    }
}

// MARK: - Keychain

enum SmbKeychain {
    private static let service = "adb.smb"

    private static func query(host: String, username: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: "\(host)\u{1f}\(username)",
        ]
    }

    static func save(password: String, host: String, username: String) {
        var q = query(host: host, username: username)
        SecItemDelete(q as CFDictionary)
        q[kSecValueData as String] = Data(password.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(q as CFDictionary, nil)
    }

    static func load(host: String, username: String) -> String? {
        var q = query(host: host, username: username)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(host: String, username: String) {
        SecItemDelete(query(host: host, username: username) as CFDictionary)
    }
}

// MARK: - Store

@MainActor
final class SmbStore: ObservableObject {
    /// 贴片机/配置类扩展名（核心过滤清单）
    static let configExtensions: Set<String> = [
        "txt", "ini", "cfg", "conf", "config", "xml", "json", "csv", "log",
        "dat", "plist", "properties", "yaml", "yml", "md", "sh", "bat",
        "smt", "pos", "mnt", "job", "prg", "nc", "gcode",
    ]
    static let textExtensions: Set<String> = configExtensions.union([
        "text", "rtf", "html", "htm", "tsv", "sql", "py", "js", "swift",
        "c", "h", "cpp", "java", "kt", "toml", "env", "inf", "reg", "lst",
    ])

    // 发现
    @Published var discovered: [SmbDiscoveredHost] = []
    @Published var scanning = false
    @Published var scanFinished = false
    @Published var scanProgress: Double = 0
    @Published var scanScanned = 0
    @Published var scanTotal = 0
    @Published var scanMessage: String?
    @Published var scanDenied = false
    @Published var recents: [SmbRecent] = []
    @Published var favorites: [SmbRecent] = []

    // 连接
    @Published var connecting = false
    @Published var connectingHost: String?
    @Published var connected: SmbRecent?
    /// 连接到的电脑显示名（Windows 网络列表里看到的名字），没有则回落到 IP。
    @Published var connectedTitle: String?
    @Published var shares: [SmbShare] = []
    @Published var activeShare: String?
    @Published var currentPath = "/"
    @Published var entries: [SmbEntry] = []
    @Published var loadingDirectory = false
    @Published var error: SmbErrorInfo?

    // 下载
    @Published var downloadingName: String?
    @Published var downloadProgress: Double = 0
    @Published var downloadBytesDone: Int64 = 0
    @Published var downloadBytesTotal: Int64 = 0
    @Published var downloadResumed = false
    private var downloadBox: SmbCancelBox?
    private var downloadTask: Task<URL?, Never>?
    private var downloadBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    // 文件夹打包下载
    @Published var packProgress: SmbPackProgress?
    @Published var pendingPack: SmbPackPlan?
    private var packBox: SmbCancelBox?
    private var packing = false

    private var manager: SMB2Manager?
    private var scanGeneration = GenerationCounter()
    private var scanCancel: SmbCancelBox?
    private var scanTask: Task<Void, Never>?
    private var bonjourScan: SmbBonjourScan?
    private var bonjourFound: [SmbDiscoveredHost] = []
    private var subnetFound: [String] = []
    private var netbiosNames: [String: String] = [:]
    private var wsdNames: [String: String] = [:]
    private var llmnrNames: [String: String] = [:]
    private var dnsNames: [String: String] = [:]
    private var connectGeneration = GenerationCounter()
    private var connectCancel: SmbCancelBox?
    /// 目录加载代次：快速切换目录时旧请求晚返回不能覆盖新目录。
    private var directoryGeneration = 0
    private static let recentsKey = "smb.recents.v1"
    private static let favoritesKey = "smb.favorites.v1"
    /// 连接阶段保持 10 秒快速失败；下载/打包阶段放宽单个 SMB 请求的等待上限，
    /// 否则 929MB 这类大文件在慢链路上按块读取时容易触发超时。
    private static let connectTimeout: TimeInterval = 10
    private static let transferTimeout: TimeInterval = 120

    /// 后台宽限期：iOS 不允许第三方 SMB socket 长期后台运行，
    /// 这里在系统允许的时间内继续下，到期暂停并保留 .part 供回前台续传。
    private func beginDownloadBackgroundTask(box: SmbCancelBox) {
        endDownloadBackgroundTask()
        downloadBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "SMB 下载"
        ) { [weak self, box] in
            box.pauseForBackground()
            Task { @MainActor [weak self] in
                self?.endDownloadBackgroundTask()
            }
        }
    }

    private func endDownloadBackgroundTask() {
        guard downloadBackgroundTask != .invalid else { return }
        let task = downloadBackgroundTask
        downloadBackgroundTask = .invalid
        UIApplication.shared.endBackgroundTask(task)
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.recentsKey),
           let list = try? JSONDecoder().decode([SmbRecent].self, from: data) {
            recents = list
        }
        if let data = UserDefaults.standard.data(forKey: Self.favoritesKey),
           let list = try? JSONDecoder().decode([SmbRecent].self, from: data) {
            favorites = list
        }
    }

    // MARK: 发现（WS-Discovery + NetBIOS + LLMNR + Bonjour/mDNS + 网段 445 并发扫描）

    private enum ScanUpdate: Sendable {
        case subnet([String])
        case netbios([String: String])
        case wsd([String: String])
        case llmnr([String: String])
    }

    func startScan() {
        stopScan()
        discovered = []
        scanFinished = false
        scanProgress = 0
        scanScanned = 0
        scanTotal = 0
        scanMessage = nil
        scanDenied = false
        bonjourFound = []
        subnetFound = []
        netbiosNames = [:]
        wsdNames = [:]
        llmnrNames = [:]
        dnsNames = [:]
        scanning = true
        let generation = scanGeneration.next()
        let cancel = SmbCancelBox()
        scanCancel = cancel

        let bonjour = SmbBonjourScan { [weak self] hosts in
            Task { @MainActor [weak self] in
                guard let self, self.scanGeneration.isCurrent(generation) else { return }
                self.bonjourFound = hosts
                self.mergeDiscovered()
            }
        }
        bonjour.onDenied = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.scanGeneration.isCurrent(generation) else { return }
                self.scanDenied = true
                self.mergeDiscovered()
            }
        }
        bonjourScan = bonjour
        bonjour.start()

        scanTask = Task { [weak self] in
            await self?.runScan(generation: generation, cancel: cancel)
        }
    }

    func stopScan() {
        let wasScanning = scanning
        scanGeneration.invalidate()
        scanCancel?.cancel()
        scanCancel = nil
        scanTask?.cancel()
        scanTask = nil
        bonjourScan?.stop()
        bonjourScan = nil
        scanning = false
        if wasScanning {
            scanFinished = true
            if scanMessage == nil && discovered.isEmpty { scanMessage = "扫描已停止" }
        }
    }

    private func runScan(generation: Int, cancel: SmbCancelBox) async {
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        guard let iface = NetworkInfo.wifi() else {
            if scanGeneration.isCurrent(generation) {
                scanMessage = "未连接 Wi-Fi，无法扫描局域网"
                bonjourScan?.stop()
                bonjourScan = nil
                finishScan(generation: generation)
            }
            return
        }
        let hosts = NetworkInfo.hosts(for: iface, cap: 1022)
        let broadcasts = NetBIOSResolver.broadcastAddresses(ip: iface.ip, mask: iface.mask)
        if scanGeneration.isCurrent(generation) {
            scanTotal = hosts.count
        }

        await withTaskGroup(of: ScanUpdate.self) { group in
            group.addTask {
                let open = await PortProbe.scanPort(
                    hosts: hosts,
                    port: 445,
                    timeout: 1.2,
                    concurrency: 96,
                    progress: { [weak self] done, total in
                        Task { @MainActor [weak self] in
                            guard let self, self.scanGeneration.isCurrent(generation) else { return }
                            self.scanScanned = done
                            self.scanProgress = total > 0 ? Double(done) / Double(total) : 0
                        }
                    },
                    isCancelled: { cancel.isCancelled })
                return .subnet(open)
            }
            group.addTask {
                let names = await Self.queryNetBIOS(hosts: hosts, broadcasts: broadcasts,
                                                    interfaceIP: iface.ip, cancel: cancel)
                return .netbios(names)
            }
            group.addTask {
                let names = await WSDiscovery.discover(
                    hosts: hosts, interfaceIP: iface.ip, broadcasts: broadcasts,
                    timeout: 1.8, isCancelled: { cancel.isCancelled })
                return .wsd(names)
            }
            group.addTask {
                let names = await LLMNR.listenAsync(
                    interfaceIP: iface.ip, timeout: 1.6,
                    isCancelled: { cancel.isCancelled })
                return .llmnr(names)
            }

            for await update in group {
                guard !Task.isCancelled, scanGeneration.isCurrent(generation),
                      !cancel.isCancelled else {
                    group.cancelAll()
                    break
                }
                switch update {
                case .subnet(let open): subnetFound = open
                case .netbios(let names): netbiosNames = names
                case .wsd(let names): wsdNames = names
                case .llmnr(let names): llmnrNames = names
                }
                mergeDiscovered()
            }
        }
        guard !Task.isCancelled, scanGeneration.isCurrent(generation),
              !cancel.isCancelled else { return }

        // 反向 DNS 只查已经露头的 IP，避免 254 台全查拖慢收尾。
        let known = Set(subnetFound)
            .union(netbiosNames.keys)
            .union(wsdNames.keys)
            .union(llmnrNames.keys)
            .union(bonjourFound.compactMap { $0.address.isEmpty ? nil : $0.address })
        let lookupHosts = Array(known).filter { $0 != iface.ip }
        if !lookupHosts.isEmpty {
            let dns = await ReverseDNS.lookup(
                hosts: lookupHosts, timeout: 0.45, concurrency: 16,
                isCancelled: { cancel.isCancelled })
            guard !Task.isCancelled, scanGeneration.isCurrent(generation),
                  !cancel.isCancelled else { return }
            dnsNames = dns
            mergeDiscovered()
        }

        bonjourScan?.stop()
        bonjourScan = nil
        finishScan(generation: generation)
    }

    nonisolated private static func queryNetBIOS(hosts: [String],
                                                 broadcasts: [String],
                                                 interfaceIP: String,
                                                 cancel: SmbCancelBox) async -> [String: String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let names = NetBIOSResolver.queryNames(
                    hosts: hosts, broadcastAddresses: broadcasts,
                    interfaceIP: interfaceIP, timeout: 1.6,
                    isCancelled: { cancel.isCancelled })
                continuation.resume(returning: names)
            }
        }
    }

    private func finishScan(generation: Int) {
        guard scanGeneration.isCurrent(generation) else { return }
        scanning = false
        scanFinished = true
        scanProgress = 1
        if scanTotal > 0 { scanScanned = scanTotal }
    }

    /// 名称来源优先级：WS-Discovery 元数据 > NetBIOS 工作站名 > mDNS > LLMNR > 反向 DNS。
    private func bestName(for ip: String, bonjour: String?) -> String? {
        let candidates: [String?] = [
            wsdNames[ip], netbiosNames[ip], bonjour, llmnrNames[ip], dnsNames[ip],
        ]
        for candidate in candidates {
            if let candidate, let cleaned = SmbDiscoveredName.clean(candidate) {
                return cleaned
            }
        }
        return nil
    }

    /// 各发现方式的名称 + 445 结果按 IP 合并，有电脑名的排前面。
    private func mergeDiscovered() {
        var addresses = Set(subnetFound)
        addresses.formUnion(netbiosNames.keys)
        addresses.formUnion(wsdNames.keys)
        addresses.formUnion(llmnrNames.keys)
        addresses.formUnion(dnsNames.keys)
        var bonjourByIP: [String: SmbDiscoveredHost] = [:]
        var bonjourResolved: Set<String> = []
        var bonjourUnresolved: [SmbDiscoveredHost] = []
        for host in bonjourFound {
            if host.address.isEmpty {
                bonjourUnresolved.append(host)
            } else {
                bonjourByIP[host.address] = host
                bonjourResolved.insert(host.address)
                addresses.insert(host.address)
            }
        }

        var merged: [String: SmbDiscoveredHost] = [:]
        for ip in addresses {
            let name = bestName(for: ip, bonjour: bonjourByIP[ip]?.name)
            let isBonjour = bonjourResolved.contains(ip)
            merged[ip] = SmbDiscoveredHost(
                name: name ?? ip, address: ip, isBonjour: isBonjour)
        }
        for host in bonjourUnresolved {
            let key = "bonjour:\(host.name.lowercased())"
            if merged[key] == nil { merged[key] = host }
        }
        discovered = merged.values.sorted { lhs, rhs in
            if lhs.hasName != rhs.hasName { return lhs.hasName }
            let order = lhs.displayName.localizedStandardCompare(rhs.displayName)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.address.localizedStandardCompare(rhs.address) == .orderedAscending
        }
    }

    // MARK: 连接 / 登录

    /// host 可带端口（192.168.1.10:445），host 里的端口优先于 port 参数。
    /// 容忍用户粘贴的 smb:// 前缀、尾随路径/斜杠、[IPv6]:port 写法；
    /// 端口不合法（非数字、越界）时回落到 port 参数，不拼坏 URL。
    static func parseHost(_ raw: String, port: Int) -> (host: String, port: Int) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = s.range(of: "://") {
            s = String(s[scheme.upperBound...])
        }
        if let slash = s.firstIndex(of: "/"), !s.hasPrefix("[") {
            s = String(s[..<slash])
        }
        s = s.trimmingCharacters(in: .whitespaces)
        func validPort(_ text: Substring) -> Int? {
            guard let p = Int(text), (1...65535).contains(p) else { return nil }
            return p
        }
        if s.hasPrefix("[") {
            // [::1] 或 [::1]:445
            if let close = s.firstIndex(of: "]") {
                let host = String(s[s.index(after: s.startIndex)..<close])
                let rest = s[s.index(after: close)...]
                if rest.hasPrefix(":"), let p = validPort(rest.dropFirst()) {
                    return (host, p)
                }
                return (host, port)
            }
            return (s, port)
        }
        if let idx = s.lastIndex(of: ":"),
           !s[..<idx].contains(":"),
           let p = validPort(s[s.index(after: idx)...]) {
            return (String(s[..<idx]).trimmingCharacters(in: .whitespaces), p)
        }
        return (s, port)
    }

    /// 服务端返回的条目名不能带路径分隔符，否则落盘/打包时会穿越出目标目录。
    static func isSafeEntryName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\")
            && !name.contains("\0")
    }

    /// 把任意标题变成可落盘的文件名（去掉分隔符等危险字符）。
    static func sanitizedFileName(_ name: String) -> String {
        var cleaned = name
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespaces)
        while cleaned.hasPrefix(".") { cleaned.removeFirst() }
        return cleaned.isEmpty ? "SMB" : cleaned
    }

    nonisolated static func isIPv4Literal(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.allSatisfy({ $0.isNumber }),
                  let value = Int(part) else { return false }
            return (0...255).contains(value)
        }
    }

    /// 整个连接流程（预检 + SMB 登录）共用 10 秒预算；底层调用不响应取消，
    /// 这里用一次性竞速盒先返回，迟到的结果被丢弃。
    private static func runWithTimeout<T>(
        seconds: TimeInterval,
        cancel: SmbCancelBox,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        if cancel.isCancelled { throw SmbConnectFailure.cancelled }
        let box = SmbConnectRaceBox<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.install(continuation)
                let op = Task {
                    do { box.succeed(try await operation()) }
                    catch { box.fail(error) }
                }
                box.setOperation(op)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
                    box.timeout()
                }
            }
        } onCancel: {
            box.cancel()
        }
    }

    @discardableResult
    func connect(host rawHost: String, port: Int = 445, username rawUsername: String,
                 password: String, domain rawDomain: String, anonymous: Bool,
                 shareName rawShare: String = "", hostName: String = "") async -> Bool {
        guard !connecting else { return false }
        let username = rawUsername.trimmingCharacters(in: .whitespaces)
        let domain = rawDomain.trimmingCharacters(in: .whitespaces)
        let shareName = rawShare.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if shareName.contains("/") {
            error = SmbErrorInfo(title: "共享名无效", detail: "只填共享名，如 Users 或 D$。")
            return false
        }
        var (host, realPort) = Self.parseHost(rawHost, port: port)
        guard !host.isEmpty else {
            error = SmbErrorInfo(title: "主机为空", detail: "请输入 IP 或电脑名。")
            return false
        }
        let generation = connectGeneration.next()
        let cancel = SmbCancelBox()
        connectCancel = cancel
        connecting = true
        connectingHost = host
        error = nil
        defer {
            if connectGeneration.isCurrent(generation) {
                connecting = false
                connectingHost = nil
                connectCancel = nil
            }
        }
        guard !cancel.isCancelled else { return false }

        // 用户手填单标签电脑名（Y30296）时，系统 DNS 不认识，先用 LLMNR 解析成 IP。
        if !Self.isIPv4Literal(host), !host.contains(".") {
            let knownTargets = discovered.compactMap { $0.address.isEmpty ? nil : $0.address }
            if let resolved = await LLMNR.resolveAsync(
                name: host, interfaceIP: NetworkInfo.wifi()?.ip,
                unicastTargets: knownTargets, timeout: 0.8,
                isCancelled: { cancel.isCancelled }) {
                guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else {
                    return false
                }
                host = resolved
            }
        }
        let started = Date()
        let totalTimeout: TimeInterval = 10

        // IP 字面量先做 TCP 预检，把拒绝/不可达/超时在登录前分开报清楚。
        if Self.isIPv4Literal(host), let port16 = UInt16(exactly: realPort) {
            let preflightTimeout = totalTimeout
            let outcome = await PortProbe.check(host: host, port: port16, timeout: preflightTimeout)
            guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else { return false }
            switch outcome {
            case .open:
                break
            case .refused:
                self.error = SmbErrorInfo(
                    title: "连接被拒绝",
                    detail: "\(host):\(realPort) 拒绝连接。确认电脑已开启文件共享且防火墙放行。")
                return false
            case .timeout:
                self.error = SmbErrorInfo(
                    title: "连接超时",
                    detail: "\(host) 未响应。确认电脑在线并与手机在同一 Wi-Fi。")
                return false
            case .unreachable:
                self.error = SmbErrorInfo(
                    title: "主机不可达",
                    detail: "无法访问 \(host)。确认 IP 和局域网连接。")
                return false
            case .failed:
                break
            }
        }

        var components = URLComponents()
        components.scheme = "smb"
        components.host = host
        if realPort != 445 { components.port = realPort }
        components.path = "/"
        guard let url = components.url else {
            error = SmbErrorInfo(title: "主机地址无效", detail: host)
            return false
        }

        // 免密先试 Guest + 空密码（Windows 免密共享的标准登录），失败再试匿名
        // （Samba/老 NAS 的 NULL 会话）。有账号时只用填写的账号。
        let attempts: [(URLCredential?, String)] = anonymous
            ? [(URLCredential(user: "Guest", password: "", persistence: .none), ""),
               (nil, "")]
            : [(URLCredential(user: username, password: password, persistence: .none), domain)]

        var mgr: SMB2Manager?
        var list: [(name: String, comment: String)] = []
        var attemptErrors: [Error] = []
        for (index, attempt) in attempts.enumerated() {
            guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else { return false }
            let remaining = totalTimeout - Date().timeIntervalSince(started)
            if index > 0, remaining < 0.5 { break }
            guard let candidate = SMB2Manager(url: url, domain: attempt.1,
                                              credential: attempt.0) else {
                error = SmbErrorInfo(title: "无法初始化 SMB 客户端", detail: host)
                return false
            }
            candidate.timeout = Self.connectTimeout
            do {
                if !shareName.isEmpty {
                    // 指定共享名时直接连共享，绕过禁止 IPC$ 枚举的服务器。
                    try await Self.runWithTimeout(seconds: max(0.2, remaining), cancel: cancel) {
                        try await candidate.connectShare(name: shareName)
                    }
                } else {
                    list = try await Self.runWithTimeout(seconds: max(0.2, remaining), cancel: cancel) {
                        try await candidate.listShares()
                    }
                }
                guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else {
                    Task { try? await candidate.disconnectShare(gracefully: true) }
                    return false
                }
                mgr = candidate
                break
            } catch {
                Task { try? await candidate.disconnectShare(gracefully: true) }
                guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else { return false }
                if let failure = error as? SmbConnectFailure, failure == .cancelled { return false }
                attemptErrors.append(error)
                if let failure = error as? SmbConnectFailure, failure == .timeout { break }
            }
        }
        guard let mgr else {
            manager = nil
            connected = nil
            connectedTitle = nil
            shares = []
            activeShare = nil
            entries = []
            currentPath = "/"
            let context = shareName.isEmpty
                ? "登录 \(host)"
                : "打开共享 \(shareName)"
            // 两种免密方式都失败时，优先用带 NTSTATUS/权限信息的那个错误分类。
            let finalError: Error
            if let informative = attemptErrors.last(where: { error in
                let text = "\(error) \((error as NSError).localizedDescription)".lowercased()
                return text.contains("status_") || text.contains("0xc000")
                    || text.contains("access") || text.contains("logon")
                    || text.contains("permission")
            }) {
                finalError = informative
            } else if let last = attemptErrors.last {
                finalError = last
            } else {
                finalError = SmbConnectFailure.timeout
            }
            self.error = Self.classify(finalError, context: context, anonymous: anonymous)
            return false
        }

        let old = manager
        manager = mgr
        if let old { Task { try? await old.disconnectShare(gracefully: true) } }
        let recent = SmbRecent(host: host, port: realPort, username: username,
                               domain: domain, anonymous: anonymous,
                               share: shareName.isEmpty ? nil : shareName)
        connected = recent
        let matched = discovered.first {
            $0.address == host || $0.connectHost == host || $0.name == host
        }
        let trimmedTitle = hostName.trimmingCharacters(in: .whitespacesAndNewlines)
        connectedTitle = !trimmedTitle.isEmpty ? trimmedTitle : (matched?.displayName ?? host)
        shares = list.map { SmbShare(name: $0.name, comment: $0.comment) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        activeShare = shareName.isEmpty ? nil : shareName
        currentPath = "/"
        entries = []
        remember(recent)
        if !anonymous {
            if password.isEmpty {
                // 空密码登录成功说明旧密码已失效，别留着自动填充。
                SmbKeychain.delete(host: host, username: username)
            } else {
                SmbKeychain.save(password: password, host: host, username: username)
            }
        }
        if !shareName.isEmpty {
            await loadDirectory(path: "/")
        }
        return true
    }

    /// 取消正在进行的连接：立即结束等待，迟到的登录结果不会写回界面。
    func cancelConnect() {
        guard connecting else { return }
        connectGeneration.invalidate()
        connectCancel?.cancel()
        connectCancel = nil
        connecting = false
        connectingHost = nil
    }

    /// 取消进行中的下载、打包与连接（断开连接、关闭页面时调用，
    /// 否则任务会拿着旧 manager 在后台继续跑完且无处汇报）。
    func cancelAll() {
        cancelConnect()
        downloadBox?.cancel()
        endDownloadBackgroundTask()
        packBox?.cancel()
        pendingPack = nil
    }

    func disconnect() {
        cancelAll()
        directoryGeneration += 1
        let mgr = manager
        manager = nil
        connected = nil
        connectedTitle = nil
        shares = []
        activeShare = nil
        entries = []
        currentPath = "/"
        Task { try? await mgr?.disconnectShare(gracefully: true) }
    }

    private func remember(_ recent: SmbRecent) {
        recents.removeAll { $0.id == recent.id }
        recents.insert(recent, at: 0)
        recents = Array(recents.prefix(10))
        saveRecents()
        // 收藏项同步最新账号/共享信息，但不改排序。
        if let index = favorites.firstIndex(where: { $0.id == recent.id }) {
            favorites[index] = recent
            saveFavorites()
        }
    }

    private func saveRecents() {
        if let data = try? JSONEncoder().encode(recents) {
            UserDefaults.standard.set(data, forKey: Self.recentsKey)
        }
    }

    private func saveFavorites() {
        if let data = try? JSONEncoder().encode(favorites) {
            UserDefaults.standard.set(data, forKey: Self.favoritesKey)
        }
    }

    func isFavorite(_ recent: SmbRecent) -> Bool {
        favorites.contains { $0.id == recent.id }
    }

    func toggleFavorite(_ recent: SmbRecent) {
        if let index = favorites.firstIndex(where: { $0.id == recent.id }) {
            favorites.remove(at: index)
        } else {
            favorites.insert(recent, at: 0)
        }
        saveFavorites()
    }

    func saveHost(_ recent: SmbRecent) {
        guard !recent.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...65535).contains(recent.port) else { return }
        remember(recent)
    }

    func forget(_ recent: SmbRecent) {
        recents.removeAll { $0.id == recent.id }
        favorites.removeAll { $0.id == recent.id }
        saveRecents()
        saveFavorites()
        if !recent.anonymous {
            SmbKeychain.delete(host: recent.host, username: recent.username)
        }
    }

    func savedPassword(for recent: SmbRecent) -> String? {
        recent.anonymous ? nil
            : SmbKeychain.load(host: recent.host, username: recent.username)
    }

    // MARK: 浏览

    var breadcrumbs: [(label: String, path: String)] {
        guard let share = activeShare else { return [] }
        var crumbs: [(String, String)] = [(share, "/")]
        var acc = ""
        for part in currentPath.split(separator: "/") {
            acc += "/" + part
            crumbs.append((String(part), acc))
        }
        return crumbs
    }

    func openShare(_ share: SmbShare) async {
        guard let manager else { return }
        directoryGeneration += 1
        let generation = directoryGeneration
        loadingDirectory = true
        error = nil
        defer { if generation == directoryGeneration { loadingDirectory = false } }
        do {
            try await manager.connectShare(name: share.name)
            guard generation == directoryGeneration else { return }
            activeShare = share.name
            currentPath = "/"
            await loadDirectory(path: "/")
        } catch {
            guard generation == directoryGeneration else { return }
            self.error = Self.classify(error, context: "打开共享 \(share.name)",
                                        anonymous: connected?.anonymous ?? false)
        }
    }

    func backToShares() {
        directoryGeneration += 1
        loadingDirectory = false
        activeShare = nil
        entries = []
        currentPath = "/"
    }

    func loadDirectory(path: String) async {
        guard let manager, activeShare != nil else { return }
        directoryGeneration += 1
        let generation = directoryGeneration
        loadingDirectory = true
        error = nil
        defer { if generation == directoryGeneration { loadingDirectory = false } }
        do {
            let raw = try await manager.contentsOfDirectory(atPath: path)
            guard generation == directoryGeneration else { return }
            currentPath = path
            entries = raw.compactMap { dict in
                guard let name = dict[.nameKey] as? String,
                      Self.isSafeEntryName(name) else { return nil }
                let isDir = (dict[.isDirectoryKey] as? Bool) ?? false
                let size = (dict[.fileSizeKey] as? NSNumber)?.int64Value ?? 0
                let modified = dict[.contentModificationDateKey] as? Date
                return SmbEntry(name: name, isDirectory: isDir, size: size,
                                modified: modified)
            }
        } catch {
            guard generation == directoryGeneration else { return }
            // 失败时保留旧目录列表与路径一致，不要伪装成空目录。
            self.error = Self.classify(error, context: "读取目录 \(path)",
                                        anonymous: connected?.anonymous ?? false)
        }
    }

    func sortedEntries(sort: SmbSort, query: String, configOnly: Bool) -> [SmbEntry] {
        var list = entries
        if configOnly {
            list = list.filter { $0.isDirectory || $0.isConfigFile }
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            list = list.filter { $0.name.localizedCaseInsensitiveContains(q) }
        }
        return list.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            switch sort {
            case .name:
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            case .modified:
                return (a.modified ?? .distantPast) > (b.modified ?? .distantPast)
            case .size:
                return a.size > b.size
            }
        }
    }

    func childPath(of entry: SmbEntry) -> String {
        currentPath == "/" ? "/" + entry.name : currentPath + "/" + entry.name
    }

    // MARK: 预览 / 下载

    /// 文本预览：只读前 256KB，UTF-8 优先，GB18030 兜底。
    func previewText(entry: SmbEntry) async throws -> (text: String, truncated: Bool) {
        guard let manager else { throw SmbPreviewError.notConnected }
        let limit: UInt64 = 256 * 1024
        let data = try await manager.contents(
            atPath: childPath(of: entry), range: ..<limit)
        let truncated = entry.size > Int64(limit)
        if data.prefix(8192).contains(0) { throw SmbPreviewError.binary }
        if let s = String(data: data, encoding: .utf8) { return (s, truncated) }
        // 截断可能切在多字节字符中间：先削掉尾部不完整字节再试 UTF-8，
        // 否则整段会被误判成 GB18030 乱码。
        if truncated {
            for drop in 1...3 where data.count > drop {
                if let s = String(data: data.dropLast(drop), encoding: .utf8) {
                    return (s, truncated)
                }
            }
        }
        let gb = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gb) { return (s, truncated) }
        return (String(decoding: data, as: UTF8.self), truncated)
    }

    /// 下载到 Documents（重名加后缀）。流式写入 Application Support 的 .part，
    /// 支持进度、取消、断点续传；完成后原子移入 Documents。
    func download(entry: SmbEntry) async -> URL? {
        // 防重入：与打包/另一下载并发会互相覆盖取消标记和进度。
        guard let manager, downloadingName == nil, packProgress == nil,
              !packing else { return nil }
        let path = childPath(of: entry)
        let conn = connected
        let share = activeShare ?? conn?.share ?? ""
        let key = SmbPartialStore.identityKey(
            host: conn?.host ?? "", port: conn?.port ?? 445,
            domain: conn?.domain ?? "", username: conn?.username ?? "",
            anonymous: conn?.anonymous ?? false, share: share, path: path)
        let prepared: (partURL: URL, metaURL: URL, startOffset: Int64)
        do {
            prepared = try SmbPartialStore.preparePartial(key: key, entry: entry)
        } catch {
            let detail = (error as? SmbDownloadError)?.errorDescription
                ?? error.localizedDescription
            self.error = SmbErrorInfo(title: "下载 \(entry.name)失败", detail: detail)
            return nil
        }
        let box = SmbCancelBox()
        let throttle = SmbThrottleBox()
        let previousTimeout = manager.timeout
        let previousIdle = UIApplication.shared.isIdleTimerDisabled
        downloadBox = box
        downloadingName = entry.name
        downloadResumed = prepared.startOffset > 0
        downloadBytesDone = prepared.startOffset
        downloadBytesTotal = entry.size
        downloadProgress = entry.size > 0
            ? min(1, Double(prepared.startOffset) / Double(entry.size)) : 0
        UIApplication.shared.isIdleTimerDisabled = true
        beginDownloadBackgroundTask(box: box)
        defer {
            endDownloadBackgroundTask()
            UIApplication.shared.isIdleTimerDisabled = previousIdle
            manager.timeout = previousTimeout
            downloadingName = nil
            downloadBox = nil
            downloadTask = nil
            downloadResumed = false
        }
        let task = Task<URL?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            let sink: SmbPartSink
            do {
                sink = try SmbPartSink(
                    url: prepared.partURL, startOffset: prepared.startOffset)
            } catch {
                self.error = SmbErrorInfo(
                    title: "下载 \(entry.name)失败",
                    detail: SmbDownloadError.localIO(error.localizedDescription)
                        .errorDescription ?? error.localizedDescription)
                return nil
            }
            defer { sink.close() }
            do {
                if box.isCancelled { return nil }
                // 上一次失败可能已经断开底层连接，下载前先确认共享在线（必要时重连）。
                if !share.isEmpty {
                    try await manager.connectShare(name: share)
                }
                if box.isCancelled {
                    if box.wasPausedForBackground {
                        self.error = SmbErrorInfo(
                            title: "下载已暂停",
                            detail: "App 在后台的系统时间用完了，已下载部分已保存。回到前台后再点「下载」会从断点继续。")
                    }
                    return nil
                }
                manager.timeout = Self.transferTimeout
                let expected = entry.size
                let alreadyComplete = expected > 0 && prepared.startOffset >= expected
                if !alreadyComplete {
                    try await SmbStreamReader.read(
                        manager: manager, path: path, offset: prepared.startOffset,
                        sink: sink, cancel: box,
                        onProgress: { [weak self] done, total in
                            let denom = total > 0 ? total : expected
                            guard denom > 0 else { return }
                            let p = min(1, Double(done) / Double(denom))
                            if throttle.shouldEmit() || done >= denom {
                                Task { @MainActor [weak self] in
                                    guard let self, self.downloadBox === box else { return }
                                    self.downloadBytesDone = done
                                    self.downloadBytesTotal = denom
                                    self.downloadProgress = p
                                }
                            }
                        }
                    )
                }
                if box.wasPausedForBackground {
                    self.error = SmbErrorInfo(
                        title: "下载已暂停",
                        detail: "App 在后台的系统时间用完了，已下载部分已保存。回到前台后再点「下载」会从断点继续。")
                    return nil
                }
                if box.isCancelled { return nil }
                let expectedTotal = sink.total > 0 ? sink.total : expected
                let got = sink.bytes
                if expectedTotal > 0 && got < expectedTotal {
                    throw SmbDownloadError.incomplete(received: got, expected: expectedTotal)
                }
                sink.close()
                let fm = FileManager.default
                let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let dest = Self.uniqueFileURL(in: docs, name: entry.name, ext: "")
                try fm.moveItem(at: prepared.partURL, to: dest)
                try? fm.removeItem(at: prepared.metaURL)
                return dest
            } catch {
                sink.close()
                if box.wasPausedForBackground {
                    self.error = SmbErrorInfo(
                        title: "下载已暂停",
                        detail: "App 在后台的系统时间用完了，已下载部分已保存。回到前台后再点「下载」会从断点继续。")
                    return nil
                }
                if !box.isCancelled {
                    let info: SmbErrorInfo
                    if let downloadError = error as? SmbDownloadError {
                        info = SmbErrorInfo(
                            title: "下载 \(entry.name)失败",
                            detail: downloadError.errorDescription ?? "下载未完成。")
                    } else {
                        info = SmbStore.classify(
                            error, context: "下载 \(entry.name)",
                            anonymous: conn?.anonymous ?? false)
                    }
                    let saved = sink.bytes
                    if saved > 0 {
                        let sizeText = ByteCountFormatter.string(
                            fromByteCount: saved, countStyle: .file)
                        self.error = SmbErrorInfo(
                            title: info.title,
                            detail: info.detail + "\n已保存 \(sizeText)，重新点「下载」会从断点继续。",
                            requiresCredentials: info.requiresCredentials)
                    } else {
                        self.error = info
                        // 内部清理：一个字节都没拿到，删掉空占位让下次从头开始。
                        try? FileManager.default.removeItem(at: prepared.partURL)
                        try? FileManager.default.removeItem(at: prepared.metaURL)
                    }
                }
                return nil
            }
        }
        downloadTask = task
        return await task.value
    }

    func cancelDownload() {
        downloadBox?.cancel()
        endDownloadBackgroundTask()
    }

    // MARK: 文件夹打包下载

    static func uniqueFileURL(in directory: URL, name: String, ext: String) -> URL {
        let fm = FileManager.default
        let base = sanitizedFileName(name)
        var dest = directory.appendingPathComponent(
            ext.isEmpty ? base : "\(base).\(ext)")
        let stem = dest.deletingPathExtension().lastPathComponent
        let suffix = dest.pathExtension
        var n = 1
        while fm.fileExists(atPath: dest.path) {
            let fileName = suffix.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(suffix)"
            dest = directory.appendingPathComponent(fileName)
            n += 1
        }
        return dest
    }

    /// 递归扫描目录生成打包计划。entries 为空表示当前目录；单个文件夹入口传
    /// 单元素数组。zip 内保留所选条目名与文件夹结构，同名冲突自动加序号。
    /// 大目录由界面用 pendingPack 弹确认后，再调 runPack。
    func preparePack(entries: [SmbEntry]) async -> SmbPackPlan? {
        guard let manager, activeShare != nil else { return nil }
        guard !packing, packProgress == nil, downloadingName == nil else { return nil }
        let title: String
        let rootPath: String
        var roots: [SmbPackScanNode] = []
        if entries.isEmpty {
            if currentPath == "/" {
                title = activeShare ?? "SMB"
                rootPath = "/"
            } else {
                title = (currentPath as NSString).lastPathComponent
                rootPath = currentPath
            }
            roots = [SmbPackScanNode(remote: rootPath, relative: "",
                                     isDirectory: true, size: 0)]
        } else {
            title = entries.count == 1
                ? entries[0].name : "已选 \(entries.count) 项"
            rootPath = entries.count == 1
                ? childPath(of: entries[0]) : currentPath
            var usedNames: Set<String> = []
            for entry in entries {
                let relative = Self.uniquePackName(entry.name, used: &usedNames)
                roots.append(SmbPackScanNode(
                    remote: childPath(of: entry),
                    relative: relative,
                    isDirectory: entry.isDirectory,
                    size: entry.size))
            }
        }
        let box = SmbCancelBox()
        let throttle = SmbThrottleBox()
        packing = true
        packBox = box
        var progress = SmbPackProgress(title: title, phase: .scanning)
        packProgress = progress
        defer {
            packing = false
            packBox = nil
            if packProgress?.phase == .scanning { packProgress = nil }
        }

        var items: [SmbPackItem] = []
        var directories: [String] = []
        var totalBytes: Int64 = 0
        var stack = Array(roots.reversed())
        do {
            while let node = stack.popLast() {
                if box.isCancelled { return nil }
                // 防符号链接/联接点成环和超大目录把扫描跑爆内存。
                guard node.depth <= 64, items.count <= 20000 else {
                    throw NSError(
                        domain: "SmbPack", code: 1,
                        userInfo: [NSLocalizedDescriptionKey:
                            "目录层级太深或文件太多（超过 20000 个），请分批打包"])
                }
                if node.isDirectory, !node.relative.isEmpty {
                    directories.append(node.relative)
                }
                if !node.isDirectory {
                    items.append(SmbPackItem(remotePath: node.remote,
                                             relativePath: node.relative,
                                             size: node.size))
                    totalBytes += node.size
                    if throttle.shouldEmit() || stack.isEmpty {
                        progress.currentItem = node.relative
                        progress.filesTotal = items.count
                        progress.bytesTotal = totalBytes
                        packProgress = progress
                    }
                    continue
                }
                let raw = try await manager.contentsOfDirectory(atPath: node.remote)
                var subdirs: [SmbPackScanNode] = []
                for dict in raw {
                    guard let childName = dict[.nameKey] as? String,
                          Self.isSafeEntryName(childName) else { continue }
                    let remote = node.remote == "/"
                        ? "/" + childName : node.remote + "/" + childName
                    let relative = node.relative.isEmpty
                        ? childName : node.relative + "/" + childName
                    let isDirectory = (dict[.isDirectoryKey] as? Bool) ?? false
                    if isDirectory {
                        subdirs.append(SmbPackScanNode(
                            remote: remote, relative: relative,
                            isDirectory: true, size: 0, depth: node.depth + 1))
                    } else {
                        let size = (dict[.fileSizeKey] as? NSNumber)?.int64Value ?? 0
                        items.append(SmbPackItem(remotePath: remote,
                                                 relativePath: relative,
                                                 size: size))
                        totalBytes += size
                    }
                }
                stack.append(contentsOf: subdirs.sorted {
                    $0.relative.localizedStandardCompare($1.relative) == .orderedAscending
                }.reversed())
                if throttle.shouldEmit() || stack.isEmpty {
                    progress.currentItem = node.relative
                    progress.filesTotal = items.count
                    progress.bytesTotal = totalBytes
                    packProgress = progress
                }
            }
        } catch {
            if !box.isCancelled {
                self.error = Self.classify(error, context: "扫描 \(title)",
                                            anonymous: connected?.anonymous ?? false)
            }
            return nil
        }
        guard !box.isCancelled else { return nil }
        guard !items.isEmpty else {
            self.error = SmbErrorInfo(
                title: "打包下载失败",
                detail: entries.count > 1
                    ? "所选条目里没有可下载的文件"
                    : "「\(title)」里没有可下载的文件")
            return nil
        }
        items.sort {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
        progress.currentItem = ""
        progress.filesTotal = items.count
        progress.bytesTotal = totalBytes
        packProgress = progress
        return SmbPackPlan(title: title, rootPath: rootPath,
                           items: items, directories: directories,
                           totalBytes: totalBytes)
    }

    /// zip 内条目名去重（不区分大小写），保留扩展名。
    private static func uniquePackName(_ name: String, used: inout Set<String>) -> String {
        var candidate = name
        let ns = name as NSString
        let ext = ns.pathExtension
        let base = ext.isEmpty ? name : ns.deletingPathExtension
        var index = 2
        while used.contains(candidate.lowercased()) {
            candidate = ext.isEmpty
                ? "\(base) (\(index))" : "\(base) (\(index)).\(ext)"
            index += 1
        }
        used.insert(candidate.lowercased())
        return candidate
    }

    /// 执行打包：逐文件下载到临时目录 → 系统压缩 zip → 存到 Documents。返回 zip URL。
    func runPack(_ plan: SmbPackPlan) async -> URL? {
        guard let manager else { return nil }
        guard !packing else { return nil }
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent(
            "smb-pack-\(UUID().uuidString)", isDirectory: true)
        let payload = staging.appendingPathComponent(
            Self.sanitizedFileName(plan.title), isDirectory: true)
        let box = SmbCancelBox()
        let throttle = SmbThrottleBox()
        let previousTimeout = manager.timeout
        manager.timeout = Self.transferTimeout
        packing = true
        packBox = box
        var progress = SmbPackProgress(
            title: plan.title, phase: .downloading,
            filesTotal: plan.items.count, bytesTotal: plan.totalBytes)
        packProgress = progress
        defer {
            manager.timeout = previousTimeout
            packing = false
            packBox = nil
            packProgress = nil
            try? fm.removeItem(at: staging)
        }
        var zipURL: URL?
        do {
            try fm.createDirectory(at: payload, withIntermediateDirectories: true)
            for directory in plan.directories {
                try fm.createDirectory(
                    at: payload.appendingPathComponent(directory),
                    withIntermediateDirectories: true)
            }
            var completedBytes: Int64 = 0
            for (index, item) in plan.items.enumerated() {
                if box.isCancelled { return nil }
                let dest = payload.appendingPathComponent(item.relativePath)
                try fm.createDirectory(
                    at: dest.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                progress.currentItem = item.relativePath
                progress.filesDone = index
                progress.bytesDone = min(completedBytes, plan.totalBytes)
                packProgress = progress
                let baseBytes = completedBytes
                let totalBytes = plan.totalBytes
                let fileIndex = index
                let fileName = item.relativePath
                try await manager.downloadItem(
                    atPath: item.remotePath, to: dest
                ) { bytes, _ in
                    if box.isCancelled { return false }
                    if throttle.shouldEmit() {
                        let done = min(totalBytes, baseBytes + max(bytes, 0))
                        Task { @MainActor [weak self] in
                            guard let self, self.packBox === box else { return }
                            self.packProgress?.bytesDone = done
                            self.packProgress?.currentItem = fileName
                        }
                    }
                    return true
                }
                if box.isCancelled { return nil }
                completedBytes += item.size
                progress.filesDone = fileIndex + 1
                progress.bytesDone = min(completedBytes, plan.totalBytes)
                progress.currentItem = item.relativePath
                packProgress = progress
            }
            if box.isCancelled { return nil }
            progress.phase = .zipping
            progress.currentItem = ""
            progress.filesDone = plan.items.count
            progress.bytesDone = plan.totalBytes
            packProgress = progress

            let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
            let destination = Self.uniqueFileURL(in: docs, name: plan.title, ext: "zip")
            zipURL = destination
            try await Task.detached(priority: .userInitiated) {
                try SmbArchive.zipDirectory(at: payload, to: destination)
            }.value
            if box.isCancelled {
                try? fm.removeItem(at: destination)
                return nil
            }
            return destination
        } catch {
            // 压缩中途失败别在 Documents 留半个 zip。
            if let zipURL { try? fm.removeItem(at: zipURL) }
            if !box.isCancelled {
                let ns = error as NSError
                self.error = SmbErrorInfo(
                    title: "打包下载失败：\(plan.title)",
                    detail: "\(ns.domain) \(ns.code): \(ns.localizedDescription)")
            }
            return nil
        }
    }

    func cancelPack() {
        packBox?.cancel()
    }

    // MARK: 错误分类

    /// 把 AMSMB2 / libsmb2 的 POSIXError 和 NTSTATUS 文本翻成中文提示。
    /// libsmb2 会把 STATUS_LOGON_FAILURE 映射成 ECONNREFUSED，所以先看原始文本再看 errno。
    static func classify(_ error: Error, context: String, anonymous: Bool = false) -> SmbErrorInfo {
        if let failure = error as? SmbConnectFailure {
            switch failure {
            case .timeout:
                return SmbErrorInfo(title: "\(context)失败：连接超时",
                                    detail: "10 秒内没有连上。确认电脑在线且与手机同一 Wi-Fi。")
            case .cancelled:
                return SmbErrorInfo(title: "\(context)已取消", detail: "连接已取消。")
            }
        }
        let ns = error as NSError
        let desc = [
            ns.localizedDescription,
            ns.localizedFailureReason ?? "",
            (ns.userInfo[NSLocalizedDescriptionKey] as? String) ?? "",
            (ns.userInfo[NSLocalizedFailureReasonErrorKey] as? String) ?? "",
        ].joined(separator: " ")
        let raw = "\(ns.domain) \(ns.code): \(desc)"
        let lower = raw.lowercased()
        let isLogin = context.hasPrefix("登录")
        let isOpenShare = context.hasPrefix("打开共享")
        let guestDenied = isLogin && anonymous
        let code = ns.code

        func make(_ title: String, _ detail: String, needsAccount: Bool = false) -> SmbErrorInfo {
            SmbErrorInfo(title: title, detail: detail, requiresCredentials: needsAccount)
        }
        func needsAccount() -> SmbErrorInfo {
            make("需要账号密码", "这台电脑未开放 Guest 免密访问。", needsAccount: true)
        }

        // 1. 先按 libsmb2 文本里的 NTSTATUS 精确分类（不同 NTSTATUS 可能映射到同一个 errno）。
        if lower.contains("status_logon_failure") || lower.contains("0xc000006d")
            || lower.contains("status_wrong_password") || lower.contains("0xc000006a")
            || lower.contains("status_no_such_user") || lower.contains("0xc0000064") {
            if guestDenied { return needsAccount() }
            return make("\(context)失败：账号或密码不对", "检查用户名、密码和域。")
        }
        if lower.contains("status_account_disabled") || lower.contains("0xc0000072")
            || lower.contains("status_account_restriction") || lower.contains("0xc000006e")
            || lower.contains("status_password_expired") || lower.contains("0xc0000071")
            || lower.contains("status_password_must_change") || lower.contains("0xc0000224") {
            if guestDenied { return needsAccount() }
            return make("\(context)失败：账号不可用", "账号被禁用、密码过期或不允许网络登录。")
        }
        if lower.contains("status_bad_network_name") || lower.contains("0xc00000cc")
            || lower.contains("status_object_name_not_found") || lower.contains("0xc0000034")
            || lower.contains("status_no_such_file") || lower.contains("0xc000000f") {
            if isOpenShare {
                return make("\(context)失败：共享不存在", "核对共享名；隐藏共享带 $（如 D$）。")
            }
            return make("\(context)失败：文件不存在", "可能已改名或被删除。")
        }
        if lower.contains("status_access_denied") || lower.contains("0xc0000022")
            || lower.contains("status_network_access_denied") || lower.contains("0xc00000c3") {
            if guestDenied { return needsAccount() }
            if isOpenShare, anonymous {
                return make("\(context)失败：没有权限", "这个共享不允许 Guest 访问。", needsAccount: true)
            }
            if isLogin {
                return make("\(context)失败：账号无权限或密码不对", "核对账号密码；或在共享名里直接填共享名。")
            }
            return make("\(context)失败：没有权限", "当前账号不能访问该共享或文件。")
        }
        if lower.contains("status_sharing_violation") || lower.contains("0xc0000043") {
            return make("\(context)失败：文件被占用", "关掉占用该文件的程序再试。")
        }
        if lower.contains("status_disk_full") || lower.contains("0xc000007f") {
            return make("\(context)失败：磁盘空间不足", "清理电脑或 NAS 的磁盘空间。")
        }
        if lower.contains("status_invalid_parameter") || lower.contains("0xc000000d")
            || lower.contains("status_object_name_invalid") || lower.contains("0xc0000033") {
            if guestDenied { return needsAccount() }
            return make("\(context)失败：名称不对", "检查共享名或文件名。")
        }
        if lower.contains("status_io_timeout") || lower.contains("0xc00000b5") {
            return make("\(context)失败：连接超时", "电脑长时间没有响应。")
        }
        if lower.contains("status_cancelled") || lower.contains("0xc0000120") {
            return make("\(context)已取消", "操作已取消。")
        }
        if lower.contains("status_not_supported") || lower.contains("0xc00000bb")
            || lower.contains("status_not_implemented") || lower.contains("0xc0000002") {
            return make("\(context)失败：不支持 SMB2/3", "这台电脑可能只开了 SMB1，或未开启文件共享。")
        }

        // 2. 再看 POSIX errno / 系统描述。Darwin 上 ETIMEDOUT=60，ECONNREFUSED=61，EACCES=13，EPERM=1。
        if lower.contains("timed out") || lower.contains("timeout")
            || code == 60 || code == 110 {
            return make("\(context)失败：连接超时", "电脑没有在限定时间内响应。")
        }
        if lower.contains("signing") || lower.contains("session key") {
            if guestDenied {
                return make("需要账号密码", "这台电脑要求 SMB 签名。", needsAccount: true)
            }
            return make("\(context)失败：SMB 签名失败", "检查电脑的 SMB 签名设置。")
        }
        if lower.contains("logon") || lower.contains("password") || lower.contains("authentication") {
            if guestDenied { return needsAccount() }
            return make("\(context)失败：账号或密码不对", "检查用户名、密码和域。")
        }
        if code == 13 || code == -13 || lower.contains("permission denied") {
            if guestDenied { return needsAccount() }
            if isOpenShare, anonymous {
                return make("\(context)失败：没有权限", "这个共享不允许 Guest 访问。", needsAccount: true)
            }
            return make("\(context)失败：没有权限", "核对账号密码或共享权限。")
        }
        if code == 1 || lower.contains("operation not permitted") {
            if guestDenied { return needsAccount() }
            if isOpenShare, anonymous {
                return make("\(context)失败：没有权限", "这个共享不允许 Guest 访问。", needsAccount: true)
            }
            if isLogin {
                return make("\(context)失败：账号无权限或密码不对", "核对账号密码；或在共享名里直接填共享名。")
            }
            return make("\(context)失败：没有权限", "当前账号没有权限。")
        }
        if lower.contains("bad_network_name") || (isOpenShare && (code == 2 || code == -2))
            || lower.contains("no such file or directory") {
            if isOpenShare {
                return make("\(context)失败：共享不存在", "核对共享名；隐藏共享带 $（如 D$）。")
            }
            return make("\(context)失败：文件不存在", "可能已改名或被删除。")
        }
        if lower.contains("refused") || code == 61 {
            if guestDenied {
                return make("需要账号密码", "电脑拒绝了免密访问。", needsAccount: true)
            }
            if isLogin {
                return make("\(context)失败：账号或密码不对", "电脑拒绝了登录，检查用户名、密码和域。")
            }
            return make("\(context)失败：连接被拒绝", "确认文件共享已开启且防火墙放行。")
        }
        if lower.contains("unreachable") || lower.contains("no route")
            || lower.contains("network is down") || code == 51 || code == 64 || code == 65 || code == 50 {
            return make("\(context)失败：连不上这台电脑", "确认 IP、局域网和路由器未开设备隔离。")
        }
        if code == 57 || lower.contains("not connected") {
            return make("\(context)失败：连接已断开", "返回重新连接。")
        }
        if code == 52 || code == 53 || code == 54 || lower.contains("connection reset")
            || lower.contains("socket not connected") || lower.contains("network dropped") {
            return make("\(context)失败：连接被电脑断开", "电脑可能休眠或重启，确认在线后重试。")
        }
        if code == 22 || code == -22 || lower.contains("invalid argument") {
            if guestDenied {
                return make("需要账号密码", "电脑拒绝了免密访问。", needsAccount: true)
            }
            return make("\(context)失败：填写内容不对", "检查共享名、路径或文件名。")
        }
        if lower.contains("access denied") || lower.contains("permission") {
            if guestDenied { return needsAccount() }
            return make("\(context)失败：没有权限", "当前账号没有权限。")
        }
        return SmbErrorInfo(title: "\(context)失败", detail: "SMB 操作未完成。错误：\(raw)")
    }
}

enum SmbPreviewError: LocalizedError {
    case notConnected
    case binary
    var errorDescription: String? {
        switch self {
        case .notConnected: return "未连接 SMB 主机"
        case .binary: return "这是二进制文件，不能文本预览，长按可下载"
        }
    }
}

/// 系统压缩：NSFileCoordinator.forUploading 生成 zip，不引入新依赖。
enum SmbArchive {
    static func zipDirectory(at source: URL, to destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destination.path) {
            try fm.removeItem(at: destination)
        }
        let coordinator = NSFileCoordinator()
        var coordError: NSError?
        var copyError: Error?
        coordinator.coordinate(
            readingItemAt: source, options: [.forUploading], error: &coordError
        ) { zipURL in
            do {
                try fm.copyItem(at: zipURL, to: destination)
            } catch {
                copyError = error
            }
        }
        if let copyError { throw copyError }
        if let coordError { throw coordError }
        guard fm.fileExists(atPath: destination.path) else {
            throw NSError(
                domain: NSCocoaErrorDomain, code: NSFileWriteUnknownError,
                userInfo: [NSLocalizedDescriptionKey: "压缩完成但没有生成 zip 文件"])
        }
    }
}
