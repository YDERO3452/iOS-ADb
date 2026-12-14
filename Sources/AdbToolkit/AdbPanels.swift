import SwiftUI
import UIKit

// MARK: - 设备状态

struct AdbStatusCard: View {
    @ObservedObject var adb: AdbModel
    @State private var awakeLocal = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("状态")
                    .font(MDType.labelSmall)
                    .tracking(0.6)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                Spacer()
                MDTextAction("刷新", tint: Color.md3Primary) {
                    Task { await adb.refreshStatus() }
                }
            }

            // 以前这里挤了两个没有标签的开关（还是同一个绑定），看着像坏了
            HStack {
                Text("屏幕常亮")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                Spacer()
                MDSwitch(isOn: $awakeLocal)
            }
            .onChange(of: awakeLocal) { _, value in
                guard value != adb.stayAwake else { return }
                Task { await adb.setStayAwake(value) }
            }
            .onChange(of: adb.stayAwake) { _, value in awakeLocal = value }
            .onAppear { awakeLocal = adb.stayAwake }

            if adb.statusRows.isEmpty {
                Text("点「刷新」读取存储、内存、屏幕等信息")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(adb.statusRows.filter { $0.label != "屏幕常亮" }.enumerated()), id: \.element.id) { index, row in
                        if index > 0 {
                            Rectangle()
                                .fill(Color.md3Outline.opacity(0.12))
                                .frame(height: 1)
                                .padding(.leading, 12)
                        }
                        HStack(alignment: .top) {
                            Text(row.label)
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                            Spacer(minLength: 12)
                            Text(row.value)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Color.md3OnSurface)
                                .multilineTextAlignment(.trailing)
                                .lineLimit(2)
                        }
                        .padding(.vertical, 7)
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.md3ContainerLow))
    }
}

// MARK: - 触控板

struct AdbTouchPad: View {
    @ObservedObject var adb: AdbModel
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("触控")
                    .font(MDType.labelSmall)
                    .tracking(0.6)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                Spacer()
                if adb.devicePixelSize.width > 0 {
                    Text(verbatim: "\(Int(adb.devicePixelSize.width))×\(Int(adb.devicePixelSize.height))")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                }
            }

            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.md3ContainerLow)
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.md3Outline.opacity(0.3), lineWidth: 1)
                    VStack(spacing: 6) {
                        Image(systemName: "hand.tap")
                            .font(.system(size: 20, weight: .light))
                            .foregroundStyle(Color.md3Outline)
                        Text("点按 = 单击 · 拖动 = 滑动")
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onEnded { value in
                            let size = geo.size
                            guard size.width > 0, size.height > 0 else { return }
                            func normalized(_ point: CGPoint) -> CGPoint {
                                CGPoint(x: min(max(point.x / size.width, 0), 1),
                                        y: min(max(point.y / size.height, 0), 1))
                            }
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            if hypot(value.translation.width, value.translation.height) < 14 {
                                Task { await adb.tap(normalized: normalized(value.location)) }
                            } else {
                                Task { await adb.swipe(normalized: normalized(value.startLocation),
                                                       to: normalized(value.location)) }
                            }
                        }
                )
            }
            .frame(height: 140)

            if let log = adb.touchLog {
                Text(log)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            }

            HStack(spacing: 8) {
                MDSearchField(text: $text, placeholder: "输入文字（英文 / 数字）")
                MDButton(title: "发送", style: .filled) {
                    let draft = text
                    Task {
                        // 被拒绝（中文/连接断开）时保留输入，别让用户重打一遍
                        if await adb.sendText(draft) { text = "" }
                    }
                }
                .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            Text("中文无法通过 input text 输入；需要中文请装 ADBKeyboard 后用广播方式，或直接开 shell 命令")
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
        }
    }
}

// MARK: - 进程

struct AdbProcessCard: View {
    @ObservedObject var adb: AdbModel
    @State private var expanded = false

    private var visible: [ProcessRow] {
        let query = adb.processQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = query.isEmpty ? adb.processes : adb.processes.filter {
            $0.name.localizedCaseInsensitiveContains(query)
        }
        return Array(list.prefix(60))
    }

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    MDSearchField(text: $adb.processQuery, placeholder: "搜索进程")
                    MDButton(title: "刷新", style: .tonal) {
                        Task { await adb.refreshProcesses() }
                    }
                }

                if visible.isEmpty {
                    Text("点「刷新」读取进程列表")
                        .font(MDType.body)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                } else {
                    ForEach(visible) { row in
                        HStack(spacing: 8) {
                            Text(verbatim: "\(row.pid)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                .frame(width: 46, alignment: .trailing)
                            Text(row.name)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Color.md3OnSurface)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            MDTextAction("强杀", tint: Color.md3Error) {
                                Task { await adb.killProcess(row) }
                            }
                        }
                    }
                    if adb.processes.count > visible.count {
                        Text(verbatim: "只显示前 \(visible.count) 条，输入关键词缩小范围")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            HStack {
                Text("进程")
                    .font(MDType.labelSmall)
                    .tracking(0.6)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                Spacer()
                if !adb.processes.isEmpty {
                    Text(verbatim: "\(adb.processes.count)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.md3ContainerLow))
    }
}

// MARK: - 应用详情

struct AdbAppDetailSheet: View {
    @ObservedObject var adb: AdbModel
    let package: String
    @Environment(\.dismiss) private var dismiss
    @State private var confirmFreeze = false
    @State private var actionNotice: String?

    private var isFrozen: Bool { adb.disabledPackages.contains(package) }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("应用详情")
                    .font(MDType.headline)
                    .foregroundStyle(Color.md3OnSurface)
                Spacer()
                MDIconAction("arrow.clockwise", "刷新") {
                    Task { await adb.loadAppDetail(package) }
                }
                MDIconAction("xmark", "关闭") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    if adb.detailLoading && adb.appDetail == nil {
                        HStack(spacing: 10) {
                            MDIndeterminateBar().frame(width: 54)
                            Text("读取中…")
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 48)
                    } else if let detail = adb.appDetail {
                        MDSection("基本信息") {
                            row("包名", detail.package)
                            MDDivider()
                            row("版本", "\(detail.versionName)（\(detail.versionCode)）")
                            MDDivider()
                            row("类型", detail.isSystem ? "系统应用" : "第三方应用")
                            MDDivider()
                            HStack {
                                Text("状态")
                                    .font(MDType.body)
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                Spacer(minLength: 12)
                                Text(isFrozen ? "已冻结" : "正常")
                                    .font(MDType.label)
                                    .foregroundStyle(isFrozen ? Color.md3OnTertiaryContainer
                                                              : Color.md3OnSurfaceVariant)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(isFrozen ? Color.md3TertiaryContainer
                                                                        : Color.md3ContainerHigh))
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            if !detail.size.isEmpty { MDDivider(); row("占用", detail.size) }
                            if !detail.installed.isEmpty { MDDivider(); row("首次安装", detail.installed) }
                            if !detail.updated.isEmpty { MDDivider(); row("最近更新", detail.updated) }
                        }

                        MDSection("冻结 / 恢复", footer: "冻结会禁用应用但保留数据；恢复需要这台设备仍能连上 ADB。") {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("冻结应用")
                                        .font(MDType.body)
                                        .foregroundStyle(Color.md3OnSurface)
                                    Text(isFrozen ? "已冻结，数据保留" : "禁用应用，数据保留")
                                        .font(MDType.labelSmall)
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                }
                                Spacer(minLength: 12)
                                MDSwitch(isOn: Binding(
                                    get: { isFrozen },
                                    set: { wantsFrozen in
                                        guard wantsFrozen else {
                                            Task {
                                                if let reason = await adb.setAppEnabled(package, enabled: true) {
                                                    actionNotice = reason
                                                } else {
                                                    adb.append("已恢复 \(package)")
                                                    // 以设备回读为准，别让开关停在命令回显上
                                                    await adb.loadDisabledPackages()
                                                }
                                            }
                                            return
                                        }
                                        if let reason = adb.freezeRefusalReason(for: package) {
                                            actionNotice = reason
                                        } else {
                                            confirmFreeze = true
                                        }
                                    }
                                ))
                                .accessibilityLabel("冻结应用")
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 56)
                            if !isFrozen, let reason = adb.freezeRefusalReason(for: package) {
                                Text(reason)
                                    .font(MDType.labelSmall)
                                    .foregroundStyle(Color.md3Error)
                                    .padding(.horizontal, 14)
                                    .padding(.bottom, 10)
                            }
                        }

                        if !detail.codePath.isEmpty || !detail.dataDir.isEmpty {
                            MDSection("路径") {
                                if !detail.codePath.isEmpty { row("安装包", detail.codePath); MDDivider() }
                                if !detail.dataDir.isEmpty { row("数据目录", detail.dataDir) }
                            }
                        }

                        if !detail.flags.isEmpty {
                            MDSection("标记") {
                                Text(detail.flags)
                                    .font(.system(size: 12, design: .monospaced))
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                    .padding(14)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }

                        if !detail.permissions.isEmpty {
                            MDSection("声明权限（\(detail.permissions.count)）") {
                                ForEach(Array(detail.permissions.enumerated()), id: \.offset) { index, permission in
                                    if index > 0 { MDDivider() }
                                    Text(permission.replacingOccurrences(of: "android.permission.", with: ""))
                                        .font(.system(size: 12, design: .monospaced))
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 10)
                                }
                            }
                        }
                    } else {
                        Text("没有读到应用信息")
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .padding(.vertical, 48)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .presentationDetents([.medium, .large])
        .task { await adb.loadAppDetail(package) }
        .md3Dialog(
            title: "冻结应用",
            message: "冻结 \(package) 后它会从桌面消失、停止后台运行，数据保留。\n恢复需要设备仍能连上 ADB。",
            isPresented: $confirmFreeze,
            actions: [
                MDDialogAction(title: "取消") { confirmFreeze = false },
                MDDialogAction(title: "冻结", destructive: true) {
                    confirmFreeze = false
                    Task {
                        if let reason = await adb.setAppEnabled(package, enabled: false) {
                            actionNotice = reason
                        } else {
                            adb.append("已冻结 \(package)")
                            await adb.loadDisabledPackages()
                        }
                    }
                }
            ]
        )
        .md3Dialog(
            title: "不能冻结",
            message: actionNotice ?? "",
            isPresented: Binding(
                get: { actionNotice != nil },
                set: { if !$0 { actionNotice = nil } }
            ),
            actions: [MDDialogAction(title: "好") { actionNotice = nil }]
        )
    }

    private func row(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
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

// MARK: - 录屏参数

struct AdbRecordOptionsSheet: View {
    @ObservedObject var adb: AdbModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("录屏")
                    .font(MDType.headline)
                    .foregroundStyle(Color.md3OnSurface)
                Spacer()
                MDIconAction("xmark", "关闭") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    MDSection("时长") {
                        segmentRow([15, 30, 60, 120], selected: adb.recordSeconds) {
                            adb.recordSeconds = $0
                        } label: { "\($0) 秒" }
                    }

                    MDSection(footer: recordFooter) {
                        segmentRow(resolutionOptions, selected: adb.recordResolution) {
                            adb.recordResolution = $0
                        } label: { $0 == "native" ? "设备原生" : $0 }
                    }

                    MDSection("码率") {
                        segmentRow([2, 4, 8], selected: adb.recordBitrate) {
                            adb.recordBitrate = $0
                        } label: { "\($0) Mbps" }
                    }

                    if adb.recording {
                        MDButton(title: "停止录制", symbol: "stop.fill", style: .destructive) {
                            adb.stopRecording()
                            dismiss()
                        }
                    } else {
                        MDButton(title: "开始录制", symbol: "record.circle", style: .filled) {
                            adb.startRecording()
                            dismiss()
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
            await adb.refreshRotation()
            await adb.refreshScreenGeometry()
            dropStaleResolution()
        }
    }

    private var recordFooter: String {
        guard adb.rotationKnown, adb.displaySize.width >= 64 else {
            return "读不到当前屏幕方向，先只给设备原生尺寸，免得录成拉伸画面。"
        }
        return adb.deviceRotation % 2 == 1
            ? "按当前显示方向算的，现在是横屏，尺寸已经是横的。"
            : "按当前显示方向算的，现在是竖屏，尺寸已经是竖的。"
    }

    /// 录屏尺寸必须跟当前显示方向同比例：以前写死 1080x1920 / 720x1280，
    /// 电视横屏选这两档 screenrecord 会录出拉伸/裁掉的画面。
    /// 这里走跟 tap 坐标同一套方向源（wm size 换 SurfaceOrientation），
    /// 不猜"手机还是电视"——录屏要的是当前显示尺寸，跟设备品类无关。
    private var validResolutions: [String] {
        var list = ["native"]
        // 方向没读到就不给尺寸档，宁可只留原生，也别给一个可能录成拉伸的值
        guard adb.rotationKnown else { return list }
        let size = adb.displaySize
        let w = Int(size.width)
        let h = Int(size.height)
        guard w >= 64, h >= 64 else { return list }
        let aligned = { (value: Int) in max(64, value / 16 * 16) }
        list.append("\(aligned(w))x\(aligned(h))")
        list.append("\(aligned(w / 2))x\(aligned(h / 2))")
        return list
    }

    private var resolutionOptions: [String] {
        var list = validResolutions
        // 旧的写死值（1080x1920 等）存在 UserDefaults 里，得让它还能显示为选中
        if !list.contains(adb.recordResolution) { list.append(adb.recordResolution) }
        return list
    }

    /// 方向变了以后旧的手选尺寸可能已经跟当前屏幕比例不符，直接回退原生
    private func dropStaleResolution() {
        guard adb.recordResolution != "native" else { return }
        if !validResolutions.contains(adb.recordResolution) {
            adb.recordResolution = "native"
        }
    }

    /// MD3 segmented：一排等宽按钮，选中项 primary container
    private func segmentRow<T: Hashable>(_ items: [T], selected: T,
                                         action: @escaping (T) -> Void,
                                         label: @escaping (T) -> String) -> some View {
        HStack(spacing: 6) {
            ForEach(items, id: \.self) { item in
                let active = item == selected
                Button {
                    withAnimation(.easeOut(duration: 0.15)) { action(item) }
                } label: {
                    Text(label(item))
                        .font(MDType.label)
                        .foregroundStyle(active ? Color.md3OnPrimaryContainer : Color.md3OnSurfaceVariant)
                        .frame(maxWidth: .infinity)
                        .frame(height: 36)
                        .background {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(active ? Color.md3PrimaryContainer : Color.md3ContainerHigh)
                        }
                }
                .buttonStyle(PressScaleStyle())
            }
        }
        .padding(10)
    }
}

// MARK: - 安装选项

struct AdbInstallOptionsSheet: View {
    @ObservedObject var adb: AdbModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("安装选项")
                    .font(MDType.headline)
                    .foregroundStyle(Color.md3OnSurface)
                Spacer()
                MDIconAction("xmark", "关闭") { dismiss() }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    MDSection(footer: "选完开关后点「装 APK」选文件。装完没自动打开，说明包名没解析出来。") {
                        switchRow("覆盖安装（保留数据）", subtitle: "始终开启", isOn: .constant(true), disabled: true)
                        MDDivider()
                        switchRow("允许降级安装", subtitle: "-d", isOn: $adb.installDowngrade)
                        MDDivider()
                        switchRow("允许测试包", subtitle: "-t", isOn: $adb.installTest)
                        MDDivider()
                        switchRow("自动授予运行时权限", subtitle: "-g", isOn: $adb.installGrant)
                        MDDivider()
                        switchRow("装完自动打开", subtitle: nil, isOn: $adb.installLaunch)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .presentationDetents([.medium])
    }

    private func switchRow(_ title: String, subtitle: String?, isOn: Binding<Bool>,
                           disabled: Bool = false) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(MDType.body)
                    .foregroundStyle(disabled ? Color.md3OnSurfaceVariant : Color.md3OnSurface)
                if let subtitle {
                    Text(subtitle)
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                }
            }
            Spacer(minLength: 8)
            MDSwitch(isOn: isOn)
                .disabled(disabled)
                .opacity(disabled ? 0.4 : 1)
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 52)
    }
}

// MARK: - 配对历史

struct AdbHistoryList: View {
    @ObservedObject var adb: AdbModel
    @Binding var autoReconnect: Bool
    let onConnect: (PairRecord) -> Void

    var body: some View {
        MDSection("历史设备") {
            if adb.history.isEmpty {
                Text("连接过的设备会记在这里")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
            } else {
                ForEach(Array(adb.history.enumerated()), id: \.element.id) { index, record in
                    if index > 0 { MDDivider() }
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(record.name)
                                    .font(MDType.bodyStrong)
                                    .foregroundStyle(Color.md3OnSurface)
                                // 历史里可能留着早就关机的设备，标一下省得一个个试
                                Text(isOnline(record) ? "在线" : "离线")
                                    .font(MDType.labelSmall)
                                    .foregroundStyle(isOnline(record) ? Color.md3Primary : Color.md3Outline)
                            }
                            Text(verbatim: "\(record.host):\(record.port)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                        }
                        Spacer(minLength: 8)
                        MDTextAction("连接") { onConnect(record) }
                        MDTextAction("删除", tint: Color.md3Error) { adb.forgetHistory(record) }
                    }
                    .padding(.leading, 14)
                }
            }
            MDDivider()
            HStack {
                Text("发现上次设备时自动重连")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                Spacer()
                MDSwitch(isOn: $autoReconnect)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
    }

    private func isOnline(_ record: PairRecord) -> Bool {
        adb.discovered.contains { device in
            device.host == record.host
            || record.mdnsName.map { device.name == $0 } == true
            || record.serial.map { device.name == $0 } == true
        }
    }
}

// MARK: - 性能快照

struct AdbPerfCard: View {
    @ObservedObject var adb: AdbModel

    private let order = ["CPU", "内存", "存储", "电量", "温度", "已开机"]
    private let icons: [String: String] = [
        "CPU": "cpu",
        "内存": "memorychip",
        "存储": "internaldrive",
        "电量": "battery.75",
        "温度": "thermometer.medium",
        "已开机": "clock",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("设备状态")
                    .font(MDType.labelSmall)
                    .tracking(0.6)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                Spacer()
                if adb.perfLoading {
                    MDIndeterminateBar().frame(width: 40)
                } else {
                    MDIconButton(symbol: "arrow.clockwise", size: 32, style: .tonal) {
                        Task { await adb.refreshPerf() }
                    }
                    .accessibilityLabel("刷新设备状态")
                }
            }

            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                      spacing: 10) {
                ForEach(order, id: \.self) { key in
                    HStack(spacing: 8) {
                        Image(systemName: icons[key] ?? "circle")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(key)
                                .font(MDType.labelSmall)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                            Text(adb.perf[key] ?? "—")
                                .font(.system(size: 14, weight: .semibold, design: .rounded))
                                .foregroundStyle(Color.md3OnSurface)
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.md3ContainerHigh)
                    }
                }
            }
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.md3ContainerLow)
        }
        .task(id: adb.connectedHost) {
            if adb.connectedHost != nil, adb.perf.isEmpty { await adb.refreshPerf() }
        }
    }
}
