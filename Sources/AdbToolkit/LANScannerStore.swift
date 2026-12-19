import ADBKit
import Combine
import Foundation
import UPnPCast

/// 局域网扫描页状态：Bonjour + SSDP + 子网端口探测三路并行，
/// 结果按 IP 归并成主机卡片；点击主机查看开放服务。
@MainActor
final class LANScannerStore: ObservableObject {
    @Published private(set) var hosts: [LANHost] = []
    @Published private(set) var isScanning = false
    @Published private(set) var didScan = false
    @Published private(set) var stage = ""
    @Published private(set) var progress: Double = 0
    @Published private(set) var networkSummary = ""
    @Published private(set) var permissionDenied = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var lastScanDuration: TimeInterval = 0

    private var scanGeneration = GenerationCounter()
    private var scanTask: Task<Void, Never>?
    private var cancelBox: SmbCancelBox?
    private var hostMap: [String: LANHost] = [:]
    private var localIP = ""

    var serviceCount: Int {
        hosts.reduce(0) { $0 + $1.services.count }
    }

    var connectableCount: Int {
        hosts.filter { $0.hasConnectableService }.count
    }

    var subtitle: String {
        if isScanning {
            return stage.isEmpty ? "正在扫描局域网…" : stage
        }
        if hosts.isEmpty {
            if let statusMessage, !statusMessage.isEmpty { return statusMessage }
            return didScan ? "没有发现设备" : "扫描同一 Wi-Fi 下的设备与开放服务"
        }
        return "发现 \(hosts.count) 台设备 · \(serviceCount) 项服务"
    }

    func startScan() {
        stopScan()
        let generation = scanGeneration.next()
        let cancel = SmbCancelBox()
        cancelBox = cancel
        isScanning = true
        didScan = false
        hosts = []
        hostMap = [:]
        progress = 0
        permissionDenied = false
        statusMessage = nil
        networkSummary = ""
        lastScanDuration = 0
        stage = "正在读取网络信息…"
        scanTask = Task { [weak self] in
            await self?.runScan(generation: generation, cancel: cancel)
        }
    }

    func stopScan() {
        let wasScanning = isScanning
        scanGeneration.invalidate()
        cancelBox?.cancel()
        cancelBox = nil
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        stage = ""
        if wasScanning {
            didScan = true
            if hosts.isEmpty, statusMessage == nil {
                statusMessage = "扫描已停止"
            }
        }
    }

    // MARK: - 三路扫描

    private func runScan(generation: Int, cancel: SmbCancelBox) async {
        let started = Date()
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }

        guard let iface = NetworkInfo.wifi() else {
            finish(generation: generation, message: "未连接 Wi-Fi，无法扫描局域网", started: started)
            return
        }
        localIP = iface.ip
        let probeHosts = NetworkInfo.hosts(for: iface)
        networkSummary = "本机 \(iface.ip) · /\(iface.prefix) · 探测 \(probeHosts.count) 个地址"
        guard !probeHosts.isEmpty else {
            finish(generation: generation, message: "没有拿到本机局域网地址", started: started)
            return
        }

        stage = "正在扫描 \(probeHosts.count) 个地址 · Bonjour / SSDP / WSD / LLMNR / 端口"
        let ports = LANPortCatalog.probePorts
        let broadcasts = NetBIOSResolver.broadcastAddresses(ip: iface.ip, mask: iface.mask)
        async let bonjourTask = BonjourHarvest.scan(timeout: 2.8)
        async let ssdpTask = Self.runSSDP(hosts: probeHosts, cancel: cancel)
        async let portTask = PortProbe.scanMulti(
            hosts: probeHosts,
            ports: ports,
            timeout: 0.9,
            warmupTimeout: 1.05,
            concurrency: 192,
            progress: { [weak self] fraction in
                Task { @MainActor [weak self] in
                    guard let self, self.scanGeneration.isCurrent(generation),
                          !cancel.isCancelled else { return }
                    self.progress = fraction
                }
            },
            isCancelled: { cancel.isCancelled }
        )
        // WS-Discovery 单播 Probe（设备 + 打印机类型）与 LLMNR TCP 单播 PTR 反向查询，
        // 都不依赖 multicast entitlement，和端口扫描并行跑。
        async let wsdTask = WSDiscovery.discoverResult(
            hosts: probeHosts, interfaceIP: iface.ip, broadcasts: broadcasts,
            types: WSDiscovery.deviceType, extraTypes: [WSDiscovery.printerType],
            timeout: 1.8, isCancelled: { cancel.isCancelled })
        async let llmnrTask = LLMNR.reverseLookup(
            hosts: probeHosts, timeout: 0.7, concurrency: 96,
            isCancelled: { cancel.isCancelled })

        let bonjour = await bonjourTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        if bonjour.denied { permissionDenied = true }
        applyBonjour(bonjour)

        stage = "正在汇总 WSD 结果…"
        let wsd = await wsdTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        applyWSD(wsd)

        stage = "正在汇总 SSDP / LLMNR 结果…"
        let ssdpHits = await ssdpTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        let pendingNames = applySSDPHits(ssdpHits)
        let llmnrNames = await llmnrTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        applyLLMNR(llmnrNames)
        if !pendingNames.isEmpty {
            Task { @MainActor [weak self] in
                await self?.resolveSSDPNames(pendingNames, generation: generation)
            }
        }

        stage = "正在探测端口并汇总…"
        let portResult = await portTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        applyPortResult(portResult)

        stage = "正在解析设备名称…"
        await resolveHostNames(iface: iface, generation: generation, cancel: cancel)
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        applyInferredNames()

        finish(generation: generation, message: nil, started: started)
    }

    nonisolated private static func runSSDP(hosts: [String],
                                            cancel: SmbCancelBox) async -> [SSDPHit] {
        async let unicast = ssdpUnicast(hosts: hosts, cancel: cancel)
        async let multicast = ssdpMulticast(cancel: cancel)
        async let broadcast = ssdpBroadcast(cancel: cancel)
        let u = await unicast
        let m = await multicast
        let b = await broadcast
        return u + m + b
    }

    nonisolated private static func ssdpUnicast(hosts: [String],
                                                cancel: SmbCancelBox) async -> [SSDPHit] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let outcome = SSDP.unicast(targets: hosts, timeout: 1.3, resendAfter: 0.45,
                                           isCancelled: { cancel.isCancelled })
                continuation.resume(returning: outcome.hits)
            }
        }
    }

    nonisolated private static func ssdpMulticast(cancel: SmbCancelBox) async -> [SSDPHit] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = SSDP.multicast(timeout: 1.2,
                                            isCancelled: { cancel.isCancelled })
                continuation.resume(returning: result.0.hits)
            }
        }
    }

    nonisolated private static func ssdpBroadcast(cancel: SmbCancelBox) async -> [SSDPHit] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = SSDP.broadcast(timeout: 0.8,
                                            isCancelled: { cancel.isCancelled })
                continuation.resume(returning: result.0.hits)
            }
        }
    }

    // MARK: - 归并到主机

    private func applyBonjour(_ result: BonjourScanResult) {
        let sorted = result.services.sorted {
            LANServiceKind.bonjourPriority(forType: $0.type)
                < LANServiceKind.bonjourPriority(forType: $1.type)
        }
        for record in sorted {
            let ips = record.addresses.filter { isUsableIP($0) }
            guard !ips.isEmpty else { continue }

            let kind = LANServiceKind.bonjourKind(forType: record.type, txt: record.txt)
            let port = resolvedPort(record.port, kind: kind)
            let type = record.type.trimmingCharacters(in: .whitespacesAndNewlines)
            let recordName = record.name.trimmingCharacters(in: .whitespacesAndNewlines)
            var details: [String] = []
            if !type.isEmpty { details.append(type) }
            if !recordName.isEmpty { details.append(recordName) }
            details.append(contentsOf: BonjourTXT.summary(from: record.txt))
            let txtModel = BonjourTXT.model(from: record.txt)

            let serviceID: String
            if kind.isPortService, let port {
                serviceID = "\(kind.rawValue):\(port)"
            } else {
                serviceID = "bonjour:\(type.lowercased()):\(recordName.lowercased())"
            }
            let service = LANService(id: serviceID,
                                     kind: kind,
                                     title: kind.title,
                                     port: port,
                                     sources: [.bonjour],
                                     details: details,
                                     serviceName: recordName,
                                     bonjourType: type,
                                     server: nil,
                                     location: nil)
            for ip in ips {
                var host = hostMap[ip] ?? LANHost(ip: ip)
                host.sources.insert(.bonjour)
                host.merge(service: service)
                if !recordName.isEmpty {
                    host.setName(recordName, source: .bonjour)
                }
                if host.model.isEmpty, let txtModel {
                    host.model = txtModel
                }
                hostMap[ip] = host
            }
        }
        rebuildHosts()
    }

    /// 归并 WS-Discovery 单播 Probe：只有应答 IP 与元数据名字，不假设开放端口。
    private func applyWSD(_ result: WSDiscovery.DiscoveryResult) {
        guard !result.ips.isEmpty || !result.names.isEmpty else { return }
        let addresses = result.ips.union(result.names.keys)
        var changed = false
        for ip in addresses where isUsableIP(ip) {
            var host = hostMap[ip] ?? LANHost(ip: ip)
            host.sources.insert(.wsd)
            if let raw = result.names[ip],
               let cleaned = SmbDiscoveredName.clean(raw, allowWhitespace: true) {
                host.setName(cleaned, source: .wsd)
            }
            hostMap[ip] = host
            changed = true
        }
        if changed { rebuildHosts() }
    }

    /// 归并 LLMNR TCP 单播 PTR 反向查询结果。
    private func applyLLMNR(_ names: [String: String]) {
        guard !names.isEmpty else { return }
        var changed = false
        for (ip, raw) in names where isUsableIP(ip) {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            var host = hostMap[ip] ?? LANHost(ip: ip)
            host.sources.insert(.llmnr)
            host.setName(value, source: .llmnr)
            hostMap[ip] = host
            changed = true
        }
        if changed { rebuildHosts() }
    }

    /// 返回需要补拉 UPnP 描述拿主机名的 (ip, location)。
    private func applySSDPHits(_ hits: [SSDPHit]) -> [(ip: String, location: String)] {
        var pending: [(ip: String, location: String)] = []
        var seenLocations: Set<String> = []
        for hit in hits {
            let location = hit.location.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !location.isEmpty else { continue }
            guard let ip = Self.hostIP(for: hit), isUsableIP(ip) else { continue }
            let key = location.lowercased()
            guard seenLocations.insert(key).inserted else { continue }

            let url = URL(string: location)
            let port = url?.port.flatMap { UInt16(exactly: $0) }
            var details: [String] = []
            let server = hit.server.trimmingCharacters(in: .whitespacesAndNewlines)
            if !server.isEmpty {
                details.append(server)
            } else if !hit.usn.isEmpty {
                details.append("UPnP 设备")
            } else {
                details.append("UPnP / SSDP")
            }
            let service = LANService(id: "ssdp:\(key)",
                                     kind: .upnp,
                                     title: LANServiceKind.upnp.title,
                                     port: port,
                                     sources: [.ssdp],
                                     details: details,
                                     serviceName: nil,
                                     bonjourType: nil,
                                     server: server.isEmpty ? nil : server,
                                     location: location)
            var host = hostMap[ip] ?? LANHost(ip: ip)
            host.sources.insert(.ssdp)
            host.merge(service: service)
            if !host.hasExplicitName, url != nil {
                pending.append((ip, location))
            }
            hostMap[ip] = host
        }
        rebuildHosts()
        return pending
    }

    private func applyPortResult(_ result: PortProbe.MultiResult) {
        for ip in result.aliveHosts where isUsableIP(ip) {
            var host = hostMap[ip] ?? LANHost(ip: ip)
            host.sources.insert(.port)
            hostMap[ip] = host
        }
        for (ip, ports) in result.openPorts where isUsableIP(ip) {
            var host = hostMap[ip] ?? LANHost(ip: ip)
            host.sources.insert(.port)
            for port in ports.sorted() {
                let kind = LANServiceKind.kind(forPort: port) ?? .other
                let service = LANService(id: "\(kind.rawValue):\(port)",
                                         kind: kind,
                                         title: kind.title,
                                         port: port,
                                         sources: [.port],
                                         details: [],
                                         serviceName: nil,
                                         bonjourType: nil,
                                         server: nil,
                                         location: nil)
                host.merge(service: service)
            }
            hostMap[ip] = host
        }
        rebuildHosts()
    }

    private func rebuildHosts() {
        hosts = hostMap.values.sorted { lhs, rhs in
            let left = Self.ipSortKey(lhs.ip)
            let right = Self.ipSortKey(rhs.ip)
            if left != right { return left < right }
            return lhs.ip < rhs.ip
        }
    }

    // MARK: - UPnP 描述取名

    private func resolveSSDPNames(_ pending: [(ip: String, location: String)],
                                  generation: Int) async {
        guard scanGeneration.isCurrent(generation) else { return }
        var seen: Set<String> = []
        var unique: [(ip: String, location: String)] = []
        for item in pending where seen.insert(item.location.lowercased()).inserted {
            unique.append(item)
        }
        let limited = Array(unique.prefix(24))
        guard !limited.isEmpty else { return }

        await withTaskGroup(of: (String, String, String).self) { group in
            var iterator = limited.makeIterator()
            let limit = min(4, limited.count)
            for _ in 0..<limit {
                guard let item = iterator.next() else { break }
                group.addTask {
                    let info = await Self.fetchDescription(location: item.location)
                    return (item.ip, info.name, info.model)
                }
            }
            while let (ip, name, model) = await group.next() {
                if Task.isCancelled {
                    group.cancelAll()
                    break
                }
                guard scanGeneration.isCurrent(generation), isUsableIP(ip) else { continue }
                if (!name.isEmpty || !model.isEmpty), var host = hostMap[ip] {
                    if !name.isEmpty {
                        host.setName(name, source: .ssdp)
                    }
                    if host.model.isEmpty, !model.isEmpty {
                        host.model = model
                    }
                    hostMap[ip] = host
                    rebuildHosts()
                }
                if let next = iterator.next() {
                    group.addTask {
                        let info = await Self.fetchDescription(location: next.location)
                        return (next.ip, info.name, info.model)
                    }
                }
            }
        }
    }

    nonisolated private static func fetchDescription(location: String) async -> (name: String, model: String) {
        guard let url = URL(string: location),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return ("", "") }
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
              !data.isEmpty, data.count < 1_000_000 else { return ("", "") }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 { return ("", "") }
        guard let device = try? UPnPDevice.parse(data, descriptionURL: url) else { return ("", "") }
        return (device.friendlyName.trimmingCharacters(in: .whitespacesAndNewlines),
                (device.modelName ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    // MARK: - 名称兜底（NetBIOS / 反向 DNS / 推断）

    private func resolveHostNames(iface: NetInterface,
                                  generation: Int,
                                  cancel: SmbCancelBox) async {
        // NetBIOS 对已发现的全部主机都查：即使已有名字，也能补回 MAC 与厂商。
        let allHosts = hostMap.keys.filter { isUsableIP($0) }
        guard !allHosts.isEmpty else { return }
        let pending = hostMap.values
            .filter { !$0.hasExplicitName }
            .map(\.ip)
            .filter { isUsableIP($0) }

        let broadcasts = NetBIOSResolver.broadcastAddresses(ip: iface.ip, mask: iface.mask)
        async let netbiosTask = Self.queryNetBIOS(hosts: allHosts,
                                                  broadcasts: broadcasts,
                                                  interfaceIP: iface.ip,
                                                  cancel: cancel)
        async let dnsTask = Self.queryReverseDNS(hosts: pending, cancel: cancel)

        let netbios = await netbiosTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        applyNetBIOS(netbios)

        let dns = await dnsTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        applyResolvedNames(dns, source: .dns)
    }

    nonisolated private static func queryNetBIOS(hosts: [String],
                                                 broadcasts: [String],
                                                 interfaceIP: String,
                                                 cancel: SmbCancelBox) async -> [String: NetBIOSResolver.Record] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let records = NetBIOSResolver.queryRecords(
                    hosts: hosts,
                    broadcastAddresses: broadcasts,
                    interfaceIP: interfaceIP,
                    timeout: 0.9,
                    isCancelled: { cancel.isCancelled }
                )
                continuation.resume(returning: records)
            }
        }
    }

    nonisolated private static func queryReverseDNS(hosts: [String],
                                                    cancel: SmbCancelBox) async -> [String: String] {
        await ReverseDNS.lookup(
            hosts: hosts,
            timeout: 0.45,
            concurrency: 16,
            isCancelled: { cancel.isCancelled }
        )
    }

    private func applyNetBIOS(_ records: [String: NetBIOSResolver.Record]) {
        guard !records.isEmpty else { return }
        var changed = false
        for (ip, record) in records where isUsableIP(ip) {
            var host = hostMap[ip] ?? LANHost(ip: ip)
            host.sources.insert(.netbios)
            let value = record.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty {
                host.setName(value, source: .netbios)
            }
            if let mac = record.mac, !mac.isEmpty, host.mac.isEmpty {
                host.mac = mac
            }
            if let vendor = record.vendor, !vendor.isEmpty, host.vendor.isEmpty {
                host.vendor = vendor
            }
            hostMap[ip] = host
            changed = true
        }
        if changed { rebuildHosts() }
    }

    private func applyResolvedNames(_ names: [String: String], source: LANNameSource) {
        guard !names.isEmpty else { return }
        var changed = false
        for (ip, raw) in names where isUsableIP(ip) {
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, var host = hostMap[ip] else { continue }
            if host.setName(value, source: source) {
                hostMap[ip] = host
                changed = true
            }
        }
        if changed { rebuildHosts() }
    }

    private func applyInferredNames() {
        let candidates = hostMap.values.filter { !$0.hasExplicitName }
        var changed = false
        for var host in candidates {
            guard let label = LANNameInference.label(for: host.services) else { continue }
            if host.setName(label, source: .inferred) {
                hostMap[host.ip] = host
                changed = true
            }
        }
        if changed { rebuildHosts() }
    }

    // MARK: - 工具

    private func finish(generation: Int, message: String?, started: Date) {
        guard scanGeneration.isCurrent(generation) else { return }
        isScanning = false
        didScan = true
        stage = ""
        progress = 1
        scanTask = nil
        cancelBox = nil
        lastScanDuration = Date().timeIntervalSince(started)
        if let message {
            statusMessage = message
        } else if hosts.isEmpty {
            if permissionDenied {
                statusMessage = "本地网络权限被拒绝：请到 设置 → 隐私与安全性 → 本地网络 允许 Adb Toolkit"
            } else {
                statusMessage = "没有发现在线设备：确认手机和设备在同一 Wi-Fi，路由器未开启 AP 隔离"
            }
        } else {
            statusMessage = nil
        }
    }

    nonisolated private static func hostIP(for hit: SSDPHit) -> String? {
        let sender = hit.senderIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if !sender.isEmpty, sender != "0.0.0.0" { return sender }
        guard let host = URL(string: hit.location)?.host, !host.isEmpty else { return nil }
        return host
    }

    private func isUsableIP(_ raw: String) -> Bool {
        let ip = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty, ip != "127.0.0.1" else { return false }
        if !localIP.isEmpty, ip == localIP { return false }
        return ip.contains(".")
    }

    private func resolvedPort(_ port: Int, kind: LANServiceKind) -> UInt16? {
        if port > 0, let value = UInt16(exactly: port) { return value }
        return kind.defaultPort
    }

    nonisolated private static func ipSortKey(_ ip: String) -> UInt32 {
        let parts = ip.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4 else { return UInt32.max }
        return (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
    }
}
