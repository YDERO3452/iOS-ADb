import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - SSH 终端入口（MD3）
//
// 主机列表 → 手动连接（密码 / OpenSSH Ed25519 私钥，凭据存 Keychain）
// → 主机指纹首次确认/变更提示 → 复用 SwiftTerm 终端界面。

struct SSHSheet: View {
    @StateObject private var store: SSHStore
    private let initialHost: String
    private let initialPort: Int
    @Environment(\.dismiss) private var dismiss

    init(initialHost: String = "", initialPort: Int = 22) {
        self.initialHost = initialHost
        self.initialPort = initialPort
        _store = StateObject(wrappedValue: SSHStore())
    }

    var body: some View {
        Group {
            if let session = store.session {
                SSHTerminalScreen(store: store, session: session)
            } else {
                NavigationStack {
                    SSHConnectView(store: store, initialHost: initialHost, initialPort: initialPort)
                        .background(AppBackground())
                        .navigationTitle("SSH 终端")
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
            title: store.hostKeyReview?.isChange == true ? "主机指纹已变更" : "确认主机指纹",
            message: hostKeyMessage,
            isPresented: Binding(
                get: { store.hostKeyReview != nil },
                set: { if !$0 { store.cancelHostKeyReview() } }
            ),
            actions: hostKeyActions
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

    private var hostKeyMessage: String {
        guard let review = store.hostKeyReview else { return "" }
        let target = "\(review.host):\(review.port)"
        if review.isChange {
            return "警告：\(target) 的主机指纹与上次记录不同。\n\n上次：\(review.oldFingerprint ?? "未知")\n本次：\(review.newFingerprint)\n\n可能是服务器重装或更换了密钥；如果你没有改过服务器，可能存在中间人攻击。确认指纹无误后再信任。"
        }
        return "首次连接 \(target)。\n\n服务器指纹：\n\(review.newFingerprint)\n\n核对指纹与服务器管理员提供的一致后再信任。"
    }

    private var hostKeyActions: [MDDialogAction] {
        guard let review = store.hostKeyReview else { return [] }
        return [
            MDDialogAction(title: "取消") { store.cancelHostKeyReview() },
            MDDialogAction(title: review.isChange ? "信任新指纹并连接" : "信任并连接",
                           destructive: review.isChange) {
                store.trustPendingHostKey()
            },
        ]
    }
}

// MARK: - 连接页

private enum SSHTime {
    static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    static func lastUsed(_ date: Date) -> String {
        relative.localizedString(for: date, relativeTo: Date())
    }
}

private struct SSHConnectView: View {
    @ObservedObject var store: SSHStore

    @State private var host: String
    @State private var portText: String
    @State private var username = ""
    @State private var auth: SSHAuthKind = .password
    @State private var password = ""
    @State private var privateKeyText = ""
    @State private var keyPassphrase = ""
    @State private var savePassword = true
    @State private var saveKey = true
    @State private var showKeyPicker = false
    @State private var keyImportMessage: String?
    @State private var pendingForget: SSHHostRecord?

    init(store: SSHStore, initialHost: String = "", initialPort: Int = 22) {
        _store = ObservedObject(wrappedValue: store)
        let trimmed = initialHost.trimmingCharacters(in: .whitespacesAndNewlines)
        _host = State(initialValue: trimmed)
        let resolvedPort = initialPort > 0 ? initialPort : 22
        _portText = State(initialValue: trimmed.isEmpty ? "22" : String(resolvedPort))
    }

    private var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedUser: String {
        username.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var portValue: Int {
        let text = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty { return 22 }
        return Int(text) ?? 0
    }

    private var portValid: Bool {
        (1...65535).contains(portValue)
    }

    private var currentCredentialID: String {
        SSHConnectionRequest.credentialID(host: trimmedHost, port: portValue, username: trimmedUser)
    }

    private var savedPasswordExists: Bool {
        store.savedPasswordHosts.contains(currentCredentialID)
    }

    private var savedKeyExists: Bool {
        store.savedKeyHosts.contains(currentCredentialID)
    }

    private var hasKeyInput: Bool {
        !privateKeyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canConnect: Bool {
        guard !store.connecting, !trimmedHost.isEmpty, !trimmedUser.isEmpty, portValid else {
            return false
        }
        switch auth {
        case .password:
            return !password.isEmpty || savedPasswordExists
        case .privateKey:
            return hasKeyInput || savedKeyExists
        }
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                hostsSection
                connectSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .alert(item: $pendingForget) { record in
            Alert(
                title: Text("删除主机"),
                message: Text("删除「\(record.label)」的主机记录、已保存凭据和已信任指纹？"),
                primaryButton: .destructive(Text("删除")) { store.forget(record) },
                secondaryButton: .cancel(Text("取消"))
            )
        }
        .sheet(isPresented: $showKeyPicker) {
            DocumentPicker(
                allowsMultiple: false,
                asCopy: true,
                contentTypes: [.item]
            ) { urls in
                showKeyPicker = false
                guard let url = urls.first else { return }
                importKeyFile(url)
            }
            .ignoresSafeArea()
        }
    }

    // MARK: 主机列表

    private var hostsSection: some View {
        MDSection("主机", footer: store.hosts.isEmpty
                  ? nil
                  : "点按或长按主机可编辑；长按可删除主机、凭据和已信任指纹。") {
            if store.hosts.isEmpty {
                emptyHosts
            } else {
                ForEach(Array(store.hosts.enumerated()), id: \.element.id) { index, record in
                    if index > 0 { MDDivider() }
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
            }
        }
    }

    private var emptyHosts: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 22))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("还没有保存的主机")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                Text("在下方填写地址并连接成功后会出现在这里，下次点一下就能回来。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private func hostRow(_ record: SSHHostRecord) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 20))
                .foregroundStyle(Color.md3Primary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.label)
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                    .lineLimit(1)
                    .truncationMode(.middle)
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
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }

    private func hostSubtitle(_ record: SSHHostRecord) -> String {
        let saved: Bool
        switch record.auth {
        case .password: saved = store.hasSavedPassword(for: record)
        case .privateKey: saved = store.hasSavedKey(for: record)
        }
        let authText: String
        switch record.auth {
        case .password:
            authText = saved ? "密码已保存" : "密码登录"
        case .privateKey:
            authText = saved ? "私钥已保存" : "私钥登录"
        }
        return "\(record.endpoint) · \(authText) · \(SSHTime.lastUsed(record.lastUsed))"
    }

    private func fill(_ record: SSHHostRecord) {
        host = record.host
        portText = String(record.port)
        username = record.username
        auth = record.auth
        password = ""
        privateKeyText = ""
        keyPassphrase = ""
        keyImportMessage = nil
    }

    // MARK: 连接表单

    private var connectSection: some View {
        MDSection("连接", footer: "密码和私钥只保存在本机 Keychain；首次连接会核对主机指纹，指纹变更时会拦下提示。") {
            VStack(alignment: .leading, spacing: 12) {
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
                        placeholder: "22",
                        text: $portText,
                        keyboard: .numberPad,
                        mono: true
                    )
                    .frame(width: 92)
                }

                MDFilledField(
                    label: "用户名",
                    placeholder: "root / ubuntu",
                    text: $username,
                    keyboard: .asciiCapable,
                    mono: true
                )

                authPicker

                if auth == .password {
                    passwordSection
                } else {
                    keySection
                }

                if store.connecting {
                    connectingStatus
                }

                HStack(spacing: 12) {
                    MDButton(title: "保存主机", symbol: "bookmark", style: .tonal) {
                        store.saveHost(SSHConnectionRequest(host: host, port: portValue,
                                                            username: username, auth: auth,
                                                            savePassword: savePassword,
                                                            saveKey: saveKey))
                    }
                    MDButton(
                        title: store.connecting ? "连接中…" : "连接",
                        symbol: "terminal",
                        style: .filled
                    ) {
                        connect()
                    }
                    .disabled(!canConnect)
                    Spacer(minLength: 0)
                }
            }
            .padding(16)
        }
    }

    private var authPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("登录方式")
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .padding(.leading, 4)
            HStack(spacing: 8) {
                MDChip(title: "密码", selected: auth == .password) {
                    auth = .password
                }
                MDChip(title: "私钥", selected: auth == .privateKey) {
                    auth = .privateKey
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var passwordSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            MDFilledField(
                label: "密码",
                placeholder: savedPasswordExists ? "已保存，留空沿用" : "密码",
                text: $password,
                secure: true
            )
            toggleRow(
                title: "保存密码到 Keychain",
                subtitle: "只存在本机钥匙串，不写配置文件",
                symbol: "lock.shield",
                isOn: $savePassword
            )
        }
    }

    private var keySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text("OpenSSH Ed25519 私钥")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    Spacer(minLength: 8)
                    if savedKeyExists {
                        Text("已保存")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3Primary)
                    }
                }
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $privateKeyText)
                        .font(.system(size: 12, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .foregroundStyle(Color.md3OnSurface)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                    if privateKeyText.isEmpty {
                        Text(savedKeyExists
                             ? "已保存私钥，留空沿用；粘贴新私钥可替换"
                             : "-----BEGIN OPENSSH PRIVATE KEY-----")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.md3OnSurfaceVariant.opacity(0.8))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 12)
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: 132)
                .background(Color.md3ContainerHighest)
                .clipShape(RoundedRectangle(cornerRadius: MDShape.small, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: MDShape.small, style: .continuous)
                        .strokeBorder(Color.md3OutlineVariant, lineWidth: 1)
                }
            }

            HStack(spacing: 8) {
                MDButton(title: "从文件导入", symbol: "doc.badge.plus", style: .tonal) {
                    showKeyPicker = true
                }
                MDButton(title: "粘贴", symbol: "doc.on.clipboard", style: .tonal) {
                    pasteKey()
                }
                Spacer(minLength: 0)
            }

            if let keyImportMessage {
                Text(keyImportMessage)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 4)
            }

            MDFilledField(
                label: "私钥口令（没有可留空）",
                placeholder: "口令",
                text: $keyPassphrase,
                secure: true
            )

            toggleRow(
                title: "保存私钥到 Keychain",
                subtitle: "只存在本机钥匙串，下次可留空沿用",
                symbol: "key.fill",
                isOn: $saveKey
            )
        }
    }

    private var connectingStatus: some View {
        VStack(alignment: .leading, spacing: 8) {
            MDIndeterminateBar()
            HStack(spacing: 8) {
                Text("正在连接 \(store.connectingHost ?? "\(trimmedUser)@\(trimmedHost)")…（最多 \(Int(SSHStore.connectTimeout)) 秒）")
                    .font(MDType.label)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                MDTextAction("取消", tint: Color.md3Error) {
                    store.cancelConnect()
                }
            }
        }
        .padding(.top, 4)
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
        let request = SSHConnectionRequest(
            host: host,
            port: portValue,
            username: username,
            auth: auth,
            password: password,
            privateKeyText: privateKeyText,
            keyPassphrase: keyPassphrase,
            savePassword: savePassword,
            saveKey: saveKey
        )
        Task { await store.connect(request) }
    }

    private func pasteKey() {
        let text = UIPasteboard.general.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else {
            keyImportMessage = "剪贴板里没有文本"
            return
        }
        privateKeyText = text
        keyImportMessage = "已从剪贴板粘贴私钥"
    }

    private func importKeyFile(_ url: URL) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 64 * 1024 else {
                keyImportMessage = "私钥文件过大（超过 64KB）"
                return
            }
            guard let text = String(data: data, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                keyImportMessage = "文件不是 UTF-8 文本"
                return
            }
            privateKeyText = text.trimmingCharacters(in: .whitespacesAndNewlines)
            keyImportMessage = "已导入 \(url.lastPathComponent)"
        } catch {
            keyImportMessage = "读取失败：\(error.localizedDescription)"
        }
    }
}

// MARK: - 终端页

private struct SSHTerminalScreen: View {
    @ObservedObject var store: SSHStore
    @ObservedObject var session: SSHSession

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button {
                    store.closeSession()
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(TerminalPalette.dim)
                        .frame(width: 28, height: 34)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("返回主机列表")

                Circle()
                    .fill(session.isConnected ? TerminalPalette.connected : TerminalPalette.dim)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(store.connecting ? "正在重连…" : session.status)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TerminalPalette.dim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                tool("清空") { session.clearScreen() }
                tool("粘贴") { session.paste() }
                tool("键盘") { session.focus() }
                if session.isConnected {
                    tool("断开") { store.disconnectSession() }
                } else {
                    tool(store.connecting ? "重连中" : "重连",
                         enabled: !store.connecting && store.canReconnect) {
                        store.reconnect()
                    }
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 34)
            .background(TerminalPalette.background)

            Rectangle().fill(TerminalPalette.separator).frame(height: 1)

            TerminalPane(session: session)

            Rectangle().fill(TerminalPalette.separator).frame(height: 1)

            TerminalKeyBar(isConnected: session.isConnected) { sequence in
                session.send(text: sequence)
            }

            Rectangle().fill(TerminalPalette.separator).frame(height: 1)

            HStack(spacing: 8) {
                Text(store.activeLabel ?? "SSH")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(TerminalPalette.dim)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(session.isConnected ? "SSH PTY" : "未连接")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(TerminalPalette.dim)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(TerminalPalette.background)
        }
        .background(TerminalPalette.background.ignoresSafeArea())
    }

    private func tool(_ title: String, enabled: Bool = true,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(TerminalPalette.dim)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
}
