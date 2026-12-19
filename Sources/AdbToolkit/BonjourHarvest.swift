import Foundation

struct BonjourSeeds: Sendable {
    var ips: [String] = []
    var denied: Bool = false
    var serviceCount: Int = 0
}

/// 一条解析中的 Bonjour 服务：保留类型、名称、端口、解析出的 IPv4 与 TXT 键值。
/// 局域网扫描页按 IP 归并主机时需要这些信息；投屏发现只用 ips。
struct BonjourServiceRecord: Sendable, Hashable {
    var name: String
    var type: String
    var port: Int
    var addresses: [String]
    /// DNS-SD TXT 记录解析出的 key=value（key 统一小写）。
    var txt: [String: String] = [:]
}

/// DNS-SD TXT 记录（RFC 6763 §6）：长度前缀字符串，每项为 key=value。
enum BonjourTXT {
    static func parse(_ data: Data?) -> [String: String] {
        guard let data, !data.isEmpty else { return [:] }
        let bytes = [UInt8](data)
        var result: [String: String] = [:]
        var index = 0
        while index < bytes.count {
            let length = Int(bytes[index])
            index += 1
            guard length > 0 else { continue }
            guard index + length <= bytes.count else { break }
            let chunk = Array(bytes[index..<(index + length)])
            index += length
            let text = String(bytes: chunk, encoding: .utf8)
                ?? String(bytes: chunk, encoding: .isoLatin1) ?? ""
            guard let eq = text.firstIndex(of: "=") else { continue }
            let key = text[..<eq]
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let value = text[text.index(after: eq)...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !value.isEmpty else { continue }
            result[key] = value
        }
        return result
    }

    /// 设备型号 / 产品名：model（_device-info/AirPlay）、product（AirPlay）、
    /// usb_MDL（IPP）、ty（打印机/通用设备类型）按优先级取第一个可用值。
    static func model(from txt: [String: String]) -> String? {
        for key in ["model", "product", "usb_mdl", "usb_mfg", "ty"] {
            if let raw = txt[key], let clean = cleanValue(raw) {
                return clean
            }
        }
        return nil
    }

    /// TXT 里的设备类型提示（ty），用于补充 Bonjour 类型无法表达的细分类型。
    static func typeHint(from txt: [String: String]) -> String? {
        cleanValue(txt["ty"])
    }

    /// 供界面展示的补充信息：TXT 能补充主机型号 / 打印机产品 / 页面描述语言。
    static func summary(from txt: [String: String]) -> [String] {
        guard !txt.isEmpty else { return [] }
        var parts: [String] = []
        let ty = typeHint(from: txt)
        if let ty { parts.append("类型 \(ty)") }
        if let model = model(from: txt), model != ty {
            parts.append("型号 \(model)")
        }
        if let pdl = cleanValue(txt["pdl"]) {
            parts.append("PDL \(pdl)")
        } else if let rp = cleanValue(txt["rp"]) {
            parts.append("队列 \(rp)")
        }
        return Array(parts.prefix(2))
    }

    /// TXT 中显式出现的打印机属性（IPP/LPD 的 pdl / rp，或 ty 里带 print）。
    static func impliesPrinter(_ txt: [String: String]) -> Bool {
        guard !txt.isEmpty else { return false }
        if txt["pdl"] != nil || txt["rp"] != nil { return true }
        let hints = [txt["ty"], txt["product"], txt["usb_mdl"]]
            .compactMap { $0?.lowercased() }
        return hints.contains { $0.contains("print") || $0.contains("printer") }
    }

    static func cleanValue(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var text = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        if text.hasPrefix("("), text.hasSuffix(")"), text.count > 2 {
            text = String(text.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !text.isEmpty, text.count <= 96 else { return nil }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return text
    }
}

struct BonjourScanResult: Sendable {
    var services: [BonjourServiceRecord] = []
    var denied: Bool = false
    var serviceCount: Int = 0

    var ips: [String] {
        Array(Set(services.flatMap(\.addresses))).sorted()
    }
}

/// 用 Bonjour 先把电视的 IP 捞出来，再交给 SSDP / 端口探测。
/// 浏览具体服务类型不需要 multicast 授权，AirPlay、Cast、DIAL 设备通常都会广播。
final class BonjourHarvest: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {

    /// 静态数组是跨调用共享的可变状态，统一用锁保护，
    /// 不依赖 harvest 的创建/结束回调恰好都落在主线程
    private static let activeLock = NSLock()
    private static var active: [BonjourHarvest] = []

    private static func retain(_ worker: BonjourHarvest) {
        activeLock.lock()
        active.append(worker)
        activeLock.unlock()
    }

    private static func release(_ worker: BonjourHarvest) {
        activeLock.lock()
        active.removeAll { $0 === worker }
        activeLock.unlock()
    }

    /// 投屏发现沿用的 13 种服务类型，保持原有行为
    static let legacyTypes = [
        "_airplay._tcp.",
        "_raop._tcp.",
        "_googlecast._tcp.",
        "_dial._tcp.",
        "_amzn-wplay._tcp.",
        "_spotify-connect._tcp.",
        "_viziocast._tcp.",
        "_upnp._tcp.",
        "_dlna._tcp.",
        "_media._tcp.",
        "_http._tcp.",
        "_mediarenderer._tcp.",
        "_avtransport._tcp.",
    ]

    /// 局域网扫描用的完整类型清单。
    /// 新增任何一项都必须同步根目录 Info.plist 的 NSBonjourServices，
    /// 否则 browse 会拿到 -65555 (NoAuth)。
    static let scanTypes = BonjourHarvest.legacyTypes + [
        "_smb._tcp.",
        "_workstation._tcp.",
        "_device-info._tcp.",
        "_ssh._tcp.",
        "_sftp-ssh._tcp.",
        "_vnc._tcp.",
        "_rfb._tcp.",
        "_rdp._tcp.",
        "_ipp._tcp.",
        "_ipps._tcp.",
        "_printer._tcp.",
        "_pdl-datastream._tcp.",
        "_scanner._tcp.",
        "_https._tcp.",
        "_adb._tcp.",
        "_adb-tls-connect._tcp.",
    ]

    private var browsers: [NetServiceBrowser] = []
    private var services: [NetService] = []
    private var records: [String: BonjourServiceRecord] = [:]
    private var completion: ((BonjourScanResult) -> Void)?
    private var finished = false
    private var denied = false
    private var serviceCount = 0
    private let types: [String]
    private let maxServices: Int

    init(types: [String], maxServices: Int) {
        self.types = types
        self.maxServices = maxServices
        super.init()
    }

    static func harvest(timeout: TimeInterval = 2.0) async -> BonjourSeeds {
        let result = await scan(timeout: timeout, types: legacyTypes, maxServices: 40)
        return BonjourSeeds(ips: result.ips, denied: result.denied,
                            serviceCount: result.serviceCount)
    }

    static func scan(timeout: TimeInterval = 3.0,
                     types: [String] = BonjourHarvest.scanTypes,
                     maxServices: Int = 120) async -> BonjourScanResult {
        await withCheckedContinuation { continuation in
            // NetServiceBrowser 依赖调用线程的 run loop，统一放到主线程创建
            DispatchQueue.main.async {
                let worker = BonjourHarvest(types: types, maxServices: maxServices)
                retain(worker)
                worker.start(timeout: timeout) { result in
                    release(worker)
                    continuation.resume(returning: result)
                }
            }
        }
    }

    private func start(timeout: TimeInterval, completion: @escaping (BonjourScanResult) -> Void) {
        self.completion = completion
        for type in types {
            let browser = NetServiceBrowser()
            browser.delegate = self
            browser.searchForServices(ofType: type, inDomain: "local.")
            browsers.append(browser)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            self?.finish()
        }
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        browsers.forEach { $0.stop() }
        browsers.removeAll()
        services.forEach { $0.stop() }
        services.removeAll()
        let sorted = records.values.sorted { lhs, rhs in
            if lhs.name != rhs.name {
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return lhs.type < rhs.type
        }
        completion?(BonjourScanResult(services: sorted,
                                      denied: denied,
                                      serviceCount: serviceCount))
        completion = nil
    }

    // MARK: - NetServiceBrowserDelegate

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        serviceCount += 1
        let key = Self.key(for: service)
        guard records[key] == nil else { return }
        guard services.count < maxServices else { return }
        service.delegate = self
        services.append(service)
        records[key] = BonjourServiceRecord(name: service.name,
                                            type: Self.normalizedType(service.type),
                                            port: service.port,
                                            addresses: [],
                                            txt: BonjourTXT.parse(service.txtRecordData()))
        service.resolve(withTimeout: 1.4)
    }

    /// -65570（kDNSServiceErr_PolicyDenied）说明本地网络权限被拒
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        if let code = errorDict[NetService.errorCode]?.intValue, code == -65570 {
            denied = true
        }
    }

    // MARK: - NetServiceDelegate

    func netServiceDidResolveAddress(_ sender: NetService) {
        let key = Self.key(for: sender)
        guard var record = records[key] else { return }
        if sender.port > 0 { record.port = sender.port }
        let ips = (sender.addresses ?? []).compactMap { Self.ipv4(from: $0) }
        if !ips.isEmpty {
            record.addresses = Array(Set(record.addresses + ips)).sorted()
        }
        let txt = BonjourTXT.parse(sender.txtRecordData())
        if !txt.isEmpty { record.txt = txt }
        records[key] = record
    }

    func netService(_ sender: NetService, didUpdateTXTRecord data: Data) {
        let key = Self.key(for: sender)
        guard var record = records[key] else { return }
        let txt = BonjourTXT.parse(data)
        guard record.txt != txt else { return }
        record.txt = txt
        records[key] = record
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        // 解析失败就跳过，单播与端口探测仍然覆盖
    }

    private static func key(for service: NetService) -> String {
        "\(normalizedType(service.type))|\(service.name.lowercased())|\(service.domain.lowercased())"
    }

    private static func normalizedType(_ raw: String) -> String {
        var value = raw.lowercased()
        while value.hasSuffix(".") {
            value.removeLast()
        }
        return value
    }

    static func ipv4(from data: Data) -> String? {
        data.withUnsafeBytes { raw -> String? in
            guard let base = raw.baseAddress else { return nil }
            let family = base.assumingMemoryBound(to: sockaddr.self).pointee.sa_family
            guard family == UInt8(AF_INET) else { return nil }
            let sin = base.assumingMemoryBound(to: sockaddr_in.self).pointee
            let address = sin.sin_addr
            return String(cString: inet_ntoa(address))
        }
    }
}
