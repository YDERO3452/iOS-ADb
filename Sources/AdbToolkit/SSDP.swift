import Foundation
import Darwin

// MARK: - 网络信息

struct NetInterface: Sendable {
    var name: String
    var ip: String
    var prefix: Int
    var mask: String
}

enum NetworkInfo {

    /// 取本机用于局域网的 IPv4 接口。优先 en0（Wi-Fi），跳过蜂窝、VPN、AWDL 这类接口。
    static func wifi() -> NetInterface? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(head) }

        let skipPrefixes = ["pdp_ip", "utun", "awdl", "llw", "ipsec", "tap", "tun", "anpi"]

        var best: (score: Int, iface: NetInterface)?
        var pointer: UnsafeMutablePointer<ifaddrs>? = first

        while let current = pointer {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            let name = String(cString: current.pointee.ifa_name)

            if isUp && !isLoopback,
               !skipPrefixes.contains(where: { name.hasPrefix($0) }),
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {

                let ip = ipString(from: addr)
                let mask = current.pointee.ifa_netmask.map { ipString(from: $0) } ?? "255.255.255.0"
                if !ip.isEmpty, !ip.hasPrefix("169.254"), ip != "0.0.0.0" {
                    let iface = NetInterface(name: name, ip: ip, prefix: prefixLength(mask: mask), mask: mask)
                    let score = name == "en0" ? 0 : (name == "en1" ? 1 : 2)
                    if best == nil || score < best!.score {
                        best = (score, iface)
                    }
                }
            }
            pointer = current.pointee.ifa_next
        }
        return best?.iface
    }

    private static func ipString(from addr: UnsafeMutablePointer<sockaddr>) -> String {
        var copy = addr.pointee
        return withUnsafePointer(to: &copy) { ptr in
            ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { sinPtr in
                String(cString: inet_ntoa(sinPtr.pointee.sin_addr))
            }
        }
    }

    private static func prefixLength(mask: String) -> Int {
        let parts = mask.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4 else { return 24 }
        var bits = 0
        for part in parts {
            var value = part
            while value > 0 {
                bits += Int(value & 1)
                value >>= 1
            }
        }
        return bits
    }

    /// 枚举网段内的主机地址。网段过大时先扫本机所在 /24，再按步长采样，避免一次发几千个包。
    static func hosts(for iface: NetInterface, cap: Int = 640) -> [String] {
        let octets = iface.ip.split(separator: ".").compactMap { UInt32($0) }
        guard octets.count == 4 else { return [] }

        let prefix = min(max(iface.prefix, 8), 30)
        let hostBits = 32 - prefix
        let hostCount = 1 << hostBits
        let mask: UInt32 = ~((1 << UInt32(hostBits)) - 1)
        let ipValue = (octets[0] << 24) | (octets[1] << 16) | (octets[2] << 8) | octets[3]
        let network = ipValue & mask

        func string(_ value: UInt32) -> String {
            "\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
        }

        if hostCount <= UInt32(cap) + 2 {
            var result: [String] = []
            result.reserveCapacity(hostCount)
            for offset in 1..<hostCount {
                let value = network + UInt32(offset)
                if value == ipValue { continue }
                result.append(string(value))
            }
            return result
        }

        // 大网段：本机 /24 全扫，其余按步长采样
        var result: [String] = []
        let ownBase = ipValue & 0xFFFFFF00
        for offset in 1...254 {
            let value = ownBase + UInt32(offset)
            if value == ipValue { continue }
            result.append(string(value))
        }
        let remaining = cap - result.count
        let stride = max(1, (hostCount - 1) / max(remaining, 1))
        var cursor: UInt32 = 1
        while result.count < cap && cursor < UInt32(hostCount) {
            let value = network + cursor
            if value != ipValue && (value & 0xFFFFFF00) != ownBase {
                result.append(string(value))
            }
            cursor += UInt32(max(stride, 1))
        }
        return result
    }
}

// MARK: - SSDP

struct SSDPHit: Sendable {
    var location: String
    var usn: String
    var server: String
    /// false 表示这条是端口探测推出来的，没收到过 SSDP 应答
    var fromSSDP: Bool = true
    /// CACHE-CONTROL: max-age，秒；缺省按 1800
    var maxAge: Int = 1800
    /// ssdp:byebye 下线通知
    var byebye: Bool = false
    /// 应答包的源 IPv4；组播/单播都可能出现 LOCATION 写主机名的情况
    var senderIP: String = ""
}

enum SSDP {

    static let multicastGroup = "239.255.255.250"

    /// 软件渲染器（乐播这类）不一定应答 MediaRenderer:1，ssdp:all 和 AVTransport:1
    /// 都要发；只搜一种会整台设备都看不到。
    static let searchTargets = [
        "ssdp:all",
        "upnp:rootdevice",
        "urn:schemas-upnp-org:device:MediaRenderer:1",
        "urn:schemas-upnp-org:service:AVTransport:1",
    ]

    struct Outcome: Sendable {
        var hits: [SSDPHit] = []
        var byebye: [String] = []
        var sent: Int = 0
        var failed: Int = 0
        var firstErrno: Int32 = 0
        var responses: Int = 0
    }

    /// MX 必须落在我们实际的收包窗口内：写 2 秒但只等 1.2 秒，慢一点的软件渲染器
    /// 会被自己过滤掉。1 秒既符合规范，也能赶在 socket 关闭前收完。
    static func searchMessage(host: String, st: String) -> String {
        "M-SEARCH * HTTP/1.1\r\nHOST: \(host):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(st)\r\nUSER-AGENT: iOS UPnP/1.1 AdbToolkit/1.0\r\n\r\n"
    }

    /// 对逐个 IP 发单播 M-SEARCH。用临时源端口（正常控制点行为），分多轮重发让 ARP 有时间解析。
    static func unicast(targets: [String],
                        timeout: TimeInterval,
                        resendAfter: TimeInterval?,
                        progress: (@Sendable (Int, Int) -> Void)? = nil,
                        onHit: (@Sendable (SSDPHit) -> Void)? = nil,
                        isCancelled: @Sendable () -> Bool = { false }) -> Outcome {

        var outcome = Outcome()
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else {
            outcome.firstErrno = errno
            return outcome
        }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var sendBuffer: Int32 = 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size))
        var recvBuffer: Int32 = 1024 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuffer, socklen_t(MemoryLayout<Int32>.size))

        // 随机临时端口，和普通控制点一致；不绑 1900，避免设备把包当成别人的广播
        var local = sockaddr_in()
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = 0
        local.sin_addr.s_addr = INADDR_ANY
        let bound: Int32 = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            outcome.firstErrno = errno
            return outcome
        }

        let start = Date()
        // 重发节奏由调用方决定：ARP 还没热的时候，早发的包会被系统直接丢弃
        let step = max(resendAfter ?? 0.35, 0.15)
        let rounds: [TimeInterval] = [0, step, step * 2].filter { $0 < timeout }
        var roundIndex = 0
        send(fd: fd, targets: targets, outcome: &outcome, progress: progress, reportProgress: true, isCancelled: isCancelled)

        var seen: Set<String> = []
        let deadline = start.addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline, !isCancelled() {
            let elapsed = Date().timeIntervalSince(start)
            if roundIndex + 1 < rounds.count, elapsed >= rounds[roundIndex + 1] {
                roundIndex += 1
                send(fd: fd, targets: targets, outcome: &outcome, progress: nil, reportProgress: false, isCancelled: isCancelled)
            }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 120)
            if ready <= 0 { continue }

            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received: Int = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &senderLength)
                }
            }
            guard received > 0 else { continue }
            outcome.responses += 1

            let text = String(decoding: buffer[0..<received], as: UTF8.self)
            guard var hit = parse(text) else { continue }
            hit.senderIP = ipv4String(from: sender)
            if hit.byebye {
                if !hit.usn.isEmpty { outcome.byebye.append(hit.usn) }
                continue
            }
            if seen.insert(hit.location.lowercased()).inserted {
                outcome.hits.append(hit)
                // 收到一台就立刻上报，界面不用等到整轮结束
                onHit?(hit)
            }
        }
        return outcome
    }

    private static func send(fd: Int32,
                             targets: [String],
                             outcome: inout Outcome,
                             progress: (@Sendable (Int, Int) -> Void)?,
                             reportProgress: Bool,
                             isCancelled: @Sendable () -> Bool = { false }) {
        for (index, target) in targets.enumerated() {
            if isCancelled() { return }
            // 每个地址发 5 条：四种 ST 各一份，再补一条 HOST 写组播地址的 ssdp:all
            var messages = searchTargets.map { searchMessage(host: target, st: $0) }
            messages.append(searchMessage(host: multicastGroup, st: "ssdp:all"))

            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(1900).bigEndian
            addr.sin_addr.s_addr = inet_addr(target)

            for message in messages {
                let result: Int = message.withCString { cString in
                    withUnsafePointer(to: &addr) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            sendto(fd, cString, strlen(cString), 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if result < 0 {
                    outcome.failed += 1
                    if outcome.firstErrno == 0 { outcome.firstErrno = errno }
                } else {
                    outcome.sent += 1
                }
                if outcome.sent % 24 == 0 { usleep(400) }
            }

            if reportProgress, (index + 1) % 16 == 0 || index + 1 == targets.count {
                progress?(index + 1, targets.count)
            }
        }
    }

    /// 标准 SSDP 组播发现：加入 239.255.255.250 组、绑 Wi-Fi 网卡发包、收应答与 NOTIFY。
    /// 返回 (结果, 发送errno, 加入组errno)。EPERM/EACCES 说明描述文件没有 multicast 权限。
    static func multicast(timeout: TimeInterval,
                          isCancelled: @Sendable () -> Bool = { false }) -> (Outcome, Int32, Int32) {
        var outcome = Outcome()
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return (outcome, errno, 0) }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var reusePort: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reusePort, socklen_t(MemoryLayout<Int32>.size))

        // 设备会把应答发回我们的源端口，绑定 1900 同时方便收 NOTIFY 广播
        var bound = false
        for port in [UInt16(1900), UInt16(0)] {
            var local = sockaddr_in()
            local.sin_family = sa_family_t(AF_INET)
            local.sin_port = port.bigEndian
            local.sin_addr.s_addr = INADDR_ANY
            let rc: Int32 = withUnsafePointer(to: &local) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 { bound = true; break }
        }
        guard bound else { return (outcome, errno, 0) }

        let wifiIP = NetworkInfo.wifi()?.ip
        let interfaceAddr: UInt32 = wifiIP.map { inet_addr($0) } ?? INADDR_ANY

        // 出接口绑到 Wi-Fi，防止包从蜂窝/别的接口出去。
        // Darwin 的 IP_MULTICAST_IF 要的是 struct in_addr；以前传 ip_mreq 时
        // 地址落在第二个字段，内核读到的接口地址是 0，绑定实际没生效。
        var ifAddr = in_addr()
        ifAddr.s_addr = interfaceAddr
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &ifAddr, socklen_t(MemoryLayout<in_addr>.size))

        var ttl: Int32 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<Int32>.size))
        var loop: UInt32 = 0
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt32>.size))
        var sendBuffer: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sendBuffer, socklen_t(MemoryLayout<Int32>.size))
        var recvBuffer: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuffer, socklen_t(MemoryLayout<Int32>.size))

        // 加入组播组收应答与 NOTIFY；没有授权时这一步会 EPERM
        var membership = ip_mreq()
        memset(&membership, 0, MemoryLayout<ip_mreq>.size)
        membership.imr_interface = ifAddr
        membership.imr_multiaddr.s_addr = inet_addr(multicastGroup)
        let joinErrno: Int32
        if setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 {
            joinErrno = 0
        } else {
            joinErrno = errno
        }

        let group = sockaddr_in()
        var sendErrno: Int32 = 0
        let sendOne: (String) -> Void = { st in
            var addr = group
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = UInt16(1900).bigEndian
            addr.sin_addr.s_addr = inet_addr(multicastGroup)
            let message = searchMessage(host: multicastGroup, st: st)
            let sent: Int = message.withCString { cString in
                withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        sendto(fd, cString, strlen(cString), 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent < 0 {
                if sendErrno == 0 { sendErrno = errno }
            } else {
                outcome.sent += 1
            }
        }

        for st in searchTargets {
            sendOne(st)
            usleep(120_000)
        }
        if sendErrno != 0 { outcome.firstErrno = sendErrno }

        var seen: Set<String> = []
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline, !isCancelled() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 150)
            if ready <= 0 { continue }

            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received: Int = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &senderLength)
                }
            }
            guard received > 0 else { continue }
            outcome.responses += 1
            let text = String(decoding: buffer[0..<received], as: UTF8.self)
            guard var hit = parse(text) else { continue }
            hit.senderIP = ipv4String(from: sender)
            if hit.byebye {
                if !hit.usn.isEmpty { outcome.byebye.append(hit.usn) }
                continue
            }
            if seen.insert(hit.location.lowercased()).inserted {
                outcome.hits.append(hit)
            }
        }
        return (outcome, sendErrno, joinErrno)
    }

    /// 广播探测，同样需要授权。
    static func broadcast(timeout: TimeInterval,
                          isCancelled: @Sendable () -> Bool = { false }) -> (Outcome, Int32) {
        var outcome = Outcome()
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return (outcome, errno) }
        defer { close(fd) }

        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        var ttl: Int32 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(1900).bigEndian
        addr.sin_addr.s_addr = inet_addr("255.255.255.255")

        var sendErrno: Int32 = 0
        for st in searchTargets {
            let message = searchMessage(host: "255.255.255.255", st: st)
            let sent: Int = message.withCString { cString in
                withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                        sendto(fd, cString, strlen(cString), 0, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent > 0 {
                outcome.sent += 1
            } else if sendErrno == 0 {
                sendErrno = errno
            }
            usleep(80_000)
        }
        guard outcome.sent > 0 else { return (outcome, sendErrno) }

        var seen: Set<String> = []
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline, !isCancelled() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 150)
            if ready <= 0 { continue }

            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received: Int = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &senderLength)
                }
            }
            guard received > 0 else { continue }
            outcome.responses += 1
            let text = String(decoding: buffer[0..<received], as: UTF8.self)
            guard var hit = parse(text) else { continue }
            hit.senderIP = ipv4String(from: sender)
            if hit.byebye {
                if !hit.usn.isEmpty { outcome.byebye.append(hit.usn) }
                continue
            }
            if seen.insert(hit.location.lowercased()).inserted {
                outcome.hits.append(hit)
            }
        }
        return (outcome, 0)
    }

    private static func ipv4String(from sender: sockaddr_in) -> String {
        let address = sender.sin_addr
        return String(cString: inet_ntoa(address))
    }

    private static func parse(_ text: String) -> SSDPHit? {
        let upper = text.prefix(24).uppercased()
        let body = text.uppercased()
        let isResponse = upper.hasPrefix("HTTP/1.1 200") || upper.hasPrefix("HTTP/1.0 200")
        let isAlive = upper.hasPrefix("NOTIFY * HTTP/1.1") && body.contains("SSDP:ALIVE")
        let isByeBye = upper.hasPrefix("NOTIFY * HTTP/1.1") && body.contains("SSDP:BYEBYE")
        guard isResponse || isAlive || isByeBye else { return nil }

        var headers: [String: String] = [:]
        for line in text.components(separatedBy: "\r\n").dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[line.startIndex..<colon].lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }
        let usn = headers["usn"] ?? ""

        if isByeBye {
            return SSDPHit(location: "", usn: usn, server: "", byebye: true)
        }

        guard let location = headers["location"], !location.isEmpty else { return nil }
        let maxAge = maxAge(from: headers["cache-control"] ?? "")
        return SSDPHit(location: location,
                       usn: usn,
                       server: headers["server"] ?? "",
                       maxAge: maxAge)
    }

    private static func maxAge(from cacheControl: String) -> Int {
        guard let range = cacheControl.range(of: #"max-age\s*=\s*(\d+)"#,
                                              options: [.regularExpression, .caseInsensitive]) else {
            return 1800
        }
        let match = String(cacheControl[range])
        let digits = match.filter(\.isNumber)
        return Int(digits) ?? 1800
    }
}
