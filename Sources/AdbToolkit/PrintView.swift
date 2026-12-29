import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 打印入口（系统原生）
//
// 局域网打印机发现（Bonjour + WSD + 631/9100/515 端口 + SMB 共享打印队列）
// + 本机/文件 App 选文件 + 系统 AirPrint 面板。

struct PrintSheet: View {
    @StateObject private var store = PrintStore()
    private let initialHost: String
    private let initialPort: Int
    @Environment(\.dismiss) private var dismiss

    @State private var showPicker = false

    init(initialHost: String = "", initialPort: Int = 631) {
        self.initialHost = initialHost
        self.initialPort = initialPort
        _store = StateObject(wrappedValue: PrintStore())
    }

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    fileSection
                    if let notice = store.notice {
                        AppToast(text: notice)
                    }
                    printerSection
                    localFilesSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(AppBackground())
            .navigationTitle("打印")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .font(AppType.label)
                        .foregroundStyle(Color.appAccent)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if store.scanning { store.stopScan() } else { store.startScan() }
                    } label: {
                        Image(systemName: store.scanning ? "stop.circle" : "arrow.clockwise")
                            .foregroundStyle(Color.appAccent)
                    }
                    .accessibilityLabel(store.scanning ? "停止扫描" : "重新扫描打印机")
                }
            }
        }
        .sheet(isPresented: $showPicker) {
            DocumentPicker(allowsMultiple: false, asCopy: true,
                           contentTypes: [.item]) { urls in
                showPicker = false
                if let url = urls.first {
                    store.select(url: url)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .airPrintFailed)) { note in
            store.error = (note.userInfo?["message"] as? String) ?? "打印失败"
        }
        .alert("打印提示", isPresented: Binding(
            get: { store.error != nil },
            set: { if !$0 { store.error = nil } }
        )) {
            Button("好") { store.error = nil }
        } message: {
            Text(store.error ?? "")
        }
        .onAppear {
            store.loadLocalFiles()
            if !store.scanning && !store.scanned { store.startScan() }
        }
        .onDisappear { store.cleanup() }
    }

    // MARK: 文件

    private var fileSection: some View {
        AppGlassSection("打印文件", footer: "支持 PDF、图片和纯文本（前 2 MB）。") {
            VStack(alignment: .leading, spacing: 12) {
                if let url = store.selectedURL, let kind = store.selectedKind {
                    selectedRow(url: url, kind: kind)
                } else {
                    Label("未选择文件", systemImage: "doc")
                        .font(AppType.title)
                        .foregroundStyle(Color.appSecondaryLabel)
                }
                HStack(spacing: 10) {
                    AppButton(title: "选择文件", symbol: "folder") { showPicker = true }
                    Spacer(minLength: 0)
                    AppButton(title: store.printing ? "打开中…" : "打印", symbol: "printer.fill", style: .filled) {
                        store.printSelected { _ in }
                    }
                    .disabled(store.selectedURL == nil || store.printing)
                }
                HStack(spacing: 8) {
                    AppProtocolBadge(title: "AirPrint").fixedSize()
                    Text("在系统面板选择打印机、份数和双面。")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                }
                if !initialHost.isEmpty {
                    Text("请在面板中选择 \(initialHost)\(initialPort == 631 ? "" : ":\(initialPort)")")
                        .font(AppType.label)
                        .foregroundStyle(Color.appLabel)
                }
            }
        }
    }

    private var localFilesSection: some View {
        AppListSection("本机文件") {
            if store.localFiles.isEmpty {
                AppEmptyState(symbol: "folder", title: "暂无可打印文件", hint: "点「选择文件」从系统文件夹导入。")
            } else {
                ForEach(store.localFiles.prefix(12), id: \.path) { url in
                    let selected = store.selectedURL?.path == url.path
                    Button {
                        store.select(url: url)
                    } label: {
                        AppRow(url.lastPathComponent, symbol: symbol(for: url)) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "chevron.right")
                                .foregroundStyle(selected ? Color.appAccent : Color.appSecondaryLabel)
                                .accessibilityHidden(true)
                        }
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
                }
            }
        }
    }

    private func selectedRow(url: URL, kind: PrintFileKind) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol(for: url))
                .font(.system(size: 22))
                .foregroundStyle(Color.appAccent)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent)
                    .font(AppType.body)
                    .foregroundStyle(Color.appLabel)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(selectedSubtitle(url: url, kind: kind))
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
            }
            Spacer(minLength: 8)
            AppTextAction("清除", tint: Color.appError) {
                store.clearSelection()
            }
        }
    }

    private func selectedSubtitle(url: URL, kind: PrintFileKind) -> String {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let kindText: String
        switch kind {
        case .pdf: kindText = "PDF"
        case .image: kindText = "图片"
        case .text: kindText = "文本"
        }
        return "\(kindText) · \(FileFormat.size(UInt64(max(size, 0))))"
    }

    private func symbol(for url: URL) -> String {
        switch PrintFileKind.of(url) {
        case .pdf: return "doc.richtext"
        case .image: return "photo"
        case .text: return "doc.text"
        case .none: return "doc"
        }
    }

    // MARK: 打印机

    private var printerFooter: String? {
        if let message = store.scanMessage, !message.hasPrefix("没有发现局域网打印机"), message != emptyPrinterTitle {
            return message
        }
        return store.printers.isEmpty ? nil : "点按后在系统面板确认。RAW、LPD 和 SMB 仅供查看。"
    }

    private var emptyPrinterTitle: String {
        if !store.scanned { return "还没有扫描" }
        if store.scanMessage == "扫描已停止" { return "扫描已停止" }
        if let message = store.scanMessage, message.contains("Wi-Fi") { return "未连接 Wi-Fi" }
        if let message = store.scanMessage, message.contains("权限") { return "无法扫描局域网" }
        return "没有发现局域网打印机"
    }

    private var printerSection: some View {
        AppListSection("局域网打印机 · \(store.printers.count)", footer: printerFooter) {
            if store.scanning {
                HStack(spacing: 12) {
                    AppStatusBadge(title: "扫描中", tint: .appAccent)
                    AppIndeterminateBar()
                }
                .padding(16)
                .appGlassSurface(cornerRadius: AppShape.large)
            } else if store.printers.isEmpty {
                AppEmptyState(symbol: "printer", title: emptyPrinterTitle,
                              hint: "点右上角重新扫描，或在系统面板中查找。")
            }
            ForEach(store.printers) { printer in
                printerRow(printer)
            }
        }
    }

    private func printerRow(_ printer: AirPrintPrinter) -> some View {
        let selected = store.selectedPrinterID == printer.id
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            store.choosePrinter(printer) { _ in }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: selected ? "printer.fill" : "printer")
                    .font(.system(size: 22))
                    .foregroundStyle(Color.appAccent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(printer.name)
                        .font(AppType.bodyStrong)
                        .foregroundStyle(Color.appLabel)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        AppProtocolBadge(title: printer.kindLabel).fixedSize()
                        Text(printer.endpoint)
                            .font(AppType.labelSmall)
                            .foregroundStyle(Color.appSecondaryLabel)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: selected ? "checkmark.circle.fill" : "chevron.right")
                    .foregroundStyle(selected ? Color.appAccent : Color.appSecondaryLabel)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.printing)
        .accessibilityLabel("\(printer.name)，\(printer.kindLabel)，\(printer.endpoint)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityHint("打印已选文件，未选文件时提示先选择文件")
        .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
    }
}
