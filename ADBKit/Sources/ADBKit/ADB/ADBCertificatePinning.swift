import CryptoKit
import Foundation
import Security
import os

/// 设备 TLS 证书指纹计算。指纹是 leaf 证书 DER 的 SHA-256，小写十六进制。
public enum ADBCertificatePin {
    public static func sha256Fingerprint(of certificate: SecCertificate) -> String {
        let der = SecCertificateCopyData(certificate) as Data
        return hexSHA256(der)
    }

    public static func sha256Fingerprint(of trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              let leaf = chain.first else { return nil }
        return sha256Fingerprint(of: leaf)
    }

    static func sha256Fingerprint(of secTrust: sec_trust_t) -> String? {
        let trust = sec_trust_copy_ref(secTrust).takeRetainedValue()
        return sha256Fingerprint(of: trust)
    }

    static func hexSHA256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// 调试端口（adbd）TLS 服务端证书指纹，按归一化 host 存 Keychain。
/// 只存本机，不随备份迁移：换机后应重新配对，而不是继承旧信任。
/// 键只含 host 不含端口/服务名：无线调试端口每次开关都会变，mDNS 实例名也会变，
/// 同一台设备的调试证书在 IP 不变时是稳定的。
public enum ADBServerIdentityStore {
    private static let service = "com.iadb.adb.server-identity"
    private static let log = Logger(subsystem: "com.iadb.adbcore", category: "pin")

    static func normalizedHost(_ host: String) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutZone = trimmed.split(separator: "%").first.map(String.init) ?? trimmed
        return withoutZone.lowercased()
    }

    public static func fingerprint(for host: String) throws -> String? {
        let account = normalizedHost(host)
        guard !account.isEmpty else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess:
            guard let data = item as? Data,
                  let value = String(data: data, encoding: .utf8),
                  !value.isEmpty else {
                throw ADBError.cryptoError("Keychain 里的设备证书指纹记录已损坏")
            }
            return value
        case errSecItemNotFound:
            return nil
        default:
            throw ADBError.cryptoError("读取设备证书指纹失败 (Keychain status: \(status))")
        }
    }

    public static func save(fingerprint: String, for host: String) throws {
        let account = normalizedHost(host)
        guard !account.isEmpty else {
            throw ADBError.cryptoError("设备地址为空，无法保存证书指纹")
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let data = Data(fingerprint.utf8)
        let update: [String: Any] = [kSecValueData as String: data]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw ADBError.cryptoError("保存设备证书指纹失败 (Keychain status: \(addStatus))")
            }
        } else if updateStatus != errSecSuccess {
            throw ADBError.cryptoError("更新设备证书指纹失败 (Keychain status: \(updateStatus))")
        }
        log.info("PIN saved host=\(account, privacy: .private(mask: .hash)) fingerprint=\(fingerprint, privacy: .private(mask: .hash))")
    }

    /// 删除单台设备（按归一化 host）的证书指纹。配对成功后必须清掉旧记录，
    /// 让后续首次连接调试端口时重新走 TOFU，避免拿配对端口临时证书误判身份变化。
    public static func delete(for host: String) throws {
        let account = normalizedHost(host)
        guard !account.isEmpty else {
            throw ADBError.cryptoError("设备地址为空，无法清除证书指纹")
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ADBError.cryptoError("清除设备证书指纹失败 (Keychain status: \(status))")
        }
        log.info("PIN deleted host=\(account, privacy: .private(mask: .hash))")
    }

    public static func deleteAll() throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw ADBError.cryptoError("清除设备证书指纹失败 (Keychain status: \(status))")
        }
    }
}
