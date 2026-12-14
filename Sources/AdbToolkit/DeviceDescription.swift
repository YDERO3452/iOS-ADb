import Foundation
import UPnPCast

/// 「发现 → 拉描述（带短超时）→ 映射成 CastDevice」。
///
/// 设备描述不能只看根节点：电视系统 DLNA 和乐播这类软件渲染器经常挂在
/// embedded deviceList 里，根设备本身没有 AVTransport；同一个 IP 也可能有
/// 两个完全独立的渲染器。这里按设备节点逐个产出 CastDevice，每个都带齐
/// 自己的 controlURL，停止其他设备时才能挨个去问。
enum DeviceCatalog {

    static func resolve(hits: [SSDPHit]) async -> [CastDevice] {
        var unique: [SSDPHit] = []
        var seen: Set<String> = []
        for hit in hits where seen.insert(hit.location.lowercased()).inserted {
            unique.append(hit)
        }
        guard !unique.isEmpty else { return [] }

        let described = await withTaskGroup(of: [CastDevice].self) { group in
            for hit in unique {
                group.addTask { await describe(hit: hit) }
            }
            var devices: [CastDevice] = []
            for await produced in group {
                devices.append(contentsOf: produced)
            }
            return devices
        }

        return dedupe(described)
    }

    /// 逐个设备边解析边回调，谁先回谁先上屏，不再等最慢的那台。
    static func resolveProgressive(
        hits: [SSDPHit],
        onDevice: @Sendable (CastDevice) -> Void,
        isCancelled: @Sendable () -> Bool = { false }
    ) async -> [CastDevice] {
        var unique: [SSDPHit] = []
        var seen: Set<String> = []
        for hit in hits where seen.insert(hit.location.lowercased()).inserted {
            unique.append(hit)
        }
        guard !unique.isEmpty else { return [] }

        // 端口探测顺手扫到的普通主机不占用描述解析的名额，只挑像 DLNA 的端口去问
        let ordered = unique.sorted { lhs, rhs in
            let l = lhs.fromSSDP ? 0 : 1
            let r = rhs.fromSSDP ? 0 : 1
            if l != r { return l < r }
            return lhs.location < rhs.location
        }

        let described = await withTaskGroup(of: [CastDevice].self) { group in
            var queue = ordered.makeIterator()
            // 并发上限 8：够快，也不会把电视一次问挂
            for _ in 0..<min(8, ordered.count) {
                if let hit = queue.next() {
                    group.addTask { await describe(hit: hit) }
                }
            }
            var devices: [CastDevice] = []
            for await produced in group {
                if isCancelled() {
                    group.cancelAll()
                    break
                }
                for device in produced {
                    devices.append(device)
                    onDevice(device)
                }
                if let hit = queue.next() {
                    group.addTask { await describe(hit: hit) }
                }
            }
            return devices
        }

        return dedupe(described)
    }

    /// 边解析边吐设备，界面可以一台一台地长出来。
    static func stream(hits: [SSDPHit],
                       isCancelled: @escaping @Sendable () -> Bool = { false }) -> AsyncStream<CastDevice> {
        AsyncStream { continuation in
            let task = Task {
                _ = await resolveProgressive(hits: hits,
                                             onDevice: { continuation.yield($0) },
                                             isCancelled: isCancelled)
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 同一个 UDN 的多个描述入口合并成一个；没有 UDN 时才退回 controlURL。
    /// 不能按 IP 去重：同一台电视上系统 DLNA 和乐播是两套控制地址，
    /// 按 IP 合并会把真正在播的那个丢掉。
    private static func dedupe(_ described: [CastDevice]) -> [CastDevice] {
        var byKey: [String: CastDevice] = [:]
        for device in described {
            let key = dedupeKey(device)
            if var existing = byKey[key] {
                for endpoint in device.transports
                where !existing.transports.contains(where: { $0.controlURL == endpoint.controlURL }) {
                    existing.transports.append(endpoint)
                }
                if existing.controlURL == nil { existing.controlURL = device.controlURL }
                if existing.renderingURL == nil { existing.renderingURL = device.renderingURL }
                if existing.name.isEmpty || existing.name == existing.ip {
                    existing.name = device.name
                }
                if !existing.isReady && device.isReady {
                    existing.isReady = true
                    existing.model = device.model
                    existing.manufacturer = device.manufacturer
                }
                byKey[key] = existing
            } else {
                byKey[key] = device
            }
        }
        return byKey.values.sorted { lhs, rhs in
            if lhs.isReady != rhs.isReady { return lhs.isReady }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    private static func dedupeKey(_ device: CastDevice) -> String {
        if !device.udn.isEmpty { return "udn:\(device.udn.lowercased())" }
        if let controlURL = device.controlURL {
            return "ctrl:\(controlURL.absoluteString.lowercased())"
        }
        return "loc:\(device.location.absoluteString.lowercased())#\(device.name.lowercased())"
    }

    static func describe(hit: SSDPHit) async -> [CastDevice] {
        guard let url = URL(string: hit.location), let host = url.host, !host.isEmpty else { return [] }

        // 只对"像 DLNA 描述服务"的地址去抓 XML，路由器 80 口这种直接放弃，否则一台就拖十几秒
        if !hit.fromSSDP && !looksLikeDescriptionPort(url) { return [] }

        for path in candidatePaths(for: url) {
            guard let target = path == url.path ? url : URL(string: path, relativeTo: url) else { continue }
            if let devices = await fetch(target, host: host, usn: hit.usn), !devices.isEmpty {
                return devices
            }
        }

        // 端口探测扫到的地址可能只是碰巧开着端口的路由器/手机，不能当成电视兜底。
        // SSDP 应答也一样：路由器（UPnP IGD）、打印机、NAS 都会应答 M-SEARCH，
        // 但只要它没有 AVTransport 服务就投不了，不能造一条"未返回设备描述"的假设备塞进列表
        return []
    }

    private static func looksLikeDescriptionPort(_ url: URL) -> Bool {
        guard let port = url.port else { return false }
        // 除了电视常见的 49152 段，也要认 80/8080 这类：一部分盒子把描述文件挂在 web 端口上
        let likly: Set<Int> = [80, 49151, 49152, 49153, 49154, 49155, 49156, 49157, 49158, 49159,
                               9197, 8001, 2869, 1400, 7676, 60115, 8200, 32400, 8080, 5000, 8008, 9000]
        return likly.contains(port)
    }

    private static func candidatePaths(for url: URL) -> [String] {
        let path = url.path
        // 探测出来的地址永远是根路径，只问最常见的描述文件位置
        if path.isEmpty || path == "/" {
            return ["/description.xml", "/dd.xml", "/rootDesc.xml", "/device.xml", "/"]
        }
        return [path]
    }

    private static func fetch(_ url: URL, host: String, usn: String) async -> [CastDevice]? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 1.4
        request.setValue("AdbToolkit/1.0 UPnP/1.1", forHTTPHeaderField: "User-Agent")
        request.setValue("close", forHTTPHeaderField: "Connection")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 1.4
        configuration.timeoutIntervalForResource = 1.8
        configuration.waitsForConnectivity = false
        configuration.allowsCellularAccess = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        // 设备描述探测是发现阶段的批量尝试，单台超时/拒绝直接跳过，不弹错
        guard let (data, response) = try? await session.data(for: request),
              !data.isEmpty, data.count < 2_000_000 else { return nil }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 { return nil }

        let parser = DescriptionParser()
        let xml = XMLParser(data: data)
        xml.delegate = parser
        guard xml.parse(), let root = parser.root else { return nil }

        let base = baseURL(reported: parser.urlBase, descriptionURL: url)
        var devices = flatten(root, inheritedName: "", host: host,
                              descriptionURL: url, base: base)

        // 自写解析兜底：极端命名空间/大小写写法的描述交给库再试一次，
        // 至少保住根设备上的 AVTransport。
        if devices.isEmpty, let fallback = libraryFallback(data, url: url, host: host, usn: usn) {
            devices = [fallback]
        }
        return devices.isEmpty ? nil : devices
    }

    private static func baseURL(reported: String, descriptionURL: URL) -> URL {
        let trimmed = reported.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return descriptionURL }
        if let url = URL(string: trimmed), url.scheme != nil { return url }
        return URL(string: trimmed, relativeTo: descriptionURL)?.absoluteURL ?? descriptionURL
    }

    /// controlURL 基本都是相对路径，必须按 URLBase（缺省时按 LOCATION）解析。
    private static func resolve(_ raw: String, relativeTo base: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let url = URL(string: trimmed), url.scheme != nil { return url }
        return URL(string: trimmed, relativeTo: base)?.absoluteURL
    }

    private static func flatten(_ node: ParsedDevice,
                                inheritedName: String,
                                host: String,
                                descriptionURL: URL,
                                base: URL) -> [CastDevice] {
        var result: [CastDevice] = []
        let name = node.friendlyName.isEmpty ? inheritedName : node.friendlyName

        let transports = node.services.compactMap { service -> AVTransportEndpoint? in
            guard isAVTransport(service) else { return nil }
            guard let controlURL = resolve(service.controlURL, relativeTo: base) else { return nil }
            return AVTransportEndpoint(controlURL: controlURL,
                                       serviceType: serviceType(for: service))
        }

        if !transports.isEmpty {
            let rendering = node.services.first { isRenderingControl($0) }
                .flatMap { resolve($0.controlURL, relativeTo: base) }
            let primary = transports[0]
            let id = node.udn.isEmpty ? primary.controlURL.absoluteString : node.udn
            result.append(CastDevice(
                id: id,
                name: name.isEmpty ? host : name,
                model: node.modelName,
                manufacturer: node.manufacturer,
                location: descriptionURL,
                controlURL: primary.controlURL,
                renderingURL: rendering,
                ip: host,
                isReady: true,
                udn: node.udn,
                deviceType: node.deviceType,
                depth: node.depth,
                transports: transports
            ))
        }

        for child in node.children {
            result += flatten(child, inheritedName: name, host: host,
                              descriptionURL: descriptionURL, base: base)
        }
        return result
    }

    private static func isAVTransport(_ service: ParsedService) -> Bool {
        service.type.lowercased().contains("avtransport")
            || service.id.lowercased().contains("avtransport")
    }

    private static func isRenderingControl(_ service: ParsedService) -> Bool {
        service.type.lowercased().contains("renderingcontrol")
            || service.id.lowercased().contains("renderingcontrol")
    }

    private static func serviceType(for service: ParsedService) -> String {
        service.type.isEmpty ? "urn:schemas-upnp-org:service:AVTransport:1" : service.type
    }

    private static func libraryFallback(_ data: Data, url: URL, host: String, usn: String) -> CastDevice? {
        // 自写解析没结果时才试库解析，库也解析失败就视为该地址不是投屏设备
        guard let device = try? UPnPDevice.parse(data, descriptionURL: url),
              let avTransport = device.service(ofType: UPnPServiceType.avTransport) else { return nil }
        let rendering = device.service(ofType: UPnPServiceType.renderingControl)
        let id = !device.udn.isEmpty ? device.udn : (usn.isEmpty ? avTransport.controlURL.absoluteString : usn)
        return CastDevice(
            id: id,
            name: device.friendlyName.isEmpty ? host : device.friendlyName,
            model: device.modelName ?? "",
            manufacturer: device.manufacturer ?? "",
            location: url,
            controlURL: avTransport.controlURL,
            renderingURL: rendering?.controlURL,
            ip: host,
            isReady: true,
            udn: device.udn,
            deviceType: "",
            depth: 0,
            transports: [AVTransportEndpoint(
                controlURL: avTransport.controlURL,
                serviceType: "urn:schemas-upnp-org:service:AVTransport:1"
            )]
        )
    }
}

// MARK: - 描述文档解析

private struct ParsedService {
    var type = ""
    var id = ""
    var controlURL = ""
}

private final class ParsedDevice {
    var friendlyName = ""
    var udn = ""
    var modelName = ""
    var manufacturer = ""
    var deviceType = ""
    var services: [ParsedService] = []
    var children: [ParsedDevice] = []
    var depth = 0
}

private final class DescriptionParser: NSObject, XMLParserDelegate {

    private enum Capture {
        case urlBase, friendlyName, udn, modelName, manufacturer, deviceType, serviceType, serviceID, controlURL

        var tag: String {
            switch self {
            case .urlBase: return "urlbase"
            case .friendlyName: return "friendlyname"
            case .udn: return "udn"
            case .modelName: return "modelname"
            case .manufacturer: return "manufacturer"
            case .deviceType: return "devicetype"
            case .serviceType: return "servicetype"
            case .serviceID: return "serviceid"
            case .controlURL: return "controlurl"
            }
        }
    }

    private(set) var root: ParsedDevice?
    private(set) var urlBase = ""

    private var stack: [ParsedDevice] = []
    private var currentService: ParsedService?
    private var inService = false
    private var capture: Capture?
    private var text = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        let name = localName(elementName)
        switch name {
        case "urlbase":
            begin(.urlBase)
        case "device":
            let node = ParsedDevice()
            if let parent = stack.last {
                node.depth = parent.depth + 1
                parent.children.append(node)
            } else {
                root = node
            }
            stack.append(node)
        case "service":
            if let device = stack.last {
                let service = ParsedService()
                device.services.append(service)
                currentService = service
                inService = true
            }
        case "friendlyname" where !inService:
            begin(.friendlyName)
        case "udn" where !inService:
            begin(.udn)
        case "modelname" where !inService:
            begin(.modelName)
        case "manufacturer" where !inService:
            begin(.manufacturer)
        case "devicetype" where !inService:
            begin(.deviceType)
        case "servicetype" where inService:
            begin(.serviceType)
        case "serviceid" where inService:
            begin(.serviceID)
        case "controlurl" where inService:
            begin(.controlURL)
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard capture != nil else { return }
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        let name = localName(elementName)

        if let capture, name == capture.tag {
            apply(capture, text.trimmingCharacters(in: .whitespacesAndNewlines))
            self.capture = nil
            text = ""
        }

        if name == "service" {
            currentService = nil
            inService = false
        } else if name == "device", !stack.isEmpty {
            stack.removeLast()
        }
    }

    private func begin(_ capture: Capture) {
        self.capture = capture
        text = ""
    }

    private func apply(_ capture: Capture, _ value: String) {
        switch capture {
        case .urlBase:
            urlBase = value
        case .friendlyName:
            stack.last?.friendlyName = value
        case .udn:
            stack.last?.udn = value
        case .modelName:
            stack.last?.modelName = value
        case .manufacturer:
            stack.last?.manufacturer = value
        case .deviceType:
            stack.last?.deviceType = value
        case .serviceType:
            currentService?.type = value
        case .serviceID:
            currentService?.id = value
        case .controlURL:
            currentService?.controlURL = value
        }
    }

    /// 有的描述会给元素加前缀（u:device），命名空间交给元素本地名处理。
    private func localName(_ element: String) -> String {
        (element.split(separator: ":").last.map(String.init) ?? element).lowercased()
    }
}
