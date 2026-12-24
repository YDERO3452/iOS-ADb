import SwiftUI
import UIKit

// MARK: - Home Assistant 界面（MD3）

struct HomeAssistantSheet: View {
    @StateObject private var store = HomeAssistantStore()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Group {
                if store.isConnected {
                    HADashboardView(store: store)
                } else {
                    HASetupView(store: store)
                }
            }
            .background(AppBackground())
            .navigationTitle("Home Assistant")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Primary)
                }
                if store.isConnected {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await store.refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(Color.md3Primary)
                        }
                        .disabled(store.loadingStates)
                        .accessibilityLabel("刷新实体")
                    }
                }
            }
        }
        .md3Dialog(
            title: store.error?.title ?? "提示",
            message: store.error?.detail ?? "",
            isPresented: Binding(
                get: { store.error != nil },
                set: { if !$0 { store.error = nil } }
            ),
            actions: [MDDialogAction(title: "好") { store.error = nil }]
        )
        .onDisappear { store.close() }
    }
}

// MARK: - 连接配置

private struct HASetupView: View {
    @ObservedObject var store: HomeAssistantStore
    @State private var urlText = ""
    @State private var token = ""
    @State private var pendingClear = false

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                intro
                MDSection("连接 Home Assistant",
                          footer: "通过官方 REST + WebSocket API 连接；令牌只存本机 Keychain，不写日志。https 自签证书会被 iOS 拒绝，家用建议先用 http://局域网IP:8123。") {
                    VStack(alignment: .leading, spacing: 12) {
                        MDFilledField(label: "地址", placeholder: "http://192.168.1.10:8123",
                                      text: $urlText, keyboard: .URL, mono: true)
                        MDFilledField(label: "长期访问令牌",
                                      placeholder: store.hasSavedToken ? "已保存，留空沿用" : "在「个人资料 → 安全」创建",
                                      text: $token, secure: true)
                        if store.hasSavedToken {
                            Text("本机已保存令牌；要更换直接粘贴新令牌。")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                        }
                        if store.connecting {
                            VStack(alignment: .leading, spacing: 8) {
                                MDIndeterminateBar()
                                Text(store.statusText.isEmpty ? "正在连接…" : store.statusText)
                                    .font(MDType.label)
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                            }
                        }
                        HStack {
                            MDButton(title: store.connecting ? "连接中…" : "连接",
                                     symbol: "link", style: .filled) {
                                let address = urlText.trimmingCharacters(in: .whitespacesAndNewlines)
                                let effectiveAddress = address.isEmpty ? store.savedBaseURL : address
                                let value = token
                                Task { await store.connect(baseURLText: effectiveAddress, token: value) }
                            }
                            .disabled(store.connecting || (urlText.trimmingCharacters(in: .whitespaces).isEmpty
                                                           && store.savedBaseURL.isEmpty))
                            Spacer(minLength: 0)
                        }
                    }
                    .padding(16)
                }
                if store.hasSavedToken || !store.savedBaseURL.isEmpty {
                    MDSection("本机配置") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(store.savedBaseURL.isEmpty ? "未保存地址" : store.savedBaseURL)
                                .font(MDType.mono)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            HStack {
                                MDButton(title: "清除已保存的地址和令牌",
                                         symbol: "trash", style: .destructive) {
                                    pendingClear = true
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .onAppear {
            if urlText.isEmpty { urlText = store.savedBaseURL }
        }
        .md3Dialog(
            title: "清除 Home Assistant 配置",
            message: "会删除本机保存的地址和长期访问令牌，不影响 Home Assistant 服务器。",
            isPresented: $pendingClear,
            actions: [
                MDDialogAction(title: "取消") { pendingClear = false },
                MDDialogAction(title: "清除", destructive: true) {
                    pendingClear = false
                    token = ""
                    urlText = ""
                    store.clearSavedConfig()
                },
            ]
        )
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.md3PrimaryContainer)
                    Image(systemName: "house.fill")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.md3OnPrimaryContainer)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Home Assistant")
                        .font(MDType.title)
                        .foregroundStyle(Color.md3OnSurface)
                    Text("查看实体状态，开关灯、插座、风扇等；状态通过 WebSocket 实时刷新")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ContainerLow))
    }
}

// MARK: - 实体面板

private enum HAEntityFilter: String, CaseIterable {
    case all = "全部"
    case controllable = "可控"
    case sensors = "传感器"
}

private struct HADashboardView: View {
    @ObservedObject var store: HomeAssistantStore
    @State private var query = ""
    @State private var filter: HAEntityFilter = .all
    @State private var visibleCount = 200
    @State private var detailEntity: HAEntity?

    private var filtered: [HAEntity] {
        var list = store.entities
        switch filter {
        case .all:
            break
        case .controllable:
            list = list.filter(\.isToggleable)
        case .sensors:
            list = list.filter { $0.domain == "sensor" || $0.domain == "binary_sensor" }
        }
        let q = query.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            list = list.filter {
                $0.friendlyName.localizedCaseInsensitiveContains(q)
                    || $0.entityId.localizedCaseInsensitiveContains(q)
            }
        }
        return list
    }

    var body: some View {
        let all = filtered
        let visible = Array(all.prefix(visibleCount))
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                summaryCard
                MDSearchField(text: $query, placeholder: "搜索名称或实体 ID")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(HAEntityFilter.allCases, id: \.self) { option in
                            MDChip(title: option.rawValue, selected: filter == option) {
                                filter = option
                                visibleCount = 200
                            }
                        }
                    }
                }
                if store.loadingStates && store.entities.isEmpty {
                    Spacer(minLength: 40)
                    HStack {
                        Spacer()
                        ProgressView("加载实体…")
                        Spacer()
                    }
                } else if visible.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: query.isEmpty ? "house" : "magnifyingglass")
                            .font(.system(size: 28))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                        Text(query.isEmpty ? "没有符合条件的实体" : "没有匹配的实体")
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                        if filter != .all {
                            MDTextAction("查看全部") {
                                filter = .all
                                visibleCount = 200
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                } else {
                    LazyVStack(spacing: 8) {
                        ForEach(visible) { entity in
                            entityRow(entity)
                        }
                        if all.count > visibleCount {
                            MDButton(title: "加载更多（\(visibleCount)/\(all.count)）",
                                     style: .tonal) {
                                visibleCount += 200
                            }
                            .padding(.top, 6)
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
        .sheet(item: $detailEntity) { entity in
            HAEntityDetailView(entity: entity)
        }
        .onChange(of: query) { _, _ in visibleCount = 200 }
        .onChange(of: filter) { _, _ in visibleCount = 200 }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.md3PrimaryContainer)
                    Image(systemName: "house.fill")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.md3OnPrimaryContainer)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.savedBaseURL.isEmpty ? "Home Assistant" : store.savedBaseURL)
                        .font(MDType.title)
                        .foregroundStyle(Color.md3OnSurface)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(store.entityCountText)\(store.lastUpdatedText.isEmpty ? "" : " · \(store.lastUpdatedText)")")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                MDTextAction("断开") { store.disconnect() }
            }
            HStack(spacing: 8) {
                Circle()
                    .fill(store.liveConnected ? Color.md3Tertiary : Color.md3Error)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(store.liveConnected
                     ? "实时更新已连接"
                     : (store.statusText.isEmpty ? "实时更新未连接" : store.statusText))
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if !store.liveConnected {
                    MDTextAction("重连") { store.reconnectLive() }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ContainerLow))
    }

    private func entityRow(_ entity: HAEntity) -> some View {
        HStack(spacing: 10) {
            Button {
                detailEntity = entity
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(entity.isOn && entity.isToggleable
                                  ? Color.md3PrimaryContainer : Color.md3ContainerHigh)
                        Image(systemName: entity.symbol)
                            .font(.system(size: 18))
                            .foregroundStyle(entity.isOn && entity.isToggleable
                                             ? Color.md3OnPrimaryContainer : Color.md3OnSurfaceVariant)
                    }
                    .frame(width: 40, height: 40)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entity.friendlyName)
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurface)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(entity.entityId) · \(entity.displayState)")
                            .font(MDType.labelSmall)
                            .foregroundStyle(entity.isUnavailable
                                             ? Color.md3Error : Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if entity.isToggleable {
                MDSwitch(isOn: Binding(
                    get: { entity.isOn },
                    set: { newValue in
                        guard newValue != entity.isOn else { return }
                        Task { await store.toggle(entity) }
                    }
                ))
                .disabled(entity.isUnavailable || store.pendingIds.contains(entity.entityId))
                .accessibilityLabel("切换 \(entity.friendlyName)")
            } else {
                Text(entity.displayState)
                    .font(MDType.label)
                    .foregroundStyle(entity.isUnavailable
                                     ? Color.md3Error : Color.md3OnSurfaceVariant)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 96, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ContainerLow))
    }
}

// MARK: - 实体详情

private struct HAEntityDetailView: View {
    let entity: HAEntity
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private var attributeKeys: [String] {
        entity.attributes.keys.sorted()
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    MDSection("状态") {
                        MDRow("名称") {
                            Text(entity.friendlyName)
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .lineLimit(2)
                                .multilineTextAlignment(.trailing)
                        }
                        MDDivider()
                        MDRow("状态") {
                            Text(entity.displayState)
                                .font(MDType.body)
                                .foregroundStyle(entity.isUnavailable
                                                 ? Color.md3Error : Color.md3OnSurface)
                        }
                        MDDivider()
                        MDRow("实体 ID") {
                            Text(entity.entityId)
                                .font(MDType.mono)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    MDSection("属性", footer: attributeKeys.isEmpty ? "没有额外属性" : nil) {
                        if attributeKeys.isEmpty {
                            MDRow("—") { EmptyView() }
                        } else {
                            ForEach(Array(attributeKeys.enumerated()), id: \.element) { index, key in
                                if index > 0 { MDDivider() }
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(key)
                                        .font(MDType.labelSmall)
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                    Text(entity.attributes[key] ?? "—")
                                        .font(MDType.body)
                                        .foregroundStyle(Color.md3OnSurface)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    HStack {
                        MDButton(title: copied ? "已复制" : "复制实体 ID",
                                 symbol: copied ? "checkmark" : "doc.on.doc", style: .tonal) {
                            UIPasteboard.general.string = entity.entityId
                            copied = true
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(AppBackground())
            .navigationTitle(entity.friendlyName)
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
