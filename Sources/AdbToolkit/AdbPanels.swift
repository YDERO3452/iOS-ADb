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
    @State private var confirmSuspend = false
    @State private var confirmClearCache = false
    @State private var actionNotice: AppNotice?
    @State private var pendingPermission: PermissionChange?
    @State private var actionRunning: String?

    private struct PermissionChange: Identifiable {
        let id = UUID()
        let permission: RuntimePermission
        let grant: Bool
    }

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
                            if !detail.versionName.isEmpty {
                                MDDivider()
                                row("版本名", detail.versionName)
                            }
                            if !detail.versionCode.isEmpty {
                                MDDivider()
                                row("versionCode", detail.versionCode)
                            }
                            if !detail.targetSdk.isEmpty {
                                MDDivider()
                                row("targetSdk", detail.targetSdk)
                            }
                            if !detail.minSdk.isEmpty {
                                MDDivider()
                                row("minSdk", detail.minSdk)
                            }
                            MDDivider()
                            row("类型", detail.isSystem ? "系统应用" : "第三方应用")
                            MDDivider()
                            HStack {
                                Text("状态")
                                    .font(MDType.body)
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                Spacer(minLength: 12)
                                statusBadge(detail)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            if !detail.size.isEmpty { MDDivider(); row("安装包大小", detail.size) }
                            if !detail.dataSize.isEmpty { MDDivider(); row("数据目录大小", detail.dataSize) }
                            if !detail.installed.isEmpty { MDDivider(); row("安装时间", detail.installed) }
                            if !detail.updated.isEmpty { MDDivider(); row("更新时间", detail.updated) }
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
                                                    actionNotice = AppNotice(title: "操作未完成", message: reason)
                                                } else {
                                                    adb.append("已恢复 \(package)")
                                                    // 以设备回读为准，别让开关停在命令回显上
                                                    await adb.loadDisabledPackages()
                                                }
                                            }
                                            return
                                        }
                                        if let reason = adb.freezeRefusalReason(for: package) {
                                            actionNotice = AppNotice(title: "不能冻结", message: reason)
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

                        MDSection("暂停 / 清缓存", footer: "暂停后应用从桌面隐藏、不能启动，数据保留；恢复需要设备仍能连上 ADB。清缓存只删缓存文件。") {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("暂停应用")
                                        .font(MDType.body)
                                        .foregroundStyle(Color.md3OnSurface)
                                    Text(suspendSubtitle(detail))
                                        .font(MDType.labelSmall)
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                }
                                Spacer(minLength: 8)
                                MDTextAction("暂停", tint: Color.md3Error) {
                                    confirmSuspend = true
                                }
                                .disabled(detail.suspended == true || actionRunning != nil)
                                .opacity(detail.suspended == true || actionRunning != nil ? 0.38 : 1)
                                MDTextAction("恢复", tint: Color.md3Primary) {
                                    Task { await runSuspend(false) }
                                }
                                .disabled(detail.suspended == false || actionRunning != nil)
                                .opacity(detail.suspended == false || actionRunning != nil ? 0.38 : 1)
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 56)
                            MDDivider()
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("清除缓存")
                                        .font(MDType.body)
                                        .foregroundStyle(Color.md3OnSurface)
                                    Text("只删缓存文件，保留登录状态与数据")
                                        .font(MDType.labelSmall)
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                }
                                Spacer(minLength: 8)
                                if actionRunning == "clearCache" {
                                    MDIndeterminateBar().frame(width: 32)
                                } else {
                                    MDTextAction("清缓存", tint: Color.md3Error) {
                                        confirmClearCache = true
                                    }
                                    .disabled(actionRunning != nil)
                                    .opacity(actionRunning != nil ? 0.38 : 1)
                                }
                            }
                            .padding(.horizontal, 14)
                            .frame(minHeight: 56)
                        }

                        if !detail.codePath.isEmpty || !detail.dataDir.isEmpty {
                            MDSection("路径") {
                                if !detail.codePath.isEmpty { row("APK 路径", detail.codePath); MDDivider() }
                                if !detail.dataDir.isEmpty { row("数据目录", detail.dataDir) }
                            }
                        }

                        if !detail.runtimePermissions.isEmpty {
                            let permissions = detail.runtimePermissions.sorted {
                                if $0.granted != $1.granted { return $0.granted }
                                return $0.name < $1.name
                            }
                            MDSection("运行时权限（\(permissions.count)）", footer: runtimePermissionFooter(detail)) {
                                ForEach(Array(permissions.enumerated()), id: \.element.id) { index, permission in
                                    if index > 0 { MDDivider() }
                                    permissionRow(permission)
                                }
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
                            actionNotice = AppNotice(title: "不能冻结", message: reason)
                        } else {
                            adb.append("已冻结 \(package)")
                            await adb.loadDisabledPackages()
                        }
                    }
                }
            ]
        )
        .md3Dialog(
            title: "暂停应用",
            message: "暂停 \(package) 后它会从桌面隐藏、不能启动，数据保留。\n恢复需要设备仍能连上 ADB。",
            isPresented: $confirmSuspend,
            actions: [
                MDDialogAction(title: "取消") { confirmSuspend = false },
                MDDialogAction(title: "暂停", destructive: true) {
                    confirmSuspend = false
                    Task { await runSuspend(true) }
                }
            ]
        )
        .md3Dialog(
            title: "清除缓存",
            message: "只清理 \(package) 的缓存文件，保留登录状态与应用数据。\n设备不支持 --cache-only 时会提示，不会自动清除全部数据。",
            isPresented: $confirmClearCache,
            actions: [
                MDDialogAction(title: "取消") { confirmClearCache = false },
                MDDialogAction(title: "清除缓存", destructive: true) {
                    confirmClearCache = false
                    Task { await runClearCache() }
                }
            ]
        )
        .md3Dialog(
            title: pendingPermission?.grant == true ? "授予权限" : "撤销权限",
            message: permissionConfirmMessage(),
            isPresented: Binding(
                get: { pendingPermission != nil },
                set: { if !$0 { pendingPermission = nil } }
            ),
            actions: permissionDialogActions()
        )
        .md3Dialog(
            title: actionNotice?.title ?? "提示",
            message: actionNotice?.message ?? "",
            isPresented: Binding(
                get: { actionNotice != nil },
                set: { if !$0 { actionNotice = nil } }
            ),
            actions: [MDDialogAction(title: "好") { actionNotice = nil }]
        )
    }

    @ViewBuilder
    private func statusBadge(_ detail: AppDetail) -> some View {
        let labels = [
            isFrozen ? "已冻结" : nil,
            detail.suspended == true ? "已暂停" : nil
        ].compactMap { $0 }
        let abnormal = !labels.isEmpty
        Text(labels.isEmpty ? "正常" : labels.joined(separator: " · "))
            .font(MDType.label)
            .foregroundStyle(abnormal ? Color.md3OnTertiaryContainer
                                      : Color.md3OnSurfaceVariant)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(abnormal ? Color.md3TertiaryContainer
                                                : Color.md3ContainerHigh))
    }

    private func suspendSubtitle(_ detail: AppDetail) -> String {
        if let suspended = detail.suspended {
            return suspended ? "当前已暂停，数据保留" : "当前正常运行"
        }
        return "设备未报告暂停状态"
    }

    private func runtimePermissionFooter(_ detail: AppDetail) -> String {
        if detail.isSystem {
            return "系统应用的权限可能由系统固定或被策略拒绝；每次修改都会回读设备状态确认。"
        }
        return "通过 pm grant/revoke 修改，操作后自动回读设备状态确认。"
    }

    @ViewBuilder
    private func permissionRow(_ permission: RuntimePermission) -> some View {
        let special = AdbModel.isSpecialPermission(permission.name)
        let locked = special || permission.fixed
        let running = actionRunning == permission.name
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(permission.displayName)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color.md3OnSurface)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(permission.granted ? "已授予" : "未授予")
                    .font(MDType.labelSmall)
                    .foregroundStyle(permission.granted ? Color.md3OnPrimaryContainer
                                                        : Color.md3OnSurfaceVariant)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(permission.granted ? Color.md3PrimaryContainer
                                                                  : Color.md3ContainerHigh))
                    .lineLimit(1)
                if running {
                    MDIndeterminateBar().frame(width: 28)
                } else if !locked {
                    MDTextAction(permission.granted ? "撤销" : "授予",
                                 tint: permission.granted ? Color.md3Error : Color.md3Primary) {
                        pendingPermission = PermissionChange(permission: permission,
                                                             grant: !permission.granted)
                    }
                    .disabled(actionRunning != nil)
                    .opacity(actionRunning != nil ? 0.38 : 1)
                }
            }
            if locked {
                Text(special ? "特殊权限，不支持 pm grant/revoke，请在系统设置中调整"
                             : "权限被系统或设备策略固定，不能通过 ADB 修改")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3Error)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func permissionConfirmMessage() -> String {
        guard let change = pendingPermission else { return "" }
        if change.grant {
            return "将授予 \(package) 的 \(change.permission.name)。\n操作后会回读设备确认状态。"
        }
        return "将撤销 \(package) 的 \(change.permission.name)。\n依赖该权限的功能可能失效或崩溃；操作后会回读设备确认状态。"
    }

    private func permissionDialogActions() -> [MDDialogAction] {
        guard let change = pendingPermission else {
            return [MDDialogAction(title: "好") { pendingPermission = nil }]
        }
        return [
            MDDialogAction(title: "取消") { pendingPermission = nil },
            MDDialogAction(title: change.grant ? "授予" : "撤销", destructive: !change.grant) {
                let target = change
                pendingPermission = nil
                Task { await runPermissionChange(target) }
            }
        ]
    }

    private func runPermissionChange(_ change: PermissionChange) async {
        guard actionRunning == nil else { return }
        actionRunning = change.permission.name
        defer { actionRunning = nil }
        if let reason = await adb.setRuntimePermission(change.permission.name,
                                                        granted: change.grant,
                                                        package: package) {
            actionNotice = AppNotice(title: "权限修改失败", message: reason)
        }
    }

    private func runSuspend(_ suspended: Bool) async {
        guard actionRunning == nil else { return }
        actionRunning = suspended ? "suspend" : "unsuspend"
        defer { actionRunning = nil }
        if let reason = await adb.setAppSuspended(package, suspended: suspended) {
            actionNotice = AppNotice(title: "操作未完成", message: reason)
        }
    }

    private func runClearCache() async {
        guard actionRunning == nil else { return }
        actionRunning = "clearCache"
        defer { actionRunning = nil }
        if let reason = await adb.clearAppCache(package) {
            actionNotice = AppNotice(title: "清缓存失败", message: reason)
        }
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
                    MDSection(footer: "选完开关后点「装 APK」选文件；split 应用可一次多选 base + split APK。装完没自动打开，说明包名没解析出来。") {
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
