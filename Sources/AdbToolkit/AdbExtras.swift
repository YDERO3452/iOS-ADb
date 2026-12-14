import ADBKit
import AVFoundation
import Foundation
import Photos
import UIKit

// MARK: - 扩展数据模型

struct StatusRow: Identifiable, Hashable {
    let label: String
    let value: String
    var id: String { label }
}

struct ProcessRow: Identifiable, Hashable {
    let pid: Int
    let name: String
    var id: Int { pid }
    var packageName: String {
        let base = name.split(separator: ":").first.map(String.init) ?? name
        return base
    }
}

struct AppDetail: Identifiable, Hashable {
    let package: String
    var versionName = ""
    var versionCode = ""
    var codePath = ""
    var dataDir = ""
    var size = ""
    var flags = ""
    var installed = ""
    var updated = ""
    var permissions: [String] = []
    var id: String { package }

    var isSystem: Bool { flags.contains("SYSTEM") }
}

struct PairRecord: Codable, Identifiable, Hashable {
    var host: String
    let port: UInt16
    let name: String
    let date: Date
    /// 设备序列号（ro.serialno），用来在 IP 变了之后找回同一台
    var serial: String? = nil
    /// 发现时的 mDNS 实例名（adb- 前缀已去掉），非标准广播的设备也能认回来
    var mdnsName: String? = nil
    var id: String { "\(host):\(port)" }
}

enum FileSortMode: String, CaseIterable, Identifiable {
    case name = "名称"
    case size = "大小"
    case date = "时间"
    var id: String { rawValue }
}

// MARK: - ADB 能力扩展

extension AdbModel {

    static let historyKey = "adb.pair.history"
    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "heic", "bmp", "gif", "tiff"
    ]

    // MARK: 触控（点按 / 滑动 / 文本）

    func refreshScreenGeometry() async {
        guard let client else { return }
        let sizeOut = (try? await client.shell("wm size")) ?? ""
        let sizes: [CGSize] = sizeOut.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard let range = line.range(of: #"\d+x\d+"#, options: .regularExpression) else { return nil }
            let parts = line[range].split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
            return CGSize(width: CGFloat(parts[0]), height: CGFloat(parts[1]))
        }
        if let effective = sizes.last, effective != devicePixelSize {
            devicePixelSize = effective
        }

        let densityOut = (try? await client.shell("wm density")) ?? ""
        let densities: [Int] = densityOut.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard let range = line.range(of: #"\d+"#, options: .regularExpression) else { return nil }
            return Int(line[range])
        }
        if let effective = densities.last, effective != deviceDensity {
            deviceDensity = effective
        }
    }

    /// `input tap` 的坐标系是旋转后的显示坐标，横屏（1/3）必须对调宽高。
    /// dumpsys input 输出很大，不能放进心跳里每 3 秒跑一次，只在真正要点击时查，
    /// 1.5 秒内复用上一次结果。
    /// 强制重查一次方向。ensureRotation 本身靠 rotationCheckedAt 只跑一次，
    /// 录屏这类需要"当下方向"的地方就得主动失效缓存。
    func refreshRotation() async {
        rotationCheckedAt = .distantPast
        await ensureRotation()
    }

    private func ensureRotation() async {
        guard let client else { return }
        // 只兜底查一次：正常情况由镜像旋转通知直接写 deviceRotation，
        // 每次点击都跑 dumpsys 会让点击延迟一到几秒
        guard rotationCheckedAt == .distantPast else { return }
        rotationCheckedAt = Date()
        let rotationOut = (try? await client.shell(
            "dumpsys input 2>/dev/null | grep -m1 -oE 'SurfaceOrientation: ?[0-9]+'")) ?? ""
        guard let digits = rotationOut.range(of: #"[0-9]+"#, options: .regularExpression),
              let value = Int(rotationOut[digits]), (0...3).contains(value) else { return }
        if deviceRotation != value { deviceRotation = value }
        if !rotationKnown { rotationKnown = true }
    }

    /// 当前显示方向的坐标尺寸：旋转 90/270 度时宽高互换
    var displaySize: CGSize {
        let size = devicePixelSize
        if deviceRotation == 1 || deviceRotation == 3 {
            return CGSize(width: size.height, height: size.width)
        }
        return size
    }

    func tap(normalized point: CGPoint) async {
        await enqueueTouch { [weak self] in await self?.performTap(normalized: point) }
    }

    func swipe(normalized from: CGPoint, to: CGPoint) async {
        await enqueueTouch { [weak self] in await self?.performSwipe(normalized: from, to: to) }
    }

    /// 连点时每次 tap 都会先 await 旋转查询；不串行的话第二个点按会抢在
    /// 第一个前面到达设备。触摸命令按用户手势顺序排队执行。
    private func enqueueTouch(_ operation: @escaping @MainActor () async -> Void) async {
        let previous = touchChain
        let task = Task { @MainActor in
            _ = await previous?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
        touchChain = task
        await task.value
    }

    private func performTap(normalized point: CGPoint) async {
        guard let client, devicePixelSize.width > 0 else { return }
        await ensureRotation()
        let size = displaySize
        let x = Int((point.x * size.width).rounded())
        let y = Int((point.y * size.height).rounded())
        _ = try? await client.shell("input tap \(x) \(y)")
        touchLog = "点按 (\(x), \(y))"
    }

    private func performSwipe(normalized from: CGPoint, to: CGPoint) async {
        guard let client, devicePixelSize.width > 0 else { return }
        await ensureRotation()
        let size = displaySize
        let x1 = Int((from.x * size.width).rounded())
        let y1 = Int((from.y * size.height).rounded())
        let x2 = Int((to.x * size.width).rounded())
        let y2 = Int((to.y * size.height).rounded())
        _ = try? await client.shell("input swipe \(x1) \(y1) \(x2) \(y2) 320")
        touchLog = "滑动 (\(x1), \(y1)) → (\(x2), \(y2))"
    }

    /// 返回是否真的发出去了；调用方据此决定要不要清空输入框
    @discardableResult
    func sendText(_ text: String) async -> Bool {
        guard let client else { return false }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // Android 的 `input text` 只能映射 ASCII：中文、emoji、换行会被设备端直接丢弃，
        // 发出去等于什么都没输入，日志却显示成功，必须提前说清楚
        guard text.unicodeScalars.allSatisfy({ $0.isASCII }),
              !text.contains("\n"), !text.contains("\r") else {
            let message = "这条通道只能输入英文、数字和符号；中文、emoji 和换行没法通过 ADB 注入，请在设备上用输入法打。"
            append(message)
            notice = AppNotice(title: "没发出去", message: message)
            return false
        }
        // 空格转 %s 是 input text 的要求；引号和首尾空格都原样保留，不改用户内容
        let escaped = text.replacingOccurrences(of: " ", with: "%s")
        let result = (try? await client.shell("input text \(adbShellQuote(escaped))")) ?? ""
        append("$ input text \(escaped)")
        if !result.isEmpty { append(result) }
        return true
    }

    // MARK: 录屏（参数可调）

    func startRecording() {
        guard client != nil else { append("先连接一台设备"); notice = AppNotice(title: "未连接", message: "先连接一台设备"); return }
        // 连点两次会把旧任务覆盖掉，旧 screenrecord 还在跑却没人能停
        guard !recording else { return }
        recording = true
        recordTask = Task { await recordScreenWithOptions() }
    }

    /// screenrecord 收到 SIGINT 会正常收尾并写完 moov，文件才可播；
    /// 直接杀进程会留一个打不开的 mp4
    func stopRecording() {
        guard let client else { return }
        Task {
            _ = try? await client.shell("pkill -2 -f screenrecord 2>/dev/null || kill -2 $(pidof screenrecord) 2>/dev/null || true")
            append("已发送停止")
        }
    }

    func recordScreenWithOptions() async {
        guard let client else {
            append("先连接一台设备")
            recording = false
            notice = AppNotice(title: "未连接", message: "先连接一台设备")
            return
        }
        recording = true
        // 录屏不占 busy：它能录几十秒，占着会让截屏、安装、终端全程灰掉，
        // 而录屏本身并不独占连接。并发靠 recording 标志拦
        // 中途被取消（断开、换任务）也要复位，否则界面会永远停在「停止录制」
        defer { recording = false }

        // 秒级时间戳同一秒内连录两次会撞名，远端文件互相覆盖
        let stamp = "\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(6))"
        // 熄屏时 screenrecord 录的也是黑屏，先点亮再录
        if await screenIsOff(client) {
            _ = try? await client.shell("input keyevent KEYCODE_WAKEUP")
            append("屏幕是灭的，已点亮后再录")
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        // 面板可能是几分钟前开的，期间设备转过向；方向对不上就回退原生，
        // 否则 screenrecord 会按错的方向缩放，录出来是拉伸的
        if recordResolution != "native" {
            await refreshRotation()
            if !rotationKnown {
                append("读不到屏幕方向，已改用设备原生尺寸")
                recordResolution = "native"
            } else {
                let parts = recordResolution.split(separator: "x").compactMap { Int($0) }
                let current = displaySize
                if parts.count == 2, current.width > 0, current.height > 0 {
                    let want = Double(parts[0]) / Double(parts[1])
                    let have = Double(current.width) / Double(current.height)
                    if abs(want - have) > 0.06 {
                        append("屏幕方向变了，\(recordResolution) 跟当前画面比例不符，改回设备原生尺寸")
                        recordResolution = "native"
                    }
                }
            }
        }
        var args = "--time-limit \(max(5, recordSeconds)) --bit-rate \(max(1, recordBitrate) * 1_000_000)"
        if recordResolution != "native" {
            args += " --size \(recordResolution)"
        }
        append("开始录屏 \(recordSeconds) 秒…")
        var saved: URL?
        var lastDetail = ""
        // 电视上 /sdcard 未必能开文件，退到 /data/local/tmp 再试
        for dir in ["/sdcard", "/data/local/tmp"] {
            let remote = "\(dir)/AdbToolkit-rec-\(stamp).mp4"
            let output = (try? await client.shell("screenrecord \(args) \(adbShellQuote(remote)) 2>&1")) ?? ""
            let lowered = output.lowercased()
            guard !lowered.contains("error"), !lowered.contains("denied"),
                  !lowered.contains("unable") else {
                lastDetail = output.trimmingCharacters(in: .whitespacesAndNewlines)
                _ = try? await client.shell("rm -f \(adbShellQuote(remote))")
                continue
            }
            // screenrecord 退出后 moov 可能还没落完，先等大小稳定再拉，否则会拖回一个打不开的 mp4
            var remoteSize = 0
            for _ in 0..<8 {
                let text = (try? await client.shell("wc -c < \(adbShellQuote(remote)) 2>/dev/null")) ?? ""
                remoteSize = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                if remoteSize > 1024 { break }
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            guard remoteSize > 1024 else {
                lastDetail = "screenrecord 只写出 \(remoteSize) 字节，录制可能被中断"
                _ = try? await client.shell("rm -f \(adbShellQuote(remote))")
                continue
            }
            let dest = AppDirs.documents.appendingPathComponent("AdbToolkit-rec-\(stamp).mp4")
            do {
                try await client.pullFile(remotePath: remote, to: dest)
                saved = dest
                _ = try? await client.shell("rm -f \(adbShellQuote(remote))")
                break
            } catch {
                lastDetail = error.localizedDescription
                _ = try? await client.shell("rm -f \(adbShellQuote(remote))")
            }
        }
        guard let video = saved else {
            let msg = "录屏失败：\(lastDetail.isEmpty ? "screenrecord 没产出文件，这台设备可能不支持录屏" : lastDetail)"
            append(msg)
            notice = AppNotice(title: "录屏", message: msg)
            return
        }
        recordedVideo = video
        do {
            try await PhotoSaver.saveVideo(video)
            append("录屏已存进相册：\(video.lastPathComponent)")
            notice = AppNotice(title: "录屏", message: "录屏已存进相册（\(video.lastPathComponent)）")
        } catch {
            append("录屏存相册失败（文件在「文件」App 里）：\(error.localizedDescription)")
            notice = AppNotice(title: "录屏", message: "录屏存相册失败：\(error.localizedDescription)\n文件在「文件」App › Adb Toolkit 里。")
        }
    }

    // MARK: 安装（选项 / 装完启动）

    func installApkWithOptions(_ localURL: URL) async {
        guard let client else { append("先连接一台设备"); return }
        busy = true
        defer { busy = false }
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }

        var remote: String?
        do {
            var flags = "-r"
            if installDowngrade { flags += " -d" }
            if installTest { flags += " -t" }
            if installGrant { flags += " -g" }

            let beforePackages: Set<String>
            if installLaunch {
                beforePackages = Set((try? await client.listPackages(includeSystem: true)) ?? [])
            } else {
                beforePackages = []
            }

            let name = localURL.lastPathComponent
            append("正在安装 \(name) …")

            // 首选等价于 PC 端 `adb install` 的流式路径：exec:pm install -S <bytes>，
            // 不往设备写临时文件，各家 ROM 的文件权限差异都绕开了
            var text = ""
            var streamed = false
            // apkURL 版本按 1MB 从磁盘分片读，不再有整包进内存的问题，大小上限可以放开
            let fileSize = (try? FileManager.default.attributesOfItem(atPath: localURL.path))?[.size] as? Int ?? 0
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
                let result = (try? await client.shell("pm install \(flags) \(adbShellQuote(pushed)); echo __RC__$?")) ?? ""
                text = result.replacingOccurrences(of: "__RC__", with: "rc=")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            append("安装：\(text.isEmpty ? "没有返回结果" : text)")
            if let remote { _ = try? await client.shell("rm -f \(adbShellQuote(remote))") }

            guard text.contains("Success") else {
                let hint: String
                let lowered = text.lowercased()
                if lowered.contains("user_restricted") || lowered.contains("canceled_by_user") {
                    hint = "设备端弹窗没确认或被厂商禁止安装"
                } else if lowered.contains("permission") || lowered.contains("no such") {
                    hint = "设备不允许从 adb 安装"
                } else if lowered.contains("signatures") || lowered.contains("testonly") {
                    hint = "签名冲突，先卸载同名应用"
                } else {
                    hint = "设备返回了失败"
                }
                notice = AppNotice(title: "安装", message: "安装失败：\(text.isEmpty ? "没有返回结果" : text)\n（\(hint)）")
                return
            }
            notice = AppNotice(title: "安装", message: "已安装 \(name)")
            await loadPackages()

            if installLaunch {
                let afterPackages = Set((try? await client.listPackages(includeSystem: true)) ?? [])
                if let newPackage = afterPackages.subtracting(beforePackages).first {
                    _ = try? await client.shell("monkey -p \(adbShellQuote(newPackage)) -c android.intent.category.LAUNCHER 1")
                    append("已启动 \(newPackage)")
                } else {
                    // 覆盖更新时前后包集合一致，认不出包名，但不能什么都不说，
                    // 否则勾了「装完启动」却毫无动静，像是启动坏了
                    append("已安装（覆盖更新）：认不出包名，没有自动启动，去「应用」页手动打开")
                }
            }
        } catch {
            append("安装失败：\(error.localizedDescription)")
            if let remote { _ = try? await client.shell("rm -f \(adbShellQuote(remote))") }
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
        if let output = try? await client.shell(
            "cmd package resolve-activity --brief -a android.intent.action.MAIN -c android.intent.category.HOME"
        ) {
            // 读桌面包期间可能切了设备；旧设备的 launcher 不能写到新会话里
            guard self.client === client else { return }
            homePackage = Self.packageNameFromResolve(output)
        }
        guard let output = try? await client.shell("pm list packages -d") else { return }
        guard self.client === client else { return }
        disabledPackages = Self.packageNames(from: output)
        loadRecentFrozen()
        pruneRecentFrozen()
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
            guard self.client === client else { return "连接已断开" }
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
            guard self.client === client else { return }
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
            guard self.client === client else { return }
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
        Self.sanitizedIdentity(info["序列号"]) ?? connectedHost ?? "unknown"
    }

    private func loadRecentFrozen() {
        let key = Self.recentFrozenPrefix + frozenDeviceKey
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([String].self, from: data) else {
            recentFrozen = []
            return
        }
        recentFrozen = list
    }

    private func saveRecentFrozen() {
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

    func loadAppDetail(_ package: String) async {
        guard let client else { return }
        // 同一个包正在刷就不重复拉；换了包则让新请求抢掉旧的
        if detailLoading, appDetail?.package == package { return }
        // 换应用时先把上一个包的数据清掉：不清的话新包还在读，面板会继续显示
        // 上一个包的版本/权限，标题却是新应用，看起来像"点错应用了"
        if appDetail?.package != package { appDetail = nil }
        detailSeq += 1
        let seq = detailSeq
        detailLoading = true
        defer { if seq == detailSeq { detailLoading = false } }

        var detail = AppDetail(package: package)
        let out = (try? await client.shell("dumpsys package \(adbShellQuote(package))")) ?? ""
        var inPermissions = false

        for rawLine in out.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("versionName="), detail.versionName.isEmpty {
                detail.versionName = String(line.dropFirst("versionName=".count))
            }
            if line.hasPrefix("versionCode="), detail.versionCode.isEmpty {
                detail.versionCode = String(line.dropFirst("versionCode=".count).split(separator: " ").first ?? "")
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
            if line.hasPrefix("requested permissions:") {
                inPermissions = true
                continue
            }
            if inPermissions {
                if line.hasPrefix("android.permission.") || line.hasPrefix("com.") {
                    detail.permissions.append(line)
                    if detail.permissions.count >= 40 { inPermissions = false }
                } else if line.isEmpty || line.hasSuffix(":") {
                    inPermissions = false
                }
            }
        }

        if !detail.codePath.isEmpty,
           let du = try? await client.shell("du -sh \(adbShellQuote(detail.codePath))"),
           let first = du.split(separator: "\n").first {
            detail.size = String(first).split(separator: "\t").first.map(String.init)
                ?? first.trimmingCharacters(in: .whitespaces)
        }
        // 期间用户又点了别的应用，或者干脆换了设备，这份结果都不该弹出来
        guard seq == detailSeq, self.client === client else { return }
        appDetail = detail
    }

    // MARK: 设备状态

    /// 存储：`df /data` 在多数 ROM 上对 shell 用户是 Permission denied
    /// （/data 是 771、属 system:system，shell 不在该组），所以"存储"这一格经常永远是 —。
    /// 按 shell 一定能读的路径依次退回：/storage/emulated/0 → /sdcard → /data。
    /// 输出按表头判断块大小，不会把 512-byte 块当成 1K 算出两倍容量。
    private func storageSnapshot() async -> (short: String, detail: String)? {
        guard let client else { return nil }
        for path in ["/storage/emulated/0", "/sdcard", "/data"] {
            guard let text = try? await client.shell("df \(path) 2>/dev/null") else { continue }
            let lines = text.components(separatedBy: "\n")
            var blockBytes = 1024.0
            if let header = lines.first, header.contains("512-blocks") { blockBytes = 512 }
            for line in lines {
                let cols = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
                guard cols.count >= 4, !line.hasPrefix("Filesystem"),
                      let total = Double(cols[1]), total > 0,
                      let used = Double(cols[2]),
                      let avail = Double(cols[3])
                else { continue }
                let totalBytes = total * blockBytes
                let usedBytes = used * blockBytes
                let availBytes = avail * blockBytes
                let percent = Int((usedBytes / totalBytes * 100).rounded())
                let available = FileFormat.size(UInt64(max(availBytes, 0)))
                let usedText = FileFormat.size(UInt64(max(usedBytes, 0)))
                let totalText = FileFormat.size(UInt64(max(totalBytes, 0)))
                return (
                    "\(percent)% · \(available)/\(totalText)",
                    "可用 \(available) · 已用 \(usedText) · 共 \(totalText)"
                )
            }
        }
        return nil
    }

    func refreshStatus() async {
        guard let client else { return }
        var rows: [StatusRow] = []

        if let snapshot = await storageSnapshot() {
            rows.append(StatusRow(label: "存储", value: snapshot.detail))
        }

        if let mem = try? await client.shell("cat /proc/meminfo") {
            var total = 0.0
            var available = 0.0
            for line in mem.split(separator: "\n") {
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                if line.hasPrefix("MemTotal:"), parts.count >= 2, let value = Double(parts[1]) { total = value }
                if line.hasPrefix("MemAvailable:"), parts.count >= 2, let value = Double(parts[1]) { available = value }
            }
            if total > 0 {
                rows.append(StatusRow(label: "内存",
                                      value: String(format: "可用 %.1f GB · 共 %.1f GB",
                                                    available / 1_048_576, total / 1_048_576)))
            }
        }

        await refreshScreenGeometry()
        if devicePixelSize.width > 0 {
            let dpi = deviceDensity > 0 ? " · \(deviceDensity) dpi" : ""
            rows.append(StatusRow(label: "屏幕",
                                  value: "\(Int(devicePixelSize.width))×\(Int(devicePixelSize.height))\(dpi)"))
        }

        if let net = try? await client.shell("ip -f inet addr show wlan0"),
           let range = net.range(of: #"\d+\.\d+\.\d+\.\d+"#, options: .regularExpression) {
            rows.append(StatusRow(label: "局域网 IP", value: String(net[range])))
        }

        if let wifi = try? await client.shell("cmd wifi status") {
            for line in wifi.split(separator: "\n") where line.contains("SSID") {
                // 别把整行 WifiInfo 倒出来：只取 SSID 和信号强度
                if line.contains("<unknown") { continue }
                var value: String?
                if let r = line.range(of: #"SSID:\s*\"([^\"]*)\""#, options: .regularExpression) {
                    let part = String(line[r])
                    value = part.replacingOccurrences(
                        of: #"^SSID:\s*\"|\"$"#, with: "", options: .regularExpression)
                } else if let r = line.range(of: #"SSID:\s*([^,]+)"#, options: .regularExpression) {
                    value = String(line[r]).replacingOccurrences(
                        of: #"^SSID:\s*"#, with: "", options: .regularExpression)
                }
                if var text = value, !text.isEmpty {
                    if let r = line.range(of: #"rssi:\s*(-?\d+)"#, options: .regularExpression) {
                        let rssi = String(line[r]).replacingOccurrences(
                            of: #"^rssi:\s*"#, with: "", options: .regularExpression)
                        text += " · \(rssi) dBm"
                    }
                    rows.append(StatusRow(label: "Wi-Fi", value: text))
                    break
                }
            }
        }

        if let temperature = try? await client.shell("cat /sys/class/thermal/thermal_zone0/temp"),
           let value = Double(temperature.trimmingCharacters(in: .whitespacesAndNewlines)) {
            rows.append(StatusRow(label: "温度",
                                  value: String(format: "%.1f ℃", value > 1000 ? value / 1000 : value)))
        }

        if let uptime = try? await client.shell("cat /proc/uptime"),
           let seconds = Double(uptime.split(separator: " ").first ?? "") {
            let hours = Int(seconds) / 3600
            let minutes = (Int(seconds) % 3600) / 60
            rows.append(StatusRow(label: "运行时长", value: "\(hours) 小时 \(minutes) 分"))
        }

        if let abi = try? await client.getDeviceProperty("ro.product.cpu.abi"), !abi.isEmpty {
            rows.append(StatusRow(label: "CPU 架构", value: abi))
        }

        var freshStayAwake: Bool?
        if let stay = try? await client.shell("settings get global stay_on_while_plugged_in") {
            let value = stay.trimmingCharacters(in: .whitespacesAndNewlines)
            freshStayAwake = !(value == "0" || value == "null" || value.isEmpty)
            // "屏幕常亮"不放进状态表：卡片里已经有独立开关行，再列一次就成了两个开关
        }

        // 刷状态要几十条 shell，期间切了设备就整份丢掉
        guard self.client === client else { return }
        if let fresh = freshStayAwake, stayAwake != fresh { stayAwake = fresh }
        // 内容没变就别赋值：@Published 每次 set 都会让整页重算，哪怕值一样
        if rows != statusRows { statusRows = rows }
    }

    func setStayAwake(_ on: Bool) async {
        guard let client else { return }
        _ = try? await client.shell("svc power stayon \(on ? "true" : "false")")
        stayAwake = on
        append(on ? "屏幕常亮已开启" : "屏幕常亮已关闭")
        if let index = statusRows.firstIndex(where: { $0.label == "屏幕常亮" }) {
            statusRows[index] = StatusRow(label: "屏幕常亮", value: on ? "开" : "关")
        }
    }

    // MARK: 性能快照

    func refreshPerf() async {
        guard let client, !perfLoading else { return }
        perfLoading = true
        defer { perfLoading = false }
        var rows: [String: String] = [:]

        if let text = try? await client.shell("dumpsys cpuinfo") {
            // Android 的 TOTAL 行是 `  35% TOTAL: 20% user + ...`，百分比在 TOTAL 前；
            // 原来只认 `(35)%`，跟这个格式对不上。取行内第一个数字，位置变体也能吃下
            for line in text.components(separatedBy: "\n") where line.contains("TOTAL") {
                if let range = line.range(of: #"[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression) {
                    rows["CPU"] = String(line[range]) + "%"
                }
            }
        }
        // 电视/盒子的 dumpsys cpuinfo 常常没有 TOTAL 行，之前就一直显示“—”。
        // 退到 /proc/stat 采两次，算这一段的实时占用。
        if rows["CPU"] == nil, let usage = await sampledCPULoad() {
            rows["CPU"] = usage
        }

        if let text = try? await client.shell("cat /proc/meminfo") {
            var total = 0.0
            var available = 0.0
            for line in text.components(separatedBy: "\n") {
                let parts = line.split(separator: " ")
                guard parts.count >= 2 else { continue }
                if parts[0] == "MemTotal:" { total = Double(parts[1]) ?? 0 }
                if parts[0] == "MemAvailable:" { available = Double(parts[1]) ?? 0 }
            }
            if total > 0 {
                let usedPercent = Int(((total - available) / total * 100).rounded())
                rows["内存"] = "\(usedPercent)%  (\(Int(total / 1024))MB)"
            }
        }

        if let snapshot = await storageSnapshot() {
            rows["存储"] = snapshot.short
        }

        if let text = try? await client.shell("dumpsys battery") {
            for line in text.components(separatedBy: "\n") {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("level:") { rows["电量"] = trimmed.replacingOccurrences(of: "level:", with: "").trimmingCharacters(in: .whitespaces) + "%" }
                if trimmed.hasPrefix("temperature:") {
                    // dumpsys battery 的单位是 0.1℃，4240 就是 42.4℃，直接拼会变成 "4240°C"
                    let raw = trimmed.replacingOccurrences(of: "temperature:", with: "")
                        .trimmingCharacters(in: .whitespaces)
                    if let value = Double(raw) {
                        rows["温度"] = String(format: "%.1f°C", value / 10)
                    }
                }
            }
        }

        if let text = try? await client.shell("cat /proc/uptime") {
            if let first = text.split(separator: " ").first, let seconds = Double(first) {
                let hours = Int(seconds) / 3600
                let minutes = (Int(seconds) % 3600) / 60
                rows["已开机"] = "\(hours)h \(minutes)m"
            }
        }

        perf = rows
    }

    // MARK: 进程

    func refreshProcesses() async {
        guard let client else { return }
        var rows: [ProcessRow] = []

        for command in ["ps -A -o PID,NAME", "ps -A"] {
            let out = (try? await client.shell(command)) ?? ""
            rows = out.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
                let parts = line.split(separator: " ", omittingEmptySubsequences: true)
                // `ps -A -o PID,NAME`：PID 在第一列
                if parts.count >= 2, let pid = Int(parts[0]) {
                    return ProcessRow(pid: pid, name: String(parts[1]))
                }
                // 原生 `ps -A`：USER PID PPID VSZ RSS WCHAN ADDR S NAME
                // 第一列是用户名，PID 在第二列，名字在最后一列——先前的实现只认 parts[0]，
                // 于是这条兜底永远解析出 0 行，设备不支持 -o 时进程列表整个是空的
                if parts.count >= 3, let pid = Int(parts[1]) {
                    let name = String(parts[parts.count - 1])
                    return ProcessRow(pid: pid, name: name)
                }
                return nil
            }
            if !rows.isEmpty { break }
        }
        guard self.client === client else { return }
        processes = rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func killProcess(_ row: ProcessRow) async {
        guard let client else { return }
        // 列表展示的是 PID，点「强杀」就该只结束这一个进程。
        // 原来无条件发 force-stop：子进程（com.foo:remote）会连带停掉整个 com.foo，
        // 非包名进程（surfaceflinger 之类）force-stop 根本无效，界面却照样说「已强杀」
        let killOut = (try? await client.shell("kill \(row.pid) 2>&1; echo __RC__$?")) ?? ""
        if killOut.contains("__RC__0") {
            append("已结束进程 \(row.pid)（\(row.name)）")
        } else if row.name.contains(".") {
            // 非 root shell 杀不了别人的进程，退回停整个应用，但把连带影响说清楚
            let result = (try? await client.shell("am force-stop \(adbShellQuote(row.packageName)) 2>&1; echo __RC__$?")) ?? ""
            if result.contains("__RC__0") {
                append("无权单独结束 \(row.pid)，已停止应用 \(row.packageName)（会连带它的其他进程）")
            } else {
                append("结束 \(row.pid) 失败：\(Self.shellOutput(result))")
            }
        } else {
            append("结束 \(row.pid) 失败：shell 用户只能结束自己启动的进程")
        }
        await refreshProcesses()
    }

    /// 把 `echo __RC__$?` 拼出来的输出收成一句话
    nonisolated static func shellOutput(_ raw: String) -> String {
        let text = raw.replacingOccurrences(of: "__RC__", with: "rc=")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "设备没有返回结果" : text
    }

    // MARK: 文件（排序 / 搜索 / 缩略图）

    func filteredFiles() -> [FileEntry] {
        let query = fileQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        var result = files
        if !query.isEmpty {
            result = result.filter { $0.name.localizedCaseInsensitiveContains(query) }
        }
        switch fileSort {
        case .name:
            result.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
        case .size:
            result.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.size > rhs.size
            }
        case .date:
            result.sort { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.modificationDate > rhs.modificationDate
            }
        }
        return result
    }

    /// 缩略图并发闸门：一屏 20 个文件行同时触发 20 个独立 sync 流，
    /// adbd 那边是 20 个线程一起开文件，低端机/电视盒直接顶不住，
    /// OKAY 迟迟不回就会超时，现象是「图全读不出来」，再叠加上面的 CLSE 问题就整条断。
    private actor ThumbnailGate {
        static let shared = ThumbnailGate(limit: 3)
        private let limit: Int
        private var running = 0
        private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        private var order: [UUID] = []

        init(limit: Int) {
            self.limit = limit
        }

        func acquire() async throws {
            if running < limit {
                running += 1
                return
            }
            let id = UUID()
            order.append(id)
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    waiters[id] = continuation
                }
            } onCancel: {
                // 行滚出屏幕时 SwiftUI 会取消 task，排队里的名额必须一起摘掉，
                // 否则等待者永远挂着，名额也被它占着
                Task { await self.drop(id) }
            }
        }

        private func drop(_ id: UUID) {
            guard let continuation = waiters.removeValue(forKey: id) else { return }
            order.removeAll { $0 == id }
            continuation.resume(throwing: CancellationError())
        }

        func release() {
            while let id = order.first {
                order.removeFirst()
                if let continuation = waiters.removeValue(forKey: id) {
                    continuation.resume()
                    return
                }
            }
            running -= 1
        }
    }

    func loadThumbnail(_ entry: FileEntry) async {
        guard let client, !entry.isDirectory else { return }
        guard thumbnails[entry.fullPath] == nil else { return }
        let ext = (entry.name as NSString).pathExtension.lowercased()
        guard Self.imageExtensions.contains(ext), entry.size > 0, entry.size < 6_000_000 else { return }

        // 先占位，避免列表滚动时重复拉取
        thumbnails[entry.fullPath] = UIImage()
        do {
            try await Self.ThumbnailGate.shared.acquire()
        } catch {
            thumbnails[entry.fullPath] = nil
            return
        }
        // 名额一定要还回来：defer 里不能 await，交给一个独立 Task 归还
        defer { Task { await Self.ThumbnailGate.shared.release() } }
        guard let data = try? await client.pullFile(remotePath: entry.fullPath, maximumBytes: 6_000_000),
              let image = UIImage(data: data) else {
            // 占位要撤掉，否则失败一次就永远空着、重进目录也不再重试
            thumbnails[entry.fullPath] = nil
            return
        }
        // 6MB 图在主线程同步解码会卡列表，改异步缩略图
        let thumb = await image.byPreparingThumbnail(ofSize: CGSize(width: 96, height: 96)) ?? image
        thumbnails[entry.fullPath] = thumb
        thumbnailOrder.removeAll { $0 == entry.fullPath }
        thumbnailOrder.append(entry.fullPath)
        // 上千张图的目录不能把每张都常驻内存；按最旧淘汰一半，
        // 不能 removeAll：屏幕上的缩略图会被一起清掉，闪白后集体重拉
        if thumbnails.count > 240 {
            let doomed = thumbnailOrder.prefix(120)
            for key in doomed { thumbnails.removeValue(forKey: key) }
            thumbnailOrder.removeFirst(min(120, thumbnailOrder.count))
        }
    }

    // MARK: 日志筛选与导出

    var filteredLogcat: [LogcatLine] {
        var result = logcatLines
        let query = logcatQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if !query.isEmpty {
            result = result.filter { $0.text.localizedCaseInsensitiveContains(query) }
        }
        if logcatLevel != "全部" {
            result = result.filter { $0.text.contains(" \(logcatLevel) ") }
        }
        return result
    }

    func exportLogcat() {
        exportLogcat(lines: filteredLogcat, suffix: "filtered")
    }

    /// 导出未经过滤的全量日志。
    func exportAllLogcat() {
        exportLogcat(lines: logcatLines, suffix: "all")
    }

    private func exportLogcat(lines: [LogcatLine], suffix: String) {
        let text = lines.map(\.text).joined(separator: "\n")
        let stamp = Self.logStamp.string(from: Date())
        let dir = AppDirs.documents
        // 每导一次就落一份，翻几轮以后 Documents 里全是 logcat-xxx.txt；只留最近三份
        if let olds = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) {
            let same = olds
                .filter { $0.lastPathComponent.hasPrefix("logcat-\(suffix)-") }
                .sorted {
                    let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    return a > b
                }
            for old in same.dropFirst(2) { try? FileManager.default.removeItem(at: old) }
        }
        // 同一秒里导两次会得到同一个文件名，后一次直接覆盖前一次；
        // 走 uniqueDestination 让重名自动加序号
        let url = uniqueDestination(dir: dir, name: "logcat-\(suffix)-\(stamp).txt")
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            logcatExportURL = url
            append("日志已导出：\(url.lastPathComponent)（\(lines.count) 行）")
        } catch {
            append("日志导出失败：\(error.localizedDescription)")
        }
    }

    /// 常用 shell 快捷指令模板：点一下直接执行。
    static let quickCommands: [(label: String, command: String)] = [
        ("系统版本", "getprop ro.build.version.release"),
        ("分辨率", "wm size"),
        ("电池", "dumpsys battery"),
        ("存储", "df -h /data"),
        ("内存", "cat /proc/meminfo | head -8"),
        ("亮度", "settings get system screen_brightness"),
        ("当前界面", "dumpsys activity top | head -20"),
        ("第三方应用", "pm list packages -3"),
        ("前台进程", "ps -A | head -20"),
        ("WiFi 设置", "am start -a android.settings.WIFI_SETTINGS"),
        ("应用设置", "am start -a android.settings.MANAGE_APPLICATIONS_SETTINGS"),
        ("关于本机", "am start -a android.settings.DEVICE_INFO_SETTINGS")
    ]

    static let logStamp: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter
    }()

    // MARK: 配对历史 / 自动重连

    /// 链路本地 IPv6（fe80::）和带 % 接口后缀的地址在 iOS 的 ADB 通道上连不通，
    /// 169.254 是 IPv4 自动私有地址，同样不落地。这些既不进发现列表也不进历史。
    func loadHistory() {
        guard let data = UserDefaults.standard.data(forKey: Self.historyKey),
              let list = try? JSONDecoder().decode([PairRecord].self, from: data) else { return }
        // 老记录里可能存了空串 / "unknown" 这类占位序列号，先洗掉，
        // 否则下面按序列号去重会把所有读不到序列号的设备当成同一台
        var cleaned = list.filter { !Self.isUnroutableHost($0.host) }.map { record -> PairRecord in
            var copy = record
            copy.host = Self.normalizedHost(record.host)
            copy.serial = Self.sanitizedIdentity(record.serial)
            copy.mdnsName = Self.sanitizedIdentity(record.mdnsName)
            return copy
        }
        // 同一个 host:port 只留最新一条（老版本可能写进过重复项）
        var seen = Set<String>()
        cleaned = cleaned.filter { seen.insert($0.id).inserted }
        history = cleaned
        if let encoded = try? JSONEncoder().encode(cleaned) {
            UserDefaults.standard.set(encoded, forKey: Self.historyKey)
        }
    }

    /// 空串、"unknown"、"null" 这些不是设备身份：多台读不到序列号的设备会共用同一个值，
    /// 拿它去重就会互相顶掉，历史里只剩最后一次连的那台
    nonisolated static func sanitizedIdentity(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "-" else { return nil }
        let lower = trimmed.lowercased()
        guard lower != "unknown", lower != "null", lower != "none" else { return nil }
        return trimmed
    }

    /// 解析层偶尔会给 IPv4 拼上接口后缀，比如 `192.168.110.146%en0`。
    /// 这种地址本身完全可达，连接、存历史前先把 % 及后面的去掉。
    nonisolated static func normalizedHost(_ host: String) -> String {
        guard let percent = host.firstIndex(of: "%") else { return host }
        let base = String(host[..<percent])
        return base.isEmpty ? host : base
    }

    /// 只有链路本地 IPv6（fe80::）、IPv4 自动私有（169.254.x）和回环（::1）真的连不上。
    /// 原来 `contains("%")` 一律拒，`192.168.x.x%en0` 这种被误杀
    nonisolated static func isUnroutableHost(_ host: String) -> Bool {
        let lower = normalizedHost(host).lowercased()
        return lower.hasPrefix("fe80:")
            || lower.hasPrefix("169.254.")
            || lower == "::1"
            || lower.isEmpty
    }

    func recordHistory(host rawHost: String, port: UInt16, name: String,
                       serial: String? = nil, mdnsName: String? = nil) {
        let host = Self.normalizedHost(rawHost)
        guard !Self.isUnroutableHost(host) else { return }
        let cleanSerial = Self.sanitizedIdentity(serial)
        let cleanMDNS = Self.sanitizedIdentity(mdnsName)
        var list = history
        list.removeAll { old in
            if old.host == host { return true }
            if let cleanSerial, old.serial == cleanSerial { return true }
            // mDNS 实例名不是唯一的（不少盒子固定叫 adb-Android），必须连型号一起对上
            if let cleanMDNS, let oldMDNS = old.mdnsName,
               oldMDNS == cleanMDNS, old.name == name { return true }
            // 双方都没有任何身份信息时才退回"同型号同端口"：
            // 否则两台同型号手机（都叫 Redmi Note 12）会互相删掉对方的记录
            if cleanSerial == nil, cleanMDNS == nil,
               old.serial == nil, old.mdnsName == nil,
               old.name == name, old.port == port { return true }
            return false
        }
        list.insert(PairRecord(host: host, port: port, name: name, date: Date(),
                               serial: cleanSerial, mdnsName: cleanMDNS), at: 0)
        if list.count > 12 { list = Array(list.prefix(12)) }
        history = list
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }

    func forgetHistory(_ record: PairRecord) {
        history.removeAll { $0.id == record.id }
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }

    /// 把主通道已在设备上授权的 ADB 身份复用给 scrcpy-mobile。
    func prepareMirrorIdentity() throws {
        let crypto = try ADBCrypto()
        let privateKey = try crypto.exportPrivateKeyPEM()
        let publicKey = try crypto.adbPublicKey()
        guard let documents = FileManager.default.urls(for: .documentDirectory,
                                                       in: .userDomainMask).first else { return }
        let directory = documents.appendingPathComponent(".android", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // scrcpy-mobile 的 adb-mobile 只认 Documents/.android/adbkey，路径改不了。
        // 这里把暴露面压到最小：目录不进 iCloud 备份、目录 0700、私钥 complete 级数据保护。
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var dirURL = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? dirURL.setResourceValues(values)

        let privateURL = directory.appendingPathComponent("adbkey")
        try privateKey.write(to: privateURL, options: [.atomic, .completeFileProtection])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateURL.path)
        try publicKey.write(to: directory.appendingPathComponent("adbkey.pub"),
                            options: [.atomic, .completeFileProtection])
    }

    /// 镜像停止后立刻删掉 Documents 里的私钥副本；密钥本体在 Keychain，下次镜像会重新导出。
    func removeMirrorIdentityFiles() {
        guard let documents = FileManager.default.urls(for: .documentDirectory,
                                                       in: .userDomainMask).first else { return }
        let directory = documents.appendingPathComponent(".android", isDirectory: true)
        for name in ["adbkey", "adbkey.pub"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        if let items = try? FileManager.default.contentsOfDirectory(atPath: directory.path), items.isEmpty {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// 清除本机 ADB 身份、镜像通道密钥和配对历史。
    /// 安卓端保存的"已配对设备"只能到设备上取消，App 无法远程撤销。
    func clearPairingData() throws {
        if connectedHost != nil { disconnect() }
        installTask?.cancel()
        installTask = nil
        installName = nil

        // 清理要尽量做完：任何一步失败都不该阻断后续步骤。原来第一步
        // `try ADBCrypto.deleteStoredIdentity()` 抛错就直接 return，Keychain 身份没了、
        // 磁盘私钥和历史却留下，状态不一致。改为逐步收集错误，最后统一上报。
        var failures: [String] = []
        do {
            try ADBCrypto.deleteStoredIdentity()
        } catch {
            failures.append("ADB 身份(\(error.localizedDescription))")
        }

        history.removeAll()
        autoConnectTried = false
        autoConnectLastAttempt = nil
        autoConnectSuppressed = false
        pairingNotice = nil
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: Self.historyKey)
        defaults.removeObject(forKey: "adb.lastDisplayId")

        // scrcpy-mobile 的 adb-mobile 通道使用 Documents/.android/adbkey
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        if let directory = documents?.appendingPathComponent(".android", isDirectory: true) {
            for name in ["adbkey", "adbkey.pub"] {
                let url = directory.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: url.path) else { continue }
                do {
                    try FileManager.default.removeItem(at: url)
                } catch {
                    failures.append("\(name)(\(error.localizedDescription))")
                }
            }
        }

        guard failures.isEmpty else {
            let detail = failures.joined(separator: "；")
            append("清除完成，但有 \(failures.count) 项没删干净：\(detail)")
            throw ADBError.cryptoError("部分配对数据未清除：\(detail)")
        }
        append("已清除本机配对密钥、证书和历史")
    }

    /// 设备发现是异步的，连上次那台要等广播/扫描有结果。
    /// 首页和控制台共用同一套重试节奏，别各写一份 sleep 循环。
    func autoConnectAfterDiscovery(attempts: Int = 1, delay: TimeInterval = 2.5) async {
        guard connectedHost == nil else { return }
        for _ in 0..<attempts {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            if connectedHost != nil { return }
            await tryAutoConnect(extraHosts: [])
        }
    }

    func tryAutoConnect(extraHosts: [String]) async {
        guard autoReconnect, connectedHost == nil, !busy, !autoConnectSuppressed else { return }
        guard !history.isEmpty else { return }
        // 用户正在配对面板/二维码页里操作时别自动连，连上会改一堆状态把人正在用的面板挤掉
        guard !showPairing, !showRecordOptions, !showInstallOptions,
              qrPairingOpen?() != true, pickerIntent == nil else { return }
        // 失败后冷却 20 秒，mDNS 结果一抖就猛连一轮会很吵
        if let attempt = autoConnectLastAttempt, Date().timeIntervalSince(attempt) < 20 { return }

        // 不能只看 history.first：最近连的那台关机了，后面的记录就永远轮不到。
        // 依次看历史，谁在线就连谁
        var picked: (record: PairRecord, host: String, port: UInt16)?
        for record in history {
            if let target = resolveAutoConnectTarget(for: record, extraHosts: extraHosts) {
                picked = (record, target.host, target.port)
                break
            }
        }

        guard let picked else { return }
        autoConnectTried = true
        autoConnectLastAttempt = Date()
        append("自动重连上次设备 \(picked.record.name)（\(picked.host):\(picked.port)）")
        await connect(host: picked.host, port: picked.port)
    }

    /// 一条历史记录现在能连到哪：同 IP 优先用新端口，其次按 mDNS 名/序列号换 IP，
    /// 最后才是扫描命中的 5555 老设备
    private func resolveAutoConnectTarget(for record: PairRecord,
                                          extraHosts: [String]) -> (host: String, port: UInt16)? {
        if let device = discovered.first(where: { $0.host == record.host }) {
            // 无线调试端口每次重启都会变，拿历史里那个旧端口去连是必失败的
            return (device.host, device.port)
        }
        if let mdns = record.mdnsName, !mdns.isEmpty,
           let device = discovered.first(where: { $0.name == mdns }) {
            return (device.host, device.port)
        }
        if let serial = record.serial, !serial.isEmpty,
           let device = discovered.first(where: { $0.name == serial }) {
            return (device.host, device.port)
        }
        if probedHosts.contains(record.host) || extraHosts.contains(record.host) {
            return (record.host, 5555)
        }
        return nil
    }
}

// MARK: - ADB 网段扫描（自己的通道，不依赖 DLNA）

extension AdbModel {

    /// 扫本网段的 5555：老式 `adb tcpip 5555` 设备、车机、电视都开这个口。
    /// 命中只是"候选"，真正是不是 ADB 由 connect 时的握手决定。
    func startPortScan(port: UInt16 = 5555, force: Bool = false) {
        // 正在扫就别重复进；刚扫完且有结果的话 90 秒内也不重扫。
        // 注意这里不能用 portScanTask != nil 当作"扫完了"的判据——任务结束后指针还在，
        // 原来那样写会导致第一次扫完之后刷新按钮彻底失效
        if portScanTask != nil { return }
        if !force, let last = lastPortScanAt,
           Date().timeIntervalSince(last) < 90, !probedHosts.isEmpty {
            return
        }
        stopPortScan()
        portScanGeneration += 1
        let generation = portScanGeneration
        guard let iface = NetworkInfo.wifi() else {
            append("扫描跳过：没有拿到局域网地址")
            portScanDone = true
            return
        }
        let hosts = NetworkInfo.hosts(for: iface)
        guard !hosts.isEmpty else {
            portScanDone = true
            return
        }

        probedHosts = []
        portScanDone = false
        append("扫描 \(hosts.count) 个地址的 \(port) 端口…")

        portScanTask = Task { [weak self] in
            guard let self else { return }
            await withTaskGroup(of: (String, Bool).self) { group in
                var iterator = hosts.makeIterator()
                // 扫描总耗时 ≈ 批次数 × 超时：死地址每个都要吃满超时才放弃，
                // 所以唯一的加速杠杆是并发数，不是超时（超时调小会漏设备，5.0.77 就是
                // 0.35 秒扫出 0 候选）。整段一次起飞，一轮扫完：
                // 254 个地址并发 254 → 预热 0.5 秒 + 正式 1.2 秒 ≈ 2 秒
                let limit = min(max(hosts.count, 8), 254)
                var inFlight = 0

                self.lastPortScanAt = Date()
                // iOS 对 ARP 表里没有的地址，TCP connect 要先等 ARP 解析；
                // 直接拿 0.35 秒去扫 5555，大半主机都会 timeout，界面上就是「0 个候选」。
                // 先对每个地址打一发任意端口，把 ARP 表热起来，再正式扫
                self.append("先预热局域网 ARP 表…")
                await withTaskGroup(of: Void.self) { warmGroup in
                    var warmIterator = hosts.makeIterator()
                    // 预热的目的只是"把 connect 发出去触发 ARP"，回包根本不看，
                    // 所以超时给 0.5 秒足够，整段同样一次全发
                    let warmLimit = limit
                    var warmInFlight = 0
                    while warmInFlight < warmLimit, let host = warmIterator.next() {
                        warmGroup.addTask {
                            _ = await PortProbe.canConnect(host: host, port: 49152, timeout: 0.5)
                        }
                        warmInFlight += 1
                    }
                    while await warmGroup.next() != nil {
                        if Task.isCancelled { warmGroup.cancelAll(); break }
                        if let host = warmIterator.next() {
                            warmGroup.addTask {
                                _ = await PortProbe.canConnect(host: host, port: 49152, timeout: 0.5)
                            }
                        }
                    }
                }
                guard !Task.isCancelled else { return }
                // 同一台设备上的模拟器/虚拟机（如 Andarium）会把 adbd 转发到本机回环，
                // 网段扫描扫不到自己，这里单独补一次
                guard self.portScanGeneration == generation else { return }
                if await PortProbe.canConnect(host: "127.0.0.1", port: port, timeout: 0.4) {
                    guard self.portScanGeneration == generation else { return }
                    self.probedHosts.append("127.0.0.1")
                }
                while inFlight < limit, let host = iterator.next() {
                    // ARP 已经热过，但无线环境下 0.35 秒仍然偏紧：给到 1.2 秒
                    group.addTask { (host, await PortProbe.canConnect(host: host, port: port, timeout: 1.2)) }
                    inFlight += 1
                }

                while let (host, open) = await group.next() {
                    if Task.isCancelled {
                        group.cancelAll()
                        break
                    }
                    guard self.portScanGeneration == generation else {
                        group.cancelAll()
                        return
                    }
                    if open { self.probedHosts.append(host) }
                    if let next = iterator.next() {
                        group.addTask { (next, await PortProbe.canConnect(host: next, port: port, timeout: 1.2)) }
                    } else {
                        inFlight -= 1
                    }
                }
            }
            guard self.portScanGeneration == generation else { return }
            if !Task.isCancelled {
                if self.probedHosts.isEmpty {
                    self.append("扫描完成：没发现开着 5555 的设备")
                } else {
                    self.append("扫描完成：\(self.probedHosts.count) 个地址开着 5555")
                }
            }
            // 任务收尾必须把指针放掉，否则下一次扫描永远被"已在扫"挡住
            self.portScanDone = true
            self.portScanTask = nil
        }
    }

    func stopPortScan() {
        portScanGeneration += 1
        portScanTask?.cancel()
        portScanTask = nil
        portScanDone = true
    }
}

// MARK: - 相册保存

enum PhotoSaver {
    /// iOS 17 上写入相册只申请 addOnly 权限，不读相册
    static func ensureAddPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            // 只需要往相册里写，不要申请整个照片库的读取权限。
            // 以前用 .readWrite，系统弹的是"完全访问"，用户很容易直接拒绝。
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status == .authorized || status == .limited)
            }
        }
    }

    static func saveImage(_ image: UIImage) async throws {
        guard await ensureAddPermission() else {
            throw NSError(domain: "PhotoSaver", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "相册权限没开，去设置 › 隐私 › 照片 里允许「添加照片」"])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }

    static func saveVideo(_ url: URL) async throws {
        guard await ensureAddPermission() else {
            throw NSError(domain: "PhotoSaver", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "相册权限没开，去设置 › 隐私 › 照片 里允许「添加照片」"])
        }
        // 复制到临时目录：Documents 里的文件带 iCloud 标记，PhotoKit 有时直接拒（3302）
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: tmp)
        do {
            try FileManager.default.copyItem(at: url, to: tmp)
        } catch {
            throw NSError(domain: "PhotoSaver", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "读取录制文件失败：\(error.localizedDescription)"])
        }
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 先按资源方式写（对无音轨的 screenrecord 文件更宽容），失败再退回旧 API
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .video, fileURL: tmp, options: nil)
            }
            return
        } catch {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: tmp)
                }
                return
            } catch {
                // 两种都失败：重写一遍容器再试一次（Android 出来的 mp4 有些 iOS 不认）
                if let rewritten = try? await rewriteContainer(tmp) {
                    defer { try? FileManager.default.removeItem(at: rewritten) }
                    if (try? await PHPhotoLibrary.shared().performChanges {
                        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: rewritten)
                    }) != nil {
                        return
                    }
                }
                throw NSError(domain: "PHPhotosErrorDomain", code: 3302,
                              userInfo: [NSLocalizedDescriptionKey:
                                "系统相册拒绝了这段视频（受限访问或容器不兼容）。去设置 › 隐私 › 照片 里把本 App 改成「所有照片」再试。"])
            }
        }
    }

    /// 用 AVFoundation 把视频重新封装成标准 mp4
    private static func rewriteContainer(_ url: URL) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else {
            throw NSError(domain: "PhotoSaver", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "这段视频没法重新封装"])
        }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("rewrite-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: out)
        try await session.export(to: out, as: .mp4)
        return out
    }
}

extension AdbModel {
    /// 两次读 /proc/stat 求实时 CPU 占用
    func sampledCPULoad(gap: UInt64 = 600_000_000) async -> String? {
        func snapshot() async -> (total: Double, idle: Double)? {
            guard let text = try? await client?.shell("cat /proc/stat") else { return nil }
            guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("cpu ") })
            else { return nil }
            let parts = line.split(separator: " ").compactMap { Double($0) }
            guard parts.count >= 5 else { return nil }
            let idle = parts[3] + parts[4]
            return (parts.reduce(0, +), idle)
        }
        guard let first = await snapshot() else { return nil }
        try? await Task.sleep(nanoseconds: gap)
        guard let second = await snapshot() else { return nil }
        let deltaTotal = second.total - first.total
        let deltaIdle = second.idle - first.idle
        guard deltaTotal > 0 else { return nil }
        let usage = max(0, min(100, Int(((deltaTotal - deltaIdle) / deltaTotal * 100).rounded())))
        return "\(usage)%"
    }
}

// MARK: - 截图（screencap 坏掉的设备改用 screenrecord 抽帧）

extension AdbModel {
    /// 熄屏时 screencap 只能拿到黑帧，先查一下电源状态
    /// 快捷操作里的「亮灭屏」：223=SLEEP 是真关屏，224=WAKEUP 才是唤醒。
    /// 之前这里发 26（KEYCODE_POWER），那只是按一下电源键——锁屏，
    /// 屏幕黑下去但状态栏还在、触摸被锁屏吞掉，看着像休眠其实没关屏。
    func toggleScreenPower() async {
        guard let client else { return }
        if await screenIsOff(client) {
            _ = try? await client.shell("input keyevent 224")
            _ = try? await client.shell("wm dismiss-keyguard")
            append("已唤醒")
        } else {
            _ = try? await client.shell("input keyevent 223")
            append("已熄屏")
        }
    }

    func screenIsOff(_ client: ADBClient) async -> Bool {
        let text = (try? await client.shell(
            "dumpsys power 2>/dev/null | grep -E 'mWakefulness=|Display Power: state='")) ?? ""
        return text.contains("mWakefulness=Asleep") || text.contains("Display Power: state=OFF")
    }

    /// 当前前台窗口包名：截出黑帧时告诉用户是哪个应用禁止截屏
    func foregroundPackage(_ client: ADBClient) async -> String? {
        let text = (try? await client.shell("dumpsys window 2>/dev/null | grep mCurrentFocus")) ?? ""
        guard let range = text.range(of: #"[a-zA-Z0-9_.]+/[a-zA-Z0-9_.]+"#,
                                    options: .regularExpression) else { return nil }
        return String(text[range]).components(separatedBy: "/").first
    }

    /// 整帧近全黑判定：抽样 16×16，所有像素都贴近 0 视为无效空帧
    /// （区分「深色界面」和「黑帧」：深色 UI 的文字/图标像素必然超过阈值）
    nonisolated static func isBlankFrame(_ image: UIImage) -> Bool {
        guard let cg = image.cgImage else { return false }
        var pixels = [UInt8](repeating: 0, count: 16 * 16 * 4)
        guard let ctx = CGContext(data: &pixels, width: 16, height: 16, bitsPerComponent: 8,
                                  bytesPerRow: 64, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return false }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 16, height: 16))
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if pixels[i] > 6 || pixels[i + 1] > 6 || pixels[i + 2] > 6 { return false }
        }
        return true
    }

    /// 先走 screencap；本机 screencap 抓帧失败（0 字节文件）时，用 screenrecord 录 1 秒再抽第一帧
    func grabScreenshot() async throws -> UIImage {
        if let client,
           let data = try? await client.takeScreenshot(),
           let image = UIImage(data: data) {
            return image
        }
        return try await captureFrameFromRecording()
    }

    func captureFrameFromRecording() async throws -> UIImage {
        guard let client else {
            throw NSError(domain: "AdbToolkit", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "先连接一台设备"])
        }
        let remote = "/sdcard/frame-\(UUID().uuidString).mp4"
        // screenrecord 正常 2 秒结束；设备卡死时不能无限把截图任务挂住
        let result = (try? await client.shell(
            "screenrecord --time-limit 2 \(adbShellQuote(remote)); echo __RC__$?",
            timeout: 8
        )) ?? ""
        let rc = result.components(separatedBy: "__RC__").last?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        var size = 0
        for _ in 0..<6 {
            let text = (try? await client.shell("wc -c < \(adbShellQuote(remote)) 2>/dev/null")) ?? ""
            size = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            if size > 1024 { break }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        guard size > 1024, let video = try? await client.pullFile(remotePath: remote) else {
            _ = try? await client.shell("rm -f \(adbShellQuote(remote))")
            throw NSError(domain: "AdbToolkit", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                            "screencap 和 screenrecord 都没出东西（screenrecord rc=\(rc)），这台电视可能屏蔽了抓屏"])
        }
        _ = try? await client.shell("rm -f \(adbShellQuote(remote))")

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("frame-\(UUID().uuidString).mp4")
        // 2 秒的 4K 视频也可能几十 MB，写盘不要占主线程
        try await Task.detached(priority: .userInitiated) {
            try video.write(to: tmp)
        }.value
        defer { try? FileManager.default.removeItem(at: tmp) }

        let asset = AVURLAsset(url: tmp)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let time = CMTime(seconds: 0.5, preferredTimescale: 600)
        let cg = try generator.copyCGImage(at: time, actualTime: nil)
        return UIImage(cgImage: cg)
    }
}
