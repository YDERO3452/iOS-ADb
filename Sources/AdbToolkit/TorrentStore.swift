import Foundation
import SwiftUI
import SwiftTorrent

// MARK: - 磁力 / 种子下载
//
// 引擎：SwiftTorrent（纯 Swift BitTorrent 库，README 声明 MIT，固定 main 提交）。
// 说明：libtorrent 目前没有可用的 iOS 17 SwiftPM 集成（见 Package.swift 注释），
// 所以本功能只承诺用户确认添加的磁力/种子任务在 App 前台运行；
// 支持 tracker（HTTP/UDP）+ BEP-9 元数据交换，不把 DHT 节点结果注入任务。
// 磁力链接本身没带 tracker 时附加一组公共 tracker，否则无法发现 peer。

struct TorrentJob: Identifiable, Hashable {
    let id: UUID
    var name: String
    var infoHash: String
    var sourceLabel: String
    var saveDirectory: URL
    var phase: TorrentJobPhase = .preparing
    var progress: Double = 0
    var downloaded: Int64 = 0
    var total: Int64 = 0
    var downloadRate: Double = 0
    var uploadRate: Double = 0
    var peers: Int = 0
    var files: [String] = []
    var errorMessage: String?
    var isPaused = false
    var addedAt: Date = Date()
}

enum TorrentJobPhase: String {
    case preparing, metadata, downloading, seeding, paused, stopped, error

    var title: String {
        switch self {
        case .preparing: return "准备中"
        case .metadata: return "获取元数据"
        case .downloading: return "下载中"
        case .seeding: return "已完成"
        case .paused: return "已暂停"
        case .stopped: return "已停止"
        case .error: return "出错"
        }
    }
}

@MainActor
final class TorrentStore: ObservableObject {
    static let torrentRoot: URL = AppDirs.documents.appendingPathComponent("Torrents", isDirectory: true)

    /// 磁力链接不带 tracker 时补这些公共 tracker（只用于发现 peer）。
    private static let fallbackTrackers = [
        "udp://tracker.opentrackr.org:1337/announce",
        "udp://open.stealth.si:80/announce",
        "udp://tracker.torrent.eu.org:451/announce",
        "udp://exodus.desync.com:6969/announce",
        "http://tracker.opentrackr.org:1337/announce",
    ]

    @Published var jobs: [TorrentJob] = []
    @Published var error: String?
    @Published var notice: String?
    @Published var adding = false

    private var session: Session?
    private var handles: [UUID: TorrentHandle] = [:]
    private var pollTask: Task<Void, Never>?

    private func ensureSession() -> Session {
        if let session { return session }
        let settings = SessionSettings(
            listenPort: 6881,
            maxConnections: 120,
            maxConnectionsPerTorrent: 40,
            downloadRateLimit: 0,
            uploadRateLimit: 64 * 1024,
            dhtEnabled: false,
            dhtPort: 6881,
            userAgent: "AdbToolkit/1.0",
            savePath: Self.torrentRoot.path)
        let created = Session(settings: settings)
        session = created
        return created
    }

    private func ensurePolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.pollOnce()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    func shutdown() {
        pollTask?.cancel()
        pollTask = nil
        let currentHandles = Array(handles.values)
        let currentSession = session
        handles.removeAll()
        session = nil
        Task {
            for handle in currentHandles {
                await handle.pause()
            }
            if let currentSession {
                try? await currentSession.shutdown()
            }
        }
    }

    // MARK: 添加任务

    func addMagnet(_ raw: String) async {
        guard !adding else { return }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            error = "请填写磁力链接（magnet:?xt=urn:btih:...）。"
            return
        }
        guard let parsed = MagnetLink(uri: text) else {
            error = "磁力链接格式不对：需要 magnet:?xt=urn:btih:<40 位十六进制或 32 位 Base32>。"
            return
        }
        let magnet: MagnetLink
        if parsed.trackers.isEmpty {
            magnet = MagnetLink(infoHash: parsed.infoHash,
                                displayName: parsed.displayName,
                                trackers: Self.fallbackTrackers,
                                webSeeds: parsed.webSeeds)
        } else {
            magnet = parsed
        }
        adding = true
        defer { adding = false }
        let id = UUID()
        let dir = Self.torrentRoot.appendingPathComponent(
            id.uuidString.prefix(8).lowercased(), isDirectory: true)
        let name = magnet.displayName?.isEmpty == false
            ? magnet.displayName! : "获取元数据…"
        let infoHash = magnet.infoHash.description
        let session = ensureSession()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let params = AddTorrentParams(magnetLink: magnet, savePath: dir.path)
            let handle = try await session.addTorrent(params)
            handles[id] = handle
            jobs.insert(TorrentJob(
                id: id, name: name, infoHash: infoHash,
                sourceLabel: parsed.trackers.isEmpty ? "磁力（已补公共 tracker）" : "磁力",
                saveDirectory: dir), at: 0)
            ensurePolling()
        } catch {
            try? FileManager.default.removeItem(at: dir)
            self.error = "添加磁力任务失败：\(error.localizedDescription)"
        }
    }

    func addTorrentFile(url source: URL) async {
        guard !adding else { return }
        adding = true
        defer { adding = false }
        let accessed = source.startAccessingSecurityScopedResource()
        defer { if accessed { source.stopAccessingSecurityScopedResource() } }
        do {
            let values = try source.resourceValues(forKeys: [.fileSizeKey])
            if let size = values.fileSize, size > 20 * 1024 * 1024 {
                error = "种子文件过大（超过 20MB），可能不是正常的 .torrent。"
                return
            }
            let data = try Data(contentsOf: source)
            let info = try TorrentInfo.parse(from: data)
            if let reason = Self.validate(info) {
                error = reason
                return
            }
            let hasTracker = !(info.announceURL ?? "").isEmpty
                || info.announceList.contains { tier in
                    tier.contains { !$0.isEmpty }
                }
            if !hasTracker {
                error = "这个种子没有 tracker，当前引擎没有接入 DHT peer 发现，无法下载；请改用带 tracker 的种子或磁力链接。"
                return
            }
            let id = UUID()
            let dir = Self.torrentRoot.appendingPathComponent(
                id.uuidString.prefix(8).lowercased(), isDirectory: true)
            let session = ensureSession()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let params = AddTorrentParams(torrentInfo: info, savePath: dir.path)
            let handle = try await session.addTorrent(params)
            handles[id] = handle
            jobs.insert(TorrentJob(
                id: id,
                name: info.name,
                infoHash: info.infoHash.description,
                sourceLabel: source.lastPathComponent,
                saveDirectory: dir,
                total: info.totalSize,
                files: info.files.map(\.path)), at: 0)
            ensurePolling()
        } catch {
            let message: String
            if let localized = error as? LocalizedError,
               let description = localized.errorDescription {
                message = description
            } else {
                message = String(describing: error)
            }
            self.error = "读取种子文件失败：\(message)"
        }
    }

    /// 拒绝路径穿越/绝对路径/异常条目，避免种子把文件写到任务目录之外。
    private static func validate(_ info: TorrentInfo) -> String? {
        let name = info.name
        if name.isEmpty || name == "." || name == ".."
            || name.contains("/") || name.contains("\\") || name.contains("\0") {
            return "种子名称不合法。"
        }
        if info.files.isEmpty { return "种子里没有文件。" }
        if info.files.count > 20000 { return "种子文件数超过 20000，已拒绝。" }
        for file in info.files {
            if file.length < 0 { return "种子文件大小不合法。" }
            if file.path.isEmpty || file.path.hasPrefix("/") || file.path.contains("\\")
                || file.path.contains("\0") {
                return "种子包含非法路径：\(file.path.prefix(80))"
            }
            let parts = file.path.split(separator: "/", omittingEmptySubsequences: false)
            if parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) {
                return "种子包含路径穿越：\(file.path.prefix(80))"
            }
        }
        if info.totalSize < 0 { return "种子总大小不合法。" }
        return nil
    }

    // MARK: 轮询状态

    private func pollOnce() async {
        guard session != nil else { return }
        for id in Array(handles.keys) {
            guard let handle = handles[id] else { continue }
            let status = await handle.status()
            let files = await handle.getFiles()
            guard let index = jobs.firstIndex(where: { $0.id == id }) else { continue }
            var job = jobs[index]
            if job.infoHash.isEmpty { job.infoHash = status.infoHash.description }
            if !status.name.isEmpty, status.name != "Unknown" { job.name = status.name }
            if let files, !files.isEmpty {
                let paths = files.map(\.path)
                if job.files != paths { job.files = paths }
            }
            switch status.state {
            case .checkingFiles:
                job.phase = .preparing
            case .downloadingMetadata:
                job.phase = .metadata
            case .downloading:
                job.phase = .downloading
            case .seeding:
                job.phase = .seeding
            case .paused:
                job.phase = .paused
                job.isPaused = true
            case .stopped:
                job.phase = .stopped
            case .error:
                job.phase = .error
                job.errorMessage = "下载引擎报告错误"
            }
            job.progress = status.state == .seeding ? 1 : min(max(status.progress, 0), 1)
            job.downloaded = status.totalDownloaded
            job.total = status.totalSize
            job.downloadRate = status.downloadRate
            job.uploadRate = status.uploadRate
            job.peers = status.numPeers
            jobs[index] = job
        }
    }

    // MARK: 控制

    func togglePause(_ job: TorrentJob) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }),
              let handle = handles[job.id] else { return }
        let shouldResume = jobs[index].isPaused || jobs[index].phase == .paused || jobs[index].phase == .stopped || jobs[index].phase == .error
        if shouldResume {
            jobs[index].isPaused = false
            jobs[index].phase = .preparing
            Task { [weak self] in
                do {
                    try await handle.resume()
                } catch {
                    self?.error = "恢复任务失败：\(error.localizedDescription)"
                }
            }
        } else {
            jobs[index].isPaused = true
            jobs[index].phase = .paused
            Task {
                await handle.pause()
            }
        }
    }

    func remove(_ job: TorrentJob, deleteFiles: Bool) {
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs.remove(at: index)
        let handle = handles.removeValue(forKey: job.id)
        let hash = InfoHash(hex: job.infoHash)
        let directory = job.saveDirectory
        let safeToDelete = Self.isInsideTorrentRoot(directory)
        let session = self.session
        Task {
            if let handle {
                await handle.pause()
            }
            if let hash, let session {
                await session.removeTorrent(hash, deleteFiles: false)
            }
            if deleteFiles && safeToDelete {
                try? FileManager.default.removeItem(at: directory)
            }
        }
        if jobs.isEmpty {
            pollTask?.cancel()
            pollTask = nil
        }
    }

    private static func isInsideTorrentRoot(_ url: URL) -> Bool {
        let root = torrentRoot.standardizedFileURL.path
        let path = url.standardizedFileURL.path
        return path.hasPrefix(root + "/")
    }
}
