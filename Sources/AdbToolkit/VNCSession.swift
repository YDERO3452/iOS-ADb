import CoreGraphics
import CoreImage
import Darwin
import Foundation
import Network
import RoyalVNCKit

// MARK: - VNC 会话（RoyalVNCKit）
//
// 协议、编码、认证与剪贴板都由 RoyalVNCKit 完成；这里只做连接状态桥接、
// 帧缓冲快照渲染、错误分类，以及把触控/键盘映射到 VNC 的鼠标键盘接口。

private struct VNCCredentials: Sendable {
    let username: String
    let password: String
}

/// 渲染线程到主线程传帧用的值类型；CGImage 本身不是 Sendable，但创建后在主线程只读展示。
struct VNCRenderedFrame: @unchecked Sendable {
    let image: CGImage
    let size: CGSize
}

/// 把 RoyalVNCKit 的帧缓冲转成 CGImage。连接线程只塞最新一帧，渲染线程合并丢弃旧帧。
private final class VNCFrameRenderPipeline: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.ydero3452.adbtoolkit.vnc.render", qos: .userInteractive)
    private let lock = NSLock()
    private var pending: VNCFramebuffer?
    private var rendering = false
    private let context = CIContext(options: nil)
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let onFrame: @Sendable (VNCRenderedFrame) -> Void

    init(onFrame: @escaping @Sendable (VNCRenderedFrame) -> Void) {
        self.onFrame = onFrame
    }

    func requestRender(_ framebuffer: VNCFramebuffer) {
        lock.lock()
        pending = framebuffer
        if rendering {
            lock.unlock()
            return
        }
        rendering = true
        lock.unlock()
        queue.async { [weak self] in
            self?.drain()
        }
    }

    private func drain() {
        while true {
            lock.lock()
            let framebuffer = pending
            pending = nil
            if framebuffer == nil {
                rendering = false
            }
            lock.unlock()
            guard let framebuffer else { return }
            autoreleasepool {
                guard let ciImage = framebuffer.ciImage else { return }
                let extent = ciImage.extent
                guard !extent.isEmpty,
                      let image = context.createCGImage(ciImage,
                                                        from: extent,
                                                        format: .BGRA8,
                                                        colorSpace: colorSpace,
                                                        deferred: true) else { return }
                let size = CGSize(width: CGFloat(framebuffer.size.width),
                                  height: CGFloat(framebuffer.size.height))
                onFrame(VNCRenderedFrame(image: image, size: size))
            }
        }
    }
}

/// RoyalVNCKit 的回调可能来自网络队列；这里统一转发，不直接触碰 UI 状态。
private final class VNCDelegateBridge: NSObject, VNCConnectionDelegate, @unchecked Sendable {
    private let credentials: VNCCredentials
    private let pipeline: VNCFrameRenderPipeline
    private let onState: @Sendable (VNCConnection.Status, Error?) -> Void

    init(credentials: VNCCredentials,
         pipeline: VNCFrameRenderPipeline,
         onState: @escaping @Sendable (VNCConnection.Status, Error?) -> Void) {
        self.credentials = credentials
        self.pipeline = pipeline
        self.onState = onState
    }

    func connection(_ connection: VNCConnection,
                    stateDidChange connectionState: VNCConnection.ConnectionState) {
        onState(connectionState.status, connectionState.error)
    }

    func connection(_ connection: VNCConnection,
                    credentialFor authenticationType: VNCAuthenticationType,
                    completion: @escaping (VNCCredential?) -> Void) {
        if authenticationType.requiresUsername {
            completion(VNCUsernamePasswordCredential(username: credentials.username,
                                                     password: credentials.password))
        } else {
            completion(VNCPasswordCredential(password: credentials.password))
        }
    }

    func connection(_ connection: VNCConnection,
                    didCreateFramebuffer framebuffer: VNCFramebuffer) {
        pipeline.requestRender(framebuffer)
    }

    func connection(_ connection: VNCConnection,
                    didResizeFramebuffer framebuffer: VNCFramebuffer) {
        pipeline.requestRender(framebuffer)
    }

    func connection(_ connection: VNCConnection,
                    didUpdateFramebuffer framebuffer: VNCFramebuffer,
                    x: UInt16, y: UInt16,
                    width: UInt16, height: UInt16) {
        pipeline.requestRender(framebuffer)
    }

    func connection(_ connection: VNCConnection,
                    didUpdateCursor cursor: VNCCursor) {}
}

@MainActor
final class VNCSessionBackend {
    private let request: RemoteConnectionRequest
    private let password: String
    private var connection: VNCConnection?
    private var bridge: VNCDelegateBridge?
    private var renderPipeline: VNCFrameRenderPipeline?
    private var cancelled = false
    private var finished = false

    var onEvent: (@MainActor (RemoteBackendEvent) -> Void)?

    init(request: RemoteConnectionRequest, password: String) {
        self.request = request
        self.password = password
    }

    func start(onEvent: @escaping @MainActor (RemoteBackendEvent) -> Void,
               onFrame: @escaping @Sendable (VNCRenderedFrame) -> Void) {
        self.onEvent = onEvent

        let settings = VNCConnection.Settings(
            isDebugLoggingEnabled: false,
            hostname: request.host,
            port: UInt16(clamping: request.port),
            isShared: true,
            isScalingEnabled: true,
            useDisplayLink: false,
            // 注意：.none 在 RoyalVNCKit 里会连鼠标一起禁用，这里必须开启输入模式。
            inputMode: .forwardAllKeyboardShortcutsAndHotKeys,
            isClipboardRedirectionEnabled: request.clipboardEnabled,
            colorDepth: Self.colorDepth(for: request.vncQuality),
            frameEncodings: Self.frameEncodings(for: request.vncQuality)
        )

        let pipeline = VNCFrameRenderPipeline(onFrame: onFrame)
        renderPipeline = pipeline
        let bridge = VNCDelegateBridge(
            credentials: VNCCredentials(username: request.username, password: password),
            pipeline: pipeline,
            onState: { [weak self] status, error in
                Task { @MainActor in
                    self?.handleState(status, error: error)
                }
            }
        )
        self.bridge = bridge

        let connection = VNCConnection(settings: settings, logger: VNCPrintLogger())
        connection.delegate = bridge
        self.connection = connection
        connection.connect()
    }

    func cancel() {
        guard !finished else { return }
        cancelled = true
        finished = true
        stop()
    }

    private func stop() {
        connection?.delegate = nil
        connection?.disconnect()
        connection = nil
        bridge = nil
        renderPipeline = nil
    }

    private func handleState(_ status: VNCConnection.Status, error: Error?) {
        guard !finished else { return }
        switch status {
        case .connecting, .disconnecting:
            break
        case .connected:
            onEvent?(.connected)
        case .disconnected:
            finished = true
            if cancelled {
                onEvent?(.ended(nil))
                return
            }
            if let vncError = error as? VNCError,
               case .connection(.cancelled) = vncError {
                onEvent?(.ended(nil))
                return
            }
            if let error {
                onEvent?(.ended(Self.classify(error, host: request.host, port: request.port)))
            } else {
                onEvent?(.ended(nil))
            }
        @unknown default:
            break
        }
    }

    // MARK: 输入

    func mouseMove(x: UInt16, y: UInt16) {
        connection?.mouseMove(x: x, y: y)
    }

    func mouseButton(_ button: RemotePointerButtonKind, down: Bool, x: UInt16, y: UInt16) {
        guard let connection else { return }
        let vncButton: VNCMouseButton = button == .right ? .right : .left
        if down {
            connection.mouseButtonDown(vncButton, x: x, y: y)
        } else {
            connection.mouseButtonUp(vncButton, x: x, y: y)
        }
    }

    func sendSpecialKey(_ key: RemoteSpecialKey, modifiers: RemoteModifiers) {
        guard let connection else { return }
        let modifierCodes = Self.modifierKeyCodes(modifiers)
        for code in modifierCodes { connection.keyDown(code) }
        Self.tap(Self.keyCode(for: key), on: connection)
        for code in modifierCodes.reversed() { connection.keyUp(code) }
    }

    func sendText(_ text: String, modifiers: RemoteModifiers) {
        guard let connection, !text.isEmpty else { return }
        let modifierCodes = Self.modifierKeyCodes(modifiers)
        for code in modifierCodes { connection.keyDown(code) }
        for character in text {
            if character == "\n" || character == "\r" {
                Self.tap(.return, on: connection)
            } else if character == "\t" {
                Self.tap(.tab, on: connection)
            } else {
                for code in VNCKeyCode.withCharacter(character) {
                    Self.tap(code, on: connection)
                }
            }
        }
        for code in modifierCodes.reversed() { connection.keyUp(code) }
    }

    private static func tap(_ code: VNCKeyCode, on connection: VNCConnection) {
        connection.keyDown(code)
        connection.keyUp(code)
    }

    private static func modifierKeyCodes(_ modifiers: RemoteModifiers) -> [VNCKeyCode] {
        var codes: [VNCKeyCode] = []
        if modifiers.contains(.control) { codes.append(.control) }
        if modifiers.contains(.option) { codes.append(.option) }
        if modifiers.contains(.shift) { codes.append(.shift) }
        if modifiers.contains(.command) { codes.append(.command) }
        return codes
    }

    private static func keyCode(for key: RemoteSpecialKey) -> VNCKeyCode {
        switch key {
        case .escape: return .escape
        case .tab: return .tab
        case .backspace: return .delete
        case .delete: return .forwardDelete
        case .returnKey: return .return
        case .left: return .leftArrow
        case .up: return .upArrow
        case .down: return .downArrow
        case .right: return .rightArrow
        case .home: return .home
        case .end: return .end
        case .pageUp: return .pageUp
        case .pageDown: return .pageDown
        case .insert: return .insert
        case .f1: return .f1
        case .f2: return .f2
        case .f3: return .f3
        case .f4: return .f4
        case .f5: return .f5
        case .f6: return .f6
        case .f7: return .f7
        case .f8: return .f8
        case .f9: return .f9
        case .f10: return .f10
        case .f11: return .f11
        case .f12: return .f12
        }
    }

    private static func colorDepth(for preset: VNCQualityPreset) -> VNCConnection.Settings.ColorDepth {
        switch preset {
        case .low: return .depth8Bit
        case .balanced: return .depth16Bit
        case .high: return .depth24Bit
        }
    }

    private static func frameEncodings(for preset: VNCQualityPreset) -> [VNCFrameEncodingType] {
        switch preset {
        case .low:
            return [.tight, .zrle, .zlib, .hextile]
        case .balanced, .high:
            return [.tight, .zrle, .zlib, .hextile, .coRRE, .rre]
        }
    }

    // MARK: 错误分类

    static func classify(_ error: Error, host: String, port: Int) -> RemoteErrorInfo {
        if let vncError = error as? VNCError {
            return classifyVNC(vncError, host: host, port: port)
        }
        return classifyUnderlying(error, host: host, port: port)
    }

    private static func classifyVNC(_ error: VNCError, host: String, port: Int) -> RemoteErrorInfo {
        switch error {
        case .authentication(let auth):
            switch auth {
            case .securityHandshakingFailed(let reason):
                let suffix = reason.flatMap { $0.isEmpty ? nil : "服务器说明：\($0)" }
                    ?? "密码错误，或服务器拒绝了认证。"
                return RemoteErrorInfo(title: "认证失败", detail: "VNC 认证未通过。\(suffix)")
            case .ardAuthenticationFailed:
                return RemoteErrorInfo(title: "认证失败",
                                       detail: "Apple Remote Desktop 认证失败，请检查用户名和密码。")
            case .ultraVNCMSLogonIIAuthenticationFailed:
                return RemoteErrorInfo(title: "认证失败",
                                       detail: "UltraVNC MS-Logon II 认证失败，请检查用户名和密码。")
            case .serverOfferedNoAuthTypes(let reason):
                let suffix = reason.flatMap { $0.isEmpty ? nil : "\n服务器说明：\($0)" } ?? ""
                return RemoteErrorInfo(title: "服务器未提供认证方式",
                                       detail: "\(host):\(port) 没有提供可用的认证类型。\(suffix)")
            case .clientCouldNotDecideOnSecurityType:
                return RemoteErrorInfo(
                    title: "不支持的认证类型",
                    detail: "服务器要求的安全类型当前客户端不支持。支持无认证、VNC 密码、Apple Remote Desktop 与 UltraVNC MS-Logon II；不支持 VeNCrypt/TLS。"
                )
            case .noAuthenticationDataProvided:
                return RemoteErrorInfo(title: "缺少登录凭据",
                                       detail: "服务器要求认证，但没有取得密码或用户名。")
            case .encryptionFailed:
                return RemoteErrorInfo(title: "认证加密失败",
                                       detail: "VNC 认证过程加密失败，请重试或更换服务器。")
            }
        case .connection(let conn):
            switch conn {
            case .cancelled:
                return RemoteErrorInfo(title: "已取消", detail: "连接已取消。")
            case .notReady:
                return RemoteErrorInfo(title: "连接未就绪", detail: "VNC 连接尚未建立。")
            case .closed:
                return RemoteErrorInfo(title: "连接已关闭",
                                       detail: "\(host):\(port) 关闭了连接。确认连接的端口是 VNC 服务。")
            case .closedDuringHandshake(let phase, let underlying):
                let stage = handshakeStage(phase)
                if let underlying {
                    let info = classifyUnderlying(underlying, host: host, port: port)
                    return RemoteErrorInfo(
                        title: "VNC 握手中断：\(stage)",
                        detail: "连接在\(stage)阶段中断。\(info.detail)")
                }
                return RemoteErrorInfo(
                    title: "VNC 握手中断：\(stage)",
                    detail: "\(host):\(port) 在\(stage)阶段关闭了连接（\(phase)）。确认端口是 VNC 服务且网络稳定。"
                )
            case .failed(let underlying):
                if let underlying {
                    return classifyUnderlying(underlying, host: host, port: port)
                }
                return RemoteErrorInfo(title: "连接失败", detail: "无法连接 \(host):\(port)。")
            }
        case .protocol(let protocolError):
            return RemoteErrorInfo(title: "VNC 协议错误",
                                   detail: protocolError.errorDescription ?? String(describing: protocolError))
        }
    }

    private static func handshakeStage(_ phase: String) -> String {
        let value = phase.lowercased()
        if value.contains("protocol version") { return "协议版本交换" }
        if value.contains("security type") { return "安全类型协商" }
        if value.contains("auth") { return "身份验证" }
        if value.contains("client init") || value.contains("server init") { return "会话初始化" }
        if value.contains("pixel format") || value.contains("encodings") { return "画面参数协商" }
        return "协议握手"
    }

    private static func classifyUnderlying(_ error: Error, host: String, port: Int) -> RemoteErrorInfo {
        if let vncError = error as? VNCError {
            return classifyVNC(vncError, host: host, port: port)
        }
        if let nwError = error as? NWError {
            switch nwError {
            case .posix(let code):
                return posixInfo(code, host: host, port: port)
            case .dns(let code):
                return RemoteErrorInfo(
                    title: "无法解析主机名",
                    detail: "找不到 \(host)（DNS 错误 \(code)）。检查主机名拼写，或改用 IP。"
                )
            case .tls(let status):
                return RemoteErrorInfo(
                    title: "TLS 握手失败",
                    detail: "TLS 握手失败（状态码 \(status)）。确认端口与服务器配置。"
                )
            @unknown default:
                break
            }
        }
        let text = (String(describing: error) + " " + error.localizedDescription).lowercased()
        if text.contains("timeout") || text.contains("timed out") {
            return timeoutInfo(host: host, port: port)
        }
        if text.contains("refused") {
            return RemoteErrorInfo(
                title: "连接被拒绝",
                detail: "\(host):\(port) 拒绝了连接。确认 VNC 服务已启动、端口正确，且防火墙允许连接。"
            )
        }
        if text.contains("unreachable") || text.contains("no route") {
            return RemoteErrorInfo(
                title: "主机不可达",
                detail: "无法访问 \(host)。确认 IP 或主机名正确，手机和服务器在同一个局域网。"
            )
        }
        if text.contains("resolve") || text.contains("hostname") || text.contains("nodename") {
            return RemoteErrorInfo(
                title: "无法解析主机名",
                detail: "找不到 \(host)。检查主机名拼写，或改用 IP。"
            )
        }
        return RemoteErrorInfo(
            title: "VNC 连接失败",
            detail: "\(error.localizedDescription)\n(\(String(describing: type(of: error))))"
        )
    }

    private static func posixInfo(_ code: POSIXErrorCode, host: String, port: Int) -> RemoteErrorInfo {
        if code == .ECONNREFUSED {
            return RemoteErrorInfo(
                title: "连接被拒绝",
                detail: "\(host):\(port) 拒绝了连接。确认 VNC 服务已启动、端口正确，且防火墙允许连接。"
            )
        }
        if code == .ETIMEDOUT {
            return timeoutInfo(host: host, port: port)
        }
        if code == .EHOSTUNREACH || code == .EHOSTDOWN {
            return RemoteErrorInfo(
                title: "主机不可达",
                detail: "无法访问 \(host)。确认 IP 或主机名正确，手机和服务器在同一个局域网。"
            )
        }
        if code == .ENETUNREACH || code == .ENETDOWN {
            return RemoteErrorInfo(
                title: "网络不可达",
                detail: "当前网络无法到达 \(host)。检查 Wi-Fi 或 VPN 连接。"
            )
        }
        if code == .EACCES || code == .EPERM {
            return RemoteErrorInfo(
                title: "本地网络权限被拒绝",
                detail: "系统不允许访问本地网络。到 设置 → 隐私与安全性 → 本地网络 打开 Adb Toolkit 的权限。"
            )
        }
        return RemoteErrorInfo(
            title: "连接失败",
            detail: "\(host):\(port) 连接失败（\(String(describing: code))）。"
        )
    }

    private static func timeoutInfo(host: String, port: Int) -> RemoteErrorInfo {
        RemoteErrorInfo(
            title: "连接超时",
            detail: "\(Int(RemoteDesktopStore.connectTimeout)) 秒内没有完成连接。确认 \(host):\(port) 在线、VNC 服务已启动，且手机与服务器在同一个网络。"
        )
    }
}
