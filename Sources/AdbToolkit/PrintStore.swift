import ADBKit
import Foundation
import SwiftUI
import UIKit

// MARK: - AirPrint / IPP 打印
//
// 发现三路按 IP 归并：Bonjour（_ipp/_ipps/_printer/_pdl-datastream）、
// WS-Discovery 单播 Probe（复用 SmbDiscovery 的 Probe/元数据机制，WSD 打印机类型）、
// 子网 TCP 631 端口扫描；名称优先级 WSD 元数据 > Bonjour > 反向 DNS > IP。
// 实际出纸走系统 UIPrintInteractionController（AirPrint），不自研 IPP 协议。

struct AirPrintPrinter: Identifiable, Hashable {
    let id: String
    let name: String
    let ip: String
    let port: Int
    let type: String
    let detail: String
    /// 非 nil 表示这是通过 SMB 共享类型枚举到的打印队列（不是 AirPrint 队列）。
    var smbShare: String? = nil

    var endpoint: String {
        guard !ip.isEmpty else { return "地址未解析" }
        if let smbShare { return "\(ip):445 · \(smbShare)" }
        return port > 0 ? "\(ip):\(port)" : ip
    }

    var kindLabel: String {
        if smbShare != nil { return "SMB 共享打印机" }
        let lower = type.lowercased()
        if lower.contains("_ipps") { return "AirPrint / IPPS" }
        if lower.contains("_ipp") { return "AirPrint / IPP" }
        if lower.contains("_pdl-datastream") || lower.contains("tcp 9100") {
            return "RAW / 9100"
        }
        if lower.contains("_printer") || lower.contains("tcp 515") {
            return "LPD / 515"
        }
        if lower.contains("wsd") { return "WSD 打印机" }
        if lower.contains("tcp 631") || lower.contains("631") { return "IPP / 631" }
        return "打印服务"
    }
}

/// 打印机显示名清洗：允许空格（"HP LaserJet Pro"），拒绝空串、IP、控制字符。
enum PrinterDisplayName {
    static func clean(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let text = raw.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !text.isEmpty, text.count <= 128 else { return nil }
        guard !SmbDiscoveredName.isIPv4(text) else { return nil }
        let lower = text.lowercased()
        if lower == "localhost" || lower == "unknown" || lower == "*" { return nil }
        guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            return nil
        }
        return text
    }
}

enum PrintFileKind {
    case pdf
    case image
    case text

    static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "heic", "heif", "gif", "bmp", "tiff", "tif",
    ]
    static let textExtensions: Set<String> = [
        "txt", "text", "log", "md", "json", "xml", "csv", "ini", "cfg",
        "conf", "config", "yaml", "yml", "sh", "html", "htm", "rtf", "plist",
    ]

    static func of(_ url: URL) -> PrintFileKind? {
        switch url.pathExtension.lowercased() {
        case "pdf": return .pdf
        case let ext where imageExtensions.contains(ext): return .image
        case let ext where textExtensions.contains(ext): return .text
        default: return nil
        }
    }
}

@MainActor
final class PrintStore: ObservableObject {
    static let printerTypes = [
        "_ipp._tcp.", "_ipps._tcp.", "_printer._tcp.", "_pdl-datastream._tcp.",
    ]

    @Published var printers: [AirPrintPrinter] = []
    @Published var scanning = false
    @Published var scanned = false
    @Published var scanMessage: String?
    @Published var selectedPrinterID: String?
    @Published var localFiles: [URL] = []
    @Published var selectedURL: URL?
    @Published var selectedKind: PrintFileKind?
    @Published var selectedText: String?
    @Published var error: String?
    @Published var notice: String?
    @Published var printing = false

    private var scanTask: Task<Void, Never>?
    private var scanGeneration = GenerationCounter()
    private var scanCancel: SmbCancelBox?
    private var ownedTempDir: URL?

    private struct MergeEntry {
        var wsdName: String?
        var bonjourName: String?
        var bonjourPort = 0
        var reverseName: String?
        var has631 = false
        var has9100 = false
        var has515 = false
        var sources: [String] = []

        mutating func addSource(_ source: String) {
            if !sources.contains(source) { sources.append(source) }
        }

        mutating func addSources(_ values: [String]) {
            for value in values { addSource(value) }
        }
    }

    func startScan() {
        stopScan()
        scanning = true
        scanned = false
        scanMessage = nil
        printers = []
        selectedPrinterID = nil
        let generation = scanGeneration.next()
        let cancel = SmbCancelBox()
        scanCancel = cancel
        scanTask = Task { [weak self] in
            await self?.runScan(generation: generation, cancel: cancel)
        }
    }

    func stopScan() {
        let wasScanning = scanning
        scanGeneration.invalidate()
        scanCancel?.cancel()
        scanCancel = nil
        scanTask?.cancel()
        scanTask = nil
        scanning = false
        if wasScanning {
            scanned = true
            if scanMessage == nil && printers.isEmpty {
                scanMessage = "扫描已停止"
            }
        }
    }

    private func runScan(generation: Int, cancel: SmbCancelBox) async {
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        guard let iface = NetworkInfo.wifi() else {
            finish(generation: generation,
                   message: "未连接 Wi-Fi，无法自动发现打印机；仍可在系统打印面板里手动查找。")
            return
        }
        let hosts = NetworkInfo.hosts(for: iface, cap: 1022)
        let broadcasts = NetBIOSResolver.broadcastAddresses(ip: iface.ip, mask: iface.mask)

        async let bonjourTask = BonjourHarvest.scan(
            timeout: 2.8, types: Self.printerTypes, maxServices: 100)
        async let wsdTask = WSDiscovery.discoverResult(
            hosts: hosts, interfaceIP: iface.ip, broadcasts: broadcasts,
            types: WSDiscovery.printerType, preferPrinterName: true,
            timeout: 1.8, isCancelled: { cancel.isCancelled })
        async let portScanTask = PortProbe.scanPorts(
            hosts: hosts, ports: [631, 9100, 515, 445],
            timeout: 0.85, concurrency: 128,
            isCancelled: { cancel.isCancelled })

        // 445 扫完就开始枚举 SMB 打印队列，和 Bonjour 收尾并行。
        let portScan = await portScanTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        let port445 = (portScan[445] ?? []).sorted()
        let smbTask = Task {
            await SmbPrinterFinder.findPrinters(
                hosts: port445, timeout: 2.0, concurrency: 6,
                isCancelled: { cancel.isCancelled })
        }

        let bonjour = await bonjourTask
        let wsd = await wsdTask
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        let port631 = (portScan[631] ?? []).sorted()
        let port9100 = (portScan[9100] ?? []).sorted()
        let port515 = (portScan[515] ?? []).sorted()

        var entries: [String: MergeEntry] = [:]
        var unresolved: [AirPrintPrinter] = []

        for record in bonjour.services {
            let txtModel = BonjourTXT.model(from: record.txt)
            let name = PrinterDisplayName.clean(record.name)
                ?? txtModel.flatMap { PrinterDisplayName.clean($0) }
            let ips = record.addresses.filter { SmbDiscoveredName.isIPv4($0) }
            if ips.isEmpty {
                let display = name ?? "未命名打印机"
                let key = "bonjour:\(record.type.lowercased())|\(display.lowercased())|\(record.port)"
                let detail = ([record.type, "地址未解析"] + BonjourTXT.summary(from: record.txt))
                    .joined(separator: " · ")
                unresolved.append(AirPrintPrinter(
                    id: key, name: display, ip: "", port: record.port,
                    type: record.type, detail: detail))
                continue
            }
            for ip in ips {
                var entry = entries[ip] ?? MergeEntry()
                if entry.bonjourName == nil, let name { entry.bonjourName = name }
                if entry.bonjourPort == 0, record.port > 0 { entry.bonjourPort = record.port }
                entry.addSource("Bonjour \(record.type)")
                entry.addSources(BonjourTXT.summary(from: record.txt))
                entries[ip] = entry
            }
        }

        for ip in wsd.ips {
            guard SmbDiscoveredName.isIPv4(ip) else { continue }
            var entry = entries[ip] ?? MergeEntry()
            if entry.wsdName == nil, let name = PrinterDisplayName.clean(wsd.names[ip]) {
                entry.wsdName = name
            }
            entry.addSource("WSD")
            entries[ip] = entry
        }

        for ip in port631 where SmbDiscoveredName.isIPv4(ip) {
            var entry = entries[ip] ?? MergeEntry()
            entry.has631 = true
            entry.addSource("TCP 631")
            entries[ip] = entry
        }
        for ip in port9100 where SmbDiscoveredName.isIPv4(ip) {
            var entry = entries[ip] ?? MergeEntry()
            entry.has9100 = true
            entry.addSource("TCP 9100")
            entries[ip] = entry
        }
        for ip in port515 where SmbDiscoveredName.isIPv4(ip) {
            var entry = entries[ip] ?? MergeEntry()
            entry.has515 = true
            entry.addSource("TCP 515")
            entries[ip] = entry
        }

        let needDNS = entries.filter {
            $0.value.wsdName == nil && $0.value.bonjourName == nil
        }.map(\.key)
        if !needDNS.isEmpty {
            let dns = await ReverseDNS.lookup(
                hosts: needDNS, timeout: 0.45, concurrency: 16,
                isCancelled: { cancel.isCancelled })
            guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
            for (ip, raw) in dns {
                guard var entry = entries[ip] else { continue }
                if entry.reverseName == nil {
                    entry.reverseName = PrinterDisplayName.clean(raw)
                    entries[ip] = entry
                }
            }
        }

        var list: [AirPrintPrinter] = unresolved
        for (ip, entry) in entries {
            let name = [entry.wsdName, entry.bonjourName, entry.reverseName]
                .compactMap { $0 }
                .first ?? ip
            let port: Int
            if entry.bonjourPort > 0 {
                port = entry.bonjourPort
            } else if entry.has631 {
                port = 631
            } else if entry.has9100 {
                port = 9100
            } else if entry.has515 {
                port = 515
            } else {
                port = 0
            }
            let type = entry.sources.isEmpty ? "打印机" : entry.sources.joined(separator: " · ")
            let endpoint = port > 0 ? "\(ip):\(port)" : ip
            let detail = [type, endpoint].joined(separator: " · ")
            list.append(AirPrintPrinter(
                id: ip, name: name.isEmpty ? ip : name, ip: ip,
                port: port, type: type, detail: detail))
        }

        let smbPrinters = await smbTask.value
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        for share in smbPrinters {
            let name = share.displayName
            let type = "SMB 共享打印机"
            let detail = [type, "\(share.host):445", share.shareName,
                          share.comment.trimmingCharacters(in: .whitespacesAndNewlines)]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            list.append(AirPrintPrinter(
                id: "smb:\(share.host):\(share.shareName.lowercased())",
                name: name.isEmpty ? share.shareName : name,
                ip: share.host, port: 445, type: type, detail: detail,
                smbShare: share.shareName))
        }

        list.sort { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            if order != .orderedSame { return order == .orderedAscending }
            return lhs.ip.localizedStandardCompare(rhs.ip) == .orderedAscending
        }
        guard scanGeneration.isCurrent(generation), !cancel.isCancelled else { return }
        apply(list, denied: bonjour.denied)
    }

    private func finish(generation: Int, message: String?) {
        guard scanGeneration.isCurrent(generation) else { return }
        scanning = false
        scanned = true
        if let message { scanMessage = message }
    }

    private func apply(_ list: [AirPrintPrinter], denied: Bool) {
        scanning = false
        scanned = true
        printers = list
        if let selectedPrinterID, !list.contains(where: { $0.id == selectedPrinterID }) {
            self.selectedPrinterID = nil
        }
        if denied {
            scanMessage = "本地网络权限被拒绝，无法自动发现打印机；仍可在系统打印面板里手动查找。"
        } else if list.isEmpty {
            scanMessage = "没有发现局域网打印机（已试 Bonjour、WSD 单播探测、631/9100/515 端口扫描和 SMB 共享打印机枚举）；系统打印面板仍可手动查找。"
        } else {
            scanMessage = nil
        }
    }

    func loadLocalFiles() {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: AppDirs.documents,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles])) ?? []
        localFiles = urls.filter { PrintFileKind.of($0) != nil }
            .sorted { lhs, rhs in
                let ld = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                let rd = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? .distantPast
                return ld > rd
            }
    }

    /// 外部文件先复制到临时目录再打印；App Documents 里的文件直接用。
    func select(url source: URL) {
        clearSelection()
        error = nil
        notice = nil
        guard let kind = PrintFileKind.of(source) else {
            error = "暂不支持直接打印「\(source.lastPathComponent)」。目前支持 PDF、图片（JPG/PNG/HEIC 等）和纯文本；其他格式请先转成 PDF。"
            return
        }
        var url = source
        let docsPath = AppDirs.documents.standardizedFileURL.path
        if !source.standardizedFileURL.path.hasPrefix(docsPath + "/") {
            let accessed = source.startAccessingSecurityScopedResource()
            defer { if accessed { source.stopAccessingSecurityScopedResource() } }
            let dir = FileManager.default.temporaryDirectory
                .appendingPathComponent("print-\(UUID().uuidString)", isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let dest = dir.appendingPathComponent(
                    SmbStore.sanitizedFileName(source.lastPathComponent))
                try FileManager.default.copyItem(at: source, to: dest)
                ownedTempDir = dir
                url = dest
            } catch {
                self.error = "无法读取所选文件：\(error.localizedDescription)"
                return
            }
        }
        switch kind {
        case .pdf:
            break
        case .image:
            guard UIImage(contentsOfFile: url.path) != nil else {
                error = "图片无法解码，换一张图片或先转成 PDF。"
                clearSelection()
                return
            }
        case .text:
            do {
                selectedText = try Self.readText(url)
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription
                    ?? "文本文件读取失败：\(error.localizedDescription)"
                clearSelection()
                return
            }
        }
        selectedURL = url
        selectedKind = kind
    }

    func clearSelection() {
        selectedURL = nil
        selectedKind = nil
        selectedText = nil
        if let dir = ownedTempDir {
            try? FileManager.default.removeItem(at: dir)
            ownedTempDir = nil
        }
    }

    func cleanup() {
        stopScan()
        clearSelection()
    }

    private static func readText(_ url: URL) throws -> String {
        let maxBytes = 2 * 1024 * 1024
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maxBytes) ?? Data()
        guard !data.isEmpty else { return "" }
        if data.prefix(8192).contains(0) {
            throw PrintError.binary
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        let gb = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(
                CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
        if let text = String(data: data, encoding: gb) { return text }
        return String(decoding: data, as: UTF8.self)
    }

    /// 列表点选打印机：已选文件时直接打开系统打印面板；未选文件时提示先选文件。
    func choosePrinter(_ printer: AirPrintPrinter, completion: @escaping (String) -> Void) {
        selectedPrinterID = printer.id
        notice = nil
        if printer.smbShare != nil {
            let message = "已列出 SMB 共享打印机 \(printer.name)（\(printer.ip)），但 iOS 系统打印面板不能直接向 SMB 打印队列出纸；请在电脑端发布 AirPrint 队列后再从系统面板选择。"
            notice = message
            completion(message)
            return
        }
        guard selectedURL != nil else {
            notice = "已选 \(printer.name)（\(printer.endpoint)）；请先在上面选择要打印的文件"
            return
        }
        printSelected(completion: completion)
    }

    func printSelected(completion: @escaping (String) -> Void) {
        guard let url = selectedURL, let kind = selectedKind else {
            completion("先选择要打印的文件")
            return
        }
        guard !printing else { return }
        printing = true
        notice = nil
        Task { @MainActor [weak self] in
            defer { self?.printing = false }
            do {
                try AirPrintPresenter.present(
                    url: url, kind: kind, text: selectedText)
                let message = "已打开系统打印面板"
                self?.notice = message
                completion(message)
            } catch {
                let text = (error as? LocalizedError)?.errorDescription
                    ?? error.localizedDescription
                self?.error = text
                completion(text)
            }
        }
    }
}

enum PrintError: LocalizedError {
    case binary
    case cannotPresent
    case imageDecode
    case printFailed(String)

    var errorDescription: String? {
        switch self {
        case .binary:
            return "这个文件看起来是二进制，不能按纯文本打印；请转成 PDF 后再打印。"
        case .cannotPresent:
            return "当前界面无法打开系统打印面板，请稍后重试。"
        case .imageDecode:
            return "图片无法解码，换一张图片或先转成 PDF。"
        case .printFailed(let detail):
            return "打印没有完成：\(detail)"
        }
    }
}

/// 调用系统 AirPrint 面板。系统面板负责最终选择打印机、份数、双面和纸张。
@MainActor
enum AirPrintPresenter {
    static func present(url: URL, kind: PrintFileKind, text: String?) throws {
        guard UIPrintInteractionController.isPrintingAvailable else {
            throw PrintError.printFailed("此设备未启用 AirPrint 打印服务")
        }
        guard let vc = topViewController() else {
            throw PrintError.cannotPresent
        }
        let controller = UIPrintInteractionController.shared
        controller.printingItem = nil
        controller.printFormatter = nil

        switch kind {
        case .pdf:
            controller.printingItem = url
        case .image:
            guard let image = UIImage(contentsOfFile: url.path) else {
                throw PrintError.imageDecode
            }
            controller.printingItem = image
        case .text:
            let body = text ?? ""
            let formatter = UISimpleTextPrintFormatter(text: body.isEmpty ? "（空文件）" : body)
            formatter.perPageContentInsets = UIEdgeInsets(top: 36, left: 36, bottom: 36, right: 36)
            controller.printFormatter = formatter
        }

        let info = UIPrintInfo(dictionary: nil)
        info.jobName = url.deletingPathExtension().lastPathComponent
        info.outputType = .general
        info.orientation = .portrait
        controller.printInfo = info
        controller.showsPageRange = true

        controller.present(from: vc.view.bounds, in: vc.view, animated: true) {
            _, completed, error in
            if let error {
                // 弹面板成功后再回报错误；调用方已经退出 Task，不在这里改状态。
                DispatchQueue.main.async {
                    NotificationCenter.default.post(
                        name: .airPrintFailed, object: nil,
                        userInfo: ["message": error.localizedDescription])
                }
            } else if !completed {
                // 用户取消，无需提示。
            }
        }
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
        let windows = scenes.flatMap(\.windows)
        guard let window = windows.first(where: \.isKeyWindow) ?? windows.first else {
            return nil
        }
        var vc = window.rootViewController
        while let presented = vc?.presentedViewController {
            vc = presented
        }
        return vc
    }
}

extension Notification.Name {
    static let airPrintFailed = Notification.Name("AdbToolkit.airPrintFailed")
}
