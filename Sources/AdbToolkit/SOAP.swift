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

    // MARK: - AVTransport 多实例

    /// 本工程从 UPnPCast 用到的封装只覆盖 InstanceID=0 的常用动作；
    /// GetMediaInfo、SetAVTransportURI 和多实例探测没有现成入口，这里直接发 SOAP。
    /// 诊断日志要看到 HTTP 状态码，所以不再把结果压成 Bool。
    struct Response: Sendable {
        let status: Int
        let body: String?
        let error: String?

        var isOK: Bool { (200..<300).contains(status) }
    }

    struct TransportInstance: Sendable {
        let id: Int
        let state: String
        let uri: String

        var isPlaying: Bool { state == "PLAYING" }
        var isPaused: Bool { state == "PAUSED_PLAYBACK" || state == "PAUSED" }
        var isLoaded: Bool { !uri.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        /// 有加载中的 URI 且处于播放/暂停：说明这个实例占着 DLNA 通道。
        /// PAUSED 也算，清掉 URI 才不会一按播放又接着放。
        var isActive: Bool {
            (isPlaying || isPaused) && isLoaded
        }

        /// 停完回读时用：PLAYING 就算还占着（即使 URI 没报出来），
        /// PAUSED 只有 URI 还挂着才会自动续播。
        var holdsPlayback: Bool {
            isPlaying || isActive
        }
    }

    struct EndpointProbe: Sendable {
        let endpoint: AVTransportEndpoint
        var sawResponse = false
        var instances: [TransportInstance] = []

        var active: [TransportInstance] { instances.filter(\.isActive) }
    }

    static func probe(endpoint: AVTransportEndpoint) async -> EndpointProbe {
        await withTaskGroup(of: TransportInstance?.self) { group in
            for id in 0...3 {
                group.addTask {
                    let info = await perform("GetTransportInfo", instanceID: id, endpoint: endpoint)
                    guard info.isOK, let body = info.body,
                          let raw = xmlValue("CurrentTransportState", in: body) else { return nil }
                    let state = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    // 只有正在播/暂停/切换中的实例才值得再查 URI；停着的查了也不会去动它
                    var uri = ""
                    if state == "PLAYING" || state == "PAUSED" || state == "PAUSED_PLAYBACK"
                        || state == "TRANSITIONING" {
                        let media = await perform("GetMediaInfo", instanceID: id, endpoint: endpoint)
                        if media.isOK, let mediaBody = media.body {
                            uri = xmlValue("CurrentURI", in: mediaBody)
                                ?? xmlValue("AVTransportURI", in: mediaBody) ?? ""
                        }
                    }
                    return TransportInstance(id: id, state: state, uri: uri)
                }
            }
            var probe = EndpointProbe(endpoint: endpoint)
            for await instance in group {
                guard let instance else { continue }
                probe.sawResponse = true
                probe.instances.append(instance)
            }
            probe.instances.sort { $0.id < $1.id }
            return probe
        }
    }

    static func stop(endpoint: AVTransportEndpoint, instanceID: Int) async -> Response {
        await perform("Stop", instanceID: instanceID, endpoint: endpoint)
    }

    /// 有的固件 Stop 后会把还挂着的 URI 重新捡起来播，必须把 URI 清空断根
    static func clearURI(endpoint: AVTransportEndpoint, instanceID: Int) async -> Response {
        let extra = "<CurrentURI></CurrentURI><CurrentURIMetaData></CurrentURIMetaData>"
        return await perform("SetAVTransportURI", instanceID: instanceID, endpoint: endpoint, extra: extra)
    }

    private static let probeSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 2.2
        configuration.timeoutIntervalForResource = 2.8
        configuration.waitsForConnectivity = false
        configuration.allowsCellularAccess = false
        return URLSession(configuration: configuration)
    }()

    private static func perform(_ action: String, instanceID: Int,
                                endpoint: AVTransportEndpoint, extra: String = "") async -> Response {
        // 用描述里写明的版本（AVTransport:2 之类）；写死 :1 会被严格固件当未知动作拒掉
        let service = endpoint.serviceType.isEmpty
            ? "urn:schemas-upnp-org:service:AVTransport:1"
            : endpoint.serviceType
        let body = """
        <?xml version="1.0" encoding="utf-8"?>
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">
        <s:Body>
        <u:\(action) xmlns:u="\(service)">
        <InstanceID>\(instanceID)</InstanceID>\(extra)
        </u:\(action)>
        </s:Body>
        </s:Envelope>
        """

        var urlRequest = URLRequest(url: endpoint.controlURL)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 2.2
        urlRequest.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("\"\(service)#\(action)\"", forHTTPHeaderField: "SOAPAction")
        urlRequest.setValue("close", forHTTPHeaderField: "Connection")
        urlRequest.httpBody = Data(body.utf8)

        do {
            let (data, response) = try await probeSession.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse else {
                return Response(status: 0, body: nil, error: "不是 HTTP 应答")
            }
            return Response(status: http.statusCode,
                            body: String(data: data, encoding: .utf8),
                            error: nil)
        } catch {
            return Response(status: 0, body: nil, error: error.localizedDescription)
        }
    }

    private static func xmlValue(_ tag: String, in xml: String) -> String? {
        let parser = TagValueParser(tags: [tag])
        let xmlParser = XMLParser(data: Data(xml.utf8))
        xmlParser.delegate = parser
        _ = xmlParser.parse()
        return parser.values[tag]
    }

    private final class TagValueParser: NSObject, XMLParserDelegate {
        private let tags: Set<String>
        private(set) var values: [String: String] = [:]
        private var current: String?
        private var buffer = ""

        init(tags: Set<String>) {
            self.tags = tags
        }

        func parser(_ parser: XMLParser, didStartElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?,
                    attributes attributeDict: [String: String] = [:]) {
            guard tags.contains(elementName) else { return }
            current = elementName
            buffer = ""
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard current != nil else { return }
            buffer += string
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String,
                    namespaceURI: String?, qualifiedName qName: String?) {
            guard current == elementName else { return }
            values[elementName] = buffer
            current = nil
            buffer = ""
        }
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
