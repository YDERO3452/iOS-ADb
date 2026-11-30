import Foundation

struct DiscoveryReport: Sendable {
    var interfaceName = ""
    var interfaceIP = ""
    var prefix = 0
    var hostCount = 0

    var ssdpSent = 0
    var ssdpFailed = 0
    var ssdpErrno: Int32 = 0
    var ssdpResponses = 0

    var tcpScanned = 0
    var tcpOpenPorts = 0
    var aliveHosts = 0
    var openEndpoints: [String] = []

    var bonjourSeeds = 0
    var bonjourDenied = false

    var multicastErrno: Int32 = 0
    var multicastJoinErrno: Int32 = 0
    var multicastSent = 0
    var multicastHits = 0
    var broadcastErrno: Int32 = 0
    var broadcastHits = 0

    var duration: Double = 0
    var notes: [String] = []

    var subnetText: String {
        interfaceIP.isEmpty ? "未获取到局域网地址" : "\(interfaceIP) · /\(prefix)"
    }

    var errnoText: (Int32) -> String {
        { code in
            switch code {
            case 0: return "正常"
            case 1: return "EPERM 权限不足"
            case 13: return "EACCES 被拒绝（多数组播授权缺失）"
            case 65: return "EHOSTUNREACH 无路由"
            case 51: return "ENETUNREACH 网络不可达"
            default: return "errno \(code)"
            }
        }
    }
}

struct DiscoveryResult: Sendable {
    var hits: [SSDPHit] = []
    var byebye: [String] = []
    var report = DiscoveryReport()
}

enum Discovery {

    static func run(progress: @escaping @Sendable (Double, Int) -> Void,
                    stage: @escaping @Sendable (String) -> Void,
                    onHits: (@Sendable ([SSDPHit]) -> Void)? = nil,
                    isCancelled: @escaping @Sendable () -> Bool = { false }) async -> DiscoveryResult {

        let started = Date()
        let hardTimeout: TimeInterval = 8
        var report = DiscoveryReport()
        var hits: [SSDPHit] = []
        var byebye: [String] = []

        func expired() -> Bool {
            isCancelled() || Date().timeIntervalSince(started) > hardTimeout
        }

        guard let iface = NetworkInfo.wifi() else {
            report.notes.append("没有拿到 Wi-Fi 的 IP，确认系统 Wi-Fi 已连接")
            return DiscoveryResult(hits: [], byebye: byebye, report: report)
        }

        let hosts = NetworkInfo.hosts(for: iface)
        report.interfaceName = iface.name
        report.interfaceIP = iface.ip
        report.prefix = iface.prefix
        report.hostCount = hosts.count
        guard !hosts.isEmpty else {
            report.notes.append("网段解析失败，IP：\(iface.ip) / \(iface.prefix)")
            return DiscoveryResult(hits: [], byebye: byebye, report: report)
        }

        stage("正在发送搜索…")

        // 单播 SSDP 立刻发，不等 TCP 探活；各阶段并行跑，谁先有结果就先上报
        let ssdpFirst = Task.detached(priority: .userInitiated) {
            SSDP.unicast(targets: hosts, timeout: 1.2, resendAfter: 0.45,
                         progress: { done, total in
                progress(total > 0 ? Double(done) / Double(total) : 0, total)
            },
                         onHit: { hit in onHits?([hit]) },
                         isCancelled: isCancelled)
        }

        // Bonjour 捞 IP 只做补充，超时压短，别把整体拖住
        async let bonjourTask = BonjourHarvest.harvest(timeout: 1.6)

        let tcpTask = Task.detached(priority: .userInitiated) {
            await PortProbe.run(hosts: hosts, isCancelled: isCancelled)
        }
        let multicastTask = Task.detached(priority: .utility) { SSDP.multicast(timeout: 1.5, isCancelled: isCancelled) }
        let broadcastTask = Task.detached(priority: .utility) { SSDP.broadcast(timeout: 1.0, isCancelled: isCancelled) }

        let ssdp = await ssdpFirst.value
        report.ssdpSent = ssdp.sent
        report.ssdpFailed = ssdp.failed
        report.ssdpErrno = ssdp.firstErrno
        report.ssdpResponses = ssdp.responses
        hits += ssdp.hits
        byebye += ssdp.byebye
        if let onHits, !ssdp.hits.isEmpty { onHits(ssdp.hits) }
        if expired() { return DiscoveryResult(hits: hits, byebye: byebye, report: report) }

        stage("正在探测设备端口…")
        let tcp = await tcpTask.value

        report.tcpScanned = tcp.scanned
        report.tcpOpenPorts = tcp.openPorts
        report.aliveHosts = tcp.aliveHosts
        report.openEndpoints = Array(tcp.locations.prefix(6)).map { $0.replacingOccurrences(of: "http://", with: "").replacingOccurrences(of: "/", with: "") }
        let probedHits = tcp.locations.map { SSDPHit(location: $0, usn: "", server: "", fromSSDP: false) }
        hits += probedHits
        if let onHits, !probedHits.isEmpty { onHits(probedHits) }


        // TCP 探测会把 ARP 表打热，再对探活的主机补发一轮单播，这才是真正能到达设备的包
        if !tcp.aliveHostList.isEmpty {
            stage("正在向 \(tcp.aliveHostList.count) 台在线设备发搜索…")
            let secondPass: SSDP.Outcome = await Task.detached(priority: .userInitiated) {
                SSDP.unicast(targets: Array(tcp.aliveHostList.prefix(48)), timeout: 1.2, resendAfter: nil,
                             onHit: { hit in onHits?([hit]) },
                             isCancelled: isCancelled)
            }.value
            hits += secondPass.hits
            byebye += secondPass.byebye
            report.ssdpSent += secondPass.sent
            report.ssdpResponses += secondPass.responses
            if let onHits, !secondPass.hits.isEmpty { onHits(secondPass.hits) }
        }
        if expired() { return DiscoveryResult(hits: hits, byebye: byebye, report: report) }

        let multicast = await multicastTask.value
        report.multicastErrno = multicast.1
        report.multicastJoinErrno = multicast.2
        report.multicastSent = multicast.0.sent
        report.multicastHits = multicast.0.hits.count
        hits += multicast.0.hits
        byebye += multicast.0.byebye
        if let onHits, !multicast.0.hits.isEmpty { onHits(multicast.0.hits) }

        let broadcast = await broadcastTask.value
        report.broadcastErrno = broadcast.1
        report.broadcastHits = broadcast.0.hits.count
        hits += broadcast.0.hits
        byebye += broadcast.0.byebye
        if let onHits, !broadcast.0.hits.isEmpty { onHits(broadcast.0.hits) }

        let seeds = await bonjourTask
        if expired() { return DiscoveryResult(hits: hits, byebye: byebye, report: report) }
        report.bonjourSeeds = seeds.ips.count
        report.bonjourDenied = seeds.denied

        // Bonjour 摸到的 IP 如果不在网段列表里，单独补一轮
        // 只补网段列表里没有的，否则等于把整段又探一遍
        let extra = seeds.ips.filter { ip in
            ip != iface.ip && !hosts.contains(ip)
        }
        if !extra.isEmpty {
            stage("正在确认映射到的设备…")
            let extraOutcome: SSDP.Outcome = await Task.detached(priority: .userInitiated) {
                SSDP.unicast(targets: extra, timeout: 1.0, resendAfter: nil, isCancelled: isCancelled)
            }.value
            hits += extraOutcome.hits
            byebye += extraOutcome.byebye
            if let onHits, !extraOutcome.hits.isEmpty { onHits(extraOutcome.hits) }
            let extraProbe = await PortProbe.run(hosts: extra, timeout: 0.3, concurrency: 24,
                                                progress: { _ in }, isCancelled: isCancelled)
            hits += extraProbe.locations.map { SSDPHit(location: $0, usn: "", server: "", fromSSDP: false) }
        }

        report.duration = Date().timeIntervalSince(started)

        if report.bonjourDenied {
            report.notes.append("本地网络权限被拒绝：系统没有放行任何局域网请求")
        }
        if report.ssdpFailed > 0 && report.ssdpSent == 0 {
            report.notes.append("UDP 单播全部发送失败（\(reportErrno(report.ssdpErrno))）")
        }
        if report.aliveHosts == 0 {
            report.notes.append("网段内没有任何主机回应：检查是否连的同一个 Wi-Fi，或路由器开启了 AP 隔离")
        }
        if report.multicastErrno != 0 || report.multicastJoinErrno != 0 {
            let code = report.multicastErrno != 0 ? report.multicastErrno : report.multicastJoinErrno
            if code == 1 || code == 13 {
                report.notes.append("组播被系统拒绝：签名用的描述文件里没有组播权限（multicast entitlement）")
            } else {
                report.notes.append("组播异常（\(reportErrno(code))）")
            }
        }
        if report.broadcastErrno != 0 {
            report.notes.append("广播发送被系统拒绝（\(reportErrno(report.broadcastErrno))）")
        }

        if !expired() { progress(1.0, hosts.count) }
        return DiscoveryResult(hits: hits, byebye: byebye, report: report)
    }

    private static func reportErrno(_ code: Int32) -> String {
        switch code {
        case 0: return "正常"
        case 1: return "EPERM"
        case 13: return "EACCES"
        case 65: return "EHOSTUNREACH"
        case 51: return "ENETUNREACH"
        default: return "errno \(code)"
        }
    }
}
