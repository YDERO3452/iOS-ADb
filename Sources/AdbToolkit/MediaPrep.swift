import Foundation
import AVFoundation
import CoreMedia

/// 投屏前的容器预处理：只用系统的 AVAssetExportSession 做 passthrough（只换容器、不重编码），
/// 不引入第三方转码库。
///
/// 为什么需要：iPhone 拍的视频是 .mov（video/quicktime），绝大多数电视的 DLNA 播放器只认
/// video/mp4，收到 .mov 就是黑屏或「格式不支持」。换成 mp4 容器后编码不变、画质不变、耗时短。
enum MediaPrep {

    enum PrepError: LocalizedError {
        case noVideoTrack
        case hlsIsPlaylist
        case cannotWrap(String)

        var errorDescription: String? {
            switch self {
            case .noVideoTrack:
                return "系统解不开这个容器（mkv、avi、webm 这类 iOS 不支持），得先在电脑上转成 mp4"
            case .hlsIsPlaylist:
                return "这是 HLS 播放列表，不是完整的视频文件"
            case .cannotWrap(let detail):
                return "这个视频装不进 mp4（\(detail)），手机端不重编码就换不了"
            }
        }
    }

    struct Prepared {
        let url: URL
        let byteSize: Int64
        /// 需要提示用户的一句话（比如换完容器编码仍是 HEVC）
        let note: String?
    }

    // MARK: - 判定

    /// 电视普遍不认、值得先换容器的扩展名
    static func needsContainerFix(_ pathExtension: String) -> Bool {
        switch pathExtension.lowercased() {
        case "mov", "qt", "mkv", "avi", "webm", "flv", "ts", "m2ts", "mts",
             "wmv", "mpg", "mpeg", "3gp", "ogv":
            return true
        default:
            return false
        }
    }

    /// .m3u8 只是播放列表文本，不是媒体文件本身
    static func isHLS(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "m3u8"
    }

    // MARK: - 缓存

    /// 同一个源文件只换一次容器，循环播放 / 重播不再重复导出
    private actor Cache {
        /// 路径和那句提示一起缓存：只存路径的话，重播时"编码仍是 HEVC"的提醒会丢
        private var outputs: [String: (path: String, note: String?)] = [:]

        func output(for source: URL) -> (url: URL, note: String?)? {
            guard let entry = outputs[source.path] else { return nil }
            // 临时目录会被清理，缓存里的文件可能已经不在了
            guard FileManager.default.fileExists(atPath: entry.path) else {
                outputs.removeValue(forKey: source.path)
                return nil
            }
            return (URL(fileURLWithPath: entry.path), entry.note)
        }

        func store(_ output: URL, note: String?, for source: URL) {
            outputs[source.path] = (output.path, note)
        }
    }

    private static let cache = Cache()

    // MARK: - 主入口

    /// 需要换容器时返回新文件；不需要换时调用方不该走到这里（这里也按"已经可用"处理）。
    static func prepare(source: URL,
                        directory: URL,
                        progress: @escaping @Sendable (Double) -> Void) async throws -> Prepared {
        guard !isHLS(source) else { throw PrepError.hlsIsPlaylist }

        if let cached = await cache.output(for: source) {
            progress(1)
            return Prepared(url: cached.url, byteSize: size(of: cached.url), note: cached.note)
        }

        let asset = AVURLAsset(url: source,
                               options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else { throw PrepError.noVideoTrack }

        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else {
            throw PrepError.cannotWrap("passthrough 预设不支持 mp4")
        }

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw PrepError.cannotWrap("创建临时输出目录失败：\(error.localizedDescription)")
        }
        let destination = directory.appendingPathComponent("\(UUID().uuidString).mp4")
        let box = ExportBox(session)

        // 导出跑在子任务里，主任务只负责读进度；AVAssetExportSession 不是 Sendable，用 box 包一层
        let task = Task { try await box.session.export(to: destination, as: .mp4) }
        do {
            poll: while true {
                if Task.isCancelled { throw CancellationError() }
                switch box.session.status {
                case .completed, .failed, .cancelled:
                    break poll
                default:
                    progress(Double(box.session.progress))
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
            }
        } catch is CancellationError {
            // 取消可能落在 sleep 里；不在这里收尾的话导出会继续往临时目录写孤儿文件
            task.cancel()
            // 取消后的清理：等导出任务收尾，删半截文件失败无需提示
            _ = try? await task.value
            try? FileManager.default.removeItem(at: destination)
            throw CancellationError()
        }

        do {
            try await task.value
        } catch {
            // 导出失败时清理半截文件，原始错误由下面抛出
            try? FileManager.default.removeItem(at: destination)
            throw PrepError.cannotWrap(error.localizedDescription)
        }

        let outputSize = size(of: destination)
        guard outputSize > 0 else {
            // 清理空的导出产物，错误由下面抛出
            try? FileManager.default.removeItem(at: destination)
            throw PrepError.cannotWrap("导出的文件是空的")
        }

        let note = await codecNote(for: videoTrack)
        await cache.store(destination, note: note, for: source)
        progress(1)
        return Prepared(url: destination, byteSize: outputSize, note: note)
    }

    /// 换容器之后编码没变，HEVC 仍是 HEVC：电视不认 H.265 的话照样黑屏，得提前说清楚
    private static func codecNote(for track: AVAssetTrack) async -> String? {
        // 编码提示只是附加说明，读不到轨道格式就不提示
        guard let formats = try? await track.load(.formatDescriptions),
              let first = formats.first else { return nil }
        let code = fourCC(CMFormatDescriptionGetMediaSubType(first))
        switch code {
        case "hvc1", "hev1":
            return "已换成 mp4 容器，编码仍是 HEVC（H.265）；电视不认 H.265 会黑屏"
        case "ap4h", "apch", "apcn", "apcs", "apco", "ap4x":
            return "已换成 mp4 容器，编码是 ProRes；很多电视播不了这种编码"
        default:
            return nil
        }
    }

    private static func fourCC(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [UInt8((code >> 24) & 0xFF),
                              UInt8((code >> 16) & 0xFF),
                              UInt8((code >> 8) & 0xFF),
                              UInt8(code & 0xFF)]
        return String(bytes: bytes, encoding: .ascii)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    static func size(of url: URL) -> Int64 {
        // 读取体积失败按 0 处理，后续会以"空文件"错误报出
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values?.fileSize ?? 0)
    }

    /// AVAssetExportSession 不是 Sendable，包一层才能让导出跑在子任务里而不触发并发告警
    /// @unchecked Sendable：AVAssetExportSession 非 Sendable，这里只在导出子任务里调用
    /// export，主任务只轮询 status/progress，访问均由同一次导出操作串行化。
    private final class ExportBox: @unchecked Sendable {
        let session: AVAssetExportSession
        init(_ session: AVAssetExportSession) { self.session = session }
    }
}
