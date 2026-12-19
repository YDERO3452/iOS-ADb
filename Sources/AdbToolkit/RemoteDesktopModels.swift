import Foundation
import Security
import UIKit

// MARK: - 远程桌面共享模型
//
// VNC 与 RDP 共用的主机记录、Keychain 凭据、证书信任与输入类型。
// 协议实现分别在 VNCSession.swift（RoyalVNCKit）和 RDPSession.swift（RDPKit），
// 本项目不实现 RFB / RDP 协议本身。

enum RemoteProtocolKind: String, Codable, CaseIterable, Hashable {
    case vnc
    case rdp

    var title: String {
        switch self {
        case .vnc: return "VNC"
        case .rdp: return "RDP"
        }
    }

    var serviceName: String {
        switch self {
        case .vnc: return "VNC"
        case .rdp: return "RDP"
        }
    }

    var defaultPort: Int {
        switch self {
        case .vnc: return 5900
        case .rdp: return 3389
        }
    }

    var symbol: String {
        switch self {
        case .vnc: return "display"
        case .rdp: return "desktopcomputer"
        }
    }
}

enum VNCQualityPreset: String, Codable, CaseIterable, Hashable {
    case low
    case balanced
    case high

    var title: String {
        switch self {
        case .low: return "省流"
        case .balanced: return "标准"
        case .high: return "高清"
        }
    }

    var detail: String {
        switch self {
        case .low: return "8 位色，带宽最低；服务器会按色深自动回退到支持的编码。"
        case .balanced: return "16 位色，速度与画质均衡。"
        case .high: return "24 位色，优先 Tight / ZRLE 压缩。"
        }
    }

    var colorDepthValue: Int {
        switch self {
        case .low: return 8
        case .balanced: return 16
        case .high: return 24
        }
    }
}

enum RDPQualityPreset: String, Codable, CaseIterable, Hashable {
    case auto
    case compatibility

    var title: String {
        switch self {
        case .auto: return "流畅"
        case .compatibility: return "兼容"
        }
    }

    var detail: String {
        switch self {
        case .auto: return "自动协商 RDPGFX（H.264 / 位图），由库选择服务器支持的路径。"
        case .compatibility: return "只用旧版位图图形管线，适合花屏或旧服务器排查。"
        }
    }
}

enum RDPResolutionOption: String, Codable, CaseIterable, Hashable {
    case fitScreen
    case r1280x720
    case r1600x900
    case r1920x1080

    var title: String {
        switch self {
        case .fitScreen: return "跟随设备"
        case .r1280x720: return "1280 × 720"
        case .r1600x900: return "1600 × 900"
        case .r1920x1080: return "1920 × 1080"
        }
    }

    private var fixedSize: (width: UInt16, height: UInt16)? {
        switch self {
        case .fitScreen: return nil
        case .r1280x720: return (1280, 720)
        case .r1600x900: return (1600, 900)
        case .r1920x1080: return (1920, 1080)
        }
    }

    @MainActor
    func pixelSize() -> (width: UInt16, height: UInt16) {
        if let fixed = fixedSize { return fixed }
        let bounds = UIScreen.main.bounds
        let scale = UIScreen.main.scale
        let longPoints = max(bounds.width, bounds.height)
        let shortPoints = min(bounds.width, bounds.height)
        let widthPixels = Self.even(Int((longPoints * scale).rounded()))
        let heightPixels = Self.even(Int((shortPoints * scale).rounded()))
        let width = UInt16(clamping: max(640, min(8192, widthPixels)))
        let height = UInt16(clamping: max(480, min(8192, heightPixels)))
        return (width, height)
    }

    private static func even(_ value: Int) -> Int {
        value.isMultiple(of: 2) ? value : value - 1
    }
}

struct RemoteConnectionRequest: Equatable {
    var kind: RemoteProtocolKind = .vnc
    var host: String = ""
    var port: Int = 5900
    var username: String = ""
    var domain: String = ""
    var password: String = ""
    var savePassword: Bool = true
    var saveHost: Bool = true
    var clipboardEnabled: Bool = true
    var vncQuality: VNCQualityPreset = .balanced
    var rdpQuality: RDPQualityPreset = .auto
    var rdpResolution: RDPResolutionOption = .r1280x720

    static func credentialID(kind: RemoteProtocolKind, host: String, port: Int,
                             username: String, domain: String) -> String {
        let hostKey = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let userKey = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let domainKey = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(kind.rawValue)\u{1f}\(hostKey)\u{1f}\(port)\u{1f}\(userKey)\u{1f}\(domainKey)"
    }

    var credentialID: String {
        Self.credentialID(kind: kind, host: host, port: port,
                          username: username, domain: domain)
    }
}

struct RemoteHostRecord: Codable, Identifiable, Hashable {
    var kind: RemoteProtocolKind
    var host: String
    var port: Int
    var username: String
    var domain: String
    var saved: Bool
    var lastUsed: Date

    var id: String { credentialID }

    var credentialID: String {
        RemoteConnectionRequest.credentialID(kind: kind, host: host, port: port,
                                             username: username, domain: domain)
    }

    var endpoint: String {
        "\(host):\(port)"
    }

    var label: String {
        if username.isEmpty { return endpoint }
        if domain.isEmpty { return "\(username)@\(endpoint)" }
        return "\(domain)\\\(username)@\(endpoint)"
    }
}

struct RemoteErrorInfo: Identifiable, Hashable {
    var title: String
    var detail: String
    var id: String { title + "\n" + detail }
}

struct RemoteCertificatePrompt: Equatable, Sendable {
    var host: String
    var port: UInt16
    var isChange: Bool
    var oldFingerprint: String?
    var newFingerprint: String
}

struct RemoteCertificateReview: Identifiable {
    let id = UUID()
    let host: String
    let port: UInt16
    let isChange: Bool
    let oldFingerprint: String?
    let newFingerprint: String
    let request: RemoteConnectionRequest
}

struct RemoteLegacyCredSSPPrompt: Equatable, Sendable {
    var host: String
    var port: UInt16
    var version: Int
}

struct RemoteLegacyCredSSPReview: Identifiable {
    let id = UUID()
    let host: String
    let port: UInt16
    let version: Int
    let request: RemoteConnectionRequest
}

enum RemoteBackendEvent {
    case connected
    case ended(RemoteErrorInfo?)
    case certificateReview(RemoteCertificatePrompt)
    case legacyCredSSPReview(RemoteLegacyCredSSPPrompt)
    case clipboardText(String)
}

// MARK: - 输入类型

struct RemoteModifiers: OptionSet, Hashable, Sendable {
    let rawValue: Int

    static let control = RemoteModifiers(rawValue: 1 << 0)
    static let option = RemoteModifiers(rawValue: 1 << 1)
    static let shift = RemoteModifiers(rawValue: 1 << 2)
    static let command = RemoteModifiers(rawValue: 1 << 3)
}

enum RemotePointerButtonKind: String, Sendable {
    case left
    case right
}

enum RemoteSpecialKey: String, CaseIterable, Hashable, Identifiable {
    case escape
    case tab
    case backspace
    case delete
    case returnKey
    case left
    case up
    case down
    case right
    case home
    case end
    case pageUp
    case pageDown
    case insert
    case f1
    case f2
    case f3
    case f4
    case f5
    case f6
    case f7
    case f8
    case f9
    case f10
    case f11
    case f12

    var id: String { rawValue }

    var title: String {
        switch self {
        case .escape: return "Esc"
        case .tab: return "Tab"
        case .backspace: return "⌫"
        case .delete: return "Del"
        case .returnKey: return "↵"
        case .left: return "←"
        case .up: return "↑"
        case .down: return "↓"
        case .right: return "→"
        case .home: return "Home"
        case .end: return "End"
        case .pageUp: return "PgUp"
        case .pageDown: return "PgDn"
        case .insert: return "Ins"
        case .f1: return "F1"
        case .f2: return "F2"
        case .f3: return "F3"
        case .f4: return "F4"
        case .f5: return "F5"
        case .f6: return "F6"
        case .f7: return "F7"
        case .f8: return "F8"
        case .f9: return "F9"
        case .f10: return "F10"
        case .f11: return "F11"
        case .f12: return "F12"
        }
    }
}

// MARK: - Keychain（密码）

/// 远程桌面密码只存 Keychain，绝不进 UserDefaults / 日志。
enum RemoteCredentialStore {
    private static let service = "adb.remote"

    private static func baseQuery(id: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id,
        ]
    }

    static func savePassword(_ password: String, id: String) {
        var query = baseQuery(id: id)
        SecItemDelete(query as CFDictionary)
        query[kSecValueData as String] = Data(password.utf8)
        query[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        SecItemAdd(query as CFDictionary, nil)
    }

    static func loadPassword(id: String) -> String? {
        var query = baseQuery(id: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func hasPassword(id: String) -> Bool {
        var query = baseQuery(id: id)
        query[kSecReturnData as String] = false
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
    }

    static func deletePassword(id: String) {
        SecItemDelete(baseQuery(id: id) as CFDictionary)
    }
}

// MARK: - 持久化（主机列表 / RDP 证书信任）

enum RemoteHostsStore {
    private static let defaultsKey = "adb.remote.hosts"

    static func load() -> [RemoteHostRecord] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let records = try? JSONDecoder().decode([RemoteHostRecord].self, from: data) else {
            return []
        }
        return records
    }

    static func save(_ records: [RemoteHostRecord]) {
        guard let data = try? JSONEncoder().encode(records) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }
}

/// RDP 自签证书的首次信任/变更记录，按主机和端口保存证书 SHA-256 指纹。
enum RDPCertificateStore {
    private static let defaultsKey = "adb.remote.rdpCertificates"

    static func key(host: String, port: Int) -> String {
        let normalized = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(normalized):\(port)"
    }

    static func load(host: String, port: Int) -> String? {
        all()[key(host: host, port: port)]
    }

    static func save(sha256: String, host: String, port: Int) {
        var values = all()
        values[key(host: host, port: port)] = sha256
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        UserDefaults.standard.set(values, forKey: defaultsKey)
    }

    static func remove(host: String, port: Int) {
        var values = all()
        guard values.removeValue(forKey: key(host: host, port: port)) != nil else { return }
        UserDefaults.standard.set(values, forKey: defaultsKey)
    }

    private static func all() -> [String: String] {
        (UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String]) ?? [:]
    }
}
