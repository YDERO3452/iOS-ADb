import ADBKit
import Foundation
import RDPKit
import UIKit

enum RemoteSessionEvent {
    case connected
    case ended(RemoteErrorInfo?)
    case certificateReview(RemoteCertificatePrompt)
    case legacyCredSSPReview(RemoteLegacyCredSSPPrompt)
}

/// 一次远程桌面会话的 UI 状态与输入入口，内部只保留当前协议的后端。
@MainActor
final class RemoteSession: ObservableObject {
    let kind: RemoteProtocolKind
    let label: String
    let clipboardEnabled: Bool
    let canvas = RemoteCanvasSink()

    @Published private(set) var status = "正在连接…"
    @Published private(set) var isConnected = false
    @Published private(set) var toast: String?

    var onEvent: (@MainActor (RemoteSessionEvent) -> Void)?

    private var vnc: VNCSessionBackend?
    private var rdp: RDPSessionBackend?
    private var closed = false
    private var toastTask: Task<Void, Never>?

    init(kind: RemoteProtocolKind, label: String, clipboardEnabled: Bool) {
        self.kind = kind
        self.label = label
        self.clipboardEnabled = clipboardEnabled
    }

    func start(request: RemoteConnectionRequest, password: String,
               allowLegacyCredSSP: Bool = false) {
        switch request.kind {
        case .vnc:
            let backend = VNCSessionBackend(request: request, password: password)
            vnc = backend
            backend.start(
                onEvent: { [weak self] event in
                    self?.handleBackendEvent(event)
                },
                onFrame: { [weak self] frame in
                    Task { @MainActor in
                        self?.canvas.showImage(frame.image, remoteSize: frame.size)
                    }
                }
            )
        case .rdp:
            let backend = RDPSessionBackend(request: request, password: password,
                                            allowLegacyCredSSP: allowLegacyCredSSP)
            rdp = backend
            backend.start(
                onEvent: { [weak self] event in
                    self?.handleBackendEvent(event)
                },
                onFrame: { [weak self] presentation in
                    self?.canvas.presentVideo(presentation)
                }
            )
        }
    }

    private func handleBackendEvent(_ event: RemoteBackendEvent) {
        guard !closed else { return }
        switch event {
        case .connected:
            guard !isConnected else { return }
            isConnected = true
            status = "\(kind.title) 已连接"
            onEvent?(.connected)
        case .ended(let info):
            closed = true
            isConnected = false
            status = info?.title ?? "已断开"
            canvas.clear()
            onEvent?(.ended(info))
        case .certificateReview(let prompt):
            closed = true
            isConnected = false
            status = "等待确认证书"
            canvas.clear()
            onEvent?(.certificateReview(prompt))
        case .legacyCredSSPReview(let prompt):
            closed = true
            isConnected = false
            status = "等待确认 CredSSP"
            canvas.clear()
            onEvent?(.legacyCredSSPReview(prompt))
        case .clipboardText(let text):
            guard clipboardEnabled, !text.isEmpty else { return }
            UIPasteboard.general.string = text
            showToast("已同步远程剪贴板文本")
        }
    }

    func cancelConnect() {
        closed = true
        vnc?.cancel()
        rdp?.cancel()
        vnc = nil
        rdp = nil
        canvas.clear()
        isConnected = false
        status = "已取消"
    }

    func disconnect() {
        closed = true
        vnc?.cancel()
        rdp?.cancel()
        vnc = nil
        rdp = nil
        canvas.clear()
        isConnected = false
        status = "已断开"
        toastTask?.cancel()
        toastTask = nil
        toast = nil
    }

    // MARK: 输入与操作

    func pointerMove(x: UInt16, y: UInt16) {
        vnc?.mouseMove(x: x, y: y)
        rdp?.pointerMove(x: x, y: y)
    }

    func pointerButton(_ button: RemotePointerButtonKind, down: Bool, x: UInt16, y: UInt16) {
        vnc?.mouseButton(button, down: down, x: x, y: y)
        rdp?.pointerButton(button, down: down, x: x, y: y)
    }

    func sendSpecialKey(_ key: RemoteSpecialKey, modifiers: RemoteModifiers) {
        vnc?.sendSpecialKey(key, modifiers: modifiers)
        rdp?.sendSpecialKey(key, modifiers: modifiers)
    }

    func sendText(_ text: String, modifiers: RemoteModifiers) {
        vnc?.sendText(text, modifiers: modifiers)
        rdp?.sendText(text, modifiers: modifiers)
    }

    func sendLocalClipboard() {
        guard clipboardEnabled else {
            showToast("剪贴板同步未开启")
            return
        }
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showToast("本机剪贴板没有文本")
            return
        }
        switch kind {
        case .vnc:
            showToast("VNC 剪贴板由库自动同步，请开启剪贴板同步后重连")
        case .rdp:
            if rdp?.publishClipboardText(text) == true {
                showToast("已发送剪贴板文本")
            } else {
                showToast("远程剪贴板通道尚未就绪")
            }
        }
    }

    func changeResolution(_ option: RDPResolutionOption) {
        guard kind == .rdp else { return }
        let size = option.pixelSize()
        if rdp?.changeResolution(width: size.width, height: size.height) == true {
            showToast("已请求分辨率 \(size.width) × \(size.height)")
        } else {
            showToast("服务器不支持动态调整分辨率")
        }
    }

    private func showToast(_ text: String) {
        toastTask?.cancel()
        toast = text
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
}

@MainActor
final class RemoteDesktopStore: ObservableObject {
    static let connectTimeout: TimeInterval = 12
    private static let maxHosts = 30

    @Published private(set) var hosts: [RemoteHostRecord] = []
    @Published private(set) var savedPasswordHosts: Set<String> = []
    @Published private(set) var session: RemoteSession?
    /// 最近一次尝试连接的输入，连接失败/证书确认返回表单时用来回填。
    @Published private(set) var lastRequest: RemoteConnectionRequest?
    @Published private(set) var connecting = false
    @Published var error: RemoteErrorInfo?
    @Published var certificateReview: RemoteCertificateReview?
    @Published var legacyCredSSPReview: RemoteLegacyCredSSPReview?

    private var connectGeneration = GenerationCounter()
    private var timeoutTask: Task<Void, Never>?
    private var legacyConsent = RDPLegacyCredSSPConsent()

    init() {
        hosts = RemoteHostsStore.load()
        refreshAllSavedFlags()
    }

    func hasSavedPassword(for record: RemoteHostRecord) -> Bool {
        savedPasswordHosts.contains(record.credentialID)
    }

    private func refreshAllSavedFlags() {
        var saved = Set<String>()
        for record in hosts where RemoteCredentialStore.hasPassword(id: record.credentialID) {
            saved.insert(record.credentialID)
        }
        savedPasswordHosts = saved
    }

    private func refreshSavedFlags(credentialID: String) {
        if RemoteCredentialStore.hasPassword(id: credentialID) {
            savedPasswordHosts.insert(credentialID)
        } else {
            savedPasswordHosts.remove(credentialID)
        }
    }

    // MARK: 连接

    func connect(_ request: RemoteConnectionRequest) {
        guard session == nil, !connecting else { return }

        let host = request.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            error = RemoteErrorInfo(title: "主机为空", detail: "请输入远程主机的 IP 或域名。")
            return
        }
        guard (1...65535).contains(request.port) else {
            error = RemoteErrorInfo(title: "端口无效",
                                    detail: "端口必须在 1–65535 之间。VNC 默认 5900，RDP 默认 3389。")
            return
        }

        var normalized = request
        normalized.host = host
        normalized.username = request.username.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.domain = request.domain.trimmingCharacters(in: .whitespacesAndNewlines)

        let saved = RemoteCredentialStore.loadPassword(id: normalized.credentialID)
        let password = normalized.password.isEmpty ? (saved ?? "") : normalized.password

        switch normalized.kind {
        case .vnc:
            break
        case .rdp:
            guard !normalized.username.isEmpty else {
                error = RemoteErrorInfo(title: "缺少用户名",
                                        detail: "RDP 登录需要用户名（可填 用户名 或 域\\用户名）。")
                return
            }
            guard !password.isEmpty else {
                error = RemoteErrorInfo(title: "缺少密码",
                                        detail: "请输入 Windows 账号密码，或从已保存密码的主机进入。")
                return
            }
            do {
                _ = try RDPCredentials.validated(
                    username: normalized.username,
                    domain: normalized.domain.isEmpty ? nil : normalized.domain,
                    password: password
                )
            } catch let caught {
                self.error = RemoteErrorInfo(title: "登录信息无效", detail: "\(caught)")
                return
            }
        }

        var allowLegacyCredSSP = false
        if normalized.kind == .rdp {
            if let target = try? RDPConnectionTarget(
                host: normalized.host, port: UInt16(clamping: normalized.port)) {
                allowLegacyCredSSP = legacyConsent.connect(to: target)
            } else {
                legacyConsent.reset()
            }
        } else {
            legacyConsent.reset()
        }

        let label: String
        lastRequest = normalized
        if normalized.username.isEmpty {
            label = "\(host):\(normalized.port)"
        } else if normalized.domain.isEmpty {
            label = "\(normalized.username)@\(host):\(normalized.port)"
        } else {
            label = "\(normalized.domain)\\\(normalized.username)@\(host):\(normalized.port)"
        }

        let generation = connectGeneration.next()
        let newSession = RemoteSession(
            kind: normalized.kind,
            label: label,
            clipboardEnabled: normalized.clipboardEnabled
        )
        newSession.onEvent = { [weak self, weak newSession] event in
            guard let self, let newSession,
                  self.session === newSession,
                  self.connectGeneration.isCurrent(generation) else { return }
            self.handle(event, request: normalized, password: password)
        }

        session = newSession
        connecting = true
        error = nil
        certificateReview = nil
        legacyCredSSPReview = nil
        newSession.start(request: normalized, password: password,
                         allowLegacyCredSSP: allowLegacyCredSSP)

        let seconds = Self.connectTimeout
        let timeoutDetail = "\(Int(seconds)) 秒内没有完成 \(normalized.kind.title) 连接。确认 \(host):\(normalized.port) 在线、\(normalized.kind.serviceName) 服务已启动，且手机与服务器在同一个网络。"
        timeoutTask?.cancel()
        timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            guard let self, self.connectGeneration.isCurrent(generation), self.connecting else { return }
            self.connectGeneration.invalidate()
            self.session?.cancelConnect()
            self.session = nil
            self.connecting = false
            self.timeoutTask = nil
            self.legacyConsent.reset()
            self.error = RemoteErrorInfo(title: "连接超时", detail: timeoutDetail)
        }
    }

    func saveHost(_ request: RemoteConnectionRequest) {
        guard !request.host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (1...65535).contains(request.port),
              request.kind == .vnc || !request.username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error = RemoteErrorInfo(title: "主机信息不完整", detail: "请填写主机、有效端口；RDP 还需要用户名。")
            return
        }
        var saved = request
        saved.saveHost = true
        remember(saved)
    }

    private func handle(_ event: RemoteSessionEvent,
                        request: RemoteConnectionRequest,
                        password: String) {
        switch event {
        case .connected:
            connecting = false
            timeoutTask?.cancel()
            timeoutTask = nil
            persistCredentials(for: request, password: password)
            remember(request)
        case .ended(let info):
            timeoutTask?.cancel()
            timeoutTask = nil
            session = nil
            connecting = false
            connectGeneration.invalidate()
            if let info {
                error = info
            }
        case .certificateReview(let prompt):
            timeoutTask?.cancel()
            timeoutTask = nil
            session = nil
            connecting = false
            connectGeneration.invalidate()
            certificateReview = RemoteCertificateReview(
                host: prompt.host,
                port: prompt.port,
                isChange: prompt.isChange,
                oldFingerprint: prompt.oldFingerprint,
                newFingerprint: prompt.newFingerprint,
                request: request
            )
        case .legacyCredSSPReview(let prompt):
            timeoutTask?.cancel()
            timeoutTask = nil
            session = nil
            connecting = false
            connectGeneration.invalidate()
            guard let target = try? RDPConnectionTarget(host: prompt.host, port: prompt.port) else {
                return
            }
            legacyConsent.connectionEnded(
                target,
                failure: .legacyCredSSPVersion(version: prompt.version),
                redirectionDepth: 0)
            guard legacyConsent.offer != nil else { return }
            legacyCredSSPReview = RemoteLegacyCredSSPReview(
                host: prompt.host,
                port: prompt.port,
                version: prompt.version,
                request: request
            )
        }
    }

    private func persistCredentials(for request: RemoteConnectionRequest, password: String) {
        let id = request.credentialID
        if request.savePassword {
            if !password.isEmpty {
                RemoteCredentialStore.savePassword(password, id: id)
            }
        } else {
            RemoteCredentialStore.deletePassword(id: id)
        }
        refreshSavedFlags(credentialID: id)
    }

    private func remember(_ request: RemoteConnectionRequest) {
        let record = RemoteHostRecord(
            kind: request.kind,
            host: request.host,
            port: request.port,
            username: request.username,
            domain: request.domain,
            saved: request.saveHost,
            lastUsed: Date()
        )
        hosts.removeAll { $0.id == record.id }
        hosts.insert(record, at: 0)
        if hosts.count > Self.maxHosts {
            hosts = Array(hosts.prefix(Self.maxHosts))
        }
        RemoteHostsStore.save(hosts)
        refreshSavedFlags(credentialID: record.credentialID)
    }

    func forget(_ record: RemoteHostRecord) {
        hosts.removeAll { $0.id == record.id }
        RemoteHostsStore.save(hosts)
        RemoteCredentialStore.deletePassword(id: record.credentialID)
        if record.kind == .rdp {
            RDPCertificateStore.remove(host: record.host, port: record.port)
        }
        refreshSavedFlags(credentialID: record.credentialID)
    }

    // MARK: 取消 / 断开 / 证书确认

    func cancelConnect() {
        guard connecting else { return }
        timeoutTask?.cancel()
        timeoutTask = nil
        connectGeneration.invalidate()
        session?.cancelConnect()
        session = nil
        connecting = false
    }

    func disconnectSession() {
        timeoutTask?.cancel()
        timeoutTask = nil
        connectGeneration.invalidate()
        session?.disconnect()
        session = nil
        connecting = false
    }

    func close() {
        disconnectSession()
        error = nil
        certificateReview = nil
        legacyCredSSPReview = nil
        legacyConsent.reset()
        lastRequest = nil
    }

    func dismissError() {
        error = nil
    }

    func cancelCertificateReview() {
        certificateReview = nil
    }

    func cancelLegacyCredSSPReview() {
        legacyCredSSPReview = nil
        legacyConsent.reset()
    }

    func allowLegacyCredSSP(_ review: RemoteLegacyCredSSPReview) {
        legacyCredSSPReview = nil
        guard let target = try? RDPConnectionTarget(host: review.host, port: review.port) else {
            error = RemoteErrorInfo(title: "地址无效", detail: "\(review.host):\(review.port)")
            return
        }
        legacyConsent.reset()
        legacyConsent.connectionEnded(
            target,
            failure: .legacyCredSSPVersion(version: review.version),
            redirectionDepth: 0)
        guard legacyConsent.allow() else {
            error = RemoteErrorInfo(title: "确认已失效", detail: "请重新连接。")
            return
        }
        connect(review.request)
    }

    func trustCertificate(_ review: RemoteCertificateReview) {
        certificateReview = nil
        RDPCertificateStore.save(sha256: review.newFingerprint,
                                 host: review.host,
                                 port: Int(review.port))
        connect(review.request)
    }
}
