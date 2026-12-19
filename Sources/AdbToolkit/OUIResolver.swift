import Foundation

/// 局域网设备 MAC 厂商查询：IEEE MA-L（/24）OUI 前缀表随 App 资源打包。
/// 数据来自 silverwind/oui-data（BSD-2-Clause，见 LICENSE-OUI.txt），
/// 上游从 IEEE 公开 OUI 注册表生成；这里只保留 6 位前缀与厂商名。
enum OUIVendor {
    private static let lock = NSLock()
    private static var table: [String: String]?

    /// 接受 "AA:BB:CC:DD:EE:FF" / "AABBCCDDEEFF" 等写法，按前 3 字节查厂商。
    static func vendor(forMAC raw: String) -> String? {
        guard let prefix = normalizedPrefix(raw) else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if table == nil { table = loadTable() }
        return table?[prefix]
    }

    static func normalizedPrefix(_ raw: String) -> String? {
        let hex = String(raw.filter { $0.isHexDigit }).uppercased()
        guard hex.count >= 6 else { return nil }
        let prefix = String(hex.prefix(6))
        guard prefix.allSatisfy(\.isHexDigit) else { return nil }
        return prefix
    }

    private static func loadTable() -> [String: String] {
        guard let data = loadData(),
              let text = String(data: data, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        result.reserveCapacity(41000)
        for line in text.split(separator: "\n") {
            guard let tab = line.firstIndex(of: "\t") else { continue }
            let key = line[..<tab].uppercased()
            let value = String(line[line.index(after: tab)...])
            guard key.count == 6, !value.isEmpty else { continue }
            result[key] = value
        }
        return result
    }

    private static func loadData() -> Data? {
        var bundles: [Bundle] = [Bundle.main]
        if let resourceBundleURLs = Bundle.main.urls(
            forResourcesWithExtension: "bundle", subdirectory: nil) {
            for url in resourceBundleURLs {
                if let bundle = Bundle(url: url) { bundles.append(bundle) }
            }
        }
        for bundle in bundles {
            if let url = bundle.url(forResource: "oui", withExtension: "txt"),
               let data = try? Data(contentsOf: url) {
                return data
            }
        }
        #if SWIFT_PACKAGE
        if let url = Bundle.module.url(forResource: "oui", withExtension: "txt"),
           let data = try? Data(contentsOf: url) {
            return data
        }
        #endif
        return nil
    }
}
