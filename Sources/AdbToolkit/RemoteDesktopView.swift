import Foundation
import SwiftUI
import UIKit

// MARK: - 远程桌面入口（MD3）
//
// 主机列表 → 手动连接（VNC / RDP，密码存 Keychain）→ 会话画面、缩放平移、
// 触控转鼠标、键盘与特殊键；RDP 首次/变更证书指纹需确认后才发送凭据。

struct RemoteDesktopSheet: View {
    @StateObject private var store: RemoteDesktopStore
    private let initialHost: String
    private let initialPort: Int?
    private let initialKind: RemoteProtocolKind?
    @Environment(\.dismiss) private var dismiss

    init(initialHost: String = "", initialPort: Int? = nil, initialKind: RemoteProtocolKind? = nil) {
        self.initialHost = initialHost
        self.initialPort = initialPort
        self.initialKind = initialKind
        _store = StateObject(wrappedValue: RemoteDesktopStore())
    }

    var body: some View {
        Group {
            if let session = store.session {
                RemoteSessionScreen(store: store, session: session)
            } else {
                NavigationStack {
                    RemoteConnectView(store: store,
                                      initialHost: initialHost,
                                      initialPort: initialPort,
                                      initialKind: initialKind)
                        .background(AppBackground())
                        .navigationTitle("远程桌面")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("关闭") { dismiss() }
                                    .font(MDType.label)
                                    .foregroundStyle(Color.md3Primary)
                            }
                        }
                }
            }
        }
        .md3Dialog(
            title: certificateTitle,
            message: certificateMessage,
            isPresented: Binding(
                get: { store.certificateReview != nil },
                set: { if !$0 { store.cancelCertificateReview() } }
            ),
            actions: certificateActions
        )
        .md3Dialog(
            title: legacyCredSSPTitle,
            message: legacyCredSSPMessage,
            isPresented: Binding(
                get: { store.legacyCredSSPReview != nil },
                set: { if !$0 { store.cancelLegacyCredSSPReview() } }
            ),
            actions: legacyCredSSPActions
        )
        .md3Dialog(
            title: store.error?.title ?? "提示",
            message: store.error?.detail ?? "",
            isPresented: Binding(
                get: { store.error != nil },
                set: { if !$0 { store.dismissError() } }
            ),
            actions: [MDDialogAction(title: "好") { store.dismissError() }]
        )
        .onDisappear { store.close() }
    }

    private var certificateTitle: String {
        store.certificateReview?.isChange == true ? "RDP 证书已变更" : "确认 RDP 证书"
    }

    private var certificateMessage: String {
        guard let review = store.certificateReview else { return "" }
        let target = "\(review.host):\(review.port)"
        if review.isChange {
            return "警告：\(target) 的证书指纹与上次信任的不同。\n\n上次：\(review.oldFingerprint ?? "未知")\n本次：\(review.newFingerprint)\n\n可能是服务器重装或证书更新；如果你没有改过服务器，可能存在中间人攻击。确认指纹无误后再信任。"
        }
        return "首次连接 \(target)，服务器出示的是自签名或不受系统信任的证书。\n\n证书 SHA-256 指纹：\n\(review.newFingerprint)\n\n确认前不会发送账号密码。核对指纹无误后再信任。"
    }

    private var certificateActions: [MDDialogAction] {
        guard let review = store.certificateReview else { return [] }
        return [
            MDDialogAction(title: "取消") { store.cancelCertificateReview() },
            MDDialogAction(title: review.isChange ? "信任新证书并连接" : "信任并连接",
                           destructive: review.isChange) {
                store.trustCertificate(review)
            },
        ]
    }

    private var legacyCredSSPTitle: String {
        "CredSSP 版本过旧"
    }

    private var legacyCredSSPMessage: String {
        guard let review = store.legacyCredSSPReview else { return "" }
        return "\(review.host):\(review.port) 要求 CredSSP v\(review.version)（旧版，存在安全风险）。仅本次允许连接？"
    }

    private var legacyCredSSPActions: [MDDialogAction] {
        guard let review = store.legacyCredSSPReview else { return [] }
        return [
            MDDialogAction(title: "取消") { store.cancelLegacyCredSSPReview() },
            MDDialogAction(title: "仍要连接", destructive: true) {
                store.allowLegacyCredSSP(review)
            },
        ]
    }
}

// MARK: - 连接页

private enum RemoteTime {
    static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    static func lastUsed(_ date: Date) -> String {
        relative.localizedString(for: date, relativeTo: Date())
    }
}

private struct RemoteConnectView: View {
    @ObservedObject var store: RemoteDesktopStore

    @State private var kind: RemoteProtocolKind
    @State private var host: String
    @State private var portText: String
    @State private var username: String
    @State private var domain: String
    @State private var password: String
    @State private var savePassword: Bool
    @State private var saveHost: Bool
    @State private var clipboardEnabled: Bool
    @State private var vncQuality: VNCQualityPreset
    @State private var rdpQuality: RDPQualityPreset
    @State private var rdpResolution: RDPResolutionOption
    @State private var pendingForget: RemoteHostRecord?

    init(store: RemoteDesktopStore,
         initialHost: String = "",
         initialPort: Int? = nil,
         initialKind: RemoteProtocolKind? = nil) {
        _store = ObservedObject(wrappedValue: store)
        let draft = store.lastRequest
        let providedHost = initialHost.trimmingCharacters(in: .whitespacesAndNewlines)
        let useDraft = providedHost.isEmpty
        let resolvedKind = useDraft
            ? (draft?.kind ?? initialKind ?? .vnc)
            : (initialKind ?? draft?.kind ?? .vnc)
        let resolvedHost = useDraft ? (draft?.host ?? "") : providedHost
        let resolvedPort = useDraft
            ? (draft?.port ?? resolvedKind.defaultPort)
            : (initialPort ?? resolvedKind.defaultPort)
        _kind = State(initialValue: resolvedKind)
        _host = State(initialValue: resolvedHost)
        _portText = State(initialValue: String(resolvedPort))
        _username = State(initialValue: useDraft ? (draft?.username ?? "") : "")
        _domain = State(initialValue: useDraft ? (draft?.domain ?? "") : "")
        _password = State(initialValue: useDraft ? (draft?.password ?? "") : "")
        _savePassword = State(initialValue: useDraft ? (draft?.savePassword ?? true) : true)
        _saveHost = State(initialValue: useDraft ? (draft?.saveHost ?? true) : true)
        _clipboardEnabled = State(initialValue: useDraft
            ? (draft?.clipboardEnabled ?? (resolvedKind == .rdp))
            : (resolvedKind == .rdp))
        _vncQuality = State(initialValue: useDraft ? (draft?.vncQuality ?? .balanced) : .balanced)
        _rdpQuality = State(initialValue: useDraft ? (draft?.rdpQuality ?? .auto) : .auto)
        _rdpResolution = State(initialValue: useDraft ? (draft?.rdpResolution ?? .r1280x720) : .r1280x720)
        _pendingForget = State(initialValue: nil)
    }

    private var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedUser: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedDomain: String {
        domain.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var portValue: Int {
        let text = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return kind.defaultPort }
        return Int(text) ?? 0
    }

    private var portValid: Bool {
        (1...65535).contains(portValue)
    }

    private var currentCredentialID: String {
        RemoteConnectionRequest.credentialID(kind: kind, host: trimmedHost, port: portValue,
                                             username: trimmedUser, domain: trimmedDomain)
    }

    private var savedPasswordExists: Bool {
        store.savedPasswordHosts.contains(currentCredentialID)
    }

    private var canConnect: Bool {
        guard !trimmedHost.isEmpty, portValid else { return false }
        switch kind {
        case .vnc:
            return true
        case .rdp:
            return !trimmedUser.isEmpty && (!password.isEmpty || savedPasswordExists)
        }
    }

    private var savedHosts: [RemoteHostRecord] {
        store.hosts.filter(\.saved)
    }

    private var recentHosts: [RemoteHostRecord] {
        store.hosts.filter { !$0.saved }
    }

    private var passwordPlaceholder: String {
        if savedPasswordExists { return "已保存，留空沿用" }
        return kind == .vnc ? "VNC 密码（无认证可留空）" : "Windows 密码"
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                hostsSections
                connectSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .alert(item: $pendingForget) { record in
            Alert(
                title: Text("删除主机"),
                message: Text("删除「\(record.label)」的主机记录、已保存密码和已信任的 RDP 证书？"),
                primaryButton: .destructive(Text("删除")) { store.forget(record) },
                secondaryButton: .cancel(Text("取消"))
            )
        }
    }

    // MARK: 主机列表

    @ViewBuilder
    private var hostsSections: some View {
        if !savedHosts.isEmpty {
            MDSection("已保存", footer: "点按主机进入编辑；长按可编辑或删除主机、凭据和已信任证书。") {
                ForEach(Array(savedHosts.enumerated()), id: \.element.id) { index, record in
                    if index > 0 { MDDivider() }
                    hostRowButton(record)
                }
            }
        }
        if !recentHosts.isEmpty {
            MDSection("最近", footer: savedHosts.isEmpty
                      ? "点按主机进入编辑；长按可编辑或删除记录。"
                      : nil) {
                ForEach(Array(recentHosts.enumerated()), id: \.element.id) { index, record in
                    if index > 0 { MDDivider() }
                    hostRowButton(record)
                }
            }
        }
        if store.hosts.isEmpty {
            MDSection("主机") { emptyHosts }
        }
    }

    private var emptyHosts: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "display")
                .font(.system(size: 22))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("还没有远程主机")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                Text("在下方填写地址并连接成功后，会出现在这里；未勾选保存的会留在「最近」。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private func hostRowButton(_ record: RemoteHostRecord) -> some View {
        Button {
            fill(record)
        } label: {
            hostRow(record)
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button {
                fill(record)
            } label: {
                Label("编辑主机", systemImage: "pencil")
            }
            Button(role: .destructive) {
                pendingForget = record
            } label: {
                Label("删除主机和凭据", systemImage: "trash")
            }
        }
    }

    private func hostRow(_ record: RemoteHostRecord) -> some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: MDShape.small, style: .continuous)
                    .fill(record.kind == .rdp ? Color.md3SecondaryContainer : Color.md3PrimaryContainer)
                Image(systemName: record.kind.symbol)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(record.kind == .rdp
                                     ? Color.md3OnSecondaryContainer
                                     : Color.md3OnPrimaryContainer)
            }
            .frame(width: 36, height: 36)
            .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(record.label)
                        .font(MDType.body)
                        .foregroundStyle(Color.md3OnSurface)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(record.kind.title)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Color.md3OnSecondaryContainer)
                        .padding(.horizontal, 6)
                        .frame(height: 16)
                        .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(Color.md3SecondaryContainer))
                }
                Text(hostSubtitle(record))
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 58)
        .contentShape(Rectangle())
    }

    private func hostSubtitle(_ record: RemoteHostRecord) -> String {
        let credential = store.hasSavedPassword(for: record) ? "密码已保存" : "每次输入密码"
        let user = record.username.isEmpty ? record.kind.title : record.username
        return "\(record.endpoint) · \(user) · \(credential) · \(RemoteTime.lastUsed(record.lastUsed))"
    }

    private func connectSaved(_ record: RemoteHostRecord) {
        var request = RemoteConnectionRequest()
        request.kind = record.kind
        request.host = record.host
        request.port = record.port
        request.username = record.username
        request.domain = record.domain
        request.password = ""
        request.savePassword = true
        request.saveHost = record.saved
        request.clipboardEnabled = record.kind == .rdp
        store.connect(request)
    }

    private func fill(_ record: RemoteHostRecord) {
        kind = record.kind
        host = record.host
        portText = String(record.port)
        username = record.username
        domain = record.domain
        password = ""
        clipboardEnabled = record.kind == .rdp
    }

    // MARK: 连接表单

    private var connectSection: some View {
        MDSection("连接", footer: "密码只保存在本机 Keychain。VNC 由 RoyalVNCKit 实现，RDP 由 RDPKit 实现；RDP 自签证书首次连接或变更时会先确认指纹。") {
            VStack(alignment: .leading, spacing: 12) {
                kindPicker
                HStack(alignment: .top, spacing: 10) {
                    MDFilledField(
                        label: "主机",
                        placeholder: "192.168.1.10 或主机名",
                        text: $host,
                        keyboard: .URL,
                        mono: true
                    )
                    MDFilledField(
                        label: "端口",
                        placeholder: String(kind.defaultPort),
                        text: $portText,
                        keyboard: .numberPad,
                        mono: true
                    )
                    .frame(width: 92)
                }

                if kind == .rdp {
                    HStack(alignment: .top, spacing: 10) {
                        MDFilledField(
                            label: "用户名",
                            placeholder: "Windows 用户",
                            text: $username,
                            keyboard: .asciiCapable,
                            mono: true
                        )
                        MDFilledField(
                            label: "域（可选）",
                            placeholder: "DOMAIN",
                            text: $domain,
                            keyboard: .asciiCapable,
                            mono: true
                        )
                        .frame(width: 112)
                    }
                } else {
                    MDFilledField(
                        label: "用户名（可选）",
                        placeholder: "Apple Remote Desktop / UltraVNC 需要",
                        text: $username,
                        keyboard: .asciiCapable,
                        mono: true
                    )
                }

                MDFilledField(
                    label: "密码",
                    placeholder: passwordPlaceholder,
                    text: $password,
                    secure: true
                )

                qualityOptions
                toggles

                HStack(spacing: 12) {
                    MDButton(title: "保存主机", symbol: "bookmark", style: .tonal) {
                        store.saveHost(currentRequest)
                    }
                    MDButton(title: "连接", symbol: "arrow.right.circle", style: .filled) {
                        connect()
                    }
                    .disabled(!canConnect)
                    Spacer(minLength: 0)
                }
            }
            .padding(16)
        }
    }

    private var kindPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("协议")
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .padding(.leading, 4)
            HStack(spacing: 8) {
                ForEach(RemoteProtocolKind.allCases, id: \.self) { item in
                    MDChip(title: item.title, selected: kind == item) {
                        selectKind(item)
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    private func selectKind(_ newKind: RemoteProtocolKind) {
        let oldKind = kind
        guard oldKind != newKind else { return }
        let oldDefault = String(oldKind.defaultPort)
        kind = newKind
        let trimmedPort = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPort.isEmpty || trimmedPort == oldDefault {
            portText = String(newKind.defaultPort)
        }
        clipboardEnabled = newKind == .rdp
    }

    @ViewBuilder
    private var qualityOptions: some View {
        if kind == .vnc {
            VStack(alignment: .leading, spacing: 8) {
                Text("画质（色深）")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .padding(.leading, 4)
                HStack(spacing: 8) {
                    ForEach(VNCQualityPreset.allCases, id: \.self) { preset in
                        MDChip(title: preset.title, selected: vncQuality == preset) {
                            vncQuality = preset
                        }
                    }
                    Spacer(minLength: 0)
                }
                Text("\(vncQuality.detail) VNC 分辨率由服务器决定，客户端只选择色深与编码。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 4)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("画质")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .padding(.leading, 4)
                HStack(spacing: 8) {
                    ForEach(RDPQualityPreset.allCases, id: \.self) { preset in
                        MDChip(title: preset.title, selected: rdpQuality == preset) {
                            rdpQuality = preset
                        }
                    }
                    Spacer(minLength: 0)
                }
                Text(rdpQuality.detail)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 4)

                Text("分辨率")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .padding(.leading, 4)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(RDPResolutionOption.allCases, id: \.self) { option in
                            MDChip(title: option.title, selected: rdpResolution == option) {
                                rdpResolution = option
                            }
                        }
                    }
                }
                Text("连接后若服务器支持 Display Control，可在会话顶部继续调整分辨率。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 4)
            }
        }
    }

    private var toggles: some View {
        VStack(spacing: 0) {
            toggleRow(
                title: "保存密码到 Keychain",
                subtitle: "只存在本机钥匙串，不写配置文件",
                symbol: "lock.shield",
                isOn: $savePassword
            )
            toggleRow(
                title: "保存到主机列表",
                subtitle: "关闭后只保留在「最近」，不加入「已保存」",
                symbol: "star",
                isOn: $saveHost
            )
            toggleRow(
                title: "同步剪贴板文本",
                subtitle: kind == .vnc
                    ? "通过 RoyalVNCKit 自动读写剪贴板，首次可能触发 iOS 粘贴确认"
                    : "启用 RDP 剪贴板通道；会话中可发送本机文本并接收远程复制的文本（Windows 11 连接时可能清空远程剪贴板）",
                symbol: "doc.on.clipboard",
                isOn: $clipboardEnabled
            )
        }
    }

    private func toggleRow(title: String, subtitle: String,
                           symbol: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 20))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                Text(subtitle)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            MDSwitch(isOn: isOn)
                .accessibilityLabel(title)
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 48)
    }

    private func connect() {
        store.connect(currentRequest)
    }

    private var currentRequest: RemoteConnectionRequest {
        var request = RemoteConnectionRequest()
        request.kind = kind
        request.host = trimmedHost
        request.port = portValue
        request.username = trimmedUser
        request.domain = trimmedDomain
        request.password = password
        request.savePassword = savePassword
        request.saveHost = saveHost
        request.clipboardEnabled = clipboardEnabled
        request.vncQuality = vncQuality
        request.rdpQuality = rdpQuality
        request.rdpResolution = rdpResolution
        return request
    }
}

// MARK: - 会话页

private struct RemoteSessionScreen: View {
    @ObservedObject var store: RemoteDesktopStore
    @ObservedObject var session: RemoteSession

    @State private var keyboardVisible = false
    @State private var rightClickMode = false
    @State private var modifiers = RemoteModifiers()
    @State private var showResolutionMenu = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                Rectangle().fill(Color.md3OutlineVariant).frame(height: 1)
                ZStack {
                    RemoteCanvasRepresentable(
                        sink: session.canvas,
                        isRightClick: rightClickMode,
                        onPointerMove: { x, y in
                            session.pointerMove(x: x, y: y)
                        },
                        onPointerButton: { button, down, x, y in
                            session.pointerButton(button, down: down, x: x, y: y)
                        }
                    )
                    if !session.isConnected {
                        connectingOverlay
                    }
                    if let toast = session.toast {
                        VStack {
                            Spacer()
                            MDToast(text: toast)
                                .padding(.bottom, 16)
                        }
                        .allowsHitTesting(false)
                    }
                    RemoteKeyboardField(
                        isActive: $keyboardVisible,
                        onText: { text in
                            session.sendText(text, modifiers: modifiers)
                            consumeModifiers()
                        },
                        onSpecialKey: { key in
                            session.sendSpecialKey(key, modifiers: modifiers)
                            consumeModifiers()
                        },
                        onBackspace: {
                            session.sendSpecialKey(.backspace, modifiers: modifiers)
                            consumeModifiers()
                        },
                        onReturn: {
                            session.sendSpecialKey(.returnKey, modifiers: modifiers)
                            consumeModifiers()
                        }
                    )
                    .frame(width: 1, height: 1)
                    .position(x: 1, y: 1)
                    .opacity(0.02)
                    .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Rectangle().fill(Color.md3OutlineVariant).frame(height: 1)
                controlBar
                RemoteKeyBar(
                    modifiers: $modifiers,
                    commandTitle: session.kind == .rdp ? "Win" : "⌘",
                    isConnected: session.isConnected
                ) { key in
                    session.sendSpecialKey(key, modifiers: modifiers)
                    consumeModifiers()
                }
            }
        }
        .md3Menu(title: "分辨率", isPresented: $showResolutionMenu, items: resolutionItems)
        .onChange(of: session.isConnected) { _, connected in
            if !connected {
                keyboardVisible = false
                rightClickMode = false
                modifiers = []
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                store.disconnectSession()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Color.md3OnSurface)
                    .frame(width: 40, height: 40)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("断开并返回")

            Circle()
                .fill(session.isConnected ? Color.md3Tertiary : Color.md3OnSurfaceVariant)
                .frame(width: 7, height: 7)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 1) {
                Text(session.label)
                    .font(MDType.bodyStrong)
                    .foregroundStyle(Color.md3OnSurface)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(session.status)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Button {
                store.disconnectSession()
            } label: {
                Text("断开")
                    .font(MDType.label)
                    .foregroundStyle(Color.md3Error)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 40)
                    .contentShape(Capsule())
            }
            .buttonStyle(MDStateLayerStyle(stateLayer: Color.md3Error, shape: Capsule()))
        }
        .padding(.horizontal, 8)
        .frame(minHeight: 48)
        .background(.ultraThinMaterial)
    }

    private var controlBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                MDChip(title: "右键点按", selected: rightClickMode) {
                    rightClickMode.toggle()
                }
                MDChip(title: keyboardVisible ? "收起键盘" : "键盘", selected: keyboardVisible) {
                    keyboardVisible.toggle()
                }
                MDChip(title: "适应屏幕", selected: false) {
                    session.canvas.resetViewport()
                }
                if session.kind == .rdp {
                    MDChip(title: "分辨率", selected: false) {
                        showResolutionMenu = true
                    }
                    if session.clipboardEnabled {
                        MDChip(title: "发送剪贴板", selected: false) {
                            session.sendLocalClipboard()
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(.ultraThinMaterial)
        .disabled(!session.isConnected)
        .opacity(session.isConnected ? 1 : 0.45)
    }

    private var connectingOverlay: some View {
        VStack(spacing: 14) {
            MDIndeterminateBar()
                .frame(width: 180)
            Text("正在连接 \(session.label)…")
                .font(MDType.bodyStrong)
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
            Text("最多等待 \(Int(RemoteDesktopStore.connectTimeout)) 秒")
                .font(MDType.labelSmall)
                .foregroundStyle(Color.white.opacity(0.7))
            MDButton(title: "取消", style: .tonal) {
                store.cancelConnect()
            }
        }
        .padding(24)
        .frame(maxWidth: 300)
        .background(
            RoundedRectangle(cornerRadius: MDShape.large, style: .continuous)
                .fill(Color.black.opacity(0.72))
        )
    }

    private var resolutionItems: [MDDialogAction] {
        RDPResolutionOption.allCases.map { option in
            MDDialogAction(title: option.title) {
                session.changeResolution(option)
            }
        }
    }

    private func consumeModifiers() {
        if !modifiers.isEmpty {
            modifiers = []
        }
    }
}
