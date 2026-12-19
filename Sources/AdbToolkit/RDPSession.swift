import Foundation
import RDPKit

// MARK: - RDP 会话（RDPKit）
//
// RDP 协商、TLS/CredSSP(NLA)、图形解码、输入与剪贴板都由 RDPKit 完成；
// 这里只做线程安全的状态桥接、证书首次信任/变更拦截、错误分类与 UI 事件。

/// RDPKit 的回调有的在会话线程上，输入/剪贴板/显示控制会话通过锁共享给主线程。
private final class RDPSharedState: @unchecked Sendable {
    private let lock = NSLock()
    private var inputSession: RDPInputSession?
    private var clipboardSession: RDPClipboardSession?
    private var displayControlSession: RDPDisplayControlSession?

    func setInput(_ session: RDPInputSession) {
        lock.withLock { inputSession = session }
    }

    func setClipboard(_ session: RDPClipboardSession) {
        lock.withLock { clipboardSession = session }
    }

    func setDisplayControl(_ session: RDPDisplayControlSession) {
        lock.withLock { displayControlSession = session }
    }

    var input: RDPInputSession? {
        lock.withLock { inputSession }
    }

    var clipboard: RDPClipboardSession? {
        lock.withLock { clipboardSession }
    }

    var displayControl: RDPDisplayControlSession? {
        lock.withLock { displayControlSession }
    }

    func clear() {
        lock.withLock {
            inputSession = nil
            clipboardSession = nil
            displayControlSession = nil
        }
    }
}

/// 自签证书信任：系统信任的直接放行；用户曾信任且指纹一致放行；
/// 其余情况拒绝连接（RDPKit 会在发送任何凭据前取消），交回主线程让用户确认。
private final class RDPCertificateGate: @unchecked Sendable {
    private let host: String
    private let port: UInt16
    private let expectedSHA256: String?
    private let lock = NSLock()
    private var prompt: RemoteCertificatePrompt?

    init(host: String, port: UInt16, expectedSHA256: String?) {
        self.host = host
        self.port = port
        self.expectedSHA256 = expectedSHA256?.lowercased()
    }

    func evaluate(_ certificate: RDPServerCertificateInfo) -> Bool {
        if certificate.trusted { return true }
        if let expected = expectedSHA256,
           let actual = certificate.sha256?.lowercased(),
           actual == expected {
            return true
        }
        let newFingerprint = certificate.sha256 ?? "无法读取证书指纹"
        let prompt = RemoteCertificatePrompt(
            host: host,
            port: port,
            isChange: expectedSHA256 != nil,
            oldFingerprint: expectedSHA256,
            newFingerprint: newFingerprint
        )
        lock.withLock { self.prompt = prompt }
        return false
    }

    func takePrompt() -> RemoteCertificatePrompt? {
        lock.withLock {
            let value = prompt
            prompt = nil
            return value
        }
    }
}

@MainActor
final class RDPSessionBackend {
    private let request: RemoteConnectionRequest
    private let password: String
    private let allowLegacyCredSSP: Bool
    private let state = RDPSharedState()
    private var liveSession: RDPLiveSession?
    private var cancelled = false
    private var connected = false
    private var finished = false

    var onEvent: (@MainActor (RemoteBackendEvent) -> Void)?
    var onFrame: (@MainActor (RDPDecodedFramePresentation) -> Void)?

    init(request: RemoteConnectionRequest, password: String,
         allowLegacyCredSSP: Bool = false) {
        self.request = request
        self.password = password
        self.allowLegacyCredSSP = allowLegacyCredSSP
    }

    func start(onEvent: @escaping @MainActor (RemoteBackendEvent) -> Void,
               onFrame: @escaping @MainActor (RDPDecodedFramePresentation) -> Void) {
        self.onEvent = onEvent
        self.onFrame = onFrame

        let size = request.rdpResolution.pixelSize()
        let credentials = RDPCredentials(
            username: request.username,
            domain: request.domain.isEmpty ? nil : request.domain,
            password: password
        )
        var configuration = RDPConnectionConfiguration(
            host: request.host,
            port: UInt16(clamping: request.port),
            credentials: credentials,
            timeoutSeconds: Int(RemoteDesktopStore.connectTimeout),
            hideCertificateWarnings: true,
            graphicsFrameCaptureLimit: nil,
            desktopWidth: size.width,
            desktopHeight: size.height,
            clipboardEnabled: request.clipboardEnabled,
            clipboardFetchesRemoteCopies: request.clipboardEnabled,
            graphicsCapabilityProfile: request.rdpQuality == .compatibility ? .legacy : .automatic,
            clientName: "AdbToolkit"
        )
        configuration.legacyRSAKeyExchange = .fallback
        configuration.legacyCredSSP = allowLegacyCredSSP

        let gate = RDPCertificateGate(
            host: request.host,
            port: UInt16(clamping: request.port),
            expectedSHA256: RDPCertificateStore.load(host: request.host, port: request.port)
        )
        let live = RDPLiveSession()
        liveSession = live
        let sharedState = state

        let events = RDPLiveSession.Events(
            onFrameDecoded: { [weak self] presentation, _, _, _ in
                self?.handleFrame(presentation)
            },
            onFrameDecodeFailed: { _, _ in },
            onEnd: { [weak self] report in
                Task { @MainActor in
                    self?.handleEnd(report, gate: gate)
                }
            }
        )

        live.start(events: events) { run in
            RDPSessionClient().run(
                configuration: configuration,
                onGraphicsFrame: run.onGraphicsFrame,
                onInputReady: { input in
                    sharedState.setInput(input)
                },
                onDisplayControlReady: { display in
                    sharedState.setDisplayControl(display)
                },
                onClipboardReady: { clipboard in
                    sharedState.setClipboard(clipboard)
                },
                onClipboardText: { [weak self] text, copyNumber in
                    Task { @MainActor in
                        guard let self, !self.cancelled, !self.finished else { return }
                        if self.state.clipboard?.hasPublished(since: copyNumber) == true { return }
                        if !text.isEmpty {
                            self.onEvent?(.clipboardText(text))
                        }
                    }
                },
                onCertificate: { [weak self] certificate in
                    guard !gate.evaluate(certificate) else { return }
                    run.cancellation.cancel()
                    let prompt = gate.takePrompt()
                    Task { @MainActor in
                        guard let self, !self.cancelled, !self.finished else { return }
                        self.finished = true
                        self.state.clear()
                        if let prompt {
                            self.onEvent?(.certificateReview(prompt))
                        } else {
                            self.onEvent?(.ended(RemoteErrorInfo(
                                title: "证书校验失败",
                                detail: "无法确认 \(self.request.host):\(self.request.port) 的证书指纹。"
                            )))
                        }
                    }
                },
                onWireReceive: run.onWireReceive,
                liveReport: run.liveReport,
                cancellation: run.cancellation
            )
        }
    }

    // MARK: 生命周期

    private func handleFrame(_ presentation: RDPDecodedFramePresentation) {
        guard !cancelled, !finished else { return }
        if !connected {
            connected = true
            onEvent?(.connected)
        }
        onFrame?(presentation)
    }

    private func handleEnd(_ report: RDPConnectionReport, gate: RDPCertificateGate) {
        guard !cancelled, !finished else { return }
        finished = true
        state.clear()
        if let prompt = gate.takePrompt() {
            onEvent?(.certificateReview(prompt))
            return
        }
        if let failure = report.failure {
            if case .cancelled = failure {
                onEvent?(.ended(nil))
                return
            }
            // CredSSP 低于 v5 默认拒绝且未发凭据；交给用户确认，仅本次允许连接。
            if case let .legacyCredSSPVersion(version) = failure,
               report.redirectionDepth == 0 {
                onEvent?(.legacyCredSSPReview(RemoteLegacyCredSSPPrompt(
                    host: request.host,
                    port: UInt16(clamping: request.port),
                    version: version)))
                return
            }
            onEvent?(.ended(Self.classify(failure, report: report,
                                          host: request.host, port: request.port)))
            return
        }
        if let termination = report.remoteTermination, !termination.isNormalEnd {
            onEvent?(.ended(RemoteErrorInfo(title: "远程会话已结束",
                                            detail: termination.description)))
        } else {
            onEvent?(.ended(nil))
        }
    }

    func cancel() {
        guard !finished else { return }
        cancelled = true
        finished = true
        state.clear()
        liveSession?.cancel()
        liveSession = nil
    }

    // MARK: 输入

    func pointerMove(x: UInt16, y: UInt16) {
        state.input?.send(.pointerMove(x: x, y: y))
    }

    func pointerButton(_ button: RemotePointerButtonKind, down: Bool, x: UInt16, y: UInt16) {
        let rdpButton: RDPPointerButton = button == .right ? .right : .left
        state.input?.send(.pointerButton(button: rdpButton, isDown: down, x: x, y: y))
    }

    func sendSpecialKey(_ key: RemoteSpecialKey, modifiers: RemoteModifiers) {
        guard let input = state.input else { return }
        let modifierKeys = Self.modifierScancodes(modifiers)
        var events: [RDPSlowPathInputEvent] = []
        for code in modifierKeys {
            events.append(.keyboard(scancode: code, isReleased: false))
        }
        let scancode = Self.scancode(for: key)
        events.append(.keyboard(scancode: scancode, isReleased: false))
        events.append(.keyboard(scancode: scancode, isReleased: true))
        for code in modifierKeys.reversed() {
            events.append(.keyboard(scancode: code, isReleased: true))
        }
        input.send(events)
    }

    func sendText(_ text: String, modifiers: RemoteModifiers) {
        guard let input = state.input, !text.isEmpty else { return }
        let modifierKeys = Self.modifierScancodes(modifiers)
        var events: [RDPSlowPathInputEvent] = []
        for code in modifierKeys {
            events.append(.keyboard(scancode: code, isReleased: false))
        }

        let usesUnicode = input.supportsUnicodeInput && modifiers.isEmpty
        for character in text {
            if character == "\n" || character == "\r" {
                let code = Self.scancode(for: .returnKey)
                events.append(.keyboard(scancode: code, isReleased: false))
                events.append(.keyboard(scancode: code, isReleased: true))
                continue
            }
            if character == "\t" {
                let code = Self.scancode(for: .tab)
                events.append(.keyboard(scancode: code, isReleased: false))
                events.append(.keyboard(scancode: code, isReleased: true))
                continue
            }
            if usesUnicode {
                for unit in String(character).utf16 {
                    events.append(.unicode(codeUnit: unit, isReleased: false))
                    events.append(.unicode(codeUnit: unit, isReleased: true))
                }
            } else if let mapped = Self.usScancode(for: character) {
                let key = RDPKeyboardScancode(code: mapped.code)
                if mapped.needsShift, !modifiers.contains(.shift) {
                    let shift = Self.shiftScancode
                    events.append(.keyboard(scancode: shift, isReleased: false))
                    events.append(.keyboard(scancode: key, isReleased: false))
                    events.append(.keyboard(scancode: key, isReleased: true))
                    events.append(.keyboard(scancode: shift, isReleased: true))
                } else {
                    events.append(.keyboard(scancode: key, isReleased: false))
                    events.append(.keyboard(scancode: key, isReleased: true))
                }
            }
        }
        for code in modifierKeys.reversed() {
            events.append(.keyboard(scancode: code, isReleased: true))
        }
        input.send(events)
    }

    func publishClipboardText(_ text: String) -> Bool {
        guard let clipboard = state.clipboard else { return false }
        clipboard.publishLocalUnicodeText(text)
        return true
    }

    func changeResolution(width: UInt16, height: UInt16) -> Bool {
        guard let display = state.displayControl else { return false }
        let request = RDPDisplayRequest(
            width: UInt32(width),
            height: UInt32(height),
            scaleFactors: RDPDisplayScaleFactors(desktopScaleFactor: 100, deviceScaleFactor: 100)
        )
        return display.send(request)
    }

    private static let shiftScancode = RDPKeyboardScancode(code: 0x2A)

    private static func modifierScancodes(_ modifiers: RemoteModifiers) -> [RDPKeyboardScancode] {
        var codes: [RDPKeyboardScancode] = []
        if modifiers.contains(.control) {
            codes.append(RDPKeyboardScancode(code: 0x1D))
        }
        if modifiers.contains(.option) {
            codes.append(RDPKeyboardScancode(code: 0x38))
        }
        if modifiers.contains(.shift) {
            codes.append(shiftScancode)
        }
        if modifiers.contains(.command) {
            codes.append(RDPKeyboardScancode(code: 0x5B, isExtended: true))
        }
        return codes
    }

    private static func scancode(for key: RemoteSpecialKey) -> RDPKeyboardScancode {
        switch key {
        case .escape: return RDPKeyboardScancode(code: 0x01)
        case .tab: return RDPKeyboardScancode(code: 0x0F)
        case .backspace: return RDPKeyboardScancode(code: 0x0E)
        case .delete: return RDPKeyboardScancode(code: 0x53, isExtended: true)
        case .returnKey: return RDPKeyboardScancode(code: 0x1C)
        case .left: return RDPKeyboardScancode(code: 0x4B, isExtended: true)
        case .up: return RDPKeyboardScancode(code: 0x48, isExtended: true)
        case .down: return RDPKeyboardScancode(code: 0x50, isExtended: true)
        case .right: return RDPKeyboardScancode(code: 0x4D, isExtended: true)
        case .home: return RDPKeyboardScancode(code: 0x47, isExtended: true)
        case .end: return RDPKeyboardScancode(code: 0x4F, isExtended: true)
        case .pageUp: return RDPKeyboardScancode(code: 0x49, isExtended: true)
        case .pageDown: return RDPKeyboardScancode(code: 0x51, isExtended: true)
        case .insert: return RDPKeyboardScancode(code: 0x52, isExtended: true)
        case .f1: return RDPKeyboardScancode(code: 0x3B)
        case .f2: return RDPKeyboardScancode(code: 0x3C)
        case .f3: return RDPKeyboardScancode(code: 0x3D)
        case .f4: return RDPKeyboardScancode(code: 0x3E)
        case .f5: return RDPKeyboardScancode(code: 0x3F)
        case .f6: return RDPKeyboardScancode(code: 0x40)
        case .f7: return RDPKeyboardScancode(code: 0x41)
        case .f8: return RDPKeyboardScancode(code: 0x42)
        case .f9: return RDPKeyboardScancode(code: 0x43)
        case .f10: return RDPKeyboardScancode(code: 0x44)
        case .f11: return RDPKeyboardScancode(code: 0x57)
        case .f12: return RDPKeyboardScancode(code: 0x58)
        }
    }

    /// 非 Unicode 输入路径使用的 US 键位表（Set 1 扫描码）。
    private static let letterScancodes: [Character: UInt16] = [
        "a": 0x1E, "b": 0x30, "c": 0x2E, "d": 0x20, "e": 0x12,
        "f": 0x21, "g": 0x22, "h": 0x23, "i": 0x17, "j": 0x24,
        "k": 0x25, "l": 0x26, "m": 0x32, "n": 0x31, "o": 0x18,
        "p": 0x19, "q": 0x10, "r": 0x13, "s": 0x1F, "t": 0x14,
        "u": 0x16, "v": 0x2F, "w": 0x11, "x": 0x2D, "y": 0x15,
        "z": 0x2C,
    ]

    private static let symbolScancodes: [Character: (code: UInt16, needsShift: Bool)] = [
        "1": (code: 0x02, needsShift: false), "2": (code: 0x03, needsShift: false),
        "3": (code: 0x04, needsShift: false), "4": (code: 0x05, needsShift: false),
        "5": (code: 0x06, needsShift: false), "6": (code: 0x07, needsShift: false),
        "7": (code: 0x08, needsShift: false), "8": (code: 0x09, needsShift: false),
        "9": (code: 0x0A, needsShift: false), "0": (code: 0x0B, needsShift: false),
        "-": (code: 0x0C, needsShift: false), "=": (code: 0x0D, needsShift: false),
        "[": (code: 0x1A, needsShift: false), "]": (code: 0x1B, needsShift: false),
        "\\": (code: 0x2B, needsShift: false), ";": (code: 0x27, needsShift: false),
        "'": (code: 0x28, needsShift: false), "`": (code: 0x29, needsShift: false),
        ",": (code: 0x33, needsShift: false), ".": (code: 0x34, needsShift: false),
        "/": (code: 0x35, needsShift: false), " ": (code: 0x39, needsShift: false),
        "!": (code: 0x02, needsShift: true), "@": (code: 0x03, needsShift: true),
        "#": (code: 0x04, needsShift: true), "$": (code: 0x05, needsShift: true),
        "%": (code: 0x06, needsShift: true), "^": (code: 0x07, needsShift: true),
        "&": (code: 0x08, needsShift: true), "*": (code: 0x09, needsShift: true),
        "(": (code: 0x0A, needsShift: true), ")": (code: 0x0B, needsShift: true),
        "_": (code: 0x0C, needsShift: true), "+": (code: 0x0D, needsShift: true),
        "{": (code: 0x1A, needsShift: true), "}": (code: 0x1B, needsShift: true),
        "|": (code: 0x2B, needsShift: true), ":": (code: 0x27, needsShift: true),
        "\"": (code: 0x28, needsShift: true), "~": (code: 0x29, needsShift: true),
        "<": (code: 0x33, needsShift: true), ">": (code: 0x34, needsShift: true),
        "?": (code: 0x35, needsShift: true),
    ]

    private static func usScancode(for character: Character) -> (code: UInt16, needsShift: Bool)? {
        if let lowerString = character.lowercased().first,
           character.isLetter,
           let code = letterScancodes[lowerString] {
            return (code: code, needsShift: character != lowerString)
        }
        return symbolScancodes[character]
    }

    // MARK: 错误分类

    static func classify(_ failure: RDPConnectionFailure,
                         report: RDPConnectionReport?,
                         host: String, port: Int) -> RemoteErrorInfo {
        switch failure {
        case .addressResolution:
            return RemoteErrorInfo(
                title: "无法解析主机名",
                detail: "找不到 \(host)。检查主机名拼写，或改用 IP。"
            )
        case .connect(let socketError):
            switch socketError.category {
            case .refused:
                return RemoteErrorInfo(
                    title: "连接被拒绝",
                    detail: "\(host):\(port) 拒绝了连接。确认远程桌面服务已启动、端口正确，且防火墙允许 RDP。"
                )
            case .hostUnreachable:
                return RemoteErrorInfo(
                    title: "主机不可达",
                    detail: "无法访问 \(host)。确认 IP 正确、手机与电脑在同一网络，并检查本地网络权限。"
                )
            case .networkUnreachable:
                return RemoteErrorInfo(
                    title: "网络不可达",
                    detail: "当前网络无法到达 \(host)。检查 Wi-Fi 或 VPN 连接。"
                )
            case .timedOut:
                return timeoutInfo(host: host, port: port)
            case .notPermitted:
                return RemoteErrorInfo(
                    title: "本地网络权限被拒绝",
                    detail: "系统不允许访问本地网络。到 设置 → 隐私与安全性 → 本地网络 打开 Adb Toolkit 的权限。"
                )
            case .other:
                return RemoteErrorInfo(
                    title: "连接失败",
                    detail: "\(host):\(port) 连接失败（errno \(socketError.errno.map { String($0) } ?? "未知")）。"
                )
            @unknown default:
                return RemoteErrorInfo(title: "连接失败", detail: "\(host):\(port) 连接失败。")
            }
        case .negotiation(let code):
            if code == .sslNotAllowedByServer {
                return RemoteErrorInfo(
                    title: "服务器只支持旧版 RDP 安全协议",
                    detail: "当前客户端仅支持 TLS / CredSSP（NLA），不支持 Standard RDP Security 与 VeNCrypt。请在服务器启用 NLA/TLS，或改用新版 Windows / GNOME / KRdp。"
                )
            }
            return RemoteErrorInfo(
                title: "RDP 安全协商失败",
                detail: "服务器拒绝了安全协商（\(code.description)）。确认服务器允许 TLS / CredSSP（NLA）。"
            )
        case .noConnectionConfirm(let reason):
            switch reason {
            case .closed:
                return RemoteErrorInfo(
                    title: "连接被关闭",
                    detail: "\(host):\(port) 在 RDP 协商前关闭了连接。确认端口是 RDP 服务，且未达到连接数上限。"
                )
            case .reset:
                return RemoteErrorInfo(
                    title: "连接被重置",
                    detail: "\(host):\(port) 在 RDP 协商前重置了连接。检查网络或防火墙。"
                )
            case .timedOut:
                return timeoutInfo(host: host, port: port)
            case .unexpectedReply(let firstBytes):
                let preview = firstBytes.prefix(16).map { String(format: "%02x", $0) }.joined(separator: " ")
                return RemoteErrorInfo(
                    title: "不是可用的 RDP 服务",
                    detail: "\(host):\(port) 返回的不是 RDP 响应（前 \(firstBytes.prefix(16).count) 字节：\(preview)）。确认端口填写为 3389 或服务器实际 RDP 端口。"
                )
            @unknown default:
                return RemoteErrorInfo(title: "RDP 无响应", detail: "\(host):\(port) 没有返回 RDP 连接确认。")
            }
        case .unsupportedSecurityProtocol:
            return RemoteErrorInfo(
                title: "服务器安全协议不受支持",
                detail: "服务器选择了当前客户端不支持的协议（如 Standard RDP Security）。请开启 NLA/TLS 后重试。"
            )
        case .tls:
            return RemoteErrorInfo(
                title: "TLS 握手失败",
                detail: "与 \(host):\(port) 的 TLS 握手失败。确认端口是 RDP 服务，且服务器证书与 TLS 配置正常。"
            )
        case .tlsKeyUsageIncorrect:
            return RemoteErrorInfo(
                title: "服务器证书不兼容",
                detail: "服务器证书不允许 ECDHE 所需的 digitalSignature 用途，已尝试回退但仍失败。请更换/重新生成服务器证书。"
            )
        case .legacyCredSSPVersion(let version):
            return RemoteErrorInfo(
                title: "CredSSP 版本过旧",
                detail: "服务器要求 CredSSP v\(version)，且来自重定向目标，未允许连接。请更新服务器。"
            )
        case .credentialsRequired:
            return RemoteErrorInfo(
                title: "缺少登录凭据",
                detail: "服务器要求 Network Level Authentication（NLA），请填写用户名和密码。"
            )
        case .credSSP(let status):
            return credentialFailure(status, report: report, host: host)
        case .credSSPClosedAfterCredentials:
            return RemoteErrorInfo(
                title: "登录失败",
                detail: "服务器在验证凭据后断开连接，用户名或密码可能不正确。"
            )
        case .earlyUserAuthorizationDenied:
            return RemoteErrorInfo(
                title: "登录被拒绝",
                detail: "服务器拒绝了 Early User Authorization。检查账号是否有远程登录权限。"
            )
        case .rdSTLS(let resultCode):
            return RemoteErrorInfo(
                title: "重定向认证失败",
                detail: "服务器重定向后的认证被拒绝（\(resultCode.description)）。"
            )
        case .licensing(let errorCode):
            return RemoteErrorInfo(
                title: "RDP 许可错误",
                detail: "服务器许可失败（错误码 \(errorCode)）。确认远程桌面许可状态或稍后重试。"
            )
        case .serverTermination(let termination):
            if termination.isNormalEnd {
                return RemoteErrorInfo(title: "远程会话已结束",
                                       detail: termination.description)
            }
            return RemoteErrorInfo(title: "服务器结束会话",
                                   detail: termination.description)
        case .connectionLost:
            return RemoteErrorInfo(
                title: "连接中断",
                detail: "与 \(host) 的连接已断开。检查网络后重连。"
            )
        case .connectionClosed:
            return RemoteErrorInfo(
                title: "服务器关闭了连接",
                detail: "\(host):\(port) 关闭了连接。"
            )
        case .timedOut:
            return timeoutInfo(host: host, port: port)
        case .cancelled:
            return RemoteErrorInfo(title: "已取消", detail: "连接已取消。")
        case .protocolViolation:
            let detail = report?.error ?? "服务器发送了无法识别的 RDP 数据。"
            return RemoteErrorInfo(title: "RDP 协议错误", detail: detail)
        case .invalidConfiguration:
            return RemoteErrorInfo(
                title: "登录信息无效",
                detail: report?.error ?? "用户名、域或密码过长，无法放进 RDP 登录请求。"
            )
        case .clientFailure:
            return RemoteErrorInfo(
                title: "客户端错误",
                detail: report?.error ?? "本机 RDP 客户端内部错误，请重试。"
            )
        case .graphicsFrameHandler:
            return RemoteErrorInfo(
                title: "画面解码失败",
                detail: report?.error ?? "远程画面解码失败。可尝试降低分辨率或切换画质为「兼容」。"
            )
        case .noFramePresented(let framesReceived, let lastNotPresentedReason):
            let reason = lastNotPresentedReason.map { "\n原因：\($0)" } ?? ""
            return RemoteErrorInfo(
                title: "未收到远程画面",
                detail: "服务器已建立会话，但在超时内没有呈现可解码的画面（收到 \(framesReceived) 帧）。\(reason)\n可尝试切换画质为「兼容」或降低分辨率。"
            )
        @unknown default:
            return RemoteErrorInfo(
                title: "RDP 连接失败",
                detail: report?.error ?? String(describing: failure)
            )
        }
    }

    private static func credentialFailure(_ status: RDPLogonStatus,
                                          report: RDPConnectionReport?,
                                          host: String) -> RemoteErrorInfo {
        let username = report?.username?.isEmpty == false ? report?.username ?? "" : "账号"
        let name = status.name ?? status.description
        if status == .wrongPassword || status == .logonFailure || status == .noSuchUser {
            return RemoteErrorInfo(
                title: "登录失败",
                detail: "\(username)@\(host) 拒绝了用户名或密码（\(name)）。检查账号、密码与域设置。"
            )
        }
        if status == .accountDisabled {
            return RemoteErrorInfo(
                title: "账号已禁用",
                detail: "\(username) 的账号已禁用（\(name)）。"
            )
        }
        if status == .accountLockedOut {
            return RemoteErrorInfo(
                title: "账号已锁定",
                detail: "\(username) 的账号被锁定（\(name)），请稍后再试或联系管理员。"
            )
        }
        if status == .accountExpired {
            return RemoteErrorInfo(
                title: "账号已过期",
                detail: "\(username) 的账号已过期（\(name)）。"
            )
        }
        if status == .passwordExpired || status == .passwordMustChange {
            return RemoteErrorInfo(
                title: "密码已过期",
                detail: "\(username) 的密码已过期或必须修改（\(name)），请先在电脑上登录并修改密码。"
            )
        }
        if status == .logonTypeNotGranted {
            return RemoteErrorInfo(
                title: "不允许远程登录",
                detail: "\(username) 没有远程桌面登录权限（\(name)）。请把账号加入远程桌面用户组。"
            )
        }
        if status == .accessDenied {
            return RemoteErrorInfo(
                title: "访问被拒绝",
                detail: "\(username) 登录被拒绝（\(name)）。"
            )
        }
        return RemoteErrorInfo(
            title: "登录失败",
            detail: "RDP 账号验证失败：\(name)。"
        )
    }

    private static func timeoutInfo(host: String, port: Int) -> RemoteErrorInfo {
        RemoteErrorInfo(
            title: "连接超时",
            detail: "\(Int(RemoteDesktopStore.connectTimeout)) 秒内没有完成连接。确认 \(host):\(port) 在线、RDP 服务已启动，且手机与服务器在同一个网络。"
        )
    }
}
