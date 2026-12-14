import ADBKit
import Foundation
import Network
import SwiftUI
import UniformTypeIdentifiers
import UIKit

@MainActor
final class AdbModel: ObservableObject {

    // MARK: - 状态

    @Published var lines: [ConsoleLine] = []
    /// 终端行 id 自增源；缓冲区淘汰头部后下标会整体平移，身份必须自带
    private var consoleSeq = 0
    /// 终端输入历史，最新的在最后，供 ↑ 翻回上一条。
    /// 持久化到 UserDefaults，杀进程再进来还能翻到上次敲过的命令。
    @Published var shellHistory: [String] = [] {
        didSet {
            guard shellHistory != oldValue else { return }
            UserDefaults.standard.set(shellHistory, forKey: "adb.shellHistory")
        }
    }
    @Published var discovered: [DiscoveredDevice] = []
    @Published var connectedHost: String?
    @Published var connectedPort: UInt16 = 5555
    @Published var busy = false
    /// 正在装的包名，非 nil 时顶栏显示安装进度和取消入口
    @Published var installName: String?
    var installTask: Task<Void, Never>?
    @Published var showPairing = false { didSet { if showPairing { closeOtherSheets(except: "pairing") } } }
    @Published var info: [String: String] = [:]
    @Published var packages: [String] = []
    @Published var showSystemApps = false
    /// 已冻结的包（`pm list packages -d`）。列表徽标和详情状态都读这里。
    @Published var disabledPackages: Set<String> = []
    /// 本设备最近冻结过的包。按序列号分开存，断开无线调试后还能回来恢复。
    @Published var recentFrozen: [String] = []
    /// 当前桌面启动器，用来挡住厂商自带的 launcher
    @Published var homePackage: String?
    @Published var screenshot: UIImage?
    @Published var logcatOn = false
    @Published var logcatLines: [LogcatLine] = []
    private var logcatSeq = 0
    @Published var files: [FileEntry] = []
    @Published var currentPath = "/sdcard"
    /// 选文件的目的。SwiftUI 同一个视图上挂多个 .fileImporter 会互相压制，
    /// 只有最后一个生效——这就是"装 APK 点了没反应"的根因。三个入口合并成一个 picker。
    enum PickerIntent { case installApk, uploadFile, uploadFolder }
    @Published var pickerIntent: PickerIntent?
    /// 回调里 read 这个，避免 dismiss 时 pickerIntent 已被置空
    private(set) var pendingPicker: PickerIntent?
    @Published var exportNotice: String?
    /// 截图/录屏这种"一键"操作的结果，必须当场告诉用户，不能只写进日志页
    @Published var notice: AppNotice?
    @Published var exportingPackage: String?

    func requestPicker(_ intent: PickerIntent) {
        // 同一个视图上挂了多个 sheet，同时为 true 会互相压制
        closeOtherSheets(except: "picker")
        pendingPicker = intent
        pickerIntent = intent
    }

    /// 只允许一个 sheet 开着，避免"点了没反应"
    func closeOtherSheets(except: String) {
        if except != "qr", qrPairingOpen?() == true { closeQRPairing?() }
        if except != "pairing", showPairing { showPairing = false }
        if except != "record", showRecordOptions { showRecordOptions = false }
        if except != "install", showInstallOptions { showInstallOptions = false }
        if except != "picker", pickerIntent != nil { pickerIntent = nil }
        if except != "detail", appDetail != nil { appDetail = nil }
    }

    /// 二维码 sheet 的开关在视图层（@State），模型通过这个回调把它关掉
    var closeQRPairing: (() -> Void)?
    var qrPairingOpen: (() -> Bool)?

    init() {
        shellHistory = UserDefaults.standard.stringArray(forKey: "adb.shellHistory") ?? []
        // 上次若在投屏中被杀进程，Documents 里可能留了导出的私钥副本，启动先清掉
        removeMirrorIdentityFiles()
    }

    func clearPendingPicker() { pendingPicker = nil }
    @Published var showNewDir = false
    @Published var renameTarget: FileEntry?
    @Published var recordedVideo: URL?
    @Published var recording = false

    // 文件下载状态：文件名、进度、完成后待分享的本地地址
    @Published var downloadingName: String?
    @Published var downloadTask: Task<Void, Never>?
    @Published var downloadPercent: Double = 0
    @Published var downloadResult: URL?
    @Published var showDownloadShare = false

    // 预览状态
    @Published var previewTarget: FilePreviewTarget?
    @Published var previewBusyName: String?
    @Published var previewPercent: Double = 0
    @Published var previewTempURL: URL?
    @Published var previewTask: Task<Void, Never>?

    // 本机文件
    @Published var localFiles: [FileEntry] = []
    @Published var showLocalFiles = false

    // 上传状态
    @Published var uploadingName: String?
    @Published var uploadPercent: Double = 0
    @Published var uploadTask: Task<Void, Never>?

    // MARK: - 扩展状态（触控 / 状态 / 进程 / 详情 / 批量 / 筛选 / 历史）

    @Published var devicePixelSize: CGSize = .zero
    @Published var deviceDensity: Int = 0
    /// 设备当前旋转（0/1/2/3，来自 dumpsys SurfaceOrientation）。
    /// `wm size` 给的是自然方向尺寸，横屏下 `input tap` 的坐标系是旋转过的，
    /// 不换宽高就会整体错位。
    @Published var deviceRotation: Int = 0
    /// 方向有没有真的读到过。读不到就不能在界面上断言"现在是横屏/竖屏"
    @Published var rotationKnown: Bool = false
    /// 上次查旋转的时间，避免每次点击都跑 dumpsys
    var rotationCheckedAt: Date = .distantPast
    /// 触摸命令串行链：保证连点/滑动的到达顺序和手势顺序一致
    var touchChain: Task<Void, Never>?
    private var lastDownloadTick: Date = .distantPast
    private var lastUploadTick: Date = .distantPast
    private var lastPreviewTick: Date = .distantPast
    /// logcat 批量刷新：每行都赋值会让整页重绘，输出快时主线程直接被打满
    private var logcatPending: [LogcatLine] = []
    private var logcatFlushTask: Task<Void, Never>?
    /// 日志会话代号。stopLogcat 会 +1，旧流/旧 flush 回来时直接丢弃，
    /// 不会在用户点了停止之后还往列表里补几行
    private var logcatSession = 0
    @Published var touchLog: String?
    @Published var recordSeconds = 30
    @Published var recordResolution = "native"
    @Published var recordBitrate = 4
    @Published var showRecordOptions = false { didSet { if showRecordOptions { closeOtherSheets(except: "record") } } }
    var recordTask: Task<Void, Never>?
    @Published var installDowngrade = false
    @Published var installTest = false
    @Published var installGrant = true
    @Published var installLaunch = true
    @Published var showInstallOptions = false { didSet { if showInstallOptions { closeOtherSheets(except: "install") } } }
    @Published var packageQuery = ""
    @Published var selectedPackages: Set<String> = []
    @Published var batchMode = false
    @Published var appDetail: AppDetail?
    /// 详情请求序号：后点的应用要能抢掉前一个还在跑的请求（extension 里也要用，不能 private）
    var detailSeq = 0
    @Published var detailLoading = false
    @Published var statusRows: [StatusRow] = []
    @Published var processes: [ProcessRow] = []
    @Published var processQuery = ""
    @Published var stayAwake = false
    @Published var logcatQuery = ""
    @Published var logcatLevel = "全部"
    @Published var logcatExportURL: URL?
    @Published var fileQuery = ""
    @Published var fileSort: FileSortMode = .name
    @Published var thumbnails: [String: UIImage] = [:]
    /// 缩略图插入顺序，超限时按最旧淘汰；直接 removeAll 会把屏幕上正在显示的
    /// 缩略图一起清掉，列表当场闪白并集体重拉（AdbExtras 的 loadThumbnail 也用）
    var thumbnailOrder: [String] = []
    @Published var history: [PairRecord] = []
    /// 性能快照（CPU / 内存 / 存储 / 电量 / 温度）
    @Published var perf: [String: String] = [:]
    @Published var perfLoading = false
    @Published var autoReconnect: Bool = (UserDefaults.standard.object(forKey: "adb.autoReconnect") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(autoReconnect, forKey: "adb.autoReconnect")
            // 重新打开开关就该重新获得自动重连资格，否则关一次再开就永远不连了
            if autoReconnect {
                autoConnectTried = false
                autoConnectLastAttempt = nil
                autoConnectSuppressed = false
            }
        }
    }
    /// 本网段 5555 端口自己扫出来的 ADB 候选（与 DLNA 无关）
    @Published var probedHosts: [String] = []
    /// 5555 扫描这一轮是否已经跑完（用来区分"还在扫"和"扫完没找到"）
    @Published var portScanDone = false
    var autoConnectTried = false
    /// 目录请求代际：快速连点两个目录时，后返回的旧请求不许把新目录的列表盖掉
    var browseGeneration = 0
    /// 上次自动重连尝试的时间，失败后给冷却
    var autoConnectLastAttempt: Date?
    /// 用户主动点了"断开"，别让发现回调立刻把连接又连回去
    var autoConnectSuppressed = false

    var client: ADBClient?
    private var discovery: ADBDeviceDiscovery?
    private var discoveryTask: Task<Void, Never>?
    /// 发现失败后的延迟重建只留一个，连续失败时别排队堆一串
    private var discoveryRetryTask: Task<Void, Never>?
    /// 监听 Wi-Fi 切换：旧网段的 mDNS 结果和 5555 扫描结果必须清掉
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "pingtou.adb.network")
    private var lastNetworkKey: String?
    var portScanTask: Task<Void, Never>?
    /// 扫描代号：取消后旧任务收尾时不能把新任务的指针/结果一起清掉
    var portScanGeneration = 0
    var lastPortScanAt: Date?
    private var logcatStream: ADBStream?
    private var logcatTask: Task<Void, Never>?

    // MARK: - 设备发现（mDNS）

    func startDiscovery() {
        startNetworkWatch()
        stopDiscovery()
        let browser = ADBDeviceDiscovery()
        discovery = browser
        let stream = browser.start()
        discoveryTask = Task { [weak self] in
            for await event in stream {
                guard let self else { return }
                switch event {
                case .devices(let list):
                    self.discovered = list
                        .map { Self.normalizedDiscovered($0) }
                        .filter { !Self.isUnroutableHost($0.host) }
                    self.discoveryNotice = nil
                    self.discoveryRetries = 0
                    Task { await self.tryAutoConnect(extraHosts: []) }
                case .ready:
                    break
                case .failure(let message):
                    self.handleDiscoveryFailure(message)
                }
            }
        }
    }

    /// 发现层拿到的 host 偶尔带 %en0 接口后缀，统一剥掉，列表显示和连接用同一个值。
    /// id 和 pairingPort 保持原样，只动 host
    private static func normalizedDiscovered(_ device: DiscoveredDevice) -> DiscoveredDevice {
        let clean = normalizedHost(device.host)
        guard clean != device.host else { return device }
        return DiscoveredDevice(id: device.id, name: device.name,
                                host: clean, port: device.port,
                                pairingPort: device.pairingPort)
    }

    /// mDNS 是系统服务，随时可能被回收（-65569 DefunctConnection）。
    /// 这里不把系统错误码打到控制台，只做静默重建 + 一行状态；
    /// 网段扫描是并行主通道，不依赖 mDNS。
    private func handleDiscoveryFailure(_ message: String) {
        let noPermission = message.contains("Local Network")
        discoveryNotice = noPermission
            ? "本地网络权限未开启：设置 → 本地网络 → 允许"
            : "正在重连设备发现…"
        discoveryRetryTask?.cancel()
        discoveryRetryTask = nil
        guard !noPermission else { return }   // 没权限重连也没用，等用户去开
        discoveryRetries += 1
        let delay = min(8.0, 0.3 * pow(2, Double(discoveryRetries - 1)))
        discoveryRetryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled, self.connectedHost == nil else { return }
            self.startDiscovery()
        }
    }

    /// 换 Wi-Fi / 换网段时清空旧设备；CastModel 有自己的监听，ADB 侧也需要一份
    private func startNetworkWatch() {
        guard pathMonitor == nil else { return }
        lastNetworkKey = Self.networkKey()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] _ in
            let key = Self.networkKey()
            Task { @MainActor in self?.applyNetworkKey(key) }
        }
        monitor.start(queue: pathQueue)
        pathMonitor = monitor
    }

    nonisolated private static func networkKey() -> String? {
        guard let iface = NetworkInfo.wifi() else { return nil }
        let parts = iface.ip.split(separator: ".")
        guard parts.count == 4 else { return iface.name }
        return iface.name + "/" + parts[0...2].joined(separator: ".")
    }

    private func applyNetworkKey(_ key: String?) {
        // 首次拿到 key 只做记录，不能当成"切换"去清空设备列表。
        // 但"启动时没 Wi-Fi，后来连上"要补一次发现，否则列表一直是空的。
        guard let previous = lastNetworkKey else {
            lastNetworkKey = key
            if key != nil && connectedHost == nil {
                handleNetworkChange()
            }
            return
        }
        guard key != previous else { return }
        lastNetworkKey = key
        handleNetworkChange()
    }

    /// 回前台时补一次网络校对：后台期间换了 Wi-Fi，NWPathMonitor 的回调可能晚到
    func refreshNetworkState() {
        applyNetworkKey(Self.networkKey())
    }

    private func handleNetworkChange() {
        append("网络已切换，清空旧设备与扫描结果")
        stopDiscovery()
        discovered.removeAll()
        stopPortScan()
        probedHosts.removeAll()
        portScanDone = false
        lastPortScanAt = nil
        // 重新开始发现与 5555 扫描；历史设备不再混进当前设备列表
        startDiscovery()
        startPortScan(force: true)
    }

    func stopDiscovery() {
        discoveryRetryTask?.cancel()
        discoveryRetryTask = nil
        discoveryTask?.cancel()
        discoveryTask = nil
        discovery?.stop()
        discovery = nil
    }

    // MARK: - 连接

    @Published var lastError: String?
    /// 自动发现不可用时的灰字提示，不跟连接错误抢红字
    @Published var discoveryNotice: String?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var discoveryRetries = 0
    /// 在途连接单独挡一层：disconnect 会把 busy 清掉，光靠 busy 挡不住
    /// scheduleReconnect / tryAutoConnect 各建一个 ADBClient
    private var connecting = false
    /// 连接代号。disconnect 或新连接会 +1，旧尝试回来时据此丢弃结果
    private var connectGeneration = 0

    func connect(host rawHost: String, port: UInt16 = 5555) async {
        guard !busy, !connecting else { return }
        // 解析层可能拼出 `192.168.1.2%en0` 这种带接口后缀的地址，先归一化再判连通性，
        // 否则一台正常的局域网设备会被误判成"连不上"
        let host = Self.normalizedHost(rawHost)
        if Self.isUnroutableHost(host) {
            lastError = "\(host) 是链路本地地址（fe80:: / 169.254.x），iPhone 连不了；请改用 192.168.x.x 这样的局域网 IPv4，或重新扫码配对。"
            append(lastError ?? "")
            return
        }
        busy = true
        connecting = true
        connectGeneration += 1
        let generation = connectGeneration
        defer {
            // 断开或新连接已经接管时，别把它们的 busy/connecting 清掉
            if generation == connectGeneration {
                busy = false
                connecting = false
            }
        }
        lastError = nil
        // 换设备前先把旧的日志流停掉，否则重连后续还会往同一个列表里灌旧数据
        stopLogcat()
        append("正在连接 \(host):\(port) …")

        do {
            let candidate = try ADBClient()
            try await candidate.connect(host: host, port: port)
            // 握手期间用户断开或又发起了新连接：这个结果作废，并且必须自己关掉
            guard generation == connectGeneration else {
                await candidate.disconnect()
                return
            }
            let previous = client
            client = candidate
            if let previous { await previous.disconnect() }
            guard generation == connectGeneration else { return }
            connectedHost = host
            connectedPort = port
            autoConnectSuppressed = false
            reconnectTask?.cancel()
            reconnectTask = nil
            screenshot = nil
            packages = []
            info = [:]
            thumbnails = [:]
            thumbnailOrder = []
            selectedPackages = []
            disabledPackages = []
            recentFrozen = []
            homePackage = nil
            appDetail = nil
            statusRows = []
            processes = []
            // 换设备后性能卡还挂着上一台的数据；清掉让 .task(id:) 重新拉
            perf = [:]
            logcatExportURL = nil
            await loadInfo()
            await loadPackages()
            await browse(path: "/sdcard")
            await refreshScreenGeometry()
            await refreshStatus()
            // 加载期间被断开：别再把“已连接”和历史记录补回去
            guard generation == connectGeneration else { return }
            recordHistory(host: host, port: port, name: info["型号"] ?? host,
                          serial: info["序列号"],
                          mdnsName: discovered.first(where: { $0.host == host })?.name)
            append("已连接 \(info["型号"] ?? host)")
            startHeartbeat()
        } catch {
            // 断开导致的取消不值得再报一次“连接失败”
            guard generation == connectGeneration else { return }
            var reason = "连接失败：\(error.localizedDescription)"
            if discovered.contains(where: { $0.host == host }) {
                reason += "\n这条来自无线调试广播，广播名谁都能注册，也可能不是 ADB 设备。"
            }
            lastError = reason
            append(reason)
        }
    }

    /// 手机休眠、换网或者 adbd 掉线时，ADB 不会主动告诉客户端；靠心跳尽早发现
    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self, !Task.isCancelled, let client = self.client else { return }
                do {
                    // 设备睡死时这条 shell 会永远挂着：以前没给超时，心跳就再也不报断了
                    _ = try await client.shell("echo ok", timeout: 6)
                } catch {
                    guard let host = self.connectedHost else { return }
                    let port = self.connectedPort
                    self.lastError = "连接已断开：设备可能休眠或换了网络"
                    self.append("连接已断开：\(error.localizedDescription)")
                    self.disconnect()
                    // mDNS 不刷新时以前只能靠用户手点，这里自己接回去
                    if self.autoReconnect, !self.autoConnectSuppressed {
                        self.scheduleReconnect(host: host, port: port)
                    }
                    return
                }
            }
        }
    }

    /// 断线重连：2/4/8/16/30 秒退避，连上就停
    private func scheduleReconnect(host: String, port: UInt16) {
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            var attempt = 0
            for delay in [2.0, 4.0, 8.0, 16.0, 30.0] {
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                guard let self, !Task.isCancelled, self.connectedHost == nil,
                      !self.autoConnectSuppressed else { return }
                attempt += 1
                self.append("正在自动重连（第 \(attempt) 次）…")
                await self.connect(host: host, port: port)
                if self.connectedHost != nil { return }
            }
        }
    }

    private func loadInfo() async {
        guard let client else { return }
        var fresh: [String: String] = [:]
        if let model = try? await client.getDeviceProperty("ro.product.model") { fresh["型号"] = model }
        if let android = try? await client.getAndroidVersion() { fresh["系统"] = "Android \(android)" }
        if let serial = try? await client.getDeviceSerial() { fresh["序列号"] = serial }
        if let battery = try? await client.getBatteryLevel() {
            fresh["电量"] = battery.replacingOccurrences(of: "level:", with: "").trimmingCharacters(in: .whitespaces)
        }
        guard self.client === client else { return }
        info = fresh
    }

    func loadPackages() async {
        guard let client else { return }
        let list = (try? await client.listPackages(includeSystem: showSystemApps)) ?? []
        // 拉列表期间换了设备：这是上一台的应用，写进去会对着错设备卸载/导出
        guard self.client === client else { return }
        packages = list
        await loadDisabledPackages()
    }

    func toggleSystemApps() async {
        showSystemApps.toggle()
        await loadPackages()
    }

    // MARK: - 配对

    /// 配对结果：成功后留在面板里显示，由用户决定关不关；失败给原文
    @Published var pairingNotice: String?

    func pair(host: String, port: UInt16, code: String) async {
        guard !busy else { return }
        busy = true
        pairingNotice = nil
        append("正在与 \(host):\(port) 配对 …")
        do {
            let peer = try await ADBPairing.pair(host: host, port: port, code: code)
            append("配对成功：\(peer.name)")
            // 不在这里关面板：以前关掉时会把嵌套的二维码 sheet 一起带走，
            // 用户看到的就是"配对完直接跳回控制台"。现在留在原地显示结果
            pairingNotice = "已配对：\(peer.name)"
        } catch {
            append("配对失败：\(error.localizedDescription)")
            pairingNotice = "配对失败：\(error.localizedDescription)"
        }
        busy = false
    }

    // MARK: - 设备操作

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
                    _ = try? await client.shell("input keyevent KEYCODE_WAKEUP")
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


    // MARK: - 文件管理

    func browse(path: String) async {
        guard let client else { append("先连接一台设备"); return }
        browseGeneration += 1
        let generation = browseGeneration
        do {
            let entries = try await client.listDirectoryEntries(path)
            guard self.client === client, generation == browseGeneration else { return }
            files = entries.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            currentPath = path
            // 换了目录还留着上一目录的搜索词，会直接显示"没有匹配的文件"，看着像目录空了
            fileQuery = ""
        } catch {
            guard generation == browseGeneration else { return }
            append("打开目录失败：\(error.localizedDescription)")
        }
    }

    /// 行内下载按钮入口，重复点击会被挡住，进度条旁有取消
    func startDownload(_ entry: FileEntry) {
        guard downloadTask == nil else { return }
        downloadTask = Task {
            await downloadFile(entry)
            downloadTask = nil
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    /// 进度回调只改这几个字段，闭包不再直接碰 self。
    /// 传输是按 64 KiB 分块回调的，100 MB 就是 1600 次；每次都赋值会让
    /// 两千多行的 AdbView 全量重算视图，必须节流到 0.5% 或 100 ms 一次
    func applyDownloadProgress(_ ratio: Double) {
        let clamped = min(max(ratio, 0), 1)
        let now = Date()
        if clamped < 1,
           abs(clamped - downloadPercent) < 0.005,
           now.timeIntervalSince(lastDownloadTick) < 0.1 { return }
        lastDownloadTick = now
        downloadPercent = clamped
    }

    func applyPreviewProgress(_ ratio: Double) {
        let clamped = min(max(ratio, 0), 1)
        let now = Date()
        if clamped < 1,
           abs(clamped - previewPercent) < 0.005,
           now.timeIntervalSince(lastPreviewTick) < 0.1 { return }
        lastPreviewTick = now
        previewPercent = clamped
    }

    func applyUploadProgress(_ ratio: Double) {
        let clamped = min(max(ratio, 0), 1)
        let now = Date()
        if clamped < 1,
           abs(clamped - uploadPercent) < 0.005,
           now.timeIntervalSince(lastUploadTick) < 0.1 { return }
        lastUploadTick = now
        uploadPercent = clamped
    }

    func startUpload(_ url: URL, folder: Bool = false) {
        guard uploadTask == nil else { return }
        uploadTask = Task {
            if folder {
                await uploadFolder(localURL: url)
            } else {
                await uploadFile(localURL: url)
            }
            uploadTask = nil
        }
    }

    func cancelUpload() {
        uploadTask?.cancel()
    }

    func downloadFile(_ entry: FileEntry) async {
        guard let client else { append("先连接一台设备"); return }
        downloadingName = entry.name
        downloadPercent = entry.size > 0 ? 0 : 1
        defer { downloadingName = nil }

        let dir = AppDirs.documents
        let dest = uniqueDestination(dir: dir, name: entry.name)
        do {
            // 流式写盘，按字节回报进度；超过 64MB 的大文件也能下
            let model = self
            let knownSize: Int64? = entry.size > 0 ? Int64(clamping: entry.size) : nil
            try await client.pullFile(remotePath: entry.fullPath, to: dest) { p in
                // pullFile 不知道远端大小，用列表里已经拿到的 size 补，进度条才不会永远停在 0
                guard let total = p.totalUnits ?? knownSize, total > 0 else { return }
                await model.applyDownloadProgress(Double(p.completedUnits) / Double(total))
            }
            downloadPercent = 1
            downloadResult = dest
            showDownloadShare = true
            append("已下载 \(entry.name)")
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: dest)
            append("已取消下载 \(entry.name)")
        } catch {
            try? FileManager.default.removeItem(at: dest)
            append("下载失败：\(error.localizedDescription)")
        }
    }

    /// 存相册也进 downloadTask：顶部横幅的取消按钮才管得到，也不能并发两个
    func startDownloadToAlbum(_ entry: FileEntry) {
        guard downloadTask == nil else { return }
        downloadTask = Task {
            await downloadAndSaveToAlbum(entry)
            downloadTask = nil
        }
    }

    /// 下载后直接存相册，不在 Documents 留副本
    func downloadAndSaveToAlbum(_ entry: FileEntry) async {
        guard let client else { append("先连接一台设备"); return }
        downloadingName = entry.name
        downloadPercent = entry.size > 0 ? 0 : 1
        defer { downloadingName = nil }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("album-\(UUID().uuidString)-\(entry.name)")
        try? FileManager.default.removeItem(at: tmp)
        do {
            let model = self
            let knownSize: Int64? = entry.size > 0 ? Int64(clamping: entry.size) : nil
            try await client.pullFile(remotePath: entry.fullPath, to: tmp) { p in
                guard let total = p.totalUnits ?? knownSize, total > 0 else { return }
                await model.applyDownloadProgress(Double(p.completedUnits) / Double(total))
            }
            try await saveDownloadToAlbum(tmp)
        } catch is CancellationError {
            append("已取消存相册 \(entry.name)")
        } catch {
            append("存相册失败：\(error.localizedDescription)")
        }
        try? FileManager.default.removeItem(at: tmp)
    }

    /// 把刚下载的文件存进相册（图片 / 视频）
    func saveDownloadToAlbum(_ url: URL) async {
        let ext = url.pathExtension.lowercased()
        do {
            if ["jpg", "jpeg", "png", "heic", "webp", "gif"].contains(ext) {
                let path = url.path
                let decoded = await Task.detached(priority: .userInitiated) {
                    UIImage(contentsOfFile: path)
                }.value
                guard let image = decoded else {
                    throw NSError(domain: "Album", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "读不出这张图"])
                }
                try await PhotoSaver.saveImage(image)
            } else if ["mp4", "mov", "m4v", "3gp", "mkv"].contains(ext) {
                try await PhotoSaver.saveVideo(url)
            } else {
                throw NSError(domain: "Album", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "这个格式相册收不了，存到「文件」里更合适"])
            }
            append("已存进相册")
        } catch {
            append("存相册失败：\(error.localizedDescription)")
        }
    }

    // MARK: - 文件上传 / 管理

    func uploadFile(localURL: URL) async {
        guard let client else { append("先连接一台设备"); return }
        busy = true
        defer { busy = false }
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }
        uploadingName = localURL.lastPathComponent
        uploadPercent = 0
        defer { uploadingName = nil }
        let remote = joined(currentPath, localURL.lastPathComponent)
        do {
            append("正在上传 \(localURL.lastPathComponent) …")
            let model = self
            try await client.pushFile(from: localURL, to: remote) { p in
                guard let total = p.totalUnits, total > 0 else { return }
                await model.applyUploadProgress(Double(p.completedUnits) / Double(total))
            }
            append("已上传到 \(remote)")
            await browse(path: currentPath)
        } catch is CancellationError {
            // 半截文件留在设备上会被当成完整文件，删掉
            _ = try? await client.shell("rm -f \(adbShellQuote(remote))")
            append("已取消上传 \(localURL.lastPathComponent)")
        } catch {
            _ = try? await client.shell("rm -f \(adbShellQuote(remote))")
            append("上传失败：\(error.localizedDescription)")
        }
    }

    func uploadFolder(localURL: URL) async {
        guard let client else { append("先连接一台设备"); return }
        busy = true
        defer { busy = false }
        let accessing = localURL.startAccessingSecurityScopedResource()
        defer { if accessing { localURL.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let remoteBase = joined(currentPath, localURL.lastPathComponent)
        uploadingName = localURL.lastPathComponent
        defer { uploadingName = nil }
        var count = 0
        do {
            _ = try await client.shell("mkdir -p \(adbShellQuote(remoteBase))")
            let enumerator = fm.enumerator(at: localURL, includingPropertiesForKeys: [.isDirectoryKey])
            while let item = enumerator?.nextObject() as? URL {
                let basePath = localURL.path
                let rel: String
                if item.path.hasPrefix(basePath) {
                    rel = String(item.path.dropFirst(basePath.count))
                } else {
                    rel = "/" + item.lastPathComponent
                }
                let remote = remoteBase + rel
                let values = try item.resourceValues(forKeys: [.isDirectoryKey])
                if values.isDirectory == true {
                    _ = try await client.shell("mkdir -p \(adbShellQuote(remote))")
                } else {
                    uploadingName = item.lastPathComponent
                    uploadPercent = 0
                    let model = self
                    try await client.pushFile(from: item, to: remote) { p in
                        guard let total = p.totalUnits, total > 0 else { return }
                        await model.applyUploadProgress(Double(p.completedUnits) / Double(total))
                    }
                    count += 1
                }
            }
            append("文件夹上传完成，共 \(count) 个文件 → \(remoteBase)")
            await browse(path: currentPath)
        } catch is CancellationError {
            append("已取消文件夹上传，已传 \(count) 个")
        } catch {
            append("文件夹上传失败：\(error.localizedDescription)")
        }
    }

    func createDirectory(name: String) async {
        guard let client else { return }
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            append("目录名不能为空")
            return
        }
        // 带斜杠会被 mkdir -p 当成多级路径建到别的地方去
        guard !trimmed.contains("/") else {
            append("目录名里不能带 /：\(trimmed)")
            return
        }
        do {
            let remote = joined(currentPath, trimmed)
            _ = try await client.shell("mkdir -p \(adbShellQuote(remote))")
            // mkdir -p 对"已存在"和"部分目录不可写"都可能静默返回 0，读回确认
            let check = (try? await client.shell("test -d \(adbShellQuote(remote)) && echo yes")) ?? ""
            guard check.contains("yes") else {
                append("创建失败：\(remote) 没建成，这个目录可能不允许写")
                return
            }
            append("已创建目录 \(remote)")
            await browse(path: currentPath)
        } catch {
            append("创建失败：\(error.localizedDescription)")
        }
    }

    func renameEntry(_ entry: FileEntry, to newName: String) async {
        guard let client else { return }
        let trimmed = newName.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        do {
            let dest = joined(parentDir(entry.fullPath), trimmed)
            _ = try await client.shell("mv \(adbShellQuote(entry.fullPath)) \(adbShellQuote(dest))")
            append("已重命名 → \(dest)")
            renameTarget = nil
            await browse(path: currentPath)
        } catch {
            append("重命名失败：\(error.localizedDescription)")
        }
    }

    func deleteEntry(_ entry: FileEntry) async {
        guard let client else { return }
        do {
            _ = try await client.shell("rm -rf \(adbShellQuote(entry.fullPath))")
            append("已删除 \(entry.fullPath)")
            await browse(path: currentPath)
        } catch {
            append("删除失败：\(error.localizedDescription)")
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
                : "已导出 \(exported.count) 个文件（base + split）：\(exported.joined(separator: "、"))\n\n都在「文件」App › 我的 iPhone › Adb Toolkit 里。"
            append(exported.count == 1 ? "已导出 \(first)" : "已导出 \(exported.count) 个文件：\(exported.joined(separator: "、"))")
            exportNotice = msg
        } catch {
            let msg = "导出失败：\(error.localizedDescription)"
            append(msg)
            exportNotice = msg
        }
    }

    func expandNotifications() async { await run("cmd statusbar expand-notifications") }
    func collapseNotifications() async { await run("cmd statusbar collapse") }

    // MARK: - 路径辅助

    func joined(_ parent: String, _ child: String) -> String {
        let p = parent.hasSuffix("/") ? String(parent.dropLast()) : parent
        return p + "/" + child
    }

    func uniqueDestination(dir: URL, name: String) -> URL {
        let fm = FileManager.default
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        let first = dir.appendingPathComponent(name)
        guard fm.fileExists(atPath: first.path) else { return first }
        var index = 2
        while true {
            let newName = ext.isEmpty ? "\(base)-\(index)" : "\(base)-\(index).\(ext)"
            let candidate = dir.appendingPathComponent(newName)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }

    func parentDir(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let slash = trimmed.lastIndex(of: "/") else { return "/" }
        let parent = String(trimmed[..<slash])
        return parent.isEmpty ? "/" : "/" + parent
    }

    // MARK: - Shell / 遥控

    /// adb shell 的输出偶尔夹着 ANSI 颜色/光标控制序列（部分厂商 busybox 的 ls、top），
    /// 终端里直接显示就是一片 [1;32m 这种乱码。CR 也要去掉，否则每行尾部多一个回车。
    private static let ansiEscape = try! NSRegularExpression(
        pattern: "\u{1B}(?:\\[[0-9;?]*[ -/]*[@-~]|\\][^\u{07}\u{1B}]*(?:\u{07}|\u{1B}\\\\))"
    )

    private func stripControlSequences(_ text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var out = Self.ansiEscape.stringByReplacingMatches(in: text, range: range, withTemplate: "")
        out = out.replacingOccurrences(of: "\r\n", with: "\n")
        out = out.replacingOccurrences(of: "\r", with: "")
        return out
    }

    func run(_ command: String) async {
        guard let client else { append("先连接一台设备"); return }
        guard !busy else { return }
        let trimmed = command.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        // clear / cls 是本地清屏，不用打到设备上
        if trimmed == "clear" || trimmed == "cls" { clearConsole(); return }
        if shellHistory.last != trimmed {
            shellHistory.append(trimmed)
            if shellHistory.count > 200 { shellHistory.removeFirst(shellHistory.count - 200) }
        }
        // 先回显命令再执行：以前执行完才回显，慢命令期间屏幕上什么都没有，像卡死
        append("$ \(trimmed)")
        busy = true
        defer { busy = false }
        do {
            // 没有上限的话，logcat / sleep / top 这类命令会把 busy 永久占住，
            // 整页按钮全灰掉，自动重连也会被 !busy 挡住
            let output = try await client.shell(trimmed, timeout: 120)
            let text = stripControlSequences(output).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { append("(无输出)") } else {
                // split 默认丢空行，dumpsys / getprop 里的空行分隔会整段消失；
                // 首尾空行已被上面的 trim 去掉，直接按 \n 切不会多出空尾巴
                appendLines(text.components(separatedBy: "\n"))
            }
        } catch ADBError.timeout {
            append("命令超过 120 秒，已中断（长驻命令建议用日志页或加 --time-limit）")
        } catch {
            append("失败：\(error.localizedDescription)")
            if !client.isConnected { disconnect() }
        }
    }

    /// 遥控按键不进 shell 历史、不占终端的串行队列：
    /// 连按音量/方向键时一条条排队会丢键，历史里也会灌满 input keyevent
    func key(_ code: Int) async {
        guard let client else { return }
        _ = try? await client.shell("input keyevent \(code)")
    }

    // MARK: - Logcat

    func toggleLogcat() async {
        if logcatOn {
            stopLogcat()
            return
        }
        guard let client else { append("先连接一台设备"); return }
        do {
            let stream = try await client.openLogcatStream()
            logcatStream = stream
            logcatOn = true
            let session = logcatSession
            logcatTask = Task { await readLogcat(stream, session: session) }
        } catch {
            append("日志打开失败：\(error.localizedDescription)")
        }
    }

    private func readLogcat(_ stream: ADBStream, session: Int) async {
        while !Task.isCancelled && !stream.isClosed {
            do {
                let message = try await stream.readMessage(timeout: 20)
                // readMessage 返回时任务可能已经被 stopLogcat 取消：这批数据属于旧会话
                guard session == logcatSession else { break }
                if message.command == ADBCommand.write.rawValue {
                    try await stream.sendReady()
                    guard session == logcatSession else { break }
                    let text = String(data: message.data, encoding: .utf8) ?? ""
                    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
                        appendLogcat(String(line), session: session)
                    }
                } else if message.command == ADBCommand.close.rawValue {
                    await stream.acknowledgeRemoteClose()
                    break
                }
            } catch ADBError.timeout {
                // 设备安静 20 秒不等于日志结束；继续等下一批，不能自动把 logcat 关掉
                continue
            } catch {
                break
            }
        }
        // 这条流可能是被停掉之后才退出的（刚关又立刻重开的情况）。
        // 那时界面上的已经是新流，别把新流的状态一起清掉
        if session == logcatSession, logcatStream === stream {
            logcatStream = nil
            logcatOn = false
        }
    }

    private func stopLogcat() {
        // 先推进代号：在途的 readMessage / flush 回来时会被下面两道 guard 丢掉
        logcatSession += 1
        logcatTask?.cancel()
        logcatTask = nil
        resetLogcatBuffer()
        if let stream = logcatStream {
            logcatStream = nil
            Task { try? await stream.close() }
        }
        logcatOn = false
    }

    // MARK: - 断开

    func disconnect(userInitiated: Bool = false) {
        if userInitiated { autoConnectSuppressed = true }
        // 在途连接作废：等它回来时代号已经对不上，会自己关掉候选 client
        connectGeneration += 1
        connecting = false
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        stopLogcat()
        // 录制中直接断开时任务还挂着，界面会永远停在“停止录制”
        if recording { stopRecording() }
        recordTask?.cancel()
        recordTask = nil
        recording = false
        installTask?.cancel()
        installTask = nil
        installName = nil
        // 传输任务挂在旧 client 上，不断掉的话横幅会一直停在某个百分比
        downloadTask?.cancel()
        downloadTask = nil
        downloadingName = nil
        downloadPercent = 0
        uploadTask?.cancel()
        uploadTask = nil
        uploadingName = nil
        uploadPercent = 0
        previewTask?.cancel()
        previewTask = nil
        previewBusyName = nil
        previewPercent = 0
        busy = false
        // 先抓局部变量再置空：直接在 Task 里读 client 的话，执行时它已经是 nil，
        // 旧连接永远关不掉（adbd 那边会一直挂着这个会话）
        let doomed = client
        client = nil
        if let doomed {
            Task { await doomed.disconnect() }
        }
        connectedHost = nil
        info = [:]
        packages = []
        screenshot = nil
        perf = [:]
        processes = []
        files = []
        thumbnails = [:]
        thumbnailOrder = []
        statusRows = []
        selectedPackages = []
        disabledPackages = []
        recentFrozen = []
        homePackage = nil
        appDetail = nil
        resetLogcatBuffer()
        logcatLines.removeAll()
        currentPath = "/sdcard"
        append("已断开")
    }

    func clearConsole() { lines.removeAll() }
    func clearLogcat() {
        resetLogcatBuffer()
        logcatLines.removeAll()
        logcatExportURL = nil
    }

    func append(_ text: String) {
        consoleSeq += 1
        lines.append(ConsoleLine(id: consoleSeq, text: text))
        // 终端要留得住长输出（getprop / dumpsys 一动就几百行）
        if lines.count > 1000 { lines.removeFirst(lines.count - 1000) }
    }

    /// 整段输出一次进表：逐行 append 会让 dumpsys 上千行触发上千次
    /// objectWillChange，SwiftUI 每行重建一次终端视图，主线程直接卡住
    func appendLines(_ newLines: [String]) {
        guard !newLines.isEmpty else { return }
        for text in newLines {
            consoleSeq += 1
            lines.append(ConsoleLine(id: consoleSeq, text: text))
        }
        if lines.count > 1000 { lines.removeFirst(lines.count - 1000) }
    }

    private func appendLogcat(_ text: String, session: Int) {
        guard session == logcatSession else { return }
        logcatSeq += 1
        logcatPending.append(LogcatLine(id: logcatSeq, text: text))
        if logcatFlushTask == nil {
            logcatFlushTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 120_000_000)
                // stopLogcat 会 cancel 这个任务；取消后不能再碰新会话的 flush 指针
                guard let self, !Task.isCancelled else { return }
                self.flushLogcat(session: session)
            }
        }
    }

    private func flushLogcat(session: Int) {
        // resetLogcatBuffer 之后旧任务即使已经醒过来也不能再写列表
        guard session == logcatSession else { return }
        logcatFlushTask = nil
        guard !logcatPending.isEmpty else { return }
        logcatLines.append(contentsOf: logcatPending)
        logcatPending.removeAll()
        // 淘汰后下标会整体前移，所以 id 必须自带、不能用下标
        if logcatLines.count > 300 { logcatLines.removeFirst(logcatLines.count - 300) }
    }

    /// 清空待写缓冲但不推进会话代号：clearLogcat 还要接着收当前流的日志
    private func resetLogcatBuffer() {
        logcatFlushTask?.cancel()
        logcatFlushTask = nil
        logcatPending.removeAll()
    }
}

// MARK: - 界面

struct AdbView: View {

    @ObservedObject var model: CastModel
    @ObservedObject var adb: AdbModel
    var onClose: (() -> Void)? = nil

    @State private var pairHost = ""
    @State private var pairPort = ""
    @State private var pairCode = ""
    @State private var connectPort = ""
    @State private var dirName = ""
    @State private var renameName = ""
    @State private var showSortMenu = false
    @State private var showFileMenu = false
    @State private var fileMenuTarget: FileEntry?
    /// 等待确认的冻结目标；非空时弹出 MDDialog，确认后才执行
    @State private var pendingFreeze: [String] = []
    @State private var freezeMessage = ""
    @State private var freezeRefusalMessage: String?
    @State private var showRecentFrozen = false
    @State private var shellText = ""
    /// ↑/↓ 翻 shellHistory 时的位置；nil 表示没在翻，输入框里是用户自己的草稿
    @State private var historyCursor: Int?
    @State private var historyDraft = ""
    @State private var page: AdbPage = .info
    /// 日志自动跟随最新；用户往回翻时暂停，点“回到最新”恢复
    @State private var logcatFollow = true
    @State private var showCast = false
    @State private var showMirror = false
    @State private var showMirrorQuality = false
    @State private var showAbout = false
    @State private var showQRPairing = false {
        didSet { if showQRPairing { adb.closeOtherSheets(except: "qr") } }
    }

    /// 文件行「更多」菜单：下载、存相册按文件类型出现
    private func fileMenuActions() -> [MDDialogAction] {
        var items: [MDDialogAction] = []
        if let e = fileMenuTarget, !e.isDirectory {
            let ext = (e.name as NSString).pathExtension.lowercased()
            let isMedia = ["jpg", "jpeg", "png", "heic", "webp", "gif",
                           "mp4", "mov", "m4v", "3gp", "mkv"].contains(ext)
            items.append(MDDialogAction(title: "下载到「文件」") {
                if let target = fileMenuTarget { adb.startDownload(target) }
                fileMenuTarget = nil
            })
            if isMedia {
                items.append(MDDialogAction(title: "存到相册") {
                    if let target = fileMenuTarget { adb.startDownloadToAlbum(target) }
                    fileMenuTarget = nil
                })
            }
        }
        items.append(MDDialogAction(title: "重命名") {
            if let e = fileMenuTarget {
                renameName = e.name
                adb.renameTarget = e
            }
            fileMenuTarget = nil
        })
        items.append(MDDialogAction(title: "删除", destructive: true) {
            if let e = fileMenuTarget {
                Task { await adb.deleteEntry(e) }
            }
            fileMenuTarget = nil
        })
        items.append(MDDialogAction(title: "取消") { fileMenuTarget = nil })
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

    /// 最近冻结列表兼作恢复入口：点哪个就 pm enable 哪个
    private func recentFrozenActions() -> [MDDialogAction] {
        let frozen = adb.recentFrozen
        var items = frozen.map { package in
            MDDialogAction(title: "恢复 \(package)") {
                Task { await adb.restorePackages([package]) }
            }
        }
        if frozen.count > 1 {
            items.insert(MDDialogAction(title: "全部恢复") {
                Task { await adb.restorePackages(frozen) }
            }, at: 0)
        }
        items.append(MDDialogAction(title: "取消") {})
        return items
    }

    /// 下载/上传切到别的分页后也要能看到，不然任务在跑、界面上什么都没有
    private func transferBanner(name: String, percent: Double, isDownload: Bool) -> some View {
        HStack(spacing: 10) {
            Image(systemName: isDownload ? "arrow.down.circle" : "arrow.up.circle")
                .font(.system(size: 14))
                .foregroundStyle(Color.md3Primary)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(isDownload ? "正在下载" : "正在上传") \(name)")
                    .font(MDType.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "\(Int(percent * 100))%")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            }
            Spacer(minLength: 0)
            MDTextAction("取消", tint: Color.md3Error) {
                if isDownload { adb.cancelDownload() } else { adb.cancelUpload() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.md3Container)
    }

    private func installBanner(_ name: String) -> some View {
        HStack(spacing: 10) {
            MDIndeterminateBar()
                .frame(width: 54)
            VStack(alignment: .leading, spacing: 1) {
                Text("正在安装 \(name)")
                    .font(MDType.label)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text("等设备确认，不会卡住")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            }
            Spacer(minLength: 0)
            MDTextAction("取消", tint: Color.md3Error) { adb.installTask?.cancel() }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.md3Container)
    }

    private var topSubtitle: String {
        guard let host = adb.connectedHost else { return "未连接" }
        return "\(host):\(adb.connectedPort)"
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MDTopBar(adb.connectedHost == nil ? "控制台" : "设备",
                         subtitle: topSubtitle) {
                    HStack(spacing: 0) {
                        topBarIcon("link", "配对设备") {
                            adb.showPairing = true
                        }
                        if adb.connectedHost != nil {
                            topBarIcon("power", "断开连接", tint: Color.md3Error) {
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
                    MDTabRow(items: AdbPage.allCases,
                             title: { $0.title },
                             selection: $page)
                }

                if adb.connectedHost != nil, page == .terminal {
                    // 终端是命令行，自己管滚动和底部输入行，不能跟着整页一起滚
                    TerminalView(adb: adb)
                } else {
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 20) {
                        if adb.connectedHost != nil {
                            pageContent
                                .transition(.opacity)
                                .animation(.easeOut(duration: 0.2), value: page)
                        } else {
                            deviceList
                            scanStatus
                        }
                        // 已连接时整个未连接区块都不渲染，灰字不会残留
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                }
                    }
            }
            .background(AppBackground())
            .toolbar(.hidden, for: .navigationBar)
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
            .sheet(isPresented: $adb.showDownloadShare) {
                // 下载完成后直接给出口：存到「文件」、存相册、发送到别处
                if let url = adb.downloadResult {
                    ActivityShareSheet(items: [url])
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                }
            }
            .sheet(isPresented: $adb.showPairing) { pairingSheet }
            .sheet(isPresented: $showQRPairing) { QRCodePairingView(adb: adb) }
            .sheet(isPresented: $adb.showRecordOptions) { AdbRecordOptionsSheet(adb: adb) }
            .sheet(isPresented: $adb.showInstallOptions) { AdbInstallOptionsSheet(adb: adb) }
            .sheet(item: $adb.appDetail) { detail in
                AdbAppDetailSheet(adb: adb, package: detail.package)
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
                DocumentPicker(allowsMultiple: false,
                               asCopy: adb.pickerIntent != .uploadFolder,
                               contentTypes: adb.pickerIntent == .uploadFolder ? [.folder] : [.item]) { urls in
                    let intent = adb.pendingPicker
                    adb.clearPendingPicker()
                    adb.pickerIntent = nil
                    guard let url = urls.first else { return }
                    Task {
                        switch intent {
                        case .installApk:
                            adb.installName = url.lastPathComponent
                            adb.installTask = Task {
                                await adb.installApkWithOptions(url)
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
            .md3Dialog(
                title: "导出 APK",
                message: adb.exportNotice ?? "",
                isPresented: Binding(
                    get: { adb.exportNotice != nil },
                    set: { if !$0 { adb.exportNotice = nil } }
                ),
                actions: [MDDialogAction(title: "好") { adb.exportNotice = nil }]
            )
            .md3Dialog(
                title: adb.notice?.title ?? "提示",
                message: adb.notice?.message ?? "",
                isPresented: Binding(
                    get: { adb.notice != nil },
                    set: { if !$0 { adb.notice = nil } }
                ),
                actions: [MDDialogAction(title: "好") { adb.notice = nil }]
            )
            .md3Dialog(
                title: "冻结 \(pendingFreeze.count) 个应用",
                message: freezeMessage,
                isPresented: Binding(
                    get: { !pendingFreeze.isEmpty },
                    set: { if !$0 { pendingFreeze = [] } }
                ),
                actions: [
                    MDDialogAction(title: "取消") { pendingFreeze = [] },
                    MDDialogAction(title: "冻结", destructive: true) {
                        let targets = pendingFreeze
                        pendingFreeze = []
                        Task { await adb.freezePackages(targets) }
                    }
                ]
            )
            .md3Dialog(
                title: "不能冻结",
                message: freezeRefusalMessage ?? "",
                isPresented: Binding(
                    get: { freezeRefusalMessage != nil },
                    set: { if !$0 { freezeRefusalMessage = nil } }
                ),
                actions: [MDDialogAction(title: "好") { freezeRefusalMessage = nil }]
            )
            .md3Menu(
                title: "最近冻结",
                isPresented: $showRecentFrozen,
                items: recentFrozenActions()
            )
            .md3Dialog(
                title: "新建目录",
                field: MDDialogField(placeholder: "目录名", text: $dirName),
                isPresented: $adb.showNewDir,
                actions: [
                    MDDialogAction(title: "取消") { dirName = ""; adb.showNewDir = false },
                    MDDialogAction(title: "创建") {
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
            .md3Dialog(
                title: "重命名",
                field: MDDialogField(placeholder: "新名称", text: $renameName),
                isPresented: Binding(
                    get: { adb.renameTarget != nil },
                    set: { if !$0 { adb.renameTarget = nil } }
                ),
                actions: [
                    MDDialogAction(title: "取消") { adb.renameTarget = nil },
                    MDDialogAction(title: "确定") {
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
            .md3Menu(
                title: "排序方式",
                isPresented: $showSortMenu,
                items: FileSortMode.allCases.map { mode in
                    MDDialogAction(title: mode.rawValue) { adb.fileSort = mode }
                }
            )
            .md3Menu(
                isPresented: $showFileMenu,
                items: fileMenuActions()
            )
        }
    }

    // MARK: 未连接时的状态

    /// 没连上时只给状态和下一步，不把终端和命令堆在首页
    private var scanStatus: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 6) {
                if adb.busy {
                    MDIndeterminateBar().frame(width: 40)
                } else {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 11))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                }
                Text(scanStatusText)
                    .font(MDType.label)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(1)
            }

            if adb.discovered.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("手机端要打开「无线调试」")
                        .font(MDType.bodyStrong)
                        .foregroundStyle(Color.md3OnSurface)
                    Text("Android 11 以上：开发者选项 → 无线调试，勾选“始终允许”。老机型先 USB 执行 adb tcpip 5555。")
                        .font(MDType.label)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 2)
            }

            DisclosureGroup {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(adb.lines.suffix(20)) { line in
                        Text(line.text)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 6)
            } label: {
                Text("扫描日志")
                    .font(MDType.label)
                    .foregroundStyle(Color.md3Primary)
            }
        }
        .padding(14)
        .background {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.md3ContainerLow)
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
                                         ? Color.md3OnPrimaryContainer
                                         : Color.md3OnSurfaceVariant)
                        .background(
                            Capsule(style: .continuous)
                                .fill(page == item
                                      ? Color.md3PrimaryContainer
                                      : Color.md3ContainerHigh)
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
                    .font(MDType.labelSmall)
                    .tracking(0.6)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                Spacer()
                if !adb.probedHosts.isEmpty {
                    Text(verbatim: "扫描 \(adb.probedHosts.count)")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background { Capsule().fill(Color.md3ContainerHigh) }
                }
                MDIconButton(symbol: "arrow.clockwise", size: 30, style: .tonal) {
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
                    .foregroundStyle(Color.md3OnSurfaceVariant)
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
                .font(MDType.label)
                .foregroundStyle(Color.md3OnPrimaryContainer)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background { Capsule().fill(Color.md3PrimaryContainer) }
                .disabled(adb.busy)
                .opacity(adb.busy ? 0.5 : 1)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.md3ContainerHigh)
            }

            // 连接失败这类信息以前只在终端页可见，这里给一行状态，别让人干等着
            if adb.connectedHost == nil, let notice = adb.discoveryNotice {
                Text(notice)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            } else if adb.connectedHost == nil, let last = adb.lines.last?.text, !last.isEmpty {
                Text(last)
                    .font(MDType.labelSmall)
                    .foregroundStyle(last.contains("连接失败") || last.contains("错误")
                                     ? Color.md3Error : Color.md3OnSurfaceVariant)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }

            if let name = adb.uploadingName {
                HStack(spacing: 10) {
                    ProgressView(value: adb.uploadPercent)
                        .tint(Color.md3Primary)
                        .frame(maxWidth: .infinity)
                    Text(verbatim: "传 \(name) \(Int(adb.uploadPercent * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                    Button {
                        adb.cancelUpload()
                    } label: {
                        Text("取消")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.md3Error)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.md3ContainerHigh))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)
            }

            if let name = adb.previewBusyName {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(Color.md3Primary)
                    Text("正在打开 \(name)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                    Spacer()
                    Button {
                        adb.cancelPreview()
                    } label: {
                        Text("取消")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.md3Error)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.md3ContainerHigh))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)
            }

            let rows = mergedRows

            if rows.isEmpty {
                Text("还没有设备")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.md3ContainerLow))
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
                                        .fill(Color.md3ContainerHigh)
                                    Image(systemName: "terminal")
                                        .font(.system(size: 15, weight: .medium))
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                }
                                .frame(width: 38, height: 38)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.name)
                                        .font(.system(size: 15, weight: .semibold))
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        Text(verbatim: "\(row.host):\(row.port)")
                                            .font(.system(size: 12, design: .monospaced))
                                            .foregroundStyle(Color.md3OnSurfaceVariant)
                                        if !row.source.isEmpty {
                                            Text(row.source)
                                                .font(MDType.labelSmall)
                                                .foregroundStyle(Color.md3OnSurfaceVariant.opacity(0.8))
                                        }
                                    }
                                }
                                Spacer(minLength: 0)
                                if adb.connectedHost == row.host {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.md3Primary)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(Color.md3Outline)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 11)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < rows.count - 1 { MDDivider() }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.md3ContainerLow))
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
                            tint: Color = Color.md3OnSurfaceVariant,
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
        MDSection("设备信息") {
            let keys = adb.info.keys.sorted()
            ForEach(Array(keys.enumerated()), id: \.offset) { index, key in
                if index > 0 { MDDivider() }
                MDRow(key) {
                    Text(adb.info[key] ?? "")
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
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
                    .font(MDType.label)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .foregroundStyle(Color.md3OnSecondaryContainer)
            .frame(maxWidth: .infinity, minHeight: 62)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.md3SecondaryContainer))
        }
        .buttonStyle(.plain)
    }

    private var screenshotCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("截图")
                .font(MDType.labelSmall)
                .tracking(0.6)
                .foregroundStyle(Color.md3OnSurfaceVariant)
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

    private var visiblePackages: [String] {
        let query = adb.packageQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return adb.packages }
        return adb.packages.filter { $0.localizedCaseInsensitiveContains(query) }
    }

    private var packageSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            MDPageHeader("应用") {
                MDTextAction(adb.showSystemApps ? "含系统" : "去系统") {
                    Task { await adb.toggleSystemApps() }
                }
                MDTextAction(adb.batchMode ? "完成" : "批量") {
                    adb.batchMode.toggle()
                    if !adb.batchMode { adb.selectedPackages.removeAll() }
                }
            }

            MDSearchField(text: $adb.packageQuery, placeholder: "搜索包名", mono: true)

            if adb.batchMode {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Text(verbatim: "已选 \(adb.selectedPackages.count)")
                            .font(MDType.label)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                        Spacer()
                        miniButton("全选") { adb.selectedPackages = Set(visiblePackages) }
                        miniButton("清空") { adb.selectedPackages.removeAll() }
                    }
                    HStack(spacing: 8) {
                        miniButton("冻结") { requestFreeze(Array(adb.selectedPackages)) }
                        let frozenSelected = adb.selectedPackages.filter {
                            adb.disabledPackages.contains($0)
                        }
                        if !frozenSelected.isEmpty {
                            miniButton("恢复") {
                                Task { await adb.restorePackages(Array(frozenSelected)) }
                            }
                        }
                        miniButton("导出") {
                            Task { await adb.exportSelected(Array(adb.selectedPackages)) }
                        }
                        Spacer(minLength: 8)
                        miniButton("卸载", destructive: true) {
                            Task { await adb.uninstallSelected(Array(adb.selectedPackages)) }
                        }
                    }
                }
            }

            if !adb.recentFrozen.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle")
                        .font(.system(size: 14))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .accessibilityHidden(true)
                    Text("最近冻结 \(adb.recentFrozen.count) 个")
                        .font(MDType.label)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    Spacer(minLength: 8)
                    miniButton("恢复…") { showRecentFrozen = true }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.md3ContainerLow))
            }

            if adb.packages.isEmpty {
                Text("没有读取到应用包")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.md3ContainerLow))
            } else {
                let list = visiblePackages
                // 应用可能几百个，LazyVStack 只构建可见行，别一次性全建
                LazyVStack(spacing: 0) {
                    if list.isEmpty {
                        Text("没有匹配的应用")
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(Array(list.enumerated()), id: \.offset) { index, package in
                        let frozen = adb.disabledPackages.contains(package)
                        VStack(spacing: 8) {
                            HStack(spacing: 8) {
                                if adb.batchMode {
                                    Image(systemName: adb.selectedPackages.contains(package)
                                          ? "checkmark.circle.fill" : "circle")
                                        .font(.system(size: 15))
                                        .foregroundStyle(adb.selectedPackages.contains(package)
                                                         ? Color.md3Primary : Color.md3Outline)
                                }
                                Text(package)
                                    .font(.system(size: 12, design: .monospaced))
                                    .lineLimit(1)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                if frozen {
                                    Text("已冻结")
                                        .font(MDType.labelSmall)
                                        .foregroundStyle(Color.md3OnTertiaryContainer)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Capsule().fill(Color.md3TertiaryContainer))
                                        .lineLimit(1)
                                }
                                if !adb.batchMode {
                                    miniButton(frozen ? "恢复" : "冻结") {
                                        if frozen {
                                            Task { await adb.restorePackages([package]) }
                                        } else {
                                            requestFreeze([package])
                                        }
                                    }
                                }
                                Button {
                                    Task { await adb.loadAppDetail(package) }
                                } label: {
                                    Image(systemName: "info.circle")
                                        .font(.system(size: 13))
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                        .frame(width: 32, height: 32)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityLabel("应用详情")
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if adb.batchMode {
                                    adb.toggleSelection(package)
                                } else {
                                    Task { await adb.loadAppDetail(package) }
                                }
                            }

                            if !adb.batchMode {
                                HStack(spacing: 10) {
                                    miniButton("停止") { Task { await adb.forceStop(package) } }
                                    miniButton("清除数据") { Task { await adb.clearData(package) } }
                                    miniButton(adb.exportingPackage == package ? "导出中…" : "导出 APK") {
                                        Task { await adb.exportApk(package) }
                                    }
                                    miniButton("卸载", destructive: true) { Task { await adb.uninstall(package) } }
                                    Spacer()
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 10)

                        if index < list.count - 1 { MDDivider() }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.md3ContainerLow))
            }
        }
    }

    private func miniButton(_ title: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(destructive ? Color.md3Error : Color.md3OnSurface)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.md3ContainerHigh))
        }
        .buttonStyle(.plain)
    }


    // MARK: 文件管理

    private var fileSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            MDPageHeader("文件") {
                MDIconAction("square.and.arrow.up", "上传文件") { adb.requestPicker(.uploadFile) }
                MDIconAction("folder.badge.plus", "传文件夹") { adb.requestPicker(.uploadFolder) }
                MDIconAction("folder.badge.plus", "新建目录") { adb.showNewDir = true }
                if adb.currentPath != "/" && adb.currentPath != "/sdcard" {
                    MDIconAction("arrow.up.left", "上级目录") {
                        Task { await adb.browse(path: adb.parentDir(adb.currentPath)) }
                    }
                }
            }

            HStack(spacing: 8) {
                Text(adb.currentPath)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(1)
                    .truncationMode(.head)
                Spacer(minLength: 8)
                Button {
                    adb.loadLocalFiles()
                    adb.showLocalFiles = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "internaldrive")
                            .font(.system(size: 10, weight: .medium))
                        Text("本机")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(Color.md3ContainerHigh))
                }
                .buttonStyle(PressScaleStyle())
            }
            .padding(.leading, 4)

            if let name = adb.downloadingName {
                HStack(spacing: 10) {
                    ProgressView(value: adb.downloadPercent)
                        .tint(Color.md3Primary)
                        .frame(maxWidth: .infinity)
                    Text(verbatim: "\(name) \(Int(adb.downloadPercent * 100))%")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                    Button {
                        adb.cancelDownload()
                    } label: {
                        Text("取消")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.md3Error)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.md3ContainerHigh))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 4)
            }

            HStack(spacing: 8) {
                MDSearchField(text: $adb.fileQuery, placeholder: "搜索文件")
                Button { showSortMenu = true } label: {
                    HStack(spacing: 3) {
                        Text(adb.fileSort.rawValue)
                        Image(systemName: "chevron.down").font(.system(size: 9))
                    }
                    .font(MDType.label)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .padding(.horizontal, 12)
                    .frame(height: 48)
                    .background(RoundedRectangle(cornerRadius: 24, style: .continuous)
                        .fill(Color.md3ContainerHigh))
                }
                .buttonStyle(PressScaleStyle())
            }

            if adb.files.isEmpty {
                Text("目录为空或没有访问权限")
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.md3ContainerLow))
            } else {
                let list = adb.filteredFiles()
                // 目录里文件可能上千，LazyVStack 只构建可见行
                LazyVStack(spacing: 0) {
                    if list.isEmpty {
                        Text("没有匹配的文件")
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    ForEach(list) { entry in
                        HStack(spacing: 8) {
                            Button {
                                if entry.isDirectory {
                                    Task { await adb.browse(path: entry.fullPath) }
                                } else {
                                    // 走 startPreview：它会登记 previewTask，顶部「取消」才真的能取消。
                                    // 之前直接 Task { await adb.preview(entry) }，previewTask 永远是 nil，取消按钮点了没反应
                                    adb.startPreview(entry)
                                }
                            } label: {
                                HStack(spacing: 10) {
                                    fileIcon(entry)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.name)
                                            .font(.system(size: 13))
                                            .lineLimit(1)
                                        if !entry.isDirectory {
                                            Text(FileFormat.date(entry.modificationDate))
                                                .font(.system(size: 10, design: .monospaced))
                                                .foregroundStyle(Color.md3Outline)
                                        }
                                    }
                                    Spacer()
                                    if !entry.isDirectory {
                                        if adb.previewBusyName == entry.name {
                                            ProgressView()
                                                .controlSize(.mini)
                                                .tint(Color.md3Primary)
                                        } else {
                                            Text(FileFormat.size(entry.size))
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                        }
                                    }
                                }
                                .padding(.leading, 14)
                                .padding(.vertical, 8)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            if !entry.isDirectory {
                                Button {
                                    adb.startDownload(entry)
                                } label: {
                                    Group {
                                        if adb.downloadingName == entry.name {
                                            Text(verbatim: "\(Int(adb.downloadPercent * 100))%")
                                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                                .foregroundStyle(Color.md3Primary)
                                        } else {
                                            Image(systemName: "arrow.down.to.line")
                                                .font(.system(size: 13, weight: .medium))
                                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                        }
                                    }
                                    .frame(width: 34, height: 36)
                                }
                                .buttonStyle(PressScaleStyle())
                                .disabled(adb.downloadingName != nil || adb.previewBusyName != nil)
                            }

                            Button {
                                fileMenuTarget = entry
                                showFileMenu = true
                            } label: {
                                Image(systemName: "ellipsis")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                    .frame(width: 36, height: 36)
                                    .padding(.trailing, 8)
                            }
                            .buttonStyle(PressScaleStyle())
                        }
                        .task {
                            if !entry.isDirectory {
                                await adb.loadThumbnail(entry)
                            }
                        }
                    }
                }
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.md3ContainerLow))
            }
        }
    }

    @ViewBuilder
    private func fileIcon(_ entry: FileEntry) -> some View {
        if entry.isDirectory {
            Image(systemName: "folder")
                .font(.system(size: 14))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 26)
        } else if let thumb = adb.thumbnails[entry.fullPath] {
            if thumb.size.width > 0 {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
            } else {
                MDIndeterminateBar()
                    .frame(width: 22)
            }
        } else {
            Image(systemName: "doc.text")
                .font(.system(size: 14))
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 26)
        }
    }




    // MARK: 日志

    private var logcatSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            MDPageHeader("日志") {
                MDTextAction(adb.logcatOn ? "停止" : "开始",
                             tint: adb.logcatOn ? Color.md3Error : Color.md3Primary) {
                    Task { await adb.toggleLogcat() }
                }
            }

            HStack(spacing: 8) {
                MDChip(title: "清空", selected: false) { adb.clearLogcat() }
                MDChip(title: "导出过滤", selected: false) { adb.exportLogcat() }
                MDChip(title: "导出全部", selected: false) { adb.exportAllLogcat() }
                if let url = adb.logcatExportURL {
                    ShareLink(item: url) {
                        Text("分享").font(MDType.label)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.md3ContainerHigh))
                    }
                }
                Spacer(minLength: 0)
            }

            HStack(spacing: 6) {
                ForEach(["全部", "V", "I", "W", "E"], id: \.self) { level in
                    MDChip(title: level, selected: adb.logcatLevel == level) {
                        adb.logcatLevel = level
                    }
                }
                Spacer(minLength: 0)
            }

            MDSearchField(text: $adb.logcatQuery, placeholder: "按 tag 或关键字过滤", mono: true)

            let lines = adb.filteredLogcat
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if lines.isEmpty {
                            Text(adb.logcatOn ? "等待日志输出…" : "开启后实时显示 logcat")
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Color.md3Outline)
                        }
                        ForEach(lines) { line in
                            Text(line.text)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(logcatColor(line.level))
                                .textSelection(.enabled)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                }
                // 手指往下拖是在往回翻旧日志：暂停跟随，别把用户看的行顶走
                .simultaneousGesture(DragGesture(minimumDistance: 4).onChanged { value in
                    if value.translation.height > 4 { logcatFollow = false }
                })
                .onAppear { scrollLogcat(proxy, to: lines) }
                .onChange(of: lines.last?.id) { _, _ in
                    scrollLogcat(proxy, to: lines)
                }
                .overlay(alignment: .bottomTrailing) {
                    if !logcatFollow {
                        MDChip(title: "回到最新", selected: false) {
                            logcatFollow = true
                            scrollLogcat(proxy, to: lines)
                        }
                        .padding(8)
                    }
                }
            }
            .frame(height: 150)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.md3ContainerLow))
        }
    }

    private func scrollLogcat(_ proxy: ScrollViewProxy, to lines: [LogcatLine]) {
        guard logcatFollow, let last = lines.last else { return }
        proxy.scrollTo(last.id, anchor: .bottom)
    }

    private func logcatColor(_ level: Character?) -> Color {
        guard let level else { return Color.md3OnSurfaceVariant }
        switch level {
        case "E", "F", "A": return Color.md3Error
        case "W": return Color.md3(light: 0x8A5100, dark: 0xFFB95C)
        case "D", "V": return Color.md3Outline
        default: return Color.md3OnSurfaceVariant
        }
    }

    // MARK: 遥控键

    private var keypad: some View {
        VStack(alignment: .leading, spacing: 12) {
            MDPageHeader("遥控") { EmptyView() }

            VStack(spacing: 8) {
                keyRow([("chevron.up", 19)])
                keyRow([("chevron.left", 21), ("circle.circle.fill", 23), ("chevron.right", 22)])
                keyRow([("chevron.down", 20)])
                keyRow([("house", 3), ("arrow.uturn.backward", 4), ("minus.circle", 25), ("plus.circle", 24)])
            }
            .padding(.vertical, 14)
            .frame(maxWidth: .infinity)
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.md3ContainerLow))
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
                        .foregroundStyle(Color.md3OnSurface)
                        .frame(width: 46, height: 44)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.md3ContainerHigh))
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
            MDPageHeader("终端") {
                MDTextAction("清空") { adb.clearConsole() }
            }

            let canRun = !shellText.trimmingCharacters(in: .whitespaces).isEmpty

            HStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text("$")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Color.md3Primary)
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
                    .fill(Color.md3ContainerHigh))

                MDButton(title: "执行", style: .filled) {
                    submitShell()
                }
                .disabled(!canRun)
                .opacity(canRun ? 1 : 0.38)
            }

            Text("常用命令")
                .font(MDType.labelSmall)
                .tracking(0.6)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .padding(.top, 2)

            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 3), spacing: 7) {
                ForEach(AdbModel.quickCommands, id: \.command) { item in
                    Button {
                        Task { await adb.run(item.command) }
                    } label: {
                        Text(item.label)
                            .font(MDType.label)
                            .foregroundStyle(Color.md3OnSecondaryContainer)
                            .lineLimit(1)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.md3SecondaryContainer))
                    }
                    .buttonStyle(.plain)
                }
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if adb.lines.isEmpty {
                        Text("连接后可以执行 shell 命令")
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.md3Outline)
                    }
                    ForEach(adb.lines) { line in
                        Text(line.text)
                            .font(.system(size: 12, design: .monospaced))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .frame(height: 140)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.md3ContainerLow))
        }
    }

    // MARK: 配对表单

    private var pairingSheet: some View {
        VStack(spacing: 0) {
            HStack {
                Text("配对设备")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Color.md3OnSurface)
                Spacer()
                MDIconAction("xmark", "关闭") { adb.showPairing = false }
            }
            .padding(.horizontal, 16)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 20) {
                    MDSection(footer: "手机：开发者选项 › 无线调试 › 使用二维码配对设备，扫这个码。") {
                        Button {
                            // 二维码 sheet 与配对 sheet 平级，都挂在 AdbView 根上。
                            // 注意不能在同一帧里"关配对 + 开二维码"：UIKit 正在 dismiss 时收到
                            // present 请求会直接吞掉，表现就是点一下配对页闪一下又回来。
                            // 先关，等 dismiss 动画走完再弹。
                            adb.showPairing = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
                                showQRPairing = true
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "qrcode")
                                    .font(.system(size: 16))
                                    .foregroundStyle(Color.md3Primary)
                                    .frame(width: 24)
                                Text("二维码配对")
                                    .font(MDType.body)
                                    .foregroundStyle(Color.md3OnSurface)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(PressScaleStyle())
                    }

                    let candidates = adb.discovered.filter { $0.pairingPort != nil }
                    if !candidates.isEmpty {
                        MDSection("广播里发现") {
                            ForEach(Array(candidates.enumerated()), id: \.element.id) { index, device in
                                if index > 0 { MDDivider() }
                                Button {
                                    pairHost = device.host
                                    pairPort = String(device.pairingPort ?? 0)
                                } label: {
                                    HStack(spacing: 12) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(device.name)
                                                .font(MDType.body)
                                                .foregroundStyle(Color.md3OnSurface)
                                            Text(verbatim: device.pairingPort.map { "\(device.host):\($0)" } ?? device.host)
                                                .font(.system(size: 11, design: .monospaced))
                                                .foregroundStyle(Color.md3OnSurfaceVariant)
                                        }
                                        Spacer(minLength: 8)
                                        if pairHost == device.host,
                                           pairPort == String(device.pairingPort ?? 0) {
                                            Image(systemName: "checkmark")
                                                .font(.system(size: 13, weight: .semibold))
                                                .foregroundStyle(Color.md3Primary)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(PressScaleStyle())
                            }
                        }
                    }

                    MDSection("手动配对", footer: "电视上打开无线调试后会显示配对端口和 6 位配对码。") {
                        mdField("设备 IP", text: $pairHost, keyboard: .numbersAndPunctuation)
                        MDDivider()
                        mdField("配对端口", text: $pairPort, keyboard: .numberPad)
                        MDDivider()
                        mdField("配对码", text: $pairCode, keyboard: .numberPad)
                    }

                    MDButton(title: adb.busy ? "配对中…" : "开始配对",
                             symbol: "link",
                             style: .filled) {
                        guard let port = UInt16(pairPort), port > 0 else {
                            adb.append("配对端口填错了：应该是电视上显示的 5 位数字")
                            return
                        }
                        Task { await adb.pair(host: pairHost, port: port, code: pairCode) }
                    }
                    .disabled(adb.busy || pairHost.isEmpty || pairCode.isEmpty || UInt16(pairPort) == nil)

                    if let notice = adb.pairingNotice {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: notice.hasPrefix("已配对")
                                  ? "checkmark.circle.fill" : "exclamationmark.circle")
                                .font(.system(size: 14))
                                .foregroundStyle(notice.hasPrefix("已配对") ? Color.md3Primary : Color.md3Error)
                            Text(notice)
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurface)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(notice.hasPrefix("已配对")
                                      ? Color.md3PrimaryContainer : Color.md3Error.opacity(0.08))
                        }
                    }

                    AdbHistoryList(adb: adb, autoReconnect: $adb.autoReconnect) { record in
                        adb.showPairing = false
                        var host = record.host
                        var port = record.port
                        if let live = adb.discovered.first(where: { $0.host == record.host }) {
                            port = live.port
                        } else if let mdns = record.mdnsName, !mdns.isEmpty,
                                  let live = adb.discovered.first(where: { $0.name == mdns }) {
                            host = live.host
                            port = live.port
                        } else if let serial = record.serial, !serial.isEmpty,
                                  let live = adb.discovered.first(where: { $0.name == serial }) {
                            host = live.host
                            port = live.port
                        }
                        Task { await adb.connect(host: host, port: port) }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 28)
            }
        }
        .background(AppBackground())
        .presentationDetents([.large])
    }

    private func mdField(_ label: String, text: Binding<String>,
                         keyboard: UIKeyboardType = .default) -> some View {
        HStack(spacing: 10) {
            Text(label)
                .font(MDType.body)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .frame(width: 96, alignment: .leading)
            TextField("", text: text)
                .font(MDType.body)
                .foregroundStyle(Color.md3OnSurface)
                .keyboardType(keyboard)
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }
}

// MARK: - 通用提示

/// 带标题的一次性提示，替代原来标题写死「相册」的共用弹窗
struct AppNotice: Identifiable {
    let id = UUID()
    var title: String
    var message: String
}

// MARK: - 分页定义

enum AdbPage: String, CaseIterable, Identifiable {
    case info, apps, files, logs, remote, terminal

    var id: String { rawValue }

    var title: String {
        switch self {
        case .info: return "信息"
        case .apps: return "应用"
        case .files: return "文件"
        case .logs: return "日志"
        case .remote: return "遥控"
        case .terminal: return "终端"
        }
    }

    var symbol: String {
        switch self {
        case .info: return "info.circle"
        case .apps: return "square.grid.2x2"
        case .files: return "folder"
        case .logs: return "doc.text"
        case .remote: return "circle.grid.cross"
        case .terminal: return "chevron.left.forwardslash.chevron.right"
        }
    }
}


/// 系统分享面板包装：下载完成后让用户决定文件去向
struct ActivityShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
