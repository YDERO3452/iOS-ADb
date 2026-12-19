import ADBKit
import AMSMB2
import Darwin
import Foundation
import Network
import Security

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
    var subtitle: String {
        if !address.isEmpty, address != name { return address }
        return isBonjour ? "自动发现" : "扫描发现"
    }
}

/// 浏览 _smb._tcp 并顺带解析出 IPv4，用来和 /24 端口扫描结果合并去重。
final class SmbBonjourScan: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var services: [NetService] = []
    private var found: [String: String] = [:]
    private var stopped = false
    private let onUpdate: ([SmbDiscoveredHost]) -> Void

    init(onUpdate: @escaping ([SmbDiscoveredHost]) -> Void) {
        self.onUpdate = onUpdate
        super.init()
    }

    func start() {
        browser.delegate = self
        browser.searchForServices(ofType: "_smb._tcp.", inDomain: "local.")
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        browser.stop()
        browser.delegate = nil
        services.forEach { $0.stop() }
        services.removeAll()
        found.removeAll()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService,
                           moreComing: Bool) {
        guard !stopped else { return }
        if found[service.name] == nil {
            found[service.name] = ""
            service.delegate = self
            services.append(service)
            service.resolve(withTimeout: 1.5)
            emit()
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService,
                           moreComing: Bool) {
        guard !stopped else { return }
        if found.removeValue(forKey: service.name) != nil { emit() }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        // 本地网络权限被拒或广播失败：/24 端口扫描仍会继续，不在这里中断。
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard !stopped, let dataList = sender.addresses else { return }
        guard let ip = dataList.compactMap({ BonjourHarvest.ipv4(from: $0) }).first else { return }
        found[sender.name] = ip
        emit()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        // 解析失败保留服务名，仍可手动点选。
    }

    private func emit() {
        guard !stopped else { return }
        let hosts = found.map {
            SmbDiscoveredHost(name: $0.key, address: $0.value, isBonjour: true)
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
private final class SmbConnectRaceBox<T>: @unchecked Sendable {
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
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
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
    @Published var recents: [SmbRecent] = []
    @Published var favorites: [SmbRecent] = []

    // 连接
    @Published var connecting = false
    @Published var connectingHost: String?
    @Published var connected: SmbRecent?
    @Published var shares: [SmbShare] = []
    @Published var activeShare: String?
    @Published var currentPath = "/"
    @Published var entries: [SmbEntry] = []
    @Published var loadingDirectory = false
    @Published var error: SmbErrorInfo?

    // 下载
    @Published var downloadingName: String?
    @Published var downloadProgress: Double = 0
    private var downloadBox: SmbCancelBox?
    private var downloadTask: Task<URL?, Never>?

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
    private var connectGeneration = GenerationCounter()
    private var connectCancel: SmbCancelBox?
    /// 目录加载代次：快速切换目录时旧请求晚返回不能覆盖新目录。
    private var directoryGeneration = 0
    private static let recentsKey = "smb.recents.v1"
    private static let favoritesKey = "smb.favorites.v1"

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

    // MARK: 发现（Bonjour + 本机 /24 TCP 445）

    func startScan() {
        stopScan()
        discovered = []
        scanFinished = false
        scanProgress = 0
        scanScanned = 0
        scanTotal = 0
        scanMessage = nil
        bonjourFound = []
        subnetFound = []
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
        bonjourScan = bonjour
        bonjour.start()

        scanTask = Task { [weak self] in
            guard let self else { return }
            let subnetTask = Task {
                await self.scanSubnet(generation: generation, cancel: cancel)
            }
            // Bonjour 没有“扫完”事件，给 3 秒发现窗口后收掉；子网扫描并发跑。
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if Task.isCancelled || !self.scanGeneration.isCurrent(generation) {
                cancel.cancel()
                subnetTask.cancel()
                return
            }
            self.bonjourScan?.stop()
            self.bonjourScan = nil
            await subnetTask.value
            if Task.isCancelled || !self.scanGeneration.isCurrent(generation) { return }
            self.finishScan(generation: generation)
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

    private func scanSubnet(generation: Int, cancel: SmbCancelBox) async {
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        guard let iface = NetworkInfo.wifi() else {
            if scanGeneration.isCurrent(generation) {
                scanMessage = "未连接 Wi-Fi，无法扫描局域网"
            }
            return
        }
        let parts = iface.ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else {
            if scanGeneration.isCurrent(generation) {
                scanMessage = "没有拿到本机局域网地址"
            }
            return
        }
        let base = "\(parts[0]).\(parts[1]).\(parts[2])"
        let own = parts[3]
        let hosts = (1...254).filter { $0 != own }.map { "\(base).\($0)" }
        if scanGeneration.isCurrent(generation) {
            scanTotal = hosts.count
        }

        let open = await PortProbe.scanPort(
            hosts: hosts,
            port: 445,
            timeout: 0.8,
            concurrency: 48,
            progress: { [weak self] done, total in
                Task { @MainActor [weak self] in
                    guard let self, self.scanGeneration.isCurrent(generation) else { return }
                    self.scanScanned = done
                    self.scanProgress = total > 0 ? Double(done) / Double(total) : 0
                }
            },
            isCancelled: { cancel.isCancelled })

        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        subnetFound = open
        mergeDiscovered()
    }

    private func finishScan(generation: Int) {
        guard scanGeneration.isCurrent(generation) else { return }
        scanning = false
        scanFinished = true
        scanProgress = 1
        if scanTotal > 0 { scanScanned = scanTotal }
    }

    /// Bonjour 名称 + /24 开放 445 的主机按 IP 去重合并，有名字的排前面。
    private func mergeDiscovered() {
        var merged: [String: SmbDiscoveredHost] = [:]
        for host in bonjourFound {
            let key = host.address.isEmpty ? "bonjour:\(host.name.lowercased())" : host.address
            merged[key] = host
        }
        for ip in subnetFound {
            if var existing = merged[ip] {
                if existing.address.isEmpty { existing.address = ip }
                existing.isBonjour = true
                merged[ip] = existing
            } else {
                merged[ip] = SmbDiscoveredHost(name: ip, address: ip, isBonjour: false)
            }
        }
        discovered = merged.values.sorted { lhs, rhs in
            let lhsNamed = lhs.isBonjour && lhs.name != lhs.address
            let rhsNamed = rhs.isBonjour && rhs.name != rhs.address
            if lhsNamed != rhsNamed { return lhsNamed }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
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

    func connect(host rawHost: String, port: Int = 445, username rawUsername: String,
                 password: String, domain rawDomain: String, anonymous: Bool,
                 shareName rawShare: String = "") async {
        guard !connecting else { return }
        let username = rawUsername.trimmingCharacters(in: .whitespaces)
        let domain = rawDomain.trimmingCharacters(in: .whitespaces)
        let shareName = rawShare.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if shareName.contains("/") {
            error = SmbErrorInfo(title: "共享名无效", detail: "共享名里不能包含 /。只填共享名，如 Users 或 D$。")
            return
        }
        let (host, realPort) = Self.parseHost(rawHost, port: port)
        guard !host.isEmpty else {
            error = SmbErrorInfo(title: "主机为空", detail: "请输入 IP 或主机名。")
            return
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
        guard !cancel.isCancelled else { return }

        let started = Date()
        let totalTimeout: TimeInterval = 10

        // IP 字面量先做 TCP 预检，把拒绝/不可达/超时在登录前分开报清楚。
        if Self.isIPv4Literal(host), let port16 = UInt16(exactly: realPort) {
            let preflightTimeout = totalTimeout
            let outcome = await PortProbe.check(host: host, port: port16, timeout: preflightTimeout)
            guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else { return }
            switch outcome {
            case .open:
                break
            case .refused:
                self.error = SmbErrorInfo(
                    title: "连接被拒绝",
                    detail: "\(host):\(realPort) 拒绝了连接。确认电脑已开启文件共享，且防火墙允许文件共享。")
                return
            case .timeout:
                self.error = SmbErrorInfo(
                    title: "连接超时",
                    detail: "\(host) 在 \(Int(preflightTimeout)) 秒内没有响应。确认电脑已开机，并与手机连接同一个 Wi-Fi。")
                return
            case .unreachable:
                self.error = SmbErrorInfo(
                    title: "主机不可达",
                    detail: "无法访问 \(host)。确认 IP 没有写错，手机和电脑在同一个局域网。")
                return
            case .failed:
                break
            }
        }
        let remaining = max(0.2, totalTimeout - Date().timeIntervalSince(started))

        var components = URLComponents()
        components.scheme = "smb"
        components.host = host
        if realPort != 445 { components.port = realPort }
        components.path = "/"
        guard let url = components.url else {
            error = SmbErrorInfo(title: "主机地址无效", detail: host)
            return
        }
        // 匿名传 nil：AMSMB2 会以 guest + NULL 密码走 libsmb2 的匿名握手。
        // 不能传 user:"guest", password:""：旧版 AMSMB2 会把 "" 设成非空字符串，
        // libsmb2 因此按普通 NTLM 登录处理，Windows 上返回 ACCESS_DENIED (NSPOSIXErrorDomain 1)。
        let credential: URLCredential? = anonymous
            ? nil
            : URLCredential(user: username, password: password, persistence: .none)
        guard let mgr = SMB2Manager(url: url, domain: domain, credential: credential) else {
            error = SmbErrorInfo(title: "无法初始化 SMB 客户端", detail: host)
            return
        }
        mgr.timeout = 10
        do {
            var list: [(name: String, comment: String)] = []
            if !shareName.isEmpty {
                // 用户指定了共享名：直接连该共享，绕过部分 Windows/NAS 禁止枚举 IPC$ 的限制。
                try await Self.runWithTimeout(seconds: remaining, cancel: cancel) {
                    try await mgr.connectShare(name: shareName)
                }
                guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else {
                    Task { try? await mgr.disconnectShare(gracefully: true) }
                    return
                }
                // 不要在这里再调 listShares：AMSMB2 内部会把 client 切到 IPC$ 并在结束时断开，
                // 刚刚连上的共享会被踢掉。共享列表留空，返回共享页时仍可手动输入共享名。
            } else {
                list = try await Self.runWithTimeout(seconds: remaining, cancel: cancel) {
                    try await mgr.listShares()
                }
            }
            guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else {
                Task { try? await mgr.disconnectShare(gracefully: true) }
                return
            }
            let old = manager
            manager = mgr
            if let old { Task { try? await old.disconnectShare(gracefully: true) } }
            let recent = SmbRecent(host: host, port: realPort, username: username,
                                   domain: domain, anonymous: anonymous,
                                   share: shareName.isEmpty ? nil : shareName)
            connected = recent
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
        } catch {
            Task { try? await mgr.disconnectShare(gracefully: true) }
            guard !cancel.isCancelled, connectGeneration.isCurrent(generation) else { return }
            if let failure = error as? SmbConnectFailure, failure == .cancelled { return }
            manager = nil
            connected = nil
            shares = []
            activeShare = nil
            entries = []
            currentPath = "/"
            let context = shareName.isEmpty
                ? "登录 \(host)"
                : "打开共享 \(shareName)"
            self.error = Self.classify(error, context: context, anonymous: anonymous)
        }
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
        packBox?.cancel()
        pendingPack = nil
    }

    func disconnect() {
        cancelAll()
        directoryGeneration += 1
        let mgr = manager
        manager = nil
        connected = nil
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
            self.error = Self.classify(error, context: "打开共享 \(share.name)")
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
            self.error = Self.classify(error, context: "读取目录 \(path)")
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

    /// 下载到 Documents（重名加后缀），带进度与取消。返回落盘 URL，取消/失败返回 nil。
    func download(entry: SmbEntry) async -> URL? {
        // 防重入：与打包/另一下载并发会互相覆盖取消标记和进度。
        guard let manager, downloadingName == nil, packProgress == nil,
              !packing else { return nil }
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        let dest = Self.uniqueFileURL(in: docs, name: entry.name, ext: "")
        let box = SmbCancelBox()
        downloadBox = box
        downloadingName = entry.name
        downloadProgress = 0
        defer {
            downloadingName = nil
            downloadBox = nil
            downloadTask = nil
        }
        let path = childPath(of: entry)
        let task = Task<URL?, Never> { [weak self] in
            do {
                let knownSize = entry.size
                try await manager.downloadItem(atPath: path, to: dest) { bytes, total in
                    if box.isCancelled { return false }
                    let denominator = total > 0 ? total : knownSize
                    if denominator > 0 {
                        let p = min(1, Double(bytes) / Double(denominator))
                        Task { @MainActor [weak self] in
                            guard let self, self.downloadBox === box else { return }
                            self.downloadProgress = p
                        }
                    }
                    return true
                }
                return box.isCancelled ? nil : dest
            } catch {
                if !box.isCancelled {
                    let info = Self.classify(error, context: "下载 \(entry.name)")
                    await MainActor.run { [weak self] in self?.error = info }
                }
                try? FileManager.default.removeItem(at: dest)
                return nil
            }
        }
        downloadTask = task
        return await task.value
    }

    func cancelDownload() {
        downloadBox?.cancel()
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
                self.error = Self.classify(error, context: "扫描 \(title)")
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
        packing = true
        packBox = box
        var progress = SmbPackProgress(
            title: plan.title, phase: .downloading,
            filesTotal: plan.items.count, bytesTotal: plan.totalBytes)
        packProgress = progress
        defer {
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

    /// 把 AMSMB2 / libsmb2 的 POSIXError 和 NTSTATUS 文本翻成用户能照做的中文提示。
    /// 注意 libsmb2 把 STATUS_LOGON_FAILURE 映射成 ECONNREFUSED(61)，所以必须先看原始
    /// NTSTATUS/描述文本，再看 POSIX errno，不能只按 errno 判断。
    static func classify(_ error: Error, context: String, anonymous: Bool = false) -> SmbErrorInfo {
        if let failure = error as? SmbConnectFailure {
            switch failure {
            case .timeout:
                return SmbErrorInfo(
                    title: "\(context)失败：连接超时",
                    detail: "10 秒内没有连上主机。确认电脑在线、文件共享已开启，且和手机在同一个 Wi-Fi。")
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
        let code = ns.code

        func make(_ title: String, _ detail: String) -> SmbErrorInfo {
            SmbErrorInfo(title: title, detail: "\(detail)\n\n原始错误：\(raw)")
        }

        // 1. 先按 libsmb2 文本里的 NTSTATUS 精确分类（不同 NTSTATUS 可能映射到同一个 errno）。
        if lower.contains("status_logon_failure") || lower.contains("0xc000006d")
            || lower.contains("status_wrong_password") || lower.contains("0xc000006a")
            || lower.contains("status_no_such_user") || lower.contains("0xc0000064") {
            return make("\(context)失败：账号或密码不对",
                        "检查用户名和密码（注意大小写、输入法状态）。NAS 账号可能需要填写域/工作组；Windows 本地账号可尝试 主机名\\用户名。")
        }
        if lower.contains("status_account_disabled") || lower.contains("0xc0000072")
            || lower.contains("status_account_restriction") || lower.contains("0xc000006e")
            || lower.contains("status_password_expired") || lower.contains("0xc0000071")
            || lower.contains("status_password_must_change") || lower.contains("0xc0000224") {
            return make("\(context)失败：账号被限制或已禁用",
                        "这个账号当前不能登录（被禁用、密码过期或不允许从网络访问）。换一个有权限的账号，或先在电脑上解除限制。")
        }
        if lower.contains("status_bad_network_name") || lower.contains("0xc00000cc")
            || lower.contains("status_object_name_not_found") || lower.contains("0xc0000034")
            || lower.contains("status_no_such_file") || lower.contains("0xc000000f") {
            if isOpenShare {
                return make("\(context)失败：共享不存在",
                            "服务器上没有这个共享名。核对共享名称（隐藏共享如 D$、Users$、IPC$ 也要写完整）；也可返回共享列表重选。")
            }
            return make("\(context)失败：文件或目录不存在",
                        "路径可能已改名或被删除，返回上一级刷新后再试。")
        }
        if lower.contains("status_access_denied") || lower.contains("0xc0000022")
            || lower.contains("status_network_access_denied") || lower.contains("0xc00000c3") {
            if (isLogin || isOpenShare), anonymous {
                return make("匿名登录被拒绝",
                            "这台电脑/NAS 不允许匿名（Guest）访问，常见于 Windows 10/11 默认关闭「不安全的来宾登录」，或 NAS 未启用 Guest 账号。请关闭匿名、改填这台电脑的账号和密码；若必须匿名，需在电脑上启用 Guest 并在组策略/注册表允许不安全的来宾登录。")
            }
            if isLogin {
                return make("\(context)失败：账号无权限或密码不对",
                            "服务器拒绝了登录。先核对账号密码和域；确认无误仍失败，可能是该账号没有网络登录权限、Guest 被禁用，或服务器限制了 SMB 共享枚举（IPC$）。可在下方「共享名」直接填写共享名（如 Users、D$）再试。")
            }
            return make("\(context)失败：无权限访问",
                        "这个账号不能访问该共享或文件。换有权限的账号，或在电脑上给账号添加共享/文件夹权限。")
        }
        if lower.contains("status_sharing_violation") || lower.contains("0xc0000043") {
            return make("\(context)失败：文件正在被占用",
                        "共享上的文件正被其他程序打开。请先在电脑上关闭占用它的程序再试。")
        }
        if lower.contains("status_disk_full") || lower.contains("0xc000007f") {
            return make("\(context)失败：对方磁盘空间不足", "清理电脑/NAS 上的磁盘空间后重试。")
        }
        if lower.contains("status_invalid_parameter") || lower.contains("0xc000000d")
            || lower.contains("status_object_name_invalid") || lower.contains("0xc0000033") {
            return make("\(context)失败：路径或参数不对",
                        "文件名/路径含服务器不接受的字符，或共享名写法不对。返回上一级并用短文件名重试。")
        }
        if lower.contains("status_io_timeout") || lower.contains("0xc00000b5") {
            return make("\(context)失败：连接超时",
                        "服务器长时间没有响应。确认电脑在线、Wi-Fi 信号稳定，且休眠/节能没有断开网络。")
        }
        if lower.contains("status_cancelled") || lower.contains("0xc0000120") {
            return make("\(context)已取消", "操作已取消。")
        }
        if lower.contains("status_not_supported") || lower.contains("0xc00000bb")
            || lower.contains("status_not_implemented") || lower.contains("0xc0000002") {
            return make("\(context)失败：服务器不支持该操作",
                        "这台设备可能只支持旧版 SMB1 或限制了此功能。确认电脑已启用 SMB2/3 文件共享。")
        }

        // 2. 再看 POSIX errno / 系统描述。Darwin 上 ETIMEDOUT=60，ECONNREFUSED=61，EACCES=13，EPERM=1。
        if lower.contains("timed out") || lower.contains("timeout")
            || code == 60 || code == 110 {
            return make("\(context)失败：连接超时",
                        "主机没有在限定时间内响应。确认电脑已开机、文件和打印机共享已开启，手机和电脑在同一 Wi-Fi。")
        }
        if lower.contains("logon") || lower.contains("password") || lower.contains("authentication") {
            return make("\(context)失败：账号或密码不对",
                        "检查用户名和密码，以及可选的域/工作组。")
        }
        if code == 13 || code == -13 || lower.contains("permission denied") {
            if isLogin, anonymous {
                return make("匿名登录被拒绝",
                            "这台电脑/NAS 不允许匿名（Guest）访问。关闭匿名开关，改填电脑账号和密码；或在电脑上启用 Guest 并允许不安全的来宾登录。")
            }
            return make("\(context)失败：账号无权限或密码不对",
                        "核对账号密码；若确认无误，可能是共享权限或服务器限制了共享枚举，可填写共享名直接连接。")
        }
        if code == 1 || lower.contains("operation not permitted") {
            if (isLogin || isOpenShare), anonymous {
                return make("匿名登录被拒绝",
                            "这台电脑/NAS 不允许匿名（Guest）访问（Windows 默认禁用不安全的来宾登录，NAS 通常默认关闭 Guest）。请关闭匿名，改填这台电脑的账号和密码；或在电脑上启用 Guest。")
            }
            if isLogin {
                return make("\(context)失败：账号无权限或密码不对",
                            "服务器拒绝了登录（ACCESS_DENIED / EPERM）。核对账号密码；若确认无误，可能是账号无网络登录权限或服务器不允许枚举共享，可在「共享名」填写共享名后重试。")
            }
            return make("\(context)失败：无权限访问",
                        "账号对该共享/文件没有权限。换有权限的账号，或在电脑上调整共享与 NTFS 权限。")
        }
        if lower.contains("bad_network_name") || (isOpenShare && (code == 2 || code == -2))
            || lower.contains("no such file or directory") {
            if isOpenShare {
                return make("\(context)失败：共享不存在",
                            "服务器上没有这个共享名。核对拼写；隐藏共享需带 $（如 D$、Users$）。")
            }
            return make("\(context)失败：文件或目录不存在",
                        "路径可能已改名或被删除。返回上一级刷新后再试。")
        }
        if lower.contains("refused") || code == 61 {
            if isLogin {
                return make("\(context)失败：账号或密码不对",
                            "服务器在登录阶段拒绝了连接（SMB 的 STATUS_LOGON_FAILURE 会被 libsmb2 映射成 ECONNREFUSED）。检查用户名、密码和域。")
            }
            return make("\(context)失败：连接被拒绝",
                        "主机在线但拒绝了连接。确认电脑已开启 SMB 文件共享，防火墙允许 445 端口。")
        }
        if lower.contains("unreachable") || lower.contains("no route")
            || lower.contains("network is down") || code == 51 || code == 64 || code == 65 || code == 50 {
            return make("\(context)失败：主机不可达",
                        "检查 IP 是否写错、手机和电脑是否在同一 Wi-Fi/网段，以及路由器是否开启了 AP 隔离。")
        }
        if code == 57 || lower.contains("not connected") {
            return make("\(context)失败：连接已断开", "连接已失效，返回重新连接主机。")
        }
        if code == 52 || code == 53 || code == 54 || lower.contains("connection reset")
            || lower.contains("socket not connected") || lower.contains("network dropped") {
            return make("\(context)失败：连接被服务器断开",
                        "电脑可能休眠、重启或 Wi-Fi 抖动。确认电脑仍在线后重试。")
        }
        if code == 22 || code == -22 || lower.contains("invalid argument") {
            return make("\(context)失败：请求参数不对",
                        "共享名、路径或文件名可能不符合服务器要求。检查后重试。")
        }
        if lower.contains("access denied") || lower.contains("permission") {
            return make("\(context)失败：无权限访问", "当前账号没有访问该共享或文件的权限。")
        }
        return make("\(context)失败", "SMB 操作没有完成。请重试；若仍失败，把下面的原始错误发给开发者排查。")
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
