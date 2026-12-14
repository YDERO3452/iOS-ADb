import Network

/// mDNS 解析出来的 endpoint 统一转成可连的 host 字符串。
/// ADBDeviceDiscovery 和 ADBServiceBrowser 以前各写一份 IPv4 字节拼接，
/// 修一边容易漏另一边。
enum NWEndpointHost {

    static func string(_ host: NWEndpoint.Host) -> String {
        switch host {
        case .ipv4(let address):
            let bytes = [UInt8](address.rawValue)
            guard bytes.count == 4 else { return "\(address)" }
            return "\(bytes[0]).\(bytes[1]).\(bytes[2]).\(bytes[3])"
        case .ipv6(let address):
            return "\(address)"
        default:
            return "\(host)"
        }
    }
}
