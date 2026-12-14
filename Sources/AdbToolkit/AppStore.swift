import ADBKit
import Foundation

@MainActor
final class AppStore: ObservableObject {
    unowned let model: AdbModel

    @Published var packages: [String] = []
    @Published var showSystemApps = false
    /// 已冻结的包（`pm list packages -d`）。列表徽标和详情状态都读这里。
    @Published var disabledPackages: Set<String> = []
    /// 本设备最近冻结过的包。按序列号分开存，断开无线调试后还能回来恢复。
    @Published var recentFrozen: [String] = []
    /// 当前桌面启动器，用来挡住厂商自带的 launcher
    @Published var homePackage: String?
    @Published var packageQuery = ""
    @Published var selectedPackages: Set<String> = []
    @Published var batchMode = false
    @Published var appDetail: AppDetail?
    /// 详情请求序号：后点的应用要能抢掉前一个还在跑的请求
    private var detailGeneration = GenerationCounter()
    @Published var detailLoading = false
    @Published var exportNotice: String?
    @Published var exportingPackage: String?
    /// 正在装的包名，非 nil 时顶栏显示安装进度和取消入口
    @Published var installName: String?
    var installTask: Task<Void, Never>?
    @Published var installDowngrade = false
    @Published var installTest = false
    @Published var installGrant = true
    @Published var installLaunch = true

    private var client: ADBClient? { model.client }
    private var connectedHost: String? { model.connectionStore.connectedHost }
    private var info: [String: String] { model.connectionStore.info }

    init(model: AdbModel) {
        self.model = model
    }

    private func append(_ text: String) { model.append(text) }

    private var notice: AppNotice? {
        get { model.notice }
        set { model.notice = newValue }
    }

    private var busy: Bool {
        get { model.busy }
        set { model.busy = newValue }
    }

    private func uniqueDestination(dir: URL, name: String) -> URL {
        model.fileStore.uniqueDestination(dir: dir, name: name)
    }

    /// 删除设备上的临时安装/录制文件；清理失败要记下来，不能假装设备上没残留。
    private func cleanupRemoteFile(_ remote: String, client: ADBClient) async {
        do {
            _ = try await client.shell("rm -f \(adbShellQuote(remote))")
        } catch {
            append("清理设备临时文件失败（\(remote)）：\(error.localizedDescription)")
        }
    }

    func cancelInstall() {
        installTask?.cancel()
        installTask = nil
        installName = nil
    }

    func resetForNewDevice() {
        packages = []
        selectedPackages = []
        disabledPackages = []
        recentFrozen = []
        homePackage = nil
        appDetail = nil
    }

    func resetForDisconnect() {
        cancelInstall()
        resetForNewDevice()
    }

    func loadPackages() async {
        guard let client else { return }
        do {
            let list = try await client.listPackages(includeSystem: showSystemApps)
            // 拉列表期间换了设备：这是上一台的应用，写进去会对着错设备卸载/导出
            guard model.client === client else { return }
            packages = list
            await loadDisabledPackages()
        } catch {
            guard model.client === client else { return }
            let message = "读取应用列表失败：\(error.localizedDescription)"
            append(message)
            notice = AppNotice(title: "应用列表", message: message)
            await loadDisabledPackages()
        }
    }


    func toggleSystemApps() async {
        showSystemApps.toggle()
        await loadPackages()
    }


    func uninstall(_ package: String) async {
        guard let client else { return }
        do {
            let result = try await client.uninstallPackage(package)
            let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.contains("Success") else {
                append("卸载 \(package) 失败：\(Self.uninstallFailureReason(trimmed))")
                return
            }
            append("已卸载 \(package)")
            await loadPackages()
            if appDetail?.package == package { appDetail = nil }
        } catch {
            append("卸载失败：\(error.localizedDescription)")
        }
    }



    func exportApk(_ package: String) async {
        guard let client else {
            exportNotice = "还没连上设备"
            return
        }
        exportingPackage = package
        busy = true
        defer { busy = false; exportingPackage = nil }
        do {
            let pathOutput = try await client.shell("pm path \(adbShellQuote(package)) 2>&1")
            var remotePaths: [String] = []
            for raw in pathOutput.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if let range = line.range(of: "package:") {
                    let path = String(line[range.upperBound...]).trimmingCharacters(in: .whitespaces)
                    if !path.isEmpty { remotePaths.append(path) }
                }
            }
            guard remotePaths.first != nil else {
                let detail = pathOutput.trimmingCharacters(in: .whitespacesAndNewlines)
                let msg = "导出失败：\(detail.isEmpty ? "pm path 没有返回路径，这个包可能是系统预装且不可读" : detail)"
                append(msg)
                exportNotice = msg
                return
            }
            let dir = AppDirs.documents
            var exported: [String] = []
            var failures: [String] = []
            for (index, remotePath) in remotePaths.enumerated() {
                let name = index == 0 ? "\(package).apk" : "\(package)-split\(index).apk"
                let dest = uniqueDestination(dir: dir, name: name)
                do {
                    try await client.pullFile(remotePath: remotePath, to: dest)
                    exported.append(dest.lastPathComponent)
                } catch {
                    failures.append(error.localizedDescription)
                }
            }
            guard let first = exported.first else {
                let msg = "导出失败：一个文件都没拉下来（\(failures.first ?? "未知错误")）"
                append(msg)
                exportNotice = msg
                return
            }
            let msg = exported.count == 1
                ? "已导出 \(first)\n\n在「文件」App › 我的 iPhone › Adb Toolkit 里能找到。"
                : "已导出 \(exported.count) 个文件（base + split）：\(exported.joined(separator: "、"))\n\n都在「文件」App › 我的 iPhone › Adb Toolkit 里；可在「装 APK」里一次多选回装。"
            append(exported.count == 1 ? "已导出 \(first)" : "已导出 \(exported.count) 个文件：\(exported.joined(separator: "、"))")
            exportNotice = msg
        } catch {
            let msg = "导出失败：\(error.localizedDescription)"
            append(msg)
            exportNotice = msg
        }
    }


    // MARK: 安装（选项 / 装完启动）

    private func currentInstallFlags() -> String {
        var flags = "-r"
        if installDowngrade { flags += " -d" }
        if installTest { flags += " -t" }
        if installGrant { flags += " -g" }
        return flags
    }

    /// 把 pm / install-multiple 的失败文本翻成人话，保留原文一起回显
    nonisolated static func installFailureHint(_ text: String) -> String {
        let lowered = text.lowercased()
        if lowered.contains("user_restricted") || lowered.contains("canceled_by_user") {
            return "设备端弹窗没确认或被厂商禁止安装"
        }
        if lowered.contains("missing_split") || lowered.contains("missing split") {
            return "split APK 不完整，需要同时选择 base 和全部 split"
        }
        if lowered.contains("permission") || lowered.contains("no such") {
            return "设备不允许从 adb 安装"
        }
        if lowered.contains("signatures") || lowered.contains("testonly") {
            return "签名冲突，先卸载同名应用"
        }
        if lowered.contains("downgrade") {
            return "版本降级被拒绝，勾选「允许降级安装」(-d) 后重试"
        }
        if lowered.contains("insufficient_storage") || lowered.contains("no space") {
            return "设备存储空间不足"
        }
        if lowered.contains("invalid_apk") {
            return "APK 损坏或不完整"
        }
        return "设备返回了失败"
    }

    private func beginInstallLaunchCapture(_ client: ADBClient) async -> Set<String> {
        guard installLaunch else { return [] }
        do {
            return Set(try await client.listPackages(includeSystem: true))
        } catch {
            append("安装前读取应用列表失败，装完可能认不出新包：\(error.localizedDescription)")
            return []
        }
    }

    private func finishInstall(text: String, name: String, client: ADBClient,
                               beforePackages: Set<String>) async {
        append("安装：\(text.isEmpty ? "没有返回结果" : text)")
        guard text.contains("Success") else {
            let hint = Self.installFailureHint(text)
            notice = AppNotice(title: "安装", message: "安装失败：\(text.isEmpty ? "没有返回结果" : text)\n（\(hint)）")
            return
        }
        notice = AppNotice(title: "安装", message: "已安装 \(name)")
        await loadPackages()
        guard installLaunch else { return }
        let afterPackages: Set<String>
        do {
            afterPackages = Set(try await client.listPackages(includeSystem: true))
        } catch {
            append("安装后读取应用列表失败，无法自动启动：\(error.localizedDescription)")
            return
        }
        if let newPackage = afterPackages.subtracting(beforePackages).first {
            do {
                _ = try await client.shell(
                    "monkey -p \(adbShellQuote(newPackage)) -c android.intent.category.LAUNCHER 1")
                append("已启动 \(newPackage)")
            } catch {
                let message = "已安装 \(newPackage)，但自动启动失败：\(error.localizedDescription)"
                append(message)
                notice = AppNotice(title: "安装", message: message)
            }
        } else {
            // 覆盖更新时前后包集合一致，认不出包名，但不能什么都不说，
            // 否则勾了「装完启动」却毫无动静，像是启动坏了
            append("已安装（覆盖更新）：认不出包名，没有自动启动，去「应用」页手动打开")
        }
    }

    func installApkWithOptions(_ localURL: URL) async {
        guard let client else { append("先连接一台设备"); return }
        busy = true
        defer { busy = false }
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }

        var remote: String?
        do {
            let flags = currentInstallFlags()
            let beforePackages = await beginInstallLaunchCapture(client)
            let name = localURL.lastPathComponent
            append("正在安装 \(name) …")

            // 首选等价于 PC 端 `adb install` 的流式路径：exec:pm install -S <bytes>，
            // 不往设备写临时文件，各家 ROM 的文件权限差异都绕开了
            var text = ""
            var streamed = false
            // apkURL 版本按 1MB 从磁盘分片读，不再有整包进内存的问题，大小上限可以放开
            let fileSize: Int
            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: localURL.path)
                fileSize = attributes[.size] as? Int ?? 0
            } catch {
                append("读取安装包大小失败（\(localURL.lastPathComponent)），改用推送方式：\(error.localizedDescription)")
                fileSize = 0
            }
            if fileSize > 1024 {
                do {
                    // 分片从磁盘读，不把整包读进内存，也不占主线程
                    text = try await client.installApkStreaming(apkURL: localURL, flags: flags)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    streamed = true
                } catch is CancellationError {
                    notice = AppNotice(title: "安装", message: "已取消安装")
                    return
                } catch {
                    append("流式安装没走通（\(error.localizedDescription)），改用推送方式")
                }
            }

            if !streamed {
                // 回退：推到设备再 pm install 路径；有些设备 shell 用户写不进 /data/local/tmp
                var pushed = "/data/local/tmp/\(name)"
                do {
                    try await client.pushFile(from: localURL, to: pushed)
                } catch {
                    pushed = "/sdcard/Download/\(name)"
                    try await client.pushFile(from: localURL, to: pushed)
                }
                remote = pushed
                do {
                    let result = try await client.shell(
                        "pm install \(flags) \(adbShellQuote(pushed)); echo __RC__$?")
                    text = result.replacingOccurrences(of: "__RC__", with: "rc=")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } catch {
                    let message = "安装失败：\(error.localizedDescription)"
                    append(message)
                    notice = AppNotice(title: "安装", message: message)
                    await cleanupRemoteFile(pushed, client: client)
                    return
                }
            }
            if let remote { await cleanupRemoteFile(remote, client: client) }
            await finishInstall(text: text, name: name, client: client, beforePackages: beforePackages)
        } catch is CancellationError {
            notice = AppNotice(title: "安装", message: "已取消安装")
            if let remote { await cleanupRemoteFile(remote, client: client) }
        } catch {
            append("安装失败：\(error.localizedDescription)")
            if let remote { await cleanupRemoteFile(remote, client: client) }
        }
    }

    /// base + split 一次安装。流式走设备端安装会话；失败后回退推到 /data/local/tmp
    /// 再用设备端路径驱动同一个会话，选项、取消和失败原因分类与单包安装一致。
    func installApkMultipleWithOptions(_ localURLs: [URL]) async {
        guard let client else { append("先连接一台设备"); return }
        guard !localURLs.isEmpty else { return }
        if localURLs.count == 1 {
            await installApkWithOptions(localURLs[0])
            return
        }
        busy = true
        defer { busy = false }
        var accessStarted: [URL] = []
        for url in localURLs {
            if url.startAccessingSecurityScopedResource() { accessStarted.append(url) }
        }
        defer { for url in accessStarted { url.stopAccessingSecurityScopedResource() } }

        if let bad = localURLs.first(where: { $0.pathExtension.lowercased() != "apk" }) {
            let message = "只能选择 .apk 文件：\(bad.lastPathComponent)"
            notice = AppNotice(title: "安装", message: message)
            return
        }
        let flags = currentInstallFlags()
        let beforePackages = await beginInstallLaunchCapture(client)
        let name = "\(localURLs.count) 个 APK（\(localURLs[0].lastPathComponent) 等）"
        append("正在安装 \(name) …")
        var text = ""
        var streamed = false
        do {
            text = try await client.installApkMultipleStreaming(apkURLs: localURLs, flags: flags)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            streamed = true
        } catch is CancellationError {
            notice = AppNotice(title: "安装", message: "已取消安装")
            return
        } catch {
            append("流式 split 安装没走通（\(error.localizedDescription)），改用推送方式")
        }
        if !streamed {
            do {
                text = try await installPushedMultiple(localURLs, client: client, flags: flags)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } catch is CancellationError {
                notice = AppNotice(title: "安装", message: "已取消安装")
                return
            } catch {
                let detail = error.localizedDescription
                append("推送 split 安装失败：\(detail)")
                let lower = detail.lowercased()
                let hint = lower.contains("install_") || lower.contains("failure")
                    || lower.contains("failed")
                    ? Self.installFailureHint(detail)
                    : "推送或设备端安装失败"
                notice = AppNotice(title: "安装", message: "安装失败：\(detail)\n（\(hint)）")
                return
            }
        }
        await finishInstall(text: text, name: name, client: client, beforePackages: beforePackages)
    }

    private func installPushedMultiple(_ urls: [URL], client: ADBClient, flags: String) async throws -> String {
        let unique = String(UUID().uuidString.prefix(8))
        var lastError: Error?
        for base in ["/data/local/tmp", "/sdcard/Download"] {
            let dir = "\(base)/AdbToolkit-split-\(unique)"
            var pushed = false
            do {
                try Task.checkCancellation()
                _ = try await client.shell("mkdir -p \(adbShellQuote(dir))")
                var paths: [String] = []
                for (index, url) in urls.enumerated() {
                    try Task.checkCancellation()
                    let remote = "\(dir)/apk-\(index).apk"
                    try await client.pushFile(from: url, to: remote)
                    paths.append(remote)
                }
                pushed = true
                let text = try await client.installApkMultipleFromDevicePaths(paths, flags: flags)
                await cleanupRemoteDirectory(dir, client: client)
                return text
            } catch {
                await cleanupRemoteDirectory(dir, client: client)
                if error is CancellationError { throw error }
                // 已经推到设备说明是安装命令失败，不再换目录重试一遍
                if pushed { throw error }
                lastError = error
            }
        }
        throw lastError ?? ADBError.fileTransferFailed("没有可写入的临时目录")
    }

    private func cleanupRemoteDirectory(_ dir: String, client: ADBClient) async {
        if Task.isCancelled {
            Task { [weak self] in
                do {
                    _ = try await client.shell("rm -rf \(adbShellQuote(dir))")
                } catch {
                    self?.append("清理设备临时目录失败（\(dir)）：\(error.localizedDescription)")
                }
            }
        } else {
            do {
                _ = try await client.shell("rm -rf \(adbShellQuote(dir))")
            } catch {
                append("清理设备临时目录失败（\(dir)）：\(error.localizedDescription)")
            }
        }
    }

    // MARK: 批量应用操作

    func toggleSelection(_ package: String) {
        if selectedPackages.contains(package) {
            selectedPackages.remove(package)
        } else {
            selectedPackages.insert(package)
        }
    }

    /// 把 pm uninstall 的失败码翻成人话，别只丢原始英文
    nonisolated static func uninstallFailureReason(_ text: String) -> String {
        let lower = text.lowercased()
        if lower.contains("delete_failed_internal_error") || lower.contains("not installed for") {
            return "系统应用或受管应用不能卸载"
        }
        if lower.contains("delete_failed_device_policy_manager") {
            return "设备策略禁止卸载"
        }
        if lower.contains("delete_failed_user_restricted") {
            return "当前用户不允许卸载"
        }
        return text.isEmpty ? "设备没有返回结果" : text
    }

    func uninstallSelected(_ packages: [String]) async {
        guard let client, !packages.isEmpty else { return }
        busy = true
        defer { busy = false }
        let targets = packages.sorted()
        selectedPackages.removeAll()
        for package in targets {
            do {
                let result = try await client.uninstallPackage(package)
                let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.contains("Success") {
                    append("已卸载 \(package)")
                } else {
                    append("卸载 \(package) 失败：\(Self.uninstallFailureReason(trimmed))")
                }
            } catch {
                append("卸载 \(package) 失败：\(error.localizedDescription)")
            }
        }
        await loadPackages()
    }

    func exportSelected(_ packages: [String]) async {
        guard !packages.isEmpty else { return }
        selectedPackages.removeAll()
        for package in packages.sorted() {
            await exportApk(package)
        }
    }

    // MARK: 冻结 / 恢复

    /// 冻结后设备可能没法操作，或者没法再用 ADB 救回来。这些包一律拒绝。
    /// 桌面启动器按设备实际 HOME 解析，厂商自带的名字太多，静态表会漏。
    nonisolated static func freezeRefusalReason(for package: String, home: String?) -> String? {
        if let home, package == home {
            return "这是当前桌面启动器，冻结后回不到桌面"
        }
        switch package {
        case "com.android.systemui":
            return "系统界面负责状态栏和导航栏，冻结后界面会失灵"
        case "com.android.settings", "com.android.tv.settings":
            return "系统设置，冻结后没法在设备上改设置"
        case "com.android.shell", "com.android.adb":
            return "与 ADB / 无线调试相关，冻结后可能再也连不上设备恢复"
        default:
            break
        }
        if package.hasSuffix(".packageinstaller") {
            return "应用安装器，冻结后没法安装或卸载应用"
        }
        if package.hasSuffix(".permissioncontroller") {
            return "系统权限控制器，冻结后应用权限会异常"
        }
        let launchers: Set<String> = [
            "com.android.launcher", "com.android.launcher3",
            "com.google.android.apps.nexuslauncher",
            "com.miui.home", "com.sec.android.app.launcher",
            "com.huawei.android.launcher", "com.hihonor.android.launcher",
            "com.bbk.launcher2", "com.oppo.launcher", "com.coloros.launcher"
        ]
        if launchers.contains(package) {
            return "这是桌面启动器，冻结后回不到桌面"
        }
        return nil
    }

    /// 视图层用这个：实例方法能带上当前设备解析出的 HOME 包名。
    func freezeRefusalReason(for package: String) -> String? {
        Self.freezeRefusalReason(for: package, home: homePackage)
    }

    /// `pm list packages -d` 是冻结状态的唯一来源，列表徽标和详情都读 disabledPackages。
    func loadDisabledPackages() async {
        guard let client else { return }
        // 顺带记下当前桌面；批量冻结时要挡住厂商自带 launcher
        homePackage = nil
        do {
            let output = try await client.shell(
                "cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME")
            // 读桌面包期间可能切了设备；旧设备的 launcher 不能写到新会话里
            guard model.client === client else { return }
            homePackage = Self.packageNameFromResolve(output)
        } catch {
            guard model.client === client else { return }
            append("读取当前桌面应用失败，冻结保护可能不完整：\(error.localizedDescription)")
        }
        do {
            let output = try await client.shell("pm list packages -d")
            guard model.client === client else { return }
            disabledPackages = Self.packageNames(from: output)
            loadRecentFrozen()
            pruneRecentFrozen()
        } catch {
            guard model.client === client else { return }
            let message = "读取已冻结应用失败：\(error.localizedDescription)"
            append(message)
            notice = AppNotice(title: "应用状态", message: message)
        }
    }

    nonisolated static func packageNames(from output: String) -> Set<String> {
        Set(output.split(separator: "\n").compactMap { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("package:") else { return nil }
            return String(trimmed.dropFirst("package:".count))
        })
    }

    /// `cmd package resolve-activity` 的正文最后一行是 `包名/Activity`
    nonisolated static func packageNameFromResolve(_ output: String) -> String? {
        for line in output.split(separator: "\n").reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.contains("/") else { continue }
            let name = String(trimmed.prefix { $0 != "/" })
            if name.contains(".") { return name }
        }
        return nil
    }

    /// 冻结或恢复。成功返回 nil，失败返回可以直接展示给用户的原因。
    func setAppEnabled(_ package: String, enabled: Bool) async -> String? {
        guard let client else { return "未连接设备" }
        if !enabled, let reason = freezeRefusalReason(for: package) {
            return reason
        }
        let command = enabled
            ? "pm enable \(adbShellQuote(package))"
            : "pm disable-user --user 0 \(adbShellQuote(package))"
        do {
            let output = try await client.shell(command)
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = text.lowercased()
            let failed = lower.hasPrefix("error") || lower.contains("exception occurred")
                || lower.contains("securityexception") || lower.contains("cannot disable")
                || lower.contains("unknown package")
            let confirmed = lower.contains(enabled ? "enabled" : "disabled")
            // 部分 ROM 成功时不回显，空输出按成功处理
            if failed || (!text.isEmpty && !confirmed) {
                return Self.freezeFailureReason(text, enabling: enabled)
            }
            guard model.client === client else { return "连接已断开" }
            if enabled {
                disabledPackages.remove(package)
                removeRecentFrozen(package)
            } else {
                disabledPackages.insert(package)
                rememberFrozen(package)
            }
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func freezePackages(_ packages: [String]) async {
        guard let client, !packages.isEmpty else { return }
        busy = true
        defer { busy = false }
        for package in packages.sorted() {
            // 中途换了设备就停手，别把上一台选中的包名冻到新设备上
            guard model.client === client else { return }
            if let reason = await setAppEnabled(package, enabled: false) {
                append("冻结 \(package) 失败：\(reason)")
            } else {
                append("已冻结 \(package)")
            }
        }
        // 批量跑完再对一次设备状态，厂商 ROM 忽略 disable-user 时界面不会假装成功
        await loadDisabledPackages()
    }

    func restorePackages(_ packages: [String]) async {
        guard let client, !packages.isEmpty else { return }
        busy = true
        defer { busy = false }
        for package in packages.sorted() {
            guard model.client === client else { return }
            if let reason = await setAppEnabled(package, enabled: true) {
                append("恢复 \(package) 失败：\(reason)")
            } else {
                append("已恢复 \(package)")
            }
        }
        await loadDisabledPackages()
    }

    nonisolated static func freezeFailureReason(_ text: String, enabling: Bool) -> String {
        let lower = text.lowercased()
        if lower.contains("unknown package") || lower.contains("not installed") {
            return "设备上没有这个包"
        }
        if lower.contains("securityexception") || lower.contains("permission") {
            return "设备不允许通过 ADB \(enabling ? "启用" : "冻结")这个应用"
        }
        if lower.contains("cannot disable") || lower.contains("protected") {
            return "系统保护的应用不能冻结"
        }
        if lower.contains("user 0") || lower.contains("user_restricted") {
            return "当前用户下不能\(enabling ? "启用" : "冻结")"
        }
        return text.isEmpty ? "设备没有返回结果" : text
    }

    // MARK: 冻结恢复记录

    static let recentFrozenPrefix = "adb.frozen.recent."

    private var frozenDeviceKey: String {
        AdbModel.sanitizedIdentity(info["序列号"]) ?? connectedHost ?? "unknown"
    }

    private func loadRecentFrozen() {
        let key = Self.recentFrozenPrefix + frozenDeviceKey
        // 本地缓存损坏时当作空列表，不影响设备端真实状态读取
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([String].self, from: data) else {
            recentFrozen = []
            return
        }
        recentFrozen = list
    }

    private func saveRecentFrozen() {
        // 本地恢复列表只是提示作用，编码失败时保留内存值，不阻断冻结/恢复本身
        if let data = try? JSONEncoder().encode(recentFrozen) {
            UserDefaults.standard.set(data, forKey: Self.recentFrozenPrefix + frozenDeviceKey)
        }
    }

    private func rememberFrozen(_ package: String) {
        recentFrozen.removeAll { $0 == package }
        recentFrozen.insert(package, at: 0)
        if recentFrozen.count > 8 { recentFrozen.removeLast(recentFrozen.count - 8) }
        saveRecentFrozen()
    }

    private func removeRecentFrozen(_ package: String) {
        let count = recentFrozen.count
        recentFrozen.removeAll { $0 == package }
        if recentFrozen.count != count { saveRecentFrozen() }
    }

    /// 设备上已经不再是冻结态的条目从恢复列表剔掉。
    /// 只有 `pm list packages -d` 读成功时才会走到这里，读失败不会误清空整张表。
    private func pruneRecentFrozen() {
        let before = recentFrozen
        recentFrozen.removeAll { !disabledPackages.contains($0) }
        if recentFrozen != before { saveRecentFrozen() }
    }

    // MARK: 应用详情

    func loadAppDetail(_ package: String, force: Bool = false) async {
        guard let client else { return }
        // 同一个包正在刷就不重复拉；换了包则让新请求抢掉旧的
        if !force, detailLoading, appDetail?.package == package { return }
        // 换应用时先把上一个包的数据清掉：不清的话新包还在读，面板会继续显示
        // 上一个包的版本/权限，标题却是新应用，看起来像"点错应用了"
        if appDetail?.package != package { appDetail = nil }
        let seq = detailGeneration.next()
        detailLoading = true
        defer { if detailGeneration.isCurrent(seq) { detailLoading = false } }

        var detail = AppDetail(package: package)
        let out: String
        do {
            out = try await client.shell("dumpsys package \(adbShellQuote(package))")
        } catch {
            guard detailGeneration.isCurrent(seq), model.client === client else { return }
            let message = "读取应用详情失败：\(error.localizedDescription)"
            append(message)
            notice = AppNotice(title: "应用详情", message: message)
            return
        }
        var inRequested = false
        var inRuntime = false

        for rawLine in out.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line == "runtime permissions:" {
                inRuntime = true
                inRequested = false
                continue
            }
            if line == "requested permissions:" {
                inRequested = true
                inRuntime = false
                continue
            }
            if inRuntime {
                if let permission = Self.runtimePermission(from: line) {
                    if !detail.runtimePermissions.contains(where: { $0.name == permission.name }) {
                        detail.runtimePermissions.append(permission)
                    }
                } else if line.isEmpty || line.hasSuffix(":") {
                    inRuntime = false
                }
                continue
            }
            if line.hasPrefix("versionName="), detail.versionName.isEmpty {
                detail.versionName = String(line.dropFirst("versionName=".count))
            }
            if line.hasPrefix("versionCode="), detail.versionCode.isEmpty {
                detail.versionCode = String(line.dropFirst("versionCode=".count).split(separator: " ").first ?? "")
            }
            if detail.minSdk.isEmpty, let value = Self.sdkValue(named: "minSdk", in: line) {
                detail.minSdk = value
            }
            if detail.targetSdk.isEmpty, let value = Self.sdkValue(named: "targetSdk", in: line) {
                detail.targetSdk = value
            }
            if line.hasPrefix("codePath="), detail.codePath.isEmpty {
                detail.codePath = String(line.dropFirst("codePath=".count))
            }
            if line.hasPrefix("dataDir="), detail.dataDir.isEmpty {
                detail.dataDir = String(line.dropFirst("dataDir=".count))
            }
            if line.hasPrefix("pkgFlags=["), detail.flags.isEmpty {
                detail.flags = line
                    .replacingOccurrences(of: "pkgFlags=[", with: "")
                    .replacingOccurrences(of: "]", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(separator: " ")
                    .map(String.init)
                    .joined(separator: " / ")
            }
            if line.hasPrefix("firstInstallTime="), detail.installed.isEmpty {
                detail.installed = String(line.dropFirst("firstInstallTime=".count))
            }
            if line.hasPrefix("lastUpdateTime="), detail.updated.isEmpty {
                detail.updated = String(line.dropFirst("lastUpdateTime=".count))
            }
            if line.hasPrefix("User 0:"), detail.suspended == nil,
               let range = line.range(of: "suspended=") {
                let value = line[range.upperBound...]
                if value.hasPrefix("true") {
                    detail.suspended = true
                } else if value.hasPrefix("false") {
                    detail.suspended = false
                }
            }
            if inRequested {
                if line.hasPrefix("android.permission.") || line.hasPrefix("com.") {
                    detail.permissions.append(line)
                    if detail.permissions.count >= 40 { inRequested = false }
                } else if line.isEmpty || line.hasSuffix(":") {
                    inRequested = false
                }
            }
        }

        // 体积统计是详情页的补充信息：单项查询失败就留空，不让整张详情卡失败
        if !detail.codePath.isEmpty,
           let du = try? await client.shell("du -sh \(adbShellQuote(detail.codePath))"),
           let size = Self.duSize(du) {
            detail.size = size
        }
        if !detail.dataDir.isEmpty {
            if let du = try? await client.shell("du -sh \(adbShellQuote(detail.dataDir)) 2>/dev/null"),
               let size = Self.duSize(du) {
                detail.dataSize = size
            } else if let du = try? await client.shell("run-as \(adbShellQuote(package)) du -sh . 2>/dev/null"),
                      let size = Self.duSize(du) {
                detail.dataSize = size
            }
        }
        // 期间用户又点了别的应用，或者干脆换了设备，这份结果都不该弹出来
        guard detailGeneration.isCurrent(seq), model.client === client else { return }
        appDetail = detail
    }

    /// 从 `versionCode=1 minSdk=24 targetSdk=34` 这类行里取数字字段，
    /// 字段可能跟别的键挤在同一行，不能按行首前缀判断。
    nonisolated static func sdkValue(named key: String, in line: String) -> String? {
        guard let range = line.range(of: "\(key)=") else { return nil }
        let digits = line[range.upperBound...].prefix { $0.isNumber }
        return digits.isEmpty ? nil : String(digits)
    }

    /// 解析 `runtime permissions:` 下面的一行：
    /// `android.permission.CAMERA: granted=false, flags=[ USER_SET | ... ]`
    nonisolated static func runtimePermission(from line: String) -> RuntimePermission? {
        guard let grantedRange = line.range(of: "granted=") else { return nil }
        let head = String(line[..<grantedRange.lowerBound])
        guard let colon = head.lastIndex(of: ":") else { return nil }
        let name = head[..<colon].trimmingCharacters(in: .whitespaces)
        guard name.contains(".permission.") else { return nil }
        let after = line[grantedRange.upperBound...]
        let granted: Bool
        if after.hasPrefix("true") {
            granted = true
        } else if after.hasPrefix("false") {
            granted = false
        } else {
            return nil
        }
        var fixed = false
        if let start = line.range(of: "flags=["),
           let end = line[start.upperBound...].firstIndex(of: "]") {
            // USER_FIXED 只是"应用不能再弹窗请求"，adb shell 仍可改；
            // 真正不能动的是系统/设备策略固定
            let flags = String(line[start.upperBound..<end])
            fixed = flags.contains("SYSTEM_FIXED") || flags.contains("POLICY_FIXED")
        }
        return RuntimePermission(name: name, granted: granted, fixed: fixed)
    }

    /// du -h 输出只接受 `<数字>[单位]\t<路径>`；权限不足的错误文本不能当成大小显示
    nonisolated static func duSize(_ output: String) -> String? {
        guard let first = output.split(whereSeparator: \.isNewline).first else { return nil }
        let value = String(first.split(separator: "\t", maxSplits: 1).first ?? "")
            .trimmingCharacters(in: .whitespaces)
        guard value.range(of: #"^\d+([.,]\d+)?[KMGTPE]?B?$"#, options: .regularExpression) != nil else {
            return nil
        }
        return value
    }

    /// 这些权限走 AppOps / 系统设置，不走运行时权限模型，pm grant/revoke 改了也不会生效
    nonisolated static let specialPermissionNames: Set<String> = [
        "android.permission.SYSTEM_ALERT_WINDOW",
        "android.permission.WRITE_SETTINGS",
        "android.permission.MANAGE_EXTERNAL_STORAGE",
        "android.permission.PACKAGE_USAGE_STATS",
        "android.permission.REQUEST_INSTALL_PACKAGES",
        "android.permission.ACCESS_NOTIFICATION_POLICY",
        "android.permission.SCHEDULE_EXACT_ALARM",
        "android.permission.USE_FULL_SCREEN_INTENT",
        "android.permission.MANAGE_MEDIA",
        "android.permission.BIND_NOTIFICATION_LISTENER_SERVICE",
        "android.permission.BIND_ACCESSIBILITY_SERVICE",
        "android.permission.BIND_DEVICE_ADMIN",
        "android.permission.BIND_VPN_SERVICE"
    ]

    nonisolated static func isSpecialPermission(_ name: String) -> Bool {
        specialPermissionNames.contains(name) || name.contains(".permission.BIND_")
    }

    nonisolated static func permissionFailureReason(_ text: String, granting: Bool) -> String {
        let lower = text.lowercased()
        if lower.contains("not a changeable permission type") || lower.contains("not changeable") {
            return "这个权限不能通过 ADB \(granting ? "授予" : "撤销")（特殊权限或普通权限）"
        }
        if lower.contains("unknown permission") || lower.contains("does not exist") {
            return "设备不认识这个权限"
        }
        if lower.contains("unknown package") || lower.contains("not installed") || lower.contains("no such") {
            return "设备上没有这个应用"
        }
        if lower.contains("securityexception") || lower.contains("operation not allowed")
            || lower.contains("permission denial") || lower.contains("not allowed")
            || lower.contains("user is locked") || lower.contains("managed profile") {
            return "设备拒绝修改这个权限（系统应用、系统策略或用户限制）"
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "设备没有返回结果" : trimmed
    }

    /// 授予/撤销运行时权限。只有回读 dumpsys 确认状态真的变了才算成功。
    func setRuntimePermission(_ permission: String, granted: Bool, package: String) async -> String? {
        guard let client else { return "未连接设备" }
        if Self.isSpecialPermission(permission) {
            return "这是特殊权限，不能通过 pm grant/revoke 修改，请在系统设置里调整"
        }
        let action = granted ? "授予" : "撤销"
        let command = "pm \(granted ? "grant" : "revoke") --user 0 \(adbShellQuote(package)) \(adbShellQuote(permission))"
        var failure: String?
        do {
            let output = try await client.shell(command)
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = text.lowercased()
            if lower.contains("error") || lower.contains("exception") || lower.contains("denied")
                || lower.contains("not allowed") || lower.contains("unknown") || lower.contains("failed") {
                failure = Self.permissionFailureReason(text, granting: granted)
            }
        } catch {
            failure = Self.permissionFailureReason(error.localizedDescription, granting: granted)
        }
        guard model.client === client else { return "连接已断开" }
        await loadAppDetail(package, force: true)
        guard model.client === client else { return "连接已断开" }
        if let failure {
            append("\(action) \(permission) 失败：\(failure)")
            return failure
        }
        guard let detail = appDetail, detail.package == package else {
            let reason = "刷新后详情已切到其他应用，未确认这次修改是否生效"
            append("\(action) \(permission) 未确认：\(reason)")
            return reason
        }
        guard let current = detail.runtimePermissions.first(where: { $0.name == permission }) else {
            let reason = "命令已执行，但刷新后没读到这个权限的状态；可能被系统策略限制"
            append("\(action) \(permission) 未确认：\(reason)")
            return reason
        }
        guard current.granted == granted else {
            let reason = "设备没有把权限改成「\(granted ? "已授予" : "未授予")」，可能被系统固定或策略限制"
            append("\(action) \(permission) 未生效：\(reason)")
            return reason
        }
        append("已\(action) \(package) 的 \(permission)")
        return nil
    }

    nonisolated static func suspendFailureReason(_ text: String, suspending: Bool) -> String {
        let lower = text.lowercased()
        if lower.contains("unknown command") || lower.contains("unknown option") || lower.contains("usage:") {
            return "这台设备不支持 pm \(suspending ? "suspend" : "unsuspend")"
        }
        if lower.contains("securityexception") || lower.contains("permission") || lower.contains("not allowed") {
            return "设备不允许\(suspending ? "暂停" : "恢复")这个应用"
        }
        if lower.contains("unknown package") || lower.contains("not installed") || lower.contains("no such") {
            return "设备上没有这个应用"
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "设备没有返回结果" : trimmed
    }

    /// 暂停/恢复应用（pm suspend/unsuspend --user 0）。命令输出和 dumpsys 至少有一边确认状态。
    func setAppSuspended(_ package: String, suspended: Bool) async -> String? {
        guard let client else { return "未连接设备" }
        if suspended, let reason = freezeRefusalReason(for: package) {
            return reason
        }
        let action = suspended ? "暂停" : "恢复"
        let expected = suspended ? "new suspended state: true" : "new suspended state: false"
        let command = "pm \(suspended ? "suspend" : "unsuspend") --user 0 \(adbShellQuote(package))"
        do {
            let output = try await client.shell(command)
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = text.lowercased()
            if lower.contains("error") || lower.contains("exception") || lower.contains("unknown command")
                || lower.contains("unknown option") {
                let reason = Self.suspendFailureReason(text, suspending: suspended)
                append("\(action) \(package) 失败：\(reason)")
                return reason
            }
            if lower.contains("new suspended state:") && !lower.contains(expected) {
                let reason = "设备返回的状态与预期不符：\(text)"
                append("\(action) \(package) 失败：\(reason)")
                return reason
            }
            guard model.client === client else { return "连接已断开" }
            await loadAppDetail(package, force: true)
            guard model.client === client else { return "连接已断开" }
            if let current = appDetail?.suspended, current != suspended {
                let reason = "刷新后设备状态仍是\(current ? "已暂停" : "正常")，修改没有生效"
                append("\(action) \(package) 失败：\(reason)")
                return reason
            }
            if appDetail?.suspended == suspended || lower.contains(expected) {
                append(suspended ? "已暂停 \(package)" : "已恢复运行 \(package)")
                return nil
            }
            let reason = text.isEmpty
                ? "命令已执行，但设备没有返回或确认挂起状态"
                : "设备没有确认挂起状态：\(text)"
            append("\(action) \(package) 未确认：\(reason)")
            return reason
        } catch {
            let reason = Self.suspendFailureReason(error.localizedDescription, suspending: suspended)
            append("\(action) \(package) 失败：\(reason)")
            return reason
        }
    }

    nonisolated static func cacheClearFailureReason(_ text: String) -> String {
        let lower = text.lowercased()
        if lower == "failed" {
            return "设备拒绝清除这个应用的缓存"
        }
        if lower.contains("unknown package") || lower.contains("not installed") || lower.contains("no such") {
            return "设备上没有这个应用"
        }
        if lower.contains("securityexception") || lower.contains("permission") || lower.contains("not allowed") {
            return "设备不允许清除这个应用的缓存"
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "设备没有返回成功" : trimmed
    }

    /// `pm clear --cache-only` 只在 Android 13（API 33）及以上存在；旧设备直接拒绝，
    /// 避免参数差异变成整包清除。失败时只提示，不自动回退到会删数据的 `pm clear`。
    func clearAppCache(_ package: String) async -> String? {
        guard let client else { return "未连接设备" }
        // SDK 版本读不到时直接尝试命令，设备端会返回 unknown option 再按不支持提示
        if let sdkText = try? await client.getSDKVersion(),
           let sdk = Int(sdkText.trimmingCharacters(in: .whitespacesAndNewlines)),
           sdk < 33 {
            let reason = "这台设备是 Android API \(sdk)，不支持 pm clear --cache-only（需要 Android 13+）；为避免误清全部数据，没有执行。可到系统设置里清缓存，或明确使用「清除数据」。"
            append("清缓存 \(package) 失败：\(reason)")
            return reason
        }
        let unsupported = "这台设备不支持 pm clear --cache-only；为避免误清全部数据，没有执行全量清除。可到系统设置里清缓存，或明确使用「清除数据」。"
        do {
            let output = try await client.shell(
                "pm clear --user 0 --cache-only \(adbShellQuote(package))"
            )
            let text = output.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = text.lowercased()
            if lower.contains("unknown option") || lower.contains("cache-only") {
                append("清缓存 \(package) 失败：\(unsupported)")
                return unsupported
            }
            guard lower.contains("success") else {
                let reason = Self.cacheClearFailureReason(text)
                append("清缓存 \(package) 失败：\(reason)")
                return reason
            }
            guard model.client === client else { return "连接已断开" }
            append("已清除 \(package) 缓存")
            if appDetail?.package == package {
                await loadAppDetail(package, force: true)
            }
            return nil
        } catch {
            let detail = error.localizedDescription
            let lower = detail.lowercased()
            let reason = (lower.contains("unknown option") || lower.contains("cache-only"))
                ? unsupported
                : Self.cacheClearFailureReason(detail)
            append("清缓存 \(package) 失败：\(reason)")
            return reason
        }
    }


}
