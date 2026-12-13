import Foundation

struct BonjourSeeds: Sendable {
    var ips: [String] = []
    var denied: Bool = false
    var serviceCount: Int = 0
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

    private var browsers: [NetServiceBrowser] = []
    private var services: [NetService] = []
    private var addresses: Set<String> = []
    private var completion: ((BonjourSeeds) -> Void)?
    private var finished = false
    private var denied = false
    private var serviceCount = 0

    private let types = [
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

    static func harvest(timeout: TimeInterval = 2.0) async -> BonjourSeeds {
        await withCheckedContinuation { continuation in
            // NetServiceBrowser 依赖调用线程的 run loop，统一放到主线程创建
            DispatchQueue.main.async {
                let worker = BonjourHarvest()
                retain(worker)
                worker.start(timeout: timeout) { result in
                    release(worker)
                    continuation.resume(returning: result)
                }
            }
        }
    }

    private func start(timeout: TimeInterval, completion: @escaping (BonjourSeeds) -> Void) {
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
        completion?(BonjourSeeds(ips: Array(addresses), denied: denied, serviceCount: serviceCount))
        completion = nil
    }

    // MARK: - NetServiceBrowserDelegate

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        serviceCount += 1
        guard services.count < 40 else { return }
        service.delegate = self
        services.append(service)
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
        guard let dataList = sender.addresses else { return }
        for data in dataList {
            if let ip = Self.ipv4(from: data) {
                addresses.insert(ip)
            }
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        // 解析失败就跳过，单播与端口探测仍然覆盖
    }

    private static func ipv4(from data: Data) -> String? {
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
