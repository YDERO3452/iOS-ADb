import ADBKit
import Foundation
import Combine
import Network
import UIKit
import PhotosUI
import SwiftUI

@MainActor
final class CastModel: ObservableObject {

    @Published var devices: [CastDevice] = []
    @Published var isScanning = false
    @Published var scanProgress: Double = 0
    @Published var selectedDevice: CastDevice?

    /// 同投的其它设备（不含主设备）
    @Published var extraTargetIDs: Set<String> = []
    /// 本次投屏实际推成功的其它设备数量，用于控制页显示
    @Published var castedExtraCount = 0
    /// 每台目标设备这一轮的投送状态，界面上直接标出来
    @Published var targetStatus: [String: TargetState] = [:]
    var castingExtraIDs: Set<String> = []
    private var oldPrimaryID: String?
    @Published var nowPlaying: MediaItem?
    @Published var transport: TransportState = .stopped
    @Published var elapsed: Double = 0
    @Published var duration: Double = 0
    @Published var isBusy = false
    @Published var volume: Int = 0
    /// 用户刚调完音量时给轮询留一段静默期，否则 1.2 秒后的旧值会把滑块弹回去
    private var volumeHoldUntil = Date.distantPast
    /// 音量滑杆按下期间暂停接受轮询值，松手后再统一下发
    private var isAdjustingVolume = false
    @Published var isSeeking = false
    @Published var toast: String?
    @Published var didScanOnce = false
    @Published var report: DiscoveryReport?
    /// 「停止其他设备」这一轮的可复制诊断记录：描述地址、控制地址、实例状态、URI、Stop 响应
    @Published var stopOthersLog = ""
    @Published var scanStage = ""
    @Published var permissionDenied = false
    /// 列表为空时常驻显示的原因说明（比一闪而过的 toast 有用）
    @Published var emptyHint: String?
    /// 当前这条内容的补充说明（换了容器、HLS 播放列表等），控制页上常驻显示
    @Published var mediaNote: String?
    /// 正在把视频换成 mp4 容器
    @Published var isPreparing = false
    @Published var prepareFraction: Double = 0

    let server = MediaHTTPServer()
    private var pollTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    /// 扫描代号：stopScan 后旧任务收尾时不能把新任务的指针/状态一起清掉
    private var scanGeneration = GenerationCounter()
    private var pendingScan = false
    private var cancelFlag: CancelFlag?
    var slideshowTask: Task<Void, Never>?
    var sleepTask: Task<Void, Never>?
    var currentMediaURL: URL?
    /// 本机正在对外提供的文件路径（可能是换过容器的新文件），临时文件清理时不能删
    var servedFilePath: String?
    /// 真正在播的那台设备的 id，用于停止/打断时避开它
    var nowPlayingDeviceID: String?
    /// 投屏动作代号：stopCasting 会 +1，在途的 play / 换主设备回来时不再写状态
    private var playbackGeneration = GenerationCounter()

    // MARK: - 队列 / 循环 / 定时
    @Published var queue: [MediaItem] = []
    @Published var queueIndex: Int?
    @Published var repeatMode: RepeatMode = .all
    @Published var sleepTimerMinutes: Int?

    var seenLocations: Set<String> = []
    /// 每台设备最后一次被确认的时间，用来剪掉早就关机的残留条目
    private var deviceSeenAt: [String: Date] = [:]
    /// 本轮扫描命中数，用来判断"这轮一个都没找到"该不该把旧条目清掉
    private var hitsThisScan = 0
    /// 本轮扫到、但解析不出投屏服务的 UPnP 主机数（路由器、NAS 之类），用来解释"为什么列表是空的"
    private var barrenHits = 0
    /// 本轮是被用户手动取消的（取消后不能因为"零命中"就清空列表）
    private var scanCancelled = false
    /// 当前网络指纹（接口 + /24 网段），换 Wi-Fi 就变
    private var lastNetworkKey: String?
    private var pathMonitor: NWPathMonitor?
    private let pathQueue = DispatchQueue(label: "com.ydero3452.adbtoolkit.path")

    /// @unchecked Sendable：_cancelled 只在 NSLock 内读写，供后台发现/扫描任务轮询取消。
    private final class CancelFlag: @unchecked Sendable {
        private var _cancelled = false
        private let lock = NSLock()
        var cancelled: Bool {
            lock.lock(); defer { lock.unlock() }
            return _cancelled
        }
        func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
        func reset() { lock.lock(); _cancelled = false; lock.unlock() }
    }

    private struct CachedHit {
        var hit: SSDPHit
        var expiresAt: Date
    }

    /// 后台发现线程 → 主线程之间的命中缓冲，线程安全，不加锁直接 push/drain
    /// @unchecked Sendable：items/closed 由 NSLock 保护，后台发现线程与主线程交换命中。
    final class HitBox: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [SSDPHit] = []
        private var closed = false

        var isClosed: Bool {
            lock.lock(); defer { lock.unlock() }
            return closed
        }

        func push(_ hits: [SSDPHit]) {
            lock.lock()
            items.append(contentsOf: hits)
            lock.unlock()
        }

        func drain() -> [SSDPHit] {
            lock.lock()
            let batch = items
            items.removeAll()
            lock.unlock()
            return batch
        }

        func close() {
            lock.lock()
            closed = true
            lock.unlock()
        }
    }
    private var hitCache: [String: CachedHit] = [:]

    var isCasting: Bool { nowPlaying != nil }

    var subtitle: String {
        if isScanning { return scanStage.isEmpty ? "正在搜索同一 Wi-Fi 下的设备" : scanStage }
        if devices.isEmpty {
            if permissionDenied { return "本地网络权限被拒绝，需要在设置里打开" }
            return didScanOnce ? "没有发现可投屏的设备" : "同一 Wi-Fi 下的电视与盒子"
        }
        return "已发现 \(Set(devices.map(\.ip)).count) 台 DLNA 设备"
    }

    var readyDevices: [CastDevice] { devices.filter { $0.isReady } }

    // MARK: - 发现

    func scanIfNeeded() {
        startNetworkWatch()
        guard !didScanOnce else { return }
        scan()
    }

    // MARK: - 网络变化

    /// 换 Wi-Fi / 换网段时，旧设备必须立刻清掉，不能靠 8 分钟 TTL 慢慢烂在列表里。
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

    @MainActor
    private func applyNetworkKey(_ key: String?) {
        guard let previous = lastNetworkKey else {
            lastNetworkKey = key
            // 启动时没 Wi-Fi、后来才连上：补一次发现，不然界面一直停在空列表
            if key != nil {
                didScanOnce = false
                scan()
            }
            return
        }
        guard key != previous else { return }
        lastNetworkKey = key
        if key == nil {
            // Wi-Fi 关掉/切到蜂窝后，旧电视已经不可达；不能等 8 分钟 TTL 才消失
            stopScan()
            clearDeviceState()
            didScanOnce = false
            emptyHint = "Wi-Fi 已断开，旧设备已清空"
            show("Wi-Fi 已断开，已清空旧设备")
            return
        }
        dropAllDevices(reason: "换了网络，已清空旧设备")
    }

    /// 清掉全部设备与投屏状态（不动队列文件，用户排的内容还在）
    private func clearDeviceState() {
        pollTask?.cancel()
        pollTask = nil
        slideshowTask?.cancel()
        slideshowTask = nil
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimerMinutes = nil
        server.stop()
        servedFilePath = nil
        devices.removeAll()
        deviceSeenAt.removeAll()
        extraTargetIDs.removeAll()
        castingExtraIDs.removeAll()
        targetStatus.removeAll()
        selectedDevice = nil
        nowPlaying = nil
        nowPlayingDeviceID = nil
        currentMediaURL = nil
        transport = .stopped
        elapsed = 0
        duration = 0
        isBusy = false
        report = nil
        permissionDenied = false
        emptyHint = nil
        // 关键：不清 SSDP 缓存的话，换了网段后旧设备会从缓存里"复活"
        hitCache.removeAll()
        seenLocations.removeAll()
    }

    private func dropAllDevices(reason: String) {
        stopScan()
        clearDeviceState()
        didScanOnce = false
        hitsThisScan = 0
        show(reason)
        startScan()
    }

    /// 发起一轮发现。若上一轮还没收尾（它要等探活/socket 超时），只记一个待办，
    /// 等上一轮真正退出后再续跑，避免新任务被门槛挡掉、点了刷新却毫无反应。
    func scan() {
        if scanTask != nil {
            // 这是程序内部的重启，不是用户取消：标记一下，旧的一轮收尾时别把列表清空
            scanCancelled = true
            pendingScan = true
            cancelFlag?.cancel()
            scanTask?.cancel()
            scanStage = "正在结束上一轮搜索…"
            return
        }
        startScan()
    }

    private func startScan() {
        // 上一轮还在跑时不能直接叠加新代号：旧任务收尾会因为代号不匹配而不清理
        // isScanning，新任务又会因为 isScanning=true 立即返回，最终卡死。
        if isScanning {
            pendingScan = true
            return
        }
        // 监控没及时回调时，这里再兜一次网段比对（只清状态，不重入扫描）
        let key = Self.networkKey()
        if let previous = lastNetworkKey, let key, key != previous {
            clearDeviceState()
            lastNetworkKey = key
        } else if lastNetworkKey == nil {
            lastNetworkKey = key
        }
        hitsThisScan = 0
        barrenHits = 0
        emptyHint = nil
        scanCancelled = false
        let generation = scanGeneration.next()
        let flag = CancelFlag()
        cancelFlag = flag
        scanTask = Task { [weak self] in
            await self?.performScan(flag: flag, generation: generation)
        }
    }

    /// 手动停止当前扫描：取消后台任务并把 socket 轮询循环退出来。
    func stopScan() {
        scanCancelled = true
        pendingScan = false
        scanGeneration.invalidate()
        cancelFlag?.cancel()
        scanTask?.cancel()
        scanTask = nil
        cancelFlag = nil
        isScanning = false
        scanStage = ""
    }

    /// 回前台时如果没在扫描，做一轮软刷新（合并本地缓存）。
    func refreshForeground() {
        guard !isScanning, scanTask == nil else { return }
        scan()
    }

    private func performScan(flag: CancelFlag, generation: Int) async {
        if isScanning {
            // 被 cancel 的上一轮还没退干净，标个待办等它收尾时续跑
            pendingScan = true
            return
        }
        isScanning = true
        scanProgress = 0
        scanStage = "正在读取网络信息…"
        permissionDenied = false
        defer { finishScan(generation: generation) }

        let isCancelled: @Sendable () -> Bool = { flag.cancelled }

        // 命中先丢进线程安全的收集箱，主线程另起消费者边收边解析，设备一台一台上屏
        let box = HitBox()
        seenLocations.removeAll()
        let consumer = Task { @MainActor [weak self] in
            while true {
                if Task.isCancelled { return }
                guard let self else { return }
                let batch = box.drain()
                if !batch.isEmpty { await self.ingest(batch) }
                if box.isClosed {
                    let rest = box.drain()
                    if !rest.isEmpty { await self.ingest(rest) }
                    return
                }
                // 取消时退出消费循环；轮询间隔无错误语义
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }

        let result = await Discovery.run(
            progress: { [weak self] fraction, _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.scanProgress = min(max(fraction, 0.02), 0.95)
                }
            },
            stage: { [weak self] text in
                Task { @MainActor in
                    self?.scanStage = text
                }
            },
            onHits: { hits in box.push(hits) },
            isCancelled: isCancelled
        )

        box.close()
        await consumer.value

        guard !isCancelled() else { return }

        // 缓存合并只做 TTL 记账；真正上屏的在消费者里已经做过
        let probed = mergeCache(hits: result.hits, byebye: result.byebye)
        let cached = hitCache.values.map { $0.hit }
        var merged = cached
        var seen = Set(cached.map { $0.location.lowercased() })
        for hit in probed {
            if seen.insert(hit.location.lowercased()).inserted {
                merged.append(hit)
            }
        }
        await ingest(merged, countAsHit: false)
        guard !isCancelled() else { return }

        report = result.report
        permissionDenied = result.report.bonjourDenied
        scanProgress = 1.0

        if let selected = selectedDevice, !devices.contains(where: { $0.id == selected.id }) {
            selectedDevice = nil
        }
        if selectedDevice == nil {
            // 只自动选中真能投的；没有控制地址的主机不该被选上
            selectedDevice = devices.first { $0.isReady }
        }

        if devices.isEmpty {
            if permissionDenied {
                emptyHint = "本地网络权限被拒绝，请到设置里打开无线局域网权限"
            } else if barrenHits > 0 {
                emptyHint = "扫到 \(barrenHits) 个 UPnP 主机，但都不支持投屏（路由器、NAS 这类不算），确认电视已开机并连着同一个 Wi-Fi"
            } else if let report, report.aliveHosts == 0 {
                emptyHint = "同一网段没有主机响应，检查 Wi-Fi 与路由器是否开了 AP 隔离"
            } else {
                emptyHint = "没有找到可投屏设备，确认电视已开机并在同一 Wi-Fi"
            }
        } else {
            emptyHint = nil
        }
    }

    /// 一批新命中：去重后逐个解析，解析完一台就立刻插进列表
    private func ingest(_ hits: [SSDPHit], countAsHit: Bool = true) async {
        var fresh: [SSDPHit] = []
        for hit in hits where seenLocations.insert(hit.location.lowercased()).inserted {
            fresh.append(hit)
        }
        guard !fresh.isEmpty else { return }

        var produced = 0
        for await device in DeviceCatalog.stream(hits: fresh) {
            produced += 1
            mergeDevice(device, countAsHit: countAsHit)
            if scanStage.isEmpty || scanStage.hasPrefix("正在") {
                scanStage = "已发现 \(devices.count) 台…"
            }
        }
        // 这批命中一个投屏设备都没解析出来：多半是路由器/打印机之类的 UPnP 主机
        if produced == 0 { barrenHits += fresh.count }
    }

    private func mergeDevice(_ device: CastDevice, countAsHit: Bool = true) {
        // 拿不到 AVTransport 控制地址的主机（路由器、打印机、NAS 之类）不是投屏设备，不进列表
        guard device.isReady else { return }
        if let index = devices.firstIndex(where: { $0.id == device.id }) {
            if !devices[index].isReady && device.isReady { devices[index] = device }
        } else if let index = devices.firstIndex(where: { existing in
            guard let a = existing.controlURL, let b = device.controlURL else { return false }
            return a == b
        }) {
            if !devices[index].isReady && device.isReady { devices[index] = device }
        } else {
            devices.append(device)
        }
        deviceSeenAt[device.id] = Date()
        if countAsHit { hitsThisScan += 1 }
        // 设备对象每次发现都会新建；选中/投屏目标必须换成新对象，否则 isReady 一直是旧值
        if let id = selectedDevice?.id, let fresh = devices.first(where: { $0.id == id }) {
            selectedDevice = fresh
        }
        devices.sort { lhs, rhs in
            if lhs.isReady != rhs.isReady { return lhs.isReady }
            // 同一 IP 的多套渲染器排在一起，目标列表里不会隔得很远
            if lhs.ip != rhs.ip { return lhs.ip < rhs.ip }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }

    /// 超过一段时间没再被任何一路发现到的设备，从列表里去掉（电视关机后不会一直挂着）
    private func pruneStaleDevices(olderThan seconds: TimeInterval = 8 * 60) {
        let cutoff = Date().addingTimeInterval(-seconds)
        // 正在播/被选中的设备不参与剪枝：电视只回 SOAP 不回 NOTIFY，看长片会被误判成下线
        var protectedIDs: Set<String> = []
        if let id = selectedDevice?.id { protectedIDs.insert(id) }
        if let id = nowPlayingDeviceID { protectedIDs.insert(id) }
        protectedIDs.formUnion(castingExtraIDs)

        let alive = devices.filter { device in
            if protectedIDs.contains(device.id) { return true }
            guard let seen = deviceSeenAt[device.id] else { return true }
            return seen > cutoff
        }
        if alive.count != devices.count {
            devices = alive
            let aliveIDs = Set(alive.map(\.id))
            let staleIDs = deviceSeenAt.keys.filter { !aliveIDs.contains($0) }
            for id in staleIDs { deviceSeenAt.removeValue(forKey: id) }
            // 没在播的多余目标顺手清掉，避免永远点着台已关机的电视
            extraTargetIDs.formIntersection(aliveIDs)
        }
    }

    /// 一轮扫描收尾：清理状态，若有排队中的刷新就立刻续跑。
    private func finishScan(generation: Int) {
        // 旧代号的收尾不能动新扫描的 scanTask / isScanning / cancelFlag
        guard scanGeneration.isCurrent(generation) else { return }
        // 这一轮一台都没命中：说明同网段真的没人应答。
        // 正常跑完 → 整表清空（正在投的那台除外）；被用户取消 → 只按 30 秒剪枝，不动列表
        if scanCancelled {
            // 用户自己按了停止，列表保持原样
        } else if hitsThisScan == 0 && !isCasting {
            devices.removeAll()
            deviceSeenAt.removeAll()
            targetStatus.removeAll()
            extraTargetIDs.removeAll()
            selectedDevice = nil
        } else {
            pruneStaleDevices(olderThan: hitsThisScan == 0 ? 30 : 8 * 60)
        }
        isScanning = false
        didScanOnce = true
        scanStage = ""
        scanTask = nil
        cancelFlag = nil
        if pendingScan {
            pendingScan = false
            startScan()
        }
    }

    /// 按 SSDP 缓存模型合并新命中：alive 刷新 TTL，byebye 移除，过期条目自动清掉。
    /// 只有收到过 SSDP 应答的命中进长缓存；TCP 端口探测出来的地址只在本轮展示，避免路由器等设备驻留。
    @discardableResult
    private func mergeCache(hits: [SSDPHit], byebye: [String]) -> [SSDPHit] {
        let now = Date()
        hitCache = hitCache.filter { $0.value.expiresAt > now }

        for usn in byebye where !usn.isEmpty {
            hitCache = hitCache.filter { $0.value.hit.usn != usn }
        }

        var probed: [SSDPHit] = []
        for hit in hits {
            if hit.byebye {
                if !hit.usn.isEmpty {
                    hitCache = hitCache.filter { $0.value.hit.usn != hit.usn }
                }
                hitCache.removeValue(forKey: hit.location.lowercased())
                continue
            }
            if !hit.fromSSDP {
                probed.append(hit)
                continue
            }
            let ttl = TimeInterval(min(max(hit.maxAge, 120), 1800))
            hitCache[hit.location.lowercased()] = CachedHit(hit: hit, expiresAt: now.addingTimeInterval(ttl))
        }
        return probed
    }

    // MARK: - 投屏

    func cast(data: Data, kind: MediaKind, title: String) async {
        guard let device = selectedDevice else {
            show("先选一台设备")
            return
        }
        guard device.controlURL != nil else {
            show("这台设备没有返回控制地址，换一台试试")
            return
        }
        isBusy = true
        defer { isBusy = false }

        do {
            let fileURL = try writeTempFile(data: data, kind: kind)
            let item = MediaItem(title: title, kind: kind, fileURL: fileURL, byteSize: Int64(data.count))
            queue.append(item)
            await play(index: queue.count - 1)
        } catch {
            show(error.localizedDescription)
        }
    }

    var extraTargetDevices: [CastDevice] {
        devices.filter { extraTargetIDs.contains($0.id) && $0.canCast && $0.isReady }
    }

    /// 当前要投的全部设备：主设备在最前，顺序稳定
    var targetDevices: [CastDevice] {
        var list: [CastDevice] = []
        if let primary = selectedDevice { list.append(primary) }
        list.append(contentsOf: devices.filter { extraTargetIDs.contains($0.id) && $0.id != selectedDevice?.id })
        return list
    }

    /// 目标选择：勾上就是加，取消就是减；取消主设备时会自动把一台同投的提为主
    func toggleTarget(_ device: CastDevice) {
        guard device.controlURL != nil, device.isReady else {
            show("这台设备暂时不能投")
            return
        }
        guard device.canCast else {
            show("这是设备内部的另一个渲染器，只能停止，不能用来投屏")
            return
        }
        if selectedDevice?.id == device.id {
            if let next = extraTargetDevices.first(where: { $0.id != device.id }) {
                selectedDevice = next
                extraTargetIDs.remove(next.id)
                if isCasting {
                    if castingExtraIDs.contains(next.id) {
                        castingExtraIDs.remove(next.id)
                        nowPlayingDeviceID = next.id
                        castedExtraCount = castingExtraIDs.count
                        targetStatus[device.id] = .idle
                        targetStatus[next.id] = .casting
                        startPolling(device: next)
                        Task {
                            do {
                                try await SOAP.stop(device: device)
                            } catch {
                                show("主设备换成 \(next.name)，但旧设备停止失败：\(error.localizedDescription)")
                            }
                        }
                        show("主设备换成 \(next.name)")
                    } else {
                        // 接手的这台根本没在播，留着旧设备播只会让界面和声音对不上
                        Task { await stopCasting() }
                        show("主设备取消后没人接手，已停止投屏")
                    }
                }
            } else {
                selectedDevice = nil
                if isCasting { Task { await stopCasting() } }
            }
            return
        }
        if extraTargetIDs.contains(device.id) {
            extraTargetIDs.remove(device.id)
            if castingExtraIDs.contains(device.id) {
                castingExtraIDs.remove(device.id)
                castedExtraCount = castingExtraIDs.count
                targetStatus[device.id] = .idle
                Task {
                    do {
                        try await SOAP.stop(device: device)
                    } catch {
                        show("取消选择 \(device.name)，但停止投屏失败：\(error.localizedDescription)")
                    }
                }
            }
        } else if selectedDevice == nil {
            selectedDevice = device
        } else {
            extraTargetIDs.insert(device.id)
            if isCasting { Task { await pushCurrentItem(to: device) } }
        }
    }

    /// 投屏途中新勾选的设备，立刻补推当前这一条（从现有进度接着放）
    func pushCurrentItem(to device: CastDevice) async {
        guard isCasting, let item = nowPlaying, let mediaURL = currentMediaURL else { return }
        let generation = playbackGeneration.current
        do {
            try await SOAP.cast(item: item, mediaURL: mediaURL, to: device)
            guard playbackGeneration.isCurrent(generation), isCasting else { return }
            targetStatus[device.id] = .casting
            castingExtraIDs.insert(device.id)
            castedExtraCount = castingExtraIDs.count
            if elapsed > 2 {
                do {
                    try await SOAP.seek(device: device, to: elapsed)
                } catch {
                    show("\(device.name) 已接上播放，但从 \(FileFormat.clock(elapsed)) 续播失败：\(error.localizedDescription)")
                }
            }
        } catch {
            targetStatus[device.id] = .failed(error.localizedDescription)
            show("\(device.name) 没投上：\(error.localizedDescription)")
        }
    }

    /// 把某台已勾选的设备设为主设备
    func setPrimaryTarget(_ device: CastDevice) {
        guard device.controlURL != nil, device.isReady, device.canCast else { return }
        oldPrimaryID = selectedDevice?.id
        if let current = selectedDevice, current.id != device.id {
            extraTargetIDs.insert(current.id)
        }
        extraTargetIDs.remove(device.id)
        selectedDevice = device
        if isCasting, device.id != nowPlayingDeviceID {
            if castingExtraIDs.contains(device.id) {
                nowPlayingDeviceID = device.id
                if let oldPrimaryID {
                    castingExtraIDs.insert(oldPrimaryID)
                    targetStatus[oldPrimaryID] = .casting
                }
                castingExtraIDs.remove(device.id)
                targetStatus[device.id] = .casting
                castedExtraCount = castingExtraIDs.count
                startPolling(device: device)
            } else {
                Task { await switchPrimaryTo(device) }
            }
        }
    }

    /// 投屏中把主设备换到一台原本没在投的设备上
    func switchPrimaryTo(_ device: CastDevice) async {
        guard let item = nowPlaying, let mediaURL = currentMediaURL else { return }
        let generation = playbackGeneration.current
        oldPrimaryID = nowPlayingDeviceID
        do {
            try await SOAP.cast(item: item, mediaURL: mediaURL, to: device)
            guard playbackGeneration.isCurrent(generation), isCasting else { return }
            targetStatus[device.id] = .casting
            nowPlayingDeviceID = device.id
            castingExtraIDs.remove(device.id)
            // 旧主设备没收到 Stop，它还在播：必须留进"同投"集合，
            // 否则结束投屏时停不到它，台数也会少算一台
            if let old = oldPrimaryID, old != device.id {
                castingExtraIDs.insert(old)
                targetStatus[old] = .casting
            }
            castedExtraCount = castingExtraIDs.count
            if elapsed > 2 {
                do {
                    try await SOAP.seek(device: device, to: elapsed)
                } catch {
                    show("\(device.name) 已接上播放，但从 \(FileFormat.clock(elapsed)) 续播失败：\(error.localizedDescription)")
                }
            }
            startPolling(device: device)
            show("主设备换成 \(device.name)")
        } catch {
            targetStatus[device.id] = .failed(error.localizedDescription)
            if let oldPrimaryID,
               let old = devices.first(where: { $0.id == oldPrimaryID }) {
                selectedDevice = old
            }
            show("\(device.name) 没投上：\(error.localizedDescription)")
        }
    }

    /// 单独停掉某一台（主设备走完整的 stopCasting）
    func stopTarget(_ deviceID: String) async {
        if selectedDevice?.id == deviceID || nowPlayingDeviceID == deviceID {
            await stopCasting()
            return
        }
        guard let device = devices.first(where: { $0.id == deviceID }) else { return }
        do {
            try await SOAP.stop(device: device)
        } catch {
            show("停止 \(device.name) 失败：\(error.localizedDescription)")
            return
        }
        castingExtraIDs.remove(deviceID)
        extraTargetIDs.remove(deviceID)
        targetStatus[deviceID] = .idle
        castedExtraCount = max(castingExtraIDs.count, 0)
        show("已停止 \(device.name)")
    }

    /// 播放队列里指定下标；本地文件走内置 HTTP 服务，远程地址直接交给电视。
    func play(index: Int) async {
        guard queue.indices.contains(index) else {
            show("这条内容已经不在队列里了")
            return
        }
        guard let device = selectedDevice else {
            show(devices.isEmpty ? "还没发现设备，先在顶部刷新一次" : "先在列表里选一台电视")
            return
        }
        guard device.controlURL != nil else {
            show("这台设备没有返回控制地址，换一台试试")
            return
        }
        guard device.canCast else {
            show("这个渲染器只能停止，不能用来投屏")
            return
        }
        var item = queue[index]
        // 先快照，后面有多个 await，界面上的勾选可能被改
        var extras = extraTargetDevices.filter { $0.id != device.id }
        // 投屏中直接换了一台设备开播：原来那台还在放，必须纳入同投，
        // 否则它既不受控制也不计入台数，结束后还在播
        if isCasting, let prevID = nowPlayingDeviceID, prevID != device.id,
           let prev = devices.first(where: { $0.id == prevID }) {
            extraTargetIDs.insert(prevID)
            if !extras.contains(where: { $0.id == prevID }) { extras.append(prev) }
        }
        castingExtraIDs.removeAll()
        castedExtraCount = 0
        isBusy = true
        mediaNote = nil
        isAdjustingVolume = false
        let generation = playbackGeneration.next()
        defer { isBusy = false }
        do {
            let mediaURL: URL
            if let remote = item.remoteURL {
                if MediaPrep.isHLS(remote) {
                    mediaNote = "这是 HLS 播放列表（.m3u8），电视自己得支持 HLS 才播得出来；黑屏或一直转圈就是它不支持"
                } else if MediaPrep.needsContainerFix(remote.pathExtension) {
                    // 远程地址由电视自己去下载，本机没法替它换容器，只能提醒
                    mediaNote = "远程文件是 .\(remote.pathExtension) 容器，多数电视只认 mp4；播不出来就换一个 mp4 地址"
                }
                mediaURL = remote
            } else {
                guard FileManager.default.fileExists(atPath: item.fileURL.path) else {
                    show("本地文件已经被系统清理，重新选一次")
                    return
                }
                if item.kind == .video, MediaPrep.needsContainerFix(item.fileURL.pathExtension) {
                    item = await prepareForCast(item)
                    // 换容器可能跑几十秒，期间用户可能已经停止/投了别的内容
                    guard playbackGeneration.isCurrent(generation) else { return }
                } else if MediaPrep.isHLS(item.fileURL) {
                    mediaNote = "这是 HLS 播放列表文件，没有分片和地址信息，单独投过去电视播不了"
                }
                // 换容器不改变内容本身，队列里还是同一条，只是投出去的源文件变了
                if queue.indices.contains(index), queue[index].id == item.id {
                    queue[index] = item
                }
                servedFilePath = item.fileURL.path
                let path = server.publish(fileURL: item.fileURL, mime: item.mimeType)
                let port = try await server.start()
                guard playbackGeneration.isCurrent(generation) else {
                    // 启动/停止期间又能重开了本地服务；没人投就关掉，别留在后台供文件
                    if !isCasting { server.stop() }
                    return
                }
                guard let ip = NetworkInfo.wifi()?.ip, port != 0,
                      let url = URL(string: "http://\(ip):\(port)\(path)") else {
                    // 没有旧会话在用时才收监听；切歌失败时旧内容还靠它继续播
                    if !isCasting { server.stop() }
                    show("本机网络地址获取失败，检查 Wi-Fi 是否连上")
                    return
                }
                mediaURL = url
            }

            try await SOAP.cast(item: item, mediaURL: mediaURL, to: device)
            // 起播期间用户可能已经按了停止或投了另一条，旧结果不能把新状态盖回去
            guard playbackGeneration.isCurrent(generation) else { return }
            targetStatus[device.id] = .casting

            nowPlaying = item
            currentMediaURL = mediaURL
            nowPlayingDeviceID = device.id
            queueIndex = index
            transport = .playing
            elapsed = 0
            duration = 0
            if let current = await SOAP.volume(device: device) { volume = current }
            startPolling(device: device)
            restartSlideshowIfNeeded()

            if !extras.isEmpty {
                var okIDs: Set<String> = []
                var failedNames: [String] = []
                for target in extras {
                    do {
                        try await SOAP.cast(item: item, mediaURL: mediaURL, to: target)
                        guard playbackGeneration.isCurrent(generation) else { return }
                        okIDs.insert(target.id)
                        targetStatus[target.id] = .casting
                    } catch {
                        failedNames.append(target.name)
                        targetStatus[target.id] = .failed(error.localizedDescription)
                    }
                }
                castingExtraIDs = okIDs
                castedExtraCount = okIDs.count
                if failedNames.isEmpty {
                    show("已同时投给 \(okIDs.count + 1) 台设备")
                } else if okIDs.isEmpty {
                    show("其它设备都没投上：\(failedNames.joined(separator: "、"))")
                } else {
                    show("已投给 \(okIDs.count + 1) 台，\(failedNames.joined(separator: "、")) 没投上")
                }
            }
        } catch {
            show(error.localizedDescription)
        }
    }

    /// 把 .mov / 非常见容器换成 mp4 再投；失败就用原文件照投，并说清楚为什么。
    /// 只换容器（passthrough），不重编码，所以画质不变、耗时按文件大小走秒级。
    private func prepareForCast(_ item: MediaItem) async -> MediaItem {
        let source = item.fileURL
        isPreparing = true
        prepareFraction = 0
        defer {
            isPreparing = false
            prepareFraction = 0
        }
        do {
            let prepared = try await MediaPrep.prepare(
                source: source,
                directory: tempDirectory()
            ) { [weak self] fraction in
                Task { @MainActor in self?.prepareFraction = fraction }
            }
            var updated = item
            updated.fileURL = prepared.url
            updated.byteSize = prepared.byteSize
            if let note = prepared.note { mediaNote = note }
            return updated
        } catch {
            show("换容器失败：\(error.localizedDescription)；这次按原文件投")
            return item
        }
    }

    private func restartSlideshowIfNeeded() {
        slideshowTask?.cancel()
        slideshowTask = nil
        guard let item = nowPlaying, item.kind == .photo, queue.count > 1 else { return }
        slideshowTask = Task { [weak self] in
            // 取消即停止自动轮播
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard let self, !Task.isCancelled else { return }
            await self.playNext(auto: true)
        }
    }

    private func handleStopped() {
        slideshowTask?.cancel()
        slideshowTask = nil
        guard !queue.isEmpty else {
            nowPlaying = nil
            queueIndex = nil
            return
        }
        // 自动续播要还投回原来那台：用户中途在列表里点过别的设备的话，
        // play() 会以 selectedDevice 当主设备，整段队列就跑到另一台电视上去了
        if let id = nowPlayingDeviceID,
           let device = devices.first(where: { $0.id == id }) {
            selectedDevice = device
        }
        switch repeatMode {
        case .off:
            nowPlaying = nil
            queueIndex = nil
            nowPlayingDeviceID = nil
            castingExtraIDs.removeAll()
            castedExtraCount = 0
            targetStatus.removeAll()
            transport = .stopped
            elapsed = 0
            duration = 0
            // 播完不循环时和 stopCasting 一样收掉本地媒体服务，
            // 否则这次投过的文件会一直在局域网可访问
            currentMediaURL = nil
            servedFilePath = nil
            server.stop()
        case .one:
            guard let index = queueIndex else { return }
            Task { await play(index: index) }
        case .all:
            Task { await playNext(auto: true) }
        }
    }

    /// 正在播的那台设备；控制类指令都发给它，而不是列表里当前选中的那台
    var playingDevice: CastDevice? {
        if let id = nowPlayingDeviceID, let device = devices.first(where: { $0.id == id }) {
            return device
        }
        return selectedDevice
    }

    func togglePause() async {
        guard isCasting, let device = playingDevice else { return }
        do {
            if transport == .playing {
                try await SOAP.pause(device: device)
                transport = .paused
            } else {
                try await SOAP.resume(device: device)
                transport = .playing
            }
        } catch {
            show(error.localizedDescription)
        }
    }

    func seek(by delta: Double) async {
        guard isCasting, let device = playingDevice, nowPlaying != nil else { return }
        let target = max(0, min(duration > 0 ? duration : .greatestFiniteMagnitude, elapsed + delta))
        do {
            try await SOAP.seek(device: device, to: target)
            elapsed = target
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } catch {
            show(error.localizedDescription)
        }
    }

    func seek(to fraction: Double) async {
        guard isCasting, let device = playingDevice, nowPlaying != nil, duration > 0 else { return }
        let target = min(max(fraction, 0), 1) * duration
        do {
            try await SOAP.seek(device: device, to: target)
            elapsed = target
        } catch {
            show(error.localizedDescription)
        }
    }

    func adjustVolume(by delta: Int) async {
        await setVolume(to: volume + delta)
    }

    func beginVolumeAdjustment() {
        isAdjustingVolume = true
    }

    /// 松手才发一条 SetVolume。按拖动起点判断有没有真的改过，
    /// 不能用 setVolume 的“和当前值不同”判据——绑定时已经把 volume 写成目标值了。
    func endVolumeAdjustment(from start: Int) async {
        isAdjustingVolume = false
        let target = max(0, min(100, volume))
        guard target != start, isCasting, let device = playingDevice else { return }
        volumeHoldUntil = Date().addingTimeInterval(2.5)
        do {
            try await SOAP.setVolume(device: device, volume: target)
        } catch {
            volume = start
            show(error.localizedDescription)
        }
    }

    /// 滑杆用的绝对音量设置：先乐观改本地值，失败回滚
    func setVolume(to target: Int) async {
        guard isCasting, let device = playingDevice else { return }
        let previous = volume
        let clamped = max(0, min(100, target))
        guard clamped != previous else { return }
        volume = clamped
        volumeHoldUntil = Date().addingTimeInterval(2.5)
        do {
            try await SOAP.setVolume(device: device, volume: clamped)
        } catch {
            volume = previous
            show(error.localizedDescription)
        }
    }

    func stopCasting() async {
        // 先作废在途的起播/换设备请求，别让它们回来后又把投屏状态点亮
        let generation = playbackGeneration.next()
        isAdjustingVolume = false
        // 停止要发给"正在播的那台"，用户中途在列表里换了选中设备也不能发错
        let playing = nowPlayingDeviceID.flatMap { id in devices.first(where: { $0.id == id }) }
            ?? selectedDevice
        pollTask?.cancel()
        slideshowTask?.cancel()
        slideshowTask = nil
        sleepTask?.cancel()
        sleepTask = nil
        sleepTimerMinutes = nil
        // 设备从列表里消失（换网、电视关机）时也要能退出投屏态，
        // 否则控制台一直显示"正在投屏"，却没有任何一台可停
        if let device = playing {
            do {
                try await SOAP.stop(device: device)
            } catch {
                show(error.localizedDescription)
            }
            // 同投的几台也要停，不然主设备停了别的还在播。
            // 光看 castingExtraIDs 会漏：换主设备、换片之后有些设备其实还留在旧内容上，
            // 集合里已经没有它们了，但它们标记过"正在投"，得一起停掉
            var alsoStop = castingExtraIDs
            for (id, state) in targetStatus {
                if case .casting = state { alsoStop.insert(id) }
            }
            alsoStop.remove(device.id)
            for id in alsoStop {
                guard let target = devices.first(where: { $0.id == id }) else { continue }
                // 同投设备收尾逐个尽力尝试，失败不阻止停止主设备和其他设备
                try? await SOAP.stop(device: target)
            }
        }
        // 收尾期间用户可能已经开始投新内容；别把新会话一起清掉
        guard playbackGeneration.isCurrent(generation) else { return }
        castingExtraIDs.removeAll()
        castedExtraCount = 0
        targetStatus.removeAll()
        nowPlaying = nil
        nowPlayingDeviceID = nil
        queueIndex = nil
        transport = .stopped
        elapsed = 0
        duration = 0
        // 停止投屏就把本地媒体服务关掉。以前 server.stop() 只写在没人调用的 shutdown() 里，
        // 结果这个 HTTP 服务一旦起来就永久监听局域网：不投屏了还在跑，端口一直开着，
        // 还能把这次投过的照片/视频继续供出去
        server.stop()
    }

    /// 停掉某台电视上正在播的内容——不区分是不是本 App 投的。
    /// 同一台电视可能同时有系统 DLNA 和乐播这类软件渲染器，每个控制地址都要试。
    func stopPlayback(on device: CastDevice) async {
        // 自己投的那台走正常收尾，顺带清队列和副屏
        if isCasting, device.id == nowPlayingDeviceID {
            await stopCasting()
            return
        }
        let (result, _) = await Self.stopAndVerify(device)
        switch result {
        case .stopped:
            if castingExtraIDs.contains(device.id) {
                castingExtraIDs.remove(device.id)
                castedExtraCount = castingExtraIDs.count
                extraTargetIDs.remove(device.id)
            }
            targetStatus[device.id] = .idle
            show("已停止 \(device.name) 上的播放")
        case .notInDLNAChannel:
            show("\(device.name) 现在没有在播放")
        case .failed:
            show("\(device.name) 没有停下来，可能在用 AirPlay/厂商投屏或自带播放器")
        }
    }

    private enum StopOtherResult: Sendable, Equatable {
        case stopped
        case notInDLNAChannel
        case failed
    }

    /// 向自己正在投的设备之外的所有可控制设备发送 Stop，打断别人正在投的内容。
    /// 列表里只剩自己的投屏目标时（比如同投了两台），先补扫一轮：
    /// 进控制页时那次扫描早就跑完了，之后才开机的电视只能靠这次发现。
    func stopOtherDevices() async -> Int {
        // 进控制页时那次扫描早就跑完了；软件渲染器也可能是在那之后才开始广播，
        // 发停止前必须重新发现一轮，不能拿旧列表碰运气
        show("正在刷新设备列表…")
        await scanForOtherDevices()
        let others = stoppableOtherDevices()
        guard !others.isEmpty else {
            stopOthersLog = "\(Self.timestamp()) 没有发现可控制的设备\n"
                + (isCasting ? "自己正在投的那台已排除。" : "确认电视已开机并在同一 Wi-Fi。")
            show(isCasting ? "没有发现其他可控制的设备（自己正在投的那台不算）"
                           : "没有发现可控制的设备，确认电视已开机并在同一 Wi-Fi")
            return 0
        }

        let hostCount = Set(others.map(\.ip)).count
        show("正在检查 \(hostCount) 台设备的 \(others.count) 个控制地址…")
        // 日志按 IP/名称排序，和并发完成的顺序无关，用户反馈时好对照
        let ordered = others.sorted { lhs, rhs in
            if lhs.ip != rhs.ip { return lhs.ip < rhs.ip }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        var outcomes: [String: (StopOtherResult, [String])] = [:]
        await withTaskGroup(of: (String, StopOtherResult, [String]).self) { group in
            for device in ordered {
                group.addTask {
                    let (result, detail) = await Self.stopAndVerify(device)
                    return (device.id, result, detail)
                }
            }
            for await (id, result, detail) in group {
                outcomes[id] = (result, detail)
            }
        }

        var log = ["停止其他设备 · \(Self.timestamp())"]
        // 同一 IP 下可能有两套渲染器，诊断逐套记，给用户的统计按 IP 合成一台
        var byIP: [String: [(CastDevice, StopOtherResult)]] = [:]
        for device in ordered {
            guard let (result, detail) = outcomes[device.id] else { continue }
            byIP[device.ip, default: []].append((device, result))
            log.append("")
            log.append("\(device.name) · \(device.ip) · \(device.canCast ? "根设备" : "embedded")")
            log.append("  描述 \(device.location.absoluteString)")
            if !device.udn.isEmpty { log.append("  UDN \(device.udn)") }
            log.append(contentsOf: detail)
            log.append("  结果：\(Self.stopResultLabel(result))")
        }
        stopOthersLog = log.joined(separator: "\n")

        var stopped: [String] = []
        var notDLNA: [String] = []
        var failed: [String] = []
        for ip in byIP.keys.sorted() {
            guard let group = byIP[ip], let first = group.first else { continue }
            if let stoppedDevice = group.first(where: { $0.1 == .stopped }) {
                stopped.append(stoppedDevice.0.name)
            } else if let failedDevice = group.first(where: { $0.1 == .failed }) {
                failed.append(failedDevice.0.name)
            } else {
                notDLNA.append(first.0.name)
            }
        }
        reportStopOthers(stopped: stopped, notDLNA: notDLNA, failed: failed)
        return stopped.count
    }

    /// 停之前先确认对方在 DLNA 通道里：PLAYING/PAUSED/TRANSITIONING 且挂着自己的 URI，
    /// 或者状态报停止但 RelTime 在前进。满足才 Stop + 清 URI + 回读；
    /// 状态解析失败不判成功，不把 200 或一句 STOPPED 当结论。
    /// 同一个 CastDevice 上的每个 AVTransport 服务都要问一遍：在播的可能是另一个控制地址。
    private nonisolated static func stopAndVerify(_ device: CastDevice)
        async -> (StopOtherResult, [String]) {
        let endpoints = device.transportEndpoints
        guard !endpoints.isEmpty else {
            return (.failed, ["  没有可用的 AVTransport 控制地址"])
        }

        var logs: [String] = []
        var anyResponse = false
        var anyUnresponsive = false
        var anyActive = false
        var anyParseFailure = false
        var stillPlaying = 0

        for endpoint in endpoints {
            logs.append("  控制 \(endpoint.controlURL.absoluteString)  [\(endpoint.serviceType)]")
            let before = await SOAP.probe(endpoint: endpoint)
            logs.append("    \(Self.instanceLine(before))")
            logs.append(contentsOf: Self.rawLines(before))
            guard before.sawResponse else {
                logs.append("    状态查询没有可用实例")
                anyUnresponsive = true
                continue
            }
            anyResponse = true
            if before.stateUnparsed {
                anyParseFailure = true
                logs.append("    有实例状态解析失败，不把 STOPPED 当结论")
            }

            var targets = before.active
            if targets.isEmpty {
                // 实测 LG smartshare 在别家 App 投屏时会报 STOPPED。隔一会儿再采一次
                // RelTime，位置往前走说明其实在播；状态说什么不能全信。
                let cross = await Self.positionCrossCheck(
                    before, endpoint: endpoint, sleepNanoseconds: 800_000_000)
                logs.append(contentsOf: cross.logs)
                if !cross.advancing.isEmpty {
                    targets = cross.advancing
                    logs.append("    状态报停止但位置在前进，按播放中处理")
                }
            }
            guard !targets.isEmpty else { continue }
            anyActive = true

            for round in 1...2 {
                var roundAccepted = false
                var roundRejected = false
                for instance in targets {
                    // 只碰已经在播/暂停/切换，或位置证明在播的实例；空闲实例一律不发 Stop
                    let stop = await SOAP.stop(endpoint: endpoint, instanceID: instance.id)
                    if stop.isOK { roundAccepted = true } else { roundRejected = true }
                    logs.append("    Stop(\(instance.id)) \(Self.responseLine(stop))")
                    // 诊断流程里的等待间隔，结果只看后续复查
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    let clear = await SOAP.clearURI(endpoint: endpoint, instanceID: instance.id)
                    if !clear.isOK { roundRejected = true }
                    logs.append("    清URI(\(instance.id)) \(Self.responseLine(clear))")
                }
                // 给设备状态机切换留时间，随后复查
                try? await Task.sleep(nanoseconds: 700_000_000)

                let after = await SOAP.probe(endpoint: endpoint)
                logs.append("    复查 \(Self.instanceLine(after))")
                logs.append(contentsOf: Self.rawLines(after))
                if after.stateUnparsed {
                    anyParseFailure = true
                    logs.append("    复查有实例状态解析失败，不把 STOPPED 当结论")
                }
                if after.sawResponse {
                    var holding = after.instances.filter(\.holdsPlayback)
                    // 状态已经说停止的实例再采两次位置：还在前进就是没停住
                    let holdingIDs = Set(holding.map(\.id))
                    var rest = after
                    rest.instances = after.instances.filter { !holdingIDs.contains($0.id) }
                    let cross = await Self.positionCrossCheck(
                        rest, endpoint: endpoint, sleepNanoseconds: 700_000_000)
                    logs.append(contentsOf: cross.logs)
                    for instance in cross.advancing {
                        holding.append(instance)
                        logs.append("    实例 \(instance.id) 报 \(Self.stateLabel(instance))，但位置仍在前进")
                    }
                    targets = holding
                } else {
                    // 停完不回状态查询的固件不少；这一轮所有指令都被接受才认成功
                    targets = (roundAccepted && !roundRejected) ? [] : targets
                }
                if targets.isEmpty { break }
                if round == 2 {
                    stillPlaying += targets.count
                    logs.append("    仍有 \(targets.count) 个实例占着播放")
                }
            }
        }

        if !anyResponse {
            // 直接 SOAP 可能撞上服务版本/命名空间差异，退回 UPnPCast 再试
            return await stopViaLibrary(device, logs: logs)
        }
        if anyParseFailure {
            // 解析失败就没有「已停止」的证据，宁可报没停，不能假成功
            return (.failed, logs)
        }
        if !anyActive {
            // 有的控制地址完全不回状态：可能是地址取错或服务版本不对，
            // 不能当成「对方没在 DLNA 上播」安慰用户
            return (anyUnresponsive ? .failed : .notInDLNAChannel, logs)
        }
        return (stillPlaying == 0 ? .stopped : .failed, logs)
    }

    /// 同一个实例隔一段时间采两次 RelTime。状态可能谎报 STOPPED/解析失败，
    /// 位置还在前进就按播放中处理；读不到位置时不作结论。
    private nonisolated static func positionCrossCheck(
        _ probe: SOAP.EndpointProbe,
        endpoint: AVTransportEndpoint,
        sleepNanoseconds: UInt64
    ) async -> (advancing: [SOAP.TransportInstance], logs: [String]) {
        let candidates = probe.instances.filter { $0.position != nil }
        guard !candidates.isEmpty else { return ([], []) }
        // 诊断采样等待，读不到位置时后续会跳过结论
        try? await Task.sleep(nanoseconds: sleepNanoseconds)
        var advancing: [SOAP.TransportInstance] = []
        var logs: [String] = []
        for instance in candidates {
            let sample = await SOAP.positionSample(endpoint: endpoint, instanceID: instance.id)
            logs.append("    位置复查(\(instance.id)) \(Self.responseLine(sample.response)) "
                + Self.positionLine(instance.position, sample.seconds))
            if let from = instance.position, let to = sample.seconds, to > from + 0.3 {
                advancing.append(instance)
            }
        }
        return (advancing, logs)
    }

    /// 直接 SOAP 读不到状态时的兜底：用 UPnPCast 的 InstanceID=0 封装。
    /// 拿不到 URI 就无法区分通道，只能相信库读到的 transportState。
    private nonisolated static func stopViaLibrary(_ device: CastDevice, logs: [String])
        async -> (StopOtherResult, [String]) {
        var logs = logs
        guard let state = await SOAP.transportState(device: device) else {
            logs.append("  库控制：状态读不到")
            return (.failed, logs)
        }
        logs.append("  库控制：状态 \(state.rawValue)")
        guard state == .playing || state == .paused || state == .transitioning else {
            return (.notInDLNAChannel, logs)
        }
        for _ in 0..<2 {
            do {
                try await SOAP.stop(device: device)
                logs.append("  库控制：Stop 成功")
            } catch {
                logs.append("  库控制：Stop 失败（\(error.localizedDescription)）")
                return (.failed, logs)
            }
            // 库没有清 URI 的接口，还是走直接 SOAP
            var clearOK = true
            if let endpoint = device.transportEndpoints.first {
                let clear = await SOAP.clearURI(endpoint: endpoint, instanceID: 0)
                clearOK = clear.isOK
                logs.append("  库控制：清URI \(Self.responseLine(clear))")
            }
            // 等待设备处理完 Stop 再复查
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard let after = await SOAP.transportState(device: device) else {
                // 停完不回状态查询的固件不少；Stop 和清 URI 都被接受才认成功
                return (clearOK ? .stopped : .failed, logs)
            }
            logs.append("  库控制：复查 \(after.rawValue)")
            if after == .stopped || after == .noMedia { return (.stopped, logs) }
        }
        return (.failed, logs)
    }

    private nonisolated static func instanceLine(_ probe: SOAP.EndpointProbe) -> String {
        guard !probe.instances.isEmpty else {
            return probe.exchanges.isEmpty ? "实例：无返回" : "实例：无可用状态"
        }
        let parts = probe.instances.map { instance -> String in
            var part = "\(instance.id)=\(Self.stateLabel(instance))"
            if !instance.uri.isEmpty { part += " \(instance.uri)" }
            if let position = instance.position { part += " pos=\(SOAP.timecode(position))" }
            return part
        }
        return "实例：" + parts.joined(separator: " · ")
    }

    /// 每一条 SOAP 应答都照抄状态码和 body 片段：200 但解析失败时，
    /// 只有原始 body 能说明是标签名不对、固件回了 Fault，还是空响应。
    private nonisolated static func rawLines(_ probe: SOAP.EndpointProbe) -> [String] {
        probe.exchanges.map { exchange in
            "    \(exchange.action)(\(exchange.instanceID)) "
                + "\(Self.responseLine(exchange.response)) \(exchange.response.snippet())"
        }
    }

    private nonisolated static func stateLabel(_ instance: SOAP.TransportInstance) -> String {
        if instance.stateUnparsed { return "解析失败" }
        return instance.state.isEmpty ? "空" : instance.state
    }

    private nonisolated static func positionLine(_ from: Double?, _ to: Double?) -> String {
        switch (from, to) {
        case let (start?, end?):
            let delta = end - start
            let trend = delta > 0.3 ? "前进" : (delta < -0.3 ? "后退" : "未前进")
            return "\(SOAP.timecode(start)) → \(SOAP.timecode(end))，\(trend) "
                + String(format: "%.1f", abs(delta)) + " 秒"
        case (nil, _):
            return "首次位置读不到，跳过"
        case (_, nil):
            return "复查位置读不到，跳过"
        }
    }

    private nonisolated static func responseLine(_ response: SOAP.Response) -> String {
        guard response.status != 0 else {
            return response.error.map { "连接失败（\($0)）" } ?? "连接失败"
        }
        return "HTTP \(response.status)"
    }

    private nonisolated static func stopResultLabel(_ result: StopOtherResult) -> String {
        switch result {
        case .stopped:
            return "已停止"
        case .notInDLNAChannel:
            return "不在 DLNA 通道（没有 PLAYING/PAUSED/TRANSITIONING 且带 URI 的实例，位置也未前进）"
        case .failed:
            return "未停止（复查仍在播放、状态解析失败，或服务无响应）"
        }
    }

    private nonisolated static func timestamp() -> String {
        Date.now.formatted(date: .numeric, time: .standard)
    }

    private func reportStopOthers(stopped: [String], notDLNA: [String], failed: [String]) {
        var parts: [String] = []
        if !stopped.isEmpty { parts.append("已停止 \(stopped.count) 台") }
        if !notDLNA.isEmpty { parts.append("\(notDLNA.count) 台不在 DLNA 通道（\(Self.label(notDLNA))）") }
        if !failed.isEmpty { parts.append("\(failed.count) 台没停下来（\(Self.label(failed))）") }
        var text = parts.joined(separator: "；")
        if !notDLNA.isEmpty || !failed.isEmpty {
            text += "。可能是 AirPlay/Chromecast/厂商投屏，也可能控制地址不对、设备没响应或状态解析失败；诊断日志里有原始应答"
        }
        show(text, duration: 5_000_000_000)
    }

    private static func label(_ names: [String]) -> String {
        let shown = names.prefix(2).joined(separator: "、")
        return names.count > 2 ? "\(shown) 等" : shown
    }

    /// 自己正在投的设备（主设备 + 同投的副设备），停止其他设备时必须跳过，
    /// 否则会把本机正在放的内容一起停掉。
    private var ownCastingTargetIDs: Set<String> {
        guard isCasting else { return [] }
        var ids = castingExtraIDs
        if let id = nowPlayingDeviceID ?? selectedDevice?.id { ids.insert(id) }
        return ids
    }

    private func stoppableOtherDevices() -> [CastDevice] {
        let own = ownCastingTargetIDs
        return devices.filter {
            !own.contains($0.id) && $0.controlURL != nil && $0.isReady
        }
    }

    /// 等当前扫描收尾，没有扫描就补一轮。最多等 12 秒，
    /// 超时直接用已经上屏的设备发停止，不让一次卡住的扫描拖死按钮。
    private func scanForOtherDevices() async {
        if scanTask == nil && !isScanning { scan() }
        let deadline = Date().addingTimeInterval(12)
        while isScanning || scanTask != nil, Date() < deadline {
            // 轮询等待扫描结束；取消时由循环条件退出
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    // MARK: - 状态轮询

    /// 结束状态轮询：播完最后一条、不再需要跟电视同步进度时调用，避免一直发请求
    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    private func startPolling(device: CastDevice) {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            let startedAt = Date()
            var stoppedStreak = 0
            while !Task.isCancelled {
                // 取消即退出轮询
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                guard let self, !Task.isCancelled else { return }
                if let state = await SOAP.transportState(device: device) {
                    // stopCasting 可能在这次请求在途时取消了轮询；回来再写状态，
                    // 会把已经收起的投屏页重新标成播放中，甚至触发自动续播
                    guard !Task.isCancelled else { return }
                    if state == .stopped || state == .noMedia {
                        // 起播 3 秒内电视还没切状态是常态；之后也要连续两次才认，避免误判播完。
                        // 只跳过「判停」，不能 continue：否则这 3 秒里位置/音量整个不更新。
                        // transport 也要等确认（streak>=2）再写：有电视起播要 4~5 秒，
                        // 一上车就写 .stopped 会让界面在真正播起来之前先闪一下「已停止」
                        if Date().timeIntervalSince(startedAt) > 3 {
                            stoppedStreak += 1
                            if stoppedStreak >= 2 {
                                self.transport = state
                                self.handleStopped()
                                return
                            }
                        }
                    } else {
                        stoppedStreak = 0
                        self.transport = state
                    }
                }
                if let position = await SOAP.position(device: device) {
                    guard !Task.isCancelled else { return }
                    if !self.isSeeking {
                        self.elapsed = position.elapsed
                    }
                    self.duration = position.duration
                }
                if let current = await SOAP.volume(device: device),
                   !Task.isCancelled, !self.isAdjustingVolume,
                   Date() >= self.volumeHoldUntil {
                    self.volume = current
                }
            }
        }
    }

    // MARK: - 工具

    func writeTempFile(data: Data, kind: MediaKind) throws -> URL {
        try writeTempFile(data: data, extension: kind.fileExtension)
    }

    func writeTempFile(data: Data, extension ext: String) throws -> URL {
        let directory = tempDirectory()
        pruneTempFiles(in: directory)
        let url = directory.appendingPathComponent("\(UUID().uuidString).\(ext)")
        try data.write(to: url, options: .atomic)
        return url
    }

    /// 直接把磁盘上的文件搬进临时目录，不把内容整个读进内存（大视频/无损音频用这条）。
    @discardableResult
    func enqueueFile(at source: URL, title: String? = nil, kind: MediaKind? = nil) throws -> MediaItem {
        let directory = tempDirectory()
        pruneTempFiles(in: directory)

        let resolvedKind = kind ?? Self.kind(for: source)
        let ext = source.pathExtension.isEmpty ? resolvedKind.fileExtension : source.pathExtension
        let target = directory.appendingPathComponent("\(UUID().uuidString).\(ext)")

        let accessing = source.startAccessingSecurityScopedResource()
        defer { if accessing { source.stopAccessingSecurityScopedResource() } }

        try FileManager.default.copyItem(at: source, to: target)
        // 体积拿不到按 0 处理；实际投屏仍能正常读取文件
        let size = (try? FileManager.default.attributesOfItem(atPath: target.path)[.size] as? NSNumber)?.int64Value ?? 0

        var item = MediaItem(title: title ?? source.deletingPathExtension().lastPathComponent,
                             kind: resolvedKind,
                             fileURL: target,
                             byteSize: size)
        item.remoteURL = nil
        return item
    }

    func tempDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("AdbToolkit", isDirectory: true)
    }

    /// 临时目录里超过 3 小时的旧文件清掉，避免一直堆着占空间。
    /// 队列里还没播到的条目和正在播的那条必须保留，否则自动续播会 404。
    private func pruneTempFiles(in directory: URL) {
        let manager = FileManager.default
        // 临时目录创建失败会在随后写入/复制时抛出具体错误
        try? manager.createDirectory(at: directory, withIntermediateDirectories: true)
        // 缓存目录清理是附带维护，读目录失败不影响投屏
        guard let files = try? manager.contentsOfDirectory(at: directory,
                                                           includingPropertiesForKeys: [.contentModificationDateKey],
                                                           options: [.skipsHiddenFiles]) else { return }

        var keep = Set(queue.compactMap { $0.remoteURL == nil ? $0.fileURL.path : nil })
        if let currentMediaURL, currentMediaURL.isFileURL { keep.insert(currentMediaURL.path) }
        // 换过容器的文件可能已经不在队列里（队列存的还是源文件），正在投的那份不能删
        if let servedFilePath { keep.insert(servedFilePath) }

        let cutoff = Date().addingTimeInterval(-3 * 3600)
        for file in files {
            if keep.contains(file.path) { continue }
            // 单个文件时间戳读不到按可清理处理；清理失败不影响当前队列
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let modified, modified > cutoff { continue }
            try? manager.removeItem(at: file)
        }
    }

    func show(_ text: String, duration: UInt64 = 2_400_000_000) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            // 新提示会取消旧任务，取消后不再清空 toast
            try? await Task.sleep(nanoseconds: duration)
            guard let self, !Task.isCancelled else { return }
            self.toast = nil
        }
    }

}

extension Double {
    var timecode: String { FileFormat.clock(self) }
}

// MARK: - 相册选片（列表页和控制页共用一份，别两处各写一套）

extension CastModel {
    func importPicked(_ items: [PhotosPickerItem]) async -> [MediaItem] {
        var loaded: [MediaItem] = []
        for item in items {
            if let media = await loadPickerItem(item) { loaded.append(media) }
        }
        return loaded
    }

    /// 选片后的统一收尾：排队、播第一条、提示剩余数量。返回加载成功的条数。
    /// 列表页和控制页共用，别各写一份顺序不同的副本。
    @discardableResult
    func enqueuePicked(_ items: [PhotosPickerItem]) async -> Int {
        let loaded = await importPicked(items)
        guard !loaded.isEmpty else { return 0 }
        enqueue(loaded)
        if let first = loaded.first {
            await playQueueItem(first)
            if loaded.count > 1 { show("另外 \(loaded.count - 1) 个已排进队列") }
        }
        return loaded.count
    }

    func loadPickerItem(_ item: PhotosPickerItem) async -> MediaItem? {
        guard let type = item.supportedContentTypes.first(where: {
            $0.conforms(to: .image) || $0.conforms(to: .video) || $0.conforms(to: .audio)
        }), let kind = MediaKind.from(utType: type) else { return nil }

        switch kind {
        case .video:
            let movie: PickedMovie
            do {
                guard let loaded = try await item.loadTransferable(type: PickedMovie.self) else {
                    show("读取所选视频失败：没有拿到文件")
                    return nil
                }
                movie = loaded
            } catch {
                show("读取所选视频失败：\(error.localizedDescription)")
                return nil
            }
            defer {
                // 导入完成后清理系统临时副本，失败无需提示
                try? FileManager.default.removeItem(at: movie.url)
            }
            do {
                return try enqueueFile(at: movie.url, title: "视频", kind: .video)
            } catch {
                show("导入视频失败：\(error.localizedDescription)")
                return nil
            }
        case .photo:
            let data: Data
            do {
                guard let loaded = try await item.loadTransferable(type: Data.self) else {
                    show("读取所选照片失败：没有拿到数据")
                    return nil
                }
                data = loaded
            } catch {
                show("读取所选照片失败：\(error.localizedDescription)")
                return nil
            }
            guard let image = UIImage(data: data) else {
                show("读取所选照片失败：图片数据无法解码")
                return nil
            }
            let jpeg = image.jpegData(compressionQuality: 0.92) ?? data
            do {
                let fileURL = try writeTempFile(data: jpeg, extension: "jpg")
                return MediaItem(title: "照片", kind: .photo, fileURL: fileURL, byteSize: Int64(jpeg.count))
            } catch {
                show("保存照片临时文件失败：\(error.localizedDescription)")
                return nil
            }
        case .audio:
            let data: Data
            do {
                guard let loaded = try await item.loadTransferable(type: Data.self) else {
                    show("读取所选音频失败：没有拿到数据")
                    return nil
                }
                data = loaded
            } catch {
                show("读取所选音频失败：\(error.localizedDescription)")
                return nil
            }
            let ext = type.preferredFilenameExtension ?? "m4a"
            do {
                let fileURL = try writeTempFile(data: data, extension: ext)
                return MediaItem(title: "音乐", kind: .audio, fileURL: fileURL, byteSize: Int64(data.count))
            } catch {
                show("保存音频临时文件失败：\(error.localizedDescription)")
                return nil
            }
        }
    }
}
