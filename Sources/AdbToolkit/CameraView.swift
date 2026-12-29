import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - RTSP 监控摄像头界面（系统原生）
//
// 摄像头列表 → 编辑（品牌/通道/主副码流/自定义路径）→ 预览（默认子码流）
// → 全屏（主码流）。播放走 RTSPPlayer（Vendor FFmpeg）。

struct CameraSheet: View {
    @StateObject private var store = CameraStore()
    @StateObject private var discovery = CameraDiscoveryStore()
    private let initialHost: String
    private let initialPort: Int
    @Environment(\.dismiss) private var dismiss

    @State private var path: [CameraConfig] = []
    @State private var editorSeed: CameraEditorSeed?
    @State private var pendingOnvif: DiscoveredCamera?
    @State private var pendingDelete: CameraConfig?
    @State private var openedInitial = false

    init(initialHost: String = "", initialPort: Int = 554) {
        self.initialHost = initialHost.trimmingCharacters(in: .whitespacesAndNewlines)
        self.initialPort = initialPort
        _store = StateObject(wrappedValue: CameraStore())
        _discovery = StateObject(wrappedValue: CameraDiscoveryStore())
    }

    var body: some View {
        NavigationStack(path: $path) {
            CameraListView(
                store: store,
                discovery: discovery,
                onSelectDiscovered: { device in
                    pendingOnvif = device
                },
                onAdd: {
                    editorSeed = CameraEditorSeed(config: nil, host: "", port: 554)
                },
                onEdit: { config in
                    editorSeed = CameraEditorSeed(config: config,
                                                  host: config.host,
                                                  port: config.port)
                },
                onOpen: { config in
                    path.append(config)
                },
                onDelete: { config in
                    pendingDelete = config
                }
            )
            .navigationDestination(for: CameraConfig.self) { config in
                CameraPreviewView(config: config, onBack: {
                    if !path.isEmpty { path.removeLast() }
                }, onEdit: {
                    if !path.isEmpty { path.removeLast() }
                    editorSeed = CameraEditorSeed(config: config,
                                                  host: config.host,
                                                  port: config.port)
                })
            }
            .background(AppBackground())
            .navigationTitle("RTSP 监控")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .font(AppType.label)
                        .foregroundStyle(Color.appAccent)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editorSeed = CameraEditorSeed(config: nil, host: "", port: 554)
                    } label: {
                        Image(systemName: "plus")
                            .foregroundStyle(Color.appAccent)
                    }
                    .accessibilityLabel("添加摄像头")
                }
            }
        }
        .sheet(item: $editorSeed) { seed in
            CameraEditorView(seed: seed, store: store)
        }
        .sheet(item: $pendingOnvif) { device in
            CameraOnvifSetupSheet(
                device: device,
                store: store,
                onSaved: { config in
                    pendingOnvif = nil
                    path.append(config)
                },
                onFallback: {
                    pendingOnvif = nil
                    let seed = CameraEditorSeed(
                        config: nil,
                        host: device.ip,
                        port: device.preferredRTSPPort,
                        name: device.name ?? device.model)
                    DispatchQueue.main.async {
                        editorSeed = seed
                    }
                }
            )
        }
        .appDialog(
            title: "删除摄像头",
            message: pendingDelete.map {
                "删除「\($0.name)」和本机保存的密码？不会影响摄像头本身。"
            } ?? "",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            actions: [
                AppDialogAction(title: "取消") { pendingDelete = nil },
                AppDialogAction(title: "删除", destructive: true) {
                    if let config = pendingDelete {
                        store.remove(config)
                    }
                    pendingDelete = nil
                },
            ]
        )
        .onAppear {
            guard !openedInitial else { return }
            openedInitial = true
            if !initialHost.isEmpty {
                let port = initialPort > 0 ? initialPort : 554
                editorSeed = CameraEditorSeed(config: nil, host: initialHost, port: port)
            }
            if !discovery.isScanning && !discovery.didScan {
                discovery.startScan()
            }
        }
        .onDisappear {
            // 已删除/改名的摄像头不会留在导航路径里
            path.removeAll { config in
                !store.cameras.contains { $0.id == config.id }
            }
        }
    }
}

struct CameraEditorSeed: Identifiable {
    let id = UUID()
    var config: CameraConfig?
    var host: String
    var port: Int
    var name: String? = nil
}

private struct CameraListView: View {
    @ObservedObject var store: CameraStore
    @ObservedObject var discovery: CameraDiscoveryStore
    var onSelectDiscovered: (DiscoveredCamera) -> Void
    var onAdd: () -> Void
    var onEdit: (CameraConfig) -> Void
    var onOpen: (CameraConfig) -> Void
    var onDelete: (CameraConfig) -> Void

    var body: some View {
        ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 18) {
                discoverySection
                if !discovery.isScanning && !discovery.devices.isEmpty {
                    discoveredCameras
                }
                savedCameras
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
    }

    private var discoverySection: some View {
        AppGlassSection("添加摄像头", footer: "RTSP 默认端口 554。密码仅存本机钥匙串。") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 6) {
                    AppProtocolBadge(title: "ONVIF")
                    AppProtocolBadge(title: "RTSP")
                    Spacer(minLength: 4)
                    if discovery.isScanning {
                        AppStatusBadge(title: "扫描中", tint: .appAccent)
                    } else if discovery.devices.isEmpty {
                        AppStatusBadge(title: discoveryEmptyTitle,
                                       tint: discovery.permissionDenied ? .appError : .appSecondaryLabel)
                    } else {
                        AppStatusBadge(title: "发现 \(discovery.devices.count) 台", tint: .appTertiary)
                    }
                }
                if discovery.isScanning {
                    Text(discovery.stage.isEmpty ? "正在查找摄像头…" : discovery.stage)
                        .font(AppType.body)
                        .foregroundStyle(Color.appLabel)
                    if !discovery.networkSummary.isEmpty {
                        Text(discovery.networkSummary)
                            .font(AppType.labelSmall)
                            .foregroundStyle(Color.appSecondaryLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if discovery.progress > 0 {
                        ProgressView(value: discovery.progress).tint(Color.appAccent)
                    } else {
                        AppIndeterminateBar()
                    }
                } else {
                    Text(discoveryHint)
                        .font(AppType.label)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                    if discovery.permissionDenied {
                        AppButton(title: "打开系统设置", symbol: "gearshape") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(url)
                            }
                        }
                    }
                }
                HStack(spacing: 8) {
                    AppButton(title: "手动添加", symbol: "plus", style: .filled, action: onAdd)
                    Spacer(minLength: 0)
                    AppTextAction(discovery.isScanning ? "停止扫描" : (discovery.didScan ? "重新扫描" : "开始扫描")) {
                        if discovery.isScanning { discovery.stopScan() } else { discovery.startScan() }
                    }
                }
            }
        }
    }

    private var discoveredCameras: some View {
        AppListSection("局域网设备") {
            ForEach(discovery.devices) { device in
                cameraRow(title: device.displayName, subtitle: device.subtitle,
                          symbol: device.hasONVIF ? "video.fill" : "video", actionTitle: "添加") {
                    onSelectDiscovered(device)
                }
                .accessibilityHint("填写账号密码，通过 ONVIF 自动获取地址并预览")
            }
        }
    }

    private var savedCameras: some View {
        AppListSection("已保存 · \(store.cameras.count)", footer: store.cameras.isEmpty ? nil : "长按可编辑或删除。") {
            if store.cameras.isEmpty {
                AppEmptyState(symbol: "video", title: "还没有摄像头", hint: "从局域网添加或手动填写地址，保存后即可预览。")
            } else {
                ForEach(store.cameras) { config in
                    cameraRow(title: config.name, subtitle: config.summary,
                              symbol: "play.circle.fill", actionTitle: "预览") {
                        onOpen(config)
                    }
                    .contextMenu {
                        Button {
                            onEdit(config)
                        } label: {
                            Label("编辑", systemImage: "pencil")
                        }
                        Button(role: .destructive) {
                            onDelete(config)
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            }
        }
    }

    private func cameraRow(title: String, subtitle: String, symbol: String, actionTitle: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 22))
                    .foregroundStyle(Color.appAccent)
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(AppType.bodyStrong)
                        .foregroundStyle(Color.appLabel)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(2)
                }
                .truncationMode(.middle)
                Spacer(minLength: 0)
                Text(actionTitle)
                    .font(AppType.label)
                    .foregroundStyle(Color.appAccent)
                    .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(minHeight: 60)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
    }

    private var discoveryEmptyTitle: String {
        if !discovery.didScan { return "还没有扫描" }
        if discovery.permissionDenied { return "本地网络权限被拒绝" }
        if let message = discovery.statusMessage {
            if message == "扫描已停止" { return "扫描已停止" }
            if message.hasPrefix("未连接 Wi-Fi") { return "未连接 Wi-Fi" }
            if message.hasPrefix("没有拿到本机局域网地址") { return "拿不到局域网地址" }
        }
        return "没有发现 ONVIF 摄像头"
    }

    private var discoveryHint: String {
        if let message = discovery.statusMessage, !message.isEmpty,
           !message.hasPrefix("没有发现摄像头"), message != discoveryEmptyTitle {
            return message
        }
        return discovery.devices.isEmpty
            ? "请连接同一 Wi-Fi，确认摄像头已开启 ONVIF 或 RTSP。"
            : "点选设备，填写账号和密码获取码流地址。"
    }
}

// MARK: - 添加 / 编辑

private struct CameraEditorView: View {
    @ObservedObject var store: CameraStore
    let seed: CameraEditorSeed
    @Environment(\.dismiss) private var dismiss

    @State private var configID: UUID
    @State private var name: String
    @State private var brand: CameraBrand
    @State private var host: String
    @State private var portText: String
    @State private var channelText: String
    @State private var username: String
    @State private var password: String
    @State private var useCustomPath: Bool
    @State private var customPath: String
    @State private var onvifDeviceURL: String
    @State private var onvifMainURL: String
    @State private var onvifSubURL: String
    @State private var previewStream: CameraStream
    @State private var errorText: String?

    init(seed: CameraEditorSeed, store: CameraStore) {
        self.seed = seed
        _store = ObservedObject(wrappedValue: store)
        let existing = seed.config
        let brand = existing?.brand ?? .hikvision
        _configID = State(initialValue: existing?.id ?? UUID())
        _name = State(initialValue: existing?.name ?? seed.name ?? "")
        _brand = State(initialValue: brand)
        _host = State(initialValue: existing?.host ?? seed.host)
        let initialPort = existing?.port ?? (seed.port > 0 ? seed.port : brand.defaultPort)
        _portText = State(initialValue: String(initialPort))
        _channelText = State(initialValue: String(existing?.channel ?? 1))
        _username = State(initialValue: existing?.username ?? brand.defaultUsername)
        let savedPassword: String
        if let existing {
            savedPassword = CameraKeychain.load(host: existing.host, port: existing.port,
                                                username: existing.username) ?? ""
        } else {
            savedPassword = ""
        }
        _password = State(initialValue: savedPassword)
        let custom = existing?.useCustomPath ?? (brand == .custom)
        _useCustomPath = State(initialValue: custom)
        _customPath = State(initialValue: existing?.customPath ?? "")
        _onvifDeviceURL = State(initialValue: existing?.onvifDeviceURL ?? "")
        _onvifMainURL = State(initialValue: existing?.onvifMainURL ?? "")
        _onvifSubURL = State(initialValue: existing?.onvifSubURL ?? "")
        let hasSub = existing?.hasSubstream ?? brand.supportsSubstream
        _previewStream = State(initialValue: hasSub ? .sub : .main)
    }

    private var parsedPort: Int {
        Int(portText.trimmingCharacters(in: .whitespaces)) ?? 0
    }

    private var parsedChannel: Int {
        Int(channelText.trimmingCharacters(in: .whitespaces)) ?? 0
    }

    private var trimmedOnvifMain: String {
        onvifMainURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var trimmedOnvifSub: String {
        onvifSubURL.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var currentHasSubstream: Bool {
        if brand == .onvif { return !trimmedOnvifSub.isEmpty }
        return brand.supportsSubstream
    }

    private var currentConfig: CameraConfig {
        let deviceURL = onvifDeviceURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return CameraConfig(id: configID, name: name, brand: brand,
                            host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                            port: parsedPort, channel: max(1, parsedChannel),
                            username: username.trimmingCharacters(in: .whitespaces),
                            useCustomPath: useCustomPath, customPath: customPath,
                            onvifDeviceURL: brand == .onvif && !deviceURL.isEmpty ? deviceURL : nil,
                            onvifMainURL: brand == .onvif && !trimmedOnvifMain.isEmpty ? trimmedOnvifMain : nil,
                            onvifSubURL: brand == .onvif && !trimmedOnvifSub.isEmpty ? trimmedOnvifSub : nil)
    }

    private var effectivePreviewStream: CameraStream {
        if currentHasSubstream { return previewStream }
        return .main
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    brandSection
                    connectionSection
                    pathSection
                    HStack {
                        AppButton(title: "保存摄像头", symbol: "checkmark", style: .filled) {
                            save()
                        }
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(AppBackground())
            .navigationTitle(seed.config == nil ? "添加摄像头" : "编辑摄像头")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                        .font(AppType.label)
                        .foregroundStyle(Color.appAccent)
                }
            }
        }
        .appDialog(
            title: "无法保存",
            message: errorText ?? "",
            isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            ),
            actions: [AppDialogAction(title: "好") { errorText = nil }]
        )
    }

    private var brandSection: some View {
        AppGlassSection("品牌与地址", footer: brand.note) {
            VStack(alignment: .leading, spacing: 12) {
                Menu {
                    ForEach(CameraBrand.allCases.filter { $0 != .onvif }) { option in
                        Button {
                            selectBrand(option)
                        } label: {
                            if option == brand {
                                Label(option.title, systemImage: "checkmark")
                            } else {
                                Text(option.title)
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "camera")
                            .font(.system(size: 20))
                            .foregroundStyle(Color.appSecondaryLabel)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("品牌")
                                .font(AppType.labelSmall)
                                .foregroundStyle(Color.appSecondaryLabel)
                            Text(brand.title)
                                .font(AppType.body)
                                .foregroundStyle(Color.appLabel)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.appSecondaryLabel)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 56)
                    .background(Color.appCardTop, in: RoundedRectangle(cornerRadius: AppShape.small))
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("选择摄像头品牌")

                AppFilledField(label: "名称（可空）", placeholder: "例如 门口摄像头", text: $name)
                AppFilledField(label: "主机 IP / 主机名", placeholder: "192.168.1.10",
                              text: $host, keyboard: .numbersAndPunctuation, mono: true)
                if brand == .onvif {
                    Text("ONVIF 自动获取端口、通道和路径。改选品牌可手动填写。")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                } else {
                    HStack(spacing: 12) {
                        AppFilledField(label: "端口", placeholder: "554", text: $portText,
                                      keyboard: .numberPad, mono: true)
                        AppFilledField(label: "通道", placeholder: "1", text: $channelText,
                                      keyboard: .numberPad, mono: true)
                    }
                    if brand == .custom || brand.supportsSubstream {
                        HStack(spacing: 8) {
                            Text("预览码流")
                                .font(AppType.label)
                                .foregroundStyle(Color.appSecondaryLabel)
                            Spacer(minLength: 8)
                            ForEach(CameraStream.allCases, id: \.self) { stream in
                                AppChip(title: stream.title, selected: effectivePreviewStream == stream) {
                                    previewStream = stream
                                }
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                }
            }
        }
    }

    private var connectionSection: some View {
        AppGlassSection("账号与密码", footer: "密码仅存本机钥匙串。\(brand.passwordHint)。") {
            VStack(alignment: .leading, spacing: 12) {
                AppFilledField(label: "账号", placeholder: brand.defaultUsername, text: $username)
                AppFilledField(label: "密码", placeholder: brand.passwordHint,
                              text: $password, secure: true)
            }
        }
    }

    @ViewBuilder
    private var pathSection: some View {
        if brand == .onvif {
            AppGlassSection("ONVIF 地址", footer: "修改 IP、账号或密码后仍沿用此路径。") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(effectivePreviewStream == .main ? "主码流地址" : "子码流地址")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                    Text(CameraURLBuilder.maskedURLString(for: currentConfig,
                                                         stream: effectivePreviewStream))
                        .font(AppType.mono)
                        .foregroundStyle(Color.appLabel)
                        .fixedSize(horizontal: false, vertical: true)
                    if !onvifDeviceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("设备服务：\(onvifDeviceURL)")
                            .font(AppType.labelSmall)
                            .foregroundStyle(Color.appSecondaryLabel)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else {
            manualPathSection
        }
    }

    private var manualPathSection: some View {
        AppGlassSection("路径预览", footer: "账号和密码中的特殊字符会自动编码。") {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(effectivePreviewStream == .main ? "主码流地址" : "子码流地址")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                    Text(CameraURLBuilder.maskedURLString(for: currentConfig,
                                                         stream: effectivePreviewStream))
                        .font(AppType.mono)
                        .foregroundStyle(Color.appLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自定义路径")
                            .font(AppType.body)
                            .foregroundStyle(Color.appLabel)
                        Text("品牌路径不对或老固件时手动填写")
                            .font(AppType.labelSmall)
                            .foregroundStyle(Color.appSecondaryLabel)
                    }
                    Spacer(minLength: 8)
                    AppSwitch(isOn: Binding(
                        get: { useCustomPath || brand == .custom },
                        set: { newValue in
                            guard brand != .custom else { return }
                            useCustomPath = newValue
                            if newValue && customPath.trimmingCharacters(in: .whitespaces).isEmpty {
                                customPath = brand.defaultPath(channel: max(1, parsedChannel),
                                                               stream: effectivePreviewStream) ?? "/"
                            }
                        }
                    ))
                    .disabled(brand == .custom)
                    .accessibilityLabel("自定义路径")
                }
                if useCustomPath || brand == .custom {
                    AppFilledField(label: "路径 / 查询参数",
                                  placeholder: "/Streaming/Channels/101",
                                  text: $customPath, keyboard: .asciiCapable, mono: true)
                } else if let path = brand.defaultPath(channel: max(1, parsedChannel),
                                                       stream: effectivePreviewStream) {
                    Text("自动路径：\(path)")
                        .font(AppType.mono)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func selectBrand(_ option: CameraBrand) {
        let oldBrand = brand
        let oldDefault = brand.defaultPort
        let oldUser = brand.defaultUsername
        brand = option
        if portText.trimmingCharacters(in: .whitespaces).isEmpty
            || portText == String(oldDefault) {
            portText = String(option.defaultPort)
        }
        if username.trimmingCharacters(in: .whitespaces).isEmpty || username == oldUser {
            username = option.defaultUsername
        }
        if !option.supportsSubstream {
            previewStream = .main
        } else {
            previewStream = .sub
        }
        if oldBrand == .onvif && option != .onvif {
            onvifDeviceURL = ""
            onvifMainURL = ""
            onvifSubURL = ""
        }
        if option == .custom {
            useCustomPath = true
            if customPath.trimmingCharacters(in: .whitespaces).isEmpty {
                customPath = "/"
            }
        } else if oldBrand == .custom {
            useCustomPath = false
            if customPath == "/" { customPath = "" }
        }
    }

    private func save() {
        let config = currentConfig
        if let error = store.save(config, password: password, previous: seed.config) {
            errorText = error
            return
        }
        dismiss()
    }
}

// MARK: - 预览

private struct CameraPreviewView: View {
    let config: CameraConfig
    let onBack: () -> Void
    let onEdit: () -> Void

    @State private var stream: CameraStream
    @State private var didFallback = false
    @State private var notice: String?
    @State private var showFullScreen = false

    init(config: CameraConfig, onBack: @escaping () -> Void, onEdit: @escaping () -> Void) {
        self.config = config
        self.onBack = onBack
        self.onEdit = onEdit
        _stream = State(initialValue: config.hasSubstream ? .sub : .main)
    }

    var body: some View {
        VStack(spacing: 0) {
            CameraPlaybackPane(config: config, stream: stream,
                               isActive: !showFullScreen, onFailure: handleFailure)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .background(Color.black)
                .clipped()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    if let notice {
                        AppToast(text: notice)
                    }
                    AppSection("摄像头") {
                        AppRow("名称") {
                            Text(config.name)
                                .font(AppType.body)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        AppDivider()
                        AppRow("地址") {
                            Text(config.endpoint)
                                .font(AppType.mono)
                                .foregroundStyle(Color.appSecondaryLabel)
                        }
                        AppDivider()
                        AppRow(config.brand == .onvif ? "连接方式" : "品牌 / 通道") {
                            Text(config.brand == .onvif
                                 ? "ONVIF 自动 · \(config.hasSubstream ? "主/子码流" : "单码流")"
                                 : "\(config.brand.title) · 通道 \(config.channel)")
                                .font(AppType.body)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(1)
                        }
                    }
                    AppGlassSection("码流", footer: streamTip) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                ForEach(CameraStream.allCases, id: \.self) { option in
                                    AppChip(title: option.title, selected: stream == option) {
                                        selectStream(option)
                                    }
                                    .disabled(option == .sub && !config.hasSubstream)
                                    .opacity(option == .sub && !config.hasSubstream ? 0.38 : 1)
                                }
                            }
                            Text(CameraURLBuilder.maskedURLString(for: config, stream: stream))
                                .font(AppType.mono)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 10) {
                                AppButton(title: "全屏", symbol: "arrow.up.left.and.arrow.down.right",
                                         style: .filled) {
                                    showFullScreen = true
                                }
                                AppButton(title: "编辑", symbol: "pencil", style: .tonal) {
                                    onEdit()
                                }
                                Spacer(minLength: 0)
                            }
                        }
                    }
                    Text(config.brand.note)
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, 16)
                .padding(.top, 14)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .navigationTitle(config.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(Color.appBackground, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    onBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .foregroundStyle(Color.appAccent)
                }
                .accessibilityLabel("返回摄像头列表")
            }
        }
        .fullScreenCover(isPresented: $showFullScreen) {
            CameraFullScreenView(config: config, onClose: { showFullScreen = false })
        }
    }

    private var streamTip: String {
        if !config.hasSubstream {
            return "预览和全屏均使用主码流。"
        }
        return "预览默认子码流；全屏或子码流不可用时切换到主码流。"
    }

    private func selectStream(_ option: CameraStream) {
        guard option != stream else { return }
        if option == .sub && !config.hasSubstream { return }
        stream = option
        if option == .main { didFallback = true }
        notice = nil
    }

    private func handleFailure(_ failure: CameraPlaybackFailure) {
        guard stream == .sub, config.hasSubstream, !didFallback else { return }
        guard failure == .notFound || failure == .unsupported else { return }
        didFallback = true
        stream = .main
        notice = "子码流不可用（\(failure.title)），已自动切换到主码流。"
    }
}

// MARK: - 全屏

private struct CameraFullScreenView: View {
    let config: CameraConfig
    let onClose: () -> Void

    @State private var stream: CameraStream = .main
    @State private var didFallback = false
    @State private var notice: String?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPlaybackPane(config: config, stream: stream, onFailure: handleFailure)
                .ignoresSafeArea()
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(config.name)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text("全屏 · \(stream.title)")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.72))
                    }
                    Spacer(minLength: 8)
                    Button {
                        onClose()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.appLabel)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(Color.appCardRaised))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("退出全屏")
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                Spacer()
                if let notice {
                    Text(notice)
                        .font(AppType.label)
                        .foregroundStyle(Color.appLabel)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.appCardRaised))
                        .padding(.bottom, 24)
                }
            }
        }
        .statusBarHidden(true)
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
        .onDisappear { UIApplication.shared.isIdleTimerDisabled = false }
    }

    private func handleFailure(_ failure: CameraPlaybackFailure) {
        guard stream == .main, config.hasSubstream, !didFallback else { return }
        guard failure == .notFound || failure == .unsupported else { return }
        didFallback = true
        stream = .sub
        notice = "主码流不可用（\(failure.title)），已切换到子码流。"
    }
}

// MARK: - 播放面板

private struct CameraPlaybackPane: View {
    let config: CameraConfig
    let stream: CameraStream
    var isActive: Bool = true
    var onFailure: ((CameraPlaybackFailure) -> Void)?

    @StateObject private var player = RTSPPlayerModel()
    @State private var localFailure: CameraPlaybackFailure?
    @State private var localDetail: String?
    @State private var retryToken = 0
    @State private var notified = false

    private var activeFailure: CameraPlaybackFailure? {
        if let localFailure { return localFailure }
        if player.state == .failed {
            return RTSPPlayerModel.mapFailure(player.failure)
        }
        return nil
    }

    private var activeDetail: String? {
        localDetail ?? player.detail
    }

    var body: some View {
        ZStack {
            Color.black
            RTSPCanvasRepresentable(canvas: player.canvas)
                .opacity(activeFailure == nil ? 1 : 0.18)
            if let failure = activeFailure {
                failureOverlay(failure)
            } else if player.state != .playing {
                VStack(spacing: 10) {
                    ProgressView()
                        .tint(.white)
                    Text(player.state == .stopped ? "已停止" : "正在连接 \(stream.title)…")
                        .font(AppType.label)
                        .foregroundStyle(.white.opacity(0.9))
                }
                .padding(16)
            }
        }
        .task(id: "\(config.id.uuidString)|\(stream.rawValue)|\(retryToken)|\(isActive)") {
            await startPlayback()
        }
        .onChange(of: player.failureSerial) { _, _ in
            guard player.state == .failed else { return }
            localFailure = RTSPPlayerModel.mapFailure(player.failure)
            localDetail = player.detail
            reportOnce()
        }
        .onDisappear {
            player.stop()
        }
    }

    private func failureOverlay(_ failure: CameraPlaybackFailure) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 28))
                .foregroundStyle(Color.appError)
            Text(failure.title)
                .font(AppType.title)
                .foregroundStyle(.white)
            Text(failure.message(host: config.host, port: config.port,
                                 stream: stream, detail: activeDetail))
                .font(AppType.label)
                .foregroundStyle(.white.opacity(0.82))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            AppButton(title: "重试", symbol: "arrow.clockwise", style: .filled) {
                retryToken += 1
            }
            .padding(.top, 4)
        }
        .padding(20)
        .frame(maxWidth: 420)
    }

    private func startPlayback() async {
        player.stop()
        localFailure = nil
        localDetail = nil
        notified = false
        guard isActive else { return }

        guard let password = CameraKeychain.load(host: config.host, port: config.port,
                                                 username: config.username),
              !password.isEmpty else {
            localFailure = .missingPassword
            reportOnce()
            return
        }
        guard let url = CameraURLBuilder.urlString(for: config, stream: stream,
                                                   password: password) else {
            localFailure = .unknown
            localDetail = "路径为空"
            reportOnce()
            return
        }

        // IPv4 字面量先做 TCP 预检，端口不通/不可达不用等 FFmpeg 超时。
        if let port = UInt16(exactly: config.port), SmbStore.isIPv4Literal(config.host) {
            let outcome = await PortProbe.check(host: config.host, port: port, timeout: 4)
            if Task.isCancelled { return }
            switch outcome {
            case .refused:
                localFailure = .port
                localDetail = "TCP 端口拒绝连接"
                reportOnce()
                return
            case .timeout:
                localFailure = .timeout
                reportOnce()
                return
            case .unreachable:
                localFailure = .network
                localDetail = "主机不可达"
                reportOnce()
                return
            case .open, .failed:
                break
            }
        }
        if Task.isCancelled { return }
        player.start(urlString: url, timeout: 10)
    }

    private func reportOnce() {
        guard !notified, let failure = activeFailure else { return }
        notified = true
        onFailure?(failure)
    }
}
