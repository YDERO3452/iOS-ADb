import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 磁力 / 种子下载界面（MD3）

struct TorrentSheet: View {
    @StateObject private var store = TorrentStore()
    @Environment(\.dismiss) private var dismiss

    @State private var magnetText = ""
    @State private var showPicker = false
    @State private var pendingRemoval: TorrentJob?

    var body: some View {
        NavigationStack {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 18) {
                    introCard
                    addSection
                    jobsSection
                    notesSection
                    if let notice = store.notice {
                        MDToast(text: notice)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(AppBackground())
            .navigationTitle("磁力 / 种子下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Primary)
                }
            }
        }
        .sheet(isPresented: $showPicker) {
            DocumentPicker(allowsMultiple: false, asCopy: true,
                           contentTypes: [.item]) { urls in
                showPicker = false
                if let url = urls.first {
                    Task { await store.addTorrentFile(url: url) }
                }
            }
        }
        .md3Dialog(
            title: store.error == nil ? "提示" : "下载提示",
            message: store.error ?? "",
            isPresented: Binding(
                get: { store.error != nil },
                set: { if !$0 { store.error = nil } }
            ),
            actions: [MDDialogAction(title: "好") { store.error = nil }]
        )
        .md3Dialog(
            title: "删除任务",
            message: pendingRemoval.map {
                "删除「\($0.name)」？可以只移除任务保留已下载文件，或把任务目录里的文件一起删掉。"
            } ?? "",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            actions: [
                MDDialogAction(title: "取消") { pendingRemoval = nil },
                MDDialogAction(title: "保留文件") {
                    if let job = pendingRemoval {
                        store.remove(job, deleteFiles: false)
                    }
                    pendingRemoval = nil
                },
                MDDialogAction(title: "删除任务和文件", destructive: true) {
                    if let job = pendingRemoval {
                        store.remove(job, deleteFiles: true)
                    }
                    pendingRemoval = nil
                },
            ]
        )
        .onDisappear {
            store.shutdown()
        }
    }

    private var introCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.md3PrimaryContainer)
                    Image(systemName: "arrow.down.circle")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(Color.md3OnPrimaryContainer)
                }
                .frame(width: 44, height: 44)
                .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("磁力 / 种子下载")
                        .font(MDType.title)
                        .foregroundStyle(Color.md3OnSurface)
                    Text("粘贴磁力链接或选择 .torrent 文件，下载到 App 文件区")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("iOS 不允许 App 在后台持续跑 BT 下载；离开本页会暂停任务。请保持 App 在前台，下载文件保留在「文件」App → Adb Toolkit → Torrents。")
                .font(MDType.labelSmall)
                .foregroundStyle(Color.md3OnSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: MDShape.medium, style: .continuous)
            .fill(Color.md3ContainerLow))
    }

    private var addSection: some View {
        MDSection("添加任务",
                  footer: "支持 magnet:?xt=urn:btih:...（40 位十六进制或 32 位 Base32）和 .torrent 文件。磁力没带 tracker 时会补一组公共 tracker 用于发现 peer。") {
            VStack(alignment: .leading, spacing: 12) {
                MDFilledField(label: "磁力链接", placeholder: "magnet:?xt=urn:btih:...",
                              text: $magnetText, keyboard: .asciiCapable, mono: true)
                HStack(spacing: 10) {
                    MDButton(title: store.adding ? "添加中…" : "添加磁力",
                             symbol: "link", style: .filled) {
                        let value = magnetText
                        Task {
                            await store.addMagnet(value)
                            if store.error == nil {
                                magnetText = ""
                            }
                        }
                    }
                    .disabled(store.adding || magnetText.trimmingCharacters(in: .whitespaces).isEmpty)
                    MDButton(title: "选择种子", symbol: "doc.badge.plus", style: .tonal) {
                        showPicker = true
                    }
                    .disabled(store.adding)
                    Spacer(minLength: 0)
                }
                HStack(spacing: 10) {
                    MDTextAction("粘贴剪贴板") {
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            magnetText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        } else {
                            store.error = "剪贴板里没有文本。"
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .padding(16)
        }
    }

    private var jobsSection: some View {
        MDSection("任务", footer: store.jobs.isEmpty ? nil : "下载过程中点任务右侧按钮可暂停/继续；长按可删除任务。") {
            if store.jobs.isEmpty {
                MDRow("还没有下载任务", symbol: "tray") { EmptyView() }
            } else {
                ForEach(Array(store.jobs.enumerated()), id: \.element.id) { index, job in
                    if index > 0 { MDDivider() }
                    jobRow(job)
                }
            }
        }
    }

    private func jobRow(_ job: TorrentJob) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol(for: job.phase))
                    .font(.system(size: 22))
                    .foregroundStyle(color(for: job.phase))
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.name)
                        .font(MDType.body)
                        .foregroundStyle(Color.md3OnSurface)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text("\(job.phase.title) · \(job.sourceLabel)")
                        .font(MDType.labelSmall)
                        .foregroundStyle(job.phase == .error
                                         ? Color.md3Error : Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                    Text(verbatim: job.infoHash.isEmpty ? "" : String(job.infoHash.prefix(16)) + "…")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                }
                Spacer(minLength: 6)
                MDTextAction(buttonTitle(for: job)) {
                    store.togglePause(job)
                }
            }

            if job.phase == .metadata || job.phase == .preparing {
                MDIndeterminateBar()
            } else {
                ProgressView(value: min(max(job.progress, 0), 1))
                    .progressViewStyle(.linear)
                    .tint(color(for: job.phase))
            }

            HStack(spacing: 10) {
                Text("\(Int((min(max(job.progress, 0), 1)) * 100))%")
                    .font(MDType.label)
                    .foregroundStyle(Color.md3OnSurface)
                if job.total > 0 {
                    Text("\(FileFormat.size(UInt64(max(job.downloaded, 0)))) / \(FileFormat.size(UInt64(max(job.total, 0))))")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                }
                Spacer(minLength: 6)
                if job.phase == .downloading || job.phase == .seeding {
                    Text("↓\(FileFormat.size(UInt64(max(job.downloadRate, 0))))/s · \(job.peers) 节点")
                        .font(MDType.labelSmall)
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .lineLimit(1)
                }
            }
            if !job.files.isEmpty {
                Text(job.files.count == 1
                     ? job.files[0]
                     : "\(job.files.count) 个文件：\(job.files.prefix(3).joined(separator: "、"))\(job.files.count > 3 ? "…" : "")")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            if let message = job.errorMessage, !message.isEmpty {
                Text(message)
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3Error)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .contextMenu {
            Button(role: .destructive) {
                pendingRemoval = job
            } label: {
                Label("删除任务", systemImage: "trash")
            }
        }
    }

    private var notesSection: some View {
        MDSection("说明") {
            VStack(alignment: .leading, spacing: 6) {
                Text("引擎：SwiftTorrent（纯 Swift BitTorrent 实现，README 声明 MIT）。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                Text("未包含 DHT peer 发现；磁力任务需要 tracker 或补的公共 tracker 才能找到节点。只下载你有权下载的内容；App 不做任何内容索引或上传。")
                    .font(MDType.labelSmall)
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(16)
        }
    }

    private func buttonTitle(for job: TorrentJob) -> String {
        if job.isPaused || job.phase == .paused { return "继续" }
        if job.phase == .stopped || job.phase == .error { return "继续" }
        return "暂停"
    }

    private func symbol(for phase: TorrentJobPhase) -> String {
        switch phase {
        case .preparing, .metadata: return "hourglass"
        case .downloading: return "arrow.down.circle.fill"
        case .seeding: return "checkmark.circle.fill"
        case .paused, .stopped: return "pause.circle"
        case .error: return "exclamationmark.triangle.fill"
        }
    }

    private func color(for phase: TorrentJobPhase) -> Color {
        switch phase {
        case .downloading, .preparing, .metadata: return Color.md3Primary
        case .seeding: return Color.md3Tertiary
        case .error: return Color.md3Error
        case .paused, .stopped: return Color.md3OnSurfaceVariant
        }
    }
}
