import AMSMB2
import Foundation
import Network
import Security

// MARK: - SMB 局域网文件（AMSMB2 / libsmb2）
//
// 手机访问内网电脑 SMB 共享，找贴片机配置文件：预览、下载、分享导出。
// 密码只存 Keychain，绝不进 UserDefaults / 日志。

struct SmbDiscoveredHost: Identifiable, Hashable {
    var name: String
    var id: String { name }
}

struct SmbRecent: Codable, Identifiable, Hashable {
    var host: String
    var port: Int
    var username: String
    var domain: String
    var anonymous: Bool
    var id: String { "\(host):\(port)/\(username)" }
    var label: String {
        anonymous ? "\(host)（匿名）" : "\(username)@\(host)"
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

/// 下载取消标记：progress 回调在 AMSMB2 的队列上跑，不能碰 MainActor 状态。
final class SmbCancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.lock(); cancelled = true; lock.unlock() }
    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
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
    @Published var recents: [SmbRecent] = []

    // 连接
    @Published var connecting = false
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

    private var manager: SMB2Manager?
    private var browser: NWBrowser?
    private static let recentsKey = "smb.recents.v1"

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.recentsKey),
           let list = try? JSONDecoder().decode([SmbRecent].self, from: data) {
            recents = list
        }
    }

    // MARK: 发现（Bonjour _smb._tcp）

    func startScan() {
        stopScan()
        discovered = []
        scanning = true
        let params = NWParameters()
        params.includePeerToPeer = false
        let browser = NWBrowser(
            for: .bonjour(type: "_smb._tcp", domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let names = results.compactMap { result -> String? in
                if case let .service(name, _, _, _) = result.endpoint { return name }
                return nil
            }.sorted()
            Task { @MainActor [weak self] in
                self?.discovered = names.map { SmbDiscoveredHost(name: $0) }
            }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor [weak self] in self?.scanning = false }
            }
        }
        self.browser = browser
        browser.start(queue: .main)
    }

    func stopScan() {
        browser?.cancel()
        browser = nil
        scanning = false
    }

    // MARK: 连接 / 登录

    /// host 可带端口（192.168.1.10:445）；port 参数优先于 host 里的。
    static func parseHost(_ raw: String, port: Int) -> (host: String, port: Int) {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        if let idx = trimmed.lastIndex(of: ":"),
           let p = Int(trimmed[trimmed.index(after: idx)...]),
           !trimmed[..<idx].contains(":") {
            return (String(trimmed[..<idx]), p)
        }
        return (trimmed, port)
    }

    func connect(host rawHost: String, port: Int = 445, username: String,
                 password: String, domain: String, anonymous: Bool) async {
        let (host, realPort) = Self.parseHost(rawHost, port: port)
        guard !host.isEmpty else {
            error = SmbErrorInfo(title: "主机为空", detail: "请输入 IP 或主机名。")
            return
        }
        connecting = true
        error = nil
        defer { connecting = false }

        var components = URLComponents()
        components.scheme = "smb"
        components.host = host
        if realPort != 445 { components.port = realPort }
        components.path = "/"
        guard let url = components.url else {
            error = SmbErrorInfo(title: "主机地址无效", detail: host)
            return
        }
        let credential: URLCredential? = anonymous
            ? nil
            : URLCredential(user: username, password: password, persistence: .none)
        guard let mgr = SMB2Manager(url: url, domain: domain, credential: credential) else {
            error = SmbErrorInfo(title: "无法初始化 SMB 客户端", detail: host)
            return
        }
        mgr.timeout = 15
        do {
            let list = try await mgr.listShares()
            manager = mgr
            let recent = SmbRecent(host: host, port: realPort, username: username,
                                   domain: domain, anonymous: anonymous)
            connected = recent
            shares = list.map { SmbShare(name: $0.name, comment: $0.comment) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            activeShare = nil
            currentPath = "/"
            entries = []
            remember(recent)
            if !anonymous && !password.isEmpty {
                SmbKeychain.save(password: password, host: host, username: username)
            }
        } catch {
            manager = nil
            connected = nil
            self.error = Self.classify(error, context: "登录 \(host)")
        }
    }

    func disconnect() {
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
        if let data = try? JSONEncoder().encode(recents) {
            UserDefaults.standard.set(data, forKey: Self.recentsKey)
        }
    }

    func forget(_ recent: SmbRecent) {
        recents.removeAll { $0.id == recent.id }
        if let data = try? JSONEncoder().encode(recents) {
            UserDefaults.standard.set(data, forKey: Self.recentsKey)
        }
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
        loadingDirectory = true
        error = nil
        defer { loadingDirectory = false }
        do {
            try await manager.connectShare(name: share.name)
            activeShare = share.name
            currentPath = "/"
            await loadDirectory(path: "/")
        } catch {
            self.error = Self.classify(error, context: "打开共享 \(share.name)")
        }
    }

    func backToShares() {
        activeShare = nil
        entries = []
        currentPath = "/"
    }

    func loadDirectory(path: String) async {
        guard let manager, activeShare != nil else { return }
        loadingDirectory = true
        error = nil
        defer { loadingDirectory = false }
        do {
            let raw = try await manager.contentsOfDirectory(atPath: path)
            currentPath = path
            entries = raw.compactMap { dict in
                guard let name = dict[.nameKey] as? String,
                      name != ".", name != ".." else { return nil }
                let isDir = (dict[.isDirectoryKey] as? Bool) ?? false
                let size = (dict[.fileSizeKey] as? NSNumber)?.int64Value ?? 0
                let modified = dict[.contentModificationDateKey] as? Date
                return SmbEntry(name: name, isDirectory: isDir, size: size,
                                modified: modified)
            }
        } catch {
            entries = []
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
        if let s = String(data: data, encoding: .utf8) { return (s, truncated) }
        let gb = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let s = String(data: data, encoding: gb) { return (s, truncated) }
        return (String(decoding: data, as: UTF8.self), truncated)
    }

    /// 下载到 Documents（重名加后缀），带进度与取消。返回落盘 URL，取消/失败返回 nil。
    func download(entry: SmbEntry) async -> URL? {
        guard let manager else { return nil }
        let docs = FileManager.default.urls(
            for: .documentDirectory, in: .userDomainMask)[0]
        var dest = docs.appendingPathComponent(entry.name)
        let base = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        var n = 1
        while FileManager.default.fileExists(atPath: dest.path) {
            let name = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            dest = docs.appendingPathComponent(name)
            n += 1
        }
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
                try await manager.downloadItem(atPath: path, to: dest) { bytes, total in
                    if box.isCancelled { return false }
                    if total > 0 {
                        let p = Double(bytes) / Double(total)
                        Task { @MainActor [weak self] in
                            self?.downloadProgress = p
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

    // MARK: 错误分类

    static func classify(_ error: Error, context: String) -> SmbErrorInfo {
        let ns = error as NSError
        let raw = "\(ns.domain) \(ns.code): \(ns.localizedDescription)"
        let lower = raw.lowercased()
        let title: String
        if lower.contains("logon") || lower.contains("password")
            || lower.contains("auth") || ns.code == 13 || ns.code == -13 {
            title = "\(context)失败：账号或密码不对（或无权限）"
        } else if lower.contains("timeout") || lower.contains("timed out") {
            title = "\(context)失败：超时，主机可能不在线或不在同一网段"
        } else if lower.contains("connect") || lower.contains("unreachable")
            || lower.contains("refused") || lower.contains("no route") {
            title = "\(context)失败：主机不可达，检查 IP 和 Wi-Fi 是否同网段"
        } else if lower.contains("permission") || lower.contains("access denied") {
            title = "\(context)失败：无权限访问"
        } else {
            title = "\(context)失败"
        }
        return SmbErrorInfo(title: title, detail: raw)
    }
}

enum SmbPreviewError: LocalizedError {
    case notConnected
    var errorDescription: String? { "未连接 SMB 主机" }
}
