import Foundation
import Security
import SwiftUI
import UIKit
@preconcurrency import ScrcpyBridge

// MARK: - RTSP 监控摄像头
//
// 播放复用主工程已链接的 Vendor FFmpeg（libavformat 拉 RTSP + libavcodec/VideoToolbox 解码），
// 不引 FSPlayer/VLCKit；品牌地址表来自 2026-12-19 调研（各品牌默认 554，Foscam 常用 88）。
// 密码只存 Keychain，不进 UserDefaults / 日志 / URL 展示。

enum CameraStream: String, Codable, CaseIterable, Hashable {
    case main
    case sub

    var title: String {
        switch self {
        case .main: return "主码流"
        case .sub: return "子码流"
        }
    }
}

enum CameraBrand: String, CaseIterable, Codable, Identifiable {
    case hikvision, dahua, imou, ezviz, uniview, tplink, reolink, axis
    case hanwha, amcrest, vivotek, foscam, huawei, xiongmai, custom, onvif

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hikvision: return "海康威视 / HiLook"
        case .dahua: return "大华"
        case .imou: return "乐橙 Imou"
        case .ezviz: return "萤石 EZVIZ"
        case .uniview: return "宇视 Uniview"
        case .tplink: return "TP-Link / Tapo"
        case .reolink: return "Reolink"
        case .axis: return "Axis"
        case .hanwha: return "Hanwha（三星）"
        case .amcrest: return "Amcrest / Lorex"
        case .vivotek: return "VIVOTEK"
        case .foscam: return "Foscam"
        case .huawei: return "华为"
        case .xiongmai: return "雄迈 XMEye"
        case .custom: return "自定义路径"
        case .onvif: return "ONVIF 自动"
        }
    }

    var defaultPort: Int {
        self == .foscam ? 88 : 554
    }

    var defaultUsername: String {
        switch self {
        case .axis, .vivotek: return "root"
        default: return "admin"
        }
    }

    var supportsSubstream: Bool {
        switch self {
        case .ezviz, .vivotek, .custom: return false
        case .onvif: return true
        default: return true
        }
    }

    var note: String {
        switch self {
        case .hikvision:
            return "三位数通道/码流：101 主码流、102 子码流，NVR 第 2 路是 201。老款可试 /h264/ch1/main/av_stream。"
        case .dahua:
            return "主码流 subtype=0、子码流 subtype=1；NVR 改通道号。老固件可试 /live/channels/1/0/1/0。"
        case .imou:
            return "大华系路径。前提：先在乐橙 App/网页开启「本地访问」，且手机与摄像头在同一局域网。"
        case .ezviz:
            return "用户名 admin，密码是机身标签上的验证码。是否支持 RTSP 取决于型号/固件，不能保证全系。"
        case .uniview:
            return "通道 1 用 /media/video1、video2；多通道 NVR 用 /unicast/cN/s0/live（子码流 s1）。"
        case .tplink:
            return "须先在 Tapo App 里创建「摄像头账户」（不是 TP-Link 云账号）。双摄长焦是 stream6/stream7；电池/太阳能机型基本不支持 RTSP。"
        case .reolink:
            return "需在摄像头设置里开启 RTSP。H.265 机型可能是 h265Preview_01_main；部分固件用 /Preview_01_main。"
        case .axis:
            return "默认 /axis-media/media.amp，可加 videocodec=h264；多目机加 camera=N。默认账号常为 root。"
        case .hanwha:
            return "以设备里建的 profile 为准：profile1 主码流、profile2 子码流。"
        case .amcrest:
            return "大华系固件，路径同大华。"
        case .vivotek:
            return "默认 /live.sdp，通常只有一路；默认账号常为 root。"
        case .foscam:
            return "RTSP 端口常用 88 而不是 554；主码流 /videoMain、子码流 /videoSub。"
        case .huawei:
            return "通道 1 /LiveMedia/ch1/Media1（主）、Media2（子）；trackID 省略即实况。"
        case .xiongmai:
            return "廉价杂牌板机常见路径，账号密码仍走标准认证；若不同请改用自定义路径。"
        case .custom:
            return "手动填写完整路径（含 ? 查询参数）。账号密码会自动做百分号编码。"
        case .onvif:
            return "地址由 ONVIF 自动获取（GetProfiles / GetStreamUri），不用选品牌拼路径。摄像头不支持 ONVIF 或取流失败时，请改选实际品牌或自定义路径。"
        }
    }

    var passwordHint: String {
        switch self {
        case .ezviz: return "机身标签验证码"
        case .tplink: return "Tapo App 摄像头账户密码"
        default: return "摄像头账号密码"
        }
    }

    func defaultPath(channel: Int, stream: CameraStream) -> String? {
        if stream == .sub && !supportsSubstream { return nil }
        let ch = max(1, channel)
        switch self {
        case .hikvision:
            return "/Streaming/Channels/\(ch)\(stream == .main ? "01" : "02")"
        case .dahua, .imou, .amcrest:
            return "/cam/realmonitor?channel=\(ch)&subtype=\(stream == .main ? 0 : 1)"
        case .ezviz:
            return "/h264_stream"
        case .uniview:
            if ch <= 1 {
                return stream == .main ? "/media/video1" : "/media/video2"
            }
            return "/unicast/c\(ch)/\(stream == .main ? "s0" : "s1")/live"
        case .tplink:
            return stream == .main ? "/stream1" : "/stream2"
        case .reolink:
            let padded = String(format: "%02d", ch)
            return "/h264Preview_\(padded)_\(stream == .main ? "main" : "sub")"
        case .axis:
            var query: [String] = []
            if ch > 1 { query.append("camera=\(ch)") }
            if stream == .sub { query.append("resolution=640x360") }
            return query.isEmpty ? "/axis-media/media.amp"
                : "/axis-media/media.amp?" + query.joined(separator: "&")
        case .hanwha:
            return "/profile\(stream == .main ? 1 : 2)/media.smp"
        case .vivotek:
            return "/live.sdp"
        case .foscam:
            return stream == .main ? "/videoMain" : "/videoSub"
        case .huawei:
            return "/LiveMedia/ch\(ch)/Media\(stream == .main ? 1 : 2)"
        case .xiongmai:
            return "/user=admin&password=&channel=\(ch)&stream=\(stream == .main ? 0 : 1).sdp?"
        case .custom:
            return nil
        case .onvif:
            return nil
        }
    }
}

struct CameraConfig: Codable, Identifiable, Hashable {
    var id: UUID = UUID()
    var name: String
    var brand: CameraBrand
    var host: String
    var port: Int
    var channel: Int = 1
    var username: String
    var useCustomPath: Bool = false
    var customPath: String? = nil
    var onvifDeviceURL: String? = nil
    var onvifMainURL: String? = nil
    var onvifSubURL: String? = nil
    var updatedAt: Date = Date()

    var endpoint: String { "\(host):\(port)" }

    var hasSubstream: Bool {
        if brand == .onvif {
            return !(onvifSubURL ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return brand.supportsSubstream
    }

    func onvifURL(for stream: CameraStream) -> String? {
        let raw = stream == .main ? onvifMainURL : onvifSubURL
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    var summary: String {
        var parts = [brand.title, endpoint, hasSubstream ? "主/子码流" : "单码流"]
        if brand != .onvif, channel > 1 { parts.append("通道 \(channel)") }
        return parts.joined(separator: " · ")
    }
}

enum CameraKeychain {
    private static let service = "adb.rtsp"

    private static func query(host: String, port: Int, username: String) -> [String: Any] {
        let account = "\(host.lowercased())|\(port)|\(username.lowercased())"
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func save(password: String, host: String, port: Int, username: String) {
        var q = query(host: host, port: port, username: username)
        SecItemDelete(q as CFDictionary)
        q[kSecValueData as String] = Data(password.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func load(host: String, port: Int, username: String) -> String? {
        var q = query(host: host, port: port, username: username)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete(host: String, port: Int, username: String) {
        SecItemDelete(query(host: host, port: port, username: username) as CFDictionary)
    }
}

enum CameraURLBuilder {
    /// ONVIF 返回的完整 rtsp:// 地址拆出主机、端口和路径（保留百分号编码的查询参数）。
    static func onvifTarget(_ raw: String) -> (host: String?, port: Int?, target: String)? {
        guard let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "rtsp",
              let host = components.host, !host.isEmpty else { return nil }
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let query = components.percentEncodedQuery.map { "?\($0)" } ?? ""
        return (host, components.port, path + query)
    }

    static func path(for config: CameraConfig, stream: CameraStream) -> String? {
        if config.brand == .onvif {
            guard let raw = config.onvifURL(for: stream),
                  let target = onvifTarget(raw) else { return nil }
            return target.target
        }
        let custom = (config.customPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if config.brand == .custom || config.useCustomPath {
            guard !custom.isEmpty else { return nil }
            return custom.hasPrefix("/") ? custom : "/" + custom
        }
        return config.brand.defaultPath(channel: config.channel, stream: stream)
    }

    static func encodeUserInfo(_ value: String) -> String {
        let allowed = CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    static func encodePath(_ path: String) -> String {
        // 保留路径与常见查询分隔符；编码空格、#、中文等会拼坏 URL 的字符。
        // % 保留，避免把用户已粘贴的百分号编码二次编码。
        var allowed = CharacterSet(charactersIn: "/?&=:@!$'()*+,;-._~%")
        allowed.formUnion(.alphanumerics)
        return path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
    }

    static func urlString(for config: CameraConfig, stream: CameraStream,
                          password: String) -> String? {
        guard let path = path(for: config, stream: stream) else { return nil }
        var host = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        var port = config.port
        if config.brand == .onvif {
            guard let raw = config.onvifURL(for: stream),
                  let target = onvifTarget(raw) else { return nil }
            if host.isEmpty { host = target.host ?? "" }
            if let targetPort = target.port { port = targetPort }
        }
        guard !host.isEmpty else { return nil }
        if host.contains(":") && !host.hasPrefix("[") && !SmbStore.isIPv4Literal(host) {
            host = "[\(host)]"
        }
        let user = encodeUserInfo(config.username)
        let pass = encodeUserInfo(password)
        let auth = (user.isEmpty && pass.isEmpty) ? "" : "\(user):\(pass)@"
        let encoded = encodePath(path)
        return "rtsp://\(auth)\(host):\(port)\(encoded)"
    }

    /// 给界面展示的地址：密码打码，完整 URL 永远不进日志。
    static func maskedURLString(for config: CameraConfig, stream: CameraStream) -> String {
        guard let path = path(for: config, stream: stream) else {
            return config.brand == .onvif ? "未获取到 ONVIF 地址" : "路径为空"
        }
        var host = config.host.isEmpty ? "主机" : config.host
        var port = config.port
        if config.brand == .onvif, let raw = config.onvifURL(for: stream),
           let target = onvifTarget(raw) {
            if config.host.isEmpty { host = target.host ?? "主机" }
            if let targetPort = target.port { port = targetPort }
        }
        let user = config.username.isEmpty ? "" : config.username
        let auth = user.isEmpty ? "" : "\(user):••••@"
        return "rtsp://\(auth)\(host):\(port)\(encodePath(path))"
    }
}

@MainActor
final class CameraStore: ObservableObject {
    private static let storageKey = "rtsp.cameras.v1"

    @Published var cameras: [CameraConfig] = []

    init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let list = try? JSONDecoder().decode([CameraConfig].self, from: data) {
            cameras = list.sorted { $0.updatedAt > $1.updatedAt }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(cameras) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    /// 返回错误文案；nil 表示保存成功。
    func save(_ raw: CameraConfig, password: String, previous: CameraConfig?) -> String? {
        var config = raw
        config.host = config.host.trimmingCharacters(in: .whitespacesAndNewlines)
        config.name = config.name.trimmingCharacters(in: .whitespacesAndNewlines)
        config.username = config.username.trimmingCharacters(in: .whitespaces)
        config.customPath = config.customPath?.trimmingCharacters(in: .whitespacesAndNewlines)
        if config.host.isEmpty {
            return "请填写摄像头 IP 或主机名。"
        }
        if config.host.contains("://") || config.host.contains("/") || config.host.contains(" ")
            || config.host.contains("@") {
            return "主机只填 IP 或主机名，不要带 rtsp://、路径或账号。"
        }
        let colonParts = config.host.split(separator: ":", omittingEmptySubsequences: false)
        if colonParts.count == 2, !config.host.hasPrefix("[") {
            return "主机字段不要带端口，端口填在下面的端口输入框（默认 554，Foscam 常见 88）。"
        }
        guard (1...65535).contains(config.port) else {
            return "端口要在 1–65535 之间（常见 554，Foscam 常用 88）。"
        }
        guard (1...64).contains(config.channel) else {
            return "通道号要在 1–64 之间；普通单目摄像头填 1。"
        }
        if config.username.isEmpty {
            return "请填写摄像头账号（常见 admin，Axis/VIVOTEK 常见 root）。"
        }
        if password.isEmpty {
            return "请填写摄像头密码（萤石是机身标签验证码，Tapo 是摄像头账户密码）。"
        }
        if config.brand == .onvif {
            guard config.onvifURL(for: .main) != nil,
                  let raw = config.onvifURL(for: .main),
                  CameraURLBuilder.onvifTarget(raw) != nil else {
                return "ONVIF 地址缺失或格式不对，请重新发现摄像头，或在上方改选品牌/自定义路径。"
            }
            if let sub = config.onvifURL(for: .sub), CameraURLBuilder.onvifTarget(sub) == nil {
                config.onvifSubURL = nil
            }
        } else if config.brand == .custom || config.useCustomPath {
            let path = (config.customPath ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if path.isEmpty {
                return "自定义路径不能为空，例如 /Streaming/Channels/101。"
            }
            config.customPath = path.hasPrefix("/") ? path : "/" + path
        }
        if config.name.isEmpty {
            config.name = "\(config.brand.title) \(config.host)"
        }
        config.updatedAt = Date()
        if let index = cameras.firstIndex(where: { $0.id == config.id }) {
            cameras[index] = config
        } else {
            cameras.insert(config, at: 0)
        }
        cameras.sort { $0.updatedAt > $1.updatedAt }
        persist()
        CameraKeychain.save(password: password, host: config.host,
                            port: config.port, username: config.username)
        if let previous,
           previous.host.lowercased() != config.host.lowercased()
            || previous.port != config.port
            || previous.username.lowercased() != config.username.lowercased() {
            CameraKeychain.delete(host: previous.host, port: previous.port,
                                  username: previous.username)
        }
        return nil
    }

    func remove(_ config: CameraConfig) {
        cameras.removeAll { $0.id == config.id }
        persist()
        CameraKeychain.delete(host: config.host, port: config.port, username: config.username)
    }
}

// MARK: - 播放控制器

enum CameraPlaybackFailure: Equatable {
    case port
    case timeout
    case network
    case auth
    case notFound
    case unsupported
    case unknown
    case missingPassword

    var title: String {
        switch self {
        case .port: return "端口不通"
        case .timeout: return "连接超时"
        case .network: return "网络错误"
        case .auth: return "账号或密码错误"
        case .notFound: return "路径不对"
        case .unsupported: return "编码或流不支持"
        case .unknown: return "播放失败"
        case .missingPassword: return "缺少密码"
        }
    }

    func message(host: String, port: Int, stream: CameraStream, detail: String?) -> String {
        let extra = detail?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let suffix = extra.isEmpty ? "" : "\n\n详细信息：\(extra)"
        switch self {
        case .port:
            return "\(host):\(port) 端口连不上。确认摄像头已通电、和手机在同一 Wi-Fi，端口是否应为 554（Foscam 常见 88）。" + suffix
        case .timeout:
            return "摄像头在限定时间内没有响应。确认 IP 正确、网络可达，或试试切换主/子码流。" + suffix
        case .network:
            return "网络连接中断或不可达。检查 Wi-Fi、IP 和路由器是否开启 AP 隔离。" + suffix
        case .auth:
            return "账号或密码被拒绝（401/403）。核对用户名密码；萤石密码是机身标签验证码，Tapo 需先在 Tapo App 建摄像头账户。" + suffix
        case .notFound:
            return "服务器返回路径不存在（404）。检查品牌是否选对、通道号与\(stream.title)路径；可在编辑里打开「自定义路径」按型号修正。" + suffix
        case .unsupported:
            return "这个流或编码无法播放。试试切换主/子码流，确认摄像头输出 H.264/H.265；部分型号需在 App 里开启 RTSP。" + suffix
        case .unknown:
            return "RTSP 播放没有成功。检查地址、账号密码和网络后重试。" + suffix
        case .missingPassword:
            return "本机 Keychain 里找不到这个摄像头的密码，请返回编辑摄像头重新填写并保存。"
        }
    }
}

@MainActor
final class RTSPPlayerModel: ObservableObject {
    @Published private(set) var state: RTSPPlayerState = .idle
    @Published private(set) var failure: RTSPPlayerFailure = RTSPPlayerFailure.none
    @Published private(set) var detail: String?
    @Published private(set) var failureSerial = 0

    let canvas: RTSPVideoCanvas
    private var player: RTSPPlayer?

    init() {
        canvas = RTSPVideoCanvas(frame: .zero)
    }

    func start(urlString: String, timeout: TimeInterval = 10) {
        stop()
        let p = RTSPPlayer()
        player = p
        state = .connecting
        failure = RTSPPlayerFailure.none
        detail = nil

        p.onStateChange = { [weak self, weak p] newState, newFailure, newDetail in
            Task { @MainActor [weak self, weak p] in
                guard let self, let p, self.player === p else { return }
                self.state = newState
                self.failure = newFailure
                self.detail = newDetail
                if newState == .failed {
                    self.failureSerial += 1
                }
            }
        }
        p.playURL(urlString, on: canvas, timeout: timeout)
    }

    func stop() {
        player?.stop()
        player = nil
        state = .idle
        failure = RTSPPlayerFailure.none
        detail = nil
    }

    static func mapFailure(_ failure: RTSPPlayerFailure) -> CameraPlaybackFailure {
        switch failure {
        case .auth: return .auth
        case .notFound: return .notFound
        case .timeout: return .timeout
        case .port: return .port
        case .network: return .network
        case .unsupported: return .unsupported
        default: return .unknown
        }
    }
}

/// SwiftUI 里直接放控制器持有的 canvas，流切换时视图不重建，避免重复创建解码层。
struct RTSPCanvasRepresentable: UIViewRepresentable {
    let canvas: RTSPVideoCanvas

    func makeUIView(context: Context) -> RTSPVideoCanvas {
        canvas
    }

    func updateUIView(_ uiView: RTSPVideoCanvas, context: Context) {}
}
