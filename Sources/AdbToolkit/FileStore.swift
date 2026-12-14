import ADBKit
import Foundation
import UIKit

/// 缩略图并发闸门：一屏 20 个文件行同时触发 20 个独立 sync 流，
/// adbd 那边是 20 个线程一起开文件，低端机/电视盒直接顶不住，
/// OKAY 迟迟不回就会超时，现象是「图全读不出来」，再叠加上面的 CLSE 问题就整条断。
private actor ThumbnailGate {
    static let shared = ThumbnailGate(limit: 3)
    private let limit: Int
    private var running = 0
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var order: [UUID] = []

    init(limit: Int) {
        self.limit = limit
    }

    func acquire() async throws {
        if running < limit {
            running += 1
            return
        }
        let id = UUID()
        order.append(id)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                waiters[id] = continuation
            }
        } onCancel: {
            // 行滚出屏幕时 SwiftUI 会取消 task，排队里的名额必须一起摘掉，
            // 否则等待者永远挂着，名额也被它占着
            Task { await self.drop(id) }
        }
    }

    private func drop(_ id: UUID) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        continuation.resume(throwing: CancellationError())
    }

    func release() {
        while let id = order.first {
            order.removeFirst()
            if let continuation = waiters.removeValue(forKey: id) {
                continuation.resume()
                return
            }
        }
        running -= 1
    }
}

@MainActor
final class FileStore: ObservableObject {
    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "bmp", "gif", "tiff"
    ]

    unowned let model: AdbModel

    @Published var files: [FileEntry] = []
    @Published var currentPath = "/sdcard"
    @Published var fileQuery = ""
    @Published var fileSort: FileSortMode = .name
    @Published var thumbnails: [String: UIImage] = [:]
    /// 缩略图插入顺序，超限时按最旧淘汰；直接 removeAll 会把屏幕上正在显示的
    /// 缩略图一起清掉，列表当场闪白并集体重拉
    var thumbnailOrder: [String] = []
    @Published var localFiles: [FileEntry] = []
    @Published var renameTarget: FileEntry?

    private var browseGeneration = GenerationCounter()

    init(model: AdbModel) {
        self.model = model
    }

    // MARK: - 远端目录

    func browse(path: String) async {
        guard let client = model.client else { model.append("先连接一台设备"); return }
        let generation = browseGeneration.next()
        do {
            let entries = try await client.listDirectoryEntries(path)
            guard model.client === client, browseGeneration.isCurrent(generation) else { return }
            files = entries.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            currentPath = path
            // 换了目录还留着上一目录的搜索词，会直接显示"没有匹配的文件"，看着像目录空了
            fileQuery = ""
        } catch {
            guard browseGeneration.isCurrent(generation) else { return }
            model.append("打开目录失败：\(error.localizedDescription)")
        }
    }

    func createDirectory(name: String) async {
        guard let client = model.client else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            model.append("目录名不能为空")
            return
        }
        // 带斜杠会被 mkdir -p 当成多级路径建到别的地方去
        guard !trimmed.contains("/") else {
            model.append("目录名里不能带 /：\(trimmed)")
            return
        }
        do {
            let remote = joined(currentPath, trimmed)
            _ = try await client.shell("mkdir -p \(adbShellQuote(remote))")
            // mkdir -p 对"已存在"和"部分目录不可写"都可能静默返回 0，读回确认
            let check: String
            do {
                check = try await client.shell("test -d \(adbShellQuote(remote)) && echo yes")
            } catch {
                model.append("检查目录失败：\(error.localizedDescription)")
                return
            }
            guard check.contains("yes") else {
                model.append("创建失败：\(remote) 没建成，这个目录可能不允许写")
                return
            }
            model.append("已创建目录 \(remote)")
            await browse(path: currentPath)
        } catch {
            model.append("创建失败：\(error.localizedDescription)")
        }
    }

    func renameEntry(_ entry: FileEntry, to newName: String) async {
        guard let client = model.client else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        do {
            let dest = joined(parentDir(entry.fullPath), trimmed)
            _ = try await client.shell("mv \(adbShellQuote(entry.fullPath)) \(adbShellQuote(dest))")
            model.append("已重命名 → \(dest)")
            renameTarget = nil
            await browse(path: currentPath)
        } catch {
            model.append("重命名失败：\(error.localizedDescription)")
        }
    }

    func deleteEntry(_ entry: FileEntry) async {
        guard let client = model.client else { return }
        do {
            _ = try await client.shell("rm -rf \(adbShellQuote(entry.fullPath))")
            model.append("已删除 \(entry.fullPath)")
            await browse(path: currentPath)
        } catch {
            model.append("删除失败：\(error.localizedDescription)")
        }
    }

    func filteredFiles() -> [FileEntry] {
        let query = fileQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = files
        if !query.isEmpty {
            result = result.filter { $0.name.localizedCaseInsensitiveContains(query) }
        }
        switch fileSort {
        case .name:
            result.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        case .size:
            result.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.size > rhs.size
            }
        case .date:
            result.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.modificationDate > rhs.modificationDate
            }
        }
        return result
    }

    func loadThumbnail(_ entry: FileEntry) async {
        guard let client = model.client, !entry.isDirectory else { return }
        guard thumbnails[entry.fullPath] == nil else { return }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        guard Self.imageExtensions.contains(ext), entry.size > 0, entry.size < 6_000_000 else { return }

        // 先占位，避免列表滚动时重复拉取
        thumbnails[entry.fullPath] = UIImage()
        do {
            try await ThumbnailGate.shared.acquire()
        } catch {
            thumbnails[entry.fullPath] = nil
            return
        }
        // 名额一定要还回来：defer 里不能 await，交给一个独立 Task 归还
        defer { Task { await ThumbnailGate.shared.release() } }
        // 单张缩略图拉取失败不弹错：清掉占位，下次滚进屏幕自动重试
        guard let data = try? await client.pullFile(remotePath: entry.fullPath, maximumBytes: 6_000_000),
              let image = UIImage(data: data) else {
            // 占位要撤掉，否则失败一次就永远空着、重进目录也不再重试
            thumbnails[entry.fullPath] = nil
            return
        }
        // 6MB 图在主线程同步解码会卡列表，改异步缩略图
        let thumb = await image.byPreparingThumbnail(ofSize: CGSize(width: 96, height: 96)) ?? image
        thumbnails[entry.fullPath] = thumb
        thumbnailOrder.removeAll { $0 == entry.fullPath }
        thumbnailOrder.append(entry.fullPath)
        // 上千张图的目录不能把每张都常驻内存；按最旧淘汰一半，
        // 不能 removeAll：屏幕上的缩略图会被一起清掉，闪白后集体重拉
        if thumbnails.count > 240 {
            let doomed = thumbnailOrder.prefix(120)
            for key in doomed { thumbnails.removeValue(forKey: key) }
            thumbnailOrder.removeFirst(min(120, thumbnailOrder.count))
        }
    }

    // MARK: - 路径辅助

    func joined(_ parent: String, _ child: String) -> String {
        let p = parent.hasSuffix("/") ? String(parent.dropLast()) : parent
        return p + "/" + child
    }

    func uniqueDestination(dir: URL, name: String) -> URL {
        let fm = FileManager.default
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let first = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: first.path) else { return first }
        var index = 2
        while true {
            let newName = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            let candidate = dir.appendingPathComponent(newName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }

    func parentDir(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let slash = trimmed.lastIndex(of: "/") else { return "/" }
        let parent = String(trimmed[..<slash])
        return parent.isEmpty ? "/" : "/" + parent
    }

    // MARK: - 本机文件

    func loadLocalFiles() {
        let dir = AppDirs.documents
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: Array(keys))
        } catch {
            localFiles = []
            model.append("读取本机文件失败：\(error.localizedDescription)")
            return
        }
        // 单个条目的属性读不到就跳过，不影响同目录其他文件显示
        localFiles = items.compactMap { url -> FileEntry? in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return nil }
            return FileEntry(
                name: url.lastPathComponent,
                fullPath: url.path,
                mode: 0o100644,
                size: UInt64(values.fileSize ?? 0),
                modificationDate: values.contentModificationDate ?? .distantPast
            )
        }
        .sorted { $0.modificationDate > $1.modificationDate }
    }

    func deleteLocalFile(_ entry: FileEntry) {
        do {
            try FileManager.default.removeItem(at: URL(fileURLWithPath: entry.fullPath))
        } catch {
            let message = "删除本机文件失败：\(error.localizedDescription)"
            model.append(message)
            model.notice = AppNotice(title: "本机文件", message: message)
        }
        loadLocalFiles()
    }

    /// 本地文件直接组预览目标，不经过 ADB
    func previewLocalFile(_ entry: FileEntry) -> FilePreviewTarget? {
        let url = URL(fileURLWithPath: entry.fullPath)
        switch FilePreviewKind.of(entry.name) {
        case .image:
            // 不要 Data(contentsOf:) + UIImage(data:)：下载回来的大图（几 MB 到几十 MB）
            // 会被整份读进内存再解码，本机文件页一滑就堆出内存峰值
            // 只解出最长边 4096 的位图，不在主线程把原图整份解出来
            guard let image = ImageDownsample.image(url: url, maxPixel: 4096) else { return nil }
            return FilePreviewTarget(entry: entry, kind: .image, image: image,
                                     localURL: nil, deletesOnClose: false)
        case .video:
            return FilePreviewTarget(entry: entry, kind: .video, image: nil,
                                     localURL: url, deletesOnClose: false)
        case .document:
            return FilePreviewTarget(entry: entry, kind: .document, image: nil,
                                     localURL: url, deletesOnClose: false)
        case .unsupported:
            return nil
        }
    }

    func resetForDisconnect() {
        files = []
        thumbnails = [:]
        thumbnailOrder = []
        currentPath = "/sdcard"
    }

    func resetForNewDevice() {
        thumbnails = [:]
        thumbnailOrder = []
    }
}
