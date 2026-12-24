import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 打印入口（MD3）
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
                    introCard
                    fileSection
                    printerSection
                    if let notice = store.notice {
                        MDToast(text: notice)
                    }
                    HStack {
                        MDButton(title: store.printing ? "正在打开打印面板…" : "打印所选文件",
                                 symbol: "printer.fill", style: .filled) {
                            store.printSelected { _ in }
                        }
                        .disabled(store.selectedURL == nil || store.printing)
                        Spacer(minLength: 0)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(AppBackground())
            .navigationTitle("打印")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Primary)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        if store.scanning { store.stopScan() } else { store.startScan() }
                    } label: {
                        Image(systemName: store.scanning ? "stop.circle" : "arrow.clockwise")
                            .foregroundStyle(Color.md3Primary)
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

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.md3PrimaryContainer)
                    Image(systemName: "printer")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.md3OnPrimaryContainer)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("AirPrint / IPP 打印")
                        .font(MDType.title)
                        .foregroundStyle(Color.md3OnSurface)
                    Text("选择 PDF、图片或文本，调用系统打印面板输出到局域网打印机")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if !initialHost.isEmpty {
                Text("已从局域网扫描带入 \(initialHost)\(initialPort == 631 ? "" : ":\(initialPort)")；在系统打印面板里选择它即可。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ContainerLow))
    }

    // MARK: 文件

    private var fileSection: some View {
        MDSection("要打印的文件",
                  footer: "支持 PDF、JPG/PNG/HEIC 等图片、TXT/MD/JSON/CSV 等纯文本（前 2MB）。打印动作走系统 AirPrint，非 AirPrint 打印机不保证可用。") {
            VStack(alignment: .leading, spacing: 0) {
                if let url = store.selectedURL, let kind = store.selectedKind {
                    selectedRow(url: url, kind: kind)
                    MDDivider()
                }
                Button {
                    showPicker = true
                } label: {
                    MDRow("从「文件」选择…", symbol: "folder") {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                }
                .buttonStyle(.plain)
                if store.localFiles.isEmpty {
                    MDDivider()
                    MDRow("App 文件区没有可打印文件", symbol: "doc") { EmptyView() }
                } else {
                    ForEach(store.localFiles.prefix(12), id: \.path) { url in
                        MDDivider()
                        Button {
                            store.select(url: url)
                        } label: {
                            MDRow(url.lastPathComponent, symbol: symbol(for: url)) {
                                if store.selectedURL?.path == url.path {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.md3Primary)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(Color.md3OnSurfaceVariant)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func selectedRow(url: URL, kind: PrintFileKind) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol(for: url))
                .font(.system(size: 22))
                .foregroundStyle(Color.md3Primary)
                .frame(width: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent)
                    .font(MDType.body)
                    .foregroundStyle(Color.md3OnSurface)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(selectedSubtitle(url: url, kind: kind))
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
            }
            Spacer(minLength: 8)
            MDTextAction("取消", tint: Color.md3Error) {
                store.clearSelection()
            }
        }
        .padding(.horizontal, 16)
        .frame(minHeight: 56)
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

    private var printerFooter: String {
        if let message = store.scanMessage { return message }
        return "Bonjour（读取 TXT）、WS-Discovery 单播探测、子网 631/9100/515 端口扫描与 SMB 共享打印队列枚举四路按 IP 合并；名字优先级 WSD 元数据 > Bonjour > 反向 DNS > IP。点 AirPrint/IPP 打印机直接打开系统打印面板出纸；9100（RAW）/515（LPD）和 SMB 共享打印机只列出信息，iOS 系统面板不直接向它们出纸。"
    }

    private var emptyPrinterTitle: String {
        if !store.scanned { return "还没有扫描" }
        if store.scanMessage == "扫描已停止" { return "扫描已停止" }
        if let message = store.scanMessage, message.contains("Wi-Fi") { return "未连接 Wi-Fi" }
        if let message = store.scanMessage, message.contains("权限") { return "无法扫描局域网" }
        return "没有发现局域网打印机"
    }

    private var printerSection: some View {
        MDSection("局域网打印机", footer: printerFooter) {
            if store.scanning && store.printers.isEmpty {
                HStack(spacing: 12) {
                    ProgressView().tint(Color.md3Primary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("正在查找局域网打印机…")
                            .font(MDType.body)
                            .foregroundStyle(Color.md3OnSurface)
                        Text("Bonjour 广播 + WSD 单播探测 + 631/9100/515 端口扫描 + SMB 共享打印机")
                            .font(MDType.labelSmall)
                            .foregroundStyle(Color.md3OnSurfaceVariant)
                    }
                    Spacer(minLength: 0)
                }
                .padding(16)
            } else if store.printers.isEmpty {
                HStack(spacing: 12) {
                    Image(systemName: "printer")
                        .font(.system(size: 22))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .frame(width: 28)
                        .accessibilityHidden(true)
                    Text(emptyPrinterTitle)
                        .font(MDType.body)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                    Spacer(minLength: 0)
                }
                .padding(16)
            } else {
                ForEach(Array(store.printers.enumerated()), id: \.element.id) { index, printer in
                    if index > 0 { MDDivider() }
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        store.choosePrinter(printer) { _ in }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: store.selectedPrinterID == printer.id
                                  ? "printer.fill" : "printer")
                                .font(.system(size: 22))
                                .foregroundStyle(Color.md3Primary)
                                .frame(width: 28)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(printer.name)
                                    .font(MDType.body)
                                    .foregroundStyle(Color.md3OnSurface)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("\(printer.kindLabel) · \(printer.endpoint)")
                                    .font(MDType.labelSmall)
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer(minLength: 8)
                            if store.selectedPrinterID == printer.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.md3Primary)
                                    .accessibilityHidden(true)
                            } else {
                                Image(systemName: "printer")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(Color.md3OnSurfaceVariant)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(minHeight: 56)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(store.printing)
                    .accessibilityLabel("\(printer.name)，\(printer.endpoint)")
                    .accessibilityHint("打印已选文件，未选文件时提示先选择文件")
                }
            }
        }
    }
}
