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

        /// 单行、截断的 body。诊断里要能看出 200 到底回了什么，
        /// 又不至于让几十条应答把记录撑成几 MB。
        func snippet(limit: Int = 180) -> String {
            guard let body, !body.isEmpty else { return "（空 body）" }
            let flat = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return flat.count > limit ? String(flat.prefix(limit)) + "…" : flat
        }
    }

    struct TransportInstance: Sendable {
        let id: Int
        let state: String
        let uri: String
        /// GetPositionInfo 的 RelTime。状态可能谎报 STOPPED，位置还在走就是更硬的证据
        let position: Double?
        /// HTTP 200 但 CurrentTransportState 缺失或为空：不能当停止处理
        let stateUnparsed: Bool

        var isPlaying: Bool { state == "PLAYING" }
        var isPaused: Bool { state == "PAUSED_PLAYBACK" || state == "PAUSED" }
        var isTransitioning: Bool { state == "TRANSITIONING" }
        var isLoaded: Bool { !uri.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

        /// 有加载中的 URI 且处于播放/暂停/切换：说明这个实例占着 DLNA 通道。
        /// PAUSED 也算，清掉 URI 才不会一按播放又接着放。
        var isActive: Bool {
            // TRANSITIONING 可能还没把 URI 报出来，但它正在建连接，按占用处理
            if isTransitioning { return true }
            return (isPlaying || isPaused) && isLoaded
        }

        /// 停完回读时用：PLAYING/TRANSITIONING 就算还占着（即使 URI 没报出来），
        /// PAUSED 只有 URI 还挂着才会自动续播。
        var holdsPlayback: Bool {
            isPlaying || isTransitioning || isActive
        }
    }

    struct Exchange: Sendable {
        let instanceID: Int
        let action: String
        let response: Response
    }

    struct EndpointProbe: Sendable {
        let endpoint: AVTransportEndpoint
        var instances: [TransportInstance] = []
        /// 原始应答。服务版本不对、固件回 500、XML 解析失败时，诊断只认这个。
        var exchanges: [Exchange] = []

        /// 至少有一个实例拿到了 2xx 的 GetTransportInfo；全 500 才退回库控制
        var sawResponse: Bool { !instances.isEmpty }
        var active: [TransportInstance] { instances.filter(\.isActive) }
        var stateUnparsed: Bool { instances.contains { $0.stateUnparsed } }
    }

    struct PositionSample: Sendable {
        let response: Response
        let seconds: Double?
    }

    static func probe(endpoint: AVTransportEndpoint) async -> EndpointProbe {
        await withTaskGroup(of: InstanceProbe.self) { group in
            for id in 0...3 {
                group.addTask { await probeInstance(id, endpoint: endpoint) }
            }
            var probe = EndpointProbe(endpoint: endpoint)
            for await result in group {
                probe.instances.append(contentsOf: result.instances)
                probe.exchanges.append(contentsOf: result.exchanges)
            }
            probe.instances.sort { $0.id < $1.id }
            let actionOrder = ["GetTransportInfo": 0, "GetMediaInfo": 1, "GetPositionInfo": 2]
            probe.exchanges.sort {
                if $0.instanceID != $1.instanceID { return $0.instanceID < $1.instanceID }
                return (actionOrder[$0.action] ?? 9) < (actionOrder[$1.action] ?? 9)
            }
            return probe
        }
    }

    private struct InstanceProbe: Sendable {
        var instances: [TransportInstance] = []
        var exchanges: [Exchange] = []
    }

    private static func probeInstance(_ id: Int, endpoint: AVTransportEndpoint) async -> InstanceProbe {
        var result = InstanceProbe()
        let info = await perform("GetTransportInfo", instanceID: id, endpoint: endpoint)
        result.exchanges.append(Exchange(instanceID: id, action: "GetTransportInfo", response: info))
        guard info.isOK else { return result }

        let body = info.body ?? ""
        let raw = (xmlValue("CurrentTransportState", in: body) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        // 非 0 实例上的 Fault 只是「没这个实例」，不是状态解析失败；
        // 0 号实例出同样的问题就必须当成解析失败，不能当成停止。
        let fault = body.contains("Fault") || body.contains("UPnPError")
        if fault && id > 0 { return result }

        // 不管状态说什么都把媒体信息和位置拿回来：状态可能谎报 STOPPED，
        // URI 和位置才是它到底在不在播的证据
        let media = await perform("GetMediaInfo", instanceID: id, endpoint: endpoint)
        result.exchanges.append(Exchange(instanceID: id, action: "GetMediaInfo", response: media))
        let mediaURI = firstValue(["CurrentURI", "AVTransportURI"], in: media.body)
        let positionInfo = await perform("GetPositionInfo", instanceID: id, endpoint: endpoint)
        result.exchanges.append(Exchange(instanceID: id, action: "GetPositionInfo", response: positionInfo))
        let position = seconds(fromTimecode: firstValue(["RelTime"], in: positionInfo.body))

        // 200 也可能是空壳（非 0 实例常见）。只有拿到状态、Fault、0 号实例，
        // 或者媒体/位置有内容时才算一个实例；否则不参与判断，但原始应答仍留在日志里。
        let relevant = !raw.isEmpty || fault || id == 0
            || body.contains("GetTransportInfoResponse")
            || body.contains("CurrentTransportState")
            || !mediaURI.isEmpty || (position ?? 0) > 0
        guard relevant else { return result }

        result.instances.append(TransportInstance(
            id: id,
            state: raw,
            uri: mediaURI,
            position: position,
            stateUnparsed: raw.isEmpty
        ))
        return result
    }

    static func positionSample(endpoint: AVTransportEndpoint, instanceID: Int) async -> PositionSample {
        let response = await perform("GetPositionInfo", instanceID: instanceID, endpoint: endpoint)
        let relTime = response.isOK ? firstValue(["RelTime"], in: response.body) : ""
        return PositionSample(response: response, seconds: seconds(fromTimecode: relTime))
    }

    private static func firstValue(_ tags: [String], in xml: String?) -> String {
        guard let xml else { return "" }
        return tags.compactMap { xmlValue($0, in: xml) }
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
    }

    /// "00:12:34" / "0:00:05.500" → 秒；NOT_IMPLEMENTED 之类返回 nil
    static func seconds(fromTimecode value: String) -> Double? {
        let parts = value.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        return parts[0] * 3600 + parts[1] * 60 + parts[2]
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
