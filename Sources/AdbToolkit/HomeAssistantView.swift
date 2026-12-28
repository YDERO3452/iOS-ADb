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
                intro
                AppSection("连接 Home Assistant",
                          footer: "通过官方 REST + WebSocket API 连接；令牌只存本机 Keychain，不写日志。https 自签证书会被 iOS 拒绝，家用建议先用 http://局域网IP:8123。") {
                    VStack(alignment: .leading, spacing: 12) {
                        AppFilledField(label: "地址", placeholder: "http://192.168.1.10:8123",
                                      text: $urlText, keyboard: .URL, mono: true)
                        AppFilledField(label: "长期访问令牌",
                                      placeholder: store.hasSavedToken ? "已保存，留空沿用" : "在「个人资料 → 安全」创建",
                                      text: $token, secure: true)
                        if store.hasSavedToken {
                            Text("本机已保存令牌；要更换直接粘贴新令牌。")
                                .font(AppType.labelSmall)
                                .foregroundStyle(Color.appSecondaryLabel)
                        }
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
                    .padding(16)
                }
                if store.hasSavedToken || !store.savedBaseURL.isEmpty {
                    AppSection("本机配置") {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(store.savedBaseURL.isEmpty ? "未保存地址" : store.savedBaseURL)
                                .font(AppType.mono)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            HStack {
                                AppButton(title: "清除已保存的地址和令牌",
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

    private var intro: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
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
                    Text("Home Assistant")
                        .font(AppType.title)
                        .foregroundStyle(Color.appLabel)
                    Text("查看实体状态，开关灯、插座、风扇等；状态通过 WebSocket 实时刷新")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: AppShape.medium, style: .continuous)
            .fill(Color.appCard))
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
                            .foregroundStyle(Color.appSecondaryLabel)
                        Text(query.isEmpty ? "没有符合条件的实体" : "没有匹配的实体")
                            .font(AppType.body)
                            .foregroundStyle(Color.appSecondaryLabel)
                        if filter != .all {
                            AppTextAction("查看全部") {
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
                Circle()
                    .fill(store.liveConnected ? Color.appTertiary : Color.appError)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(store.liveConnected
                     ? "实时更新已连接"
                     : (store.statusText.isEmpty ? "实时更新未连接" : store.statusText))
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if !store.liveConnected {
                    AppTextAction("重连") { store.reconnectLive() }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: AppShape.medium, style: .continuous)
            .fill(Color.appCard))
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
                                  ? Color.appAccentSoft : Color.appCardRaised)
                        Image(systemName: entity.symbol)
                            .font(.system(size: 18))
                            .foregroundStyle(entity.isOn && entity.isToggleable
                                             ? Color.appAccentSoftText : Color.appSecondaryLabel)
                    }
                    .frame(width: 40, height: 40)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(entity.friendlyName)
                            .font(AppType.body)
                            .foregroundStyle(Color.appLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(entity.entityId) · \(entity.displayState)")
                            .font(AppType.labelSmall)
                            .foregroundStyle(entity.isUnavailable
                                             ? Color.appError : Color.appSecondaryLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if entity.isToggleable {
                AppSwitch(isOn: Binding(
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
                    .font(AppType.label)
                    .foregroundStyle(entity.isUnavailable
                                     ? Color.appError : Color.appSecondaryLabel)
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
                    .frame(maxWidth: 96, alignment: .trailing)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: AppShape.medium, style: .continuous)
            .fill(Color.appCard))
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
                    AppSection("属性", footer: attributeKeys.isEmpty ? "没有额外属性" : nil) {
                        if attributeKeys.isEmpty {
                            AppRow("—") { EmptyView() }
                        } else {
                            ForEach(Array(attributeKeys.enumerated()), id: \.element) { index, key in
                                if index > 0 { AppDivider() }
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
