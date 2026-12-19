import Foundation
import Darwin

/// 不依赖组播的兜底发现：直接连设备描述服务常用的 TCP 端口。
/// 电视、盒子、NAS 的 UPnP 描述文件大多挂在 49152-49156、9197、8001、2869、8080、80、5000 上。
///
/// 注意：iOS 对 ARP 表里没有的地址，UDP 发包会立刻返回 EHOSTUNREACH 且不会触发 ARP；
/// 只有 TCP connect 会真正发起 ARP。所以这里先用少量端口把网段"打热"，
/// 超时必须给 ARP 解析留出时间（1 秒以上），否则整段扫描只会命中网关。
enum PortProbe {

    static let candidatePorts: [UInt16] = [
        49152, 49153, 49154, 49155, 49156, 49157, 9197, 8001, 8008, 8009,
        2869, 8080, 80, 5000, 8200, 9000, 32400, 1400, 7676, 60115,
    ]

    /// 第一轮每台主机只探一个口，目的就是让系统解析 ARP，顺带发现明显活着的主机。
    /// 探的口越多越慢，这里只留 DLNA 描述服务最常见的 49152：只要发起 connect 就会触发 ARP。
    static let warmupPorts: [UInt16] = [49152]

    struct Result: Sendable {
        var locations: [String] = []
        var openPorts: Int = 0
        var aliveHosts: Int = 0
        var scanned: Int = 0
        var aliveHostList: [String] = []
    }

    struct MultiResult: Sendable {
        var aliveHosts: Set<String> = []
        var openPorts: [String: Set<UInt16>] = [:]
        var scanned: Int = 0
    }

    /// 局域网扫描用：先用 80/445 等少量端口把 ARP 表和在线状态打出来，
    /// 再只对在线主机探剩余端口，返回在线主机与每台主机的开放端口。
    static func scanMulti(hosts: [String],
                          ports: [UInt16],
                          timeout: TimeInterval = 0.9,
                          warmupTimeout: TimeInterval = 1.05,
                          concurrency: Int = 96,
                          progress: @Sendable (Double) -> Void = { _ in },
                          isCancelled: @Sendable () -> Bool = { false }) async -> MultiResult {
        var result = MultiResult()
        let uniqueHosts = Array(Set(hosts)).sorted()
        let uniquePorts = Array(Set(ports)).sorted()
        guard !uniqueHosts.isEmpty, !uniquePorts.isEmpty else { return result }

        let preferredWarm = [UInt16(80), UInt16(445), UInt16(22)].filter { uniquePorts.contains($0) }
        let warmPorts = Array((preferredWarm.isEmpty ? uniquePorts : preferredWarm).prefix(2))
        let plannedTotal = max(uniqueHosts.count * uniquePorts.count, 1)
        var done = 0
        progress(0)

        let warmPairs = uniqueHosts.flatMap { host in warmPorts.map { (host, $0) } }
        let warm = await probeBatch(pairs: warmPairs, timeout: warmupTimeout,
                                    concurrency: concurrency, isCancelled: isCancelled)
        var alive = Set<String>()
        for (host, port, outcome) in warm.results {
            done += 1
            switch outcome {
            case .open:
                alive.insert(host)
                result.openPorts[host, default: []].insert(port)
            case .refused:
                alive.insert(host)
            case .timeout, .unreachable, .failed:
                break
            }
            progress(min(0.95, Double(done) / Double(plannedTotal)))
        }
        result.aliveHosts = alive
        result.scanned = done

        guard !warm.cancelled, !isCancelled(), !alive.isEmpty else {
            if !isCancelled() { progress(1) }
            return result
        }

        let remaining = uniquePorts.filter { !warmPorts.contains($0) }
        if !remaining.isEmpty {
            let pairs = alive.sorted().flatMap { host in remaining.map { (host, $0) } }
            let deep = await probeBatch(pairs: pairs, timeout: timeout,
                                        concurrency: concurrency, isCancelled: isCancelled)
            for (host, port, outcome) in deep.results {
                done += 1
                if outcome == .open {
                    result.openPorts[host, default: []].insert(port)
                }
                progress(min(0.99, Double(done) / Double(plannedTotal)))
            }
            result.scanned = done
        }
        if !isCancelled() { progress(1) }
        return result
    }

    private struct ProbeBatchOutcome {
        var results: [(String, UInt16, ProbeResult)] = []
        var cancelled = false
    }

    private static func probeBatch(pairs: [(String, UInt16)],
                                   timeout: TimeInterval,
                                   concurrency: Int,
                                   isCancelled: @Sendable () -> Bool) async -> ProbeBatchOutcome {
        var outcome = ProbeBatchOutcome()
        guard !pairs.isEmpty else { return outcome }
        outcome.results.reserveCapacity(pairs.count)

        await withTaskGroup(of: (String, UInt16, ProbeResult).self) { group in
            var iterator = pairs.makeIterator()
            let limit = min(max(concurrency, 1), pairs.count)
            for _ in 0..<limit {
                guard let pair = iterator.next() else { break }
                group.addTask {
                    (pair.0, pair.1, await probeAsync(host: pair.0, port: pair.1, timeout: timeout))
                }
            }
            while let item = await group.next() {
                if isCancelled() {
                    outcome.cancelled = true
                    group.cancelAll()
                    break
                }
                outcome.results.append(item)
                if let next = iterator.next() {
                    group.addTask {
                        (next.0, next.1, await probeAsync(host: next.0, port: next.1, timeout: timeout))
                    }
                }
            }
        }
        return outcome
    }

    /// 只探一个端口能不能连上，ADB 用自己的网段扫描，不借用 DLNA 的发现结果
    static func canConnect(host: String, port: UInt16, timeout: TimeInterval = 0.35) async -> Bool {
        if case .open = await probeAsync(host: host, port: port, timeout: timeout) { return true }
        return false
    }

    /// 连接诊断用：区分开放、拒绝、超时和不可达，界面才能给出准确失败提示。
    enum ProbeResult: Sendable, Equatable {
        case open
        case refused
        case timeout
        case unreachable
        case failed
    }

    static func check(host: String, port: UInt16, timeout: TimeInterval = 1.0) async -> ProbeResult {
        await probeAsync(host: host, port: port, timeout: timeout)
    }

    /// 对多个端口做一次合并限流扫描（不依赖预热结果），返回每个端口开放的主机集合。
    static func scanPorts(hosts: [String],
                          ports: [UInt16],
                          timeout: TimeInterval = 0.9,
                          concurrency: Int = 128,
                          isCancelled: @escaping @Sendable () -> Bool = { false }) async -> [UInt16: Set<String>] {
        let uniqueHosts = Array(Set(hosts)).filter { !$0.isEmpty }.sorted()
        let uniquePorts = Array(Set(ports)).sorted()
        guard !uniqueHosts.isEmpty, !uniquePorts.isEmpty else { return [:] }
        let pairs = uniqueHosts.flatMap { host in
            uniquePorts.map { (host, $0) }
        }
        let outcome = await probeBatch(pairs: pairs, timeout: timeout,
                                       concurrency: concurrency,
                                       isCancelled: isCancelled)
        var result: [UInt16: Set<String>] = [:]
        for (host, port, status) in outcome.results where status == .open {
            result[port, default: []].insert(host)
        }
        return result
    }

    /// 对一批地址的同一端口做限流并发探测，只返回端口开放的主机。
    static func scanPort(hosts: [String],
                         port: UInt16,
                         timeout: TimeInterval = 0.8,
                         concurrency: Int = 48,
                         progress: @Sendable (Int, Int) -> Void = { _, _ in },
                         isCancelled: @Sendable () -> Bool = { false }) async -> [String] {
        guard !hosts.isEmpty else { return [] }
        let total = hosts.count
        var open: [String] = []

        await withTaskGroup(of: (String, ProbeResult).self) { group in
            var iterator = hosts.makeIterator()
            for _ in 0..<min(max(concurrency, 1), total) {
                guard let host = iterator.next() else { break }
                group.addTask {
                    (host, await probeAsync(host: host, port: port, timeout: timeout))
                }
            }

            var done = 0
            while let (host, result) = await group.next() {
                if isCancelled() {
                    group.cancelAll()
                    return
                }
                done += 1
                if result == .open { open.append(host) }
                progress(done, total)
                if let next = iterator.next() {
                    group.addTask {
                        (next, await probeAsync(host: next, port: port, timeout: timeout))
                    }
                }
            }
        }
        return open.sorted()
    }

    private struct ScanOutcome: Sendable {
        var open: Set<String> = []
        var alive: Set<String> = []
        var scanned: Int = 0
    }

    static func run(hosts: [String],
                    timeout: TimeInterval = 0.8,
                    concurrency: Int = 96,
                    progress: (@Sendable (Double) -> Void)? = nil,
                    isCancelled: @Sendable () -> Bool = { false }) async -> Result {

        guard !hosts.isEmpty else { return Result() }

        // 第一轮：少量端口 + 短超时，让 ARP 表热起来
        let warmPairs = hosts.flatMap { host in warmupPorts.map { (host, $0) } }
        let warm = await scan(pairs: warmPairs, timeout: timeout, concurrency: concurrency, isCancelled: isCancelled)

        // 第二轮：只对第一轮回应过的主机扫全端口，快超时即可
        var openSet = warm.open
        var aliveSet = warm.alive
        var scanned = warm.scanned

        if !aliveSet.isEmpty && !isCancelled() {
            let rest = Array(aliveSet).flatMap { host in
                candidatePorts.filter { !warmupPorts.contains($0) }.map { (host, $0) }
            }
            let deep = await scan(pairs: rest, timeout: 0.9, concurrency: 32, isCancelled: isCancelled)
            openSet.formUnion(deep.open)
            aliveSet.formUnion(deep.alive)
            scanned += deep.scanned
        }

        var result = Result()
        result.locations = openSet.sorted()
        result.openPorts = openSet.count
        result.aliveHosts = aliveSet.count
        result.aliveHostList = aliveSet.sorted()
        result.scanned = scanned
        progress?(1.0)
        return result
    }

    private static func scan(pairs: [(String, UInt16)],
                             timeout: TimeInterval,
                             concurrency: Int,
                             isCancelled: @Sendable () -> Bool) async -> ScanOutcome {
        var outcome = ScanOutcome()
        guard !pairs.isEmpty else { return outcome }
        outcome.scanned = pairs.count

        await withTaskGroup(of: (String, UInt16, ProbeResult).self) { group in
            var iterator = pairs.makeIterator()
            for _ in 0..<min(concurrency, pairs.count) {
                guard let pair = iterator.next() else { break }
                group.addTask { (pair.0, pair.1, await probeAsync(host: pair.0, port: pair.1, timeout: timeout)) }
            }

            for await (host, port, result) in group {
                if isCancelled() {
                    group.cancelAll()
                    break
                }
                switch result {
                case .open:
                    outcome.open.insert("http://\(host):\(port)/")
                    outcome.alive.insert(host)
                case .refused:
                    outcome.alive.insert(host)
                case .timeout, .unreachable, .failed:
                    break
                }
                if let next = iterator.next() {
                    group.addTask { (next.0, next.1, await probeAsync(host: next.0, port: next.1, timeout: timeout)) }
                }
            }
        }
        return outcome
    }

    /// connect + poll 是阻塞调用，放到 GCD 线程上跑，别占着 Swift 并发的协作线程池，
    /// 否则同一条流程里并行的 SSDP 收发会被拖慢。
    private static func probeAsync(host: String, port: UInt16, timeout: TimeInterval) async -> ProbeResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: probe(host: host, port: port, timeout: timeout))
            }
        }
    }

    private static func probe(host: String, port: UInt16, timeout: TimeInterval) -> ProbeResult {
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr(host)
        guard addr.sin_addr.s_addr != 0 else { return .failed }

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return .failed }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        let rc: Int32 = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return .open }
        if errno != EINPROGRESS {
            return classifyErrno(errno)
        }

        var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        let ready = poll(&pfd, 1, Int32(timeout * 1000))
        if ready == 0 { return .timeout }
        if ready < 0 { return .failed }

        var soError: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length)
        if soError == 0 { return .open }
        return classifyErrno(soError)
    }

    private static func classifyErrno(_ code: Int32) -> ProbeResult {
        switch code {
        case ECONNREFUSED: return .refused
        case EHOSTUNREACH, ENETUNREACH: return .unreachable
        case ETIMEDOUT: return .timeout
        default: return .failed
        }
    }
}
