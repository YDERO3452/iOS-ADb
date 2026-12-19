import SwiftUI

// MARK: - SMB 局域网文件界面（MD3）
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
            .background(Color.md3Surface.ignoresSafeArea())
            .navigationTitle(store.activeShare ?? "SMB 局域网文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if store.activeShare != nil {
                        Button {
                            store.backToShares()
                        } label: {
                            Image(systemName: "chevron.left")
                                .foregroundStyle(Color.md3Primary)
                        }
                        .accessibilityLabel("返回共享列表")
                    } else if store.connected != nil {
                        Button("断开") { store.disconnect() }
                            .font(MDType.label)
                            .foregroundStyle(Color.md3Primary)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Primary)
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
    @State private var anonymous = false
    @State private var shareName = ""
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
        return "扫描结束，共发现 \(store.discovered.count) 台主机"
    }

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 20) {
                if !store.favorites.isEmpty { favoritesSection }
                if !store.recents.isEmpty { recentsSection }

                VStack(alignment: .leading, spacing: 12) {
                    hostsSection
                    HStack {
                        MDButton(title: store.scanning ? "停止扫描" : "扫描局域网",
                                 symbol: store.scanning ? "stop.fill" : "arrow.clockwise",
                                 style: .tonal) {
                            if store.scanning { store.stopScan() } else { store.startScan() }
                        }
                        Spacer(minLength: 0)
                    }
                }

                manualSection
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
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

    private var favoritesSection: some View {
        MDSection("收藏", footer: "点星标取消收藏；长按可删除已保存的凭据") {
            ForEach(Array(store.favorites.enumerated()), id: \.element.id) { index, recent in
                if index > 0 { MDDivider() }
                connectionRow(recent, symbol: "star.fill")
            }
        }
    }

    private var recentsSection: some View {
        MDSection("最近连接", footer: "点星标加入收藏；长按可删除已保存的凭据") {
            ForEach(Array(store.recents.enumerated()), id: \.element.id) { index, recent in
                if index > 0 { MDDivider() }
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
                                     ? Color.md3Primary : Color.md3OnSurfaceVariant)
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
                .foregroundStyle(Color.md3Primary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(recent.label)
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(recent.anonymous ? "匿名登录" : "使用已保存的密码")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            }
            Spacer(minLength: 8)
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .accessibilityHidden(true)
        }
        .padding(.leading, 16)
        .padding(.trailing, 4)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }

    // MARK: 局域网主机

    private var hostsSection: some View {
        MDSection("局域网主机", footer: hostFooter) {
            if store.scanning && store.discovered.isEmpty {
                scanningStatus
            } else if store.discovered.isEmpty {
                emptyHosts
            } else {
                ForEach(Array(store.discovered.enumerated()), id: \.element.id) { index, found in
                    if index > 0 { MDDivider() }
                    Button {
                        host = found.connectHost
                    } label: {
                        hostRow(found)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(found.name)，\(found.subtitle)")
                    .accessibilityHint("填入下方主机地址")
                }
                if store.scanning {
                    MDDivider()
                    scanningStatus
                }
            }
        }
    }

    private var scanningStatus: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                ProgressView()
                    .tint(Color.md3Primary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.scanTotal > 0
                         ? "正在扫描局域网 \(store.scanScanned)/\(store.scanTotal)"
                         : "正在扫描局域网…")
                        .font(MDType.body)
                        .foregroundStyle(Color.md3OnSurface)
                    Text(store.discovered.isEmpty
                         ? "正在查找开放文件共享的电脑"
                         : "已发现 \(store.discovered.count) 台主机")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                }
                Spacer(minLength: 0)
            }
            if store.scanTotal > 0 {
                ProgressView(value: min(max(store.scanProgress, 0), 1))
                    .progressViewStyle(.linear)
                    .tint(Color.md3Primary)
            } else {
                MDIndeterminateBar()
            }
        }
        .padding(16)
    }

    private var emptyHosts: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 22))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(store.scanFinished ? "没有发现共享主机" : "还没有扫描")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                Text(store.scanMessage
                     ?? "确认电脑已开启文件夹共享，并与手机连接同一个 Wi-Fi；也可以手动输入 IP。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private func hostRow(_ found: SmbDiscoveredHost) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 22))
                .foregroundStyle(Color.md3Primary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(found.name)
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(found.subtitle)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(1)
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

    // MARK: 手动连接

    private var manualSection: some View {
        MDSection("手动连接", footer: "主机可带端口，如 192.168.1.10:445，默认 445。密码只保存在本机。服务器不允许匿名或不允许列出共享时，可在「共享名」直接填写共享名（如 Users、D$）绕过共享枚举。") {
            VStack(alignment: .leading, spacing: 12) {
                MDFilledField(label: "主机 IP / 主机名", placeholder: "192.168.1.10",
                              text: $host, keyboard: .numbersAndPunctuation, mono: true)
                MDFilledField(label: "共享名（可空）", placeholder: "留空先列出共享；如 Users、D$",
                              text: $shareName)

                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 22))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .frame(width: 28)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("匿名登录")
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurface)
                        Text("不输入账号密码，适合公开共享")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                    Spacer(minLength: 8)
                    MDSwitch(isOn: $anonymous)
                }

                if !anonymous {
                    MDFilledField(label: "账号", placeholder: "用户名", text: $username)
                    MDFilledField(label: "密码", placeholder: "密码",
                                  text: $password, secure: true)
                    MDFilledField(label: "域 / 工作组（可空）", placeholder: "WORKGROUP",
                                  text: $domain)
                }

                if store.connecting {
                    VStack(alignment: .leading, spacing: 8) {
                        MDIndeterminateBar()
                        HStack(spacing: 8) {
                            Text("正在连接 \(store.connectingHost ?? trimmedHost)…（最多 10 秒）")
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

                HStack(spacing: 12) {
                    MDButton(title: store.connecting ? "连接中…" : "连接",
                             symbol: "network", style: .filled) {
                        connect()
                    }
                    .disabled(store.connecting || trimmedHost.isEmpty)
                    Spacer(minLength: 0)
                }
            }
            .padding(16)
        }
    }

    private func connect() {
        let hostValue = host
        let userValue = username
        let passValue = password
        let domainValue = domain
        let anonymousValue = anonymous
        let shareValue = shareName
        Task {
            await store.connect(host: hostValue, username: userValue,
                                password: passValue, domain: domainValue,
                                anonymous: anonymousValue, shareName: shareValue)
        }
    }

    private func fill(_ recent: SmbRecent) {
        host = recent.port == 445 ? recent.host : "\(recent.host):\(recent.port)"
        username = recent.username
        domain = recent.domain
        anonymous = recent.anonymous
        shareName = recent.share ?? ""
        password = store.savedPassword(for: recent) ?? ""
        if recent.anonymous || !password.isEmpty {
            connect()
        }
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
                    Text(conn.label)
                        .font(MDType.label)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .padding(.leading, 4)
                }
                MDSection("共享文件夹",
                          footer: store.shares.isEmpty
                            ? "没有列出共享：可能是服务器禁止枚举 IPC$，或共享是隐藏的（如 D$）。在下面手动填写共享名即可直接打开。"
                            : nil) {
                    if store.shares.isEmpty {
                        MDRow("这个主机没有可访问的共享", symbol: "folder") { EmptyView() }
                    } else {
                        ForEach(Array(store.shares.enumerated()), id: \.element.id) { index, share in
                            if index > 0 { MDDivider() }
                            Button {
                                Task { await store.openShare(share) }
                            } label: {
                                MDRow(share.name, symbol: "folder.fill") {
                                    if store.loadingDirectory {
                                        ProgressView()
                                    } else {
                                        Image(systemName: "chevron.right")
                                            .font(.system(size: 13, weight: .semibold))
                                            .foregroundStyle(Color.md3OnSurfaceVariant)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(store.loadingDirectory)
                        }
                    }
                }
                MDSection("手动打开共享", footer: "只填共享名，不要带 smb:// 或主机名；隐藏共享需带 $。") {
                    VStack(alignment: .leading, spacing: 12) {
                        MDFilledField(label: "共享名", placeholder: "Users 或 D$", text: $manualShare)
                        HStack {
                            MDButton(title: store.loadingDirectory ? "打开中…" : "打开共享",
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
            MDSearchField(text: $query, placeholder: "在当前目录搜索文件名")
                .padding(.horizontal, 16)
            HStack(spacing: 8) {
                MDChip(title: "配置文件", selected: configOnly) {
                    configOnly.toggle()
                    visibleCount = 200
                }
                ForEach(SmbSort.allCases, id: \.self) { option in
                    MDChip(title: option.rawValue, selected: sort == option) {
                        sort = option
                    }
                }
                Spacer()
                Button {
                    Task { await store.loadDirectory(path: store.currentPath) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .foregroundStyle(Color.md3Primary)
                        .frame(width: 36, height: 36)
                }
                .accessibilityLabel("刷新")
            }
            .padding(.horizontal, 16)

            if selecting {
                HStack(spacing: 8) {
                    Text("已选 \(selectedEntries.count) 项")
                        .font(MDType.label)
                        .foregroundStyle(Color.md3OnSurface)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    MDChip(title: "全选", selected: false) { selectAll() }
                    MDChip(title: "清空", selected: false) {
                        selection.removeAll()
                    }
                    MDButton(title: "打包", symbol: "archivebox", style: .filled) {
                        startPack(selectedEntries)
                    }
                    .disabled(selectedEntries.isEmpty
                              || store.packProgress != nil
                              || store.downloadingName != nil)
                }
                .padding(.horizontal, 16)
            }

            if let name = store.downloadingName {
                HStack(spacing: 10) {
                    ProgressView(value: store.downloadProgress)
                        .tint(Color.md3Primary)
                    Text("下载 \(name) \(Int(store.downloadProgress * 100))%")
                        .font(MDType.label)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                    Button("取消") { store.cancelDownload() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Error)
                }
                .padding(.horizontal, 16)
            }

            if let pack = store.packProgress {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 10) {
                        if pack.phase == .downloading {
                            ProgressView(value: pack.fraction)
                                .tint(Color.md3Primary)
                        } else {
                            ProgressView()
                                .tint(Color.md3Primary)
                        }
                        Text(packHeadline(pack))
                            .font(MDType.label)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                        Button("取消") { store.cancelPack() }
                            .font(MDType.label)
                            .foregroundStyle(Color.md3Error)
                    }
                    if pack.phase == .downloading, !pack.currentItem.isEmpty {
                        Text(pack.currentItem)
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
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
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    Text(query.isEmpty && !configOnly
                         ? "空目录" : "没有匹配的文件")
                        .font(MDType.body)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    if configOnly {
                        Text("已开启「配置文件」过滤，只显示配置类扩展名")
                            .font(MDType.label)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                }
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(visibleEntries) { entry in
                            row(entry)
                        }
                        if allEntries.count > visibleCount {
                            MDButton(title: "加载更多（\(visibleCount)/\(allEntries.count)）",
                                     style: .tonal) {
                                visibleCount += 200
                            }
                            .padding(.top, 8)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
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
                        .foregroundStyle(Color.md3Primary)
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
            if let toast {
                Text(toast)
                    .font(MDType.label)
                    .foregroundStyle(Color.md3OnSurface)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Capsule().fill(Color.md3ContainerHigh))
                    .padding(.bottom, 20)
            }
        }
    }

    private var breadcrumbs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(Array(store.breadcrumbs.enumerated()), id: \.offset) { idx, crumb in
                    if idx > 0 {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                    Button(crumb.label) {
                        visibleCount = 200
                        Task { await store.loadDirectory(path: crumb.path) }
                    }
                    .font(MDType.label)
                    .foregroundStyle(idx == store.breadcrumbs.count - 1
                                     ? Color.md3Primary : Color.md3OnSurfaceVariant)
                    .lineLimit(1)
                }
            }
            .padding(.horizontal, 16)
        }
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
                                     ? Color.md3Primary : Color.md3OnSurfaceVariant)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(MDType.body)
                        .foregroundStyle(Color.md3OnSurface)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !entry.isDirectory {
                        Text(subtitle(entry))
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                }
                Spacer()
                if selecting {
                    Image(systemName: selection.contains(entry.name)
                          ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundStyle(selection.contains(entry.name)
                                         ? Color.md3Primary : Color.md3OnSurfaceVariant)
                } else if entry.isDirectory {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background {
                if selecting && selection.contains(entry.name) {
                    RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
                        .fill(Color.md3SecondaryContainer)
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
                                    .font(MDType.label)
                                    .foregroundStyle(Color.md3Error)
                            }
                            // 长文本不开整段 textSelection，sheet 会卡死（仓库规矩）
                            Text(text.isEmpty ? "（空文件）" : text)
                                .font(MDType.mono)
                                .foregroundStyle(Color.md3OnSurface)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(16)
                    }
                } else if let loadError {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 28))
                            .foregroundStyle(Color.md3Error)
                        Text(loadError)
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .multilineTextAlignment(.center)
                        MDButton(title: "重试", style: .tonal) { load() }
                    }
                    .padding(24)
                } else {
                    ProgressView("读取中…")
                }
            }
            .background(Color.md3Surface.ignoresSafeArea())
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
                            .foregroundStyle(Color.md3Primary)
                    }
                    .disabled(store.packProgress != nil
                              || store.downloadingName != nil)
                    .accessibilityLabel("下载并分享")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Primary)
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
