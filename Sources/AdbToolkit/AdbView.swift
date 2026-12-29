import ADBKit
import Foundation
import Network
import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct AdbView: View {

    @ObservedObject var model: CastModel
    @ObservedObject var adb: AdbModel
    var onClose: (() -> Void)? = nil

    @State private var connectPort = ""
    @State private var dirName = ""
    @State private var renameName = ""
    @State private var showSortMenu = false
    @State private var showFileMenu = false
    @State private var fileMenuTarget: FileEntry?
    @State private var selectingFiles = false
    @State private var selectedFilePaths: Set<String> = []
    @State private var pendingDeletion: [FileEntry] = []
    @State private var deletingFiles = false
    @AppStorage("adb.appGrid") private var usePackageGrid = false
    @State private var systemPackages: Set<String>?
    @State private var loadingPackages = false
    @State private var detailTab: AdbAppDetailTab = .manage
    /// 等待确认的冻结目标；非空时弹出 AppDialog，确认后才执行
    @State private var pendingFreeze: [String] = []
    @State private var freezeMessage = ""
    @State private var freezeRefusalMessage: String?
    @State private var pendingAppAction: PendingAppAction?
    @State private var showRecentFrozen = false
    @State private var shellText = ""
    /// ↑/↓ 翻 shellHistory 时的位置；nil 表示没在翻，输入框里是用户自己的草稿
    @State private var historyCursor: Int?
    @State private var historyDraft = ""
    @State private var page: AdbPage = .info
    @State private var terminalMode: TerminalPageMode = .shell
    /// 日志自动跟随最新；用户往回翻时暂停，点“回到最新”恢复
    @State private var logcatFollow = true
    @State private var showCast = false
    /// 功能中心 VNC / RDP 入口预选的协议；nil 表示沿用上次草稿
    @State private var remoteInitialKind: RemoteProtocolKind?
    @State private var showMirror = false
    @State private var showMirrorQuality = false
    @State private var showAbout = false
    @State private var showQRPairing = false {
        didSet { if showQRPairing { adb.closeOtherSheets(except: "qr") } }
    }

    /// 文件行「更多」菜单：下载、存相册按文件类型出现
    private func fileMenuActions() -> [AppDialogAction] {
        var items: [AppDialogAction] = []
        if let e = fileMenuTarget, !e.isDirectory {
            let ext = (e.name as NSString).pathExtension.lowercased()
            let isMedia = ["jpg", "jpeg", "png", "heic", "webp", "gif",
                           "mp4", "mov", "m4v", "3gp", "mkv"].contains(ext)
            items.append(AppDialogAction(title: "下载到「文件」") {
                if let target = fileMenuTarget { adb.startDownload(target) }
                fileMenuTarget = nil
            })
            if isMedia {
                items.append(AppDialogAction(title: "存到相册") {
                    if let target = fileMenuTarget { adb.startDownloadToAlbum(target) }
                    fileMenuTarget = nil
                })
            }
        }
        items.append(AppDialogAction(title: "重命名") {
            if let e = fileMenuTarget {
                renameName = e.name
                adb.renameTarget = e
            }
            fileMenuTarget = nil
        })
        items.append(AppDialogAction(title: "删除", destructive: true) {
            if let target = fileMenuTarget { pendingDeletion = [target] }
            fileMenuTarget = nil
        })
        items.append(AppDialogAction(title: "取消") { fileMenuTarget = nil })
        return items
    }

    /// 冻结前先在本地过一遍黑名单，再把要冻的包名列进确认框。
    /// 关键包不进入确认流程，直接给出拒绝原因。
    private func requestFreeze(_ packages: [String]) {
        guard !packages.isEmpty else {
            adb.notice = AppNotice(title: "冻结", message: "先选择要冻结的应用")
            return
        }
        var allowed: [String] = []
        var refused: [String] = []
        for package in Set(packages).sorted() {
            // 已冻结的不用再下一次 disable-user，免得把恢复记录重复一遍
            guard !adb.disabledPackages.contains(package) else { continue }
            if let reason = adb.freezeRefusalReason(for: package) {
                refused.append("\(package)：\(reason)")
            } else {
                allowed.append(package)
            }
        }
        guard !allowed.isEmpty else {
            if refused.isEmpty {
                adb.notice = AppNotice(title: "冻结", message: "选中的应用已经是冻结状态")
            } else {
                freezeRefusalMessage = refused.joined(separator: "\n")
            }
            return
        }
        var lines = ["将冻结 \(allowed.count) 个应用："]
        lines.append(contentsOf: allowed.prefix(10))
        if allowed.count > 10 { lines.append("…另有 \(allowed.count - 10) 个") }
        if !refused.isEmpty {
            lines.append("")
            lines.append("已跳过 \(refused.count) 个关键应用：")
            lines.append(contentsOf: refused.prefix(6))
            if refused.count > 6 { lines.append("…") }
        }
        lines.append("")
        lines.append("冻结会禁用应用但保留数据；恢复仍需这台设备能继续连上 ADB。")
        freezeMessage = lines.joined(separator: "\n")
        pendingFreeze = allowed
    }

    private func noticeDialogActions() -> [AppDialogAction] {
        var actions: [AppDialogAction] = []
        if let notice = adb.notice,
           let title = notice.primaryActionTitle,
           let action = notice.primaryAction {
            actions.append(AppDialogAction(title: title) {
                adb.notice = nil
                action()
            })
        }
        actions.append(AppDialogAction(title: "好") { adb.notice = nil })
        return actions
    }

    private func pendingAppActionActions() -> [AppDialogAction] {
        guard let action = pendingAppAction else {
            return [AppDialogAction(title: "好") { pendingAppAction = nil }]
        }
        return [
            AppDialogAction(title: "取消") { pendingAppAction = nil },
            AppDialogAction(title: action.confirmTitle, destructive: action.destructive) {
                let target = action
                pendingAppAction = nil
                Task { await performAppAction(target) }
            }
        ]
    }

    private func performAppAction(_ action: PendingAppAction) async {
        switch action {
        case .suspend(let package):
            if let reason = await adb.setAppSuspended(package, suspended: true) {
                adb.notice = AppNotice(title: "操作未完成", message: reason)
            }
        case .clearCache(let package):
            if let reason = await adb.clearAppCache(package) {
                adb.notice = AppNotice(title: "清缓存失败", message: reason)
            }
        case .clearData(let package):
            await adb.clearData(package)
        case .uninstall(let package):
            await adb.uninstall(package)
        case .uninstallBatch(let packages):
            await adb.uninstallSelected(packages)
        }
    }

    /// 最近冻结列表兼作恢复入口：点哪个就 pm enable 哪个
    private func recentFrozenActions() -> [AppDialogAction] {
        let frozen = adb.recentFrozen
        var items = frozen.map { package in
            AppDialogAction(title: "恢复 \(package)") {
                Task { await adb.restorePackages([package]) }
            }
        }
        if frozen.count > 1 {
            items.insert(AppDialogAction(title: "全部恢复") {
                Task { await adb.restorePackages(frozen) }
            }, at: 0)
        }
        items.append(AppDialogAction(title: "取消") {})
        return items
    }

    /// 下载/上传切到别的分页后也要能看到，不然任务在跑、界面上什么都没有
    private func transferBanner(name: String, percent: Double, isDownload: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isDownload ? "arrow.down.circle" : "arrow.up.circle")
                .font(.system(size: 14))
                .foregroundStyle(Color.appAccent)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(isDownload ? "正在下载" : "正在上传") \(name)")
                    .font(AppType.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "\(Int(percent * 100))%")
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
            }
            Spacer(minLength: 0)
            AppTextAction("取消", tint: Color.appError) {
                if isDownload { adb.cancelDownload() } else { adb.cancelUpload() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private func installBanner(_ name: String) -> some View {
        HStack(spacing: 10) {
            AppIndeterminateBar()
                .frame(width: 54)
            VStack(alignment: .leading, spacing: 1) {
                Text("正在安装 \(name)")
                    .font(AppType.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("等设备确认，不会卡住")
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
            }
            Spacer(minLength: 0)
            AppTextAction("取消", tint: Color.appError) { adb.installTask?.cancel() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial)
    }

    private var topSubtitle: String {
        guard let host = adb.connectedHost else { return "设备控制 · 局域网工具" }
        return "\(host):\(adb.connectedPort)"
    }

    private var connectedDeviceHeader: some View {
        HStack(spacing: 13) {
            ZStack {
                RoundedRectangle(cornerRadius: 15, style: .continuous)
                    .fill(Color.green.opacity(0.14))
                Image(systemName: "iphone.gen3")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(Color.green)
            }
            .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text("已连接设备")
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.appLabel)
                    Circle()
                        .fill(Color.green)
                        .frame(width: 6, height: 6)
                }
                Text(topSubtitle)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.appSecondaryLabel)
            }

            Spacer(minLength: 8)
            Text("在线")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(Color.green)
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .background(Color.green.opacity(0.12), in: Capsule())
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(Color.appCard.opacity(0.72))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.appStroke.opacity(0.22))
                .frame(height: 0.7)
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                AppTopBar(adb.connectedHost == nil ? "Adb Toolkit" : "设备",
                         subtitle: topSubtitle) {
                    HStack(spacing: 0) {
                        topBarIcon("link", "配对设备") {
                            adb.showPairing = true
                        }
                        if adb.connectedHost != nil {
                            topBarIcon("power", "断开连接", tint: Color.appError) {
                                adb.disconnect(userInitiated: true)
                                page = .info
                            }
                        }
                        if let onClose {
                            topBarIcon("xmark", "关闭控制台") { onClose() }
                        } else {
                            topBarIcon("rectangle.on.rectangle", "投屏") { showCast = true }
                        }
                        topBarIcon("info.circle", "关于") { showAbout = true }
                    }
                }

                if let name = adb.installName {
                    installBanner(name)
                } else if let name = adb.downloadingName {
                    transferBanner(name: name, percent: adb.downloadPercent, isDownload: true)
                } else if let name = adb.uploadingName {
                    transferBanner(name: name, percent: adb.uploadPercent, isDownload: false)
                }

                if adb.connectedHost != nil {
                    connectedDeviceHeader
                    AppTabRow(items: AdbPage.allCases,
                             title: { $0.title },
                             selection: $page)
                }

                if adb.connectedHost != nil, page == .terminal {
                    VStack(spacing: 0) {
                        AppTabRow(items: TerminalPageMode.allCases,
                                 title: { $0.title },
                                 selection: $terminalMode)
                        if terminalMode == .shell {
                            // 交互终端自己管滚动和底部输入行，不能跟着整页一起滚
                            TerminalView(adb: adb)
                        } else {
                            ScrollView(showsIndicators: false) {
                                console
                                    .padding(.horizontal, 16)
                                    .padding(.top, 8)
                                    .padding(.bottom, 24)
                            }
                        }
                    }
                } else if adb.connectedHost != nil, page == .logs {
                    pageContent
                } else {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        if adb.connectedHost != nil {
                            pageContent
                                .transition(.opacity)
                                .animation(.easeOut(duration: 0.2), value: page)
                        } else {
                            FeatureHubView(adb: adb,
                                           openADB: { adb.showPairing = true },
                                           openCast: { showCast = true },
                                           openRemote: { kind in
                                               remoteInitialKind = kind
                                               adb.showRemoteDesktop = true
                                           })
                            deviceList
                            scanStatus
                        }
                        // 已连接时整个未连接区块都不渲染，灰字不会残留
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
                .id(page == .files ? adb.currentPath : "")
                .safeAreaInset(edge: .bottom, spacing: 0) { batchBar }
                }
            }
            .background(AppBackground())
            .toolbar(.hidden, for: .navigationBar)
            .onChange(of: topSubtitle) { _, _ in
                systemPackages = nil
                finishFileSelection()
                finishPackageSelection()
            }
            .onChange(of: adb.currentPath) { _, _ in finishFileSelection() }
            .fullScreenCover(isPresented: $showCast) {
                ContentView(model: model, adb: adb)
            }
            .fullScreenCover(isPresented: $showMirror) {
                MirrorView(adb: adb)
            }
            .sheet(isPresented: $showAbout) { AboutView(adb: adb) }
            .sheet(isPresented: $showMirrorQuality) { MirrorQualitySheet() }
            .fullScreenCover(item: $adb.previewTarget) { target in
                FilePreviewScreen(adb: adb, target: target)
            }
            .sheet(isPresented: $adb.showLocalFiles) { LocalFilesSheet(adb: adb) }
            .sheet(isPresented: $adb.showLANScanner) { LANScannerSheet() }
            .sheet(isPresented: $adb.showSmb) { SmbSheet() }
            .fullScreenCover(isPresented: $adb.showSSH) { SSHSheet() }
            .fullScreenCover(isPresented: $adb.showRemoteDesktop) {
                RemoteDesktopSheet(initialKind: remoteInitialKind)
            }
            .sheet(isPresented: $adb.showPrint) { PrintSheet() }
            .sheet(isPresented: $adb.showCameras) { CameraSheet() }
            .sheet(isPresented: $adb.showHomeAssistant) { HomeAssistantSheet() }
            .sheet(isPresented: $adb.showTorrents) { TorrentSheet() }
            .sheet(isPresented: $adb.showDownloadShare) {
                // 下载完成后直接给出口：存到「文件」、存相册、发送到别处
                if let url = adb.downloadResult {
                    ActivityShareSheet(items: [url])
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                }
            }
            .sheet(isPresented: $adb.showPairing) { AdbPairingSheet(adb: adb, showQRPairing: $showQRPairing) }
            .sheet(isPresented: $showQRPairing) { QRCodePairingView(adb: adb) }
            .sheet(isPresented: $adb.showRecordOptions) { AdbRecordOptionsSheet(adb: adb) }
            .sheet(isPresented: $adb.showInstallOptions) { AdbInstallOptionsSheet(adb: adb) }
            .sheet(item: $adb.appDetail) { detail in
                AdbAppDetailSheet(adb: adb, package: detail.package, tab: detailTab)
            }
            .onAppear {
                adb.closeQRPairing = { showQRPairing = false }
                adb.qrPairingOpen = { showQRPairing }
                adb.loadHistory()
                adb.startDiscovery()
                adb.startPortScan()
            }
            // 扫描是异步的，2 秒时可能还没扫到上次那台；多等几轮再放弃。
            // 用 .task 自己的生命周期，页面关掉后不再继续重连。
            .task { await adb.autoConnectAfterDiscovery(attempts: 4, delay: 2) }
            .sheet(isPresented: Binding(
                get: { adb.pickerIntent != nil },
                set: { if !$0 { adb.pickerIntent = nil } }
            )) {
                // 一律按「所有文件」打开：iOS 没有 apk 的 UTType，限定类型会让文件变灰点不动
                DocumentPicker(allowsMultiple: adb.pickerIntent == .installApk,
                               asCopy: adb.pickerIntent != .uploadFolder,
                               contentTypes: adb.pickerIntent == .uploadFolder ? [.folder] : [.item]) { urls in
                    let intent = adb.pendingPicker
                    adb.clearPendingPicker()
                    adb.pickerIntent = nil
                    guard let url = urls.first else { return }
                    Task {
                        switch intent {
                        case .installApk:
                            let apks = urls
                            adb.installName = apks.count == 1
                                ? url.lastPathComponent
                                : "\(apks.count) 个 APK（\(url.lastPathComponent) 等）"
                            adb.installTask = Task {
                                if apks.count == 1 {
                                    await adb.installApkWithOptions(url)
                                } else {
                                    await adb.installApkMultipleWithOptions(apks)
                                }
                                adb.installName = nil
                                adb.installTask = nil
                            }
                        case .uploadFile: adb.startUpload(url)
                        case .uploadFolder: adb.startUpload(url, folder: true)
                        case .none: break
                        }
                    }
                }
            }
            .appDialog(
                title: "导出 APK",
                message: adb.exportNotice ?? "",
                isPresented: Binding(
                    get: { adb.exportNotice != nil },
                    set: { if !$0 { adb.exportNotice = nil } }
                ),
                actions: [AppDialogAction(title: "好") { adb.exportNotice = nil }]
            )
            .appDialog(
                title: adb.notice?.title ?? "提示",
                message: adb.notice?.message ?? "",
                isPresented: Binding(
                    get: { adb.notice != nil },
                    set: { if !$0 { adb.notice = nil } }
                ),
                actions: noticeDialogActions()
            )
            .appDialog(
                title: "冻结 \(pendingFreeze.count) 个应用",
                message: freezeMessage,
                isPresented: Binding(
                    get: { !pendingFreeze.isEmpty },
                    set: { if !$0 { pendingFreeze = [] } }
                ),
                actions: [
                    AppDialogAction(title: "取消") { pendingFreeze = [] },
                    AppDialogAction(title: "冻结", destructive: true) {
                        let targets = pendingFreeze
                        pendingFreeze = []
                        Task { await adb.freezePackages(targets) }
                    }
                ]
            )
            .appDialog(
                title: "不能冻结",
                message: freezeRefusalMessage ?? "",
                isPresented: Binding(
                    get: { freezeRefusalMessage != nil },
                    set: { if !$0 { freezeRefusalMessage = nil } }
                ),
                actions: [AppDialogAction(title: "好") { freezeRefusalMessage = nil }]
            )
            .appDialog(
                title: pendingAppAction?.title ?? "提示",
                message: pendingAppAction?.message ?? "",
                isPresented: Binding(
                    get: { pendingAppAction != nil },
                    set: { if !$0 { pendingAppAction = nil } }
                ),
                actions: pendingAppActionActions()
            )
            .appMenu(
                title: "最近冻结",
                isPresented: $showRecentFrozen,
                items: recentFrozenActions()
            )
            .appDialog(
                title: "新建目录",
                field: AppDialogField(placeholder: "目录名", text: $dirName),
                isPresented: $adb.showNewDir,
                actions: [
                    AppDialogAction(title: "取消") { dirName = ""; adb.showNewDir = false },
                    AppDialogAction(title: "创建") {
                        // 必须先把输入框的值取出来：Task 是异步排队的，等它真正跑起来，
                        // 下面这两行已经把 dirName 清空了，传进去就是空串，guard 直接 return，
                        // 表现就是"点了创建什么都不发生"
                        let name = dirName
                        dirName = ""
                        adb.showNewDir = false
                        Task { await adb.createDirectory(name: name) }
                    }
                ]
            )
            .appDialog(
                title: "重命名",
                field: AppDialogField(placeholder: "新名称", text: $renameName),
                isPresented: Binding(
                    get: { adb.renameTarget != nil },
                    set: { if !$0 { adb.renameTarget = nil } }
                ),
                actions: [
                    AppDialogAction(title: "取消") { adb.renameTarget = nil },
                    AppDialogAction(title: "确定") {
                        // 同"新建目录"：先快照 target 和名字，再清空状态
                        if let target = adb.renameTarget {
                            let name = renameName
                            renameName = ""
                            adb.renameTarget = nil
                            Task { await adb.renameEntry(target, to: name) }
                        } else {
                            renameName = ""
                        }
                    }
                ]
            )
            .appMenu(
                title: "排序方式",
                isPresented: $showSortMenu,
                items: FileSortMode.allCases.map { mode in
                    AppDialogAction(title: mode.rawValue) { adb.fileSort = mode }
                }
            )
            .appMenu(
                isPresented: $showFileMenu,
                items: fileMenuActions()
            )
            .appDialog(
                title: "删除 \(pendingDeletion.count) 项？",
                message: deletionMessage,
                isPresented: Binding(
                    get: { !pendingDeletion.isEmpty },
                    set: { if !$0 { pendingDeletion = [] } }
                ),
                actions: [
                    AppDialogAction(title: "取消") { pendingDeletion = [] },
                    AppDialogAction(title: "删除", destructive: true) { deleteFiles() }
                ]
            )
        }
    }

    // MARK: 未连接时的状态

    /// 没连上时只给状态和下一步，不把终端和命令堆在首页
    private var scanStatus: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                if adb.busy {
                    AppIndeterminateBar().frame(width: 40)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.appSecondaryLabel)
                }
                Text(scanStatusText)
                    .font(AppType.label)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(1)
            }

            if adb.discovered.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("手机端要打开「无线调试」")
                        .font(AppType.bodyStrong)
                        .foregroundStyle(Color.appLabel)
                    Text("Android 11 以上：开发者选项 → 无线调试，勾选“始终允许”。老机型先 USB 执行 adb tcpip 5555。")
                        .font(AppType.label)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 2)
            }

            DisclosureGroup {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(adb.lines.suffix(20)) { line in
                        Text(line.text)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color.appSecondaryLabel)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                Text("扫描日志")
                    .font(AppType.label)
                    .foregroundStyle(Color.appAccent)
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.appCard)
        }
    }

    /// 局域网扫描不依赖 ADB 设备，未连接控制台首页也要有显眼入口
    private var lanScannerCard: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            adb.showLANScanner = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.appAccentSoft)
                    Image(systemName: "wifi")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.appAccentSoftText)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("局域网扫描")
                        .font(AppType.title)
                        .foregroundStyle(Color.appLabel)
                    Text("发现同一 Wi-Fi 下的设备、开放服务与摄像头/电视")
                        .font(AppType.label)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.appStroke)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.appCard))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(AppInteractionStyle(stateLayer: Color.appAccent,
                                       shape: RoundedRectangle(cornerRadius: 12, style: .continuous)))
        .accessibilityLabel("局域网扫描")
        .accessibilityHint("扫描同一 Wi-Fi 下的设备与开放服务，不需要连接 ADB 设备")
    }

    /// SMB 不依赖 ADB 设备，未连接控制台首页也要有显眼入口
    private var smbCard: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            adb.showSmb = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.appAccentSoft)
                    Image(systemName: "externaldrive.connected.to.line.below")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.appAccentSoftText)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("局域网文件 SMB")
                        .font(AppType.title)
                        .foregroundStyle(Color.appLabel)
                    Text("访问电脑共享文件夹，不用连接 ADB 设备")
                        .font(AppType.label)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.appStroke)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.appCard))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(AppInteractionStyle(stateLayer: Color.appAccent,
                                       shape: RoundedRectangle(cornerRadius: 12, style: .continuous)))
        .accessibilityLabel("局域网文件 SMB")
        .accessibilityHint("打开 SMB 局域网文件，不需要连接 ADB 设备")
    }

    /// SSH 终端与 SMB 同级：不依赖 ADB 设备，未连接控制台首页直接进入
    private var sshCard: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            adb.showSSH = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.appAccentSoft)
                    Image(systemName: "terminal")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.appAccentSoftText)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("SSH 终端")
                        .font(AppType.title)
                        .foregroundStyle(Color.appLabel)
                    Text("连接 Linux / macOS / 路由器，密码或密钥登录")
                        .font(AppType.label)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.appStroke)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.appCard))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(AppInteractionStyle(stateLayer: Color.appAccent,
                                       shape: RoundedRectangle(cornerRadius: 12, style: .continuous)))
        .accessibilityLabel("SSH 终端")
        .accessibilityHint("打开 SSH 终端，密码或密钥连接远程主机，不需要连接 ADB 设备")
    }

    /// 远程桌面与 SMB/SSH 同级：不依赖 ADB 设备，未连接控制台首页直接进入
    private var remoteDesktopCard: some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            adb.showRemoteDesktop = true
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.appAccentSoft)
                    Image(systemName: "display")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.appAccentSoftText)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text("远程桌面")
                        .font(AppType.title)
                        .foregroundStyle(Color.appLabel)
                    Text("VNC / RDP 连接 Windows / macOS / Linux 桌面")
                        .font(AppType.label)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.appStroke)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.appCard))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(AppInteractionStyle(stateLayer: Color.appAccent,
                                       shape: RoundedRectangle(cornerRadius: 12, style: .continuous)))
        .accessibilityLabel("远程桌面")
        .accessibilityHint("打开远程桌面，使用 VNC 或 RDP 连接电脑桌面，不需要连接 ADB 设备")
    }

    /// 未连接控制台首页的功能卡片通用模板（系统原生 容器 + 状态层）。
    private func homeToolCard(title: String, subtitle: String, symbol: String,
                              hint: String, action: @escaping () -> Void) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            action()
        } label: {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.appAccentSoft)
                    Image(systemName: symbol)
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.appAccentSoftText)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(AppType.title)
                        .foregroundStyle(Color.appLabel)
                    Text(subtitle)
                        .font(AppType.label)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.appStroke)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.appCard))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(AppInteractionStyle(stateLayer: Color.appAccent,
                                       shape: RoundedRectangle(cornerRadius: 12, style: .continuous)))
        .accessibilityLabel(title)
        .accessibilityHint(hint)
    }

    private var printCard: some View {
        homeToolCard(title: "打印",
                     subtitle: "发现局域网打印机，AirPrint 打印 PDF / 图片 / 文本",
                     symbol: "printer",
                     hint: "打开 AirPrint 打印，不需要连接 ADB 设备") {
            adb.showPrint = true
        }
    }

    private var cameraCard: some View {
        homeToolCard(title: "RTSP 监控",
                     subtitle: "发现 ONVIF 摄像头免输 IP，或按品牌自动拼地址",
                     symbol: "video",
                     hint: "打开 RTSP 摄像头监控，不需要连接 ADB 设备") {
            adb.showCameras = true
        }
    }

    private var homeAssistantCard: some View {
        homeToolCard(title: "Home Assistant",
                     subtitle: "官方 REST + WebSocket API：实体状态与开关控制",
                     symbol: "house.fill",
                     hint: "连接 Home Assistant，查看和控制智能家居实体") {
            adb.showHomeAssistant = true
        }
    }

    private var torrentCard: some View {
        homeToolCard(title: "磁力 / 种子下载",
                     subtitle: "粘贴磁力或选择 .torrent，下载到 App 文件区（前台运行）",
                     symbol: "arrow.down.circle",
                     hint: "打开磁力与种子下载器，保存到 App 文件区") {
            adb.showTorrents = true
        }
    }

    /// 唯一的状态来源：只报结果，不解释协议，也不再和下面的空状态卡片说同一件事
    private var scanStatusText: String {
        if !adb.discovered.isEmpty {
            return "发现 \(adb.discovered.count) 台设备"
        }
        if !adb.probedHosts.isEmpty {
            return "发现 \(adb.probedHosts.count) 个 5555 地址"
        }
        if adb.portScanDone {
            return "没找到设备"
        }
        return "正在查找设备…"
    }

    // MARK: 分页

    /// 连上之后像甲壳虫那样按功能分栏，不再把所有东西堆在一页里
    private var pageBar: some View {
        // 参考 scrcpy / 甲壳虫：分页用一条横向胶囊，选中的填实色。
        // 之前是 3×2 的网格，跟下面的工具网格叠在一起，整屏全是格子，看着乱。
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(AdbPage.allCases) { item in
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        withAnimation(.snappy(duration: 0.22)) { page = item }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: item.symbol)
                                .font(.system(size: 12, weight: .medium))
                            Text(item.title)
                                .font(.system(size: 13, weight: .medium))
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .foregroundStyle(page == item
                                         ? Color.appAccentSoftText
                                         : Color.appSecondaryLabel)
                        .background(
                            Capsule(style: .continuous)
                                .fill(page == item
                                      ? Color.appAccentSoft
                                      : Color.appCardRaised)
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 1)
        }
    }

    @ViewBuilder
    private var pageContent: some View {
        switch page {
        case .info:
            VStack(alignment: .leading, spacing: 20) {
                infoCard
                AdbPerfCard(adb: adb)
                actionRow
                if adb.screenshot != nil { screenshotCard }
                AdbStatusCard(adb: adb)
            }
        case .apps:
            VStack(alignment: .leading, spacing: 14) {
                packageSection
                AdbProcessCard(adb: adb)
            }
        case .files:
            fileSection
        case .logs:
            logcatSection
        case .remote:
            VStack(alignment: .leading, spacing: 14) {
                AdbTouchPad(adb: adb)
                keypad
            }
        case .terminal:
            console
        }
    }

    // MARK: 设备列表

    private var deviceList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ADB 无线调试设备")
                    .font(AppType.labelSmall)
                    .tracking(0.6)
                    .foregroundStyle(Color.appSecondaryLabel)
                Spacer()
                if !adb.probedHosts.isEmpty {
                    Text(verbatim: "扫描 \(adb.probedHosts.count)")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background { Capsule().fill(Color.appCardRaised) }
                }
                AppIconButton(symbol: "arrow.clockwise", size: 30, style: .tonal) {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    adb.startDiscovery()
                    adb.lastPortScanAt = nil
                    adb.startPortScan(force: true)
                }
                .accessibilityLabel("重新搜索设备")
            }

            HStack(spacing: 8) {
                Image(systemName: "plus.magnifyingglass")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.appSecondaryLabel)
                TextField("IP 或 IP:端口", text: $connectPort)
                    .keyboardType(.numbersAndPunctuation)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.system(size: 13, design: .monospaced))
                Button(adb.busy && adb.connectedHost == nil ? "连接中" : "连接") {
                    let raw = connectPort.trimmingCharacters(in: .whitespaces)
                    guard !raw.isEmpty, !adb.busy else { return }
                    // IPv6 自带冒号，不能再按 ":" 拆端口，整体当地址、端口走默认
                    if raw.filter({ $0 == ":" }).count >= 2 {
                        Task { await adb.connect(host: raw, port: 5555) }
                        return
                    }
                    let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
                    let host = String(parts[0]).trimmingCharacters(in: .whitespaces)
                    guard !host.isEmpty else {
                        adb.append("先填设备 IP")
                        return
                    }
                    if parts.count > 1, !parts[1].isEmpty {
                        guard let port = UInt16(parts[1]) else {
                            adb.append("端口写成 1–65535 的数字")
                            return
                        }
                        Task { await adb.connect(host: host, port: port) }
                    } else {
                        Task { await adb.connect(host: host, port: 5555) }
                    }
                }
                .font(AppType.label)
                .foregroundStyle(Color.appAccentSoftText)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background { Capsule().fill(Color.appAccentSoft) }
                .disabled(adb.busy)
                .opacity(adb.busy ? 0.5 : 1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.appCardRaised)
            }

            // 连接失败这类信息以前只在终端页可见，这里给一行状态，别让人干等着
            if adb.connectedHost == nil, let notice = adb.discoveryNotice {
                Text(notice)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            } else if adb.connectedHost == nil, let last = adb.lines.last?.text, !last.isEmpty {
                Text(last)
                    .font(AppType.labelSmall)
                    .foregroundStyle(last.contains("连接失败") || last.contains("错误")
                                     ? Color.appError : Color.appSecondaryLabel)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }

            if let name = adb.uploadingName {
                HStack(spacing: 10) {
                    ProgressView(value: adb.uploadPercent)
                        .tint(Color.appAccent)
                        .frame(maxWidth: .infinity)
                    Text(verbatim: "传 \(name) \(Int(adb.uploadPercent * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(1)
                    Button {
                        adb.cancelUpload()
                    } label: {
                        Text("取消")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.appError)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.appCardRaised))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)
            }

            if let name = adb.previewBusyName {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Color.appAccent)
                    Text("正在打开 \(name)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        adb.cancelPreview()
                    } label: {
                        Text("取消")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.appError)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.appCardRaised))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)
            }

            let rows = mergedRows

            if rows.isEmpty {
                Text("还没有设备")
                    .font(AppType.body)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.appCard))
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                        Button {
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                            Task { await adb.connect(host: row.host, port: row.port) }
                        } label: {
                            HStack(spacing: 12) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(Color.appCardRaised)
                                    Image(systemName: "terminal")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(Color.appSecondaryLabel)
                                }
                                .frame(width: 38, height: 38)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.name)
                                        .font(.system(size: 15, weight: .semibold))
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        Text(verbatim: "\(row.host):\(row.port)")
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(Color.appSecondaryLabel)
                                        if !row.source.isEmpty {
                                            Text(row.source)
                                                .font(AppType.labelSmall)
                                                .foregroundStyle(Color.appSecondaryLabel.opacity(0.8))
                                        }
                                    }
                                }
                                Spacer(minLength: 0)
                                if adb.connectedHost == row.host {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.appAccent)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Color.appStroke)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < rows.count - 1 { AppDivider() }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.appCard))
            }
        }
    }

    private struct Row: Identifiable {
        let id: String
        let name: String
        let host: String
        let port: UInt16
        var source: String = ""
    }

    /// ADB 设备只有三种来源：mDNS 广播（_adb-tls-connect）、本网段 5555 自扫、上次连过的记录。
    /// 投屏那边的 DLNA / SSDP 结果一律不进这里——协议不同，设备也不同。
    private var mergedRows: [Row] {
        var rows = adb.discovered.map {
            Row(id: $0.id, name: $0.name, host: $0.host, port: $0.port, source: "无线调试广播")
        }
        var knownHosts = Set(rows.map(\.host))

        for host in adb.probedHosts where !knownHosts.contains(host) {
            if host == "127.0.0.1" {
                rows.append(Row(id: "scan-\(host)", name: "本机虚拟机", host: host, port: 5555, source: "本机回环"))
            } else {
                rows.append(Row(id: "scan-\(host)", name: "ADB 设备", host: host, port: 5555, source: "网段扫描"))
            }
            knownHosts.insert(host)
        }

        // 历史设备只留在「历史设备」面板里，不再混进当前设备列表：
        // 换 Wi-Fi 后旧网段的记录会被当成在线设备显示，用户根本分不清。
        return rows
    }

    // MARK: 信息与操作

    private func topBarIcon(_ symbol: String, _ label: String,
                            tint: Color = Color.appSecondaryLabel,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleStyle())
        .accessibilityLabel(label)
    }

    private var infoCard: some View {
        AppSection("设备信息") {
            let keys = adb.info.keys.sorted()
            ForEach(Array(keys.enumerated()), id: \.offset) { index, key in
                if index > 0 { AppDivider() }
                AppRow(key) {
                    Text(adb.info[key] ?? "")
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private var actionRow: some View {
        LazyVGrid(
            columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 3),
            spacing: 10
        ) {
            actionButton("play.rectangle", "实时镜像") { showMirror = true }
            actionButton("slider.horizontal.3", "镜像画质") { showMirrorQuality = true }
            actionButton("camera", "截图") { Task { await adb.captureScreenshot() } }
            actionButton("record.circle", adb.recording ? "停止录制" : "录屏") {
                if adb.recording { adb.stopRecording() } else { adb.showRecordOptions = true }
            }
            actionButton("square.and.arrow.up", "装 APK") { adb.requestPicker(.installApk) }
            actionButton("gearshape", "安装选项") { adb.showInstallOptions = true }
            actionButton("arrow.clockwise.circle", "重启") { Task { await adb.reboot() } }
            actionButton("bell", "通知栏") { Task { await adb.expandNotifications() } }
            actionButton("bell.slash", "收起") { Task { await adb.collapseNotifications() } }
            actionButton("rectangle.on.rectangle", "最近任务") { Task { await adb.key(187) } }
            actionButton("lock", "亮灭屏") { Task { await adb.toggleScreenPower() } }
            actionButton("gauge", "状态") { Task { await adb.refreshStatus() } }
            actionButton("speaker.plus", "音量+") { Task { await adb.key(24) } }
        }
    }

    private func actionButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 20, weight: .regular))
                Text(title)
                    .font(AppType.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(Color.appSecondarySoftText)
            .frame(maxWidth: .infinity, minHeight: 62)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.appSecondarySoft))
        }
        .buttonStyle(.plain)
    }

    private var screenshotCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("截图")
                .font(AppType.labelSmall)
                .tracking(0.6)
                .foregroundStyle(Color.appSecondaryLabel)
            if let image = adb.screenshot {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 180)
                    .frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            }
        }
    }

    // MARK: 应用管理

    private enum PackageFilter: String, CaseIterable {
        case user = "用户"
        case system = "系统"
        case all = "全部"
    }

    private var packageFilter: PackageFilter {
        guard adb.showSystemApps else { return .user }
        return systemPackages == nil ? .all : .system
    }

    private func selectPackageFilter(_ filter: PackageFilter) async {
        guard !loadingPackages, filter != packageFilter, let client = adb.client else { return }
        let host = adb.connectedHost
        let port = adb.connectedPort
        loadingPackages = true
        defer { loadingPackages = false }
        var system: Set<String>?
        if filter == .system {
            do {
                let output = try await client.shell("pm list packages -s", timeout: 15)
                guard adb.connectedHost == host, adb.connectedPort == port else { return }
                let names = output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
                    guard line.hasPrefix("package:") else { return nil }
                    return String(line.dropFirst("package:".count))
                }
                guard !names.isEmpty else {
                    adb.notice = AppNotice(title: "系统应用", message: "未读取到系统应用")
                    return
                }
                system = Set(names)
            } catch {
                guard adb.connectedHost == host, adb.connectedPort == port else { return }
                adb.notice = AppNotice(title: "读取失败", message: error.localizedDescription)
                return
            }
        }
        adb.selectedPackages.removeAll()
        if adb.showSystemApps != (filter != .user) {
            await adb.toggleSystemApps()
        }
        guard adb.connectedHost == host, adb.connectedPort == port else { return }
        systemPackages = system
    }

    private var visiblePackages: [String] {
        let query = adb.packageQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let system = adb.showSystemApps ? systemPackages : nil
        guard system != nil || !query.isEmpty else { return adb.packages }
        return adb.packages.filter { package in
            (system?.contains(package) ?? true) && (query.isEmpty || package.localizedCaseInsensitiveContains(query))
        }
    }

    private func openPackage(_ package: String, tab: AdbAppDetailTab = .manage) {
        detailTab = tab
        Task { await adb.loadAppDetail(package) }
    }

    private func toggleFreeze(_ package: String) {
        if adb.disabledPackages.contains(package) {
            Task { await adb.restorePackages([package]) }
        } else {
            requestFreeze([package])
        }
    }

    private func finishPackageSelection() {
        adb.batchMode = false
        adb.selectedPackages.removeAll()
    }

    private var packageSection: some View {
        let packages = visiblePackages
        return VStack(alignment: .leading, spacing: 12) {
            AppPageHeader("应用") {
                AppTextAction("安装 APK") { adb.requestPicker(.installApk) }
                    .accessibilityHint("可多选安装拆分 APK")
                    .disabled(adb.installName != nil)
                AppIconAction(usePackageGrid ? "list.bullet" : "square.grid.2x2",
                              usePackageGrid ? "列表" : "网格") { usePackageGrid.toggle() }
                AppTextAction(adb.batchMode ? "完成" : "选择") {
                    if adb.batchMode { finishPackageSelection() } else { adb.batchMode = true }
                }
            }
            AppSearchField(text: $adb.packageQuery, placeholder: "搜索包名", mono: true)
            Picker("应用类型", selection: Binding(
                get: { packageFilter },
                set: { filter in Task { await selectPackageFilter(filter) } }
            )) {
                ForEach(PackageFilter.allCases, id: \.self) { filter in
                    Text(filter.rawValue).tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .disabled(loadingPackages)

            HStack(spacing: 8) {
                Text("\(packages.count) 个应用")
                    .font(AppType.label)
                    .foregroundStyle(Color.appSecondaryLabel)
                Spacer(minLength: 0)
                if !adb.recentFrozen.isEmpty {
                    Button { showRecentFrozen = true } label: {
                        Label("最近冻结 · \(adb.recentFrozen.count)", systemImage: "snowflake")
                            .font(AppType.label)
                            .foregroundStyle(Color.appAccent)
                            .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 4)

            if loadingPackages {
                AppIndeterminateBar().padding(.vertical, 28)
            } else if packages.isEmpty {
                browserEmptyState("square.grid.2x2", adb.packages.isEmpty ? "未读取到应用" : "没有匹配的应用")
            } else if usePackageGrid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 10)], spacing: 10) {
                    ForEach(packages, id: \.self) { package in
                        packageTile(package)
                    }
                }
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(packages, id: \.self) { package in
                        packageRow(package)
                        if package != packages.last { AppDivider().padding(.leading, 64) }
                    }
                }
                .background(Color.appCard.opacity(0.76), in: RoundedRectangle(cornerRadius: AppShape.medium))
            }
        }
        .onChange(of: adb.packageQuery) { _, _ in adb.selectedPackages.formIntersection(packages) }
    }

    private func packageRow(_ package: String) -> some View {
        let frozen = adb.disabledPackages.contains(package)
        let selected = adb.batchMode && adb.selectedPackages.contains(package)
        return HStack(spacing: 4) {
            Button {
                if adb.batchMode { adb.toggleSelection(package) } else { openPackage(package) }
            } label: {
                HStack(spacing: 10) {
                    if adb.batchMode { selectionMark(selected) }
                    AdbPackageIcon(package: package)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            Text(AdbPackageIcon.title(for: package))
                                .font(AppType.bodyStrong)
                                .foregroundStyle(Color.appLabel)
                                .lineLimit(1)
                            if frozen { frozenMark }
                        }
                        Text(package)
                            .font(AppType.labelSmall)
                            .foregroundStyle(Color.appSecondaryLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !adb.batchMode {
                AppTextAction(frozen ? "恢复" : "冻结") { toggleFreeze(package) }
                packageMenu(package)
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .background(selected ? Color.appAccent.opacity(0.10) : Color.clear)
    }

    private func packageTile(_ package: String) -> some View {
        let selected = adb.batchMode && adb.selectedPackages.contains(package)
        return ZStack(alignment: .topTrailing) {
            Button {
                if adb.batchMode { adb.toggleSelection(package) } else { openPackage(package) }
            } label: {
                VStack(spacing: 5) {
                    AdbPackageIcon(package: package, size: 52)
                        .overlay(alignment: .bottomLeading) {
                            if adb.disabledPackages.contains(package) { frozenMark }
                        }
                    Text(AdbPackageIcon.title(for: package))
                        .font(AppType.bodyStrong)
                        .foregroundStyle(Color.appLabel)
                        .lineLimit(1)
                    Text(package)
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 8)
                .padding(.top, 22)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleStyle())
            if adb.batchMode {
                selectionMark(selected).padding(8).allowsHitTesting(false)
            } else {
                packageMenu(package)
            }
        }
        .background(selected ? Color.appAccent.opacity(0.14) : Color.appCard.opacity(0.76),
                    in: RoundedRectangle(cornerRadius: AppShape.medium))
    }

    private var frozenMark: some View {
        Image(systemName: "snowflake")
            .font(AppType.label)
            .foregroundStyle(Color.appTertiarySoftText)
            .padding(4)
            .background(Color.appTertiarySoft, in: Circle())
            .accessibilityLabel("已冻结")
    }

    private func packageMenu(_ package: String) -> some View {
        let frozen = adb.disabledPackages.contains(package)
        return Menu {
            Button { openPackage(package, tab: .permissions) } label: {
                Label("权限", systemImage: "hand.raised")
            }
            if usePackageGrid {
                Button { toggleFreeze(package) } label: {
                    Label(frozen ? "恢复" : "冻结", systemImage: frozen ? "sun.max" : "snowflake")
                }
            }
            Button { Task { await adb.exportApk(package) } } label: {
                Label(adb.exportingPackage == package ? "导出中…" : "导出 APK", systemImage: "square.and.arrow.up")
            }
            Divider()
            Button("停止") { Task { await adb.forceStop(package) } }
            Button("挂起") { pendingAppAction = .suspend(package) }
            Button("解除挂起") {
                Task {
                    if let reason = await adb.setAppSuspended(package, suspended: false) {
                        adb.notice = AppNotice(title: "操作未完成", message: reason)
                    }
                }
            }
            Button("清缓存") { pendingAppAction = .clearCache(package) }
            Button("清除数据", role: .destructive) { pendingAppAction = .clearData(package) }
            Divider()
            Button(role: .destructive) { pendingAppAction = .uninstall(package) } label: {
                Label("卸载", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color.appSecondaryLabel)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("应用操作")
    }

    @ViewBuilder
    private var batchBar: some View {
        if adb.connectedHost != nil, page == .files, selectingFiles {
            fileBatchBar
        } else if adb.connectedHost != nil, page == .apps, adb.batchMode {
            let packages = visiblePackages
            let selected = packages.filter { adb.selectedPackages.contains($0) }
            let all = !selected.isEmpty && selected.count == packages.count
            let frozen = selected.filter { adb.disabledPackages.contains($0) }
            AdbBatchBar(count: selected.count, allSelected: all, toggleAll: {
                adb.selectedPackages = all ? [] : Set(packages)
            }, done: finishPackageSelection) {
                if selected.isEmpty || frozen.count < selected.count {
                    AdbBatchAction(title: "冻结", symbol: "snowflake") { requestFreeze(selected) }
                }
                if !frozen.isEmpty {
                    AdbBatchAction(title: "恢复", symbol: "sun.max") { Task { await adb.restorePackages(frozen) } }
                }
                AdbBatchAction(title: "导出", symbol: "square.and.arrow.up") { Task { await adb.exportSelected(selected) } }
                AdbBatchAction(title: "卸载", symbol: "trash", destructive: true) {
                    pendingAppAction = .uninstallBatch(selected)
                }
            }
            .disabled(loadingPackages)
        }
    }

    private func selectionMark(_ selected: Bool) -> some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 20))
            .foregroundStyle(selected ? Color.appAccent : Color.appSecondaryLabel)
            .accessibilityLabel(selected ? "已选" : "未选")
    }

    private func browserEmptyState(_ symbol: String, _ title: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(AppType.headline)
            Text(title).font(AppType.body)
        }
        .foregroundStyle(Color.appSecondaryLabel)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 32)
        .appGlassSurface(cornerRadius: AppShape.medium)
    }

    // MARK: 文件管理

    private var fileSection: some View {
        let entries = adb.filteredFiles()
        return VStack(alignment: .leading, spacing: 10) {
            AppPageHeader("文件") {
                Menu {
                    Button { adb.requestPicker(.uploadFile) } label: {
                        Label("上传文件", systemImage: "doc")
                    }
                    Button { adb.requestPicker(.uploadFolder) } label: {
                        Label("上传文件夹", systemImage: "folder")
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.appAccent)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("上传")
                AppIconAction("folder.badge.plus", "新建目录", tint: .appAccent) { adb.showNewDir = true }
                AppTextAction(selectingFiles ? "完成" : "选择") {
                    if selectingFiles { finishFileSelection() } else { selectingFiles = true }
                }
            }
            AdbFilePathBar(path: adb.currentPath) { path in
                Task { await adb.browse(path: path) }
            }
            HStack(spacing: 8) {
                AppSearchField(text: $adb.fileQuery, placeholder: "搜索文件")
                Button { showSortMenu = true } label: {
                    Label(adb.fileSort.rawValue, systemImage: "arrow.up.arrow.down")
                        .font(AppType.label)
                        .foregroundStyle(Color.appLabel)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(Color.appCardRaised, in: Capsule())
                }
                .buttonStyle(PressScaleStyle())
            }
            HStack(spacing: 16) {
                Text("\(entries.count) 项")
                    .foregroundStyle(Color.appSecondaryLabel)
                Spacer(minLength: 0)
                Button {
                    adb.loadLocalFiles()
                    adb.showLocalFiles = true
                } label: {
                    Label("本机", systemImage: "internaldrive")
                }
                Button { adb.showSmb = true } label: {
                    Label("SMB", systemImage: "externaldrive.connected.to.line.below")
                }
            }
            .font(AppType.label)
            .tint(Color.appAccent)
            .padding(.horizontal, 4)
            .frame(minHeight: 28)

            if deletingFiles {
                AppIndeterminateBar()
            } else if adb.downloadingName != nil {
                HStack {
                    ProgressView(value: adb.downloadPercent).tint(Color.appAccent)
                    AppIconAction("xmark.circle", "取消下载", tint: .appError) { adb.cancelDownload() }
                }
            }
            if entries.isEmpty {
                browserEmptyState("folder", adb.files.isEmpty ? "目录为空或无权限" : "没有匹配的文件")
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(entries, id: \.fullPath) { entry in
                        fileRow(entry)
                        if entry.fullPath != entries.last?.fullPath { AppDivider().padding(.leading, 62) }
                    }
                }
                .background(Color.appCard.opacity(0.76), in: RoundedRectangle(cornerRadius: AppShape.medium))
            }
        }
        .disabled(deletingFiles)
        .onChange(of: adb.fileQuery) { _, _ in
            selectedFilePaths.formIntersection(entries.map(\.fullPath))
        }
    }

    private func openFile(_ entry: FileEntry) {
        if selectingFiles {
            if !selectedFilePaths.insert(entry.fullPath).inserted { selectedFilePaths.remove(entry.fullPath) }
        } else if entry.isDirectory {
            Task { await adb.browse(path: entry.fullPath) }
        } else {
            adb.startPreview(entry)
        }
    }

    private func fileRow(_ entry: FileEntry) -> some View {
        let selected = selectedFilePaths.contains(entry.fullPath)
        let previewing = !entry.isDirectory && adb.previewBusyName == entry.name
        return HStack(spacing: 0) {
            Button { openFile(entry) } label: {
                HStack(spacing: 10) {
                    if selectingFiles { selectionMark(selected) }
                    fileIcon(entry).frame(width: 40, height: 40)
                    VStack(alignment: .leading, spacing: 5) {
                        Text(entry.name)
                            .font(AppType.bodyStrong)
                            .foregroundStyle(Color.appLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        HStack(spacing: 6) {
                            if !entry.isDirectory {
                                Text(FileFormat.size(entry.size))
                                Text("·")
                            }
                            Text(FileFormat.date(entry.modificationDate))
                        }
                        .font(AppType.labelSmall)
                        .monospacedDigit()
                        .foregroundStyle(Color.appSecondaryLabel)
                        .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if previewing {
                        ProgressView().controlSize(.small).tint(Color.appAccent)
                    } else if entry.isDirectory && !selectingFiles {
                        Image(systemName: "chevron.right")
                            .font(AppType.label)
                            .foregroundStyle(Color.appSecondaryLabel)
                            .frame(width: 44)
                    }
                }
                .padding(.vertical, 11)
                .padding(.leading, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !selectingFiles {
                if previewing {
                    AppIconAction("xmark.circle", "取消预览", tint: .appError) { adb.cancelPreview() }
                } else if !entry.isDirectory {
                    if adb.downloadingName == entry.name {
                        Text(verbatim: "\(Int(adb.downloadPercent * 100))%")
                            .font(AppType.labelSmall)
                            .foregroundStyle(Color.appAccent)
                            .frame(width: 44)
                    } else {
                        AppIconAction("arrow.down.circle", "下载", tint: .appAccent) { adb.startDownload(entry) }
                            .disabled(adb.downloadingName != nil || adb.previewBusyName != nil)
                    }
                }
                AppIconAction("ellipsis", "更多操作") {
                    fileMenuTarget = entry
                    showFileMenu = true
                }
            }
        }
        .padding(.trailing, 4)
        .background(selected ? Color.appAccent.opacity(0.10) : Color.clear)
        .task(id: entry.fullPath) {
            if !entry.isDirectory { await adb.loadThumbnail(entry) }
        }
    }

    @ViewBuilder
    private func fileIcon(_ entry: FileEntry) -> some View {
        if entry.isDirectory {
            Image(systemName: "folder.fill")
                .font(.system(size: 31))
                .foregroundStyle(Color.appAccent)
        } else if let thumb = adb.thumbnails[entry.fullPath] {
            if thumb.size.width > 0 {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 40, height: 40)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            } else {
                AppIndeterminateBar().frame(width: 26)
            }
        } else {
            let style = fileStyle(entry.name)
            Image(systemName: style.symbol)
                .font(.system(size: 20, weight: .medium))
                .foregroundStyle(style.color)
                .frame(width: 40, height: 40)
                .background(style.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func fileStyle(_ name: String) -> (symbol: String, color: Color) {
        switch (name as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "heic", "webp", "gif": return ("photo", .teal)
        case "mp4", "mov", "m4v", "3gp", "mkv": return ("film", .indigo)
        case "mp3", "m4a", "flac", "wav", "ogg": return ("music.note", .pink)
        case "zip", "7z", "rar", "gz", "tar": return ("doc.zipper", .orange)
        case "apk", "apks": return ("shippingbox", .green)
        case "pdf": return ("doc.richtext", .appError)
        default: return ("doc.text", .appSecondaryLabel)
        }
    }

    private var fileBatchBar: some View {
        let entries = adb.filteredFiles()
        let selected = entries.filter { selectedFilePaths.contains($0.fullPath) }
        let all = !selected.isEmpty && selected.count == entries.count
        return AdbBatchBar(count: selected.count, allSelected: all, toggleAll: {
            selectedFilePaths = all ? [] : Set(entries.map(\.fullPath))
        }, done: finishFileSelection) {
            AdbBatchAction(title: "复制路径", symbol: "doc.on.doc") {
                UIPasteboard.general.string = selected.map(\.fullPath).joined(separator: "\n")
                finishFileSelection()
            }
            if selected.count == 1, let entry = selected.first {
                if !entry.isDirectory {
                    AdbBatchAction(title: "下载", symbol: "arrow.down.circle") {
                        finishFileSelection()
                        adb.startDownload(entry)
                    }
                    .disabled(adb.downloadingName != nil || adb.previewBusyName != nil)
                }
                AdbBatchAction(title: "重命名", symbol: "pencil") {
                    finishFileSelection()
                    renameName = entry.name
                    adb.renameTarget = entry
                }
            }
            AdbBatchAction(title: "删除", symbol: "trash", destructive: true) { pendingDeletion = selected }
        }
        .disabled(deletingFiles)
    }

    private func finishFileSelection() {
        selectingFiles = false
        selectedFilePaths.removeAll()
        pendingDeletion = []
    }

    private var deletionMessage: String {
        let names = pendingDeletion.prefix(4).map(\.name).joined(separator: "\n")
        let more = pendingDeletion.count > 4 ? "\n…另有 \(pendingDeletion.count - 4) 项" : ""
        return "\(names)\(more)\n删除后无法恢复。"
    }

    private func deleteFiles() {
        guard let host = adb.connectedHost, !pendingDeletion.isEmpty, !deletingFiles else { return }
        let targets = pendingDeletion
        let port = adb.connectedPort
        let path = adb.currentPath
        finishFileSelection()
        deletingFiles = true
        Task {
            defer { deletingFiles = false }
            for entry in targets {
                guard adb.connectedHost == host, adb.connectedPort == port, adb.currentPath == path else { break }
                await adb.deleteEntry(entry)
            }
        }
    }

    // MARK: 日志

    private var logcatSection: some View {
        AdbLogcatView(adb: adb)
    }

    // MARK: 遥控键

    private var keypad: some View {
        VStack(alignment: .leading, spacing: 12) {
            AppPageHeader("遥控") { EmptyView() }

            VStack(spacing: 8) {
                keyRow([("chevron.up", 19)])
                keyRow([("chevron.left", 21), ("circle.circle.fill", 23), ("chevron.right", 22)])
                keyRow([("chevron.down", 20)])
                keyRow([("house", 3), ("arrow.uturn.backward", 4), ("minus.circle", 25), ("plus.circle", 24)])
            }
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.appCard))
        }
    }

    private func keyRow(_ items: [(String, Int)]) -> some View {
        HStack(spacing: 22) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    Task { await adb.key(item.1) }
                } label: {
                    Image(systemName: item.0)
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(Color.appLabel)
                        .frame(width: 46, height: 44)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.appCardRaised))
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: 输出台

    private func submitShell() {
        let command = shellText
        historyCursor = nil
        historyDraft = ""
        shellText = ""
        Task { await adb.run(command) }
    }

    /// ↑/↓ 复用 shellHistory：第一次 ↑ 先把当前输入存成草稿，翻过最新一条再 ↓ 还原
    private func recallHistory(previous: Bool) {
        if previous {
            guard !adb.shellHistory.isEmpty else { return }
            if let cursor = historyCursor {
                historyCursor = max(0, cursor - 1)
            } else {
                historyDraft = shellText
                historyCursor = adb.shellHistory.count - 1
            }
            if let cursor = historyCursor { shellText = adb.shellHistory[cursor] }
        } else {
            guard let cursor = historyCursor else { return }
            if cursor + 1 < adb.shellHistory.count {
                historyCursor = cursor + 1
                shellText = adb.shellHistory[cursor + 1]
            } else {
                historyCursor = nil
                shellText = historyDraft
            }
        }
    }

    private var console: some View {
        VStack(alignment: .leading, spacing: 8) {
            AppPageHeader("命令模式") {
                AppTextAction("清空") { adb.clearConsole() }
            }

            let canRun = !shellText.trimmingCharacters(in: .whitespaces).isEmpty

            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text("$")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.appAccent)
                    TextField("shell 命令", text: $shellText)
                        .font(.system(size: 13, design: .monospaced))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.go)
                        .onSubmit {
                            guard canRun else { return }
                            submitShell()
                        }
                        .onKeyPress(.upArrow) {
                            recallHistory(previous: true)
                            return .handled
                        }
                        .onKeyPress(.downArrow) {
                            recallHistory(previous: false)
                            return .handled
                        }
                }
                .padding(.horizontal, 16)
                .frame(height: 48)
                .background(RoundedRectangle(cornerRadius: 24, style: .continuous)
                    .fill(Color.appCardRaised))

                AppButton(title: "执行", style: .filled) {
                    submitShell()
                }
                .disabled(!canRun)
                .opacity(canRun ? 1 : 0.38)
            }

            Text("常用命令")
                .font(AppType.labelSmall)
                .tracking(0.6)
                .foregroundStyle(Color.appSecondaryLabel)
                .padding(.top, 2)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 3), spacing: 7) {
                ForEach(AdbModel.quickCommands, id: \.command) { item in
                    Button {
                        Task { await adb.run(item.command) }
                    } label: {
                        Text(item.label)
                            .font(AppType.label)
                            .foregroundStyle(Color.appSecondarySoftText)
                            .lineLimit(1)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.appSecondarySoft))
                    }
                    .buttonStyle(.plain)
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if adb.lines.isEmpty {
                        Text("连接后可以执行 shell 命令")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.appStroke)
                    }
                    ForEach(adb.lines) { line in
                        Text(line.text)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.appSecondaryLabel)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .frame(height: 140)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.appCard))
        }
    }

    // MARK: 配对表单
}
