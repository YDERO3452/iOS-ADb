import ADBKit
import SwiftUI
import UIKit

// MARK: - 播放队列

struct QueueSheet: View {
    @ObservedObject var model: CastModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("播放队列")
                    .font(AppType.headline)
                    .foregroundStyle(Color.appLabel)
                Spacer()
                AppTextAction("清空", tint: Color.appSecondaryLabel) {
                    if model.isCasting { Task { await model.stopCasting() } }
                    model.queue.removeAll()
                }
                AppIconAction("xmark", "关闭") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    AppSection("共 \(model.queue.count) 条") {
                        if model.queue.isEmpty {
                            Text("队列是空的")
                                .font(AppType.body)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        ForEach(Array(model.queue.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { AppDivider() }
                            queueRow(item)
                        }
                    }
                    .appGlassSurface(cornerRadius: 20)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .presentationDetents([.medium, .large])
    }

    private func queueRow(_ item: MediaItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: Self.icon(item.kind))
                .font(.system(size: 15))
                .foregroundStyle(Color.appSecondaryLabel)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(AppType.body)
                    .foregroundStyle(Color.appLabel)
                    .lineLimit(1)
                Text(Self.kindLabel(item.kind))
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
            }
            Spacer(minLength: 8)
            let playing = model.queueIndex == model.queue.firstIndex(where: { $0.id == item.id })
            if playing {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.appAccent)
            }
            AppIconButton(symbol: "xmark", size: 32, style: .plain, tint: Color.appSecondaryLabel) {
                if let index = model.queue.firstIndex(where: { $0.id == item.id }) {
                    model.removeQueueItem(at: IndexSet(integer: index))
                }
            }
            .accessibilityLabel("移除 \(item.title)")
        }
        .padding(.leading, 14)
        .contentShape(Rectangle())
        .onTapGesture { Task { await model.playQueueItem(item) } }
        .contextMenu {
            if let index = model.queue.firstIndex(where: { $0.id == item.id }) {
                Button("上移") {
                    model.moveQueue(from: IndexSet(integer: index), to: max(0, index - 1))
                }
                .disabled(index == 0)
                Button("下移") {
                    model.moveQueue(from: IndexSet(integer: index), to: min(model.queue.count, index + 2))
                }
                .disabled(index >= model.queue.count - 1)
                Button("移除", role: .destructive) {
                    model.removeQueueItem(at: IndexSet(integer: index))
                }
            }
        }
    }

    static func icon(_ kind: MediaKind) -> String {
        switch kind {
        case .photo: return "photo"
        case .video: return "film"
        case .audio: return "hifispeaker"
        }
    }

    static func kindLabel(_ kind: MediaKind) -> String {
        switch kind {
        case .photo: return "照片"
        case .video: return "视频"
        case .audio: return "音乐"
        }
    }
}

// MARK: - 网址直投

struct URLCastSheet: View {
    @ObservedObject var model: CastModel
    @Environment(\.dismiss) private var dismiss
    @State private var url = ""
    @State private var title = ""

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("网址直投")
                    .font(AppType.headline)
                    .foregroundStyle(Color.appLabel)
                Spacer()
                AppIconAction("xmark", "关闭") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    AppSection(footer: "电视能直接访问这个网址时才能播；内网地址、需要登录或 DRM 保护的内容不保证成功。") {
                        fieldRow("网址", text: $url, placeholder: "http(s)://…", keyboard: .URL)
                        AppDivider()
                        fieldRow("标题", text: $title, placeholder: "可留空", keyboard: .default)
                    }

                    AppButton(title: "投屏", symbol: "play.fill", style: .filled) {
                        let u = url
                        let t = title
                        dismiss()
                        Task { await model.castRemote(urlString: u, title: t) }
                    }
                    .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .presentationDetents([.medium])
    }

    private func fieldRow(_ label: String, text: Binding<String>,
                          placeholder: String, keyboard: UIKeyboardType) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(AppType.body)
                .foregroundStyle(Color.appSecondaryLabel)
                .frame(width: 44, alignment: .leading)
            TextField(placeholder, text: text)
                .font(AppType.body)
                .keyboardType(keyboard)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 48)
    }
}

// MARK: - WebDAV 浏览

struct WebDAVSheet: View {
    @ObservedObject var model: CastModel
    @Environment(\.dismiss) private var dismiss

    @State private var host = UserDefaults.standard.string(forKey: "webdav.host") ?? ""
    @State private var user = UserDefaults.standard.string(forKey: "webdav.user") ?? ""
    @State private var pass = ""
    @State private var path = ""
    @State private var entries: [WebDAVEntry] = []
    @State private var loading = false
    @State private var errorText: String?
    /// 目录请求代号：快速点两次「上级」时，后返回的旧请求不能盖掉新目录
    @State private var browseGeneration = GenerationCounter()

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("WebDAV")
                    .font(AppType.headline)
                    .foregroundStyle(Color.appLabel)
                Spacer()
                AppIconAction("xmark", "关闭") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    VStack(alignment: .leading, spacing: 12) {
                        AppFilledField(label: "地址", placeholder: "https://dav.example.com",
                                      text: $host, keyboard: .URL)
                        AppFilledField(label: "用户名", placeholder: "可留空", text: $user)
                        AppFilledField(label: "密码", placeholder: "可留空", text: $pass, secure: true)
                        HStack(spacing: 8) {
                            AppButton(title: loading ? "连接中…" : "浏览", style: .filled) {
                                Task { await browse() }
                            }
                            .disabled(loading || host.trimmingCharacters(in: .whitespaces).isEmpty)
                            if !path.isEmpty {
                                AppTextAction("上级", tint: Color.appAccent) {
                                    path = parent(path)
                                    Task { await browse() }
                                }
                                .disabled(loading)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.top, 4)
                    }
                    .padding(.top, 4)

                    if let errorText {
                        Text(errorText)
                            .font(AppType.label)
                            .foregroundStyle(Color.appError)
                            .padding(.horizontal, 4)
                    }

                    if !entries.isEmpty {
                        AppSection(path.isEmpty ? "根目录" : path) {
                            ForEach(Array(entries.enumerated()), id: \.element.name) { index, entry in
                                if index > 0 { AppDivider() }
                                Button {
                                    if entry.isDirectory {
                                        path = join(path, entry.name)
                                        Task { await browse() }
                                    } else {
                                        Task { await download(entry) }
                                    }
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: entry.isDirectory ? "folder" : "doc.text")
                                            .font(.system(size: 14))
                                            .foregroundStyle(Color.appSecondaryLabel)
                                            .frame(width: 24)
                                        Text(entry.name)
                                            .font(AppType.body)
                                            .foregroundStyle(Color.appLabel)
                                            .lineLimit(1)
                                        Spacer()
                                        if entry.isDirectory {
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 11))
                                                .foregroundStyle(Color.appStroke)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 44)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(loading)
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .presentationDetents([.medium, .large])
        .task {
            if !host.isEmpty, entries.isEmpty { await browse() }
        }
    }

    private func browse() async {
        guard let base = URL(string: host.trimmingCharacters(in: .whitespaces)) else {
            errorText = "地址格式不对"
            return
        }
        let generation = browseGeneration.next()
        loading = true
        errorText = nil
        defer { if browseGeneration.isCurrent(generation) { loading = false } }
        do {
            let list = try await WebDAVClient.list(base: base, path: path, user: user, pass: pass)
            guard browseGeneration.isCurrent(generation) else { return }
            entries = list
            UserDefaults.standard.set(host, forKey: "webdav.host")
            UserDefaults.standard.set(user, forKey: "webdav.user")
        } catch {
            guard browseGeneration.isCurrent(generation) else { return }
            errorText = error.localizedDescription
            entries = []
        }
    }

    private func download(_ entry: WebDAVEntry) async {
        guard let base = URL(string: host.trimmingCharacters(in: .whitespaces)) else {
            errorText = "地址格式不对"
            return
        }
        // href 里带空格/中文时 URL(string:relativeTo:) 会返回 nil；以前这里直接 return，
        // 用户点了文件页面毫无反应，像点坏了
        guard let url = URL(string: entry.href, relativeTo: base) else {
            errorText = "这个文件名里有特殊字符，打不开：\(entry.name)"
            return
        }
        do {
            let localURL = try await WebDAVClient.downloadFile(url, user: user, pass: pass)
            // 临时下载文件在入队后清理；删除失败不影响已入队的媒体
            defer { try? FileManager.default.removeItem(at: localURL) }
            let item = try model.enqueueFile(at: localURL,
                                             title: entry.name,
                                             kind: CastModel.kind(for: url))
            model.enqueue([item])
            await model.playQueueItem(item)
            dismiss()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func join(_ parent: String, _ child: String) -> String {
        parent.isEmpty ? child : "\(parent)/\(child)"
    }

    private func parent(_ path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }
}

// MARK: - 目标选择（AirPlay 式多目标）

struct TargetPickerSheet: View {
    @ObservedObject var model: CastModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("播放设备")
                        .font(AppType.headline)
                        .foregroundStyle(Color.appLabel)
                    Text("选择一台或多台")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                }
                Spacer()
                if !model.targetDevices.isEmpty {
                    AppTextAction("全不选", tint: Color.appError) {
                        if model.isCasting {
                            Task { await model.stopCasting() }
                        }
                        model.selectedDevice = nil
                        model.extraTargetIDs.removeAll()
                    }
                }
                AppIconAction(model.isScanning ? "stop.circle" : "arrow.clockwise",
                              model.isScanning ? "停止搜索" : "重新搜索",
                              tint: Color.appAccent) {
                    if model.isScanning { model.stopScan() } else { model.scan() }
                }
                AppIconAction("xmark", "关闭") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Color.appAccent)
                            .frame(width: 36, height: 36)
                            .background(Color.appAccentSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(model.isScanning ? "正在搜索" : "附近设备")
                                .font(AppType.bodyStrong)
                                .foregroundStyle(Color.appLabel)
                            Text(model.isScanning ? model.scanStage : "主设备控制进度与音量，其余同步播放")
                                .font(AppType.labelSmall)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        Text("\(model.devices.count)")
                            .font(AppType.label)
                            .monospacedDigit()
                            .foregroundStyle(Color.appSecondaryLabel)
                    }

                    if model.devices.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(model.emptyHint ?? "还没发现可投的设备")
                                .font(AppType.body)
                                .foregroundStyle(Color.appSecondaryLabel)
                                .lineLimit(3)
                            AppTextAction(model.isScanning ? "停止搜索" : "搜索设备") {
                                if model.isScanning { model.stopScan() } else { model.scan() }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        VStack(spacing: 8) {
                            ForEach(model.devices) { device in
                                row(for: device)
                            }
                        }
                    }
                }
                .padding(14)
                .appGlassSurface(cornerRadius: 22)
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .presentationDetents([.medium, .large])
    }

    private func isSelected(_ device: CastDevice) -> Bool {
        device.id == model.selectedDevice?.id || model.extraTargetIDs.contains(device.id)
    }

    private func row(for device: CastDevice) -> some View {
        let selected = isSelected(device)

        return HStack(spacing: 12) {
            Button {
                model.toggleTarget(device)
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Image(systemName: "tv")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(selected ? Color.appAccent : Color.appSecondaryLabel)
                            Text(device.name)
                                .font(AppType.bodyStrong)
                                .foregroundStyle(device.isReady ? Color.appLabel : Color.appSecondaryLabel)
                                .lineLimit(1)
                            if device.id == model.selectedDevice?.id {
                                Text("主")
                                    .font(AppType.labelSmall)
                                    .foregroundStyle(Color.appAccentSoftText)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.appAccentSoft))
                            }
                        }
                        Text(deviceLine(device))
                            .font(AppType.labelSmall)
                            .foregroundStyle(device.id == model.nowPlayingDeviceID ? Color.appAccent : Color.appSecondaryLabel)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 19))
                        .foregroundStyle(selected ? Color.appAccent : Color.appStroke)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!device.isReady || !device.canCast)

            if isSelected(device), model.extraTargetIDs.contains(device.id) {
                Button {
                    model.setPrimaryTarget(device)
                } label: {
                    Text("设为主")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appAccent)
                        .padding(.horizontal, 9)
                        .frame(height: 30)
                        .background(Capsule().fill(Color.appAccentSoft))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("把 \(device.name) 设为主设备")
            }

            if device.isReady, device.controlURL != nil {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task { await model.stopPlayback(on: device) }
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.appSecondaryLabel)
                        .frame(width: 34, height: 34)
                        .background(Circle().fill(Color.appCardRaised))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止 \(device.name) 上正在播的内容")
            }

        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(selected ? Color.appAccentSoft.opacity(0.72) : Color.appCardRaised.opacity(0.72))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(selected ? Color.appAccent.opacity(0.24) : Color.appStroke.opacity(0.16), lineWidth: 0.7)
        }
        .opacity(device.isReady && device.controlURL != nil ? 1 : 0.58)
    }

    private func deviceLine(_ device: CastDevice) -> String {
        if device.id == model.nowPlayingDeviceID { return "正在播放" }
        if let state = model.targetStatus[device.id], state != .idle { return statusText(state) }
        if !device.canCast { return "仅可停止" }
        return device.subtitle
    }

    private func statusText(_ state: TargetState) -> String {
        switch state {
        case .casting: return "正在投"
        case .failed(let message): return "没投上：\(message)"
        case .idle: return ""
        }
    }

}
