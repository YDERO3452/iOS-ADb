import Darwin
import Foundation

// MARK: - SMB 网络邻居发现协议
//
// Windows「网络」里能看到带名字的电脑，实际是几套机制叠加：
// 1. WS-Discovery（Function Discovery，UDP 3702 组播 Probe / ProbeMatch）；
// 2. NetBIOS 名称服务（UDP 137 NBSTAT，广播/单播查工作站名）；
// 3. LLMNR（UDP 5355，局域网名字解析）；
// 4. Bonjour/mDNS（_smb._tcp / _workstation._tcp，系统 NetService 实现）；
// 5. 兜底：本机网段全扫 TCP 445 + 反向 DNS。
//
// 普通 iOS App 没有组播 entitlement 时，组播/广播发包可能被系统拒绝；
// 因此每个协议都尽量补单播路径，并且不依赖任何单一机制出结果。

/// 发现到的名字统一清洗：去实体、去空白/尾点、拒绝 IP/控制字符/无意义名。
enum SmbDiscoveredName {
    /// allowWhitespace 用于打印机名（例如 "HP LaserJet Pro"）；SMB 电脑名仍按原规则拒绝空格。
    static func clean(_ raw: String, allowWhitespace: Bool = false) -> String? {
        var text = raw
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&apos;", with: "'")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if allowWhitespace {
            text = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        guard !text.isEmpty, text.count <= 128 else { return nil }
        while text.hasSuffix(".") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        if text.lowercased().hasSuffix(".local") {
            text = String(text.dropLast(6))
        }
        guard !text.isEmpty, !isIPv4(text) else { return nil }
        let lower = text.lowercased()
        if lower == "localhost" || lower == "unknown" || lower == "*" { return nil }
        let hasWhitespace = text.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
        if text.contains(":") || (!allowWhitespace && hasWhitespace) {
            return nil
        }
        if text.allSatisfy({ $0.isNumber || $0 == "." || $0 == "-" }) {
            return nil
        }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return text
    }

    static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return false }
        return parts.allSatisfy { part in
            guard !part.isEmpty, part.allSatisfy({ $0.isNumber }),
                  let value = Int(part) else { return false }
            return (0...255).contains(value)
        }
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let ns = text as NSString
        guard let match = regex.firstMatch(
            in: text, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges > 1 else { return nil }
        return ns.substring(with: match.range(at: 1))
    }

    static func allMatches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return []
        }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
            ns.substring(with: $0.range)
        }
    }
}

// MARK: - WS-Discovery（UDP 3702）

struct WSDMatch: Sendable {
    var ip: String
    var xaddr: String?
    var name: String?
}

enum WSDiscovery {
    static let multicastGroup = "239.255.255.250"
    static let port: UInt16 = 3702
    static let deviceType = "wsdp:Device"
    /// WSD 打印机设备类型（Windows 打印设备发现）。
    static let printerType = "wprt:PrintDeviceType"

    struct DiscoveryResult: Sendable {
        var ips: Set<String> = []
        var names: [String: String] = [:]
    }

    static func probeMessage(types: String = deviceType) -> String {
        let uuid = UUID().uuidString.lowercased()
        return """
        <?xml version="1.0" encoding="utf-8"?>
        <soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope" xmlns:wsa="http://schemas.xmlsoap.org/ws/2004/08/addressing" xmlns:wsd="http://schemas.xmlsoap.org/ws/2005/04/discovery" xmlns:wsdp="http://schemas.xmlsoap.org/ws/2006/02/devprof" xmlns:wprt="http://schemas.microsoft.com/windows/2006/08/wdp/print">
        <soap:Header>
        <wsa:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</wsa:To>
        <wsa:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</wsa:Action>
        <wsa:MessageID>urn:uuid:\(uuid)</wsa:MessageID>
        </soap:Header>
        <soap:Body>
        <wsd:Probe><wsd:Types>\(types)</wsd:Types></wsd:Probe>
        </soap:Body>
        </soap:Envelope>
        """
    }

    /// 解析 ProbeMatch：XAddrs 里的 URL 主机名可当名字，提取失败则靠 NetBIOS/元数据兜底。
    static func parseResponse(_ data: [UInt8], senderIP: String) -> WSDMatch? {
        guard !data.isEmpty, let text = String(data: Data(data), encoding: .utf8) ?? String(data: Data(data), encoding: .isoLatin1) else {
            return nil
        }
        let lower = text.lowercased()
        guard lower.contains("probematch") else { return nil }
        let blocks = SmbDiscoveredName.allMatches(
            #"<(?:\w+:)?ProbeMatch\b[\s\S]*?</(?:\w+:)?ProbeMatch>"#, in: text)
        let blocksToScan = blocks.isEmpty ? [text] : blocks
        var xaddr: String?
        var name: String?
        var ip = senderIP
        for block in blocksToScan {
            if xaddr == nil,
               let raw = SmbDiscoveredName.firstMatch(
                   #"<(?:\w+:)?XAddrs[^>]*>([^<]+)</"#, in: block) {
                let urls = raw.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                for urlText in urls where urlText.lowercased().hasPrefix("http") {
                    guard let url = URL(string: urlText), let host = url.host, !host.isEmpty else {
                        continue
                    }
                    if xaddr == nil { xaddr = urlText }
                    if SmbDiscoveredName.isIPv4(host) {
                        if !senderIP.isEmpty { ip = senderIP } else { ip = host }
                    } else if let cleaned = SmbDiscoveredName.clean(host) {
                        if name == nil { name = cleaned }
                    }
                    break
                }
            }
        }
        guard !ip.isEmpty else { return nil }
        let host = xaddr.flatMap { URL(string: $0)?.host }
        if name == nil, let host, let cleaned = SmbDiscoveredName.clean(host) {
            name = cleaned
        }
        return WSDMatch(ip: ip, xaddr: xaddr, name: name)
    }

    /// 阻塞发送组播/广播/单播 Probe 并收 ProbeMatch，返回按 IP 去重的结果。
    /// hosts 非空时补发单播 Probe，组播无权限时仍有机会发现。
    static func probeSync(hosts: [String],
                          interfaceIP: String?,
                          broadcasts: [String] = [],
                          types: String = deviceType,
                          extraTypes: [String] = [],
                          timeout: TimeInterval,
                          isCancelled: @escaping @Sendable () -> Bool) -> [WSDMatch] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var broadcast: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))
        var recvBuffer: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuffer, socklen_t(MemoryLayout<Int32>.size))

        // 优先绑 3702：有些设备把 ProbeMatch 组播回 3702，绑定后单播/组播应答都能收到。
        var bound = false
        for localPort in [port, UInt16(0)] {
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            local.sin_port = localPort.bigEndian
            local.sin_addr.s_addr = INADDR_ANY
            let rc: Int32 = withUnsafePointer(to: &local) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 { bound = true; break }
        }
        guard bound else { return [] }

        var interfaceAddr = in_addr()
        if let interfaceIP, !interfaceIP.isEmpty {
            interfaceAddr.s_addr = inet_addr(interfaceIP)
            if interfaceAddr.s_addr != INADDR_ANY {
                setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &interfaceAddr,
                           socklen_t(MemoryLayout<in_addr>.size))
            }
        }
        var ttl: UInt8 = 2
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var loop: UInt8 = 0
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_LOOP, &loop, socklen_t(MemoryLayout<UInt8>.size))

        var membership = ip_mreq()
        memset(&membership, 0, MemoryLayout<ip_mreq>.size)
        membership.imr_multiaddr.s_addr = inet_addr(multicastGroup)
        membership.imr_interface = interfaceAddr
        _ = setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership,
                       socklen_t(MemoryLayout<ip_mreq>.size))

        let payloads = ([types] + extraTypes).map { Array(probeMessage(types: $0).utf8) }
        let sendTargets: [String] = {
            var targets = [multicastGroup, "255.255.255.255"]
            targets.append(contentsOf: broadcasts)
            targets.append(contentsOf: hosts)
            var seen = Set<String>()
            return targets.filter { seen.insert($0).inserted }
        }()

        func sendProbe(_ target: String) {
            var address = in_addr()
            guard target.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else { return }
            var destination = sockaddr_in()
            destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            destination.sin_family = sa_family_t(AF_INET)
            destination.sin_port = port.bigEndian
            destination.sin_addr = address
            for payload in payloads {
                _ = payload.withUnsafeBytes { raw in
                    withUnsafePointer(to: &destination) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            sendto(fd, raw.baseAddress, raw.count, 0, sockPtr,
                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }

        for target in sendTargets {
            if isCancelled() { return [] }
            sendProbe(target)
        }

        let start = Date()
        let deadline = start.addingTimeInterval(max(timeout, 0.2))
        let resendAt = start.addingTimeInterval(min(0.6, timeout * 0.4))
        var resent = false
        var matches: [String: WSDMatch] = [:]
        var buffer = [UInt8](repeating: 0, count: 8192)

        while Date() < deadline, !isCancelled() {
            if !resent, Date() >= resendAt {
                resent = true
                // 第二轮补发：TCP 445 扫描已把 ARP 表打热，单播探针这轮更容易送达。
                for target in sendTargets {
                    if isCancelled() { break }
                    sendProbe(target)
                }
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 100)
            if ready <= 0 { continue }

            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received: Int = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &senderLength)
                }
            }
            guard received > 0 else { continue }
            let senderIP = String(cString: inet_ntoa(sender.sin_addr))
            let data = Array(buffer[0..<min(received, buffer.count)])
            if var match = parseResponse(data, senderIP: senderIP) {
                if let existing = matches[match.ip] {
                    if match.xaddr == nil { match.xaddr = existing.xaddr }
                    if match.name == nil { match.name = existing.name }
                }
                matches[match.ip] = match
            }
        }
        return Array(matches.values)
    }

    /// 异步入口：先阻塞发 Probe，再对没有名字的 XAddr 拉一次设备元数据。
    static func discover(hosts: [String],
                         interfaceIP: String?,
                         broadcasts: [String] = [],
                         timeout: TimeInterval = 1.8,
                         isCancelled: @escaping @Sendable () -> Bool = { false }) async -> [String: String] {
        let result = await discoverResult(hosts: hosts, interfaceIP: interfaceIP,
                                          broadcasts: broadcasts, timeout: timeout,
                                          isCancelled: isCancelled)
        return result.names
    }

    /// 与 discover 共用 Probe/元数据机制，同时返回应答 IP 集合（WSD 打印机即使拿不到名字也要列出）。
    static func discoverResult(hosts: [String],
                               interfaceIP: String?,
                               broadcasts: [String] = [],
                               types: String = deviceType,
                               extraTypes: [String] = [],
                               preferPrinterName: Bool = false,
                               timeout: TimeInterval = 1.8,
                               isCancelled: @escaping @Sendable () -> Bool = { false }) async -> DiscoveryResult {
        let matches: [WSDMatch] = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let result = probeSync(hosts: hosts, interfaceIP: interfaceIP,
                                       broadcasts: broadcasts, types: types,
                                       extraTypes: extraTypes,
                                       timeout: timeout, isCancelled: isCancelled)
                continuation.resume(returning: result)
            }
        }
        var result = DiscoveryResult()
        for match in matches {
            guard !match.ip.isEmpty else { continue }
            result.ips.insert(match.ip)
            if let name = match.name,
               let cleaned = SmbDiscoveredName.clean(name, allowWhitespace: preferPrinterName) {
                result.names[match.ip] = cleaned
            }
        }
        // 打印机模式即使 XAddr 带了主机名，也再拉一次元数据拿 PrinterName 覆盖。
        let pending = matches.filter {
            $0.xaddr != nil && (result.names[$0.ip] == nil || preferPrinterName)
        }
        guard !pending.isEmpty, !isCancelled() else { return result }
        await withTaskGroup(of: (String, String?).self) { group in
            var iterator = pending.makeIterator()
            let limit = min(8, pending.count)
            for _ in 0..<limit {
                guard let match = iterator.next(), let xaddr = match.xaddr else { break }
                group.addTask {
                    (match.ip, await fetchFriendlyName(
                        xaddr: xaddr, preferPrinterName: preferPrinterName,
                        isCancelled: isCancelled))
                }
            }
            while let (ip, name) = await group.next() {
                if isCancelled() {
                    group.cancelAll()
                    break
                }
                if let name, result.names[ip] == nil || preferPrinterName {
                    result.names[ip] = name
                }
                if let next = iterator.next(), let xaddr = next.xaddr {
                    group.addTask {
                        (next.ip, await fetchFriendlyName(
                            xaddr: xaddr, preferPrinterName: preferPrinterName,
                            isCancelled: isCancelled))
                    }
                }
            }
        }
        return result
    }

    /// WS-Transfer Get 取设备元数据里的名字。打印机优先 PrinterName，电脑优先 ComputerName/FriendlyName。
    static func fetchFriendlyName(xaddr: String,
                                  preferPrinterName: Bool = false,
                                  isCancelled: @escaping @Sendable () -> Bool) async -> String? {
        guard !isCancelled(), let url = URL(string: xaddr), url.scheme?.lowercased() == "http" else {
            return nil
        }
        let to = xaddr
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        let messageID = UUID().uuidString.lowercased()
        let soap = """
        <?xml version="1.0" encoding="utf-8"?>
        <soap:Envelope xmlns:soap="http://www.w3.org/2003/05/soap-envelope" xmlns:wsa="http://schemas.xmlsoap.org/ws/2004/08/addressing">
        <soap:Header>
        <wsa:To>\(to)</wsa:To>
        <wsa:Action>http://schemas.xmlsoap.org/ws/2004/09/transfer/Get</wsa:Action>
        <wsa:MessageID>urn:uuid:\(messageID)</wsa:MessageID>
        </soap:Header>
        <soap:Body/>
        </soap:Envelope>
        """
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 1.0
        request.setValue("application/soap+xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(soap.utf8)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 1.0
        configuration.timeoutIntervalForResource = 1.2
        configuration.waitsForConnectivity = false
        configuration.allowsCellularAccess = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, response) = try? await session.data(for: request),
              !data.isEmpty, data.count < 512 * 1024 else { return nil }
        if let http = response as? HTTPURLResponse, http.statusCode >= 400 { return nil }
        let text = String(decoding: data, as: UTF8.self)
        let computer = SmbDiscoveredName.firstMatch(
            #"<(?:\w+:)?ComputerName[^>]*>([^<]+)</"#, in: text)
        let friendly = SmbDiscoveredName.firstMatch(
            #"<(?:\w+:)?FriendlyName[^>]*>([^<]+)</"#, in: text)
        let printer = SmbDiscoveredName.firstMatch(
            #"<(?:\w+:)?PrinterName[^>]*>([^<]+)</"#, in: text)
        let device = SmbDiscoveredName.firstMatch(
            #"<(?:\w+:)?DeviceName[^>]*>([^<]+)</"#, in: text)
        let candidates = preferPrinterName
            ? [printer, friendly, device, computer]
            : [computer, friendly, printer, device]
        for raw in candidates {
            if let raw,
               let cleaned = SmbDiscoveredName.clean(raw, allowWhitespace: preferPrinterName) {
                return cleaned
            }
        }
        return nil
    }
}

// MARK: - LLMNR（UDP 5355）

enum LLMNR {
    static let multicastGroup = "224.0.0.252"
    static let port: UInt16 = 5355

    static func queryPacket(name: String, id: UInt16) -> [UInt8] {
        var packet: [UInt8] = [
            UInt8(id >> 8), UInt8(id & 0xFF),
            0x00, 0x00, // 标准查询
            0x00, 0x01, // QDCOUNT
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ]
        for label in name.split(separator: ".", omittingEmptySubsequences: true) {
            let bytes = Array(label.utf8.prefix(63))
            guard !bytes.isEmpty else { continue }
            packet.append(UInt8(bytes.count))
            packet.append(contentsOf: bytes)
        }
        packet.append(0)
        packet.append(contentsOf: [0x00, 0x01]) // QTYPE A
        packet.append(contentsOf: [0x00, 0x01]) // QCLASS IN
        return packet
    }

    static func readUInt16(_ data: [UInt8], _ offset: Int) -> UInt16? {
        guard offset >= 0, offset + 2 <= data.count else { return nil }
        return (UInt16(data[offset]) << 8) | UInt16(data[offset + 1])
    }

    /// 解析 DNS 名字（支持压缩指针），更新 offset 指向名字之后。
    static func readName(_ data: [UInt8], _ offset: inout Int) -> String? {
        var labels: [String] = []
        var cursor = offset
        var jumped = false
        var hops = 0
        while cursor < data.count {
            let length = Int(data[cursor])
            if length == 0 {
                cursor += 1
                break
            }
            if (length & 0xC0) == 0xC0 {
                guard cursor + 1 < data.count else { return nil }
                let pointer = ((length & 0x3F) << 8) | Int(data[cursor + 1])
                if !jumped { offset = cursor + 2; jumped = true }
                guard pointer < data.count, hops < 16 else { return nil }
                cursor = pointer
                hops += 1
                continue
            }
            if (length & 0xC0) != 0 { return nil }
            let start = cursor + 1
            let stop = start + length
            guard stop <= data.count else { return nil }
            labels.append(String(decoding: data[start..<stop], as: UTF8.self))
            cursor = stop
        }
        if !jumped { offset = cursor }
        let name = labels.joined(separator: ".")
        return name.isEmpty ? nil : name
    }

    /// 返回报文里所有 A 记录（名字, IPv4）。
    static func parseAnswers(_ data: [UInt8], requireResponse: Bool) -> [(name: String, ip: String)] {
        guard data.count >= 12 else { return [] }
        let flags = readUInt16(data, 2) ?? 0
        if requireResponse, (flags & 0x8000) == 0 { return [] }
        let questions = Int(readUInt16(data, 4) ?? 0)
        let answers = Int(readUInt16(data, 6) ?? 0)
        guard answers > 0 else { return [] }
        var offset = 12
        for _ in 0..<questions {
            guard readName(data, &offset) != nil, offset + 4 <= data.count else { return [] }
            offset += 4
        }
        var result: [(String, String)] = []
        for _ in 0..<answers {
            guard let name = readName(data, &offset), offset + 10 <= data.count else { break }
            let type = readUInt16(data, offset) ?? 0
            let klass = readUInt16(data, offset + 2) ?? 0
            let length = Int(readUInt16(data, offset + 8) ?? 0)
            offset += 10
            guard offset + length <= data.count else { break }
            if type == 1, (klass & 0x7FFF) == 1, length == 4 {
                let ip = "\(data[offset]).\(data[offset + 1]).\(data[offset + 2]).\(data[offset + 3])"
                if let cleaned = SmbDiscoveredName.clean(name) {
                    result.append((cleaned, ip))
                }
            }
            offset += length
        }
        return result
    }

    /// 被动监听局域网里的 LLMNR 应答，收集 [IP: 名字]；没有组播权限时返回空。
    static func listen(interfaceIP: String?,
                       timeout: TimeInterval,
                       isCancelled: @escaping @Sendable () -> Bool) -> [String: String] {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [:] }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var recvBuffer: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuffer, socklen_t(MemoryLayout<Int32>.size))

        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = port.bigEndian
        local.sin_addr.s_addr = INADDR_ANY
        let bound: Int32 = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { return [:] }

        var interfaceAddr = in_addr()
        if let interfaceIP, !interfaceIP.isEmpty {
            interfaceAddr.s_addr = inet_addr(interfaceIP)
            if interfaceAddr.s_addr != INADDR_ANY {
                setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &interfaceAddr,
                           socklen_t(MemoryLayout<in_addr>.size))
            }
        }
        var membership = ip_mreq()
        memset(&membership, 0, MemoryLayout<ip_mreq>.size)
        membership.imr_multiaddr.s_addr = inet_addr(multicastGroup)
        membership.imr_interface = interfaceAddr
        _ = setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership,
                       socklen_t(MemoryLayout<ip_mreq>.size))

        var names: [String: String] = [:]
        let deadline = Date().addingTimeInterval(max(timeout, 0.2))
        var buffer = [UInt8](repeating: 0, count: 4096)
        while Date() < deadline, !isCancelled() {
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 100)
            if ready <= 0 { continue }
            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received: Int = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &senderLength)
                }
            }
            guard received > 0 else { continue }
            let senderIP = String(cString: inet_ntoa(sender.sin_addr))
            let data = Array(buffer[0..<min(received, buffer.count)])
            for answer in parseAnswers(data, requireResponse: true) {
                if !answer.ip.isEmpty {
                    names[answer.ip] = answer.name
                } else if !senderIP.isEmpty {
                    names[senderIP] = answer.name
                }
            }
        }
        return names
    }

    static func listenAsync(interfaceIP: String?,
                            timeout: TimeInterval = 1.6,
                            isCancelled: @escaping @Sendable () -> Bool = { false }) async -> [String: String] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let names = listen(interfaceIP: interfaceIP, timeout: timeout,
                                   isCancelled: isCancelled)
                continuation.resume(returning: names)
            }
        }
    }

    /// 主动用 LLMNR 把单标签主机名解析成 IPv4；组播无权限时向候选主机补 TCP 单播查询
    /// （RFC 4795 §2.4：单播 LLMNR 查询必须走 TCP，UDP 单播会被应答方丢弃）。
    static func resolve(name: String,
                        interfaceIP: String?,
                        timeout: TimeInterval = 0.9,
                        isCancelled: @escaping @Sendable () -> Bool = { false }) -> String? {
        let queryName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !queryName.isEmpty else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var broadcast: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &broadcast, socklen_t(MemoryLayout<Int32>.size))
        var recvBuffer: Int32 = 128 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuffer, socklen_t(MemoryLayout<Int32>.size))

        // 绑 5355：标准 LLMNR 响应可能单播回源端口或组播回 5355，绑定后两种都能收到。
        var bound = false
        for localPort in [port, UInt16(0)] {
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            local.sin_port = localPort.bigEndian
            local.sin_addr.s_addr = INADDR_ANY
            let rc: Int32 = withUnsafePointer(to: &local) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 { bound = true; break }
        }
        guard bound else { return nil }

        var interfaceAddr = in_addr()
        if let interfaceIP, !interfaceIP.isEmpty {
            interfaceAddr.s_addr = inet_addr(interfaceIP)
            if interfaceAddr.s_addr != INADDR_ANY {
                setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &interfaceAddr,
                           socklen_t(MemoryLayout<in_addr>.size))
            }
        }
        var ttl: UInt8 = 1
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var membership = ip_mreq()
        memset(&membership, 0, MemoryLayout<ip_mreq>.size)
        membership.imr_multiaddr.s_addr = inet_addr(multicastGroup)
        membership.imr_interface = interfaceAddr
        _ = setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &membership,
                       socklen_t(MemoryLayout<ip_mreq>.size))

        let id = UInt16.random(in: 1...65535)
        let packet = queryPacket(name: queryName, id: id)
        let targets = [multicastGroup, "255.255.255.255"]
        func sendQuery() {
            for target in targets {
                var address = in_addr()
                guard target.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
                    continue
                }
                var destination = sockaddr_in()
                destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                destination.sin_family = sa_family_t(AF_INET)
                destination.sin_port = port.bigEndian
                destination.sin_addr = address
                _ = packet.withUnsafeBytes { raw in
                    withUnsafePointer(to: &destination) { ptr in
                        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                            sendto(fd, raw.baseAddress, raw.count, 0, sockPtr,
                                   socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
            }
        }

        let start = Date()
        let deadline = start.addingTimeInterval(max(timeout, 0.2))
        sendQuery()
        let resendAt = start.addingTimeInterval(min(0.4, timeout * 0.35))
        var resent = false
        let wanted = queryName.lowercased()
        var buffer = [UInt8](repeating: 0, count: 4096)

        while Date() < deadline, !isCancelled() {
            if !resent, Date() >= resendAt {
                resent = true
                sendQuery()
            }
            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&pfd, 1, 80)
            if ready <= 0 { continue }
            var sender = sockaddr_in()
            var senderLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            let received: Int = withUnsafeMutablePointer(to: &sender) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    recvfrom(fd, &buffer, buffer.count, 0, sockPtr, &senderLength)
                }
            }
            guard received > 0 else { continue }
            let data = Array(buffer[0..<min(received, buffer.count)])
            guard data.count >= 2 else { continue }
            let replyID = (UInt16(data[0]) << 8) | UInt16(data[1])
            guard replyID == id else { continue }
            for answer in parseAnswers(data, requireResponse: true) {
                if answer.name.lowercased() == wanted || wanted.hasSuffix("." + answer.name.lowercased()) {
                    return answer.ip
                }
            }
            // 名字匹配不上但报文是我们这次查询的应答时，也接受第一条 A 记录。
            if let first = parseAnswers(data, requireResponse: true).first {
                return first.ip
            }
        }
        return nil
    }

    /// DNS 名字编码（用于 PTR 反向查询与 TCP 单播 A 查询）。
    private static func encodeName(_ name: String) -> [UInt8] {
        var bytes: [UInt8] = []
        for label in name.split(separator: ".", omittingEmptySubsequences: true) {
            let part = Array(label.utf8.prefix(63))
            guard !part.isEmpty else { continue }
            bytes.append(UInt8(part.count))
            bytes.append(contentsOf: part)
        }
        bytes.append(0)
        return bytes
    }

    /// PTR 查询 `d.c.b.a.in-addr.arpa`，RFC 4795 §2.3 的应答方会合成该记录。
    static func reversePTRQuery(ip: String, id: UInt16) -> [UInt8]? {
        let parts = ip.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        for part in parts {
            guard UInt8(part) != nil else { return nil }
        }
        var packet: [UInt8] = [
            UInt8(id >> 8), UInt8(id & 0xFF),
            0x00, 0x00,
            0x00, 0x01,
            0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        ]
        let reversedLabels = parts.reversed().map { String($0) }
        let name = reversedLabels.joined(separator: ".") + ".in-addr.arpa"
        packet.append(contentsOf: encodeName(name))
        packet.append(contentsOf: [0x00, 0x0C]) // QTYPE PTR
        packet.append(contentsOf: [0x00, 0x01]) // QCLASS IN
        return packet
    }

    /// 解析 PTR 应答里的主机名。
    static func parsePTRAnswers(_ data: [UInt8], id: UInt16? = nil) -> [String] {
        guard data.count >= 12 else { return [] }
        if let id, readUInt16(data, 0) != id { return [] }
        let flags = readUInt16(data, 2) ?? 0
        guard (flags & 0x8000) != 0 else { return [] }
        guard (flags & 0x000F) == 0 else { return [] }
        let questions = Int(readUInt16(data, 4) ?? 0)
        let answers = Int(readUInt16(data, 6) ?? 0)
        guard answers > 0 else { return [] }
        var offset = 12
        for _ in 0..<questions {
            guard readName(data, &offset) != nil, offset + 4 <= data.count else { return [] }
            offset += 4
        }
        var names: [String] = []
        for _ in 0..<answers {
            guard readName(data, &offset) != nil, offset + 10 <= data.count else { break }
            let type = readUInt16(data, offset) ?? 0
            let klass = readUInt16(data, offset + 2) ?? 0
            let length = Int(readUInt16(data, offset + 8) ?? 0)
            offset += 10
            guard offset + length <= data.count else { break }
            if type == 12, (klass & 0x7FFF) == 1 {
                var cursor = offset
                if let raw = readName(data, &cursor),
                   let cleaned = SmbDiscoveredName.clean(raw) {
                    names.append(cleaned)
                }
            }
            offset += length
        }
        return names
    }

    /// RFC 4795 §2.4：单播 LLMNR 查询走 TCP 5355，报文前加 2 字节长度前缀。
    private static func tcpExchange(host: String,
                                    packet: [UInt8],
                                    timeout: TimeInterval,
                                    isCancelled: @escaping @Sendable () -> Bool) -> [UInt8]? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe,
                   socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK) }

        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = port.bigEndian
        var address = in_addr()
        guard host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
            return nil
        }
        destination.sin_addr = address
        let deadline = Date().addingTimeInterval(max(timeout, 0.05))
        let rc: Int32 = withUnsafePointer(to: &destination) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc != 0 {
            guard errno == EINPROGRESS else { return nil }
            guard waitFD(fd, events: Int16(POLLOUT), deadline: deadline,
                         isCancelled: isCancelled) else { return nil }
            var soError: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &soError, &length) == 0,
                  soError == 0 else { return nil }
        }

        let framed = [UInt8(packet.count >> 8), UInt8(packet.count & 0xFF)] + packet
        var sent = 0
        while sent < framed.count {
            if isCancelled() || Date() >= deadline { return nil }
            let count = framed.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return send(fd, base.advanced(by: sent), framed.count - sent, 0)
            }
            if count > 0 {
                sent += count
            } else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                guard waitFD(fd, events: Int16(POLLOUT), deadline: deadline,
                             isCancelled: isCancelled) else { return nil }
            } else if count < 0, errno == EINTR {
                continue
            } else {
                return nil
            }
        }

        guard let header = readExactly(fd, count: 2, deadline: deadline,
                                       isCancelled: isCancelled) else { return nil }
        let bodyLength = (Int(header[0]) << 8) | Int(header[1])
        guard bodyLength > 0, bodyLength <= 4096 else { return nil }
        return readExactly(fd, count: bodyLength, deadline: deadline,
                           isCancelled: isCancelled)
    }

    private static func readExactly(_ fd: Int32,
                                    count: Int,
                                    deadline: Date,
                                    isCancelled: @escaping @Sendable () -> Bool) -> [UInt8]? {
        var result = [UInt8]()
        result.reserveCapacity(count)
        var buffer = [UInt8](repeating: 0, count: min(max(count, 1), 4096))
        while result.count < count {
            if isCancelled() || Date() >= deadline { return nil }
            let wanted = min(buffer.count, count - result.count)
            let received = recv(fd, &buffer, wanted, 0)
            if received > 0 {
                result.append(contentsOf: buffer[0..<received])
            } else if received < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                guard waitFD(fd, events: Int16(POLLIN), deadline: deadline,
                             isCancelled: isCancelled) else { return nil }
            } else if received < 0, errno == EINTR {
                continue
            } else {
                return nil
            }
        }
        return result
    }

    private static func waitFD(_ fd: Int32,
                               events: Int16,
                               deadline: Date,
                               isCancelled: @escaping @Sendable () -> Bool) -> Bool {
        while !isCancelled() {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            var pfd = pollfd(fd: fd, events: events, revents: 0)
            let timeout = Int32(min(max(remaining * 1000, 1), 100))
            let ready = poll(&pfd, 1, timeout)
            if ready > 0 { return true }
            if ready < 0, errno != EINTR { return false }
        }
        return false
    }

    /// 单播 PTR 查询一个主机，返回清理后的主机名。
    static func reverseLookupOne(host: String,
                                 timeout: TimeInterval,
                                 isCancelled: @escaping @Sendable () -> Bool) -> String? {
        let id = UInt16.random(in: 1...65535)
        guard let packet = reversePTRQuery(ip: host, id: id) else { return nil }
        guard let response = tcpExchange(host: host, packet: packet, timeout: timeout,
                                         isCancelled: isCancelled) else { return nil }
        return parsePTRAnswers(response, id: id).first
    }

    private static func reverseLookupAsync(host: String,
                                           timeout: TimeInterval,
                                           isCancelled: @escaping @Sendable () -> Bool) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: reverseLookupOne(
                    host: host, timeout: timeout, isCancelled: isCancelled))
            }
        }
    }

    /// 并发对网段内主机做 LLMNR TCP 单播 PTR 反向查询，返回 [IP: 主机名]。
    /// iOS 没有 multicast entitlement 时，这条路径不依赖组播。
    static func reverseLookup(hosts: [String],
                              timeout: TimeInterval = 0.7,
                              concurrency: Int = 64,
                              isCancelled: @escaping @Sendable () -> Bool = { false }) async -> [String: String] {
        let unique = Array(Set(hosts)).filter { !$0.isEmpty }.sorted()
        guard !unique.isEmpty else { return [:] }
        var result: [String: String] = [:]
        await withTaskGroup(of: (String, String?).self) { group in
            var iterator = unique.makeIterator()
            let limit = min(max(concurrency, 1), unique.count)
            for _ in 0..<limit {
                guard let host = iterator.next() else { break }
                group.addTask {
                    (host, await reverseLookupAsync(host: host, timeout: timeout,
                                                    isCancelled: isCancelled))
                }
            }
            while let (host, name) = await group.next() {
                if isCancelled() {
                    group.cancelAll()
                    break
                }
                if let name, !name.isEmpty { result[host] = name }
                if let next = iterator.next() {
                    group.addTask {
                        (next, await reverseLookupAsync(host: next, timeout: timeout,
                                                        isCancelled: isCancelled))
                    }
                }
            }
        }
        return result
    }

    private static func unicastResolveOne(name: String,
                                          host: String,
                                          timeout: TimeInterval,
                                          isCancelled: @escaping @Sendable () -> Bool) -> String? {
        let id = UInt16.random(in: 1...65535)
        let packet = queryPacket(name: name, id: id)
        guard let response = tcpExchange(host: host, packet: packet, timeout: timeout,
                                         isCancelled: isCancelled) else { return nil }
        let wanted = name.lowercased()
        let answers = parseAnswers(response, requireResponse: true)
        if let exact = answers.first(where: {
            $0.name.lowercased() == wanted || wanted.hasSuffix("." + $0.name.lowercased())
        }) {
            return exact.ip
        }
        return answers.first?.ip
    }

    private static func unicastResolveAsync(name: String,
                                            targets: [String],
                                            timeout: TimeInterval,
                                            isCancelled: @escaping @Sendable () -> Bool) async -> String? {
        let unique = Array(Set(targets)).filter { !$0.isEmpty }.sorted()
        guard !unique.isEmpty else { return nil }
        let perHost = max(0.15, min(timeout, 0.6))
        return await withTaskGroup(of: String?.self) { group in
            var iterator = unique.makeIterator()
            let limit = min(16, unique.count)
            for _ in 0..<limit {
                guard let host = iterator.next() else { break }
                group.addTask {
                    await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                        DispatchQueue.global(qos: .userInitiated).async {
                            continuation.resume(returning: unicastResolveOne(
                                name: name, host: host, timeout: perHost,
                                isCancelled: isCancelled))
                        }
                    }
                }
            }
            while let ip = await group.next() {
                if isCancelled() {
                    group.cancelAll()
                    break
                }
                if let ip, !ip.isEmpty {
                    group.cancelAll()
                    return ip
                }
                if let host = iterator.next() {
                    group.addTask {
                        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                            DispatchQueue.global(qos: .userInitiated).async {
                                continuation.resume(returning: unicastResolveOne(
                                    name: name, host: host, timeout: perHost,
                                    isCancelled: isCancelled))
                            }
                        }
                    }
                }
            }
            return nil
        }
    }

    static func resolveAsync(name: String,
                             interfaceIP: String?,
                             unicastTargets: [String] = [],
                             timeout: TimeInterval = 0.9,
                             isCancelled: @escaping @Sendable () -> Bool = { false }) async -> String? {
        let uniqueTargets = Array(Set(unicastTargets)).filter { !$0.isEmpty }
        let multicastResult = Task<String?, Never> {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let ip = resolve(name: name, interfaceIP: interfaceIP,
                                     timeout: timeout, isCancelled: isCancelled)
                    continuation.resume(returning: ip)
                }
            }
        }
        if uniqueTargets.isEmpty {
            return await multicastResult.value
        }
        let unicastResult = Task<String?, Never> {
            await unicastResolveAsync(name: name, targets: uniqueTargets,
                                      timeout: timeout, isCancelled: isCancelled)
        }
        let tcp = await unicastResult.value
        let multicast = await multicastResult.value
        return tcp ?? multicast
    }
}
