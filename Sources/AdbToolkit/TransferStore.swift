import ADBKit
import Foundation
import UIKit

@MainActor
final class TransferStore: ObservableObject {
    unowned let model: AdbModel

    // 文件下载状态：文件名、进度、完成后待分享的本地地址
    @Published var downloadingName: String?
    @Published var downloadTask: Task<Void, Never>?
    @Published var downloadPercent: Double = 0
    @Published var downloadResult: URL?
    @Published var showDownloadShare = false

    // 预览状态
    @Published var previewTarget: FilePreviewTarget?
    @Published var previewBusyName: String?
    @Published var previewPercent: Double = 0
    @Published var previewTempURL: URL?
    @Published var previewTask: Task<Void, Never>?

    // 上传状态
    @Published var uploadingName: String?
    @Published var uploadPercent: Double = 0
    @Published var uploadTask: Task<Void, Never>?

    private var lastDownloadTick = Date.distantPast
    private var lastUploadTick = Date.distantPast
    private var lastPreviewTick = Date.distantPast

    init(model: AdbModel) {
        self.model = model
    }

    // MARK: - 下载

    /// 行内下载按钮入口，重复点击会被挡住，进度条旁有取消
    func startDownload(_ entry: FileEntry) {
        guard downloadTask == nil else { return }
        downloadTask = Task {
            await downloadFile(entry)
            downloadTask = nil
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    /// 进度回调只改这几个字段，闭包不再直接碰 self。
    /// 传输是按 64 KiB 分块回调的，100 MB 就是 1600 次；每次都赋值会让
    /// 两千多行的 AdbView 全量重算视图，必须节流到 0.5% 或 100 ms 一次
    func applyDownloadProgress(_ ratio: Double) {
        let clamped = min(max(ratio, 0), 1)
        let now = Date()
        if clamped < 1,
           abs(clamped - downloadPercent) < 0.005,
           now.timeIntervalSince(lastDownloadTick) < 0.1 { return }
        lastDownloadTick = now
        downloadPercent = clamped
    }

    func applyPreviewProgress(_ ratio: Double) {
        let clamped = min(max(ratio, 0), 1)
        let now = Date()
        if clamped < 1,
           abs(clamped - previewPercent) < 0.005,
           now.timeIntervalSince(lastPreviewTick) < 0.1 { return }
        lastPreviewTick = now
        previewPercent = clamped
    }

    func applyUploadProgress(_ ratio: Double) {
        let clamped = min(max(ratio, 0), 1)
        let now = Date()
        if clamped < 1,
           abs(clamped - uploadPercent) < 0.005,
           now.timeIntervalSince(lastUploadTick) < 0.1 { return }
        lastUploadTick = now
        uploadPercent = clamped
    }

    func downloadFile(_ entry: FileEntry) async {
        guard let client = model.client else { model.append("先连接一台设备"); return }
        downloadingName = entry.name
        downloadPercent = entry.size > 0 ? 0 : 1
        defer { downloadingName = nil }

        let dir = AppDirs.documents
        let dest = model.fileStore.uniqueDestination(dir: dir, name: entry.name)
        do {
            // 流式写盘，按字节回报进度；超过 64MB 的大文件也能下
            let store = self
            let knownSize: Int64? = entry.size > 0 ? Int64(clamping: entry.size) : nil
            try await client.pullFile(remotePath: entry.fullPath, to: dest) { p in
                // pullFile 不知道远端大小，用列表里已经拿到的 size 补，进度条才不会永远停在 0
                guard let total = p.totalUnits ?? knownSize, total > 0 else { return }
                await store.applyDownloadProgress(Double(p.completedUnits) / Double(total))
            }
            downloadPercent = 1
            downloadResult = dest
            showDownloadShare = true
            model.append("已下载 \(entry.name)")
        } catch is CancellationError {
            // 清理半截文件；删除失败不覆盖取消结果
            try? FileManager.default.removeItem(at: dest)
            model.append("已取消下载 \(entry.name)")
        } catch {
            // 清理半截文件；删除失败不覆盖原始下载错误
            try? FileManager.default.removeItem(at: dest)
            model.append("下载失败：\(error.localizedDescription)")
        }
    }

    /// 存相册也进 downloadTask：顶部横幅的取消按钮才管得到，也不能并发两个
    func startDownloadToAlbum(_ entry: FileEntry) {
        guard downloadTask == nil else { return }
        downloadTask = Task {
            await downloadAndSaveToAlbum(entry)
            downloadTask = nil
        }
    }

    /// 下载后直接存相册，不在 Documents 留副本
    func downloadAndSaveToAlbum(_ entry: FileEntry) async {
        guard let client = model.client else { model.append("先连接一台设备"); return }
        downloadingName = entry.name
        downloadPercent = entry.size > 0 ? 0 : 1
        defer { downloadingName = nil }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("album-\(UUID().uuidString)-\(entry.name)")
        // 新建的 UUID 临时路径正常不存在，删除失败不影响后续写入
        try? FileManager.default.removeItem(at: tmp)
        do {
            let store = self
            let knownSize: Int64? = entry.size > 0 ? Int64(clamping: entry.size) : nil
            try await client.pullFile(remotePath: entry.fullPath, to: tmp) { p in
                guard let total = p.totalUnits ?? knownSize, total > 0 else { return }
                await store.applyDownloadProgress(Double(p.completedUnits) / Double(total))
            }
            await saveDownloadToAlbum(tmp)
        } catch is CancellationError {
            model.append("已取消存相册 \(entry.name)")
        } catch {
            model.append("存相册失败：\(error.localizedDescription)")
        }
        // 临时文件清理失败不影响已完成的存相册结果
        try? FileManager.default.removeItem(at: tmp)
    }

    /// 把刚下载的文件存进相册（图片 / 视频）
    func saveDownloadToAlbum(_ url: URL) async {
        let ext = url.pathExtension.lowercased()
        do {
            if ["jpg", "jpeg", "png", "heic", "webp", "gif"].contains(ext) {
                let path = url.path
                let decoded = await ImageDownsample.uiImageAsync(contentsOfFile: path)
                guard let image = decoded else {
                    throw NSError(domain: "Album", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "读不出这张图"])
                }
                try await PhotoSaver.saveImage(image)
            } else if ["mp4", "mov", "m4v", "3gp", "mkv"].contains(ext) {
                try await PhotoSaver.saveVideo(url)
            } else {
                throw NSError(domain: "Album", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "这个格式相册收不了，存到「文件」里更合适"])
            }
            model.append("已存进相册")
        } catch {
            model.append("存相册失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 上传

    func startUpload(_ url: URL, folder: Bool = false) {
        guard uploadTask == nil else { return }
        uploadTask = Task {
            if folder {
                await uploadFolder(localURL: url)
            } else {
                await uploadFile(localURL: url)
            }
            uploadTask = nil
        }
    }

    func cancelUpload() {
        uploadTask?.cancel()
    }

    func uploadFile(localURL: URL) async {
        guard let client = model.client else { model.append("先连接一台设备"); return }
        model.busy = true
        defer { model.busy = false }
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }
        uploadingName = localURL.lastPathComponent
        uploadPercent = 0
        defer { uploadingName = nil }
        let remote = model.fileStore.joined(model.fileStore.currentPath, localURL.lastPathComponent)
        do {
            model.append("正在上传 \(localURL.lastPathComponent) …")
            let store = self
            try await client.pushFile(from: localURL, to: remote) { p in
                guard let total = p.totalUnits, total > 0 else { return }
                await store.applyUploadProgress(Double(p.completedUnits) / Double(total))
            }
            model.append("已上传到 \(remote)")
            await model.fileStore.browse(path: model.fileStore.currentPath)
        } catch is CancellationError {
            // 半截文件留在设备上会被当成完整文件，删掉
            await removeRemotePartial(remote, client: client)
            model.append("已取消上传 \(localURL.lastPathComponent)")
        } catch {
            await removeRemotePartial(remote, client: client)
            model.append("上传失败：\(error.localizedDescription)")
        }
    }

    /// 删除上传失败/取消留下的半截文件；清理失败要告诉用户，不能假装设备上没残留。
    private func removeRemotePartial(_ remote: String, client: ADBClient) async {
        do {
            _ = try await client.shell("rm -f \(adbShellQuote(remote))")
        } catch {
            model.append("设备上的半截文件清理失败（\(remote)）：\(error.localizedDescription)")
        }
    }

    func uploadFolder(localURL: URL) async {
        guard let client = model.client else { model.append("先连接一台设备"); return }
        model.busy = true
        defer { model.busy = false }
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let remoteBase = model.fileStore.joined(model.fileStore.currentPath, localURL.lastPathComponent)
        uploadingName = localURL.lastPathComponent
        defer { uploadingName = nil }
        var count = 0
        do {
            _ = try await client.shell("mkdir -p \(adbShellQuote(remoteBase))")
            let enumerator = fm.enumerator(at: localURL, includingPropertiesForKeys: [.isDirectoryKey])
            while let item = enumerator?.nextObject() as? URL {
                let basePath = localURL.path
                let rel: String
                if item.path.hasPrefix(basePath) {
                    rel = String(item.path.dropFirst(basePath.count))
                } else {
                    rel = "/" + item.lastPathComponent
                }
                let remote = remoteBase + rel
                let values = try item.resourceValues(forKeys: [.isDirectoryKey])
                if values.isDirectory == true {
                    _ = try await client.shell("mkdir -p \(adbShellQuote(remote))")
                } else {
                    uploadingName = item.lastPathComponent
                    uploadPercent = 0
                    let store = self
                    try await client.pushFile(from: item, to: remote) { p in
                        guard let total = p.totalUnits, total > 0 else { return }
                        await store.applyUploadProgress(Double(p.completedUnits) / Double(total))
                    }
                    count += 1
                }
            }
            model.append("文件夹上传完成，共 \(count) 个文件 → \(remoteBase)")
            await model.fileStore.browse(path: model.fileStore.currentPath)
        } catch is CancellationError {
            model.append("已取消文件夹上传，已传 \(count) 个")
        } catch {
            model.append("文件夹上传失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 预览（原 FilePreview 的 AdbModel 扩展）

    /// 上限：超过这个体积的图片不整文件载入内存，避免解码时被打爆
    private static var imagePreviewLimit: UInt64 { 60_000_000 }

    func startPreview(_ entry: FileEntry) {
        guard previewTask == nil else { return }
        previewTask = Task {
            await preview(entry)
            previewTask = nil
        }
    }

    func cancelPreview() {
        previewTask?.cancel()
    }

    /// 点文件行调这个：图片直接看，视频给信息卡，其余交给 QuickLook
    func preview(_ entry: FileEntry) async {
        guard entry.isDirectory == false else { return }
        guard previewBusyName == nil else {
            model.append("正在打开上一个文件，稍等")
            return
        }
        guard let client = model.client else {
            model.append("先连接一台设备")
            return
        }
        previewPercent = 0
        let ext = (entry.name as NSString).pathExtension.lowercased()
        if ["apk", "apks", "xapk", "aab"].contains(ext) {
            model.notice = AppNotice(title: "安装包",
                                     message: "\(entry.name) 是安装包，去「应用」页用它安装")
            return
        }
        let kind = FilePreviewKind.of(entry.name)

        switch kind {
        case .image:
            guard entry.size <= Self.imagePreviewLimit else {
                previewBusyName = nil
                model.append("图片太大（\(FileFormat.size(entry.size))），用右侧下载再打开")
                return
            }
            // 先快照同目录图片：读图期间用户可能已经切到别的目录，
            // 完成后不能再拿新的 files 去配旧的 entry
            let images = model.fileStore.files.filter {
                FilePreviewKind.of($0.name) == .image && $0.size <= Self.imagePreviewLimit
            }
            let index = images.firstIndex(of: entry) ?? 0
            previewBusyName = entry.name
            defer { previewBusyName = nil }
            let image = await loadPreviewImage(entry: entry, client: client)
            guard !Task.isCancelled else { return }
            guard model.client === client else {
                model.append("连接已切换，重新打开文件")
                return
            }
            if let image {
                previewTarget = FilePreviewTarget(entry: entry, kind: .image, image: image,
                                                  localURL: nil, siblings: images, index: index)
            } else {
                model.append("这张图读不出来，可能已经损坏")
            }

        case .video:
            // 视频不预下载：ADB 只能顺序全量传，等文件落地再交给 AVPlayer
            previewTarget = FilePreviewTarget(entry: entry, kind: .video, image: nil, localURL: nil)

        case .document:
            previewBusyName = entry.name
            defer { previewBusyName = nil }
            let url = await downloadToTemp(entry: entry, client: client)
            guard !Task.isCancelled else {
                if let url { try? FileManager.default.removeItem(at: url) }
                return
            }
            guard model.client === client else {
                if let url { try? FileManager.default.removeItem(at: url) }
                model.append("连接已切换，重新打开文件")
                return
            }
            if let url {
                previewTarget = FilePreviewTarget(entry: entry, kind: .document, image: nil, localURL: url)
            } else {
                model.append("打开失败，文件可能读不下来")
            }

        case .unsupported:
            model.append("这个格式没法预览，用右侧按钮下载到「文件」")
        }
    }

    /// 翻页时按需拉下一张
    func loadPreviewImage(_ entry: FileEntry) async -> UIImage? {
        guard let client = model.client else { return nil }
        return await loadPreviewImage(entry: entry, client: client)
    }

    /// 图片走内存通道；失败再退回流式写盘，避免超大 JPEG 解码前的 Data 膨胀
    private func loadPreviewImage(entry: FileEntry, client: ADBClient) async -> UIImage? {
        // 小图优先走内存通道；失败则下面的流式写盘路径会给出具体错误
        if entry.size > 0, entry.size <= 12_000_000,
           let data = try? await client.pullFile(remotePath: entry.fullPath, maximumBytes: Int(entry.size) + 1024) {
            // 解码放后台，并按最长边 4096 下采样；几十 MB 的图不再把内存翻倍
            return await ImageDownsample.imageAsync(data: data, maxPixel: 4096)
        }
        guard let url = await downloadToTemp(entry: entry, client: client) else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        return await ImageDownsample.imageAsync(url: url, maxPixel: 4096)
    }

    private func downloadToTemp(entry: FileEntry, client: ADBClient) async -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("preview", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            model.append("创建预览临时目录失败：\(error.localizedDescription)")
            return nil
        }
        // 和 prepareVideo 同理：/DCIM/x.png 与 /Download/x.png 同名，
        // 直接用文件名会互相覆盖、甚至删掉对方正在读的那份
        let url = dir.appendingPathComponent("\(UUID().uuidString)-\(entry.name)")
        // 新建的 UUID 临时路径正常不存在，删除失败不影响后续写入
        try? FileManager.default.removeItem(at: url)
        do {
            let store = self
            // pullFile 不知道远端大小，用列表里的 size 补齐，否则进度永远停在 0
            let knownSize: Int64? = entry.size > 0 ? Int64(clamping: entry.size) : nil
            try await client.pullFile(remotePath: entry.fullPath, to: url) { p in
                guard let total = p.totalUnits ?? knownSize, total > 0 else { return }
                await store.applyPreviewProgress(Double(p.completedUnits) / Double(total))
            }
            return url
        } catch {
            model.append("下载预览文件失败（\(entry.name)）：\(error.localizedDescription)")
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }

    func resetForDisconnect() {
        // 传输任务挂在旧 client 上，不断掉的话横幅会一直停在某个百分比
        downloadTask?.cancel()
        downloadTask = nil
        downloadingName = nil
        downloadPercent = 0
        uploadTask?.cancel()
        uploadTask = nil
        uploadingName = nil
        uploadPercent = 0
        previewTask?.cancel()
        previewTask = nil
        previewBusyName = nil
        previewPercent = 0
    }
}
