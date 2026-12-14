import Foundation

/// 文件传输进度（字节）。
public struct TransferProgress: Equatable, Sendable {
    public let completedUnits: Int64
    public let totalUnits: Int64?
}

/// shell v2 的输出包或退出码。
public enum ShellEvent: Equatable, Sendable {
    case stdout(Data)
    case stderr(Data)
    case exit(Int32)
}

/// 转义成可直接拼进 `adb shell` 命令行的单引号字面量。
///
/// ADB 的 `shell` 服务把参数原样交给设备上的 `sh -c` 执行，所以任何用户可控的
/// 路径、包名都必须先过这里，否则可以注入 `;`、`&&`、`$()` 之类的内容。
public func adbShellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// 管理 ADB 连接并提供设备操作。
/// @unchecked Sendable：nextLocalId 由 idLock 保护，banner/maxData 由 metadataLock 保护；
/// router/transport/identity 自身线程安全；connect 与 disconnect 由调用方串行化。
public final class ADBClient: @unchecked Sendable {
    private struct ConnectionMetadata: Sendable {
        var banner = ""
        var maxData: UInt32 = 4_096
    }

    private static let syncChunkSize = 64 * 1024
    private static let maximumShellOutputSize = 8 * 1024 * 1024
    public static let maximumInMemoryTransferSize = 64 * 1024 * 1024

    private let transport: any ADBClientTransport
    private let router: ADBMessageRouter
    private let identity: any ADBSigningIdentity
    private var nextLocalId: UInt32 = 1
    private let idLock = NSLock()
    private let metadataLock = NSLock()
    private var metadata = ConnectionMetadata()

    public var deviceBanner: String { metadataLock.withLock { metadata.banner } }
    public var maxData: UInt32 { metadataLock.withLock { metadata.maxData } }

    /// 设备 CNXN banner 里的 `features=...` 是否包含 shell_v2。
    /// 老 adbd 会忽略未知的 shell 服务参数并继续跑普通 PTY，直接发 v2 包会把输入弄坏。
    public var supportsShellV2: Bool {
        Self.bannerFeatures(deviceBanner).contains("shell_v2")
    }

    static func bannerFeatures(_ banner: String) -> Set<String> {
        guard let range = banner.range(of: "features=") else { return [] }
        let rest = banner[range.upperBound...]
        let list = rest.split(whereSeparator: { $0 == ";" || $0 == "\0" || $0.isWhitespace }).first ?? ""
        return Set(list.split(separator: ",").map(String.init))
    }

    public var isConnected: Bool { transport.isConnected }

    /// 本次连接首次记录 TOFU 证书指纹时非空；界面据此提示用户确认设备身份。
    public private(set) var firstUseServerCertificateFingerprint: String?

    /// 用已保存的 ADB 密钥和 TLS 传输创建客户端。
    public convenience init() throws {
        let crypto = try ADBCrypto()
        let transport = ADBTransportSTLS(identity: try crypto.tlsIdentity())
        self.init(transport: transport, identity: crypto)
    }

    init(transport: any ADBClientTransport, identity: any ADBSigningIdentity) {
        self.identity = identity
        self.transport = transport
        self.router = ADBMessageRouter(transport: transport)
    }

    deinit {
        transport.disconnect()
    }

    /// 转义单个 Android shell 命令参数。
    public static func shellQuote(_ value: String) -> String {
        adbShellQuote(value)
    }

    /// 连接设备并完成协议握手。
    /// 服务端 TLS 证书指纹由 ADBServerIdentityStore 校验（TOFU）。
    public func connect(host: String, port: UInt16 = 5555) async throws {
        await router.reset()
        metadataLock.withLock { metadata = ConnectionMetadata() }
        firstUseServerCertificateFingerprint = nil
        let keyOrigin = identity.keyOrigin
        let fingerprint = identity.publicKeyFingerprint()
        ADBCrypto.log.info("CONNECT start host=\(host, privacy: .private(mask: .hash)): highly private endpoint")
        ADBCrypto.log.debug(
            "CONNECT identity origin=\(keyOrigin, privacy: .public) fingerprint=\(fingerprint, privacy: .private(mask: .hash))"
        )

        do {
            try await transport.connect(host: host, port: port, timeout: 15)
            try await transport.sendMessage(.connectMessage())

            let response = try await transport.receiveMessage(timeout: 15)
            switch response.commandType {
            case .stls:
                try await handleSTLS()
            case .connect:
                handleConnectResponse(response)
            case .auth:
                try await handleAuth(response)
            default:
                throw ADBError.protocolError(
                    "Expected STLS/CNXN/AUTH, got \(String(format: "0x%08X", response.command))"
                )
            }
            // 整条握手成功后再落盘首次指纹，避免把失败连接里的中间人写进信任表
            try transport.commitServerCertificatePin()
            firstUseServerCertificateFingerprint = transport.consumedFirstUseCertificateFingerprint()
        } catch {
            transport.disconnect()
            metadataLock.withLock { metadata = ConnectionMetadata() }
            await router.shutdown(error: error)
            throw error
        }
    }

    private func handleSTLS() async throws {
        try await transport.sendMessage(.stlsMessage())
        try await transport.upgradeToTLS()

        let response = try await transport.receiveMessage(timeout: 30)
        switch response.commandType {
        case .connect:
            handleConnectResponse(response)
        case .auth:
            try await handleAuth(response)
        default:
            throw ADBError.protocolError(
                "Expected CNXN/AUTH after TLS, got \(String(format: "0x%08X", response.command))"
            )
        }
    }

    /// 关闭传输并等待流路由器停止。
    public func disconnect() async {
        transport.disconnect()
        metadataLock.withLock { metadata = ConnectionMetadata() }
        await router.shutdown()
    }

    private func handleAuth(_ authMessage: ADBMessage) async throws {
        guard authMessage.commandType == .auth,
              authMessage.arg0 == ADBAuthType.token.rawValue else {
            throw ADBError.protocolError("Expected AUTH TOKEN challenge")
        }

        try await transport.sendMessage(.authSignature(try identity.sign(token: authMessage.data)))
        let signResponse = try await transport.receiveMessage(timeout: 5)
        if signResponse.commandType == .connect {
            handleConnectResponse(signResponse)
            return
        }
        guard signResponse.commandType == .auth,
              signResponse.arg0 == ADBAuthType.token.rawValue else {
            throw ADBError.protocolError("Expected CNXN or AUTH TOKEN after signature")
        }

        try await transport.sendMessage(.authRSAPublicKey(try identity.adbPublicKey()))
        let acceptResponse = try await transport.receiveMessage(timeout: 60)
        guard acceptResponse.commandType == .connect else {
            throw ADBError.authenticationFailed
        }
        handleConnectResponse(acceptResponse)
    }

    private func handleConnectResponse(_ message: ADBMessage) {
        metadataLock.withLock {
            metadata.maxData = message.arg1
            metadata.banner = message.dataString?.trimmingCharacters(in: .controlCharacters) ?? ""
        }
    }

    private func allocateLocalId() -> UInt32 {
        idLock.withLock {
            let id = nextLocalId
            nextLocalId &+= 1
            if nextLocalId == 0 { nextLocalId = 1 }
            return id
        }
    }

    /// 为 ADB 服务打开一条逻辑流。
    public func openStream(destination: String, timeout: TimeInterval = 15) async throws -> ADBStream {
        try Task.checkCancellation()
        let localId = allocateLocalId()
        let inbox = try await router.register(localId: localId)

        do {
            try await transport.sendMessage(.openMessage(localId: localId, destination: destination))
            while true {
                let response = try await inbox.next(timeout: timeout)
                switch response.commandType {
                case .ready:
                    guard response.arg0 != 0 else {
                        throw ADBError.protocolError("ADB accepted a stream with remote id 0")
                    }
                    return ADBStream(
                        localId: localId,
                        remoteId: response.arg0,
                        transport: transport,
                        router: router,
                        inbox: inbox,
                        maxData: maxData
                    )
                case .close:

                    if response.arg0 != 0 {
                        // 流已被拒绝，回一条 CLSE 只是协议收尾，发送失败不影响把拒绝错误抛给上层
                        try? await transport.sendMessage(
                            .closeMessage(localId: localId, remoteId: response.arg0)
                        )
                    }
                    throw ADBError.commandFailed("Stream rejected for: \(destination)")
                default:
                    throw ADBError.protocolError(
                        "Expected OKAY, got \(String(format: "0x%08X", response.command))"
                    )
                }
            }
        } catch {
            await router.unregister(localId: localId, error: error)
            throw error
        }
    }

}

extension ADBClient {

    /// 执行 shell v2 命令并返回文本输出。
    public func shell(_ command: String, timeout: TimeInterval? = nil) async throws -> String {
        try await shellV2(command, timeout: timeout)
    }

    /// 执行 shell v2 命令，流式返回 stdout、stderr 和退出码。
    public func openShellCommand(
        _ command: String
    ) async throws -> AsyncThrowingStream<ShellEvent, Error> {
        let stream = try await openStream(destination: "shell,v2,raw:\(command)")
        return shellV2EventStream(stream)
    }

    private func shellV2EventStream(
        _ stream: ADBStream
    ) -> AsyncThrowingStream<ShellEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                let decoder = ShellV2Decoder()
                var emittedBytes = 0
                do {
                    while true {
                        try Task.checkCancellation()
                        let message = try await stream.readMessage()
                        switch message.commandType {
                        case .write:
                            try await stream.sendReady()
                            decoder.append(message.data)
                            for packet in try decoder.takePackets() {
                                switch packet.id {
                                case .stdout, .stderr:
                                    guard packet.data.count <= Self.maximumShellOutputSize - emittedBytes else {
                                        throw ADBError.commandFailed("Command output exceeded the 8 MiB safety limit")
                                    }
                                    emittedBytes += packet.data.count
                                    continuation.yield(packet.id == .stdout ? .stdout(packet.data) : .stderr(packet.data))
                                case .exit:
                                    guard let code = packet.exitCode,
                                          let exitCode = Int32(exactly: code) else {
                                        throw ADBError.protocolError("Malformed shell v2 EXIT packet")
                                    }
                                    continuation.yield(.exit(exitCode))
                                    try await stream.close()
                                    continuation.finish()
                                    return
                                default:
                                    continue
                                }
                            }
                        case .close:
                            await stream.acknowledgeRemoteClose()
                            throw ADBError.protocolError("shell,v2 closed without an EXIT packet")
                        default:
                            continue
                        }
                    }
                } catch is CancellationError {
                    // 取消/出错时关闭流做清理，关闭失败由流自身的断开状态兜底
                    try? await stream.close()
                    continuation.finish()
                } catch {
                    try? await stream.close()
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func shellV2(_ command: String, timeout: TimeInterval? = nil) async throws -> String {
        let stream = try await openStream(destination: "shell,v2,raw:\(command)")
        return try await shellV2(over: stream, timeout: timeout)
    }

    private func shellV2(over stream: ADBStream, timeout: TimeInterval? = nil) async throws -> String {
        let decoder = ShellV2Decoder()
        var output = Data()
        var exitCode: Int?

        do {
            while exitCode == nil {
                try Task.checkCancellation()
                let message = try await stream.readMessage(timeout: timeout)
                switch message.commandType {
                case .write:
                    try await stream.sendReady()
                    decoder.append(message.data)
                    for packet in try decoder.takePackets() {
                        switch packet.id {
                        case .stdout, .stderr:
                            try appendShellOutput(packet.data, to: &output)
                        case .exit:
                            guard let code = packet.exitCode else {
                                throw ADBError.protocolError("Malformed shell v2 EXIT packet")
                            }
                            exitCode = code
                        default:
                            continue
                        }
                    }
                case .close:
                    await stream.acknowledgeRemoteClose()
                    throw ADBError.protocolError("shell,v2 closed without an EXIT packet")
                default:
                    continue
                }
            }

            try await stream.close()
            let text = decodeShellOutput(output)
            guard exitCode == 0 else {
                let detail = text.isEmpty ? "No output" : text
                throw ADBError.commandFailed("Exit status \(exitCode ?? -1): \(detail)")
            }
            return text
        } catch {
            // 失败路径关闭流做清理，原始错误继续向上抛
            try? await stream.close()
            throw error
        }
    }

    private func appendShellOutput(_ chunk: Data, to output: inout Data) throws {
        guard chunk.count <= Self.maximumShellOutputSize,
              output.count <= Self.maximumShellOutputSize - chunk.count else {
            throw ADBError.commandFailed(
                "Command output exceeded the \(Self.maximumShellOutputSize / 1_048_576) MiB safety limit"
            )
        }
        output.append(chunk)
    }

    private func decodeShellOutput(_ data: Data) -> String {
        (String(data: data, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

}

extension ADBClient {

    public func getDeviceProperty(_ property: String) async throws -> String {
        try await shell("getprop \(adbShellQuote(property))")
    }

    public func getAndroidVersion() async throws -> String {
        try await getDeviceProperty("ro.build.version.release")
    }

    public func getSDKVersion() async throws -> String {
        try await getDeviceProperty("ro.build.version.sdk")
    }

    public func getBatteryLevel() async throws -> String {
        try await shell("dumpsys battery | grep level")
    }

    public func getDeviceSerial() async throws -> String {
        try await getDeviceProperty("ro.serialno")
    }

    public func listPackages(includeSystem: Bool = false) async throws -> [String] {
        let flag = includeSystem ? "" : "-3"
        let output = try await shell("pm list packages \(flag)")
        return output.components(separatedBy: "\n")
            .compactMap { line in
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("package:") else { return nil }
                return String(trimmed.dropFirst("package:".count))
            }
            .sorted()
    }

    public func uninstallPackage(_ packageName: String, keepData: Bool = false) async throws -> String {
        let flag = keepData ? "-k " : ""
        return try await shell("pm uninstall \(flag)\(adbShellQuote(packageName))")
    }

    public func forceStopApp(_ packageName: String) async throws {
        _ = try await shell("am force-stop \(adbShellQuote(packageName))")
    }

    public func clearAppData(_ packageName: String) async throws -> String {
        try await shell("pm clear \(adbShellQuote(packageName))")
    }

}

extension ADBClient {

    /// 通过 SYNC LIST_V2 二进制协议读取目录。
    public func listDirectoryEntries(_ path: String) async throws -> [FileEntry] {
        let stream = try await openStream(destination: "sync:")
        do {
            let pathData = Data(path.utf8)
            try await sendServiceBytes(
                SyncFrame.encoded(id: .statV2, value: UInt32(pathData.count), data: pathData),
                over: stream
            )

            let stat = try await receiveStatV2(over: stream, decoder: SyncStatV2Decoder())
            guard stat.error == 0 else {
                throw ADBError.fileTransferFailed(
                    Self.syncErrnoDescription(stat.error, operation: "Open", path: path)
                )
            }
            guard stat.mode & 0o170000 == 0o040000 else {
                throw ADBError.fileTransferFailed("Not a directory: \(path)")
            }
            try await verifyDirectoryAccess(path)

            try await sendServiceBytes(
                SyncFrame.encoded(id: .listV2, value: UInt32(pathData.count), data: pathData),
                over: stream
            )

            let decoder = SyncDirectoryV2Decoder()
            var entries: [FileEntry] = []
            while true {
                try Task.checkCancellation()
                switch try await receiveDirectoryRecord(over: stream, decoder: decoder) {
                case .entry(let mode, let size, let modificationTime, let nameData):
                    let name = String(decoding: nameData, as: UTF8.self)
                    guard name != ".", name != ".." else { continue }
                    entries.append(
                        Self.fileEntry(
                            name: name,
                            parentPath: path,
                            mode: mode,
                            size: size,
                            modificationTime: modificationTime
                        )
                    )
                case .done:
                    try await stream.close()
                    return entries
                case .failure(let message):
                    throw ADBError.fileTransferFailed(message)
                }
            }
        } catch {
            try? await stream.close()
            throw error
        }
    }

    private func verifyDirectoryAccess(_ path: String) async throws {
        let quotedPath = adbShellQuote(path)
        do {
            _ = try await shell("test -r \(quotedPath) && test -x \(quotedPath) || exit 13")
        } catch ADBError.commandFailed(let message)
            where message.hasPrefix("Exit status 13:") {
            throw ADBError.fileTransferFailed("Open failed for \(path): Permission denied")
        }
    }

    /// 把本地文件传到设备，不整包载入内存。
    public func pushFile(from localURL: URL, to remotePath: String, mode: UInt32 = 0o644) async throws {
        try await pushFile(from: localURL, to: remotePath, mode: mode) { _ in }
    }

    public func pushFile(
        from localURL: URL,
        to remotePath: String,
        mode: UInt32 = 0o644,
        progress: @Sendable (TransferProgress) async -> Void
    ) async throws {
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        let totalUnits = try? localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize.map(Int64.init)
        try await pushContent(to: remotePath, mode: mode, totalUnits: totalUnits ?? nil, progress: progress) {
            try handle.read(upToCount: Self.syncChunkSize)
        }
    }

    public func pushData(_ data: Data, to remotePath: String, mode: UInt32 = 0o644) async throws {
        var offset = 0
        try await pushContent(to: remotePath, mode: mode, totalUnits: Int64(data.count), progress: { _ in }) {
            guard offset < data.count else { return nil }
            let end = min(offset + Self.syncChunkSize, data.count)
            defer { offset = end }
            return Data(data[offset..<end])
        }
    }

    private func pushContent(
        to remotePath: String,
        mode: UInt32,
        totalUnits: Int64?,
        progress: @Sendable (TransferProgress) async -> Void,
        nextChunk: () throws -> Data?
    ) async throws {
        let stream = try await openStream(destination: "sync:")
        do {
            let pathAndMode = Data("\(remotePath),\(mode)".utf8)
            try await sendServiceBytes(
                SyncFrame.encoded(id: .send, value: UInt32(pathAndMode.count), data: pathAndMode),
                over: stream
            )

            var completedUnits: Int64 = 0
            var lastProgressAt = Date.distantPast
            while let chunk = try nextChunk(), !chunk.isEmpty {
                try Task.checkCancellation()
                guard chunk.count <= Self.syncChunkSize else {
                    throw ADBError.protocolError("SYNC DATA chunk exceeds 64 KiB")
                }
                try await sendServiceBytes(
                    SyncFrame.encoded(id: .data, value: UInt32(chunk.count), data: chunk),
                    over: stream
                )
                completedUnits += Int64(chunk.count)
                if Date().timeIntervalSince(lastProgressAt) >= 0.1 {
                    lastProgressAt = Date()
                    await progress(TransferProgress(
                        completedUnits: completedUnits,
                        totalUnits: totalUnits
                    ))
                }
            }

            let modificationTime = UInt32(clamping: Int(Date().timeIntervalSince1970))
            try await sendServiceBytes(
                SyncFrame.encoded(id: .done, value: modificationTime),
                over: stream
            )

            let decoder = SyncFrameDecoder()
            let response = try await receiveSyncFrame(over: stream, decoder: decoder)
            switch response.id {
            case .okay:
                try await stream.close()
            case .fail:
                throw ADBError.fileTransferFailed(response.text ?? "Unknown sync error")
            default:
                throw ADBError.protocolError("Expected SYNC OKAY/FAIL after DONE")
            }
        } catch {
            try? await stream.close()
            throw error
        }
    }

    public func pullFile(
        remotePath: String,
        maximumBytes: Int = ADBClient.maximumInMemoryTransferSize
    ) async throws -> Data {
        guard maximumBytes > 0, maximumBytes <= Self.maximumInMemoryTransferSize else {
            throw ADBError.fileTransferFailed("Invalid in-memory transfer limit")
        }
        var result = Data()
        try await pullContent(from: remotePath) { chunk in
            guard result.count <= maximumBytes - chunk.count else {
                throw ADBError.fileTransferFailed(
                    "File exceeds the \(maximumBytes / 1_048_576) MiB "
                        + "in-memory limit; use streaming download"
                )
            }
            result.append(chunk)
        }
        return result
    }

    /// 等价于 PC 上的 `adb install`：走 `exec:pm install -S <size>` 直接把 APK 字节喂给 pm，
    /// 不在设备上落临时文件，绕开 /data/local/tmp 与 /sdcard 的权限差异。
    public func installApkStreaming(_ apk: Data, flags: String = "-r") async throws -> String {
        let stream = try await openStream(destination: "exec:pm install \(flags) -S \(apk.count)")
        do {
            try await sendServiceBytes(apk, over: stream)
            return try await readInstallOutput(stream)
        } catch {
            try? await stream.close()
            throw error
        }
    }

    /// 从磁盘分片读，不把整个 APK 读进内存；200MB 的包也不会占主线程或堆。
    public func installApkStreaming(apkURL: URL, flags: String = "-r") async throws -> String {
        let attrs = try FileManager.default.attributesOfItem(atPath: apkURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw ADBError.fileTransferFailed("APK 是空文件")
        }
        let stream = try await openStream(destination: "exec:pm install \(flags) -S \(size)")
        do {
            let handle = try FileHandle(forReadingFrom: apkURL)
            defer { try? handle.close() }
            var remaining = size
            while remaining > 0 {
                try Task.checkCancellation()
                let want = Int(min(remaining, 1_048_576))
                let chunk = try handle.read(upToCount: want) ?? Data()
                guard !chunk.isEmpty else { break }
                try await sendServiceBytes(chunk, over: stream)
                remaining -= Int64(chunk.count)
            }
            // 文件在读取过程中被截断（iCloud 正在下载、外部文件被改）时，
            // pm 还在等剩下的字节；这里不能进 readInstallOutput 等满 600 秒。
            guard remaining == 0 else {
                try? await stream.close()
                throw ADBError.fileTransferFailed(
                    "APK 文件读取提前结束，还差 \(remaining) 字节；请等文件下载完整后重试"
                )
            }
            return try await readInstallOutput(stream)
        } catch {
            try? await stream.close()
            throw error
        }
    }

    /// 多 APK（base + split）流式安装。设备端没有 `pm install-multiple`，
    /// 按主机端 `adb install-multiple` 的做法走 install-create / install-write / install-commit：
    /// 每个 split 用 `install-write -S <size> <session> <name> -` 从本流分段喂入，不落设备临时文件。
    public func installApkMultipleStreaming(
        apkURLs: [URL],
        flags: String = "-r"
    ) async throws -> String {
        try await installApkMultipleStreaming(apkURLs: apkURLs, flags: flags) { _ in }
    }

    public func installApkMultipleStreaming(
        apkURLs: [URL],
        flags: String = "-r",
        progress: @Sendable (TransferProgress) async -> Void
    ) async throws -> String {
        guard !apkURLs.isEmpty else {
            throw ADBError.fileTransferFailed("没有选择 APK")
        }
        var sizes: [Int64] = []
        var total: Int64 = 0
        for url in apkURLs {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            guard size > 0 else {
                throw ADBError.fileTransferFailed("\(url.lastPathComponent) 是空文件")
            }
            let (sum, overflow) = total.addingReportingOverflow(size)
            guard !overflow else {
                throw ADBError.fileTransferFailed("APK 总大小超出范围")
            }
            total = sum
            sizes.append(size)
        }

        let sessionID = try await createInstallSession(flags: flags, totalBytes: total)
        var completed: Int64 = 0
        var lastProgressAt = Date.distantPast
        do {
            for (index, url) in apkURLs.enumerated() {
                try Task.checkCancellation()
                let size = sizes[index]
                let splitName = Self.installSplitName(index: index, fileName: url.lastPathComponent)
                let destination =
                    "exec:pm install-write -S \(size) \(sessionID) \(adbShellQuote(splitName)) -"
                let stream = try await openStream(destination: destination)
                do {
                    let handle = try FileHandle(forReadingFrom: url)
                    defer { try? handle.close() }
                    var remaining = size
                    while remaining > 0 {
                        try Task.checkCancellation()
                        let want = Int(min(remaining, 1_048_576))
                        let chunk = try handle.read(upToCount: want) ?? Data()
                        guard !chunk.isEmpty else { break }
                        try await sendServiceBytes(chunk, over: stream)
                        remaining -= Int64(chunk.count)
                        completed += Int64(chunk.count)
                        if Date().timeIntervalSince(lastProgressAt) >= 0.1 {
                            lastProgressAt = Date()
                            await progress(TransferProgress(
                                completedUnits: completed,
                                totalUnits: total
                            ))
                        }
                    }
                    guard remaining == 0 else {
                        try? await stream.close()
                        throw ADBError.fileTransferFailed(
                            "\(url.lastPathComponent) 读取提前结束，还差 \(remaining) 字节"
                        )
                    }
                    let output = try await readInstallOutput(stream)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    let lower = output.lowercased()
                    guard lower.contains("success"),
                          !lower.contains("failure"),
                          !lower.contains("error") else {
                        throw ADBError.commandFailed(
                            "写入 \(url.lastPathComponent) 失败：\(output.isEmpty ? "设备没有返回结果" : output)"
                        )
                    }
                } catch {
                    try? await stream.close()
                    throw error
                }
            }
            let output = try await runInstallCommand("pm install-commit \(sessionID)")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = output.lowercased()
            guard lower.contains("success"),
                  !lower.contains("failure"),
                  !lower.contains("error") else {
                throw ADBError.commandFailed(output.isEmpty ? "安装失败：设备没有返回结果" : output)
            }
            await progress(TransferProgress(completedUnits: total, totalUnits: total))
            return output
        } catch {
            await abandonAfterFailure(sessionID)
            throw error
        }
    }

    /// 流式失败后的回退：APK 已推到设备上，用设备端路径驱动同一个安装会话。
    public func installApkMultipleFromDevicePaths(
        _ remotePaths: [String],
        flags: String = "-r"
    ) async throws -> String {
        guard !remotePaths.isEmpty else {
            throw ADBError.fileTransferFailed("没有可安装的 APK 路径")
        }
        let sessionID = try await createInstallSession(flags: flags, totalBytes: nil)
        do {
            for (index, path) in remotePaths.enumerated() {
                try Task.checkCancellation()
                let fileName = (path as NSString).lastPathComponent
                let splitName = Self.installSplitName(index: index, fileName: fileName)
                let command =
                    "pm install-write \(sessionID) \(adbShellQuote(splitName)) \(adbShellQuote(path))"
                let output = try await runInstallCommand(command)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let lower = output.lowercased()
                guard lower.contains("success"),
                      !lower.contains("failure"),
                      !lower.contains("error") else {
                    throw ADBError.commandFailed(
                        "写入 \(fileName) 失败：\(output.isEmpty ? "设备没有返回结果" : output)"
                    )
                }
            }
            let output = try await runInstallCommand("pm install-commit \(sessionID)")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = output.lowercased()
            guard lower.contains("success"),
                  !lower.contains("failure"),
                  !lower.contains("error") else {
                throw ADBError.commandFailed(output.isEmpty ? "安装失败：设备没有返回结果" : output)
            }
            return output
        } catch {
            await abandonAfterFailure(sessionID)
            throw error
        }
    }

    private func createInstallSession(flags: String, totalBytes: Int64?) async throws -> Int {
        var command = "pm install-create"
        let trimmedFlags = flags.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFlags.isEmpty { command += " \(trimmedFlags)" }
        if let totalBytes { command += " -S \(totalBytes)" }
        let output = try await runInstallCommand(command)
        guard let sessionID = Self.parseInstallSessionID(output) else {
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ADBError.commandFailed(text.isEmpty ? "创建安装会话失败：设备没有返回结果" : text)
        }
        return sessionID
    }

    private func runInstallCommand(_ command: String) async throws -> String {
        let stream = try await openStream(destination: "exec:\(command)")
        do {
            return try await readInstallOutput(stream)
        } catch {
            try? await stream.close()
            throw error
        }
    }

    private func abandonAfterFailure(_ sessionID: Int) async {
        // 取消时当前 Task 已经不能再发命令，交给独立任务收尾，避免设备端留下半截会话
        if Task.isCancelled {
            let client = self
            let id = sessionID
            Task { try? await client.abandonInstallSession(id) }
        } else {
            try? await abandonInstallSession(sessionID)
        }
    }

    private func abandonInstallSession(_ sessionID: Int) async throws {
        let stream = try await openStream(destination: "exec:pm install-abandon \(sessionID)", timeout: 5)
        do {
            _ = try await stream.readMessage(timeout: 5)
        } catch {
            // 清理失败不覆盖原始安装错误
        }
        await stream.acknowledgeRemoteClose()
    }

    /// `pm install-create` 的固定回显：`Success: created install session [1234]`
    static func parseInstallSessionID(_ output: String) -> Int? {
        guard let marker = output.range(of: "created install session ["),
              let close = output[marker.upperBound...].firstIndex(of: "]") else {
            return nil
        }
        let digits = output[marker.upperBound..<close].trimmingCharacters(in: .whitespaces)
        guard !digits.isEmpty, digits.allSatisfy(\.isNumber), let value = Int(digits) else {
            return nil
        }
        return value
    }

    /// 会话内文件名只用于 PackageInstaller Session，避免路径分隔符和中文/空格带来兼容问题
    static func installSplitName(index: Int, fileName: String) -> String {
        let stem = fileName.map { character -> Character in
            let ascii = character.unicodeScalars.allSatisfy(\.isASCII)
            let allowed = character.isLetter || character.isNumber || "._-".contains(character)
            return ascii && allowed ? character : "_"
        }
        var base = String(stem)
        while base.hasPrefix(".") { base.removeFirst() }
        if base.isEmpty { base = "apk-\(index)" }
        if base.count > 72 { base = String(base.prefix(72)) }
        if !base.lowercased().hasSuffix(".apk") { base += ".apk" }
        return "\(index)_\(base)"
    }

    private func readInstallOutput(_ stream: ADBStream) async throws -> String {
        var output = Data()
        // 装包可能停在设备端的「是否安装」确认弹窗上，期间没有输出。
        // 单次读 30 秒超时不能直接判失败：遇到超时继续等，最长等 10 分钟。
        let deadline = Date().addingTimeInterval(600)
        while true {
            try Task.checkCancellation()
            let received: (message: ADBMessage, needsAcknowledgement: Bool)
            do {
                received = try await stream.readServiceMessage()
            } catch ADBError.timeout {
                if Date() < deadline { continue }
                try? await stream.close()
                throw ADBError.timeout
            }
            switch received.message.commandType {
            case .write:
                output.append(received.message.data)
                if received.needsAcknowledgement { try await stream.sendReady() }
            case .close:
                await stream.acknowledgeRemoteClose()
                return String(decoding: output, as: UTF8.self)
            default:
                continue
            }
        }
    }

    /// 先写临时文件，传输成功后再替换，避免留下半截远端文件。
    public func pullFile(remotePath: String, to localURL: URL) async throws {
        try await pullFile(remotePath: remotePath, to: localURL) { _ in }
    }

    public func pullFile(
        remotePath: String,
        to localURL: URL,
        progress: @Sendable (TransferProgress) async -> Void
    ) async throws {
        let temporaryURL = localURL.deletingLastPathComponent()
            .appendingPathComponent(".iadb-\(UUID().uuidString).download")
        guard FileManager.default.createFile(atPath: temporaryURL.path, contents: nil) else {
            throw ADBError.fileTransferFailed("Unable to create the destination file")
        }
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        let handle = try FileHandle(forWritingTo: temporaryURL)
        do {
            var completedUnits: Int64 = 0
            var lastProgressAt = Date.distantPast
            try await pullContent(from: remotePath) { chunk in
                try handle.write(contentsOf: chunk)
                completedUnits += Int64(chunk.count)
                if Date().timeIntervalSince(lastProgressAt) >= 0.1 {
                    lastProgressAt = Date()
                    await progress(TransferProgress(completedUnits: completedUnits, totalUnits: nil))
                }
            }
            try handle.close()
            if FileManager.default.fileExists(atPath: localURL.path) {
                _ = try FileManager.default.replaceItemAt(localURL, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: localURL)
            }
        } catch {
            try? handle.close()
            throw error
        }
    }

    private func pullContent(
        from remotePath: String,
        consume: (Data) async throws -> Void
    ) async throws {
        let stream = try await openStream(destination: "sync:")
        do {
            let path = Data(remotePath.utf8)
            try await sendServiceBytes(
                SyncFrame.encoded(id: .receive, value: UInt32(path.count), data: path),
                over: stream
            )

            let decoder = SyncFrameDecoder()
            while true {
                try Task.checkCancellation()
                let frame = try await receiveSyncFrame(over: stream, decoder: decoder)
                switch frame.id {
                case .data:
                    try await consume(frame.data)
                case .done:
                    try await stream.close()
                    return
                case .fail:
                    throw ADBError.fileTransferFailed(frame.text ?? "Unknown sync error")
                default:
                    throw ADBError.protocolError("Unexpected SYNC response: \(frame.id.name)")
                }
            }
        } catch {
            try? await stream.close()
            throw error
        }
    }

    private func sendServiceBytes(_ data: Data, over stream: ADBStream) async throws {
        let payloadLimit = min(Int(maxData), Int(ADBMessage.maxPayload))
        guard payloadLimit > 0 else {
            throw ADBError.protocolError("Invalid negotiated maxData: \(maxData)")
        }

        var offset = 0
        while offset < data.count {
            try Task.checkCancellation()
            let end = min(offset + payloadLimit, data.count)
            try await stream.write(Data(data[offset..<end]))
            acknowledgementLoop: while true {
                let acknowledgement = try await stream.readMessage(timeout: 30)
                switch acknowledgement.commandType {
                case .ready:
                    break acknowledgementLoop
                case .write:
                    try await stream.sendReady()
                    try stream.deferServiceMessage(acknowledgement)
                case .close:
                    await stream.acknowledgeRemoteClose()
                    throw ADBError.connectionClosed
                default:
                    throw ADBError.protocolError("Expected transport OKAY after WRTE")
                }
            }
            offset = end
        }
    }

    private func receiveSyncFrame(
        over stream: ADBStream,
        decoder: SyncFrameDecoder
    ) async throws -> SyncFrame {
        while true {
            if let frame = try decoder.takeFrame() {
                return frame
            }

            let received = try await stream.readServiceMessage()
            switch received.message.commandType {
            case .write:
                decoder.append(received.message.data)
                if received.needsAcknowledgement { try await stream.sendReady() }
            case .close:
                await stream.acknowledgeRemoteClose()
                throw ADBError.fileTransferFailed("SYNC stream closed before a complete response")
            default:
                continue
            }
        }
    }

    private func receiveDirectoryRecord(
        over stream: ADBStream,
        decoder: SyncDirectoryV2Decoder
    ) async throws -> SyncDirectoryRecord {
        while true {
            if let record = try decoder.takeRecord() {
                return record
            }
            let received = try await stream.readServiceMessage()
            switch received.message.commandType {
            case .write:
                decoder.append(received.message.data)
                if received.needsAcknowledgement { try await stream.sendReady() }
            case .close:
                await stream.acknowledgeRemoteClose()
                throw ADBError.fileTransferFailed("SYNC LIST closed before DONE")
            default:
                continue
            }
        }
    }

    private func receiveStatV2(
        over stream: ADBStream,
        decoder: SyncStatV2Decoder
    ) async throws -> SyncStatV2 {
        while true {
            if let stat = try decoder.takeStat() {
                return stat
            }
            let received = try await stream.readServiceMessage()
            switch received.message.commandType {
            case .write:
                decoder.append(received.message.data)
                if received.needsAcknowledgement { try await stream.sendReady() }
            case .close:
                await stream.acknowledgeRemoteClose()
                throw ADBError.fileTransferFailed("SYNC STAT_V2 closed before a complete response")
            default:
                continue
            }
        }
    }

    private static func fileEntry(
        name: String,
        parentPath: String,
        mode: UInt32,
        size: UInt64,
        modificationTime: Int64
    ) -> FileEntry {
        var parent = parentPath
        while parent.count > 1, parent.hasSuffix("/") { parent.removeLast() }
        let fullPath = parent == "/" ? "/\(name)" : "\(parent)/\(name)"
        return FileEntry(
            name: name,
            fullPath: fullPath,
            mode: mode,
            size: size,
            modificationDate: Date(timeIntervalSince1970: TimeInterval(modificationTime))
        )
    }

    private static func syncErrnoDescription(
        _ error: UInt32,
        operation: String,
        path: String
    ) -> String {
        let reason = switch error {
        case 2: "No such file or directory"
        case 13: "Permission denied"
        case 20: "Not a directory"
        default: "Android error \(error)"
        }
        return "\(operation) failed for \(path): \(reason)"
    }

}

extension ADBClient {

    /// 返回设备截图（PNG 格式）。
    public func takeScreenshot() async throws -> Data {
        var notes: [String] = []

        // 1) exec 裸流：多数手机 / 部分盒子上最干净。
        // 注意 `screencap` 不带 -p 输出的是原始 RGBA（宽×高×4 字节），
        // 光看长度会把它当成 PNG 返回，上层 UIImage 解码必失败，所以这里校验 PNG 头
        for command in ["exec:screencap -p", "exec:screencap"] {
            if let data = try? await screencapStreamData(command: command),
               data.count > 8, Self.looksLikePNG(data) {
                return data
            }
        }
        notes.append("exec 通道空数据")

        // 2) 逐个 display id 写文件：电视/盒子上默认 display 往往是空的，必须指定 -d
        var candidates: [String] = []
        if let cached = UserDefaults.standard.string(forKey: "adb.lastDisplayId"), !cached.isEmpty {
            candidates.append(cached)
        }
        candidates.append("")
        candidates += await displayCandidates()

        var seen = Set<String>()
        for id in candidates where seen.insert(id).inserted {
            for dir in ["/sdcard", "/data/local/tmp"] {
                let remote = "\(dir)/shot-\(UUID().uuidString).png"
                let command = id.isEmpty
                    ? "screencap -p \(adbShellQuote(remote))"
                    : "screencap -d \(id) -p \(adbShellQuote(remote))"
                let out = await runCapture(command)
                let sizeText = (try? await shell("wc -c < \(adbShellQuote(remote)) 2>/dev/null")) ?? ""
                let size = Int(sizeText.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                if size > 0, let data = try? await pullFile(remotePath: remote), !data.isEmpty {
                    UserDefaults.standard.set(id, forKey: "adb.lastDisplayId")
                    _ = try? await shell("rm -f \(adbShellQuote(remote))")
                    return data
                }
                notes.append("[id=\(id.isEmpty ? "默认" : id)] \(dir) rc=\(out.1) size=\(size)")
                _ = try? await shell("rm -f \(adbShellQuote(remote))")
            }
        }

        let env = await runCapture("id; getenforce")
        throw ADBError.protocolError("截图失败：\(notes.joined(separator: " | ")) ‖ \(env.0)")
    }

    /// PNG 魔数：89 50 4E 47
    private static func looksLikePNG(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        return data[data.startIndex] == 0x89
            && data[data.startIndex + 1] == 0x50
            && data[data.startIndex + 2] == 0x4E
            && data[data.startIndex + 3] == 0x47
    }

    /// 收集设备上所有可能的 display id：SurfaceFlinger 的长 id 和 display 服务的 mDisplayId 都要
    private func displayCandidates() async -> [String] {
        var ids: [String] = []
        let sf = (try? await shell("dumpsys SurfaceFlinger --display-id 2>/dev/null || true")) ?? ""
        ids += Self.matches("Display\\s+(\\d{4,})", in: sf)
        ids += Self.matches("id=(\\d{6,})", in: sf)

        let display = (try? await shell("dumpsys display 2>/dev/null | grep -E 'uniqueId|mDisplayId' | head -20 || true")) ?? ""
        ids += Self.matches("local:(\\d{4,})", in: display)
        ids += Self.matches("mDisplayId=(\\d+)", in: display)

        // 常见回退值：电视上 1/2 也常有效
        ids += ["0", "1", "2"]

        var seen = Set<String>()
        return ids.filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            $0.numberOfRanges > 1 ? ns.substring(with: $0.range(at: 1)) : nil
        }
    }

    /// 跑命令并返回（输出, 退出码），命令失败也把 stderr 文本带回来
    private func runCapture(_ command: String) async -> (String, String) {
        do {
            let text = try await shell(command + "; echo __RC__$?")
            let parts = text.components(separatedBy: "__RC__")
            return (parts.dropLast().joined().trimmingCharacters(in: .whitespacesAndNewlines),
                    parts.last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "?")
        } catch {
            return (error.localizedDescription, "err")
        }
    }

    /// exec 通道裸流读取 screencap 输出
    private func screencapStreamData(command: String) async throws -> Data {
        let stream = try await openStream(destination: command)
        var data = Data()
        do {
            while true {
                try Task.checkCancellation()
                let received = try await stream.readServiceMessage()
                switch received.message.commandType {
                case .write:
                    data.append(received.message.data)
                    if received.needsAcknowledgement { try await stream.sendReady() }
                    if data.count > Self.maximumInMemoryTransferSize {
                        throw ADBError.fileTransferFailed("截屏数据异常大")
                    }
                case .close:
                    await stream.acknowledgeRemoteClose()
                    return data
                default:
                    continue
                }
            }
        } catch {
            try? await stream.close()
            throw error
        }
    }

    /// 打开 Android 系统日志流。
    public func openLogcatStream() async throws -> ADBStream {
        try await openStream(destination: "shell:logcat -v threadtime")
    }

    public func reboot(mode: String = "") async throws {
        let command = mode.isEmpty ? "reboot" : "reboot \(adbShellQuote(mode))"
        let stream = try await openStream(destination: "shell,v2,raw:\(command)")
        do {
            _ = try await shellV2(over: stream)
        } catch ADBError.connectionClosed {

        } catch ADBError.protocolError(let message)
            where message == "shell,v2 closed without an EXIT packet" {

        }
    }
}

enum ShellV2PacketID: UInt8 {
    case stdin = 0
    case stdout = 1
    case stderr = 2
    case exit = 3
    case closeStdin = 4
    case windowSizeChange = 5
}

struct ShellV2Packet {
    let id: ShellV2PacketID
    let data: Data

    var exitCode: Int? {
        guard id == .exit, let first = data.first else { return nil }
        if data.count >= 4 {
            return Int(data.withUnsafeBytes {
                $0.loadUnaligned(as: UInt32.self).littleEndian
            })
        }
        return Int(first)
    }
}

final class ShellV2Decoder {
    private var buffer = Data()

    func append(_ data: Data) {
        buffer.append(data)
    }

    func takePackets() throws -> [ShellV2Packet] {
        var packets: [ShellV2Packet] = []
        while buffer.count >= 5 {
            guard let id = ShellV2PacketID(rawValue: buffer[buffer.startIndex]) else {
                throw ADBError.protocolError("Unknown shell v2 packet id")
            }
            let length = buffer.withUnsafeBytes {
                $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self).littleEndian
            }
            guard length <= ADBMessage.maxPayload else {
                throw ADBError.protocolError("shell v2 packet is too large")
            }
            let packetLength = 5 + Int(length)
            guard buffer.count >= packetLength else { break }
            let payload = Data(buffer.dropFirst(5).prefix(Int(length)))
            buffer.removeFirst(packetLength)
            packets.append(ShellV2Packet(id: id, data: payload))
        }
        return packets
    }
}

private enum SyncID: UInt32 {
    case list = 0x5453494C
    case dent = 0x544E4544
    case statV2 = 0x32415453
    case listV2 = 0x3253494C
    case dentV2 = 0x32544E44
    case send = 0x444E4553
    case receive = 0x56434552
    case data = 0x41544144
    case done = 0x454E4F44
    case okay = 0x59414B4F
    case fail = 0x4C494146

    var name: String {
        String(bytes: [
            UInt8(rawValue & 0xFF),
            UInt8((rawValue >> 8) & 0xFF),
            UInt8((rawValue >> 16) & 0xFF),
            UInt8((rawValue >> 24) & 0xFF)
        ], encoding: .ascii) ?? "????"
    }
}

private struct SyncFrame {
    let id: SyncID
    let value: UInt32
    let data: Data

    var text: String? {
        String(data: data, encoding: .utf8)
    }

    static func encoded(id: SyncID, value: UInt32, data: Data = Data()) -> Data {
        var result = Data(capacity: 8 + data.count)
        result.append(contentsOf: withUnsafeBytes(of: id.rawValue.littleEndian) { Array($0) })
        result.append(contentsOf: withUnsafeBytes(of: value.littleEndian) { Array($0) })
        result.append(data)
        return result
    }
}

private final class SyncFrameDecoder {
    private var buffer = Data()

    func append(_ data: Data) {
        buffer.append(data)
    }

    func takeFrame() throws -> SyncFrame? {
        guard buffer.count >= 8 else { return nil }
        let rawID = buffer.withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self).littleEndian
        }
        guard let id = SyncID(rawValue: rawID) else {
            throw ADBError.protocolError("Unknown SYNC frame id")
        }
        let value = buffer.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
        }

        let payloadLength: Int
        switch id {
        case .send, .receive, .data, .fail, .list, .statV2, .listV2:
            payloadLength = Int(value)
        case .done, .okay:
            payloadLength = 0
        case .dent, .dentV2:
            throw ADBError.protocolError("DENT requires the SYNC directory decoder")
        }
        guard payloadLength <= Int(ADBMessage.maxPayload) else {
            throw ADBError.protocolError("SYNC frame payload is too large")
        }
        guard buffer.count >= 8 + payloadLength else { return nil }

        let payload = Data(buffer.dropFirst(8).prefix(payloadLength))
        buffer.removeFirst(8 + payloadLength)
        return SyncFrame(id: id, value: value, data: payload)
    }
}

private enum SyncDirectoryRecord {
    case entry(mode: UInt32, size: UInt64, modificationTime: Int64, name: Data)
    case done
    case failure(String)
}

private struct SyncStatV2 {
    let error: UInt32
    let mode: UInt32
    let size: UInt64
    let modificationTime: Int64
}

private final class SyncStatV2Decoder {
    private var buffer = Data()

    func append(_ data: Data) {
        buffer.append(data)
    }

    func takeStat() throws -> SyncStatV2? {
        guard buffer.count >= 8 else { return nil }
        let rawID = uint32(at: 0)
        if rawID == SyncID.fail.rawValue {
            let messageLength = Int(uint32(at: 4))
            guard messageLength <= Int(ADBMessage.maxPayload) else {
                throw ADBError.protocolError("SYNC STAT_V2 failure message is too large")
            }
            guard buffer.count >= 8 + messageLength else { return nil }
            let message = String(decoding: buffer.dropFirst(8).prefix(messageLength), as: UTF8.self)
            throw ADBError.fileTransferFailed(message)
        }
        guard rawID == SyncID.statV2.rawValue else {
            throw ADBError.protocolError("Unexpected SYNC STAT_V2 response id")
        }
        guard buffer.count >= 72 else { return nil }
        let stat = SyncStatV2(
            error: uint32(at: 4),
            mode: uint32(at: 24),
            size: uint64(at: 40),
            modificationTime: int64(at: 56)
        )
        buffer.removeFirst(72)
        return stat
    }

    private func uint32(at offset: Int) -> UInt32 {
        buffer.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian
        }
    }

    private func uint64(at offset: Int) -> UInt64 {
        buffer.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian
        }
    }

    private func int64(at offset: Int) -> Int64 {
        Int64(bitPattern: uint64(at: offset))
    }
}

private final class SyncDirectoryV2Decoder {
    private var buffer = Data()

    func append(_ data: Data) {
        buffer.append(data)
    }

    func takeRecord() throws -> SyncDirectoryRecord? {
        guard buffer.count >= 8 else { return nil }
        let rawID = uint32(at: 0)
        switch rawID {
        case SyncID.dentV2.rawValue:
            guard buffer.count >= 76 else { return nil }
            let error = uint32(at: 4)
            let mode = uint32(at: 24)
            let size = uint64(at: 40)
            let modificationTime = int64(at: 56)
            let nameLength = Int(uint32(at: 72))
            guard nameLength <= Int(ADBMessage.maxPayload) else {
                throw ADBError.protocolError("SYNC DNT2 name is too large")
            }
            guard buffer.count >= 76 + nameLength else { return nil }
            let name = Data(buffer.dropFirst(76).prefix(nameLength))
            buffer.removeFirst(76 + nameLength)
            guard error == 0 else {
                return .failure("Could not read directory entry (Android error \(error))")
            }
            return .entry(mode: mode, size: size, modificationTime: modificationTime, name: name)

        case SyncID.done.rawValue:

            guard buffer.count >= 76 else { return nil }
            buffer.removeFirst(76)
            return .done

        case SyncID.fail.rawValue:
            let messageLength = Int(uint32(at: 4))
            guard messageLength <= Int(ADBMessage.maxPayload) else {
                throw ADBError.protocolError("SYNC LIST failure message is too large")
            }
            guard buffer.count >= 8 + messageLength else { return nil }
            let messageData = Data(buffer.dropFirst(8).prefix(messageLength))
            buffer.removeFirst(8 + messageLength)
            return .failure(String(decoding: messageData, as: UTF8.self))

        default:
            throw ADBError.protocolError("Unexpected SYNC LIST response id")
        }
    }

    private func uint32(at offset: Int) -> UInt32 {
        buffer.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).littleEndian
        }
    }

    private func uint64(at offset: Int) -> UInt64 {
        buffer.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self).littleEndian
        }
    }

    private func int64(at offset: Int) -> Int64 {
        Int64(bitPattern: uint64(at: offset))
    }
}
