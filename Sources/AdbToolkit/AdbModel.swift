import ADBKit
import Combine
import Foundation
import Network
import SwiftUI
import UIKit

@MainActor
final class AdbModel: ObservableObject {
    lazy var connectionStore = ConnectionStore(model: self)
    lazy var fileStore = FileStore(model: self)
    lazy var appStore = AppStore(model: self)
    lazy var logcatStore = LogcatStore(model: self)
    lazy var transferStore = TransferStore(model: self)
    private var storeCancellables = Set<AnyCancellable>()

    // MARK: - 共享界面/终端状态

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
    @Published var busy = false
    /// 截图/录屏这种"一键"操作的结果，必须当场告诉用户，不能只写进日志页
    @Published var notice: AppNotice?
    @Published var showPairing = false { didSet { if showPairing { closeOtherSheets(except: "pairing") } } }
    @Published var showRecordOptions = false { didSet { if showRecordOptions { closeOtherSheets(except: "record") } } }
    @Published var showInstallOptions = false { didSet { if showInstallOptions { closeOtherSheets(except: "install") } } }
    /// 选文件的目的。SwiftUI 同一个视图上挂多个 .fileImporter 会互相压制，
    /// 只有最后一个生效——这就是"装 APK 点了没反应"的根因。三个入口合并成一个 picker。
    enum PickerIntent { case installApk, uploadFile, uploadFolder }
    @Published var pickerIntent: PickerIntent?
    /// 回调里 read 这个，避免 dismiss 时 pickerIntent 已被置空
    private(set) var pendingPicker: PickerIntent?
    /// 二维码 sheet 的开关在视图层（@State），模型通过这个回调把它关掉
    var closeQRPairing: (() -> Void)?
    var qrPairingOpen: (() -> Bool)?
    @Published var showNewDir = false
    @Published var showLocalFiles = false

    // MARK: - 设备/录屏状态

    @Published var screenshot: UIImage?
    @Published var recordedVideo: URL?
    @Published var recording = false
    @Published var recordSeconds = 30
    @Published var recordResolution = "native"
    @Published var recordBitrate = 4
    var recordTask: Task<Void, Never>?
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
    @Published var touchLog: String?
    @Published var statusRows: [StatusRow] = []
    @Published var processes: [ProcessRow] = []
    @Published var processQuery = ""
    @Published var stayAwake = false
    /// 性能快照（CPU / 内存 / 存储 / 电量 / 温度）
    @Published var perf: [String: String] = [:]
    @Published var perfLoading = false

    init() {
        shellHistory = UserDefaults.standard.stringArray(forKey: "adb.shellHistory") ?? []
        let stores: [ObservableObjectPublisher] = [
            connectionStore.objectWillChange,
            fileStore.objectWillChange,
            appStore.objectWillChange,
            logcatStore.objectWillChange,
            transferStore.objectWillChange
        ]
        for publisher in stores {
            publisher.sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &storeCancellables)
        }
        // 上次若在投屏中被杀进程，Documents 里可能留了导出的私钥副本，启动先清掉
        removeMirrorIdentityFiles()
    }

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

    func clearPendingPicker() { pendingPicker = nil }

    // MARK: - 领域 Store 转发

    var discovered: [DiscoveredDevice] { get { connectionStore.discovered } set { connectionStore.discovered = newValue } }
    var connectedHost: String? { get { connectionStore.connectedHost } set { connectionStore.connectedHost = newValue } }
    var connectedPort: UInt16 { get { connectionStore.connectedPort } set { connectionStore.connectedPort = newValue } }
    var info: [String: String] { get { connectionStore.info } set { connectionStore.info = newValue } }
    var lastError: String? { get { connectionStore.lastError } set { connectionStore.lastError = newValue } }
    var identityMismatchHost: String? { get { connectionStore.identityMismatchHost } set { connectionStore.identityMismatchHost = newValue } }
    var discoveryNotice: String? { get { connectionStore.discoveryNotice } set { connectionStore.discoveryNotice = newValue } }
    var pairingNotice: String? { get { connectionStore.pairingNotice } set { connectionStore.pairingNotice = newValue } }
    var history: [PairRecord] { get { connectionStore.history } set { connectionStore.history = newValue } }
    var probedHosts: [String] { get { connectionStore.probedHosts } set { connectionStore.probedHosts = newValue } }
    var portScanDone: Bool { get { connectionStore.portScanDone } set { connectionStore.portScanDone = newValue } }
    var autoReconnect: Bool { get { connectionStore.autoReconnect } set { connectionStore.autoReconnect = newValue } }
    var autoConnectTried: Bool { get { connectionStore.autoConnectTried } set { connectionStore.autoConnectTried = newValue } }
    var autoConnectLastAttempt: Date? { get { connectionStore.autoConnectLastAttempt } set { connectionStore.autoConnectLastAttempt = newValue } }
    var autoConnectSuppressed: Bool { get { connectionStore.autoConnectSuppressed } set { connectionStore.autoConnectSuppressed = newValue } }
    var client: ADBClient? { get { connectionStore.client } set { connectionStore.client = newValue } }
    var lastPortScanAt: Date? { get { connectionStore.lastPortScanAt } set { connectionStore.lastPortScanAt = newValue } }

    var files: [FileEntry] { get { fileStore.files } set { fileStore.files = newValue } }
    var currentPath: String { get { fileStore.currentPath } set { fileStore.currentPath = newValue } }
    var fileQuery: String { get { fileStore.fileQuery } set { fileStore.fileQuery = newValue } }
    var fileSort: FileSortMode { get { fileStore.fileSort } set { fileStore.fileSort = newValue } }
    var thumbnails: [String: UIImage] { get { fileStore.thumbnails } set { fileStore.thumbnails = newValue } }
    var thumbnailOrder: [String] { get { fileStore.thumbnailOrder } set { fileStore.thumbnailOrder = newValue } }
    var localFiles: [FileEntry] { get { fileStore.localFiles } set { fileStore.localFiles = newValue } }
    var renameTarget: FileEntry? { get { fileStore.renameTarget } set { fileStore.renameTarget = newValue } }

    var packages: [String] { get { appStore.packages } set { appStore.packages = newValue } }
    var showSystemApps: Bool { get { appStore.showSystemApps } set { appStore.showSystemApps = newValue } }
    var disabledPackages: Set<String> { get { appStore.disabledPackages } set { appStore.disabledPackages = newValue } }
    var recentFrozen: [String] { get { appStore.recentFrozen } set { appStore.recentFrozen = newValue } }
    var homePackage: String? { get { appStore.homePackage } set { appStore.homePackage = newValue } }
    var packageQuery: String { get { appStore.packageQuery } set { appStore.packageQuery = newValue } }
    var selectedPackages: Set<String> { get { appStore.selectedPackages } set { appStore.selectedPackages = newValue } }
    var batchMode: Bool { get { appStore.batchMode } set { appStore.batchMode = newValue } }
    var appDetail: AppDetail? { get { appStore.appDetail } set { appStore.appDetail = newValue } }
    var detailLoading: Bool { get { appStore.detailLoading } set { appStore.detailLoading = newValue } }
    var exportNotice: String? { get { appStore.exportNotice } set { appStore.exportNotice = newValue } }
    var exportingPackage: String? { get { appStore.exportingPackage } set { appStore.exportingPackage = newValue } }
    var installName: String? { get { appStore.installName } set { appStore.installName = newValue } }
    var installTask: Task<Void, Never>? { get { appStore.installTask } set { appStore.installTask = newValue } }
    var installDowngrade: Bool { get { appStore.installDowngrade } set { appStore.installDowngrade = newValue } }
    var installTest: Bool { get { appStore.installTest } set { appStore.installTest = newValue } }
    var installGrant: Bool { get { appStore.installGrant } set { appStore.installGrant = newValue } }
    var installLaunch: Bool { get { appStore.installLaunch } set { appStore.installLaunch = newValue } }

    var logcatOn: Bool { get { logcatStore.logcatOn } set { logcatStore.logcatOn = newValue } }
    var logcatLines: [LogcatLine] { get { logcatStore.logcatLines } set { logcatStore.logcatLines = newValue } }
    var logcatQuery: String { get { logcatStore.logcatQuery } set { logcatStore.logcatQuery = newValue } }
    var logcatLevel: String { get { logcatStore.logcatLevel } set { logcatStore.logcatLevel = newValue } }
    var logcatExportURL: URL? { get { logcatStore.logcatExportURL } set { logcatStore.logcatExportURL = newValue } }
    var filteredLogcat: [LogcatLine] { logcatStore.filteredLogcat }

    var downloadingName: String? { get { transferStore.downloadingName } set { transferStore.downloadingName = newValue } }
    var downloadTask: Task<Void, Never>? { get { transferStore.downloadTask } set { transferStore.downloadTask = newValue } }
    var downloadPercent: Double { get { transferStore.downloadPercent } set { transferStore.downloadPercent = newValue } }
    var downloadResult: URL? { get { transferStore.downloadResult } set { transferStore.downloadResult = newValue } }
    var showDownloadShare: Bool { get { transferStore.showDownloadShare } set { transferStore.showDownloadShare = newValue } }
    var previewTarget: FilePreviewTarget? { get { transferStore.previewTarget } set { transferStore.previewTarget = newValue } }
    var previewBusyName: String? { get { transferStore.previewBusyName } set { transferStore.previewBusyName = newValue } }
    var previewPercent: Double { get { transferStore.previewPercent } set { transferStore.previewPercent = newValue } }
    var previewTempURL: URL? { get { transferStore.previewTempURL } set { transferStore.previewTempURL = newValue } }
    var previewTask: Task<Void, Never>? { get { transferStore.previewTask } set { transferStore.previewTask = newValue } }
    var uploadingName: String? { get { transferStore.uploadingName } set { transferStore.uploadingName = newValue } }
    var uploadPercent: Double { get { transferStore.uploadPercent } set { transferStore.uploadPercent = newValue } }
    var uploadTask: Task<Void, Never>? { get { transferStore.uploadTask } set { transferStore.uploadTask = newValue } }

    // MARK: - 连接/配对转发

    func startDiscovery() { connectionStore.startDiscovery() }
    func refreshNetworkState() { connectionStore.refreshNetworkState() }
    func stopDiscovery() { connectionStore.stopDiscovery() }
    func connect(host rawHost: String, port: UInt16 = 5555) async { await connectionStore.connect(host: rawHost, port: port) }
    func pair(host: String, port: UInt16, code: String) async { await connectionStore.pair(host: host, port: port, code: code) }
    func disconnect(userInitiated: Bool = false) { connectionStore.disconnect(userInitiated: userInitiated) }
    func loadHistory() { connectionStore.loadHistory() }
    func recordHistory(host rawHost: String, port: UInt16, name: String,
                       serial: String? = nil, mdnsName: String? = nil) {
        connectionStore.recordHistory(host: rawHost, port: port, name: name, serial: serial, mdnsName: mdnsName)
    }
    func forgetHistory(_ record: PairRecord) { connectionStore.forgetHistory(record) }
    func startPortScan(port: UInt16 = 5555, force: Bool = false) { connectionStore.startPortScan(port: port, force: force) }
    func stopPortScan() { connectionStore.stopPortScan() }
    func autoConnectAfterDiscovery(attempts: Int = 1, delay: TimeInterval = 2.5) async {
        await connectionStore.autoConnectAfterDiscovery(attempts: attempts, delay: delay)
    }
    func tryAutoConnect(extraHosts: [String]) async { await connectionStore.tryAutoConnect(extraHosts: extraHosts) }
    func prepareMirrorIdentity() throws { try connectionStore.prepareMirrorIdentity() }
    func removeMirrorIdentityFiles() { connectionStore.removeMirrorIdentityFiles() }
    func clearPairingData() throws { try connectionStore.clearPairingData() }

    // MARK: - 文件转发

    func browse(path: String) async { await fileStore.browse(path: path) }
    func createDirectory(name: String) async { await fileStore.createDirectory(name: name) }
    func renameEntry(_ entry: FileEntry, to newName: String) async { await fileStore.renameEntry(entry, to: newName) }
    func deleteEntry(_ entry: FileEntry) async { await fileStore.deleteEntry(entry) }
    func filteredFiles() -> [FileEntry] { fileStore.filteredFiles() }
    func loadThumbnail(_ entry: FileEntry) async { await fileStore.loadThumbnail(entry) }
    func joined(_ parent: String, _ child: String) -> String { fileStore.joined(parent, child) }
    func uniqueDestination(dir: URL, name: String) -> URL { fileStore.uniqueDestination(dir: dir, name: name) }
    func parentDir(_ path: String) -> String { fileStore.parentDir(path) }
    func loadLocalFiles() { fileStore.loadLocalFiles() }
    func deleteLocalFile(_ entry: FileEntry) { fileStore.deleteLocalFile(entry) }
    func previewLocalFile(_ entry: FileEntry) -> FilePreviewTarget? { fileStore.previewLocalFile(entry) }

    // MARK: - 应用转发

    func loadPackages() async { await appStore.loadPackages() }
    func toggleSystemApps() async { await appStore.toggleSystemApps() }
    func uninstall(_ package: String) async { await appStore.uninstall(package) }
    func exportApk(_ package: String) async { await appStore.exportApk(package) }
    func exportSelected(_ packages: [String]) async { await appStore.exportSelected(packages) }
    func installApkWithOptions(_ localURL: URL) async { await appStore.installApkWithOptions(localURL) }
    func installApkMultipleWithOptions(_ localURLs: [URL]) async { await appStore.installApkMultipleWithOptions(localURLs) }
    func toggleSelection(_ package: String) { appStore.toggleSelection(package) }
    func uninstallSelected(_ packages: [String]) async { await appStore.uninstallSelected(packages) }
    func freezeRefusalReason(for package: String) -> String? { appStore.freezeRefusalReason(for: package) }
    func loadDisabledPackages() async { await appStore.loadDisabledPackages() }
    func setAppEnabled(_ package: String, enabled: Bool) async -> String? {
        await appStore.setAppEnabled(package, enabled: enabled)
    }
    func freezePackages(_ packages: [String]) async { await appStore.freezePackages(packages) }
    func restorePackages(_ packages: [String]) async { await appStore.restorePackages(packages) }
    func loadAppDetail(_ package: String, force: Bool = false) async {
        await appStore.loadAppDetail(package, force: force)
    }
    func setRuntimePermission(_ permission: String, granted: Bool, package: String) async -> String? {
        await appStore.setRuntimePermission(permission, granted: granted, package: package)
    }
    func setAppSuspended(_ package: String, suspended: Bool) async -> String? {
        await appStore.setAppSuspended(package, suspended: suspended)
    }
    func clearAppCache(_ package: String) async -> String? { await appStore.clearAppCache(package) }

    // MARK: - 日志转发

    func toggleLogcat() async { await logcatStore.toggleLogcat() }
    func stopLogcat() { logcatStore.stopLogcat() }
    func clearLogcat() { logcatStore.clearLogcat() }
    func exportLogcat() { logcatStore.exportLogcat() }
    func exportAllLogcat() { logcatStore.exportAllLogcat() }

    // MARK: - 传输/预览转发

    func startDownload(_ entry: FileEntry) { transferStore.startDownload(entry) }
    func cancelDownload() { transferStore.cancelDownload() }
    func startDownloadToAlbum(_ entry: FileEntry) { transferStore.startDownloadToAlbum(entry) }
    func downloadAndSaveToAlbum(_ entry: FileEntry) async { await transferStore.downloadAndSaveToAlbum(entry) }
    func downloadFile(_ entry: FileEntry) async { await transferStore.downloadFile(entry) }
    func saveDownloadToAlbum(_ url: URL) async { await transferStore.saveDownloadToAlbum(url) }
    func startUpload(_ url: URL, folder: Bool = false) { transferStore.startUpload(url, folder: folder) }
    func cancelUpload() { transferStore.cancelUpload() }
    func uploadFile(localURL: URL) async { await transferStore.uploadFile(localURL: localURL) }
    func uploadFolder(localURL: URL) async { await transferStore.uploadFolder(localURL: localURL) }
    func startPreview(_ entry: FileEntry) { transferStore.startPreview(entry) }
    func cancelPreview() { transferStore.cancelPreview() }
    func preview(_ entry: FileEntry) async { await transferStore.preview(entry) }
    func loadPreviewImage(_ entry: FileEntry) async -> UIImage? { await transferStore.loadPreviewImage(entry) }

    // MARK: - 静态工具/兼容入口

    nonisolated static func clearPairedDevicePin(host: String) throws {
        try ConnectionStore.clearPairedDevicePin(host: host)
    }

    @discardableResult
    func clearStaleServerPin(host: String) -> Bool {
        connectionStore.clearStaleServerPin(host: host)
    }

    nonisolated static func sanitizedIdentity(_ value: String?) -> String? {
        ConnectionStore.sanitizedIdentity(value)
    }

    nonisolated static func normalizedHost(_ host: String) -> String {
        ConnectionStore.normalizedHost(host)
    }

    nonisolated static func isUnroutableHost(_ host: String) -> Bool {
        ConnectionStore.isUnroutableHost(host)
    }

    nonisolated static func isSpecialPermission(_ name: String) -> Bool {
        AppStore.isSpecialPermission(name)
    }

    // MARK: - 终端/Shell

    func clearConsole() { lines.removeAll() }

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
        do {
            _ = try await client.shell("input keyevent \(code)")
        } catch {
            append("发送按键失败：\(error.localizedDescription)")
        }
    }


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
}
