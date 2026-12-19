import ADBKit
import Combine
import Foundation
import Swift2RTCOnvif

// MARK: - 摄像头自动发现（ONVIF / WS-Discovery）
//
// 三路按 IP 归并：
// 1. 主路径：本机网段逐 IP 并发单播 ONVIF Probe（UDP 3702，dn:NetworkVideoTransmitter），
//    使用 swift2rtc 的 WSDiscovery；不需要 multicast entitlement。
// 2. 辅路径：组播 Probe 试发一次，无权限/被拒时静默忽略，不报错。
// 3. 兜底：本机网段 TCP 554 / 88 扫描，只有端口开放但未答 ONVIF 的主机也列出，
//    点选后可尝试 ONVIF，失败再改用手动品牌表。
// 密码只在点选后的 ONVIF 登录与播放时使用，不进日志。

struct DiscoveredCamera: Identifiable, Hashable, Sendable {
    let id: String
    var ip: String
    var name: String?
    var model: String?
    var deviceURL: String?
    var rtspPorts: Set<Int> = []
    var sources: [String] = []

    var hasONVIF: Bool { deviceURL != nil }

    /// 名字缺失时直接显示 IP，型号放在副标题。
    var displayName: String {
        if let name, !name.isEmpty { return name }
        return ip
    }

    var subtitle: String {
        var parts: [String] = []
        if let model, !model.isEmpty { parts.append(model) }
        if name != nil { parts.append(ip) }
        if hasONVIF {
            parts.append("ONVIF")
        } else if !rtspPorts.isEmpty {
            parts.append("RTSP " + rtspPorts.sorted().map(String.init).joined(separator: "/"))
        } else {
            parts.append("未识别 ONVIF")
        }
        return parts.joined(separator: " · ")
    }

    var detail: String {
        var parts = [displayName, ip]
        if let model, !model.isEmpty, model != displayName { parts.append(model) }
        if !rtspPorts.isEmpty {
            parts.append("RTSP " + rtspPorts.sorted().map(String.init).joined(separator: "/"))
        }
        if !sources.isEmpty { parts.append(sources.joined(separator: " / ")) }
        return parts.joined(separator: " · ")
    }

    var preferredRTSPPort: Int {
        if rtspPorts.contains(554) { return 554 }
        if rtspPorts.contains(88) { return 88 }
        return 554
    }

    mutating func addSource(_ source: String) {
        if !sources.contains(source) { sources.append(source) }
    }
}

@MainActor
final class CameraDiscoveryStore: ObservableObject {
    @Published private(set) var devices: [DiscoveredCamera] = []
    @Published private(set) var isScanning = false
    @Published private(set) var didScan = false
    @Published private(set) var stage = ""
    @Published private(set) var progress: Double = 0
    @Published private(set) var permissionDenied = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var networkSummary = ""

    private var scanGeneration = GenerationCounter()
    private var scanTask: Task<Void, Never>?
    private var cancelBox: SmbCancelBox?
    private var deviceMap: [String: DiscoveredCamera] = [:]

    func startScan() {
        stopScan()
        let generation = scanGeneration.next()
        let cancel = SmbCancelBox()
        cancelBox = cancel
        isScanning = true
        didScan = false
        devices = []
        deviceMap = [:]
        progress = 0
        permissionDenied = false
        statusMessage = nil
        networkSummary = ""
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
            if devices.isEmpty, statusMessage == nil {
                statusMessage = "扫描已停止"
            }
        }
    }

    private func runScan(generation: Int, cancel: SmbCancelBox) async {
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }

        guard let iface = NetworkInfo.wifi() else {
            finish(generation: generation,
                   message: "未连接 Wi-Fi，无法扫描局域网摄像头。请先把手机连到和摄像头同一个 Wi-Fi。")
            return
        }
        let hosts = NetworkInfo.hosts(for: iface, cap: 640)
        guard !hosts.isEmpty else {
            finish(generation: generation,
                   message: "没有拿到本机局域网地址，无法扫描摄像头。")
            return
        }
        guard let localAddress = InetAddress(iface.ip) else {
            finish(generation: generation,
                   message: "本机局域网地址格式异常，无法扫描摄像头。")
            return
        }
        let subnets = [LinkSubnet(address: localAddress, prefixLength: iface.prefix)]
        networkSummary = "本机 \(iface.ip) · /\(iface.prefix) · 探测 \(hosts.count) 个地址"
        stage = "正在扫描 554/88 端口（预热局域网）…"
        progress = 0.05

        // 先跑 TCP 554/88：iOS 上 UDP 发包到 ARP 表里没有的地址会直接无响应，
        // TCP connect 会真正发起 ARP，下一轮单播 ONVIF Probe 才送得到摄像头。
        async let multicastTask = Self.probeMulticast(subnets: subnets, timeout: 1.3)
        async let port554Task = PortProbe.scanPort(
            hosts: hosts, port: 554, timeout: 0.85, concurrency: 128,
            isCancelled: { cancel.isCancelled })
        async let port88Task = PortProbe.scanPort(
            hosts: hosts, port: 88, timeout: 0.85, concurrency: 128,
            isCancelled: { cancel.isCancelled })
        // 仅用来捕捉 -65570（本地网络权限被拒）；_http._tcp 已在 NSBonjourServices 里。
        async let permissionTask = BonjourHarvest.scan(
            timeout: 0.8, types: ["_http._tcp."], maxServices: 1)

        let tcp554 = await port554Task
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        for ip in tcp554 { mergePort(ip: ip, port: 554) }
        let tcp88 = await port88Task
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        for ip in tcp88 { mergePort(ip: ip, port: 88) }

        progress = 0.15
        stage = "正在并发探测 ONVIF \(hosts.count) 个地址…"
        let unicast = await Self.probeUnicast(hosts: hosts, timeout: 0.8, cancel: cancel)
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        progress = 0.85
        for device in unicast {
            merge(device: device, ip: nil, source: "ONVIF 单播")
        }

        stage = "正在汇总组播结果…"
        let multicast = await multicastTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        for device in multicast {
            merge(device: device, ip: nil, source: "ONVIF 组播")
        }

        let permission = await permissionTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        if permission.denied { permissionDenied = true }

        rebuildDevices()
        finish(generation: generation, message: nil)
    }

    // MARK: - 三路探测

    /// 单播 Probe 到整个网段的每个 IP:3702（swift2rtc 单 socket 批量收发，不需要组播权限）。
    nonisolated private static func probeUnicast(hosts: [String], timeout: TimeInterval, cancel: SmbCancelBox) async -> [Swift2RTCOnvif.DiscoveredDevice] {
        let targets = hosts.compactMap { InetAddress($0) }
        guard !targets.isEmpty else { return [] }
        return await Swift2RTCOnvif.WSDiscovery.discoverUnicast(
            targets: targets,
            timeout: timeout,
            isCancelled: { cancel.isCancelled })
    }

    /// 组播 Probe 只作辅助：无 multicast entitlement / 权限被拒时返回空，不向界面报错。
    nonisolated private static func probeMulticast(subnets: [LinkSubnet], timeout: TimeInterval) async -> [Swift2RTCOnvif.DiscoveredDevice] {
        let discovery = Swift2RTCOnvif.WSDiscovery(accept: { address in
            subnets.contains { $0.contains(address) }
        })
        do {
            return try await discovery.discover(timeout: timeout)
        } catch {
            return []
        }
    }

    // MARK: - 归并

    private func merge(device raw: Swift2RTCOnvif.DiscoveredDevice, ip forcedIP: String?, source: String) {
        let ip: String
        if let forcedIP {
            ip = forcedIP
        } else if let hostIP = Self.canonicalLocalIPv4(raw.host) {
            ip = hostIP
        } else if let urlHost = URLComponents(string: raw.deviceURL)?.host,
                  let urlIP = Self.canonicalLocalIPv4(urlHost) {
            ip = urlIP
        } else {
            return
        }

        var device = raw
        device.host = ip
        let reference = OnvifURLs.deviceService(host: ip, port: raw.port)
        device.deviceURL = OnvifURLs.onHost(raw.deviceURL, reference: reference)

        let name = Self.cleanScope(raw.name, fallback: WSDiscoveryMessages.defaultName)
        let model = Self.cleanScope(raw.hardware, fallback: WSDiscoveryMessages.defaultHardware)

        var entry = deviceMap[ip] ?? DiscoveredCamera(id: ip, ip: ip)
        if entry.name == nil, let name { entry.name = name }
        if entry.model == nil, let model { entry.model = model }
        if entry.deviceURL == nil, !device.deviceURL.isEmpty { entry.deviceURL = device.deviceURL }
        entry.addSource(source)
        deviceMap[ip] = entry
    }

    private func mergePort(ip: String, port: Int) {
        guard let normalized = Self.canonicalIPv4(ip) else { return }
        var entry = deviceMap[normalized] ?? DiscoveredCamera(id: normalized, ip: normalized)
        entry.rtspPorts.insert(port)
        entry.addSource("TCP \(port)")
        deviceMap[normalized] = entry
    }

    private func rebuildDevices() {
        devices = deviceMap.values.sorted { lhs, rhs in
            if lhs.hasONVIF != rhs.hasONVIF { return lhs.hasONVIF }
            let left = Self.ipSortKey(lhs.ip)
            let right = Self.ipSortKey(rhs.ip)
            if left != right { return left < right }
            return lhs.ip < rhs.ip
        }
    }

    private func finish(generation: Int, message: String?) {
        guard scanGeneration.isCurrent(generation) else { return }
        isScanning = false
        didScan = true
        stage = ""
        progress = 1
        rebuildDevices()
        if permissionDenied {
            statusMessage = devices.isEmpty
                ? "本地网络权限被拒绝，无法发现摄像头。请到「设置 → 隐私与安全性 → 本地网络」允许 Adb Toolkit，然后重新扫描；也可以手动添加。"
                : "本地网络权限被拒绝，结果可能不完整。请到「设置 → 隐私与安全性 → 本地网络」允许 Adb Toolkit。"
        } else if let message {
            statusMessage = message
        } else if devices.isEmpty {
            statusMessage = "没有发现摄像头（已试 ONVIF 单播探测、组播和 554/88 端口扫描）。小米/米家现行机型没有 ONVIF/RTSP，无法自动发现；其他摄像头确认已开启 ONVIF、和手机在同一 Wi-Fi，或在下方手动添加。"
        } else {
            statusMessage = nil
        }
    }

    // MARK: - 小工具

    private static func canonicalIPv4(_ raw: String) -> String? {
        guard let address = InetAddress(raw), address.isV4 else { return nil }
        return address.description
    }

    /// 组播结果没有源地址可参考，只接受私有 IPv4，避免把 0.0.0.0 或外网地址当成摄像头。
    private static func canonicalLocalIPv4(_ raw: String) -> String? {
        guard let address = InetAddress(raw), address.isV4, address.isPrivate else { return nil }
        return address.description
    }

    private static func cleanScope(_ raw: String, fallback: String) -> String? {
        let text = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty, text.count <= 128, text != fallback else { return nil }
        guard !SmbDiscoveredName.isIPv4(text) else { return nil }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return text
    }

    private static func ipSortKey(_ ip: String) -> UInt32 {
        let parts = ip.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4 else { return .max }
        return (parts[0] << 24) | (parts[1] << 16) | (parts[2] << 8) | parts[3]
    }
}

// MARK: - ONVIF 自动取流

struct OnvifResolvedStream: Sendable {
    let mainURL: String
    let subURL: String?
    let deviceName: String?
}

enum OnvifSetupFailure: Error, Equatable, Sendable {
    case unauthorized
    case unreachable
    case notLocal
    case noProfiles
    case fault(String)
    case http(Int)
    case invalidResponse
    case transport(String)

    var title: String {
        switch self {
        case .unauthorized: return "账号或密码错误"
        case .unreachable: return "连接不上摄像头"
        case .notLocal: return "地址不在局域网"
        case .noProfiles: return "拿不到视频流"
        case .fault: return "摄像头返回错误"
        case .http: return "ONVIF 请求失败"
        case .invalidResponse: return "ONVIF 响应异常"
        case .transport: return "连接失败"
        }
    }

    var message: String {
        switch self {
        case .unauthorized:
            return "摄像头拒绝了这组 ONVIF 账号密码。核对用户名和密码；有些摄像头要在设置里单独创建或开启 ONVIF 用户。"
        case .unreachable:
            return "摄像头在限定时间内没有响应。确认摄像头已通电、和手机在同一 Wi-Fi，并且已在摄像头设置里开启 ONVIF。"
        case .notLocal:
            return "摄像头地址不是本机局域网可访问的私有地址，已拒绝连接。"
        case .noProfiles:
            return "摄像头有 ONVIF 响应，但没有返回可用的视频 Profile 或 RTSP 地址。可以改用手动品牌设置。"
        case .fault(let reason):
            if reason.isEmpty {
                return "摄像头返回了 ONVIF 错误。可以改用手动品牌设置。"
            }
            return "摄像头返回 ONVIF 错误：\(reason)。可以改用手动品牌设置。"
        case .http(let status):
            return "摄像头返回 HTTP \(status)。确认 ONVIF 服务已开启，或改用手动品牌设置。"
        case .invalidResponse:
            return "摄像头返回的内容不是预期的 ONVIF 格式，可能不支持标准 ONVIF；可改用手动品牌设置。"
        case .transport(let detail):
            let extra = detail.trimmingCharacters(in: .whitespacesAndNewlines)
            return "无法连接 ONVIF 服务" + (extra.isEmpty ? "。" : "：\(extra)。") + "确认摄像头和手机在同一 Wi-Fi，且 ONVIF 已开启。"
        }
    }
}

enum OnvifResolver {
    static func resolve(device: DiscoveredCamera, username: String, password: String) async -> Result<OnvifResolvedStream, OnvifSetupFailure> {
        let deviceURL = device.deviceURL ?? OnvifURLs.deviceService(host: device.ip, port: 80)
        let transport = SocketLanTransport(allows: { address in address.isPrivate })
        let credentials = OnvifCredentials(username: username, password: password)
        let client = OnvifClient(transport: transport, deviceURL: deviceURL, credentials: credentials)
        do {
            try await client.syncClock()
            let info = try? await client.deviceInformation()
            let endpoints = try await client.endpoints()
            let profiles = try await client.profiles(mediaURL: endpoints.mediaURL)
            let videoProfiles = selectVideoProfiles(profiles)
            guard let main = videoProfiles.first else { throw OnvifSetupFailure.noProfiles }
            let mainURI = try await client.streamURI(mediaURL: endpoints.mediaURL, profileToken: main.token)
            guard mainURI.lowercased().hasPrefix("rtsp://") else { throw OnvifSetupFailure.invalidResponse }
            var subURI: String?
            if let sub = videoProfiles.dropFirst().first(where: { $0.token != main.token }) {
                if let uri = try? await client.streamURI(mediaURL: endpoints.mediaURL, profileToken: sub.token),
                   uri.lowercased().hasPrefix("rtsp://") {
                    subURI = uri
                }
            }
            return .success(OnvifResolvedStream(
                mainURL: mainURI,
                subURL: subURI,
                deviceName: info?.displayName))
        } catch let failure as OnvifSetupFailure {
            return .failure(failure)
        } catch let error as OnvifError {
            return .failure(map(error))
        } catch {
            return .failure(.transport(error.localizedDescription))
        }
    }

    private static func selectVideoProfiles(_ profiles: [OnvifProfile]) -> [OnvifProfile] {
        let notJPEG = profiles.filter { $0.encoding.uppercased() != "JPEG" }
        let withResolution = notJPEG.filter(\.hasVideo)
        let withEncoding = notJPEG.filter { !$0.encoding.isEmpty }
        let candidates = !withResolution.isEmpty ? withResolution : (!withEncoding.isEmpty ? withEncoding : profiles)
        return candidates.sorted { lhs, rhs in
            lhs.width * lhs.height > rhs.width * rhs.height
        }
    }

    private static func map(_ error: OnvifError) -> OnvifSetupFailure {
        switch error {
        case .unreachable: return .unreachable
        case .notLocal: return .notLocal
        case .unauthorized: return .unauthorized
        case .fault(_, _, let reason):
            return .fault((reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines))
        case .http(let status): return .http(status)
        case .invalidResponse: return .invalidResponse
        }
    }
}
