import ADBKit
import Foundation
import Network

@MainActor
final class ConnectionStore: ObservableObject {
    static let historyKey = "adb.pair.history"

    unowned let model: AdbModel

    @Published var discovered: [DiscoveredDevice] = []
    @Published var connectedHost: String?
    @Published var connectedPort: UInt16 = 5555
    @Published var info: [String: String] = [:]
    @Published var lastError: String?
    /// 设备 TLS 证书与已记录指纹不一致的设备地址；非空时界面给出「清除旧配对并重新配对」入口。
    @Published var identityMismatchHost: String?
    /// 自动发现不可用时的灰字提示，不跟连接错误抢红字
    @Published var discoveryNotice: String?
    @Published var history: [PairRecord] = []
    /// 本网段 5555 端口自己扫出来的 ADB 候选（与 DLNA 无关）
    @Published var probedHosts: [String] = []
    /// 5555 扫描这一轮是否已经跑完（用来区分"还在扫"和"扫完没找到"）
    @Published var portScanDone = false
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
    var autoConnectTried = false
    var autoConnectLastAttempt: Date?
    var autoConnectSuppressed = false
    var client: ADBClient?
    var portScanTask: Task<Void, Never>?
    var lastPortScanAt: Date?

    private var portScanGeneration = GenerationCounter()
    private var discovery: ADBDeviceDiscovery?
    private var discoveryTask: Task<Void, Never>?
    /// 发现失败后的延迟重建只留一个，连续失败时别排队堆一串
    private var discoveryRetryTask: Task<Void, Never>?
    /// 监听 Wi-Fi 切换：旧网段的 mDNS 结果和 5555 扫描结果必须清掉
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.ydero3452.adbtoolkit.network")
    private var lastNetworkKey: String?
    private var heartbeatTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var discoveryRetries = 0
    /// 在途连接单独挡一层：disconnect 会把 busy 清掉，光靠 busy 挡不住
    /// scheduleReconnect / tryAutoConnect 各建一个 ADBClient
    private var connecting = false
    /// 连接代号。disconnect 或新连接会 +1，旧尝试回来时据此丢弃结果
    private var connectGeneration = GenerationCounter()

    private var busy: Bool {
        get { model.busy }
        set { model.busy = newValue }
    }
    private var notice: AppNotice? {
        get { model.notice }
        set { model.notice = newValue }
    }
    private func append(_ text: String) { model.append(text) }

    init(model: AdbModel) {
        self.model = model
    }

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
            // 取消时直接退出，睡醒后还会再查 Task.isCancelled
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
        let generation = connectGeneration.next()
        defer {
            // 断开或新连接已经接管时，别把它们的 busy/connecting 清掉
            if connectGeneration.isCurrent(generation) {
                busy = false
                connecting = false
            }
        }
        lastError = nil
        identityMismatchHost = nil
        // 换设备前先把旧的日志流停掉，否则重连后续还会往同一个列表里灌旧数据
        model.logcatStore.stopLogcat()
        append("正在连接 \(host):\(port) …")

        do {
            let candidate = try ADBClient()
            try await candidate.connect(host: host, port: port)
            // 握手期间用户断开或又发起了新连接：这个结果作废，并且必须自己关掉
            guard connectGeneration.isCurrent(generation) else {
                await candidate.disconnect()
                return
            }
            if let fingerprint = candidate.firstUseServerCertificateFingerprint {
                let short = String(fingerprint.prefix(16))
                append("首次连接：已记录设备证书指纹 \(short)…")
                notice = AppNotice(
                    title: "首次连接",
                    message: "这台设备还没有配对记录，已按 TOFU 记录证书指纹 \(short)…。"
                        + "如果你不认识它，请立即断开，并在「关于 › 清除配对数据」后重新配对。"
                )
            }
            let previous = client
            client = candidate
            if let previous { await previous.disconnect() }
            guard connectGeneration.isCurrent(generation) else { return }
            connectedHost = host
            connectedPort = port
            autoConnectSuppressed = false
            reconnectTask?.cancel()
            reconnectTask = nil
            model.screenshot = nil
            info = [:]
            model.fileStore.resetForNewDevice()
            model.appStore.resetForNewDevice()
            model.statusRows = []
            model.processes = []
            // 换设备后性能卡还挂着上一台的数据；清掉让 .task(id:) 重新拉
            model.perf = [:]
            model.logcatStore.logcatExportURL = nil
            await loadInfo()
            await model.appStore.loadPackages()
            await model.fileStore.browse(path: "/sdcard")
            await model.refreshScreenGeometry()
            await model.refreshStatus()
            // 加载期间被断开：别再把“已连接”和历史记录补回去
            guard connectGeneration.isCurrent(generation) else { return }
            recordHistory(host: host, port: port, name: info["型号"] ?? host,
                          serial: info["序列号"],
                          mdnsName: discovered.first(where: { $0.host == host })?.name)
            append("已连接 \(info["型号"] ?? host)")
            startHeartbeat()
        } catch {
            // 断开导致的取消不值得再报一次“连接失败”
            guard connectGeneration.isCurrent(generation) else { return }
            if let adbError = error as? ADBError, case .serverCertificateMismatch = adbError {
                // 真身份变化：停掉自动重连，避免发现/心跳/退避循环反复撞同一张不匹配证书
                identityMismatchHost = host
                autoConnectSuppressed = true
                reconnectTask?.cancel()
                reconnectTask = nil
                let reason = "设备身份变化，请重新配对"
                lastError = reason
                append(reason)
                notice = AppNotice(
                    title: "设备身份变化",
                    message: "这台设备（\(host)）的 TLS 证书与上次记录的指纹不一致。"
                        + "可能是设备重置或换了一台设备；如果不是你本人操作，请先断开并检查局域网。"
                        + "已停止自动重连。",
                    primaryActionTitle: "清除旧配对并重新配对",
                    primaryAction: { [weak self] in
                        self?.beginRepairAfterIdentityChange(host: host)
                    }
                )
                return
            }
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
                // 取消即结束循环，睡眠失败没有需要展示给用户的错误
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
                // 取消即退出重连循环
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
        var failures: [String] = []
        do {
            fresh["型号"] = try await client.getDeviceProperty("ro.product.model")
        } catch {
            failures.append("型号(\(error.localizedDescription))")
        }
        do {
            fresh["系统"] = "Android \(try await client.getAndroidVersion())"
        } catch {
            failures.append("系统(\(error.localizedDescription))")
        }
        do {
            fresh["序列号"] = try await client.getDeviceSerial()
        } catch {
            failures.append("序列号(\(error.localizedDescription))")
        }
        do {
            let battery = try await client.getBatteryLevel()
            fresh["电量"] = battery.replacingOccurrences(of: "level:", with: "")
                .trimmingCharacters(in: .whitespaces)
        } catch {
            failures.append("电量(\(error.localizedDescription))")
        }
        guard self.client === client else { return }
        info = fresh
        if !failures.isEmpty {
            let message = "部分设备信息读取失败：\(failures.joined(separator: "；"))"
            append(message)
            notice = AppNotice(title: "设备信息", message: message)
        }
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
            // 配对端口是临时证书，不能当设备身份；清掉旧指纹，让首次连接调试端口时重新 TOFU。
            do {
                try Self.clearPairedDevicePin(host: host)
            } catch {
                let msg = "设备已配对，但清除旧设备证书指纹失败：\(error.localizedDescription)"
                append(msg)
                pairingNotice = msg
                busy = false
                return
            }
            identityMismatchHost = nil
            autoConnectSuppressed = false
            autoConnectTried = false
            autoConnectLastAttempt = nil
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


    // MARK: - 断开

    // MARK: - 断开

    func disconnect(userInitiated: Bool = false) {
        if userInitiated { autoConnectSuppressed = true }
        // 在途连接作废：等它回来时代号已经对不上，会自己关掉候选 client
        connectGeneration.invalidate()
        connecting = false
        reconnectTask?.cancel()
        reconnectTask = nil
        heartbeatTask?.cancel()
        heartbeatTask = nil
        model.logcatStore.stopLogcat()
        // 录制中直接断开时任务还挂着，界面会永远停在“停止录制”
        if model.recording { model.stopRecording() }
        model.recordTask?.cancel()
        model.recordTask = nil
        model.recording = false
        model.appStore.cancelInstall()
        // 传输任务挂在旧 client 上，不断掉的话横幅会一直停在某个百分比
        model.transferStore.resetForDisconnect()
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
        model.appStore.resetForNewDevice()
        model.screenshot = nil
        model.perf = [:]
        model.processes = []
        model.fileStore.resetForDisconnect()
        model.statusRows = []
        model.logcatStore.logcatLines.removeAll()
        append("已断开")
    }

    // MARK: 配对历史 / 自动重连

    /// 链路本地 IPv6（fe80::）和带 % 接口后缀的地址在 iOS 的 ADB 通道上连不通，
    /// 169.254 是 IPv4 自动私有地址，同样不落地。这些既不进发现列表也不进历史。
    func loadHistory() {
        // 历史记录损坏时当作空列表，下一次连接会重新写入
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
        // 历史写回失败时仍用清理后的内存列表，不阻塞界面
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
        // 历史持久化失败不打断本次连接；下次连接会再尝试写入
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }

    func forgetHistory(_ record: PairRecord) {
        history.removeAll { $0.id == record.id }
        // 删除历史记录后写回失败不影响当前会话，后果只是重启后记录可能还在
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: Self.historyKey)
        }
    }

    /// 把主通道已在设备上授权的 ADB 身份复用给 scrcpy-mobile。
    /// 密钥本体始终在 Keychain，这里只在镜像启动期间导出一份临时 PEM 给 adb-mobile。
    func prepareMirrorIdentity() throws {
        let crypto = try ADBCrypto()
        let privateKey = try crypto.exportPrivateKeyPEM()
        let publicKey = try crypto.adbPublicKey()
        guard let documents = FileManager.default.urls(for: .documentDirectory,
                                                       in: .userDomainMask).first else {
            throw ADBError.cryptoError("找不到 Documents 目录，无法准备镜像密钥")
        }
        let fm = FileManager.default
        let directory = documents.appendingPathComponent(".android", isDirectory: true)
        let privateURL = directory.appendingPathComponent("adbkey")
        let publicURL = directory.appendingPathComponent("adbkey.pub")

        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)

            // scrcpy-mobile 的 adb-mobile 只认 Documents/.android/adbkey，路径改不了。
            // 能做的保护全部落实并回读确认：不进备份、目录 0700、私钥 0600 + complete 数据保护。
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
            try Self.excludeFromBackup(directory)

            try privateKey.write(to: privateURL, options: [.atomic, .completeFileProtection])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateURL.path)
            try Self.excludeFromBackup(privateURL)
            try Self.verifyPermissions(0o600, at: privateURL)

            try publicKey.write(to: publicURL, options: [.atomic, .completeFileProtection])
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: publicURL.path)
            try Self.excludeFromBackup(publicURL)
            try Self.verifyPermissions(0o600, at: publicURL)
        } catch {
            removeMirrorIdentityFiles()
            throw error
        }
    }

    private static func excludeFromBackup(_ url: URL) throws {
        var target = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        let check = try target.resourceValues(forKeys: [.isExcludedFromBackupKey])
        guard check.isExcludedFromBackup == true else {
            throw ADBError.cryptoError("无法把镜像密钥标记为不参与备份：\(url.lastPathComponent)")
        }
    }

    private static func verifyPermissions(_ expected: Int, at url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let number = attributes[.posixPermissions] as? NSNumber,
              number.intValue & 0o777 == expected else {
            throw ADBError.cryptoError("无法把镜像密钥权限设为 \(String(expected, radix: 8))：\(url.lastPathComponent)")
        }
    }

    /// 镜像停止后立刻删掉 Documents 里的私钥副本；密钥本体在 Keychain，下次镜像会重新导出。
    func removeMirrorIdentityFiles() {
        guard let documents = FileManager.default.urls(for: .documentDirectory,
                                                       in: .userDomainMask).first else { return }
        let directory = documents.appendingPathComponent(".android", isDirectory: true)
        // 内部清理：删除失败不影响后续启动，下一次 init/停止还会重试；
        // 密钥本体在 Keychain，残留副本仍受 0600 + complete 数据保护。
        for name in ["adbkey", "adbkey.pub"] {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        if let items = try? FileManager.default.contentsOfDirectory(atPath: directory.path), items.isEmpty {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    /// 配对成功后清除该 host 的旧 TLS 证书指纹。
    /// 配对端口证书是临时证书，设备身份由首次连接调试端口时 TOFU 记录。
    nonisolated static func clearPairedDevicePin(host: String) throws {
        try ADBServerIdentityStore.delete(for: host)
    }

    /// 清除某台设备因身份变化留下的旧指纹，并恢复自动重连资格。
    @discardableResult
    func clearStaleServerPin(host rawHost: String) -> Bool {
        let host = Self.normalizedHost(rawHost)
        do {
            try Self.clearPairedDevicePin(host: host)
        } catch {
            let msg = "清除旧设备证书指纹失败：\(error.localizedDescription)"
            append(msg)
            notice = AppNotice(title: "清除失败", message: msg)
            return false
        }
        if let mismatch = identityMismatchHost,
           Self.normalizedHost(mismatch) == host {
            identityMismatchHost = nil
        }
        autoConnectTried = false
        autoConnectLastAttempt = nil
        append("已清除 \(host) 的旧设备证书指纹")
        return true
    }

    /// 身份变化弹窗里的一键入口：清掉旧指纹，打开配对面板让用户重新配对。
    func beginRepairAfterIdentityChange(host rawHost: String) {
        let host = Self.normalizedHost(rawHost)
        guard clearStaleServerPin(host: host) else { return }
        append("请在手机上重新配对 \(host)")
        model.showPairing = true
    }

    /// 清除本机 ADB 身份、镜像通道密钥和配对历史。
    /// 安卓端保存的"已配对设备"只能到设备上取消，App 无法远程撤销。
    func clearPairingData() throws {
        if connectedHost != nil { disconnect() }
        model.appStore.cancelInstall()

        // 清理要尽量做完：任何一步失败都不该阻断后续步骤。原来第一步
        // `try ADBCrypto.deleteStoredIdentity()` 抛错就直接 return，Keychain 身份没了、
        // 磁盘私钥和历史却留下，状态不一致。改为逐步收集错误，最后统一上报。
        var failures: [String] = []
        do {
            try ADBCrypto.deleteStoredIdentity()
        } catch {
            failures.append("ADB 身份(\(error.localizedDescription))")
        }
        do {
            try ADBServerIdentityStore.deleteAll()
        } catch {
            failures.append("设备证书指纹(\(error.localizedDescription))")
        }

        history.removeAll()
        identityMismatchHost = nil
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
        append("已清除本机配对密钥、设备证书指纹和历史")
    }

    /// 设备发现是异步的，连上次那台要等广播/扫描有结果。
    /// 首页和控制台共用同一套重试节奏，别各写一份 sleep 循环。
    func autoConnectAfterDiscovery(attempts: Int = 1, delay: TimeInterval = 2.5) async {
        guard connectedHost == nil else { return }
        for _ in 0..<attempts {
            // 取消即退出重试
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
        guard !model.showPairing, !model.showRecordOptions, !model.showInstallOptions,
              model.qrPairingOpen?() != true, model.pickerIntent == nil else { return }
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
        let generation = portScanGeneration.next()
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
                guard self.portScanGeneration.isCurrent(generation) else { return }
                if await PortProbe.canConnect(host: "127.0.0.1", port: port, timeout: 0.4) {
                    guard self.portScanGeneration.isCurrent(generation) else { return }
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
                    guard self.portScanGeneration.isCurrent(generation) else {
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
            guard self.portScanGeneration.isCurrent(generation) else { return }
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
        portScanGeneration.invalidate()
        portScanTask?.cancel()
        portScanTask = nil
        portScanDone = true
    }
}
