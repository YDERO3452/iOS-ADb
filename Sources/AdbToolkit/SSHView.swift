import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - SSH 终端入口（系统原生）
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
                        .toolbarBackground(Color.appBackground, for: .navigationBar)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("关闭") { dismiss() }
                                    .font(AppType.label)
                                    .foregroundStyle(Color.appAccent)
                            }
                        }
                }
            }
        }
        .appDialog(
            title: store.hostKeyReview?.isChange == true ? "主机指纹已变更" : "确认主机指纹",
            message: hostKeyMessage,
            isPresented: Binding(
                get: { store.hostKeyReview != nil },
                set: { if !$0 { store.cancelHostKeyReview() } }
            ),
            actions: hostKeyActions
        )
        .appDialog(
            title: store.error?.title ?? "提示",
            message: store.error?.detail ?? "",
            isPresented: Binding(
                get: { store.error != nil },
                set: { if !$0 { store.dismissError() } }
            ),
            actions: [AppDialogAction(title: "好") { store.dismissError() }]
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

    private var hostKeyActions: [AppDialogAction] {
        guard let review = store.hostKeyReview else { return [] }
        return [
            AppDialogAction(title: "取消") { store.cancelHostKeyReview() },
            AppDialogAction(title: review.isChange ? "信任新指纹并连接" : "信任并连接",
                           destructive: review.isChange) {
                store.trustPendingHostKey()
            },
        ]
    }
}

// MARK: - 连接页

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
        VStack(alignment: .leading, spacing: 8) {
            Text("已保存主机 · 最近连接")
                .font(AppType.labelSmall)
                .tracking(0.6)
                .foregroundStyle(Color.appSecondaryLabel)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            if store.hosts.isEmpty {
                emptyHosts
                    .appGlassSurface(cornerRadius: AppShape.large)
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(store.hosts) { record in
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
                        .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
                    }
                }
                Text("点按编辑；长按可删除主机、凭据和信任记录。")
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .padding(.leading, 4)
            }
        }
    }

    private var emptyHosts: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 20))
                .foregroundStyle(Color.appSecondaryLabel)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("还没有主机")
                    .font(AppType.body)
                    .foregroundStyle(Color.appLabel)
                Text("连接成功后会自动记住主机，也可以先填写信息再点保存。")
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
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
                .foregroundStyle(Color.appAccent)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(record.label)
                    .font(AppType.body)
                    .foregroundStyle(Color.appLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(record.endpoint)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    AppProtocolBadge(title: "SSH")
                    if store.hasSavedCredential(for: record) {
                        Image(systemName: "key.fill")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.appSecondaryLabel)
                            .accessibilityLabel("凭据已保存")
                    }
                }
                .font(AppType.labelSmall)
                .foregroundStyle(Color.appSecondaryLabel)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.appSecondaryLabel)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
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
        AppGlassSection("手动连接", footer: "密码和私钥保存在本机 Keychain；首次连接会核对指纹。") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 10) {
                    AppFilledField(
                        label: "主机",
                        placeholder: "192.168.1.10 或主机名",
                        text: $host,
                        keyboard: .URL,
                        mono: true
                    )
                    AppFilledField(
                        label: "端口",
                        placeholder: "22",
                        text: $portText,
                        keyboard: .numberPad,
                        mono: true
                    )
                    .frame(width: 92)
                }

                AppFilledField(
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
                    AppButton(title: "保存主机", symbol: "bookmark", style: .tonal) {
                        store.saveHost(SSHConnectionRequest(host: host, port: portValue,
                                                            username: username, auth: auth,
                                                            savePassword: savePassword,
                                                            saveKey: saveKey))
                    }
                    AppButton(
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
                .font(AppType.labelSmall)
                .foregroundStyle(Color.appSecondaryLabel)
                .padding(.leading, 4)
            HStack(spacing: 8) {
                AppChip(title: "密码", selected: auth == .password) {
                    auth = .password
                }
                AppChip(title: "私钥", selected: auth == .privateKey) {
                    auth = .privateKey
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var passwordSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            AppFilledField(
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
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                    Spacer(minLength: 8)
                    if savedKeyExists {
                        Text("已保存")
                            .font(AppType.labelSmall)
                            .foregroundStyle(Color.appAccent)
                    }
                }
                ZStack(alignment: .topLeading) {
                    TextEditor(text: $privateKeyText)
                        .font(.system(size: 12, design: .monospaced))
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .foregroundStyle(Color.appLabel)
                        .scrollContentBackground(.hidden)
                        .padding(4)
                    if privateKeyText.isEmpty {
                        Text(savedKeyExists
                             ? "已保存私钥，留空沿用；粘贴新私钥可替换"
                             : "-----BEGIN OPENSSH PRIVATE KEY-----")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.appSecondaryLabel.opacity(0.8))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 12)
                            .allowsHitTesting(false)
                    }
                }
                .frame(height: 132)
                .background(Color.appCardTop)
                .clipShape(RoundedRectangle(cornerRadius: AppShape.small, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: AppShape.small, style: .continuous)
                        .strokeBorder(Color.appSeparator, lineWidth: 1)
                }
            }

            HStack(spacing: 8) {
                AppButton(title: "从文件导入", symbol: "doc.badge.plus", style: .tonal) {
                    showKeyPicker = true
                }
                AppButton(title: "粘贴", symbol: "doc.on.clipboard", style: .tonal) {
                    pasteKey()
                }
                Spacer(minLength: 0)
            }

            if let keyImportMessage {
                Text(keyImportMessage)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 4)
            }

            AppFilledField(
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
            AppIndeterminateBar()
            HStack(spacing: 8) {
                Text("正在连接 \(store.connectingHost ?? "\(trimmedUser)@\(trimmedHost)")…（最多 \(Int(SSHStore.connectTimeout)) 秒）")
                    .font(AppType.label)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                AppTextAction("取消", tint: Color.appError) {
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
                .foregroundStyle(Color.appSecondaryLabel)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(AppType.body)
                    .foregroundStyle(Color.appLabel)
                Text(subtitle)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            AppSwitch(isOn: isOn)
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
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .appGlassSurface(cornerRadius: AppShape.large, style: .interactive)

            TerminalPane(session: session)

            TerminalKeyBar(isConnected: session.isConnected) { sequence in
                session.send(text: sequence)
            }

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
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
            .appGlassSurface(cornerRadius: AppShape.large, style: .lightweight)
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
