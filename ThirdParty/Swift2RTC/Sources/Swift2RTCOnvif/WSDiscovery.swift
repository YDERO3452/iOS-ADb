import Darwin
import Foundation

/// Finds the cameras on this network; empty when none answered in time
public protocol DeviceDiscovery: AnyObject {
    /// The cameras that answered within `timeout` seconds, one entry per device
    func discover(timeout: TimeInterval) async throws -> [DiscoveredDevice]
}

/// Why a search could not run
public enum DiscoveryError: Error, Equatable, Sendable {
    /// The system refused to send the multicast probe. On iOS the app lacks the multicast networking entitlement
    /// (`com.apple.developer.networking.multicast`, granted by Apple on request), or Local Network access is off.
    case multicastNotPermitted
}

/// The WS-Discovery Probe and its ProbeMatches
public enum WSDiscoveryMessages {
    /// The name of a camera whose scopes name none
    public static let defaultName = "ONVIF Camera"
    /// The hardware of a camera whose scopes name none
    public static let defaultHardware = "Network Camera"

    /// A Probe for NetworkVideoTransmitter (every ONVIF camera)
    public static func probe(messageId: String = "urn:uuid:\(UUID().uuidString.lowercased())") -> String {
        """
        <?xml version="1.0" encoding="utf-8"?>
        <e:Envelope xmlns:e="http://www.w3.org/2003/05/soap-envelope" xmlns:w="http://schemas.xmlsoap.org/ws/2004/08/addressing" xmlns:d="http://schemas.xmlsoap.org/ws/2005/04/discovery" xmlns:dn="http://www.onvif.org/ver10/network/wsdl">
          <e:Header>
            <w:MessageID>\(messageId)</w:MessageID>
            <w:To>urn:schemas-xmlsoap-org:ws:2005:04:discovery</w:To>
            <w:Action>http://schemas.xmlsoap.org/ws/2005/04/discovery/Probe</w:Action>
          </e:Header>
          <e:Body>
            <d:Probe>
              <d:Types>dn:NetworkVideoTransmitter</d:Types>
            </d:Probe>
          </e:Body>
        </e:Envelope>
        """
    }

    /// The cameras in a ProbeMatches answer: the first HTTP address of XAddrs (IPv4 preferred), the name and hardware
    /// from the onvif:// scopes (URL-decoded; "ONVIF Camera" / "Network Camera" without), port 80 by default. Not XML or
    /// no match: empty.
    public static func parse(_ text: String) -> [DiscoveredDevice] {
        guard let xml = try? SoapXML.parse(text) else { return [] }
        return xml.descendants("ProbeMatch").compactMap { match in
            let addresses = (match.child("XAddrs")?.text ?? "").split(whereSeparator: \.isWhitespace).compactMap { address -> URLComponents? in
                guard let components = URLComponents(string: String(address)), components.scheme?.lowercased() == "http", components.host?.isEmpty == false else { return nil }
                return components
            }
            guard let uri = addresses.first(where: { !($0.host ?? "").contains(":") }) ?? addresses.first, let host = uri.host else { return nil }
            let scopes = (match.child("Scopes")?.text ?? "").split(whereSeparator: \.isWhitespace).map(String.init)
            let scope = { (kind: String) -> String? in
                guard let entry = scopes.first(where: { $0.contains("/\(kind)/") }), let range = entry.range(of: "/\(kind)/") else { return nil }
                let raw = String(entry[range.upperBound...])
                let value = raw.removingPercentEncoding ?? raw
                return value.trimmingCharacters(in: .whitespaces).isEmpty ? nil : value
            }
            let endpoint = match.path("EndpointReference", "Address")?.text ?? ""
            let url = uri.string ?? ""
            return DiscoveredDevice(endpoint: endpoint.isEmpty ? url : endpoint, name: scope("name") ?? defaultName, hardware: scope("hardware") ?? defaultHardware,
                                    host: host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")), port: uri.port ?? 80, deviceURL: url)
        }
    }
}

/// WS-Discovery over UDP: the Probe to 239.255.255.250:3702 (sent twice, UDP may drop one), then every ProbeMatch until
/// the timeout, one entry per device. Answers from addresses `accept` refuses (for example outside the device's
/// subnets, `LocalNetwork.allowsFromAnyThread`) are ignored, by sender and by address. `target` is a unicast responder
/// in tests.
///
/// On an iPhone, sending multicast needs the multicast networking entitlement (iOS 14+; the Simulator does not enforce
/// it) and the user's Local Network permission. Without them `sendto` fails and the search throws
/// `DiscoveryError.multicastNotPermitted`: the caller can then ask for the address by hand.
public final class WSDiscovery: DeviceDiscovery, Sendable {
    /// The WS-Discovery multicast group
    public static let multicastAddress = "239.255.255.250"
    /// The WS-Discovery port
    public static let port: UInt16 = 3702
    /// A good default for `discover(timeout:)`
    public static let defaultTimeout: TimeInterval = 3

    private let accept: @Sendable (InetAddress) -> Bool
    private let target: (host: String, port: UInt16)
    private let logger: any Swift2RTCLogger

    /// - Parameters:
    ///   - accept: which senders and advertised addresses count
    ///   - target: where the probe goes (the multicast group by default)
    ///   - logger: where a refused probe is reported
    public init(accept: @escaping @Sendable (InetAddress) -> Bool, target: (host: String, port: UInt16) = (WSDiscovery.multicastAddress, WSDiscovery.port),
                logger: any Swift2RTCLogger = NoopLogger()) {
        self.accept = accept
        self.target = target
        self.logger = logger
    }

    public func discover(timeout: TimeInterval) async throws -> [DiscoveredDevice] {
        let accept = accept
        let target = target
        let logger = logger
        let probe = Data(WSDiscoveryMessages.probe().utf8)
        return try await Task.detached {
            try Self.run(probe: probe, target: target, timeout: timeout, accept: accept, logger: logger)
        }.value
    }

    /// Unicast sweep for a list of IPv4 addresses on one UDP socket (bound to 3702 when possible, else an ephemeral
    /// port), sending the Probe twice to every target and collecting ProbeMatches until `timeout`. Each answer is
    /// matched to the target address that sent it; if the camera's XAddrs named another host (other interface, 0.0.0.0
    /// or a hostname), the device host/deviceURL is rewritten to that target host. No multicast entitlement is needed.
    /// `isCancelled` stops the blocking loop early.
    public static func discoverUnicast(targets: [InetAddress], timeout: TimeInterval,
                                       accept: @escaping @Sendable (InetAddress) -> Bool = { _ in true },
                                       isCancelled: @escaping @Sendable () -> Bool = { false }) async -> [DiscoveredDevice] {
        let probe = Data(WSDiscoveryMessages.probe().utf8)
        return await Task.detached {
            Self.runUnicast(probe: probe, targets: targets, timeout: timeout, accept: accept, isCancelled: isCancelled)
        }.value
    }

    private static func runUnicast(probe: Data, targets: [InetAddress], timeout: TimeInterval,
                                   accept: (InetAddress) -> Bool, isCancelled: () -> Bool) -> [DiscoveredDevice] {
        var seenTargets = Set<InetAddress>()
        let addresses = targets.filter { $0.isV4 && seenTargets.insert($0).inserted }
        guard !addresses.isEmpty else { return [] }
        let targetSet = Set(addresses)
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return [] }
        defer { close(fd) }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var recvBuffer: Int32 = 256 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &recvBuffer, socklen_t(MemoryLayout<Int32>.size))

        // Prefer port 3702 so cameras that answer to that port also reach us; fall back to an ephemeral port.
        var bound = false
        for localPort in [port, UInt16(0)] {
            var local = sockaddr_in()
            local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            local.sin_family = sa_family_t(AF_INET)
            local.sin_port = localPort.bigEndian
            local.sin_addr.s_addr = INADDR_ANY
            let rc: Int32 = withUnsafePointer(to: &local) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if rc == 0 { bound = true; break }
        }
        guard bound else { return [] }

        for address in addresses {
            if isCancelled() { return [] }
            var storage = sockaddr_storage()
            let length = socketAddress(address, port: port, into: &storage)
            for _ in 0..<2 {
                _ = probe.withUnsafeBytes { buffer in
                    withUnsafePointer(to: &storage) { pointer in
                        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(fd, buffer.baseAddress, buffer.count, 0, $0, length)
                        }
                    }
                }
            }
        }

        var found: [String: DiscoveredDevice] = [:]
        var order: [String] = []
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while Date() < deadline {
            if isCancelled() { break }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = Int32(max(0, min(100, deadline.timeIntervalSinceNow * 1000)))
            guard poll(&descriptor, 1, wait) > 0 else { continue }
            var sender = sockaddr_storage()
            var senderLength = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(fd, &buffer, buffer.count, 0, $0, &senderLength)
                }
            }
            guard count > 0 else { continue }
            let from = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { InterfaceSubnets.ipAddress($0) }
            }
            guard let from, targetSet.contains(from), accept(from) else { continue }
            let senderHost = from.description
            let reference = "http://\(senderHost)/"
            for raw in WSDiscoveryMessages.parse(String(decoding: buffer[0..<count], as: UTF8.self)) {
                var device = raw
                device.host = senderHost
                device.deviceURL = OnvifURLs.onHost(raw.deviceURL, reference: reference)
                let key = "\(senderHost)|\(device.endpoint)"
                if found[key] == nil {
                    found[key] = device
                    order.append(key)
                }
            }
        }
        return order.compactMap { found[$0] }
    }

    private static func socketAddress(_ address: InetAddress, port: UInt16, into storage: inout sockaddr_storage) -> socklen_t {
        withUnsafeMutablePointer(to: &storage) { pointer in
            pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { v4 in
                v4.pointee.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                v4.pointee.sin_family = sa_family_t(AF_INET)
                v4.pointee.sin_port = port.bigEndian
                withUnsafeMutableBytes(of: &v4.pointee.sin_addr) { $0.copyBytes(from: address.bytes) }
                return socklen_t(MemoryLayout<sockaddr_in>.size)
            }
        }
    }

    private static func run(probe: Data, target: (host: String, port: UInt16), timeout: TimeInterval, accept: (InetAddress) -> Bool,
                            logger: any Swift2RTCLogger) throws -> [DiscoveredDevice] {
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw DiscoveryError.multicastNotPermitted }
        defer { close(fd) }
        // Cameras answer on the local link only
        var ttl: UInt8 = 1
        setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, socklen_t(MemoryLayout<UInt8>.size))
        var destination = sockaddr_in()
        destination.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        destination.sin_family = sa_family_t(AF_INET)
        destination.sin_port = target.port.bigEndian
        inet_pton(AF_INET, target.host, &destination.sin_addr)
        var sent = 0
        for _ in 0..<2 {
            let result = probe.withUnsafeBytes { buffer in
                withUnsafePointer(to: &destination) { pointer in
                    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, buffer.baseAddress, buffer.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                }
            }
            if result >= 0 { sent += 1 }
        }
        guard sent > 0 else {
            logger.log(.info, "Camera discovery: probe refused (errno \(errno))")
            throw DiscoveryError.multicastNotPermitted
        }
        var found: [String: DiscoveredDevice] = [:]
        var order: [String] = []
        let deadline = Date().addingTimeInterval(timeout)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while Date() < deadline {
            try Task.checkCancellation()
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let wait = Int32(max(0, min(250, deadline.timeIntervalSinceNow * 1000)))
            guard poll(&descriptor, 1, wait) > 0 else { continue }
            var sender = sockaddr_storage()
            var length = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let count = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) }
            }
            guard count > 0 else { continue }
            let from = withUnsafeMutablePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { InterfaceSubnets.ipAddress($0) }
            }
            guard let from, accept(from) else { continue }
            for device in WSDiscoveryMessages.parse(String(decoding: buffer[0..<count], as: UTF8.self)) {
                if let literal = InetAddress(device.host), !accept(literal) { continue }
                if found[device.endpoint] == nil, !found.values.contains(where: { $0.deviceURL == device.deviceURL }) {
                    found[device.endpoint] = device
                    order.append(device.endpoint)
                }
            }
        }
        return order.compactMap { found[$0] }
    }
}
