import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - RTSP 监控摄像头界面（MD3）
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
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Primary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        editorSeed = CameraEditorSeed(config: nil, host: "", port: 554)
                    } label: {
                        Image(systemName: "plus")
                            .foregroundStyle(Color.md3Primary)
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
        .md3Dialog(
            title: "删除摄像头",
            message: pendingDelete.map {
                "删除「\($0.name)」和本机保存的密码？不会影响摄像头本身。"
            } ?? "",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            actions: [
                MDDialogAction(title: "取消") { pendingDelete = nil },
                MDDialogAction(title: "删除", destructive: true) {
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
                introCard
                discoverySection
                HStack(spacing: 10) {
                    MDButton(title: discovery.isScanning ? "停止扫描" : (discovery.didScan ? "重新发现" : "发现摄像头"),
                             symbol: discovery.isScanning ? "stop.fill" : "dot.radiowaves.left.and.right",
                             style: .filled) {
                        if discovery.isScanning { discovery.stopScan() } else { discovery.startScan() }
                    }
                    Spacer(minLength: 0)
                }
                MDSection("摄像头", footer: store.cameras.isEmpty ? nil : "点摄像头进入预览（默认子码流）；长按可编辑或删除。") {
                    if store.cameras.isEmpty {
                        MDRow("还没有添加摄像头", symbol: "video") { EmptyView() }
                    } else {
                        ForEach(Array(store.cameras.enumerated()), id: \.element.id) { index, config in
                            if index > 0 { MDDivider() }
                            Button {
                                onOpen(config)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: "video.fill")
                                        .font(.system(size: 22))
                                        .foregroundStyle(Color.md3Primary)
                                        .frame(width: 28)
                                        .accessibilityHidden(true)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(config.name)
                                            .font(MDType.body)
                                            .foregroundStyle(Color.md3OnSurface)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(config.summary)
                                            .font(MDType.labelSmall)
                                            .foregroundStyle(Color.md3OnSurfaceVariant)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                    Spacer(minLength: 8)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                        .accessibilityHidden(true)
                                }
                                .padding(.horizontal, 16)
                                .frame(minHeight: 60)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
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
                HStack {
                    MDButton(title: "添加摄像头", symbol: "plus", style: .filled) {
                        onAdd()
                    }
                    Spacer(minLength: 0)
                }
                MDSection("地址说明", footer: "RTSP 默认端口 554（Foscam 常用 88）。小米/米家现行机型没有 RTSP/ONVIF，无法直接连接；萤石密码是机身标签验证码；乐橙需先在 App/网页开启本地访问；Tapo 需先在 Tapo App 创建摄像头账户。") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("播放复用 App 已内置的 FFmpeg 解码，不额外引入播放器。密码只保存在本机 Keychain，不进日志。")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                        Text("只连接你自己确认添加的设备；不批量试密码、不扫全网默认口令。")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(16)
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 28)
        }
    }

    private var discoverySection: some View {
        MDSection("发现摄像头", footer: discoveryFooter) {
            VStack(alignment: .leading, spacing: 0) {
                if discovery.isScanning {
                    HStack(spacing: 12) {
                        ProgressView().tint(Color.md3Primary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("正在发现摄像头…")
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurface)
                            Text(discovery.stage.isEmpty ? "本机网段 ONVIF 单播探测 + 554/88 端口扫描" : discovery.stage)
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .lineLimit(2)
                            if !discovery.networkSummary.isEmpty {
                                Text(discovery.networkSummary)
                                    .font(MDType.labelSmall)
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                    .lineLimit(1)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                    if discovery.progress > 0 {
                        ProgressView(value: discovery.progress)
                            .tint(Color.md3Primary)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)
                    }
                } else if discovery.devices.isEmpty {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: discovery.permissionDenied ? "wifi.exclamationmark" : "video")
                            .font(.system(size: 22))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .frame(width: 28)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(discoveryEmptyTitle)
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurface)
                            if let message = discovery.statusMessage, !message.isEmpty {
                                Text(message)
                                    .font(MDType.labelSmall)
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("点「发现摄像头」扫描同一 Wi-Fi 下的 ONVIF 摄像头，点选后只需填账号密码。")
                                    .font(MDType.labelSmall)
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if discovery.permissionDenied {
                                MDButton(title: "打开系统设置", symbol: "gearshape", style: .tonal) {
                                    if let url = URL(string: UIApplication.openSettingsURLString) {
                                        UIApplication.shared.open(url)
                                    }
                                }
                                .padding(.top, 4)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(16)
                } else {
                    ForEach(Array(discovery.devices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { MDDivider() }
                        Button {
                            onSelectDiscovered(device)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: device.hasONVIF ? "video.fill" : "video")
                                    .font(.system(size: 22))
                                    .foregroundStyle(Color.md3Primary)
                                    .frame(width: 28)
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.displayName)
                                        .font(MDType.body)
                                        .foregroundStyle(Color.md3OnSurface)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text(device.subtitle)
                                        .font(MDType.labelSmall)
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                Spacer(minLength: 8)
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                    .accessibilityHidden(true)
                            }
                            .padding(.horizontal, 16)
                            .frame(minHeight: 60)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(device.displayName)，\(device.subtitle)")
                        .accessibilityHint("填写账号密码，通过 ONVIF 自动获取地址并预览")
                    }
                    if let message = discovery.statusMessage, !message.isEmpty {
                        MDDivider()
                        VStack(alignment: .leading, spacing: 6) {
                            Text(message)
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                            if discovery.permissionDenied {
                                MDButton(title: "打开系统设置", symbol: "gearshape", style: .tonal) {
                                    if let url = URL(string: UIApplication.openSettingsURLString) {
                                        UIApplication.shared.open(url)
                                    }
                                }
                            }
                        }
                        .padding(16)
                    }
                }
            }
        }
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

    private var discoveryFooter: String {
        if discovery.isScanning {
            return "先扫 554/88 端口预热局域网，再逐 IP 并发单播 ONVIF Probe（UDP 3702）为主，组播试发为辅；没有组播权限不影响单播探测。"
        }
        if !discovery.devices.isEmpty {
            if let message = discovery.statusMessage, !message.isEmpty { return message }
            return "按 IP 合并 ONVIF 单播/组播与 554/88 端口扫描；点摄像头只需填账号密码，自动通过 ONVIF 获取主/子码流地址。名字缺失时显示 IP；小米/米家现行机型没有 ONVIF/RTSP，无法发现或播放。"
        }
        if !discovery.didScan {
            return "本机网段逐 IP 并发单播 ONVIF Probe（UDP 3702）为主，组播试发为辅（无组播权限时不报错），554/88 端口扫描兜底；点选后只需填账号密码，ONVIF 自动拿流地址。小米/米家现行机型没有 ONVIF/RTSP，无法自动发现。"
        }
        return "ONVIF 单播探测不需要组播权限；组播只作试发，端口扫描兜底。只连接你自己确认添加的摄像头，不批量试密码。"
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.md3PrimaryContainer)
                    Image(systemName: "video")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.md3OnPrimaryContainer)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("RTSP 监控")
                        .font(MDType.title)
                        .foregroundStyle(Color.md3OnSurface)
                    Text("ONVIF 发现免输 IP，或按品牌自动拼地址；预览默认子码流、全屏切主码流")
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
                        MDButton(title: "保存摄像头", symbol: "checkmark", style: .filled) {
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
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("取消") { dismiss() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Primary)
                }
            }
        }
        .md3Dialog(
            title: "无法保存",
            message: errorText ?? "",
            isPresented: Binding(
                get: { errorText != nil },
                set: { if !$0 { errorText = nil } }
            ),
            actions: [MDDialogAction(title: "好") { errorText = nil }]
        )
    }

    private var brandSection: some View {
        MDSection("品牌与地址", footer: brand.note) {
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
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("品牌")
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                            Text(brand.title)
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurface)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                    .padding(.horizontal, 16)
                    .frame(minHeight: 56)
                    .background(Color.md3ContainerHighest)
                    .contentShape(Rectangle())
                }
                .accessibilityLabel("选择摄像头品牌")
                .padding(.top, 12)

                MDFilledField(label: "名称（可空）", placeholder: "例如 门口摄像头", text: $name)
                MDFilledField(label: "主机 IP / 主机名", placeholder: "192.168.1.10",
                              text: $host, keyboard: .numbersAndPunctuation, mono: true)
                if brand == .onvif {
                    Text("端口、通道和码流路径由 ONVIF 自动获取；要手改请在上方改选品牌。")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 4)
                } else {
                    HStack(spacing: 12) {
                        MDFilledField(label: "端口", placeholder: "554", text: $portText,
                                      keyboard: .numberPad, mono: true)
                        MDFilledField(label: "通道", placeholder: "1", text: $channelText,
                                      keyboard: .numberPad, mono: true)
                    }
                    if brand == .custom || brand.supportsSubstream {
                        HStack(spacing: 8) {
                            Text("预览码流")
                                .font(MDType.label)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                            Spacer(minLength: 8)
                            ForEach(CameraStream.allCases, id: \.self) { stream in
                                MDChip(title: stream.title, selected: effectivePreviewStream == stream) {
                                    previewStream = stream
                                }
                            }
                        }
                        .padding(.horizontal, 4)
                    }
                }
            }
            .padding(.bottom, 12)
        }
    }

    private var connectionSection: some View {
        MDSection("账号与密码", footer: "密码只保存到 Keychain，不写进 UserDefaults、日志或界面预览。\(brand.passwordHint)。") {
            VStack(alignment: .leading, spacing: 12) {
                MDFilledField(label: "账号", placeholder: brand.defaultUsername, text: $username)
                MDFilledField(label: "密码", placeholder: brand.passwordHint,
                              text: $password, secure: true)
            }
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private var pathSection: some View {
        if brand == .onvif {
            MDSection("ONVIF 地址", footer: "由摄像头 ONVIF GetProfiles / GetStreamUri 自动获取；修改 IP、账号或密码后仍按这个路径拼接。") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(effectivePreviewStream == .main ? "主码流地址" : "子码流地址")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    Text(CameraURLBuilder.maskedURLString(for: currentConfig,
                                                         stream: effectivePreviewStream))
                        .font(MDType.mono)
                        .foregroundStyle(Color.md3OnSurface)
                        .fixedSize(horizontal: false, vertical: true)
                    if !onvifDeviceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("设备服务：\(onvifDeviceURL)")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(16)
            }
        } else {
            manualPathSection
        }
    }

    private var manualPathSection: some View {
        MDSection("路径预览", footer: "地址里的账号密码会自动做百分号编码（@ : / # % 等不会拼坏地址）。") {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(effectivePreviewStream == .main ? "主码流地址" : "子码流地址")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    Text(CameraURLBuilder.maskedURLString(for: currentConfig,
                                                         stream: effectivePreviewStream))
                        .font(MDType.mono)
                        .foregroundStyle(Color.md3OnSurface)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("自定义路径")
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurface)
                        Text("品牌路径不对或老固件时手动填写")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                    Spacer(minLength: 8)
                    MDSwitch(isOn: Binding(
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
                    MDFilledField(label: "路径 / 查询参数",
                                  placeholder: "/Streaming/Channels/101",
                                  text: $customPath, keyboard: .asciiCapable, mono: true)
                } else if let path = brand.defaultPath(channel: max(1, parsedChannel),
                                                       stream: effectivePreviewStream) {
                    Text("自动路径：\(path)")
                        .font(MDType.mono)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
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
                        MDToast(text: notice)
                    }
                    MDSection("摄像头") {
                        MDRow("名称") {
                            Text(config.name)
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        MDDivider()
                        MDRow("地址") {
                            Text(config.endpoint)
                                .font(MDType.mono)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                        }
                        MDDivider()
                        MDRow(config.brand == .onvif ? "连接方式" : "品牌 / 通道") {
                            Text(config.brand == .onvif
                                 ? "ONVIF 自动 · \(config.hasSubstream ? "主/子码流" : "单码流")"
                                 : "\(config.brand.title) · 通道 \(config.channel)")
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .lineLimit(1)
                        }
                    }
                    MDSection("码流", footer: streamTip) {
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 8) {
                                ForEach(CameraStream.allCases, id: \.self) { option in
                                    MDChip(title: option.title, selected: stream == option) {
                                        selectStream(option)
                                    }
                                    .disabled(option == .sub && !config.hasSubstream)
                                    .opacity(option == .sub && !config.hasSubstream ? 0.38 : 1)
                                }
                            }
                            Text(CameraURLBuilder.maskedURLString(for: config, stream: stream))
                                .font(MDType.mono)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .fixedSize(horizontal: false, vertical: true)
                            HStack(spacing: 10) {
                                MDButton(title: "全屏（主码流）", symbol: "arrow.up.left.and.arrow.down.right",
                                         style: .filled) {
                                    showFullScreen = true
                                }
                                MDButton(title: "编辑", symbol: "pencil", style: .tonal) {
                                    onEdit()
                                }
                                Spacer(minLength: 0)
                            }
                        }
                        .padding(16)
                    }
                    Text(config.brand.note)
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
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
        .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    onBack()
                } label: {
                    Image(systemName: "chevron.left")
                        .foregroundStyle(Color.md3Primary)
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
            return config.brand == .onvif
                ? "摄像头只返回了一条视频流；预览和全屏都走主码流。"
                : "这个品牌只用一条码流；预览和全屏都走主码流。"
        }
        return "预览默认子码流省带宽；全屏切主码流。子码流不存在会自动回退主码流。"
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
                            .foregroundStyle(Color.md3OnSurface)
                            .frame(width: 38, height: 38)
                            .background(Circle().fill(Color.md3ContainerHigh))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("退出全屏")
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                Spacer()
                if let notice {
                    Text(notice)
                        .font(MDType.label)
                        .foregroundStyle(Color.md3OnSurface)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color.md3ContainerHigh))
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
                        .font(MDType.label)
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
                .foregroundStyle(Color.md3Error)
            Text(failure.title)
                .font(MDType.title)
                .foregroundStyle(.white)
            Text(failure.message(host: config.host, port: config.port,
                                 stream: stream, detail: activeDetail))
                .font(MDType.label)
                .foregroundStyle(.white.opacity(0.82))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            MDButton(title: "重试", symbol: "arrow.clockwise", style: .filled) {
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
