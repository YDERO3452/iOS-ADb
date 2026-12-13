import Foundation
import UPnPCast

/// 协议层已经交给 UPnPCast：设备描述、SOAP 调用、DIDL-Lite、AVTransport / RenderingControl
/// 全部由库实现。这里只保留本工程模型（CastDevice / MediaItem）到库 API 的映射，
/// 以及 UI 需要的几个便捷封装，避免 22 处调用点被大改。
enum SOAP {

    /// 同一台电视复用同一个 MediaRenderer，省掉每条指令都重新拉一次设备描述
    private actor RendererPool {
        private var cache: [String: MediaRenderer] = [:]

        func renderer(for device: CastDevice) async throws -> MediaRenderer {
            if let hit = cache[device.id] { return hit }
            let renderer = try await MediaRenderer.connect(descriptionURL: device.location)
            cache[device.id] = renderer
            return renderer
        }

        func invalidate(_ deviceID: String) {
            cache.removeValue(forKey: deviceID)
        }
    }

    private static let pool = RendererPool()

    private static func renderer(_ device: CastDevice) async throws -> MediaRenderer {
        try await pool.renderer(for: device)
    }

    /// 执行一条指令；失败就把缓存的 renderer 丢掉，下次重新拉描述（电视重启 / IP 变了能自愈）
    private static func run<T>(_ device: CastDevice,
                               _ body: (MediaRenderer) async throws -> T) async throws -> T {
        do {
            return try await body(try await renderer(device))
        } catch {
            await pool.invalidate(device.id)
            throw error
        }
    }

    // MARK: - 投放

    static func cast(item: MediaItem, mediaURL: URL, to device: CastDevice) async throws {
        let upnpItem = UPnPCast.MediaItem(
            url: mediaURL,
            mimeType: item.mimeType,
            title: item.title,
            kind: kind(for: item.kind),
            size: item.byteSize > 0 ? item.byteSize : nil,
            subtitles: subtitles(for: item),
            dlnaFlags: dlnaFlags(for: item)
        )
        try await run(device) { try await $0.play(upnpItem) }
    }

    /// DLNA 第四字段。图片必须带 DLNA.ORG_PN（JPEG_LRG），
    /// 小米这类电视只认带 PN 的图片，否则出现「视频正常、图片黑屏」。
    /// 音视频保持通配写法，避免乱猜 PN 被老机型拒收。
    private static func dlnaFlags(for item: MediaItem) -> String {
        switch item.kind {
        case .photo:
            return "DLNA.ORG_PN=JPEG_LRG;DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        case .video, .audio:
            return "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        }
    }

    private static func kind(for kind: MediaKind) -> UPnPCast.MediaItem.Kind {
        switch kind {
        case .photo: return .photo
        case .video: return .video
        case .audio: return .music
        }
    }

    private static func subtitles(for item: MediaItem) -> [UPnPCast.MediaItem.Subtitle] {
        guard let url = item.subtitleURL else { return [] }
        let format = url.pathExtension.lowercased()
        return [.init(url: url, format: format.isEmpty ? "srt" : format)]
    }

    // MARK: - 控制

    static func stop(device: CastDevice) async throws {
        try await run(device) { try await $0.stop() }
    }

    static func pause(device: CastDevice) async throws {
        try await run(device) { try await $0.pause() }
    }

    static func resume(device: CastDevice) async throws {
        try await run(device) { try await $0.play() }
    }

    static func next(device: CastDevice) async throws {
        try await run(device) { try await $0.next() }
    }

    static func previous(device: CastDevice) async throws {
        try await run(device) { try await $0.previous() }
    }

    static func seek(device: CastDevice, to seconds: Double) async throws {
        try await run(device) { try await $0.seek(to: seconds) }
    }

    static func setVolume(device: CastDevice, volume: Int) async throws {
        try await run(device) { try await $0.setVolume(volume) }
    }

    // MARK: - 状态

    static func transportState(device: CastDevice) async -> TransportState? {
        guard let info = try? await run(device, { try await $0.transportInfo() }) else { return nil }
        switch info.state {
        case .playing: return .playing
        case .paused: return .paused
        case .transitioning: return .transitioning
        case .noMediaPresent: return .noMedia
        case .stopped, .recording: return .stopped
        case .other(let raw): return TransportState(rawValue: raw.uppercased())
        }
    }

    /// 位置与时长必须一起拿到：电视在切换媒体/无媒体时会只返回其中一个（或都为空），
    /// 以前给缺失字段补 0，进度条就会每 1.2 秒跳回 0:00，看着像播放器在抽风
    static func position(device: CastDevice) async -> (elapsed: Double, duration: Double)? {
        guard let info = try? await run(device, { try await $0.positionInfo() }),
              let position = info.position,
              let duration = info.duration,
              duration > 0 else { return nil }
        return (position, duration)
    }

    static func volume(device: CastDevice) async -> Int? {
        try? await run(device) { try await $0.volume() }
    }

    // MARK: - 格式化

    static func timecode(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }
}
