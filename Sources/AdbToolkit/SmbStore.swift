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

    // 文件夹打包下载
    @Published var packProgress: SmbPackProgress?
    @Published var pendingPack: SmbPackPlan?
    private var packBox: SmbCancelBox?
    private var packing = false

    private var manager: SMB2Manager?
    private var browser: NWBrowser?
    /// 目录加载代次：快速切换目录时旧请求晚返回不能覆盖新目录。
    private var directoryGeneration = 0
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

    func connect(host rawHost: String, port: Int = 445, username rawUsername: String,
                 password: String, domain rawDomain: String, anonymous: Bool) async {
        guard !connecting else { return }
        let username = rawUsername.trimmingCharacters(in: .whitespaces)
        let domain = rawDomain.trimmingCharacters(in: .whitespaces)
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
            let old = manager
            manager = mgr
            if let old { Task { try? await old.disconnectShare(gracefully: true) } }
            let recent = SmbRecent(host: host, port: realPort, username: username,
                                   domain: domain, anonymous: anonymous)
            connected = recent
            shares = list.map { SmbShare(name: $0.name, comment: $0.comment) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            activeShare = nil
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
        } catch {
            manager = nil
            connected = nil
            shares = []
            activeShare = nil
            entries = []
            currentPath = "/"
            self.error = Self.classify(error, context: "登录 \(host)")
        }
    }

    /// 取消进行中的下载与打包（断开连接、关闭页面时调用，
    /// 否则任务会拿着旧 manager 在后台继续跑完且无处汇报）。
    func cancelAll() {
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
