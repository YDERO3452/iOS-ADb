import Foundation

enum MediaKind: String {
    case photo
    case video
    case audio

    var mime: String {
        switch self {
        case .photo: return "image/jpeg"
        case .video: return "video/mp4"
        case .audio: return "audio/mpeg"
        }
    }

    var upnpClass: String {
        switch self {
        case .photo: return "object.item.imageItem.photo"
        case .video: return "object.item.videoItem"
        case .audio: return "object.item.audioItem.musicTrack"
        }
    }

    /// 按真实文件扩展名给 MIME，别把 mov/flac 之类硬标成 mp4/mp3
    static func mime(forPath path: String, fallback: MediaKind) -> String {
        switch path.lowercased().split(separator: ".").last.map(String.init) ?? "" {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "heic": return "image/heic"
        case "bmp": return "image/bmp"
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "avi": return "video/x-msvideo"
        case "ts": return "video/mp2t"
        case "flv": return "video/x-flv"
        case "m3u8": return "application/vnd.apple.mpegurl"
        case "mp3": return "audio/mpeg"
        case "m4a", "aac": return "audio/mp4"
        case "flac": return "audio/flac"
        case "wav": return "audio/wav"
        case "ogg", "opus": return "audio/ogg"
        case "ape": return "audio/x-ape"
        default: return fallback.mime
        }
    }

    /// DIDL 的 protocolInfo 必须跟真实 MIME 一致，否则电视会当成未知格式直接黑屏
    func protocolInfo(mime: String) -> String {
        let flags = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        switch self {
        case .photo:
            let pn = mime == "image/png" ? "PNG_LRG" : "JPEG_LRG"
            return "http-get:*:\(mime):DLNA.ORG_PN=\(pn);\(flags)"
        case .video, .audio:
            return "http-get:*:\(mime):\(flags)"
        }
    }

    var protocolInfo: String {
        switch self {
        case .photo:
            return "http-get:*:image/jpeg:DLNA.ORG_PN=JPEG_LRG;DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        case .video:
            return "http-get:*:video/mp4:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        case .audio:
            return "http-get:*:audio/mpeg:DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"
        }
    }
}

enum RepeatMode: String, CaseIterable, Identifiable {
    case off, one, all
    var id: String { rawValue }
    var label: String {
        switch self {
        case .off: return "不循环"
        case .one: return "单曲循环"
        case .all: return "列表循环"
        }
    }
    var symbol: String {
        switch self {
        case .off: return "repeat"
        case .one: return "repeat.1"
        case .all: return "repeat"
        }
    }
}

struct MediaItem: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let kind: MediaKind
    /// 投屏前可能被换成 mp4 容器，所以这里要可变
    var fileURL: URL
    var byteSize: Int64
    var remoteURL: URL?
    var subtitleURL: URL?

    static func == (lhs: MediaItem, rhs: MediaItem) -> Bool { lhs.id == rhs.id }

    /// 实际投出去的 MIME：远程地址看路径，本地文件看扩展名
    var mimeType: String {
        let path = remoteURL?.path ?? fileURL.path
        return MediaKind.mime(forPath: path, fallback: kind)
    }
}

/// 描述文档里的一个 AVTransport 服务。控制地址可能来自根设备，也可能来自
/// embedded deviceList 里的子设备；同一个 IP 上可以有好几个。
struct AVTransportEndpoint: Equatable, Sendable {
    let controlURL: URL
    let serviceType: String
}

struct CastDevice: Identifiable, Equatable {
    let id: String
    var name: String
    var model: String
    var manufacturer: String
    var location: URL
    var controlURL: URL?
    var renderingURL: URL?
    var ip: String
    var isReady: Bool = true
    var udn: String = ""
    var deviceType: String = ""
    /// 描述树里的层级：0 是根设备，大于 0 是 embedded device
    var depth: Int = 0
    /// 这个设备节点上的全部 AVTransport 服务，第一个同时作为 controlURL 供普通投屏使用
    var transports: [AVTransportEndpoint] = []

    var transportEndpoints: [AVTransportEndpoint] {
        if !transports.isEmpty { return transports }
        guard let controlURL else { return [] }
        return [AVTransportEndpoint(controlURL: controlURL,
                                    serviceType: "urn:schemas-upnp-org:service:AVTransport:1")]
    }

    /// 普通投屏走 UPnPCast 的 MediaRenderer，它只认描述根节点上的服务。
    /// embedded 渲染器仍然保留，用于停止其他设备和诊断。
    var canCast: Bool { depth == 0 && controlURL != nil }

    var subtitle: String {
        if !isReady {
            return "\(ip) · 未返回设备描述"
        }
        let maker = Self.prettyManufacturer(manufacturer)
        let modelName = Self.prettyModel(model)
        switch (maker.isEmpty, modelName.isEmpty) {
        case (false, false): return "\(maker) · \(modelName)"
        case (false, true): return maker
        case (true, false): return modelName
        case (true, true): return "可投屏设备"
        }
    }

    /// 厂家名中文化，长度也更好看
    private static func prettyManufacturer(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        let lowered = value.lowercased()
        if lowered.contains("xiaomi") { return "小米" }
        if lowered.contains("redmi") { return "Redmi" }
        if lowered.contains("sony") { return "索尼" }
        if lowered.contains("samsung") { return "三星" }
        if lowered.contains("hisense") { return "海信" }
        if lowered.contains("skyworth") { return "创维" }
        if lowered.contains("huawei") || lowered.contains("honor") { return "华为" }
        if lowered.contains("tcl") { return "TCL" }
        if lowered.contains("lg") { return "LG" }
        if value.count > 14 { return String(value.prefix(14)) }
        return value
    }

    /// 型号里常混着 hyperDLNA / UPnP 这类协议名，展示时去掉
    private static func prettyModel(_ raw: String) -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return "" }
        let lowered = value.lowercased()
        if lowered.contains("dlna") || lowered.contains("upnp") || lowered == "hyper" {
            return ""
        }
        return value
    }

    static func == (lhs: CastDevice, rhs: CastDevice) -> Bool { lhs.id == rhs.id }
}

enum TransportState: String {
    case stopped = "STOPPED"
    case playing = "PLAYING"
    case paused = "PAUSED_PLAYBACK"
    case transitioning = "TRANSITIONING"
    case noMedia = "NO_MEDIA_PRESENT"

    var label: String {
        switch self {
        case .stopped: return "已停止"
        case .playing: return "正在播放"
        case .paused: return "已暂停"
        case .transitioning: return "缓冲中"
        case .noMedia: return "待机"
        }
    }
}

/// 单台目标在本次投屏里的状态，用于设备行上的小圆点
enum TargetState: Equatable {
    case idle
    case casting
    case failed(String)
}

/// logcat 行：id 自增，列表淘汰头部时不会让所有行的身份漂移
struct LogcatLine: Identifiable, Equatable {
    let id: Int
    let text: String

    /// `logcat -v threadtime`：`MM-DD HH:MM:SS.mmm  PID  TID L TAG: 消息`
    var level: Character? {
        let parts = text.split(separator: " ", maxSplits: 5, omittingEmptySubsequences: true)
        guard parts.count > 4, let level = parts[4].first, "VDIWEFA".contains(level) else {
            return nil
        }
        return level
    }
}

/// 终端行：和 LogcatLine 同理。用下标当身份的话，缓冲区淘汰头部那一瞬间
/// 所有行的 id 整体平移，SwiftUI 把整个终端列表重建一遍
struct ConsoleLine: Identifiable, Equatable {
    let id: Int
    let text: String
}
