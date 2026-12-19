import Foundation
import SwiftUI
import UIKit

// MARK: - AirPrint / IPP 打印
//
// 发现：Bonjour 浏览 _ipp._tcp / _ipps._tcp / _printer._tcp / _pdl-datastream._tcp，
// 列出局域网打印机；实际出纸走系统 UIPrintInteractionController（AirPrint），
// 不自研 IPP 协议。系统面板自己会再次找打印机并处理驱动、纸张和份数。

struct AirPrintPrinter: Identifiable, Hashable {
    let id: String
    let name: String
    let ip: String
    let port: Int
    let type: String
    let detail: String

    var endpoint: String {
        guard !ip.isEmpty else { return "地址未解析" }
        return port > 0 ? "\(ip):\(port)" : ip
    }

    var kindLabel: String {
        let lower = type.lowercased()
        if lower.contains("_ipps") { return "AirPrint / IPPS" }
        if lower.contains("_ipp") { return "AirPrint / IPP" }
        if lower.contains("_pdl-datastream") { return "PDL / 9100" }
        return "打印服务"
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
    @Published var localFiles: [URL] = []
    @Published var selectedURL: URL?
    @Published var selectedKind: PrintFileKind?
    @Published var selectedText: String?
    @Published var error: String?
    @Published var notice: String?
    @Published var printing = false

    private var scanTask: Task<Void, Never>?
    private var ownedTempDir: URL?

    func startScan() {
        stopScan()
        scanning = true
        scanned = false
        scanMessage = nil
        printers = []
        scanTask = Task { [weak self] in
            let result = await BonjourHarvest.scan(
                timeout: 2.8, types: Self.printerTypes, maxServices: 100)
            guard !Task.isCancelled, let self else { return }
            self.apply(result)
        }
    }

    func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        scanning = false
    }

    private func apply(_ result: BonjourScanResult) {
        scanning = false
        scanned = true
        if result.denied {
            scanMessage = "本地网络权限被拒绝，无法自动发现打印机；仍可使用系统打印面板。"
        }
        var seen: Set<String> = []
        var list: [AirPrintPrinter] = []
        for record in result.services {
            let ip = record.addresses.first ?? ""
            let key = "\(record.type.lowercased())|\(record.name.lowercased())|\(ip)|\(record.port)"
            guard seen.insert(key).inserted else { continue }
            let details = [record.type, ip.isEmpty ? "" : "\(ip):\(record.port)"]
                .filter { !$0.isEmpty }.joined(separator: " · ")
            list.append(AirPrintPrinter(
                id: key,
                name: record.name,
                ip: ip,
                port: record.port,
                type: record.type,
                detail: details))
        }
        printers = list.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        if list.isEmpty && !result.denied {
            scanMessage = "没有发现广播 AirPrint/IPP 的打印机；系统打印面板仍可手动查找。"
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
