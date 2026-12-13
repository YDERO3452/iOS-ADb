import SwiftUI
import PhotosUI
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {

    @ObservedObject var model: CastModel
    @ObservedObject var adb: AdbModel

    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showPicker = false
    @State private var showDiagnostics = false
    /// 同一个视图上挂多个 .fileImporter 会互相压制，这里合并成一个
    private enum PickerIntent { case audio, subtitle }
    @State private var pickerIntent: PickerIntent?
    @State private var showURLSheet = false
    @State private var showWebDAV = false
    @State private var showQueue = false
    @State private var showControl = false
    @Environment(\.dismiss) private var dismiss
    @State private var showTargets = false
    @State private var confirmStopOthers = false
    @State private var showSources = false
    /// 迷你播放条封面：缓存成缩略图，避免每次 body 重算都在主线程解原图
    @State private var miniThumbnail: UIImage?

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    header
                    if model.permissionDenied {
                        permissionBanner
                    }

                    VStack(alignment: .leading, spacing: 16) {
                        deviceSection

                        if model.isCasting {
                            castingBar
                                .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                    .animation(.easeOut(duration: 0.25), value: model.isCasting)
                }
                .padding(.horizontal, 18)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(AppBackground())
            .toolbar(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .bottom, spacing: 0) { bottomBar }
            .overlay(alignment: .top) { toastView }
            .onChange(of: model.isCasting) { _, casting in
                if casting { showControl = true }
            }
            .fullScreenCover(isPresented: $showControl) {
                CastingView(model: model)
            }
        }
        .sheet(isPresented: $showTargets) {
            TargetPickerSheet(model: model)
        }
        .md3Menu(title: "选择来源", isPresented: $showSources, items: [
            MDDialogAction(title: "音乐") { openAfterMenu { pickerIntent = .audio } },
            MDDialogAction(title: "网页链接") { openAfterMenu { showURLSheet = true } },
            MDDialogAction(title: "WebDAV") { openAfterMenu { showWebDAV = true } },
            MDDialogAction(title: "外挂字幕") { openAfterMenu { pickerIntent = .subtitle } },
            MDDialogAction(title: "取消") { }
        ])
.md3Dialog(
            title: "停止其他设备上的投屏？",
            message: "这会向同一 Wi-Fi 下除你正在投的设备之外的所有可控制电视/音箱发送停止指令，别人正在看的内容会被打断。只有走 DLNA 投的内容能停，AirPlay/Chromecast/厂商投屏和电视自带播放器不在控制范围内。只在你自己的网络、且确认没人在用时再操作。",
            isPresented: $confirmStopOthers,
            actions: [
                MDDialogAction(title: "取消") { confirmStopOthers = false },
                MDDialogAction(title: "停止其他设备", destructive: true) {
                    Task { _ = await model.stopOtherDevices() }
                }
            ]
        )
        .sheet(isPresented: $showDiagnostics) {
            DiagnosticsSheet(report: model.report,
                             permissionDenied: model.permissionDenied,
                             stopLog: model.stopOthersLog)
        }
        .sheet(isPresented: $showURLSheet) { URLCastSheet(model: model) }
        .sheet(isPresented: $showWebDAV) { WebDAVSheet(model: model) }
        .sheet(isPresented: $showQueue) { QueueSheet(model: model) }
        .fileImporter(isPresented: Binding(
            get: { pickerIntent != nil },
            set: { if !$0 { pickerIntent = nil } }
        ),
                      allowedContentTypes: pickerIntent == .subtitle ? [.text] : [.audio],
                      allowsMultipleSelection: false) { result in
            let intent = pickerIntent
            pickerIntent = nil
            guard case .success(let urls) = result, let url = urls.first else { return }
            Task {
                switch intent {
                case .audio: await handleLocalFile(url)
                case .subtitle: await model.attachSubtitle(localURL: url)
                case .none: break
                }
            }
        }
        .task {
            model.scanIfNeeded()
            // 首页自己负责 ADB 的发现与历史，别等用户先进控制台才出现设备
            adb.loadHistory()
            adb.startDiscovery()
            adb.startPortScan()
            Task {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                await adb.tryAutoConnect(extraHosts: [])
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            model.refreshForeground()
            adb.refreshNetworkState()
        }
        .photosPicker(isPresented: $showPicker,
                      selection: $pickerItems,
                      maxSelectionCount: 20,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: pickerItems) { _, items in
            guard !items.isEmpty else { return }
            Task { await handlePicker(items); pickerItems = [] }
        }
        .task(id: model.nowPlaying?.id) { await refreshMiniThumbnail() }
        // 切到 ADB 页时不要停掉投屏服务

    }

    // MARK: - 顶部

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Text("投屏")
                    .font(MDType.headline)
                    .foregroundStyle(Color.md3OnSurface)
                Spacer(minLength: 8)
                MDIconAction(model.isScanning ? "stop.circle" : "arrow.clockwise",
                             model.isScanning ? "停止搜索" : "重新搜索设备",
                             tint: Color.md3Primary) {
                    if model.isScanning { model.stopScan() } else { model.scan() }
                }
                MDIconAction("xmark", "关闭投屏") {
                    dismiss()
                }
            }

            HStack(spacing: 7) {
                if model.isScanning {
                    MDIndeterminateBar().frame(width: 40)
                }
                Text(model.subtitle)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(1)
            }
        }
        .padding(.top, 4)
    }

    // MARK: - 设备

    /// 同一台电视既是 DLNA 目标、又是 ADB 设备，按 IP 合成一条，别让用户在两个地方找同一台机器
    private var unifiedDevices: [UnifiedDevice] {
        var map: [String: UnifiedDevice] = [:]

        // 同一 IP 可能有多套渲染器（电视系统 DLNA + 乐播），首页合成一条；
        // 正在投/根设备优先，其余通道仍留在 model.devices 里供停止和诊断使用
        for device in model.devices {
            let casting = model.isCasting && model.nowPlayingDeviceID == device.id
            if var row = map[device.ip] {
                row.castChannelCount += 1
                if device.canCast {
                    if let current = row.cast {
                        if prefer(device, over: current) {
                            row.cast = device
                            row.name = device.name
                            row.model = device.model
                        }
                    } else {
                        row.cast = device
                        row.name = device.name
                        row.model = device.model
                    }
                }
                row.casting = row.casting || casting
                map[device.ip] = row
            } else {
                var row = UnifiedDevice(ip: device.ip, name: device.name, model: device.model,
                                        cast: device.canCast ? device : nil)
                row.castChannelCount = 1
                row.casting = casting
                map[device.ip] = row
            }
        }

        func upsert(_ host: String, _ port: UInt16, _ name: String) {
            if var row = map[host] {
                if row.adbHost == nil { row.adbHost = host; row.adbPort = port }
                if row.name.isEmpty, !name.isEmpty { row.name = name }
                map[host] = row
            } else {
                map[host] = UnifiedDevice(ip: host,
                                          name: name.isEmpty ? host : name,
                                          model: "",
                                          cast: nil,
                                          adbHost: host,
                                          adbPort: port)
            }
        }

        for device in adb.discovered { upsert(device.host, device.port, device.name) }
        for host in adb.probedHosts {
            upsert(host, 5555, host == "127.0.0.1" ? "本机回环" : "")
        }
        // 历史设备不并进投屏设备列表：只显示当前网段真正发现/连接的设备，
        // 否则换 Wi-Fi 后旧 IP 会一直挂在列表里，还带着「离线」标签。
        if let host = adb.connectedHost {
            upsert(host, adb.connectedPort, "")
            map[host]?.adbConnected = true
        }

        // 历史里的设备不一定还开着机：只有当前被发现/连上的才算在线，
        // 否则关机的那台会长期挂在列表里，跟真在线的长得一模一样
        var onlineHosts: Set<String> = Set(model.devices.map(\.ip))
        for device in adb.discovered { onlineHosts.insert(device.host) }
        onlineHosts.formUnion(adb.probedHosts)
        if let host = adb.connectedHost { onlineHosts.insert(host) }
        for key in map.keys { map[key]?.online = onlineHosts.contains(key) }

        func rank(_ row: UnifiedDevice) -> Int {
            if row.adbConnected { return 0 }
            if row.casting { return 1 }
            return row.online ? 2 : 3
        }
        return map.values.sorted {
            if rank($0) != rank($1) { return rank($0) < rank($1) }
            return $0.ip < $1.ip
        }
    }

    /// 同一 IP 的多套渲染器里，正在投的那套最重要，其次是根设备上的（普通投屏走它最稳）
    private func prefer(_ candidate: CastDevice, over current: CastDevice) -> Bool {
        let candidateCasting = model.isCasting && model.nowPlayingDeviceID == candidate.id
        let currentCasting = model.isCasting && model.nowPlayingDeviceID == current.id
        if candidateCasting != currentCasting { return candidateCasting }
        if (candidate.depth == 0) != (current.depth == 0) { return candidate.depth == 0 }
        if (candidate.controlURL != nil) != (current.controlURL != nil) { return candidate.controlURL != nil }
        return false
    }

    private var deviceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("设备")
                    .font(MDType.labelSmall)
                    .tracking(0.6)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                if !unifiedDevices.isEmpty {
                    Text(verbatim: "\(unifiedDevices.count)")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .padding(.horizontal, 7)
                        .frame(height: 20)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.md3ContainerHigh))
                }
                Spacer(minLength: 0)
                if adb.busy {
                    MDIndeterminateBar().frame(width: 40)
                }
            }
            .padding(.leading, 4)

            if unifiedDevices.isEmpty {
                emptyState
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(unifiedDevices.enumerated()), id: \.element.id) { index, row in
                        UnifiedDeviceRow(row: row) {
                            if let device = row.cast {
                                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                                model.selectedDevice = device
                            }
                        } onControl: {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            dismiss()
                            guard let host = row.adbHost else { return }
                            Task {
                                if adb.connectedHost != host {
                                    await adb.connect(host: host, port: row.adbPort)
                                }
                            }
                        }
                        if index < unifiedDevices.count - 1 { MDDivider() }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.md3ContainerLow))
                .animation(.easeInOut(duration: 0.25), value: unifiedDevices.map(\.id))

                if !model.readyDevices.isEmpty {
                    MDTextAction("停止其他设备上的投屏", tint: Color.md3OnSurfaceVariant) {
                        confirmStopOthers = true
                    }
                    .padding(.leading, -12)
                }

                if !model.stopOthersLog.isEmpty {
                    MDTextAction("查看停止诊断日志", tint: Color.md3OnSurfaceVariant) {
                        showDiagnostics = true
                    }
                    .padding(.leading, -12)
                }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: model.isScanning ? "dot.radiowaves.left.and.right" : "tv.and.mediabox")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Color.md3Outline)
                .frame(height: 34)

            Text(model.isScanning ? "正在搜索…" : "还没有发现设备")
                .font(MDType.title)

            if model.isScanning {
                Text("确保电视和手机连在同一个 Wi-Fi")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            } else {
                Text(model.emptyHint ?? "确认电视已开机，并与手机连在同一个 Wi-Fi")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)

                HStack(spacing: 18) {
                    Button("重新搜索") { model.scan() }
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Color.md3Primary)
                    Button("查看诊断") { showDiagnostics = true }
                        .font(.system(size: 13))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                }
                .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
    }

    private var permissionBanner: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "wifi.exclamationmark")
                .font(MDType.title)
                .foregroundStyle(Color.md3OnErrorContainer)
            VStack(alignment: .leading, spacing: 4) {
                Text("没有本地网络权限")
                    .font(MDType.title)
                    .foregroundStyle(Color.md3OnErrorContainer)
                Text("系统不会把局域网里的任何响应交给 App，去设置里允许「本地网络」。")
                    .font(MDType.label)
                    .foregroundStyle(Color.md3OnErrorContainer)
                    .fixedSize(horizontal: false, vertical: true)
                MDTextAction("打开设置", tint: Color.md3Error) {
                    guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                    UIApplication.shared.open(url)
                }
                .padding(.leading, -12)
            }
            Spacer(minLength: 0)
        }
        .padding(16)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.md3ErrorContainer)
        }
    }

    // MARK: - 迷你播放条

    private var castingBar: some View {
        Button {
            showControl = true
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            HStack(spacing: 12) {
                Group {
                    if let image = miniThumbnail {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: model.nowPlaying?.kind == .audio ? "waveform" : "play.rectangle")
                            .font(.system(size: 17))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                }
                .frame(width: 40, height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.md3ContainerHigh))

                VStack(alignment: .leading, spacing: 2) {
                    Text(model.nowPlaying?.title ?? "正在投屏")
                        .font(MDType.title)
                        .lineLimit(1)
                    Text("\(model.transport.label) · \(model.playingDevice?.name ?? "")")
                        .font(.system(size: 11.5))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Text("控制")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Color.md3Primary)
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.md3Primary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressScaleStyle())
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.md3Container)
        }
    }

    private var ready: Bool { model.selectedDevice?.isReady == true }
    private var readyTint: Color {
        ready ? Color.md3Primary : Color.md3OnSurfaceVariant
    }

    private var targetSummary: String {
        let count = model.targetDevices.count
        guard let device = model.selectedDevice else { return "选择投屏设备" }
        if count > 1 { return "投到 \(device.name) 等 \(count) 台" }
        return "投到 \(device.name)"
    }

    private func refreshMiniThumbnail() async {
        guard let item = model.nowPlaying, item.kind == .photo else {
            miniThumbnail = nil
            return
        }
        let url = item.fileURL
        let image = await Task.detached(priority: .userInitiated) {
            ImageDownsample.image(url: url, maxPixel: 320)
        }.value
        guard model.nowPlaying?.id == item.id else { return }
        miniThumbnail = image
    }

    // MARK: - 底部操作

    private var bottomBar: some View {
        VStack(spacing: 10) {
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                showTargets = true
            } label: {
                HStack(spacing: 5) {
                    Circle()
                        .fill(model.selectedDevice == nil
                              ? Color.md3Outline
                              : Color.md3Primary)
                        .frame(width: 6, height: 6)
                    Text(targetSummary)
                        .font(MDType.label)
                        .foregroundStyle(model.selectedDevice == nil
                                         ? Color.md3OnSurfaceVariant : Color.md3OnSurface)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Color.md3Outline)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.devices.isEmpty)

            HStack(spacing: 8) {
                Button {
                    showPicker = true
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 14, weight: .medium))
                        Text(model.isPreparing
                             ? "转换中 \(Int(model.prepareFraction * 100))%"
                             : (model.isBusy ? "正在连接…" : "选择照片或视频"))
                            .font(MDType.bodyStrong)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .foregroundStyle(ready ? Color.md3OnPrimary : Color.md3OnSurfaceVariant)
                    .background {
                        RoundedRectangle(cornerRadius: 24, style: .continuous)
                            .fill(ready
                                  ? AnyShapeStyle(Color.md3Primary)
                                  : AnyShapeStyle(Color.md3ContainerHigh))
                    }
                }
                .buttonStyle(.plain)
                .disabled(!ready || model.isBusy)
                .opacity(model.isBusy ? 0.6 : 1)

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    showSources = true
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .frame(width: 48, height: 48)
                        .background {
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .fill(Color.md3ContainerHigh)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("更多来源")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .background(
            Color.md3Surface
                .overlay(alignment: .top) {
                    Rectangle().fill(Color.md3Outline.opacity(0.15)).frame(height: 1)
                }
                .ignoresSafeArea(edges: .bottom)
        )
    }

    // MARK: - 顶部提示

    private var toastView: some View {
        VStack {
            if let toast = model.toast {
                Text(toast)
                    .font(MDType.body)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Color.md3OnSurface)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.md3ContainerHigh)
                            .overlay {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(Color.md3Outline.opacity(0.18), lineWidth: 1)
                            }
                    }
                    .padding(.horizontal, 24)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
            Spacer(minLength: 0)
        }
        .animation(.easeOut(duration: 0.2), value: model.toast)
        .allowsHitTesting(false)
    }

    private func openAfterMenu(_ action: @escaping () -> Void) {
        Task {
            try? await Task.sleep(nanoseconds: 350_000_000)
            action()
        }
    }

    private func handlePicker(_ items: [PhotosPickerItem]) async {
        guard !items.isEmpty else { return }
        let loaded = await model.importPicked(items)
        guard !loaded.isEmpty else {
            model.show("读取文件失败，换一个试试")
            return
        }
        let others = loaded.count - 1
        model.enqueue(loaded)
        if let first = loaded.first {
            await model.playQueueItem(first)
            if others > 0 { model.show("另外 \(others) 个已排进队列") }
            if model.isCasting { showControl = true }
        }
    }

    private func handleLocalFile(_ url: URL) async {
        do {
            let item = try model.enqueueFile(at: url, title: url.deletingPathExtension().lastPathComponent)
            model.enqueue([item])
            await model.playQueueItem(item)
        } catch {
            model.show("读取文件失败，换一个试试")
        }
    }
}

struct DeviceRow: View {
    let device: CastDevice
    let isSelected: Bool
    let isCasting: Bool
    var status: TargetState?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(isSelected ? Color.md3Primary : Color.md3Outline)
                    .frame(width: 42, height: 42)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(isSelected
                                  ? Color.md3PrimaryContainer
                                  : Color.md3ContainerHigh)
                    }

                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .font(MDType.title)
                        .foregroundStyle(Color.md3OnSurface)
                        .lineLimit(1)

                    if isCasting {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(Color.md3Primary)
                                .frame(width: 5, height: 5)
                            Text("正在投屏")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(Color.md3Primary)
                        }
                    } else if !device.subtitle.isEmpty {
                        Text(device.subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let status {
                    Circle()
                        .fill(statusColor(status))
                        .frame(width: 7, height: 7)
                        .padding(.trailing, 2)
                }

                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 18, weight: .regular))
                    .foregroundStyle(isSelected ? Color.md3Primary : Color.md3Outline)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(isSelected ? Color.md3Primary.opacity(0.05) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func statusColor(_ state: TargetState) -> Color {
        switch state {
        case .casting: return Color.md3Primary
        case .failed: return Color.md3Error
        case .idle: return Color.md3Outline
        }
    }

    private var icon: String {
        let text = (device.model + device.name).lowercased()
        if text.contains("speaker") || text.contains("音响") { return "hifispeaker" }
        if text.contains("projector") || text.contains("投影") { return "videoprojector" }
        return "tv"
    }
}

struct DiagnosticsSheet: View {

    let report: DiscoveryReport?
    let permissionDenied: Bool
    let stopLog: String

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("诊断")
                    .font(MDType.headline)
                    .foregroundStyle(Color.md3OnSurface)
                Spacer()
                if !stopLog.isEmpty {
                    ShareLink(item: stopLog) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 24, weight: .regular))
                            .foregroundStyle(Color.md3Primary)
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(MDStateLayerStyle(stateLayer: Color.md3Primary, shape: Circle()))
                    .accessibilityLabel("分享完整记录")
                    MDTextAction(copied ? "已复制" : "复制", tint: Color.md3Primary) {
                        UIPasteboard.general.string = stopLog
                        copied = true
                    }
                }
                MDIconAction("xmark", "关闭") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    if !stopLog.isEmpty {
                        MDSection("停止其他设备的记录", footer: "点右上角「复制」或「分享」拿完整记录；正文只显示首尾，设备多或应答很长时不会卡住界面。对照描述地址、控制地址、实例状态、GetTransportInfo/GetMediaInfo 的 HTTP 状态与 body 片段，以及位置复查，能看出是没扫到、控制地址取错、状态解析失败，还是 Stop 被电视拒绝。") {
                            Text(visibleStopLog)
                                .font(MDType.mono)
                                .foregroundStyle(Color.md3OnSurface)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(14)
                        }
                    }

                    MDSection("外观") {
                        row("系统版本", UIDevice.current.systemVersion)
                        MDDivider()
                        row("界面规范", "Material 3")
                    }

                    MDSection("网络") {
                        row("接口", report.map { "\($0.interfaceName)  \($0.subnetText)" } ?? "—")
                        MDDivider()
                        row("扫描地址数", report.map { "\($0.hostCount)" } ?? "—")
                        MDDivider()
                        row("有回应的主机", report.map { "\($0.aliveHosts)" } ?? "—")
                        MDDivider()
                        row("本地网络权限", permissionDenied ? "被拒绝" : "正常或未触发")
                    }

                    MDSection("发现过程") {
                        row("SSDP 发包", report.map { "\($0.ssdpSent) 成功 / \($0.ssdpFailed) 失败" } ?? "—")
                        MDDivider()
                        row("SSDP 回包", report.map { "\($0.ssdpResponses)" } ?? "—")
                        MDDivider()
                        row("端口探测", report.map { "\($0.tcpScanned) 次，开放 \($0.tcpOpenPorts)" } ?? "—")
                        if let endpoints = report?.openEndpoints, !endpoints.isEmpty {
                            MDDivider()
                            row("开放端口", endpoints.joined(separator: "\n"))
                        }
                        MDDivider()
                        row("Bonjour 设备", report.map { "\($0.bonjourSeeds)" } ?? "—")
                        MDDivider()
                        row("组播", report.map {
                            if $0.multicastErrno != 0 { return "发送被拒 errno \($0.multicastErrno)" }
                            if $0.multicastJoinErrno != 0 { return "加入组被拒 errno \($0.multicastJoinErrno)" }
                            return "发包 \($0.multicastSent) · 回包 \($0.multicastHits)"
                        } ?? "—")
                        MDDivider()
                        row("广播", report.map { $0.broadcastErrno == 0 ? "已发送 · 回包 \($0.broadcastHits)" : "被拒绝 errno \($0.broadcastErrno)" } ?? "—")
                        MDDivider()
                        row("耗时", report.map { String(format: "%.1f 秒", $0.duration) } ?? "—")
                    }

                    if let notes = report?.notes, !notes.isEmpty {
                        MDSection("提示") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(notes, id: \.self) { note in
                                    Text(note)
                                        .font(MDType.label)
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }

                    Text("DLNA 设备只对组播搜索做保证；单播与端口探测是绕过组播授权的替代路径，部分电视会忽略。若这里显示组播被拒绝，只能等 Apple 批下 multicast 授权。")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .padding(.horizontal, 4)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .presentationDetents([.medium, .large])
    }

    /// 诊断日志可能有几十 KB，整段塞进 Text 会拖慢布局；复制/分享仍是全文
    private var visibleStopLog: String {
        let limit = 4_000
        let total = stopLog.count
        guard total > limit else { return stopLog }
        let headCount = limit * 2 / 3
        let tailCount = limit - headCount
        return String(stopLog.prefix(headCount))
            + "\n\n…（已省略中间 \(total - limit) 字，复制或分享的是完整记录）…\n\n"
            + String(stopLog.suffix(tailCount))
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(title)
                .font(MDType.body)
                .foregroundStyle(Color.md3OnSurfaceVariant)
            Spacer(minLength: 12)
            Text(value)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Color.md3OnSurface)
                .multilineTextAlignment(.trailing)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
    }
}

// MARK: - 视频文件导入

/// 视频用文件形式交给 App，避免把整段内容读进内存
struct PickedMovie: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            let ext = received.file.pathExtension.isEmpty ? "mov" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("Picked-\(UUID().uuidString).\(ext)")
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.copyItem(at: received.file, to: dest)
            return PickedMovie(url: dest)
        }
    }
}
