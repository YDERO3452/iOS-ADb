import ADBKit
import SwiftUI
import ImageIO
import UIKit
import AVKit
import QuickLook
import Photos

// MARK: - 可预览的文件类型

enum FilePreviewKind {
    case image
    case video
    case document
    case unsupported

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "webp", "gif", "bmp", "tiff", "tif"
    ]
    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "3gp", "mkv", "webm"
    ]
    static let documentExtensions: Set<String> = [
        "txt", "log", "md", "json", "xml", "csv", "html", "htm", "rtf",
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
        "zip", "apk", "epub", "plist", "ini", "conf", "sh", "py", "js", "css",
        "mp3", "wav", "m4a", "aac", "flac", "ogg", "amr"
    ]

    static func of(_ name: String) -> FilePreviewKind {
        let ext = (name as NSString).pathExtension.lowercased()
        if imageExtensions.contains(ext) { return .image }
        if videoExtensions.contains(ext) { return .video }
        if documentExtensions.contains(ext) { return .document }
        return .unsupported
    }
}

// MARK: - 预览目标

struct FilePreviewTarget: Identifiable {
    let id = UUID()
    let entry: FileEntry
    let kind: FilePreviewKind
    var image: UIImage?
    var localURL: URL?
    /// 同目录可预览的图片，图片模式下用来前后翻
    var siblings: [FileEntry] = []
    var index: Int = 0
    /// 关闭预览时是否删掉 localURL。临时文件删，App 自己的 Documents 文件不删
    var deletesOnClose: Bool = true
}

// MARK: - AdbModel 预览入口

extension AdbModel {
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
            append("正在打开上一个文件，稍等")
            return
        }
        guard let client else {
            append("先连接一台设备")
            return
        }
        previewPercent = 0
        let ext = (entry.name as NSString).pathExtension.lowercased()
        if ["apk", "apks", "xapk", "aab"].contains(ext) {
            notice = AppNotice(title: "安装包",
                               message: "\(entry.name) 是安装包，去「应用」页用它安装")
            return
        }
        let kind = FilePreviewKind.of(entry.name)

        switch kind {
        case .image:
            guard entry.size <= Self.imagePreviewLimit else {
                previewBusyName = nil
                append("图片太大（\(FileFormat.size(entry.size))），用右侧下载再打开")
                return
            }
            // 先快照同目录图片：读图期间用户可能已经切到别的目录，
            // 完成后不能再拿新的 files 去配旧的 entry
            let images = files.filter {
                FilePreviewKind.of($0.name) == .image && $0.size <= Self.imagePreviewLimit
            }
            let index = images.firstIndex(of: entry) ?? 0
            previewBusyName = entry.name
            defer { previewBusyName = nil }
            let image = await loadPreviewImage(entry: entry, client: client)
            guard !Task.isCancelled else { return }
            guard self.client === client else {
                append("连接已切换，重新打开文件")
                return
            }
            if let image {
                previewTarget = FilePreviewTarget(entry: entry, kind: .image, image: image,
                                                  localURL: nil, siblings: images, index: index)
            } else {
                append("这张图读不出来，可能已经损坏")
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
            guard self.client === client else {
                if let url { try? FileManager.default.removeItem(at: url) }
                append("连接已切换，重新打开文件")
                return
            }
            if let url {
                previewTarget = FilePreviewTarget(entry: entry, kind: .document, image: nil, localURL: url)
            } else {
                append("打开失败，文件可能读不下来")
            }

        case .unsupported:
            append("这个格式没法预览，用右侧按钮下载到「文件」")
        }
    }

    /// 翻页时按需拉下一张
    func loadPreviewImage(_ entry: FileEntry) async -> UIImage? {
        guard let client else { return nil }
        return await loadPreviewImage(entry: entry, client: client)
    }

    /// 图片走内存通道；失败再退回流式写盘，避免超大 JPEG 解码前的 Data 膨胀
    private func loadPreviewImage(entry: FileEntry, client: ADBClient) async -> UIImage? {
        if entry.size > 0, entry.size <= 12_000_000,
           let data = try? await client.pullFile(remotePath: entry.fullPath, maximumBytes: Int(entry.size) + 1024) {
            // 解码放后台，并按最长边 4096 下采样；几十 MB 的图不再把内存翻倍
            return await Task.detached(priority: .userInitiated) {
                ImageDownsample.image(data: data, maxPixel: 4096)
            }.value
        }
        guard let url = await downloadToTemp(entry: entry, client: client) else { return nil }
        defer { try? FileManager.default.removeItem(at: url) }
        return await Task.detached(priority: .userInitiated) {
            ImageDownsample.image(url: url, maxPixel: 4096)
        }.value
    }

    private func downloadToTemp(entry: FileEntry, client: ADBClient) async -> URL? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("preview", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 和 prepareVideo 同理：/DCIM/x.png 与 /Download/x.png 同名，
        // 直接用文件名会互相覆盖、甚至删掉对方正在读的那份
        let url = dir.appendingPathComponent("\(UUID().uuidString)-\(entry.name)")
        try? FileManager.default.removeItem(at: url)
        do {
            let model = self
            // pullFile 不知道远端大小，用列表里的 size 补齐，否则进度永远停在 0
            let knownSize: Int64? = entry.size > 0 ? Int64(clamping: entry.size) : nil
            try await client.pullFile(remotePath: entry.fullPath, to: url) { p in
                guard let total = p.totalUnits ?? knownSize, total > 0 else { return }
                await model.applyPreviewProgress(Double(p.completedUnits) / Double(total))
            }
            return url
        } catch {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
    }
}

// MARK: - 全屏预览

struct FilePreviewScreen: View {
    @ObservedObject var adb: AdbModel
    let target: FilePreviewTarget
    @Environment(\.dismiss) private var dismiss

    @State private var player: AVPlayer?
    @State private var preparing = false
    @State private var downloadTask: Task<Void, Never>?
    @State private var percent: Double = 0
    @State private var notice: String?
    @State private var screenOff = false
    @State private var imageIndex = 0
    @State private var shownImage: UIImage?
    @State private var imageLoading = false
    /// 翻页请求序号：快速连滑时只认最后一次，旧请求回来不能把图换回去
    @State private var imageSeq = 0
    /// 翻页拉图任务：关页/再翻时要能取消，不能让它自己跑完再写已销毁的状态
    @State private var imageTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch target.kind {
            case .image:
                if imageLoading {
                    ProgressView()
                        .tint(.white)
                } else if let image = shownImage ?? target.image {
                    ZoomableImageView(image: image)
                        .ignoresSafeArea()
                }
            case .video:
                if let player {
                    VideoPlayer(player: player)
                        .ignoresSafeArea()
                        .onAppear {
                            player.play()
                            screenOff = true
                            UIApplication.shared.isIdleTimerDisabled = true
                        }
                } else {
                    videoIntro
                }
            case .document:
                if let url = target.localURL {
                    QuickLookView(url: url)
                        .ignoresSafeArea()
                }
            case .unsupported:
                EmptyView()
            }

            VStack {
                if target.kind != .document || target.localURL == nil {
                    topBar
                }
                Spacer()
                if target.kind == .image {
                    bottomBar
                }
            }

            if let notice {
                VStack {
                    Spacer()
                    Text(notice)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.md3OnSurface)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Capsule().fill(Color.md3ContainerHigh))
                        .padding(.bottom, 84)
                }
                .allowsHitTesting(false)
            }
        }
        .statusBarHidden(true)
        .onAppear {
            imageIndex = target.index
            shownImage = target.image
            if target.kind == .video, let url = target.localURL, player == nil {
                player = AVPlayer(url: url)
                screenOff = true
                UIApplication.shared.isIdleTimerDisabled = true
            }
        }
        .onDisappear {
            // 下滑手势关闭不会走 close()，这里必须自己收：否则视频还在后台往临时目录里写，
            // 写完也没人删，下一次进同一个视频还可能读到半截文件
            downloadTask?.cancel()
            downloadTask = nil
            imageTask?.cancel()
            imageTask = nil
            player?.pause()
            player = nil
            if screenOff { UIApplication.shared.isIdleTimerDisabled = false }
            if let temp = adb.previewTempURL {
                try? FileManager.default.removeItem(at: temp)
                adb.previewTempURL = nil
            }
            if target.deletesOnClose, let url = target.localURL {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    // MARK: 顶栏

    private var topBar: some View {
        HStack(spacing: 12) {
            Text(currentImageName)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Button {
                close()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Color.md3OnSurface)
                    .frame(width: 38, height: 38)
                    .background(Circle().fill(Color.md3ContainerHigh))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    // MARK: 图片底栏

    private var bottomBar: some View {
        HStack(spacing: 14) {
            if target.siblings.count > 1 {
                Button {
                    goImage(-1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.md3OnSurface)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.md3ContainerHigh))
                }
                .buttonStyle(.plain)
                .disabled(imageIndex <= 0 || imageLoading)
                .opacity(imageIndex <= 0 ? 0.4 : 1)

                Text(verbatim: "\(imageIndex + 1) / \(target.siblings.count)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.8))

                Button {
                    goImage(1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.md3OnSurface)
                        .frame(width: 40, height: 40)
                        .background(Circle().fill(Color.md3ContainerHigh))
                }
                .buttonStyle(.plain)
                .disabled(imageIndex >= target.siblings.count - 1 || imageLoading)
                .opacity(imageIndex >= target.siblings.count - 1 ? 0.4 : 1)
            }

            Button {
                saveCurrentToAlbum()
            } label: {
                Label("存到相册", systemImage: "square.and.arrow.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.md3OnPrimary)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(Capsule().fill(Color.md3Primary))
            }
            .buttonStyle(.plain)
        }
        .padding(.bottom, 20)
    }

    // MARK: 视频信息卡

    private var videoIntro: some View {
        VStack(spacing: 18) {
            Image(systemName: "play.rectangle")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(Color.md3Primary)

            VStack(spacing: 6) {
                Text(target.entry.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Text("\(FileFormat.size(target.entry.size)) · \(extText(target.entry.name))")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.6))
                Text(target.entry.fullPath)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.4))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 32)
            }

            if preparing {
                VStack(spacing: 10) {
                    ProgressView(value: percent)
                        .progressViewStyle(.linear)
                        .tint(Color.md3Primary)
                        .frame(width: 220)
                    Text(verbatim: "正在拷到 iPhone \(Int(percent * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.7))
                }
            } else {
                Button {
                    guard downloadTask == nil else { return }
                    downloadTask = Task { await prepareVideo() }
                } label: {
                    Label("下载并播放", systemImage: "arrow.down.circle")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.md3OnPrimary)
                        .padding(.horizontal, 22)
                        .padding(.vertical, 12)
                        .background(Capsule().fill(Color.md3Primary))
                }
                .buttonStyle(.plain)

                Text("ADB 只能整份顺序传，下载完才开始播")
                    .font(.system(size: 10))
                    .foregroundStyle(.white.opacity(0.45))
            }

        }
    }

    /// 当前显示的文件名，翻页后跟着变
    private var currentImageName: String {
        if target.kind == .image, target.siblings.indices.contains(imageIndex) {
            return target.siblings[imageIndex].name
        }
        return target.entry.name
    }

    // MARK: 动作

    private func goImage(_ delta: Int) {
        // 不能再被 imageLoading 挡住：上一张还在拉的时候快速滑第二下，
        // 原来会直接吞掉这次翻页，手感像卡住
        let next = imageIndex + delta
        guard target.siblings.indices.contains(next) else { return }
        imageIndex = next
        imageSeq += 1
        let seq = imageSeq
        imageTask?.cancel()
        imageLoading = true
        imageTask = Task {
            let image = await adb.loadPreviewImage(target.siblings[next])
            guard seq == imageSeq, !Task.isCancelled else { return }
            shownImage = image
            imageLoading = false
            if image == nil { notice = "这一张读不出来" }
        }
    }

    private func prepareVideo() async {
        guard !preparing else { return }
        guard let client = adb.client else {
            notice = "连接已经断了"
            return
        }
        // 设备上报的 size 是外部输入，超出 Int64 时不能直接转换
        let needBytes = Int64(clamping: target.entry.size)
        if needBytes > 0,
           let values = try? FileManager.default.temporaryDirectory
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let free = values.volumeAvailableCapacityForImportantUsage,
           free > 0, free < needBytes + 200_000_000 {
            notice = "空间不够：视频 \(FileFormat.size(target.entry.size))，iPhone 只剩 \(FileFormat.size(UInt64(max(free, 0))))"
            return
        }

        preparing = true
        percent = 0
        notice = nil
        adb.previewTempURL = nil
        defer {
            preparing = false
            downloadTask = nil
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("preview", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // 不能直接用文件名：/DCIM 和 /Download 下的 video.mp4 同名，
        // 后一个的 removeItem 会把正在播的那个删掉
        let url = dir.appendingPathComponent("\(UUID().uuidString)-\(target.entry.name)")
        try? FileManager.default.removeItem(at: url)

        do {
            try await client.pullFile(remotePath: target.entry.fullPath, to: url) { p in
                guard let total = p.totalUnits ?? (needBytes > 0 ? needBytes : nil),
                      total > 0 else { return }
                let ratio = Double(p.completedUnits) / Double(total)
                await MainActor.run { self.percent = min(max(ratio, 0), 1) }
            }
            // 关页会取消任务并删临时文件；传输刚好在同一时刻完成时不能再把 player 挂上去
            guard !Task.isCancelled else {
                try? FileManager.default.removeItem(at: url)
                return
            }
            player = AVPlayer(url: url)
            adb.previewTempURL = url
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: url)
        } catch {
            try? FileManager.default.removeItem(at: url)
            notice = "下载失败：\(error.localizedDescription)"
        }
    }

    private func saveCurrentToAlbum() {
        var url: URL?
        if let local = target.localURL {
            url = local
        } else if let temp = adb.previewTempURL {
            url = temp
        } else if let image = shownImage ?? target.image {
            Task {
                do {
                    try await PhotoSaver.saveImage(image)
                    notice = "已存进相册"
                    adb.append("已存进相册")
                } catch {
                    notice = error.localizedDescription
                }
            }
            return
        }
        guard let url else { return }
        Task {
            do {
                // 本地图片之前也走 saveVideo，写进相册直接失败；按类型分开
                if target.kind == .image {
                    let path = url.path
                    let decoded = await Task.detached(priority: .userInitiated) {
                        UIImage(contentsOfFile: path)
                    }.value
                    guard let image = decoded else {
                        throw NSError(domain: "Album", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "读不出这张图"])
                    }
                    try await PhotoSaver.saveImage(image)
                } else {
                    try await PhotoSaver.saveVideo(url)
                }
                notice = "已存进相册"
                adb.append("已存进相册")
            } catch {
                notice = error.localizedDescription
            }
        }
    }

    private func close() {
        downloadTask?.cancel()
        downloadTask = nil
        imageTask?.cancel()
        imageTask = nil
        player?.pause()
        player = nil
        if screenOff { UIApplication.shared.isIdleTimerDisabled = false }
        if let temp = adb.previewTempURL {
            try? FileManager.default.removeItem(at: temp)
            adb.previewTempURL = nil
        }
        if target.deletesOnClose, let url = target.localURL {
            try? FileManager.default.removeItem(at: url)
        }
        dismiss()
    }
}

// MARK: - 可缩放图片

struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.bouncesZoom = true
        scroll.showsVerticalScrollIndicator = false
        scroll.showsHorizontalScrollIndicator = false
        scroll.backgroundColor = .clear

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.frame = scroll.bounds
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scroll.addSubview(imageView)
        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scroll

        let doubleTap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDoubleTap(_:))
        )
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        guard let imageView = context.coordinator.imageView else { return }
        if imageView.image !== image {
            imageView.image = image
            // 翻到下一张时把上一张的缩放状态清掉；只重置 zoom 不重置 offset，
            // 上一张放大后的偏移还在，下一张会偏出可视区
            scroll.setZoomScale(scroll.minimumZoomScale, animated: false)
            scroll.setContentOffset(.zero, animated: false)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let scroll = scrollView else { return }
            if scroll.zoomScale > scroll.minimumZoomScale {
                scroll.setZoomScale(scroll.minimumZoomScale, animated: true)
                // 缩回原大小时偏移不归零会停在半屏外
                scroll.setContentOffset(.zero, animated: true)
                return
            }
            let point = gesture.location(in: imageView)
            let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
            let rect = CGRect(
                x: point.x - size.width / 2,
                y: point.y - size.height / 2,
                width: size.width,
                height: size.height
            )
            scroll.zoom(to: rect, animated: true)
        }
    }
}

// MARK: - QuickLook

struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(url: url) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            url as NSURL
        }
    }
}

// MARK: - 小工具


private func extText(_ name: String) -> String {
    let ext = (name as NSString).pathExtension.uppercased()
    return ext.isEmpty ? "文件" : ext
}


/// ImageIO 直接下采样：不解全图，峰值内存只跟目标尺寸有关
enum ImageDownsample {
    static func image(data: Data, maxPixel: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return thumbnail(source, maxPixel: maxPixel)
    }

    static func image(url: URL, maxPixel: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(source, maxPixel: maxPixel)
    }

    private static func thumbnail(_ source: CGImageSource, maxPixel: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cg)
    }
}
