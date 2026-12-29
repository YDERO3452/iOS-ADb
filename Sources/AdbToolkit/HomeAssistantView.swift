import SwiftUI
import UIKit

// MARK: - Home Assistant 界面（系统原生）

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
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .font(AppType.label)
                        .foregroundStyle(Color.appAccent)
                }
                if store.isConnected {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await store.refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                                .foregroundStyle(Color.appAccent)
                        }
                        .disabled(store.loadingStates)
                        .accessibilityLabel("刷新实体")
                    }
                }
            }
        }
        .appDialog(
            title: store.error?.title ?? "提示",
            message: store.error?.detail ?? "",
            isPresented: Binding(
                get: { store.error != nil },
                set: { if !$0 { store.error = nil } }
            ),
            actions: [AppDialogAction(title: "好") { store.error = nil }]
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
                AppGlassSection("连接服务器", footer: "令牌仅存本机钥匙串。HTTPS 需使用受信任的证书。") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(spacing: 6) {
                            AppProtocolBadge(title: "REST")
                            AppProtocolBadge(title: "WebSocket")
                            Spacer(minLength: 4)
                            AppStatusBadge(title: store.connecting ? "连接中" : "未连接",
                                           tint: store.connecting ? .appAccent : .appSecondaryLabel)
                        }
                        AppFilledField(label: "地址", placeholder: "http://192.168.1.10:8123",
                                      text: $urlText, keyboard: .URL, mono: true)
                        AppFilledField(label: "长期访问令牌",
                                      placeholder: store.hasSavedToken ? "已保存，留空沿用" : "在「个人资料 → 安全」创建",
                                      text: $token, secure: true)
                        if store.connecting {
                            VStack(alignment: .leading, spacing: 8) {
                                AppIndeterminateBar()
                                Text(store.statusText.isEmpty ? "正在连接…" : store.statusText)
                                    .font(AppType.label)
                                    .foregroundStyle(Color.appSecondaryLabel)
                            }
                        }
                        HStack {
                            AppButton(title: store.connecting ? "连接中…" : "连接",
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
                }
                if store.hasSavedToken || !store.savedBaseURL.isEmpty {
                    AppGlassSection("本机配置") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(store.savedBaseURL.isEmpty ? "未保存地址" : store.savedBaseURL)
                                .font(AppType.mono)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            HStack(spacing: 8) {
                                if store.hasSavedToken {
                                    AppStatusBadge(title: "已保存令牌", tint: .appTertiary)
                                }
                                Spacer(minLength: 0)
                                AppButton(title: "清除配置", symbol: "trash", style: .destructive) {
                                    pendingClear = true
                                }
                            }
                        }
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
        .appDialog(
            title: "清除 Home Assistant 配置",
            message: "会删除本机保存的地址和长期访问令牌，不影响 Home Assistant 服务器。",
            isPresented: $pendingClear,
            actions: [
                AppDialogAction(title: "取消") { pendingClear = false },
                AppDialogAction(title: "清除", destructive: true) {
                    pendingClear = false
                    token = ""
                    urlText = ""
                    store.clearSavedConfig()
                },
            ]
        )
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
        let visible = all.prefix(visibleCount)
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                summaryCard
                AppSearchField(text: $query, placeholder: "搜索名称或实体 ID")
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(HAEntityFilter.allCases, id: \.self) { option in
                            AppChip(title: option.rawValue, selected: filter == option) {
                                filter = option
                                visibleCount = 200
                            }
                        }
                    }
                }
                AppListSection("实体 · \(all.count)") {
                    if store.loadingStates && store.entities.isEmpty {
                        ProgressView("加载实体…")
                            .frame(maxWidth: .infinity)
                            .padding(16)
                            .appGlassSurface(cornerRadius: AppShape.large)
                    } else if visible.isEmpty {
                        if store.entities.isEmpty {
                            AppEmptyState(symbol: "house", title: "暂无实体", hint: "点右上角刷新实体列表。")
                        } else {
                            AppEmptyState(symbol: "magnifyingglass", title: "没有匹配的实体", hint: "试试其他名称、实体 ID 或分类。")
                        }
                        if filter != .all {
                            AppTextAction("全部分类") {
                                filter = .all
                                visibleCount = 200
                            }
                        }
                    } else {
                        ForEach(visible) { entity in
                            entityRow(entity)
                        }
                        if all.count > visibleCount {
                            AppButton(title: "加载更多（\(visibleCount)/\(all.count)）",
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
                        .fill(Color.appAccentSoft)
                    Image(systemName: "house.fill")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.appAccentSoftText)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.savedBaseURL.isEmpty ? "Home Assistant" : store.savedBaseURL)
                        .font(AppType.title)
                        .foregroundStyle(Color.appLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(store.entityCountText)\(store.lastUpdatedText.isEmpty ? "" : " · \(store.lastUpdatedText)")")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                AppTextAction("断开") { store.disconnect() }
            }
            HStack(spacing: 8) {
                AppProtocolBadge(title: "WebSocket")
                AppStatusBadge(title: store.liveConnected ? "实时更新" : "未连接",
                               tint: store.liveConnected ? .appTertiary : .appError)
                Spacer(minLength: 8)
                if !store.liveConnected {
                    AppTextAction("重连") { store.reconnectLive() }
                }
            }
            if store.loadingStates && !store.entities.isEmpty {
                AppIndeterminateBar()
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .appGlassSurface(cornerRadius: AppShape.large)
    }

    private func entityRow(_ entity: HAEntity) -> some View {
        let toggleable = entity.isToggleable
        let active = toggleable && entity.isOn
        let pending = store.pendingIds.contains(entity.entityId)
        return HStack(spacing: 10) {
            Button {
                detailEntity = entity
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(active ? Color.appAccentSoft : Color.appCardRaised)
                        Image(systemName: entity.symbol)
                            .font(.system(size: 18))
                            .foregroundStyle(active ? Color.appAccentSoftText : Color.appSecondaryLabel)
                    }
                    .frame(width: 40, height: 40)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entity.friendlyName)
                            .font(AppType.body)
                            .foregroundStyle(Color.appLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: 6) {
                            if toggleable {
                                AppStatusBadge(title: pending ? "处理中" : entity.displayState,
                                               tint: pending ? .appAccent : entity.stateTint)
                                    .layoutPriority(1)
                            }
                            Text(entity.entityId)
                                .font(AppType.labelSmall)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    Spacer(minLength: 4)
                    if !toggleable {
                        AppStatusBadge(title: entity.displayState, tint: entity.stateTint)
                            .frame(maxWidth: 104, alignment: .trailing)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("查看实体详情")

            if toggleable {
                AppSwitch(isOn: Binding(
                    get: { entity.isOn },
                    set: { newValue in
                        guard newValue != entity.isOn else { return }
                        Task { await store.toggle(entity) }
                    }
                ))
                .disabled(entity.isUnavailable || pending)
                .accessibilityLabel("切换 \(entity.friendlyName)")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
    }
}

private extension HAEntity {
    var stateTint: Color {
        if isUnavailable { return .appError }
        return isOn ? .appTertiary : .appSecondaryLabel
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
                    AppSection("状态") {
                        AppRow("名称") {
                            Text(entity.friendlyName)
                                .font(AppType.body)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(2)
                                .multilineTextAlignment(.trailing)
                        }
                        AppDivider()
                        AppRow("状态") {
                            Text(entity.displayState)
                                .font(AppType.body)
                                .foregroundStyle(entity.isUnavailable
                                                 ? Color.appError : Color.appLabel)
                        }
                        AppDivider()
                        AppRow("实体 ID") {
                            Text(entity.entityId)
                                .font(AppType.mono)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                    AppListSection("属性") {
                        if attributeKeys.isEmpty {
                            AppEmptyState(symbol: "list.bullet", title: "没有额外属性", hint: "此实体只提供基本状态。")
                        } else {
                            ForEach(attributeKeys, id: \.self) { key in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(key)
                                        .font(AppType.labelSmall)
                                        .foregroundStyle(Color.appSecondaryLabel)
                                    Text(entity.attributes[key] ?? "—")
                                        .font(AppType.body)
                                        .foregroundStyle(Color.appLabel)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
                            }
                        }
                    }
                    HStack {
                        AppButton(title: copied ? "已复制" : "复制实体 ID",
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
