import Foundation
import Darwin

/// 局域网主机名兜底：NetBIOS 节点状态查询（UDP 137）与反向 DNS（getnameinfo）。
/// 都只依赖系统库，不引三方库；协议按 RFC 1002 / RFC 1035 实现。
///
/// iOS 可达性说明：
/// - 单播 UDP 到局域网主机的 137 端口只需要本地网络权限（Info.plist 已声明），
///   普通 App 用 BSD socket 即可发送与接收。
/// - 广播/组播发包在缺少 multicast entitlement 时可能被系统拒绝，因此广播只作
///   best-effort 补发，结果不依赖它：主机列表已由 Bonjour / SSDP / TCP 探测得到。
enum NetBIOSResolver {

    /// NBSTAT 应答里除了工作站名，还带目标网卡的 6 字节 MAC，可用于 OUI 厂商识别。
    struct Record: Sendable, Equatable {
        var name: String
        var mac: String?
        var vendor: String?
    }

    /// 对目标主机逐个发送 NBSTAT 通配符查询，返回 [IP: 主机名]。
    static func queryNames(hosts: [String],
                           broadcastAddresses: [String] = [],
                           interfaceIP: String? = nil,
                           timeout: TimeInterval = 1.0,
                           isCancelled: @Sendable () -> Bool = { false }) -> [String: String] {
        queryRecords(hosts: hosts, broadcastAddresses: broadcastAddresses,
                     interfaceIP: interfaceIP, timeout: timeout,
                     isCancelled: isCancelled).mapValues(\.name)
    }

    /// 返回名字、MAC 与厂商；广播地址会补发一轮，发送失败或没有应答都直接忽略。
    static func queryRecords(hosts: [String],
                             broadcastAddresses: [String] = [],
                             interfaceIP: String? = nil,
                             timeout: TimeInterval = 1.0,
                             isCancelled: @Sendable () -> Bool = { false }) -> [String: Record] {
        let uniqueHosts = Array(Set(hosts)).filter { !$0.isEmpty }.sorted()
        let uniqueBroadcasts = Array(Set(broadcastAddresses)).filter { !$0.isEmpty }.sorted()
        guard !uniqueHosts.isEmpty || !uniqueBroadcasts.isEmpty else { return [:] }

        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [:] }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var broadcast: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))
        var recvBuffer: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuffer, socklen_t(MemoryLayout<Int32>.size))

        // 绑定临时端口即可；不能绑 137，普通 App 没有低端口权限，也没必要。
        // 指定 Wi-Fi 接口地址，避免广播/单播从蜂窝接口发出。
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0
        local.sin_addr.s_addr = INADDR_ANY
        if let interfaceIP, !interfaceIP.isEmpty {
            let parsed = inet_addr(interfaceIP)
            if parsed != INADDR_ANY { local.sin_addr.s_addr = parsed }
        }
        let bound: Int32 = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return [:] }

        let packet = nodeStatusQuery()
        let targets = uniqueHosts + uniqueBroadcasts
        let start = Date()
        let deadline = start.addingTimeInterval(max(timeout, 0.1))
        let resendInterval = max(0.2, min(0.5, timeout * 0.35))
        var rounds = 0
        var nextSend = start
        var records: [String: Record] = [:]
        var buffer = [UInt8](repeating: 0, count: 1024)

        while Date() < deadline, !isCancelled() {
            let now = Date()
            if rounds < 3, now >= nextSend {
                send(packet: packet, targets: targets, fd: fd)
                rounds += 1
                nextSend = now.addingTimeInterval(resendInterval)
            }

            let remainingMs = max(10, Int32(deadline.timeIntervalSince(now) * 1000))
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, min(remainingMs, 100))
            if ready <= 0 { continue }

            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received: Int = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &senderLength)
                }
            }
            guard received > 0 else { continue }
            let senderIP = ipv4String(from: sender)
            guard !senderIP.isEmpty else { continue }
            let data = Array(buffer[0..<min(received, buffer.count)])
            if let record = parseNodeStatusResponse(data) {
                records[senderIP] = record
            }
        }
        return records
    }

    /// 从本机 IP 与掩码算广播地址，供广播补发使用；始终包含受限广播地址。
    static func broadcastAddresses(ip: String, mask: String) -> [String] {
        let ipParts = ip.split(separator: ".").compactMap { UInt32($0) }
        let maskParts = mask.split(separator: ".").compactMap { UInt32($0) }
        var result = ["255.255.255.255"]
        guard ipParts.count == 4, maskParts.count == 4 else { return result }
        let parts = (0..<4).map { ipParts[$0] | (~maskParts[$0] & 0xFF) }
        let subnet = parts.map(String.init).joined(separator: ".")
        if subnet != ip, !result.contains(subnet) {
            result.append(subnet)
        }
        return result
    }

    private static func send(packet: [UInt8], targets: [String], fd: Int32) {
        for target in targets {
            var address = in_addr()
            guard target.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { continue }
            var destination = sockaddr_in()
            destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            destination.sin_family = sa_family_t(AF_INET)
            destination.sin_port = UInt16(137).bigEndian
            destination.sin_addr = address
            _ = packet.withUnsafeBytes { raw in
                withUnsafePointer(to: &destination) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        sendto(fd,
                               raw.baseAddress,
                               raw.count,
                               0,
                               sockPtr,
                               socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
        }
    }

    /// RFC 1002 Node Status Request（NBSTAT）：通配符名 "*" 的一级编码为
    /// "CK" + 30 个 "A"，QTYPE=0x0021，QCLASS=IN。
    static func nodeStatusQuery() -> [UInt8] {
        var packet: [UInt8] = [
            0x4E, 0x42, // transaction id "NB"
            0x00, 0x00, // flags: query
            0x00, 0x01, // QDCOUNT
            0x00, 0x00, // ANCOUNT
            0x00, 0x00, // NSCOUNT
            0x00, 0x00, // ARCOUNT
        ]
        packet.append(0x20)
        packet.append(contentsOf: Array("CK".utf8))
        packet.append(contentsOf: [UInt8](repeating: 0x41, count: 30))
        packet.append(0x00)
        packet.append(contentsOf: [0x00, 0x21]) // QTYPE: NBSTAT
        packet.append(contentsOf: [0x00, 0x01]) // QCLASS: IN
        return packet
    }

    /// 解析 Node Status Response，优先取唯一的 0x00 后缀工作站名，并保留网卡 MAC。
    static func parseNodeStatusResponse(_ data: [UInt8]) -> Record? {
        guard data.count >= 12 else { return nil }
        let flags = readUInt16(data, 2) ?? 0
        guard (flags & 0x8000) != 0 else { return nil } // QR: response
        guard (flags & 0x000F) == 0 else { return nil } // RCODE: success
        let questions = Int(readUInt16(data, 4) ?? 0)
        let answers = Int(readUInt16(data, 6) ?? 0)
        guard answers > 0 else { return nil }

        var offset = 12
        for _ in 0..<questions {
            guard skipName(data, &offset), offset + 4 <= data.count else { return nil }
            offset += 4
        }

        var fallback: Record?
        for _ in 0..<answers {
            guard skipName(data, &offset), offset + 10 <= data.count else { return nil }
            let type = readUInt16(data, offset) ?? 0
            let length = Int(readUInt16(data, offset + 8) ?? 0)
            offset += 10
            guard offset + length <= data.count else { return nil }
            if type == 0x0021,
               let parsed = parseNodeStatusBody(data, offset: offset, length: length) {
                let name = parsed.unique ?? parsed.any
                if let name {
                    let record = Record(name: name, mac: parsed.mac,
                                        vendor: parsed.mac.flatMap { OUIVendor.vendor(forMAC: $0) })
                    if parsed.unique != nil { return record }
                    if fallback == nil { fallback = record }
                }
            }
            offset += length
        }
        return fallback
    }

    private static func parseNodeStatusBody(_ data: [UInt8],
                                            offset: Int,
                                            length: Int) -> (unique: String?, any: String?, mac: String?)? {
        guard length >= 1, offset < data.count else { return nil }
        let end = min(offset + length, data.count)
        let count = Int(data[offset])
        var unique: String?
        var any: String?
        var serverFallback: String?
        for index in 0..<count {
            let base = offset + 1 + index * 18
            guard base + 18 <= end else { break }
            let nameFlags = readUInt16(data, base + 16) ?? 0
            let suffix = data[base + 15]
            guard let name = decodeName(Array(data[base..<(base + 15)])) else { continue }
            if suffix == 0x00 {
                if any == nil { any = name }
                if (nameFlags & 0x8000) == 0, unique == nil {
                    unique = name
                }
            } else if suffix == 0x20, serverFallback == nil {
                // 有些机器没有 0x00 工作站记录时，0x20 服务器服务名同样是电脑名。
                serverFallback = name
            }
        }
        if unique == nil { unique = serverFallback }
        if any == nil { any = serverFallback }
        let mac = parseMAC(data, offset: offset + 1 + count * 18, end: end)
        guard unique != nil || any != nil || mac != nil else { return nil }
        return (unique, any, mac)
    }

    /// NBSTAT 应答在名字列表后紧跟 6 字节网卡地址；全 0 / 广播地址视为无效。
    private static func parseMAC(_ data: [UInt8], offset: Int, end: Int) -> String? {
        guard offset >= 1, offset + 6 <= end else { return nil }
        let bytes = Array(data[offset..<(offset + 6)])
        if bytes.allSatisfy({ $0 == 0 }) { return nil }
        if bytes.allSatisfy({ $0 == 0xFF }) { return nil }
        return bytes.map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    private static func decodeName(_ bytes: [UInt8]) -> String? {
        var trimmed = bytes
        if let zero = trimmed.firstIndex(of: 0) {
            trimmed = Array(trimmed[..<zero])
        }
        while let last = trimmed.last, last == 0x20 {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty,
              let text = String(bytes: trimmed, encoding: .utf8) else { return nil }
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned != "*" else { return nil }
        guard !cleaned.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return cleaned
    }

    private static func skipName(_ data: [UInt8], _ offset: inout Int) -> Bool {
        var cursor = offset
        while cursor < data.count {
            let length = data[cursor]
            if length == 0 {
                offset = cursor + 1
                return true
            }
            if (length & 0xC0) == 0xC0 {
                guard cursor + 2 <= data.count else { return false }
                offset = cursor + 2
                return true
            }
            if (length & 0xC0) != 0 { return false }
            cursor += 1 + Int(length)
        }
        return false
    }

    private static func readUInt16(_ data: [UInt8], _ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        return (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    private static func ipv4String(from sender: sockaddr_in) -> String {
        let address = sender.sin_addr
        return String(cString: inet_ntoa(address))
    }
}

/// 反向 DNS：用 getnameinfo 查路由器的 PTR 记录，去掉 .local / .lan 等本地后缀展示。
enum ReverseDNS {

    /// 限流并发查询，返回 [IP: 清理后的主机名]。
    static func lookup(hosts: [String],
                       timeout: TimeInterval = 0.5,
                       concurrency: Int = 16,
                       isCancelled: @Sendable () -> Bool = { false }) async -> [String: String] {
        let unique = Array(Set(hosts)).filter { !$0.isEmpty }.sorted()
        guard !unique.isEmpty else { return [:] }
        var result: [String: String] = [:]

        await withTaskGroup(of: (String, String?).self) { group in
            var iterator = unique.makeIterator()
            let limit = min(max(concurrency, 1), unique.count)
            for _ in 0..<limit {
                guard let host = iterator.next() else { break }
                group.addTask {
                    (host, await lookupOne(host, timeout: timeout))
                }
            }
            while let (host, name) = await group.next() {
                if isCancelled() {
                    group.cancelAll()
                    break
                }
                if let name, !name.isEmpty {
                    result[host] = name
                }
                if let next = iterator.next() {
                    group.addTask {
                        (next, await lookupOne(next, timeout: timeout))
                    }
                }
            }
        }
        return result
    }

    /// getnameinfo 是阻塞系统调用，放到 GCD 线程上跑；超时后直接返回 nil，
    /// 慢调用回来时 continuation 已被门闩挡掉，不会拖住扫描收尾。
    private static func lookupOne(_ ip: String, timeout: TimeInterval) async -> String? {
        await withCheckedContinuation { continuation in
            let gate = OnceContinuation(continuation)
            DispatchQueue.global(qos: .utility).async {
                gate.resume(blockingLookup(ip))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(timeout, 0.05)) {
                gate.resume(nil)
            }
        }
    }

    private static func blockingLookup(_ ip: String) -> String? {
        var address = in_addr()
        guard ip.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return nil }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = address

        var host = [CChar](repeating: 0, count: 1025)
        let rc: Int32 = host.withUnsafeMutableBufferPointer { hostBuffer in
            withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    getnameinfo(sockPtr,
                                socklen_t(MemoryLayout<sockaddr_in>.size),
                                hostBuffer.baseAddress,
                                socklen_t(hostBuffer.count),
                                nil,
                                0,
                                Int32(NI_NAMEREQD))
                }
            }
        }
        guard rc == 0 else { return nil }
        let raw = String(cString: host)
        let cleaned = cleanHostName(raw, ip: ip)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// 去掉 .local / .lan / .home / .home.arpa 等本地后缀；像 IP 反解的
    /// "192-168-1-5" 这种名字不算有效主机名，直接丢弃。
    static func cleanHostName(_ raw: String, ip: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix(".") {
            text.removeLast()
        }
        guard !text.isEmpty else { return "" }

        var labels = text.split(separator: ".", omittingEmptySubsequences: true).map(String.init)
        let suffixes: Set<String> = [
            "local", "lan", "home", "localdomain", "internal", "intranet", "corp", "private", "router",
        ]
        var changed = true
        while changed, labels.count > 1 {
            changed = false
            let lower = labels.map { $0.lowercased() }
            if lower.count >= 2, lower[lower.count - 2] == "home", lower[lower.count - 1] == "arpa" {
                labels.removeLast(2)
                changed = true
            } else if let last = lower.last, suffixes.contains(last) {
                labels.removeLast()
                changed = true
            }
        }

        let name = labels.joined(separator: ".")
        guard !name.isEmpty else { return "" }
        if name.caseInsensitiveCompare(ip) == .orderedSame { return "" }
        if name.lowercased() == "localhost" { return "" }
        if name.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }) { return "" }
        guard !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return ""
        }
        return name
    }
}

/// 保证一次性的 CheckedContinuation 只 resume 一次（回调与超时竞争）。
private final class OnceContinuation: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String?, Never>?

    init(_ continuation: CheckedContinuation<String?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: String?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}
