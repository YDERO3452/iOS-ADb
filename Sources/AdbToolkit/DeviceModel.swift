import ADBKit
import AVFoundation
import Foundation
import UIKit

extension AdbModel {
    // MARK: 触控（点按 / 滑动 / 文本）

    func refreshScreenGeometry() async {
        guard let client else { return }
        let sizeOut: String
        do {
            sizeOut = try await client.shell("wm size")
        } catch {
            append("读取屏幕分辨率失败：\(error.localizedDescription)")
            sizeOut = ""
        }
        let sizes: [CGSize] = sizeOut.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard let range = line.range(of: #"\d+x\d+"#, options: .regularExpression) else { return nil }
            let parts = line[range].split(separator: "x").compactMap { Int($0) }
            guard parts.count == 2, parts[0] > 0, parts[1] > 0 else { return nil }
            return CGSize(width: CGFloat(parts[0]), height: CGFloat(parts[1]))
        }
        if let effective = sizes.last, effective != devicePixelSize {
            devicePixelSize = effective
        }

        let densityOut: String
        do {
            densityOut = try await client.shell("wm density")
        } catch {
            append("读取屏幕密度失败：\(error.localizedDescription)")
            densityOut = ""
        }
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
        let rotationOut: String
        do {
            rotationOut = try await client.shell(
                "dumpsys input 2>/dev/null | grep -m1 -oE 'SurfaceOrientation: ?[0-9]+'")
        } catch {
            append("读取屏幕方向失败：\(error.localizedDescription)")
            return
        }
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
        do {
            _ = try await client.shell("input tap \(x) \(y)")
            touchLog = "点按 (\(x), \(y))"
        } catch {
            let message = "点按 (\(x), \(y)) 失败：\(error.localizedDescription)"
            touchLog = message
            append(message)
        }
    }

    private func performSwipe(normalized from: CGPoint, to: CGPoint) async {
        guard let client, devicePixelSize.width > 0 else { return }
        await ensureRotation()
        let size = displaySize
        let x1 = Int((from.x * size.width).rounded())
        let y1 = Int((from.y * size.height).rounded())
        let x2 = Int((to.x * size.width).rounded())
        let y2 = Int((to.y * size.height).rounded())
        do {
            _ = try await client.shell("input swipe \(x1) \(y1) \(x2) \(y2) 320")
            touchLog = "滑动 (\(x1), \(y1)) → (\(x2), \(y2))"
        } catch {
            let message = "滑动 (\(x1), \(y1)) → (\(x2), \(y2)) 失败：\(error.localizedDescription)"
            touchLog = message
            append(message)
        }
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
        do {
            let result = try await client.shell("input text \(adbShellQuote(escaped))")
            append("$ input text \(escaped)")
            if !result.isEmpty { append(result) }
            return true
        } catch {
            let message = "输入文字失败：\(error.localizedDescription)"
            append(message)
            notice = AppNotice(title: "没发出去", message: message)
            return false
        }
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
            do {
                _ = try await client.shell("pkill -2 -f screenrecord 2>/dev/null || kill -2 $(pidof screenrecord) 2>/dev/null || true")
                append("已发送停止")
            } catch {
                let message = "停止录制失败：\(error.localizedDescription)"
                append(message)
                notice = AppNotice(title: "录屏", message: message)
            }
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
            do {
                _ = try await client.shell("input keyevent KEYCODE_WAKEUP")
                append("屏幕是灭的，已点亮后再录")
            } catch {
                append("点亮屏幕失败，继续尝试录屏：\(error.localizedDescription)")
            }
            // 取消时直接退出后续录制流程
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
            let output: String
            do {
                output = try await client.shell("screenrecord \(args) \(adbShellQuote(remote)) 2>&1")
            } catch {
                lastDetail = "启动 screenrecord 失败：\(error.localizedDescription)"
                await cleanupRemoteFile(remote, client: client)
                continue
            }
            let lowered = output.lowercased()
            guard !lowered.contains("error"), !lowered.contains("denied"),
                  !lowered.contains("unable") else {
                lastDetail = output.trimmingCharacters(in: .whitespacesAndNewlines)
                await cleanupRemoteFile(remote, client: client)
                continue
            }
            // screenrecord 退出后 moov 可能还没落完，先等大小稳定再拉，否则会拖回一个打不开的 mp4
            var remoteSize = 0
            var shouldStop = false
            for _ in 0..<8 {
                do {
                    let text = try await client.shell("wc -c < \(adbShellQuote(remote)) 2>/dev/null")
                    remoteSize = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                } catch {
                    lastDetail = "读取录制文件大小失败：\(error.localizedDescription)"
                    shouldStop = true
                    break
                }
                if remoteSize > 1024 { break }
                // 轮询等待落盘；取消时下一轮退出由外层收尾
                try? await Task.sleep(nanoseconds: 400_000_000)
            }
            if shouldStop {
                await cleanupRemoteFile(remote, client: client)
                continue
            }
            guard remoteSize > 1024 else {
                lastDetail = "screenrecord 只写出 \(remoteSize) 字节，录制可能被中断"
                await cleanupRemoteFile(remote, client: client)
                continue
            }
            let dest = AppDirs.documents.appendingPathComponent("AdbToolkit-rec-\(stamp).mp4")
            do {
                try await client.pullFile(remotePath: remote, to: dest)
                saved = dest
                await cleanupRemoteFile(remote, client: client)
                break
            } catch {
                lastDetail = error.localizedDescription
                await cleanupRemoteFile(remote, client: client)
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

    /// 删除设备上的临时录制/安装文件；清理失败要记下来，不能假装设备上没残留。
    private func cleanupRemoteFile(_ remote: String, client: ADBClient) async {
        do {
            _ = try await client.shell("rm -f \(adbShellQuote(remote))")
        } catch {
            append("清理设备临时文件失败（\(remote)）：\(error.localizedDescription)")
        }
    }

}

extension AdbModel {
    // MARK: 设备状态

    /// 存储：`df /data` 在多数 ROM 上对 shell 用户是 Permission denied
    /// （/data 是 771、属 system:system，shell 不在该组），所以"存储"这一格经常永远是 —。
    /// 按 shell 一定能读的路径依次退回：/storage/emulated/0 → /sdcard → /data。
    /// 输出按表头判断块大小，不会把 512-byte 块当成 1K 算出两倍容量。
    private func storageSnapshot() async -> (short: String, detail: String)? {
        guard let client else { return nil }
        for path in ["/storage/emulated/0", "/sdcard", "/data"] {
            // 状态卡是只读快照，某条 df 失败就试下一个候选路径，不打断整页刷新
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
        // 以下只读探测单项失败就跳过该行，不弹错；连接断开由心跳统一提示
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
        do {
            _ = try await client.shell("svc power stayon \(on ? "true" : "false")")
            stayAwake = on
            append(on ? "屏幕常亮已开启" : "屏幕常亮已关闭")
            if let index = statusRows.firstIndex(where: { $0.label == "屏幕常亮" }) {
                statusRows[index] = StatusRow(label: "屏幕常亮", value: on ? "开" : "关")
            }
        } catch {
            let message = "设置屏幕常亮失败：\(error.localizedDescription)"
            append(message)
            notice = AppNotice(title: "屏幕常亮", message: message)
        }
    }

    // MARK: 性能快照

    func refreshPerf() async {
        guard let client, !perfLoading else { return }
        perfLoading = true
        defer { perfLoading = false }
        // 性能卡单项读取失败就留空，不打断其他指标刷新；断开由心跳统一提示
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
            // 进程列表只是只读视图，命令失败就试下一种格式，不弹错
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
        let killOut: String
        do {
            killOut = try await client.shell("kill \(row.pid) 2>&1; echo __RC__$?")
        } catch {
            let message = "结束进程 \(row.pid) 失败：\(error.localizedDescription)"
            append(message)
            notice = AppNotice(title: "进程", message: message)
            await refreshProcesses()
            return
        }
        if killOut.contains("__RC__0") {
            append("已结束进程 \(row.pid)（\(row.name)）")
        } else if row.name.contains(".") {
            // 非 root shell 杀不了别人的进程，退回停整个应用，但把连带影响说清楚
            do {
                let result = try await client.shell(
                    "am force-stop \(adbShellQuote(row.packageName)) 2>&1; echo __RC__$?")
                if result.contains("__RC__0") {
                    append("无权单独结束 \(row.pid)，已停止应用 \(row.packageName)（会连带它的其他进程）")
                } else {
                    append("结束 \(row.pid) 失败：\(Self.shellOutput(result))")
                }
            } catch {
                append("结束 \(row.pid) 失败：\(error.localizedDescription)")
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

}

extension AdbModel {
    func captureScreenshot() async {
        guard client != nil else {
            notice = AppNotice(title: "未连接", message: "先连接一台设备")
            return
        }
        busy = true
        defer { busy = false }
        do {
            var image = try await grabScreenshot()

            // 黑帧不存相册：要么屏幕息着，要么前台应用禁止截屏（FLAG_SECURE），
            // 以前原样存进相册的是一张纯黑图，用户只会以为 App 坏了
            if Self.isBlankFrame(image) {
                if let client, await screenIsOff(client) {
                    // 熄屏抓到的就是黑屏：点亮屏幕重截一次
                    append("屏幕是灭的，点亮后重新截图…")
                    do {
                        _ = try await client.shell("input keyevent KEYCODE_WAKEUP")
                    } catch {
                        append("点亮屏幕失败：\(error.localizedDescription)")
                    }
                    // 取消时直接进入下面重截，失败会在重截路径报出来
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    image = try await grabScreenshot()
                }
                if Self.isBlankFrame(image) {
                    var pkg: String?
                    if let client { pkg = await foregroundPackage(client) }
                    let appText = pkg.map { "（\($0)）" } ?? ""
                    let msg = "截出来是全黑的：\(appText)这个界面禁止截屏，"
                        + "银行/支付类 App 和加密视频常见，系统层面拿不到画面"
                    append(msg)
                    notice = AppNotice(title: "截图是黑的", message: msg)
                    return
                }
            }

            screenshot = image
            let size = "\(Int(image.size.width))×\(Int(image.size.height))"
            append("截图完成 \(size)")
            do {
                try await PhotoSaver.saveImage(image)
                append("截图已存进相册")
                notice = AppNotice(title: "截图", message: "截图已存进相册（\(size)）")
            } catch {
                append("存相册失败：\(error.localizedDescription)")
                notice = AppNotice(title: "截图", message: "截图拿到了，但存相册失败：\(error.localizedDescription)")
            }
        } catch {
            append("截图失败：\(error.localizedDescription)")
            notice = AppNotice(title: "截图", message: "截图失败：\(error.localizedDescription)")
        }
    }

    func reboot() async {
        guard let client else { return }
        do {
            try await client.reboot()
            append("已发送重启指令")
            disconnect()
        } catch {
            append("重启失败：\(error.localizedDescription)")
        }
    }

    func forceStop(_ package: String) async {
        guard let client else { return }
        do {
            try await client.forceStopApp(package)
            append("已停止 \(package)")
        } catch {
            append("停止失败：\(error.localizedDescription)")
        }
    }

    func clearData(_ package: String) async {
        guard let client else { return }
        do {
            let result = try await client.clearAppData(package)
            append("已清除 \(package)：\(result.trimmingCharacters(in: .whitespacesAndNewlines))")
        } catch {
            append("清除失败：\(error.localizedDescription)")
        }
    }

    func expandNotifications() async { await run("cmd statusbar expand-notifications") }
    func collapseNotifications() async { await run("cmd statusbar collapse") }

}

extension AdbModel {
    /// 两次读 /proc/stat 求实时 CPU 占用
    func sampledCPULoad(gap: UInt64 = 600_000_000) async -> String? {
        func snapshot() async -> (total: Double, idle: Double)? {
            // 性能采样失败返回 nil，由调用方显示"—"，不单独弹错
            guard let text = try? await client?.shell("cat /proc/stat") else { return nil }
            guard let line = text.split(separator: "\n").first(where: { $0.hasPrefix("cpu ") })
            else { return nil }
            let parts = line.split(separator: " ").compactMap { Double($0) }
            guard parts.count >= 5 else { return nil }
            let idle = parts[3] + parts[4]
            return (parts.reduce(0, +), idle)
        }
        guard let first = await snapshot() else { return nil }
        // 取消时直接返回 nil，采样任务不再继续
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
            do {
                _ = try await client.shell("input keyevent 224")
                _ = try await client.shell("wm dismiss-keyguard")
                append("已唤醒")
            } catch {
                let message = "唤醒屏幕失败：\(error.localizedDescription)"
                append(message)
                notice = AppNotice(title: "屏幕", message: message)
            }
        } else {
            do {
                _ = try await client.shell("input keyevent 223")
                append("已熄屏")
            } catch {
                let message = "熄屏失败：\(error.localizedDescription)"
                append(message)
                notice = AppNotice(title: "屏幕", message: message)
            }
        }
    }

    func screenIsOff(_ client: ADBClient) async -> Bool {
        do {
            let text = try await client.shell(
                "dumpsys power 2>/dev/null | grep -E 'mWakefulness=|Display Power: state='")
            return text.contains("mWakefulness=Asleep") || text.contains("Display Power: state=OFF")
        } catch {
            // 读不到电源状态按"亮屏"处理，由后续截图/录屏路径给出具体结果
            append("读取屏幕电源状态失败：\(error.localizedDescription)")
            return false
        }
    }

    /// 当前前台窗口包名：截出黑帧时告诉用户是哪个应用禁止截屏
    func foregroundPackage(_ client: ADBClient) async -> String? {
        let text: String
        do {
            text = try await client.shell("dumpsys window 2>/dev/null | grep mCurrentFocus")
        } catch {
            append("读取前台应用失败：\(error.localizedDescription)")
            return nil
        }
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
        var primaryError: Error?
        if let client {
            do {
                let data = try await client.takeScreenshot()
                if let image = UIImage(data: data) {
                    return image
                }
                primaryError = NSError(domain: "AdbToolkit", code: 10,
                                       userInfo: [NSLocalizedDescriptionKey: "screencap 返回了无法解码的图片数据"])
            } catch {
                primaryError = error
            }
        }
        do {
            return try await captureFrameFromRecording()
        } catch {
            let detail = primaryError.map { "；screencap 失败：\($0.localizedDescription)" } ?? ""
            throw NSError(domain: "AdbToolkit", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "\(error.localizedDescription)\(detail)"])
        }
    }

    func captureFrameFromRecording() async throws -> UIImage {
        guard let client else {
            throw NSError(domain: "AdbToolkit", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "先连接一台设备"])
        }
        let remote = "/sdcard/frame-\(UUID().uuidString).mp4"
        // screenrecord 正常 2 秒结束；设备卡死时不能无限把截图任务挂住
        let result: String
        do {
            result = try await client.shell(
                "screenrecord --time-limit 2 \(adbShellQuote(remote)); echo __RC__$?",
                timeout: 8
            )
        } catch {
            await cleanupRemoteFile(remote, client: client)
            throw NSError(domain: "AdbToolkit", code: 4,
                          userInfo: [NSLocalizedDescriptionKey:
                            "screenrecord 抽帧失败：\(error.localizedDescription)"])
        }
        let rc = result.components(separatedBy: "__RC__").last?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? "?"
        var size = 0
        for _ in 0..<6 {
            do {
                let text = try await client.shell("wc -c < \(adbShellQuote(remote)) 2>/dev/null")
                size = Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            } catch {
                await cleanupRemoteFile(remote, client: client)
                throw NSError(domain: "AdbToolkit", code: 5,
                              userInfo: [NSLocalizedDescriptionKey:
                                "读取抽帧文件大小失败：\(error.localizedDescription)"])
            }
            if size > 1024 { break }
            // 轮询等待文件落盘；取消时退出循环，由外层报错
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        guard size > 1024 else {
            await cleanupRemoteFile(remote, client: client)
            throw NSError(domain: "AdbToolkit", code: 2,
                          userInfo: [NSLocalizedDescriptionKey:
                            "screencap 和 screenrecord 都没出东西（screenrecord rc=\(rc)），这台电视可能屏蔽了抓屏"])
        }
        let video: Data
        do {
            video = try await client.pullFile(remotePath: remote)
        } catch {
            await cleanupRemoteFile(remote, client: client)
            throw NSError(domain: "AdbToolkit", code: 6,
                          userInfo: [NSLocalizedDescriptionKey:
                            "拉取抽帧视频失败：\(error.localizedDescription)"])
        }
        await cleanupRemoteFile(remote, client: client)

        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("frame-\(UUID().uuidString).mp4")
        // 2 秒的 4K 视频也可能几十 MB，写盘不要占主线程
        try await writeOffMain(video, to: tmp)
        // 抽完帧清理临时文件，失败不影响已生成的图片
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


/// 非隔离 async 写盘：从主线程调用时在通用执行器上写文件。
private func writeOffMain(_ data: Data, to url: URL) async throws {
    try data.write(to: url)
}
