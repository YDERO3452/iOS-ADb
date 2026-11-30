import Foundation
import UPnPCast

/// 设备描述文档的解析直接用 UPnPCast 的 `UPnPDevice.parse`，
/// 这里只负责「发现 → 拉描述（带短超时）→ 映射成本工程 CastDevice」。
enum DeviceCatalog {

    static func resolve(hits: [SSDPHit]) async -> [CastDevice] {
        var unique: [SSDPHit] = []
        var seen: Set<String> = []
        for hit in hits where seen.insert(hit.location.lowercased()).inserted {
            unique.append(hit)
        }
        guard !unique.isEmpty else { return [] }

        let described = await withTaskGroup(of: CastDevice?.self) { group in
            for hit in unique {
                group.addTask { await describe(hit: hit) }
            }
            var devices: [CastDevice] = []
            for await device in group {
                if let device { devices.append(device) }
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

        let described = await withTaskGroup(of: CastDevice?.self) { group in
            var queue = ordered.makeIterator()
            // 并发上限 8：够快，也不会把电视一次问挂
            for _ in 0..<min(8, ordered.count) {
                if let hit = queue.next() {
                    group.addTask { await describe(hit: hit) }
                }
            }
            var devices: [CastDevice] = []
            for await device in group {
                if isCancelled() {
                    group.cancelAll()
                    break
                }
                if let device {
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

    private static func dedupe(_ described: [CastDevice]) -> [CastDevice] {
        var byKey: [String: CastDevice] = [:]
        for device in described {
            let key = device.controlURL?.absoluteString.lowercased() ?? "\(device.ip)#\(device.name)"
            if let existing = byKey[key] {
                if !existing.isReady && device.isReady {
                    byKey[key] = device
                }
            } else {
                byKey[key] = device
            }
        }
        return byKey.values.sorted { lhs, rhs in
            if lhs.isReady != rhs.isReady { return lhs.isReady }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    static func describe(hit: SSDPHit) async -> CastDevice? {
        guard let url = URL(string: hit.location), let host = url.host, !host.isEmpty else { return nil }

        // 只对"像 DLNA 描述服务"的地址去抓 XML，路由器 80 口这种直接放弃，否则一台就拖十几秒
        if !hit.fromSSDP && !looksLikeDescriptionPort(url) { return nil }

        for path in candidatePaths(for: url) {
            guard let target = path == url.path ? url : URL(string: path, relativeTo: url) else { continue }
            if let device = await fetch(target, host: host, usn: hit.usn) {
                return device
            }
        }

        // 端口探测扫到的地址可能只是碰巧开着端口的路由器/手机，不能当成电视兜底
        // SSDP 应答也一样：路由器（UPnP IGD）、打印机、NAS 都会应答 M-SEARCH，
        // 但只要它没有 AVTransport 服务就投不了，不能造一条"未返回设备描述"的假设备塞进列表
        return nil
    }

    private static func looksLikeDescriptionPort(_ url: URL) -> Bool {
        guard let port = url.port else { return false }
        // 除了电视常见的 49152 段，也要认 80/8080 这类：一部分盒子把描述文件挂在 web 端口上
        let likly: Set<Int> = [80, 49152, 49153, 49154, 49155, 49156, 49157, 9197, 8001, 2869,
                               1400, 7676, 60115, 8200, 32400, 8080, 5000, 8008, 9000]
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

    private static func fetch(_ url: URL, host: String, usn: String) async -> CastDevice? {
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

        guard let (data, response) = try? await session.data(for: request),
              !data.isEmpty, data.count < 2_000_000 else { return nil }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 { return nil }

        // 解析交给库，不再自己写 XMLParser 委托
        guard let device = try? UPnPDevice.parse(data, descriptionURL: url) else { return nil }
        guard let avTransport = device.service(ofType: UPnPServiceType.avTransport) else { return nil }
        let rendering = device.service(ofType: UPnPServiceType.renderingControl)

        return CastDevice(
            id: usn.isEmpty ? device.udn : usn,
            name: device.friendlyName.isEmpty ? host : device.friendlyName,
            model: device.modelName ?? "",
            manufacturer: device.manufacturer ?? "",
            location: url,
            controlURL: avTransport.controlURL,
            renderingURL: rendering?.controlURL,
            ip: host,
            isReady: true
        )
    }
}
