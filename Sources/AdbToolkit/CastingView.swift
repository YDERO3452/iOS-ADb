import SwiftUI
import PhotosUI
import UIKit

/// 正在投屏时集中展示当前内容、播放控制和目标设备。
struct CastingView: View {

    @ObservedObject var model: CastModel

    @Environment(\.dismiss) private var dismiss

    @State private var showQueue = false
    @State private var showPicker = false
    @State private var showSleepMenu = false
    @State private var confirmStopOthers = false
    @State private var showStopLog = false
    @State private var pickedItems: [PhotosPickerItem] = []
    @State private var showSubtitle = false
    @State private var artwork: UIImage?
    @State private var volumeStart = 0

    var body: some View {
        ZStack {
            AppBackground()

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    topBar
                    if model.isPreparing { preparingBlock }
                    hero
                    mediaNoteRow
                    playbackPanel
                    deviceSection
                    actionsBlock
                }
                .padding(.horizontal, 18)
                .padding(.top, 10)
                .padding(.bottom, 28)
                // 纵向 ScrollView 不会给内容提宽度，封面图的理想宽度会把整个
                // VStack 撑到图片原始 pt 宽（长截图能到屏幕的三倍），下面所有
                // maxWidth: .infinity 的按钮跟着被排到屏幕外。把宽度锁回容器。
                .containerRelativeFrame(.horizontal)
            }

            // 控制页盖住了列表页的 toast，这里得自己再挂一份，不然拖进度/调音量失败用户看不到
            VStack {
                if let toast = model.toast {
                    AppToast(text: toast)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
            }
            .animation(.easeOut(duration: 0.2), value: model.toast)
            .padding(.top, 54)
            .allowsHitTesting(false)
        }
        .appMenu(
            title: "睡眠定时",
            isPresented: $showSleepMenu,
            items: [
                AppDialogAction(title: "关闭定时") { Task { await model.setSleepTimer(minutes: nil) } },
                AppDialogAction(title: "15 分钟") { Task { await model.setSleepTimer(minutes: 15) } },
                AppDialogAction(title: "30 分钟") { Task { await model.setSleepTimer(minutes: 30) } },
                AppDialogAction(title: "60 分钟") { Task { await model.setSleepTimer(minutes: 60) } }
            ]
        )
.appDialog(
            title: "停止其他设备上的投屏？",
            message: "这会向同一 Wi-Fi 下除你正在投的设备之外的所有可控制电视/音箱发送停止指令，别人正在看的内容会被打断。只有走 DLNA 投的内容能停，AirPlay/Chromecast/厂商投屏和电视自带播放器不在控制范围内。只在你自己的网络、且确认没人在用时再操作。",
            isPresented: $confirmStopOthers,
            actions: [
                AppDialogAction(title: "取消") { confirmStopOthers = false },
                AppDialogAction(title: "停止其他设备", destructive: true) {
                    Task { _ = await model.stopOtherDevices() }
                }
            ]
        )
        .sheet(isPresented: $showStopLog) {
            DiagnosticsSheet(report: model.report,
                             permissionDenied: model.permissionDenied,
                             stopLog: model.stopOthersLog)
        }
        .sheet(isPresented: $showQueue) { QueueSheet(model: model) }
        .fileImporter(isPresented: $showSubtitle,
                      allowedContentTypes: [.text],
                      allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                Task { await model.attachSubtitle(localURL: url) }
            }
        }
        .task(id: model.nowPlaying?.id) {
            await loadArtwork()
        }
        .photosPicker(isPresented: $showPicker,
                      selection: $pickedItems,
                      maxSelectionCount: 12,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: pickedItems) {
            guard !pickedItems.isEmpty else { return }
            let items = pickedItems
            Task {
                let count = await model.enqueuePicked(items)
                pickedItems = []
                if count == 0 { model.show("读取文件失败，换一个试试") }
            }
        }
        .onChange(of: model.isCasting) { _, casting in
            if !casting { dismiss() }
        }
    }

    // MARK: 页面头部

    private var topBar: some View {
        HStack(spacing: 12) {
            AppIconButton(symbol: "chevron.down", size: 44, style: .tonal) {
                dismiss()
            }
            .accessibilityLabel("收起控制页")

            VStack(alignment: .leading, spacing: 2) {
                Text("正在投屏")
                    .font(AppType.headline)
                    .foregroundStyle(Color.appLabel)
                Text(model.playingDevice?.name ?? "未连接设备")
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            AppIconButton(symbol: model.isScanning ? "stop.circle" : "arrow.clockwise",
                          size: 42, style: .tonal) {
                if model.isScanning { model.stopScan() } else { model.scan() }
            }
            .accessibilityLabel(model.isScanning ? "停止搜索" : "重新搜索设备")

            AppIconButton(symbol: "list.bullet", size: 44, style: .tonal) {
                showQueue = true
            }
            .overlay(alignment: .topTrailing) {
                if model.queue.count > 1 {
                    Text(verbatim: "\((model.queueIndex ?? 0) + 1)/\(model.queue.count)")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.appCardRaised)
                        .clipShape(Capsule())
                        .offset(x: 8, y: -6)
                }
            }
            .accessibilityLabel("播放队列")
        }
    }

    // MARK: 封面

    /// 换容器期间显示进度，别让用户以为界面卡死
    private var preparingBlock: some View {
        VStack(spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12, weight: .medium))
                Text("正在换成 MP4 容器")
                    .font(AppType.label)
                Spacer(minLength: 0)
                Text(verbatim: "\(Int(model.prepareFraction * 100))%")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color.appSecondaryLabel)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.appStroke.opacity(0.24))
                    Capsule().fill(Color.appAccent)
                        .frame(width: geo.size.width * min(max(model.prepareFraction, 0), 1))
                }
            }
            .frame(height: 4)
        }
        .foregroundStyle(Color.appSecondaryLabel)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .appGlassSurface(cornerRadius: 16)
    }

    /// 换了容器、HLS 播放列表这类说明，常驻一行，不靠 toast 一闪而过
    @ViewBuilder
    private var mediaNoteRow: some View {
        if let note = model.mediaNote {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.system(size: 12))
                Text(note)
                    .font(AppType.label)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.appSecondaryLabel)
        }
    }

    private var hero: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let artwork {
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(maxWidth: .infinity)
                        .frame(height: 276)
                        .clipped()
                } else {
                    LinearGradient(
                        colors: [Color.appAccent.opacity(0.82),
                                 Color.appSecondary.opacity(0.42),
                                 Color.appCardRaised],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing)
                    .overlay {
                        Image(systemName: heroSymbol)
                            .font(.system(size: 78, weight: .light))
                            .foregroundStyle(.white.opacity(0.42))
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 276)

            LinearGradient(colors: [.black.opacity(0.04), .clear, .black.opacity(0.76)],
                           startPoint: .top, endPoint: .bottom)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                    Text("正在播放")
                        .font(AppType.label)
                    Spacer()
                    Image(systemName: heroSymbol)
                        .font(.system(size: 15, weight: .medium))
                }
                .foregroundStyle(.white.opacity(0.86))

                Spacer(minLength: 0)

                Text(model.nowPlaying?.title ?? "正在投屏")
                    .font(AppType.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text("\(model.transport.label) · \(model.playingDevice?.name ?? "未连接设备")")
                    .font(AppType.label)
                    .foregroundStyle(.white.opacity(0.8))
                    .lineLimit(1)
            }
            .padding(20)
        }
        .frame(height: 276)
        .clipShape(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(LinearGradient(colors: [.white.opacity(0.46), Color.appStroke.opacity(0.12)], startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 0.8)
        }
        .shadow(color: .black.opacity(0.10), radius: 10, y: 5)
    }

    private var heroSymbol: String {
        switch model.nowPlaying?.kind {
        case .audio: return "waveform"
        case .video: return "play.rectangle.fill"
        default: return "photo"
        }
    }

    private var playbackPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("播放控制")
                    .font(AppType.bodyStrong)
                    .foregroundStyle(Color.appLabel)
                Spacer()
                Text(model.transport.label)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appAccent)
            }
            progressBlock
            transportBlock
            secondaryBlock
            volumeBlock
        }
        .padding(16)
        .appGlassSurface(cornerRadius: 24)
    }

    private var deviceSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("播放设备")
                        .font(AppType.bodyStrong)
                        .foregroundStyle(Color.appLabel)
                    Text("\(model.targetDevices.count) 台正在接收")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                }
                Spacer()
                if model.isScanning {
                    AppIndeterminateBar()
                        .frame(width: 34)
                    Text("搜索中")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appAccent)
                }
            }

            if model.devices.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.emptyHint ?? "还没发现设备")
                        .font(AppType.body)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(3)
                    Button(model.isScanning ? "停止搜索" : "搜索设备") {
                        if model.isScanning { model.stopScan() } else { model.scan() }
                    }
                    .font(AppType.bodyStrong)
                    .foregroundStyle(Color.appAccent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 8)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(model.devices.enumerated()), id: \.element.id) { index, device in
                        if index > 0 { AppDivider() }
                        deviceRow(device)
                    }
                }
            }
        }
        .padding(16)
        .appGlassSurface(cornerRadius: 24)
    }

    private func deviceRow(_ device: CastDevice) -> some View {
        let isSelected = device.id == model.selectedDevice?.id || model.extraTargetIDs.contains(device.id)
        let isPrimary = device.id == model.selectedDevice?.id

        return HStack(spacing: 8) {
            Button {
                model.toggleTarget(device)
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "tv")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(isSelected ? Color.appAccent : Color.appSecondaryLabel)
                        .frame(width: 24)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(device.name)
                            .font(AppType.bodyStrong)
                            .foregroundStyle(device.isReady ? Color.appLabel : Color.appSecondaryLabel)
                            .lineLimit(1)
                        Text(deviceStatus(device))
                            .font(AppType.labelSmall)
                            .foregroundStyle(device.id == model.nowPlayingDeviceID ? Color.appAccent : Color.appSecondaryLabel)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 19))
                        .foregroundStyle(isSelected ? Color.appAccent : Color.appStroke)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!device.isReady || !device.canCast)

            if isSelected && !isPrimary && device.canCast {
                Button("设为主") {
                    model.setPrimaryTarget(device)
                }
                .font(AppType.labelSmall)
                .foregroundStyle(Color.appAccent)
                .padding(.horizontal, 9)
                .frame(height: 30)
                .background(Color.appAccentSoft, in: Capsule())
                .buttonStyle(.plain)
            }

            if device.isReady, device.controlURL != nil {
                AppIconButton(symbol: "stop.fill", size: 34, style: .plain, tint: Color.appSecondaryLabel) {
                    Task { await model.stopPlayback(on: device) }
                }
                .accessibilityLabel("停止 \(device.name) 上的播放")
            }
        }
        .padding(.vertical, 10)
    }

    private func deviceStatus(_ device: CastDevice) -> String {
        if device.id == model.nowPlayingDeviceID { return "正在播放" }
        if let state = model.targetStatus[device.id] {
            switch state {
            case .casting: return "同步播放"
            case .failed: return "投送失败"
            case .idle: break
            }
        }
        if !device.canCast { return "仅支持停止" }
        if !device.isReady { return "设备未就绪" }
        return device.subtitle.isEmpty ? "可投屏" : device.subtitle
    }

    // MARK: 进度

    @ViewBuilder
    private var progressBlock: some View {
        if model.duration > 0 {
            VStack(spacing: 6) {
                AppSlider(
                    value: Binding(
                        get: { model.duration > 0 ? min(max(model.elapsed / model.duration, 0), 1) : 0 },
                        set: { model.elapsed = $0 * model.duration }
                    ),
                    onEditingChanged: { editing in
                        model.isSeeking = editing
                        if !editing {
                            Task {
                                await model.seek(to: model.duration > 0 ? model.elapsed / model.duration : 0)
                            }
                        }
                    }
                )

                HStack {
                    Text(model.elapsed.timecode)
                    Spacer()
                    Text(model.duration.timecode)
                }
                .font(AppType.label)
                .monospacedDigit()
                .foregroundStyle(Color.appSecondaryLabel)
            }
        }
    }

    // MARK: 播放键

    private var transportBlock: some View {
        HStack(spacing: 28) {
            AppIconButton(symbol: "gobackward.10", size: 52, style: .plain) {
                Task { await model.seek(by: -10) }
            }

            Button {
                Task { await model.togglePause() }
            } label: {
                Image(systemName: model.transport == .playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(Color.appAccentText)
                    .frame(width: 72, height: 72)
                    .background {
                        Circle().fill(Color.appAccent)
                    }
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel(model.transport == .playing ? "暂停" : "播放")

            AppIconButton(symbol: "goforward.10", size: 52, style: .plain) {
                Task { await model.seek(by: 10) }
            }
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: 次级控制

    private var secondaryBlock: some View {
        HStack(spacing: 10) {
            squareButton("backward.fill") {
                Task { await model.playPrevious() }
            }
            squareButton(model.repeatMode.symbol, active: model.repeatMode != .off) {
                model.cycleRepeat()
            }
            squareButton("forward.fill") {
                Task { await model.playNext(auto: false) }
            }

            Button { showSleepMenu = true } label: {
                HStack(spacing: 5) {
                    Image(systemName: model.sleepTimerMinutes == nil ? "moon" : "moon.fill")
                        .font(.system(size: 15, weight: .medium))
                    if let minutes = model.sleepTimerMinutes {
                        Text(verbatim: "\(minutes)")
                            .font(AppType.label)
                    }
                }
                .foregroundStyle(model.sleepTimerMinutes == nil
                                 ? Color.appSecondaryLabel : Color.appAccent)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(model.sleepTimerMinutes == nil
                              ? Color.appCardRaised : Color.appAccentSoft)
                }
            }
            .buttonStyle(PressScaleStyle())

            squareButton("captions.bubble") {
                showSubtitle = true
            }
        }
    }

    private func squareButton(_ symbol: String,
                              active: Bool = false,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(active ? Color.appAccent : Color.appSecondaryLabel)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(active ? Color.appAccentSoft : Color.appCardRaised)
                }
        }
        .buttonStyle(PressScaleStyle())
    }

    // MARK: 音量

    private var volumeBlock: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.wave.2")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.appSecondaryLabel)

            AppIconButton(symbol: "minus", size: 32, style: .tonal) {
                Task { await model.adjustVolume(by: -8) }
            }

            AppSlider(value: Binding(
                get: { Double(model.volume) / 100 },
                set: { model.volume = Int(($0 * 100).rounded()) }
            ), onEditingChanged: { editing in
                if editing {
                    volumeStart = model.volume
                    model.beginVolumeAdjustment()
                } else {
                    Task { await model.endVolumeAdjustment(from: volumeStart) }
                }
            })

            AppIconButton(symbol: "plus", size: 32, style: .tonal) {
                Task { await model.adjustVolume(by: 8) }
            }

            Text(verbatim: "\(Int(model.volume))")
                .font(AppType.label)
                .monospacedDigit()
                .foregroundStyle(Color.appSecondaryLabel)
                .frame(width: 26, alignment: .trailing)
        }
    }

    // MARK: 底部动作

    private var actionsBlock: some View {
        VStack(spacing: 10) {
            Button {
                Task { await model.stopCasting() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13, weight: .medium))
                    Text("结束投屏")
                        .font(AppType.bodyStrong)
                }
                .foregroundStyle(Color.appError)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.appError.opacity(0.10))
                }
            }
            .buttonStyle(PressScaleStyle())

            HStack(spacing: 10) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    // 就地换片，不再退回列表页
                    showPicker = true
                } label: {
                    Text("换一个内容")
                        .font(AppType.body)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.appCardRaised)
                        }
                }
                .buttonStyle(PressScaleStyle())

                Button {
                    confirmStopOthers = true
                } label: {
                    Text("停止其他设备")
                        .font(AppType.body)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.appCardRaised)
                        }
                }
                .buttonStyle(PressScaleStyle())
            }

            if !model.stopOthersLog.isEmpty {
                Button {
                    showStopLog = true
                } label: {
                    Text("查看停止诊断")
                        .font(AppType.label)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.appCardRaised)
                        }
                }
                .buttonStyle(PressScaleStyle())
            }
        }
        .padding(12)
        .appGlassSurface(cornerRadius: 20)
    }

    // MARK: 封面图

    /// 按 .task(id:) 的生命周期加载：切歌/关页时任务自动取消，
    /// 解码也走 ImageDownsample，别把原图整张解进内存。
    private func loadArtwork() async {
        guard let item = model.nowPlaying, item.kind == .photo else {
            artwork = nil
            return
        }
        let url = item.fileURL
        let image = await ImageDownsample.imageAsync(url: url, maxPixel: 1200)
        guard !Task.isCancelled, model.nowPlaying?.id == item.id else { return }
        artwork = image
    }
}
