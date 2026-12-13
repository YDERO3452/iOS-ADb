import SwiftUI
import PhotosUI
import UIKit

/// 投屏控制页：选中设备、开播之后进入这里，设备列表不在这里出现。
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
    @Namespace private var ns
    @State private var volumeStart = 0

    var body: some View {
        ZStack {
            AppBackground()

            ScrollView(showsIndicators: false) {
                VStack(spacing: 20) {
                    topBar
                    if model.isPreparing { preparingBlock }
                    if model.castedExtraCount > 0 { targetsRow }
                    hero
                    mediaNoteRow
                    progressBlock
                    transportBlock
                    secondaryBlock
                    volumeBlock
                    actionsBlock
                }
                .padding(.horizontal, 22)
                .padding(.top, 6)
                .padding(.bottom, 28)
                // 纵向 ScrollView 不会给内容提宽度，封面图的理想宽度会把整个
                // VStack 撑到图片原始 pt 宽（长截图能到屏幕的三倍），下面所有
                // maxWidth: .infinity 的按钮跟着被排到屏幕外。把宽度锁回容器。
                .containerRelativeFrame(.horizontal)
            }

            // 控制页盖住了列表页的 toast，这里得自己再挂一份，不然拖进度/调音量失败用户看不到
            VStack {
                if let toast = model.toast {
                    Text(toast)
                        .font(MDType.body)
                        .multilineTextAlignment(.center)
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
                        .foregroundStyle(Color.md3OnSurface)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
            }
            .animation(.easeOut(duration: 0.2), value: model.toast)
            .padding(.top, 54)
            .allowsHitTesting(false)
        }
        .md3Menu(
            title: "睡眠定时",
            isPresented: $showSleepMenu,
            items: [
                MDDialogAction(title: "关闭定时") { Task { await model.setSleepTimer(minutes: nil) } },
                MDDialogAction(title: "15 分钟") { Task { await model.setSleepTimer(minutes: 15) } },
                MDDialogAction(title: "30 分钟") { Task { await model.setSleepTimer(minutes: 30) } },
                MDDialogAction(title: "60 分钟") { Task { await model.setSleepTimer(minutes: 60) } }
            ]
        )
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
            loadArtwork()
        }
        .photosPicker(isPresented: $showPicker,
                      selection: $pickedItems,
                      maxSelectionCount: 12,
                      matching: .any(of: [.images, .videos]))
        .onChange(of: pickedItems) {
            guard !pickedItems.isEmpty else { return }
            let items = pickedItems
            Task {
                let loaded = await model.importPicked(items)
                pickedItems = []
                guard !loaded.isEmpty else {
                    model.show("读取文件失败，换一个试试")
                    return
                }
                model.enqueue(loaded)
                if let first = loaded.first {
                    await model.playQueueItem(first)
                    if loaded.count > 1 { model.show("另外 \(loaded.count - 1) 个已排进队列") }
                }
            }
        }
        .onChange(of: model.isCasting) { _, casting in
            if !casting { dismiss() }
        }
    }

    /// 同投的几台设备并排显示，点一下就单独停掉那一台
    private var targetsRow: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(model.targetDevices) { device in
                    let isPrimary = device.id == model.nowPlayingDeviceID
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        Task { await model.stopTarget(device.id) }
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(isPrimary ? Color.md3Primary : Color.md3Primary.opacity(0.45))
                                .frame(width: 5, height: 5)
                            Text(device.name)
                                .font(.system(size: 11.5, weight: .medium))
                                .lineLimit(1)
                                .frame(maxWidth: 110)
                            Image(systemName: "xmark")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                        }
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background {
                            Capsule().fill(Color.md3ContainerHigh)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("停止在 \(device.name) 上的投屏")
                }
            }
            .padding(.horizontal, 1)
        }
    }

    // MARK: 顶部

    private var topBar: some View {
        HStack(spacing: 12) {
            MDIconButton(symbol: "chevron.down", size: 44, style: .tonal) {
                dismiss()
            }
            .accessibilityLabel("收起控制页")

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                Circle()
                    .fill(Color.md3Primary)
                    .frame(width: 5, height: 5)
                Text(model.castedExtraCount > 0
                     ? "\(model.playingDevice?.name ?? "未连接设备") 等 \(model.castedExtraCount + 1) 台"
                     : (model.playingDevice?.name ?? "未连接设备"))
                    .font(MDType.label)
                    .lineLimit(1)
            }
            .foregroundStyle(Color.md3OnSurfaceVariant)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background { Capsule().fill(Color.md3Container) }

            Spacer(minLength: 0)

            MDIconButton(symbol: "list.bullet", size: 44, style: .tonal) {
                showQueue = true
            }
            .overlay(alignment: .topTrailing) {
                if model.queue.count > 1 {
                    Text(verbatim: "\((model.queueIndex ?? 0) + 1)/\(model.queue.count)")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.md3ContainerHigh)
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
                    .font(MDType.label)
                Spacer(minLength: 0)
                Text(verbatim: "\(Int(model.prepareFraction * 100))%")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.md3Outline.opacity(0.24))
                    Capsule().fill(Color.md3Primary)
                        .frame(width: geo.size.width * min(max(model.prepareFraction, 0), 1))
                }
            }
            .frame(height: 4)
        }
        .foregroundStyle(Color.md3OnSurfaceVariant)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.md3Container)
        }
    }

    /// 换了容器、HLS 播放列表这类说明，常驻一行，不靠 toast 一闪而过
    @ViewBuilder
    private var mediaNoteRow: some View {
        if let note = model.mediaNote {
            HStack(alignment: .top, spacing: 6) {
                Image(systemName: "info.circle")
                    .font(.system(size: 12))
                Text(note)
                    .font(MDType.label)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.md3OnSurfaceVariant)
        }
    }

    private var hero: some View {
        ZStack(alignment: .bottomLeading) {
            Group {
                if let artwork {
                    // 手机上只是“投了什么”的提示，真正看的是电视那边，
                    // 所以缩略图压到 140pt，完整显示不裁，四周留底色
                    Image(uiImage: artwork)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .frame(height: 140)
                        .background(Color.md3ContainerHigh)
                } else {
                    LinearGradient(
                        colors: [Color.md3PrimaryContainer,
                                 Color.md3ContainerHigh],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing)
                    .overlay {
                        Image(systemName: heroSymbol)
                            .font(.system(size: 52, weight: .regular))
                            .foregroundStyle(Color.md3Primary.opacity(0.55))
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 140)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            LinearGradient(colors: [.clear, .black.opacity(0.5)],
                           startPoint: .center, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(model.nowPlaying?.title ?? "正在投屏")
                    .font(MDType.headline)
                    .foregroundStyle(.white)
                    .lineLimit(2)
                Text(model.transport.label)
                    .font(MDType.label)
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding(16)
        }
    }

    private var heroSymbol: String {
        switch model.nowPlaying?.kind {
        case .audio: return "waveform"
        case .video: return "play.rectangle.fill"
        default: return "photo"
        }
    }

    // MARK: 进度

    @ViewBuilder
    private var progressBlock: some View {
        if model.duration > 0 {
            VStack(spacing: 6) {
                MDSlider(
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
                .font(MDType.label)
                .monospacedDigit()
                .foregroundStyle(Color.md3OnSurfaceVariant)
            }
        }
    }

    // MARK: 播放键

    private var transportBlock: some View {
        HStack(spacing: 28) {
            MDIconButton(symbol: "gobackward.10", size: 52, style: .plain) {
                Task { await model.seek(by: -10) }
            }

            Button {
                Task { await model.togglePause() }
            } label: {
                Image(systemName: model.transport == .playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(Color.md3OnPrimary)
                    .frame(width: 72, height: 72)
                    .background {
                        Circle().fill(Color.md3Primary)
                    }
            }
            .buttonStyle(PressScaleStyle())
            .accessibilityLabel(model.transport == .playing ? "暂停" : "播放")

            MDIconButton(symbol: "goforward.10", size: 52, style: .plain) {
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
                            .font(MDType.label)
                    }
                }
                .foregroundStyle(model.sleepTimerMinutes == nil
                                 ? Color.md3OnSurfaceVariant : Color.md3Primary)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(model.sleepTimerMinutes == nil
                              ? Color.md3ContainerHigh : Color.md3PrimaryContainer)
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
                .foregroundStyle(active ? Color.md3Primary : Color.md3OnSurfaceVariant)
                .frame(maxWidth: .infinity)
                .frame(height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(active ? Color.md3PrimaryContainer : Color.md3ContainerHigh)
                }
        }
        .buttonStyle(PressScaleStyle())
    }

    // MARK: 音量

    private var volumeBlock: some View {
        HStack(spacing: 12) {
            Image(systemName: "speaker.wave.2")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.md3OnSurfaceVariant)

            MDIconButton(symbol: "minus", size: 32, style: .tonal) {
                Task { await model.adjustVolume(by: -8) }
            }

            MDSlider(value: Binding(
                get: { Double(model.volume) / 100 },
                set: { model.volume = Int(($0 * 100).rounded()) }
            ), onEditingChanged: { editing in
                if editing {
                    volumeStart = model.volume
                } else {
                    let target = model.volume
                    // 先把本地值还原成拖动前的值，让 setVolume 能判断出真实差值并下发
                    model.volume = volumeStart
                    Task { await model.setVolume(to: target) }
                }
            })

            MDIconButton(symbol: "plus", size: 32, style: .tonal) {
                Task { await model.adjustVolume(by: 8) }
            }

            Text(verbatim: "\(Int(model.volume))")
                .font(MDType.label)
                .monospacedDigit()
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 26, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.md3ContainerHigh)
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
                        .font(MDType.bodyStrong)
                }
                .foregroundStyle(Color.md3Error)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.md3Error.opacity(0.10))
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
                        .font(MDType.body)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.md3ContainerHigh)
                        }
                }
                .buttonStyle(PressScaleStyle())

                Button {
                    confirmStopOthers = true
                } label: {
                    Text("停止其他设备")
                        .font(MDType.body)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .frame(maxWidth: .infinity)
                        .frame(height: 40)
                        .background {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.md3ContainerHigh)
                        }
                }
                .buttonStyle(PressScaleStyle())
            }

            if !model.stopOthersLog.isEmpty {
                Button {
                    showStopLog = true
                } label: {
                    Text("查看停止诊断")
                        .font(MDType.label)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .background {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.md3ContainerHigh)
                        }
                }
                .buttonStyle(PressScaleStyle())
            }
        }
        .padding(.top, 2)
    }

    // MARK: 封面图

    private func loadArtwork() {
        guard let item = model.nowPlaying, item.kind == .photo else {
            artwork = nil
            return
        }
        let path = item.fileURL.path
        // 大图解码别压在主线程上，否则一进控制页就掉帧
        Task {
            let image = await Task.detached(priority: .userInitiated) {
                UIImage(contentsOfFile: path)
            }.value
            if model.nowPlaying?.id == item.id { artwork = image }
        }
    }
}
