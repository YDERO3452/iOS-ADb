import Foundation

/// 为 ADB 认证请求签名并提供宿主机公钥。
protocol ADBSigningIdentity: Sendable {
    var keyOrigin: String { get }
    func publicKeyFingerprint() -> String
    func sign(token: Data) throws -> Data
    func adbPublicKey() throws -> Data
}
