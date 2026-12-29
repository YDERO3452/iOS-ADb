import SwiftUI

// MARK: - SMB 局域网文件界面（系统原生）
//
// 主机列表/手动 IP → 登录（含匿名）→ 共享 → 目录（面包屑/搜索/配置文件过滤）
// → 文本预览 / 下载到本机 / 分享导出。

struct SmbSheet: View {
    @StateObject private var store: SmbStore
    private let initialHost: String
    private let initialPort: Int
    @Environment(\.dismiss) private var dismiss

    init(initialHost: String = "", initialPort: Int = 445) {
        self.initialHost = initialHost
        self.initialPort = initialPort
        _store = StateObject(wrappedValue: SmbStore())
    }

    var body: some View {
        NavigationStack {
            Group {
                if store.connected == nil {
                    SmbConnectView(store: store, initialHost: initialHost, initialPort: initialPort)
                } else if store.activeShare == nil {
                    SmbSharesView(store: store)
                } else {
                    SmbDirectoryView(store: store)
                }
            }
            .background(AppBackground())
            .navigationTitle(store.activeShare
                             ?? (store.connected != nil
                                 ? (store.connectedTitle ?? "共享文件夹")
                                 : "SMB 局域网文件"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if store.activeShare != nil {
                        Button {
                            store.backToShares()
                        } label: {
                            Image(systemName: "chevron.left")
                                .foregroundStyle(Color.appAccent)
                        }
                        .accessibilityLabel("返回共享列表")
                    } else if store.connected != nil {
                        Button("断开") { store.disconnect() }
                            .font(AppType.label)
                            .foregroundStyle(Color.appAccent)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(AppType.label)
                        .foregroundStyle(Color.appAccent)
                }
            }
        }
        .alert(item: $store.error) { err in
            Alert(title: Text(err.title), message: Text(err.detail),
                  dismissButton: .default(Text("好")))
        }
        .onDisappear {
            store.stopScan()
            store.cancelAll()
        }
    }
}

// MARK: - 连接 / 登录

private struct SmbConnectView: View {
    @ObservedObject var store: SmbStore
    @State private var host: String
    @State private var username = ""
    @State private var password = ""
    @State private var domain = ""
    @State private var shareName = ""
    @State private var showAccount = false
    @State private var connectingRow: String?
    @State private var pendingForget: SmbRecent?

    init(store: SmbStore, initialHost: String = "", initialPort: Int = 445) {
        _store = ObservedObject(wrappedValue: store)
        let trimmed = initialHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            _host = State(initialValue: "")
        } else if initialPort > 0, initialPort != 445, !trimmed.contains(":") {
            _host = State(initialValue: "\(trimmed):\(initialPort)")
        } else {
            _host = State(initialValue: trimmed)
        }
    }

    private var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var hostFooter: String? {
        guard !store.scanning, store.scanFinished, !store.discovered.isEmpty else { return nil }
        if store.scanDenied {
            return "本地网络权限被拒，mDNS 结果可能缺失；上面是端口扫描找到的 \(store.discovered.count) 台。"
        }
        return "共发现 \(store.discovered.count) 台电脑，点电脑直接进入"
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    scanHeader
                    hostsSection
                    if !store.favorites.isEmpty { favoritesSection }
                    if !store.recents.isEmpty { recentsSection }
                    manualSection
                    if showAccount { accountSection.id("accountForm") }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .onChange(of: showAccount) { _, expanded in
                guard expanded else { return }
                withAnimation {
                    proxy.scrollTo("accountForm", anchor: .top)
                }
            }
        }
        .onAppear { store.startScan() }
        .alert(item: $pendingForget) { recent in
            Alert(title: Text("删除凭据"),
                  message: Text("删除「\(recent.label)」的最近连接和已保存密码？"),
                  primaryButton: .destructive(Text("删除")) { store.forget(recent) },
                  secondaryButton: .cancel(Text("取消")))
        }
    }

    // MARK: 收藏 / 最近连接

    private var scanHeader: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                Image(systemName: store.scanning ? "wifi" : "desktopcomputer")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(Color.appAccent)
                    .frame(width: 44, height: 44)
                    .background(Color.appAccentSoft, in: RoundedRectangle(cornerRadius: 14))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(store.scanning ? "正在扫描局域网" : "SMB 设备")
                        .font(AppType.bodyStrong)
                        .foregroundStyle(Color.appLabel)
                    Text("已发现 \(store.discovered.count) 台")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                }
                Spacer(minLength: 8)
                AppButton(title: store.scanning ? "停止" : "重扫",
                          symbol: store.scanning ? "stop.fill" : "arrow.clockwise",
                          style: .tonal) {
                    if store.scanning { store.stopScan() } else { store.startScan() }
                }
            }
            if store.scanning {
                if store.scanTotal > 0 {
                    ProgressView(value: min(max(store.scanProgress, 0), 1))
                        .tint(Color.appAccent)
                } else {
                    AppIndeterminateBar()
                }
            }
        }
        .padding(14)
        .appGlassSurface(cornerRadius: AppShape.large)
    }

    private var favoritesSection: some View {
        AppSection("收藏") {
            ForEach(Array(store.favorites.enumerated()), id: \.element.id) { index, recent in
                if index > 0 { AppDivider() }
                connectionRow(recent, symbol: "star.fill")
            }
        }
    }

    private var recentsSection: some View {
        AppSection("最近连接") {
            ForEach(Array(store.recents.enumerated()), id: \.element.id) { index, recent in
                if index > 0 { AppDivider() }
                connectionRow(recent, symbol: "clock.arrow.circlepath")
            }
        }
    }

    private func connectionRow(_ recent: SmbRecent, symbol: String) -> some View {
        HStack(spacing: 0) {
            Button {
                fill(recent)
            } label: {
                recentRow(recent, symbol: symbol)
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button {
                    fill(recent)
                } label: {
                    Label("编辑主机", systemImage: "pencil")
                }
                Button {
                    store.toggleFavorite(recent)
                } label: {
                    Label(store.isFavorite(recent) ? "取消收藏" : "收藏",
                          systemImage: store.isFavorite(recent) ? "star.slash" : "star")
                }
                Button(role: .destructive) {
                    pendingForget = recent
                } label: {
                    Label("删除凭据", systemImage: "trash")
                }
            }
            Button {
                store.toggleFavorite(recent)
            } label: {
                Image(systemName: store.isFavorite(recent) ? "star.fill" : "star")
                    .font(.system(size: 18))
                    .foregroundStyle(store.isFavorite(recent)
                                     ? Color.appAccent : Color.appSecondaryLabel)
                    .frame(width: 44, height: 56)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.isFavorite(recent) ? "取消收藏 \(recent.label)" : "收藏 \(recent.label)")
        }
    }

    private func recentRow(_ recent: SmbRecent, symbol: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 22))
                .foregroundStyle(Color.appAccent)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(recent.label)
                    .font(AppType.body)
                    .foregroundStyle(Color.appLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(recent.anonymous ? "匿名登录" : "使用已保存的密码")
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.appSecondaryLabel)
                .accessibilityHidden(true)
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }

    // MARK: 局域网主机

    private var hostsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("设备")
                .font(AppType.labelSmall)
                .tracking(0.6)
                .foregroundStyle(Color.appSecondaryLabel)
                .padding(.leading, 4)
                .accessibilityAddTraits(.isHeader)
            if store.scanning && store.discovered.isEmpty {
                scanningStatus
            } else if store.discovered.isEmpty {
                emptyHosts
            } else {
                LazyVStack(spacing: 8) {
                    ForEach(store.discovered) { found in
                        Button {
                            enter(found)
                        } label: {
                            hostRow(found)
                        }
                        .buttonStyle(.plain)
                        .disabled(store.connecting)
                        .accessibilityLabel("\(found.displayName)，\(found.subtitle)")
                        .accessibilityHint("直接进入，需要账号时再填")
                        .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
                    }
                }
                if store.scanning {
                    scanningStatus
                }
            }
            if let hostFooter {
                Text(hostFooter)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .padding(.leading, 4)
            }
        }
    }

    private var scanningStatus: some View {
        HStack(spacing: 12) {
            ProgressView()
                .tint(Color.appAccent)
            VStack(alignment: .leading, spacing: 2) {
                Text(store.scanTotal > 0
                     ? "正在查找电脑 \(store.scanScanned)/\(store.scanTotal)"
                     : "正在查找电脑…")
                    .font(AppType.body)
                    .foregroundStyle(Color.appLabel)
                if store.discovered.isEmpty {
                    Text("WS-Discovery、NetBIOS、mDNS 和 445 端口")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var emptyHosts: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 22))
                .foregroundStyle(Color.appSecondaryLabel)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(emptyHostsTitle)
                    .font(AppType.body)
                    .foregroundStyle(Color.appLabel)
                Text(emptyHostsDetail)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var emptyHostsTitle: String {
        if store.scanDenied { return "无法扫描局域网" }
        if !store.scanFinished { return "还没有扫描" }
        if store.scanMessage == "扫描已停止" { return "扫描已停止" }
        if let message = store.scanMessage, message.contains("Wi-Fi") { return "未连接 Wi-Fi" }
        return "没有找到电脑"
    }

    private var emptyHostsDetail: String {
        if store.scanDenied {
            return "请到系统设置允许 Adb Toolkit 访问「本地网络」，或在下面手动填 IP。"
        }
        return store.scanMessage
            ?? "检查电脑和手机是否同一 Wi-Fi、电脑是否开启文件共享；也可在下面手动填 IP。"
    }

    private func hostRow(_ found: SmbDiscoveredHost) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 24))
                .foregroundStyle(Color.appAccent)
                .frame(width: 36, height: 36)
                .background(RoundedRectangle(cornerRadius: AppShape.small, style: .continuous)
                    .fill(Color.appSecondarySoft))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(found.displayName)
                    .font(AppType.bodyStrong)
                    .foregroundStyle(Color.appLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(found.subtitle)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if connectingRow == found.id {
                ProgressView()
                    .tint(Color.appAccent)
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.appSecondaryLabel)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 60)
        .contentShape(Rectangle())
    }

    // MARK: 账号展开 / 手动连接

    private var accountSection: some View {
        AppSection("填写账号",
                  footer: "需要账号时填写；密码只保存在本机。") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 22))
                        .foregroundStyle(Color.appSecondaryLabel)
                        .frame(width: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("进入 \(host.isEmpty ? "这台电脑" : host)")
                            .font(AppType.body)
                            .foregroundStyle(Color.appLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("这台电脑需要账号密码")
                            .font(AppType.labelSmall)
                            .foregroundStyle(Color.appSecondaryLabel)
                    }
                    Spacer(minLength: 0)
                }

                AppFilledField(label: "电脑 IP / 电脑名", placeholder: "192.168.1.10 或 Y30296",
                              text: $host, keyboard: .numbersAndPunctuation, mono: true)
                AppFilledField(label: "账号", placeholder: "用户名", text: $username)
                AppFilledField(label: "密码", placeholder: "密码",
                              text: $password, secure: true)
                AppFilledField(label: "域 / 工作组（可空）", placeholder: "WORKGROUP",
                              text: $domain)
                AppFilledField(label: "共享名（可空）", placeholder: "留空列出共享，或填 Users、D$",
                              text: $shareName)

                connectingIndicator

                HStack(spacing: 12) {
                    AppButton(title: store.connecting ? "连接中…" : "用账号连接",
                             symbol: "network", style: .filled) {
                        connectWithAccount()
                    }
                    .disabled(store.connecting || trimmedHost.isEmpty)
                    Spacer(minLength: 0)
                    AppTextAction("收起", tint: Color.appSecondaryLabel) {
                        withAnimation { showAccount = false }
                    }
                }
            }
            .padding(16)
        }
    }

    private var manualSection: some View {
        AppSection("手动连接",
                  footer: "端口默认 445，可填 IP:端口。") {
            VStack(alignment: .leading, spacing: 12) {
                AppFilledField(label: "电脑名或 IP", placeholder: "192.168.1.10 或 Y30296",
                              text: $host, keyboard: .numbersAndPunctuation, mono: true)
                connectingIndicator
                HStack(spacing: 12) {
                    AppButton(title: store.connecting ? "进入中…" : "直接进入",
                             symbol: "network", style: .filled) {
                        connectAnonymouslyFromManual()
                    }
                    .disabled(store.connecting || trimmedHost.isEmpty)
                    Spacer(minLength: 0)
                }
                if !showAccount {
                    AppTextAction("用账号密码", tint: Color.appAccent) {
                        withAnimation { showAccount = true }
                    }
                }
                AppTextAction("保存主机", tint: Color.appAccent) {
                    store.saveHost(currentRecent)
                }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private var connectingIndicator: some View {
        if store.connecting {
            VStack(alignment: .leading, spacing: 8) {
                AppIndeterminateBar()
                HStack(spacing: 8) {
                    Text("正在进入 \(store.connectingHost ?? trimmedHost)…（最多 10 秒）")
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
    }

    /// 点网络列表里的电脑：先匿名 / Guest 直接进，失败再展开账号表单。
    private func enter(_ found: SmbDiscoveredHost) {
        guard !store.connecting else { return }
        host = found.connectHost
        connectingRow = found.id
        let targetHost = found.connectHost
        let title = found.displayName
        Task {
            let ok = await store.connect(host: targetHost, username: "",
                                         password: "", domain: "",
                                         anonymous: true, hostName: title)
            connectingRow = nil
            if !ok, store.error?.requiresCredentials == true {
                username = ""
                password = ""
                domain = ""
                shareName = ""
                withAnimation { showAccount = true }
            }
        }
    }

    private func connectAnonymouslyFromManual() {
        guard !trimmedHost.isEmpty else { return }
        let hostValue = host
        let shareValue = shareName
        Task {
            let ok = await store.connect(host: hostValue, username: "", password: "",
                                         domain: "", anonymous: true, shareName: shareValue)
            if !ok, store.error?.requiresCredentials == true {
                withAnimation { showAccount = true }
            }
        }
    }

    private func connectWithAccount() {
        guard !trimmedHost.isEmpty else { return }
        let hostValue = host
        let userValue = username
        let passValue = password
        let domainValue = domain
        let shareValue = shareName
        Task {
            let ok = await store.connect(host: hostValue, username: userValue,
                                         password: passValue, domain: domainValue,
                                         anonymous: false, shareName: shareValue)
            if !ok, store.error != nil {
                withAnimation { showAccount = true }
            }
        }
    }

    private var currentRecent: SmbRecent {
        let raw = trimmedHost
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        let hasPort = parts.count == 2 && Int(parts[1]) != nil
        return SmbRecent(host: hasPort ? String(parts[0]) : raw,
                         port: hasPort ? Int(parts[1]) ?? 445 : 445,
                         username: username.trimmingCharacters(in: .whitespacesAndNewlines),
                         domain: domain.trimmingCharacters(in: .whitespacesAndNewlines),
                         anonymous: !showAccount,
                         share: shareName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? nil : shareName.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private func fill(_ recent: SmbRecent) {
        host = recent.port == 445 ? recent.host : "\(recent.host):\(recent.port)"
        username = recent.username
        domain = recent.domain
        shareName = recent.share ?? ""
        password = ""
        showAccount = !recent.anonymous
    }
}

// MARK: - 共享列表

private struct SmbSharesView: View {
    @ObservedObject var store: SmbStore
    @State private var manualShare = ""

    private var trimmedManualShare: String {
        manualShare.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if let conn = store.connected {
                    HStack(spacing: 12) {
                        Image(systemName: "desktopcomputer")
                            .font(.system(size: 24))
                            .foregroundStyle(Color.appAccent)
                            .frame(width: 40, height: 40)
                            .background(RoundedRectangle(cornerRadius: AppShape.medium, style: .continuous)
                                .fill(Color.appSecondarySoft))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.connectedTitle ?? conn.host)
                                .font(AppType.bodyStrong)
                                .foregroundStyle(Color.appLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text(conn.anonymous
                                 ? "Guest · \(conn.host)"
                                 : "\(conn.username)@\(conn.host)")
                                .font(AppType.labelSmall)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 4)
                    .padding(12)
                    .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
                }
                shareBreadcrumbs
                AppSection("共享文件夹",
                          footer: store.shares.isEmpty
                            ? "没有列出共享。可在下面填共享名（隐藏共享带 $）。"
                            : "点文件夹进入。") {
                    if store.shares.isEmpty {
                        HStack(spacing: 12) {
                            Image(systemName: "folder.badge.questionmark")
                                .font(.system(size: 22))
                                .foregroundStyle(Color.appSecondaryLabel)
                                .frame(width: 32)
                                .accessibilityHidden(true)
                            Text("没有列出共享")
                                .font(AppType.body)
                                .foregroundStyle(Color.appSecondaryLabel)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 56)
                    } else {
                        ForEach(Array(store.shares.enumerated()), id: \.element.id) { index, share in
                            if index > 0 { AppDivider() }
                            Button {
                                Task { await store.openShare(share) }
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "folder.fill")
                                        .font(.system(size: 22))
                                        .foregroundStyle(Color.appAccent)
                                        .frame(width: 32)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(share.name)
                                            .font(AppType.bodyStrong)
                                            .foregroundStyle(Color.appLabel)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        if !share.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                            Text(share.comment)
                                                .font(AppType.labelSmall)
                                                .foregroundStyle(Color.appSecondaryLabel)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                        }
                                    }
                                    Spacer(minLength: 8)
                                    if store.loadingDirectory {
                                        ProgressView()
                                            .tint(Color.appAccent)
                                    } else {
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(Color.appSecondaryLabel)
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 56)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(store.loadingDirectory)
                        }
                    }
                }
                AppSection("手动打开共享", footer: "只填共享名；隐藏共享带 $。") {
                    VStack(alignment: .leading, spacing: 12) {
                        AppFilledField(label: "共享名", placeholder: "Users 或 D$", text: $manualShare)
                        HStack {
                            AppButton(title: store.loadingDirectory ? "打开中…" : "打开共享",
                                     symbol: "folder", style: .filled) {
                                let name = trimmedManualShare
                                guard !name.isEmpty else { return }
                                manualShare = ""
                                Task { await store.openShare(SmbShare(name: name, comment: "")) }
                            }
                            .disabled(trimmedManualShare.isEmpty || store.loadingDirectory)
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(16)
                }
            }
            .padding(16)
        }
    }

    private var shareBreadcrumbs: some View {
        HStack(spacing: 8) {
            Image(systemName: "desktopcomputer")
                .foregroundStyle(Color.appSecondaryLabel)
            Text(store.connectedTitle ?? store.connected?.host ?? "SMB")
                .lineLimit(1)
                .truncationMode(.middle)
            Image(systemName: "chevron.right")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Color.appSecondaryLabel)
            Text("共享")
                .foregroundStyle(Color.appAccent)
            Spacer(minLength: 0)
        }
        .font(AppType.label)
        .foregroundStyle(Color.appSecondaryLabel)
        .padding(.horizontal, 14)
        .frame(minHeight: 40)
        .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
    }
}

// MARK: - 目录浏览

private struct SmbDirectoryView: View {
    @ObservedObject var store: SmbStore
    @State private var query = ""
    @State private var configOnly = false
    @State private var sort: SmbSort = .name
    @State private var visibleCount = 200
    @State private var previewEntry: SmbEntry?
    @State private var shareFile: ShareFile?
    @State private var toast: String?
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var toastToken = 0

    private var selectedEntries: [SmbEntry] {
        store.entries.filter { selection.contains($0.name) }
    }

    var body: some View {
        // 过滤+排序只算一次，大目录下别在每次渲染里重复排序。
        let allEntries = store.sortedEntries(
            sort: sort, query: query, configOnly: configOnly)
        let visibleEntries = Array(allEntries.prefix(visibleCount))
        VStack(spacing: 10) {
            breadcrumbs
            AppSearchField(text: $query, placeholder: "在当前目录搜索文件名")
                .padding(.horizontal, 16)
            HStack(spacing: 8) {
                AppChip(title: "配置文件", selected: configOnly) {
                    configOnly.toggle()
                    visibleCount = 200
                }
                ForEach(SmbSort.allCases, id: \.self) { option in
                    AppChip(title: option.rawValue, selected: sort == option) {
                        sort = option
                    }
                }
                Spacer()
                Button {
                    Task { await store.loadDirectory(path: store.currentPath) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(Color.appAccent)
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("刷新")
            }
            .padding(.horizontal, 16)

            if selecting {
                HStack(spacing: 8) {
                    Text("已选 \(selectedEntries.count) 项")
                        .font(AppType.label)
                        .foregroundStyle(Color.appLabel)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    AppChip(title: "全选", selected: false) { selectAll() }
                    AppChip(title: "清空", selected: false) {
                        selection.removeAll()
                    }
                    AppButton(title: "打包", symbol: "archivebox", style: .filled) {
                        startPack(selectedEntries)
                    }
                    .disabled(selectedEntries.isEmpty
                              || store.packProgress != nil
                              || store.downloadingName != nil)
                }
                .padding(.horizontal, 16)
            }

            if store.loadingDirectory {
                Spacer()
                ProgressView("读取目录…")
                Spacer()
            } else if visibleEntries.isEmpty {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: query.isEmpty && !configOnly
                          ? "folder" : "magnifyingglass")
                        .font(.system(size: 28))
                        .foregroundStyle(Color.appSecondaryLabel)
                    Text(query.isEmpty && !configOnly
                         ? "空目录" : "没有匹配的文件")
                        .font(AppType.body)
                        .foregroundStyle(Color.appSecondaryLabel)
                    if configOnly {
                        Text("已开启「配置文件」过滤，只显示配置类扩展名")
                            .font(AppType.label)
                            .foregroundStyle(Color.appSecondaryLabel)
                    }
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visibleEntries) { entry in
                            row(entry)
                            if entry.id != visibleEntries.last?.id {
                                AppDivider().padding(.leading, 52)
                            }
                        }
                        if allEntries.count > visibleCount {
                            AppButton(title: "加载更多（\(visibleCount)/\(allEntries.count)）",
                                     style: .tonal) {
                                visibleCount += 200
                            }
                            .padding(.top, 8)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, store.downloadingName != nil || store.packProgress != nil ? 112 : 16)
                    .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
                    .padding(.horizontal, 16)
                }
            }
        }
        .padding(.top, 10)
        .sheet(item: $previewEntry) { entry in
            SmbPreviewView(store: store, entry: entry)
        }
        .sheet(item: $shareFile) { file in
            ActivityShareSheet(items: [file.url])
                .presentationDetents([.medium, .large])
        }
        .alert("打包下载确认", isPresented: Binding(
            get: { store.pendingPack != nil },
            set: { if !$0 { store.pendingPack = nil } }
        ), presenting: store.pendingPack) { plan in
            Button("取消", role: .cancel) { store.pendingPack = nil }
            Button("继续打包") {
                store.pendingPack = nil
                Task { await runPack(plan) }
            }
        } message: { plan in
            Text("\(plan.title)：\(plan.summary)。先下载到临时目录再压缩为 zip，完成后弹出系统分享。")
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        startPack([])
                    } label: {
                        Label("打包下载当前目录", systemImage: "archivebox")
                    }
                    .disabled(store.entries.isEmpty
                              || store.packProgress != nil
                              || store.downloadingName != nil)
                    Divider()
                    if selecting {
                        Button {
                            exitSelection()
                        } label: {
                            Label("退出多选", systemImage: "xmark.circle")
                        }
                    } else {
                        Button {
                            enterSelection()
                        } label: {
                            Label("多选打包", systemImage: "checkmark.circle")
                        }
                        .disabled(store.entries.isEmpty
                                  || store.packProgress != nil
                                  || store.downloadingName != nil)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .foregroundStyle(Color.appAccent)
                }
                .accessibilityLabel("目录菜单")
            }
        }
        .onChange(of: store.currentPath) { _, _ in
            if selecting { exitSelection() }
        }
        .onChange(of: query) { _, _ in visibleCount = 200 }
        .onChange(of: store.entries.map(\.name)) { _, names in
            // 刷新后已不存在的选中项清掉，计数与打包范围保持真实。
            selection.formIntersection(Set(names))
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: 8) {
                if let toast {
                    Text(toast)
                        .font(AppType.label)
                        .foregroundStyle(Color.appLabel)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.appCardRaised))
                        .allowsHitTesting(false)
                }
                if let name = store.downloadingName {
                    downloadProgressBar(name)
                } else if let pack = store.packProgress {
                    packProgressBar(pack)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }

    private var breadcrumbs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(store.breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.appSecondaryLabel)
                    }
                    Button(crumb.label) {
                        visibleCount = 200
                        Task { await store.loadDirectory(path: crumb.path) }
                    }
                    .font(AppType.label)
                    .foregroundStyle(idx == store.breadcrumbs.count - 1
                                     ? Color.appAccent : Color.appSecondaryLabel)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
        }
        .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
        .padding(.horizontal, 16)
    }

    private func downloadProgressBar(_ name: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                ProgressView(value: store.downloadProgress)
                    .tint(Color.appAccent)
                    .accessibilityLabel("下载进度")
                Text("\(Int(store.downloadProgress * 100))%")
                    .font(AppType.label)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .monospacedDigit()
                Button("取消") { store.cancelDownload() }
                    .font(AppType.label)
                    .foregroundStyle(Color.appError)
            }
            Text(downloadHeadline(name))
                .font(AppType.labelSmall)
                .foregroundStyle(Color.appSecondaryLabel)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(12)
        .appGlassSurface(cornerRadius: AppShape.large)
    }

    private func packProgressBar(_ pack: SmbPackProgress) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if pack.phase == .downloading {
                    ProgressView(value: pack.fraction)
                        .tint(Color.appAccent)
                } else {
                    ProgressView()
                        .tint(Color.appAccent)
                }
                Text(packHeadline(pack))
                    .font(AppType.label)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(1)
                Button("取消") { store.cancelPack() }
                    .font(AppType.label)
                    .foregroundStyle(Color.appError)
            }
            if pack.phase == .downloading, !pack.currentItem.isEmpty {
                Text(pack.currentItem)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(12)
        .appGlassSurface(cornerRadius: AppShape.large)
    }

    @ViewBuilder
    private func row(_ entry: SmbEntry) -> some View {
        Button {
            if selecting {
                toggleSelection(entry)
                return
            }
            if entry.isDirectory {
                visibleCount = 200
                query = ""
                Task {
                    await store.loadDirectory(path: store.childPath(of: entry))
                }
            } else if entry.isTextFile {
                previewEntry = entry
            } else {
                toast = "二进制文件不能预览，长按可下载或分享"
                clearToastLater()
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: entry.isDirectory
                      ? "folder.fill"
                      : (entry.isConfigFile ? "doc.text.fill" : "doc"))
                    .font(.system(size: 22))
                    .foregroundStyle(entry.isDirectory || entry.isConfigFile
                                     ? Color.appAccent : Color.appSecondaryLabel)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(AppType.body)
                        .foregroundStyle(Color.appLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !entry.isDirectory {
                        Text(subtitle(entry))
                            .font(AppType.labelSmall)
                            .foregroundStyle(Color.appSecondaryLabel)
                    }
                }
                Spacer()
                if selecting {
                    Image(systemName: selection.contains(entry.name)
                          ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundStyle(selection.contains(entry.name)
                                         ? Color.appAccent : Color.appSecondaryLabel)
                } else if entry.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.appSecondaryLabel)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background {
                if selecting && selection.contains(entry.name) {
                    RoundedRectangle(cornerRadius: AppShape.medium, style: .continuous)
                        .fill(Color.appSecondarySoft)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if selecting {
                Button {
                    toggleSelection(entry)
                } label: {
                    Label(selection.contains(entry.name) ? "取消选择" : "选择",
                          systemImage: selection.contains(entry.name)
                            ? "minus.circle" : "checkmark.circle")
                }
            } else if entry.isDirectory {
                Button {
                    startPack([entry])
                } label: {
                    Label("打包下载", systemImage: "archivebox")
                }
                .disabled(store.packProgress != nil || store.downloadingName != nil)
            } else {
                Button {
                    download(entry, shareAfter: false)
                } label: {
                    Label("下载到本机", systemImage: "arrow.down.circle")
                }
                .disabled(store.packProgress != nil || store.downloadingName != nil)
                Button {
                    download(entry, shareAfter: true)
                } label: {
                    Label("下载并分享", systemImage: "square.and.arrow.up")
                }
                .disabled(store.packProgress != nil || store.downloadingName != nil)
                if entry.isTextFile {
                    Button {
                        previewEntry = entry
                    } label: {
                        Label("预览", systemImage: "eye")
                    }
                }
            }
        }
    }

    private func subtitle(_ entry: SmbEntry) -> String {
        var parts = [ByteCountFormatter.string(
            fromByteCount: entry.size, countStyle: .file)]
        if let modified = entry.modified {
            parts.append(modified.formatted(
                date: .abbreviated, time: .shortened))
        }
        return parts.joined(separator: " · ")
    }

    private func download(_ entry: SmbEntry, shareAfter: Bool) {
        Task {
            if let url = await store.download(entry: entry) {
                if shareAfter {
                    shareFile = ShareFile(url: url)
                } else {
                    toast = "已下载到本机文件：\(url.lastPathComponent)"
                    clearToastLater()
                }
            }
        }
    }

    private func downloadHeadline(_ name: String) -> String {
        var parts = ["下载 \(name)"]
        if store.downloadBytesTotal > 0 {
            let done = ByteCountFormatter.string(
                fromByteCount: store.downloadBytesDone, countStyle: .file)
            let total = ByteCountFormatter.string(
                fromByteCount: store.downloadBytesTotal, countStyle: .file)
            parts.append("\(done)/\(total)")
        }
        if store.downloadResumed {
            parts.append("断点续传")
        }
        return parts.joined(separator: " · ")
    }

    private func enterSelection() {
        selecting = true
        selection.removeAll()
    }

    private func exitSelection() {
        selecting = false
        selection.removeAll()
    }

    private func toggleSelection(_ entry: SmbEntry) {
        if selection.contains(entry.name) {
            selection.remove(entry.name)
        } else {
            selection.insert(entry.name)
        }
    }

    private func selectAll() {
        selection = Set(store.sortedEntries(
            sort: sort, query: query, configOnly: configOnly).map(\.name))
    }

    private func startPack(_ entries: [SmbEntry]) {
        Task {
            guard let plan = await store.preparePack(entries: entries) else { return }
            exitSelection()
            if plan.isLarge {
                store.pendingPack = plan
            } else {
                await runPack(plan)
            }
        }
    }

    private func runPack(_ plan: SmbPackPlan) async {
        if let url = await store.runPack(plan) {
            shareFile = ShareFile(url: url)
            toast = "已打包 \(plan.items.count) 个文件，可在分享面板导出"
            clearToastLater()
        }
    }

    private func packHeadline(_ pack: SmbPackProgress) -> String {
        let doneSize = ByteCountFormatter.string(
            fromByteCount: pack.bytesDone, countStyle: .file)
        let totalSize = ByteCountFormatter.string(
            fromByteCount: pack.bytesTotal, countStyle: .file)
        switch pack.phase {
        case .scanning:
            return "扫描 \(pack.title)：已发现 \(pack.filesTotal) 个文件 · \(totalSize)"
        case .downloading:
            let percent = Int(pack.fraction * 100)
            return "打包 \(pack.title) \(pack.filesDone)/\(pack.filesTotal) · \(doneSize)/\(totalSize) \(percent)%"
        case .zipping:
            return "压缩 \(pack.title)…（\(pack.filesTotal) 个文件 · \(totalSize)）"
        }
    }

    private func clearToastLater() {
        toastToken += 1
        let token = toastToken
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if token == toastToken { toast = nil }
        }
    }
}

// MARK: - 文本预览

private struct SmbPreviewView: View {
    @ObservedObject var store: SmbStore
    var entry: SmbEntry
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var truncated = false
    @State private var loadError: String?
    @State private var shareFile: ShareFile?
    @State private var loading = false

    var body: some View {
        NavigationStack {
            Group {
                if let text {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            if truncated {
                                Text("文件较大，只预览前 256KB。完整内容请下载后查看。")
                                    .font(AppType.label)
                                    .foregroundStyle(Color.appError)
                            }
                            // 长文本不开整段 textSelection，sheet 会卡死（仓库规矩）
                            Text(text.isEmpty ? "（空文件）" : text)
                                .font(AppType.mono)
                                .foregroundStyle(Color.appLabel)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(16)
                    }
                } else if let loadError {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 28))
                            .foregroundStyle(Color.appError)
                        Text(loadError)
                            .font(AppType.body)
                            .foregroundStyle(Color.appSecondaryLabel)
                            .multilineTextAlignment(.center)
                        AppButton(title: "重试", style: .tonal) { load() }
                    }
                    .padding(24)
                } else {
                    ProgressView("读取中…")
                }
            }
            .background(AppBackground())
            .navigationTitle(entry.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task {
                            if let url = await store.download(entry: entry) {
                                shareFile = ShareFile(url: url)
                            }
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(Color.appAccent)
                    }
                    .disabled(store.packProgress != nil
                              || store.downloadingName != nil)
                    .accessibilityLabel("下载并分享")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                        .font(AppType.label)
                        .foregroundStyle(Color.appAccent)
                }
            }
        }
        .sheet(item: $shareFile) { file in
            ActivityShareSheet(items: [file.url])
                .presentationDetents([.medium, .large])
        }
        .onAppear { load() }
    }

    private func load() {
        guard !loading else { return }
        loading = true
        text = nil
        loadError = nil
        Task {
            defer { loading = false }
            do {
                let result = try await store.previewText(entry: entry)
                text = result.text
                truncated = result.truncated
            } catch let previewError as SmbPreviewError {
                loadError = previewError.errorDescription
            } catch {
                loadError = SmbStore.classify(
                    error, context: "预览 \(entry.name)").title
            }
        }
    }
}
