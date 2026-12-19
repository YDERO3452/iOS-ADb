import Foundation

/// 局域网扫描的发现来源：Bonjour、SSDP/UPnP、WS-Discovery、LLMNR 反向查询、NetBIOS、子网 TCP 端口探测。
enum LANDiscoverySource: String, CaseIterable, Hashable, Sendable {
    case bonjour = "Bonjour"
    case ssdp = "SSDP"
    case wsd = "WSD"
    case llmnr = "LLMNR"
    case netbios = "NetBIOS"
    case port = "端口探测"

    var title: String { rawValue }
}

/// 主机名称来源，数值越小优先级越高；后到的高优先级来源可以覆盖低优先级推断，
/// 同级或更低优先级不会覆盖已有好名字。
enum LANNameSource: String, CaseIterable, Hashable, Sendable {
    case wsd = "WS-Discovery"
    case bonjour = "Bonjour"
    case ssdp = "SSDP"
    case netbios = "NetBIOS"
    case llmnr = "LLMNR"
    case dns = "DNS"
    case inferred = "推断"

    var title: String { rawValue }

    var priority: Int {
        switch self {
        case .wsd: return 0
        case .bonjour: return 1
        case .ssdp: return 2
        case .netbios: return 3
        case .llmnr: return 4
        case .dns: return 5
        case .inferred: return 6
        }
    }
}

enum LANServiceKind: String, CaseIterable, Hashable, Sendable {
    case smb, ssh, vnc, rdp, http, https, rtsp, ipp, adb, upnp, media, printer, other

    var title: String {
        switch self {
        case .smb: return "SMB 文件共享"
        case .ssh: return "SSH 终端"
        case .vnc: return "VNC 远程桌面"
        case .rdp: return "RDP 远程桌面"
        case .http: return "HTTP 服务"
        case .https: return "HTTPS 服务"
        case .rtsp: return "RTSP 视频流"
        case .ipp: return "网络打印机"
        case .adb: return "ADB 无线调试"
        case .upnp: return "UPnP / DLNA"
        case .media: return "媒体设备"
        case .printer: return "打印服务"
        case .other: return "Bonjour 服务"
        }
    }

    /// 主机卡片上的短标签
    var tag: String {
        switch self {
        case .smb: return "SMB"
        case .ssh: return "SSH"
        case .vnc: return "VNC"
        case .rdp: return "RDP"
        case .http: return "HTTP"
        case .https: return "HTTPS"
        case .rtsp: return "RTSP"
        case .ipp: return "IPP"
        case .adb: return "ADB"
        case .upnp: return "UPnP"
        case .media: return "媒体"
        case .printer: return "打印"
        case .other: return "服务"
        }
    }

    var symbol: String {
        switch self {
        case .smb: return "externaldrive.connected.to.line.below"
        case .ssh: return "terminal"
        case .vnc: return "display"
        case .rdp: return "desktopcomputer"
        case .http, .https: return "globe"
        case .rtsp: return "video"
        case .ipp, .printer: return "printer"
        case .adb: return "cable.connector"
        case .upnp: return "tv"
        case .media: return "airplayvideo"
        case .other: return "network"
        }
    }

    var defaultPort: UInt16? {
        switch self {
        case .smb: return 445
        case .ssh: return 22
        case .vnc: return 5900
        case .rdp: return 3389
        case .http: return 80
        case .https: return 443
        case .rtsp: return 554
        case .ipp: return 631
        case .adb: return 5555
        case .printer: return 9100
        case .upnp, .media, .other: return nil
        }
    }

    var isPortService: Bool {
        switch self {
        case .smb, .ssh, .vnc, .rdp, .http, .https, .rtsp, .ipp, .adb, .printer:
            return true
        case .upnp, .media, .other:
            return false
        }
    }

    /// SMB / SSH / 远程桌面 / RTSP 摄像头 / 打印机可以跳到对应功能页
    var isConnectable: Bool {
        switch self {
        case .smb, .ssh, .vnc, .rdp, .rtsp, .ipp, .printer: return true
        default: return false
        }
    }

    var isWeb: Bool { self == .http || self == .https }

    var sortOrder: Int {
        switch self {
        case .smb: return 0
        case .ssh: return 1
        case .vnc: return 2
        case .rdp: return 3
        case .http: return 4
        case .https: return 5
        case .rtsp: return 6
        case .ipp: return 7
        case .printer: return 8
        case .adb: return 9
        case .upnp: return 10
        case .media: return 11
        case .other: return 12
        }
    }

    static func kind(forPort port: UInt16) -> LANServiceKind? {
        switch port {
        case 445: return .smb
        case 22: return .ssh
        case 5900...5910: return .vnc
        case 3389: return .rdp
        case 443: return .https
        case 80, 5000, 8000, 8080: return .http
        case 554: return .rtsp
        case 88: return .rtsp // Foscam 常用 RTSP 端口
        case 631: return .ipp
        case 515, 9100: return .printer
        case 5555: return .adb
        default: return nil
        }
    }

    static func bonjourKind(forType type: String, txt: [String: String] = [:]) -> LANServiceKind {
        let normalized = normalizeBonjourType(type)
        let base: LANServiceKind
        switch normalized {
        case "_smb._tcp", "_workstation._tcp":
            base = .smb
        case "_ssh._tcp", "_sftp-ssh._tcp":
            base = .ssh
        case "_vnc._tcp", "_rfb._tcp":
            base = .vnc
        case "_rdp._tcp":
            base = .rdp
        case "_http._tcp":
            base = .http
        case "_https._tcp":
            base = .https
        case "_ipp._tcp", "_ipps._tcp":
            base = .ipp
        case "_printer._tcp", "_pdl-datastream._tcp", "_scanner._tcp":
            base = .printer
        case "_adb._tcp", "_adb-tls-connect._tcp":
            base = .adb
        case "_airplay._tcp", "_raop._tcp", "_googlecast._tcp",
             "_spotify-connect._tcp", "_dial._tcp", "_amzn-wplay._tcp", "_viziocast._tcp":
            base = .media
        case "_upnp._tcp", "_dlna._tcp", "_media._tcp",
             "_mediarenderer._tcp", "_avtransport._tcp":
            base = .upnp
        default:
            base = .other
        }
        // 未知/通用 Bonjour 类型（例如 _http._tcp）可由 TXT 里的 pdl/rp/ty 补成打印机。
        if base == .other || base == .http || base == .https {
            if BonjourTXT.impliesPrinter(txt) { return .printer }
        }
        return base
    }

    /// 同一 IP 有多条 Bonjour 记录时，用更可靠的名字来源先填主机名
    static func bonjourPriority(forType type: String) -> Int {
        switch normalizeBonjourType(type) {
        case "_device-info._tcp":
            return 0
        case "_smb._tcp", "_workstation._tcp":
            return 1
        case "_ssh._tcp", "_rfb._tcp", "_vnc._tcp", "_rdp._tcp":
            return 2
        case "_airplay._tcp", "_googlecast._tcp":
            return 3
        default:
            return 4
        }
    }

    private static func normalizeBonjourType(_ raw: String) -> String {
        var value = raw.lowercased()
        while value.hasSuffix(".") {
            value.removeLast()
        }
        return value
    }
}

/// 子网端口探测列表：文件共享 / 终端 / 远程桌面 / 网页 / 摄像头 / 打印 / ADB。
enum LANPortCatalog {
    static let probePorts: [UInt16] = [
        445, 22, 5900, 3389, 80, 443, 554, 88, 631, 9100, 515, 8080, 8000, 5000, 5555,
    ]
}

struct LANService: Identifiable, Hashable, Sendable {
    var id: String
    var kind: LANServiceKind
    var title: String
    var port: UInt16?
    var sources: Set<LANDiscoverySource>
    var details: [String]
    var serviceName: String?
    var bonjourType: String?
    var server: String?
    var location: String?

    var detailText: String {
        if details.isEmpty {
            return port == nil ? "" : "TCP 端口开放"
        }
        return details.joined(separator: " · ")
    }

    mutating func merge(_ other: LANService) {
        sources.formUnion(other.sources)
        if port == nil { port = other.port }
        if title.isEmpty { title = other.title }
        for detail in other.details where !details.contains(detail) {
            details.append(detail)
        }
        if serviceName == nil { serviceName = other.serviceName }
        if bonjourType == nil { bonjourType = other.bonjourType }
        if server == nil { server = other.server }
        if location == nil { location = other.location }
    }
}

struct LANHost: Identifiable, Hashable, Sendable {
    var ip: String
    var name: String = ""
    var nameSource: LANNameSource?
    var model: String = ""
    /// NetBIOS NBSTAT 返回的网卡 MAC 与 OUI 厂商；其他发现方式拿不到。
    var mac: String = ""
    var vendor: String = ""
    var services: [LANService] = []
    var sources: Set<LANDiscoverySource> = []

    var id: String { ip }

    var displayName: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? ip : trimmed
    }

    var hasName: Bool { displayName != ip }

    /// 来自 Bonjour / SSDP / NetBIOS / DNS 的真实名称（不含推断标签与 IP）。
    var hasExplicitName: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed != ip && nameSource != .inferred
    }

    /// 按来源优先级合并名称：已有好名字时，同级或更低优先级不覆盖。
    @discardableResult
    mutating func setName(_ raw: String, source: LANNameSource) -> Bool {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value != ip else { return false }
        let current = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if current.isEmpty || current == ip || nameSource == nil {
            name = value
            nameSource = source
            return true
        }
        if let existing = nameSource, source.priority < existing.priority {
            name = value
            nameSource = source
            return true
        }
        return false
    }

    var hasConnectableService: Bool {
        services.contains { $0.kind.isConnectable }
    }

    /// 详情页按端口升序排列，没有端口的服务放最后
    var sortedServices: [LANService] {
        services.sorted { lhs, rhs in
            if let lp = lhs.port, let rp = rhs.port {
                if lp != rp { return lp < rp }
            } else if lhs.port != nil {
                return true
            } else if rhs.port != nil {
                return false
            }
            if lhs.kind.sortOrder != rhs.kind.sortOrder {
                return lhs.kind.sortOrder < rhs.kind.sortOrder
            }
            return lhs.title.localizedStandardCompare(rhs.title) == .orderedAscending
        }
    }

    var tagKinds: [LANServiceKind] {
        var seen: Set<LANServiceKind> = []
        var result: [LANServiceKind] = []
        for kind in services.map(\.kind).sorted(by: { $0.sortOrder < $1.sortOrder }) {
            if seen.insert(kind).inserted {
                result.append(kind)
            }
        }
        return result
    }

    var primaryKind: LANServiceKind? {
        if let connectable = services.map(\.kind)
            .filter({ $0.isConnectable })
            .sorted(by: { $0.sortOrder < $1.sortOrder })
            .first {
            return connectable
        }
        return tagKinds.first
    }

    var primarySymbol: String {
        primaryKind?.symbol ?? "wifi"
    }

    var sortedSources: [LANDiscoverySource] {
        LANDiscoverySource.allCases.filter { sources.contains($0) }
    }

    mutating func merge(service: LANService) {
        if let index = services.firstIndex(where: { $0.id == service.id }) {
            services[index].merge(service)
        } else {
            services.append(service)
        }
    }
}

/// 没有任何名字来源时，按开放服务组合推断类型标签，最后才回退到 IP。
enum LANNameInference {
    static func label(for services: [LANService]) -> String? {
        let kinds = Set(services.map(\.kind))
        if kinds.contains(.ipp) || kinds.contains(.printer) { return "打印机" }
        if kinds.contains(.rtsp) { return "摄像头" }
        if kinds.contains(.smb) {
            return kinds.contains(.ssh) ? "NAS" : "Windows / NAS"
        }
        if kinds.contains(.adb) { return "安卓设备" }
        if kinds.contains(.rdp) { return "Windows 电脑" }
        if kinds.contains(.vnc) { return "远程桌面主机" }
        if kinds.contains(.ssh) { return "SSH 主机" }
        if kinds.contains(.media) { return "影音设备" }
        if kinds.contains(.upnp) { return "UPnP 设备" }
        if kinds.contains(.https) || kinds.contains(.http) { return "Web 设备" }
        return nil
    }
}

struct LANConnectRequest: Identifiable, Hashable {
    enum Kind: String, Hashable {
        case smb, ssh, vnc, rdp, rtsp, print
    }

    var kind: Kind
    var host: String
    var port: Int

    var id: String { "\(kind.rawValue)|\(host)|\(port)" }

    var actionTitle: String {
        kind == .print ? "打印" : "连接"
    }

    static func make(service: LANService, host: String) -> LANConnectRequest? {
        guard let port = service.port ?? service.kind.defaultPort,
              let intPort = Int(exactly: port) else { return nil }
        switch service.kind {
        case .smb:
            return LANConnectRequest(kind: .smb, host: host, port: intPort)
        case .ssh:
            return LANConnectRequest(kind: .ssh, host: host, port: intPort)
        case .vnc:
            return LANConnectRequest(kind: .vnc, host: host, port: intPort)
        case .rdp:
            return LANConnectRequest(kind: .rdp, host: host, port: intPort)
        case .rtsp:
            return LANConnectRequest(kind: .rtsp, host: host, port: intPort)
        case .ipp, .printer:
            return LANConnectRequest(kind: .print, host: host, port: intPort)
        default:
            return nil
        }
    }
}
