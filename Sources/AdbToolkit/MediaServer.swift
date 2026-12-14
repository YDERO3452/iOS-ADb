import Foundation
import UniformTypeIdentifiers
import FlyingFox

/// 把手机里的照片/视频通过本地 HTTP 提供给电视拉流。
/// 服务端本身不自研：用 FlyingFox（MIT、Swift、自带 Range/206 的文件服务），
/// 这里只负责「注册文件 → 生成可访问路径 → 起监听」。
/// @unchecked Sendable：files/port/server/任务句柄统一由 NSLock 保护的 Locked 状态读写，
/// FlyingFox 的请求回调只通过这个锁访问共享状态。
final class MediaHTTPServer: @unchecked Sendable {

    enum StartError: LocalizedError {
        case timeout
        case listenerFailed

        var errorDescription: String? {
            switch self {
            case .timeout: return "本地服务启动超时"
            case .listenerFailed: return "本地服务启动失败"
            }
        }
    }

    private struct Locked {
        var files: [String: (url: URL, mime: String)] = [:]
        var port: UInt16 = 0
        var server: HTTPServer?
        var runTask: Task<Void, Never>?
        var startTask: Task<UInt16, Error>?
    }

    private let lock = NSLock()
    private var locked = Locked()

    /// 同步临界区（不放进 async 上下文里加锁，避免 Swift 6 的锁告警）
    private func withState<T>(_ body: (inout Locked) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&locked)
    }

    var port: UInt16 { withState { $0.port } }

    /// 异步启动监听。并发调用共用同一次启动，端口只分配一次。
    func start() async throws -> UInt16 {
        let running = withState { $0.port }
        if running != 0 { return running }

        // 先在锁内认领，再创建任务：反过来的话并发进来的第二个调用会多起一个监听器，
        // 那个孤儿端口永远不会被关掉
        let task: Task<UInt16, Error> = withState { state in
            if let existing = state.startTask { return existing }
            let created = Task { try await self.begin() }
            state.startTask = created
            return created
        }

        do {
            let value = try await task.value
            withState { $0.startTask = nil }
            return value
        } catch {
            withState { $0.startTask = nil }
            throw error
        }
    }

    private func begin() async throws -> UInt16 {
        let existingPort = withState { $0.port }
        if existingPort != 0 { return existingPort }

        let newServer = HTTPServer(address: .inet(port: 0), handler: MediaRouteHandler(owner: self))

        withState { state in
            state.server = newServer
            state.runTask = Task {
                do { try await newServer.run() } catch { /* stop() 关闭监听时会走到这里 */ }
            }
        }
        if Task.isCancelled {
            await newServer.stop()
            throw CancellationError()
        }

        // 端口由系统分配，socket 真正 bind 之后才能读到
        for _ in 0..<150 {
            if Task.isCancelled {
                await newServer.stop()
                throw CancellationError()
            }
            if case .ip4(_, let value)? = await newServer.listeningAddress {
                // stop() 可能在启动过程中把 server 清掉；检查+写端口必须在同一把锁内
                let assigned = withState { state -> UInt16? in
                    guard let currentServer = state.server, currentServer === newServer else {
                        return nil
                    }
                    state.port = value
                    return value
                }
                guard let assigned else {
                    await newServer.stop()
                    throw StartError.timeout
                }
                return assigned
            }
            // 轮询等待系统分配监听地址；取消由循环开头处理
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        // 起不来就把刚建的监听器收掉，别留一个占着端口的孤儿实例
        stop()
        throw StartError.timeout
    }

    func stop() {
        let (doomed, task, starting) = withState { state -> (HTTPServer?, Task<Void, Never>?, Task<UInt16, Error>?) in
            let pair = (state.server, state.runTask, state.startTask)
            state.server = nil
            state.runTask = nil
            state.startTask = nil
            state.port = 0
            state.files.removeAll()
            return pair
        }
        starting?.cancel()
        task?.cancel()
        if let doomed {
            Task { await doomed.stop() }
        }
    }

    /// 注册一个本地文件，返回可访问的 path（/m/<UUID>）
    func publish(fileURL: URL, mime: String) -> String {
        withState { state in
            state.files = state.files.filter { FileManager.default.fileExists(atPath: $0.value.url.path) }
            // 路径用随机 UUID，不用自增序号：/m/1、/m/2 这种可预测地址会被同网段
            // 任何人遍历，把用户正在投屏的照片/视频直接拉走
            let path = "/m/\(UUID().uuidString)"
            state.files[path] = (fileURL, mime)
            return path
        }
    }

    fileprivate func entry(for path: String) -> (url: URL, mime: String)? {
        withState { state in
            guard let entry = state.files[path] else { return nil }
            guard FileManager.default.fileExists(atPath: entry.url.path) else { return nil }
            return entry
        }
    }
}

/// 请求路径 → 已注册文件；文件读取、Range、206、HEAD 全部由库的 FileHTTPHandler 完成。
private struct MediaRouteHandler: HTTPHandler {
    let owner: MediaHTTPServer

    func handleRequest(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let entry = owner.entry(for: request.path) else {
            return HTTPResponse(statusCode: .notFound)
        }
        let handler = FileHTTPHandler(path: entry.url, contentType: entry.mime, cacheControl: [.noCache])
        return try await handler.handleRequest(request)
    }
}

extension MediaKind {
    static func from(utType: UTType?) -> MediaKind? {
        guard let utType else { return nil }
        if utType.conforms(to: .movie) || utType.conforms(to: .video) { return .video }
        if utType.conforms(to: .image) { return .photo }
        if utType.conforms(to: .audio) { return .audio }
        return nil
    }

    var fileExtension: String {
        switch self {
        case .photo: return "jpg"
        case .video: return "mp4"
        case .audio: return "m4a"
        }
    }
}
