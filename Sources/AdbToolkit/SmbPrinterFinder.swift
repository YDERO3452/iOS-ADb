import AMSMB2
import Foundation

/// 通过 SMB 共享类型枚举找出 Windows/电脑共享出来的打印队列（SHARE_INFO_1 type = 1）。
/// 免密先试 Guest 空密码，再试匿名，和 SMB 文件页的登录策略保持一致。
struct SmbSharedPrinter: Sendable, Hashable {
    let host: String
    let shareName: String
    let comment: String

    var displayName: String {
        if let cleaned = SmbDiscoveredName.clean(shareName, allowWhitespace: true) {
            return cleaned
        }
        return shareName
    }
}

enum SmbPrinterFinder {
    static func findPrinters(hosts: [String],
                             timeout: TimeInterval = 2.0,
                             concurrency: Int = 6,
                             isCancelled: @escaping @Sendable () -> Bool) async -> [SmbSharedPrinter] {
        let unique = Array(Set(hosts))
            .filter { SmbDiscoveredName.isIPv4($0) }
            .sorted()
        guard !unique.isEmpty else { return [] }
        var result: [SmbSharedPrinter] = []
        await withTaskGroup(of: [SmbSharedPrinter].self) { group in
            var iterator = unique.makeIterator()
            let limit = min(max(concurrency, 1), unique.count)
            for _ in 0..<limit {
                guard let host = iterator.next() else { break }
                group.addTask {
                    await findPrinters(on: host, timeout: timeout, isCancelled: isCancelled)
                }
            }
            while let found = await group.next() {
                if isCancelled() {
                    group.cancelAll()
                    break
                }
                result.append(contentsOf: found)
                if let host = iterator.next() {
                    group.addTask {
                        await findPrinters(on: host, timeout: timeout, isCancelled: isCancelled)
                    }
                }
            }
        }
        return result
    }

    private static func findPrinters(on host: String,
                                     timeout: TimeInterval,
                                     isCancelled: @escaping @Sendable () -> Bool) async -> [SmbSharedPrinter] {
        guard !isCancelled() else { return [] }
        var components = URLComponents()
        components.scheme = "smb"
        components.host = host
        components.path = "/"
        guard let url = components.url else { return [] }
        let attempts: [URLCredential?] = [
            URLCredential(user: "Guest", password: "", persistence: .none),
            nil,
        ]
        for credential in attempts {
            guard !isCancelled() else { return [] }
            guard let manager = SMB2Manager(url: url, domain: "", credential: credential) else {
                continue
            }
            manager.timeout = timeout
            do {
                let shares = try await withTimeout(seconds: timeout, isCancelled: isCancelled) {
                    try await manager.listShareInfos()
                }
                Task { try? await manager.disconnectShare(gracefully: true) }
                return shares
                    .filter { $0.kind == .printer }
                    .map {
                        SmbSharedPrinter(host: host, shareName: $0.name, comment: $0.comment)
                    }
            } catch {
                Task { try? await manager.disconnectShare(gracefully: true) }
                if isCancelled() { return [] }
            }
        }
        return []
    }

    /// 底层 libsmb2 调用不响应 Swift Task 取消，用竞速盒保证超时/取消立即返回。
    private static func withTimeout<T>(seconds: TimeInterval,
                                       isCancelled: @escaping @Sendable () -> Bool,
                                       operation: @escaping @Sendable () async throws -> T) async throws -> T {
        if isCancelled() { throw SmbConnectFailure.cancelled }
        let box = SmbConnectRaceBox<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                box.install(continuation)
                let op = Task {
                    do { box.succeed(try await operation()) }
                    catch { box.fail(error) }
                }
                box.setOperation(op)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds) {
                    box.timeout()
                }
            }
        } onCancel: {
            box.cancel()
        }
    }
}
