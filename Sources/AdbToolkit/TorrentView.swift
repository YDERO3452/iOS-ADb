import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 磁力 / 种子下载界面（系统原生）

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
                    addSection
                    if let notice = store.notice {
                        AppToast(text: notice)
                    }
                    jobsSection
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 28)
            }
            .background(AppBackground())
            .navigationTitle("磁力 / 种子下载")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(Color.appBackground, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                        .font(AppType.label)
                        .foregroundStyle(Color.appAccent)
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
        .appDialog(
            title: store.error == nil ? "提示" : "下载提示",
            message: store.error ?? "",
            isPresented: Binding(
                get: { store.error != nil },
                set: { if !$0 { store.error = nil } }
            ),
            actions: [AppDialogAction(title: "好") { store.error = nil }]
        )
        .appDialog(
            title: "删除任务",
            message: pendingRemoval.map {
                "移除「\($0.name)」时，是否一并删除任务目录里的文件？"
            } ?? "",
            isPresented: Binding(
                get: { pendingRemoval != nil },
                set: { if !$0 { pendingRemoval = nil } }
            ),
            actions: [
                AppDialogAction(title: "取消") { pendingRemoval = nil },
                AppDialogAction(title: "保留文件") {
                    if let job = pendingRemoval {
                        store.remove(job, deleteFiles: false)
                    }
                    pendingRemoval = nil
                },
                AppDialogAction(title: "一并删除", destructive: true) {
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

    private var addSection: some View {
        AppGlassSection("添加任务", footer: "保存到「文件」→ Adb Toolkit → Torrents。") {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    AppProtocolBadge(title: "BitTorrent").fixedSize()
                    Text("请保持前台，离开本页会暂停下载。")
                        .font(AppType.labelSmall)
                        .foregroundStyle(Color.appSecondaryLabel)
                }
                HStack(spacing: 4) {
                    AppFilledField(label: "磁力链接", placeholder: "magnet:?xt=urn:btih:...",
                                   text: $magnetText, keyboard: .asciiCapable, mono: true)
                    AppTextAction("粘贴") {
                        if let text = UIPasteboard.general.string, !text.isEmpty {
                            magnetText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        } else {
                            store.error = "剪贴板里没有文本。"
                        }
                    }
                    .fixedSize()
                }
                HStack(spacing: 10) {
                    AppButton(title: store.adding ? "添加中…" : "添加磁力",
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
                    Spacer(minLength: 0)
                    AppButton(title: "选择种子", symbol: "doc.badge.plus", style: .tonal) {
                        showPicker = true
                    }
                    .disabled(store.adding)
                }
            }
        }
    }

    private var jobsSection: some View {
        AppListSection("下载任务 · \(store.jobs.count)",
                       footer: "不支持 DHT。磁力链接缺少 Tracker 时会补充公共 Tracker。仅下载已获授权的内容。") {
            if store.jobs.isEmpty {
                AppEmptyState(symbol: "tray", title: "暂无下载任务", hint: "粘贴磁力链接或选择 .torrent 文件。")
            } else {
                ForEach(store.jobs) { job in
                    jobRow(job)
                }
            }
        }
    }

    private func jobRow(_ job: TorrentJob) -> some View {
        let progress = min(max(job.progress, 0), 1)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbol(for: job.phase))
                    .font(.system(size: 22))
                    .foregroundStyle(color(for: job.phase))
                    .frame(width: 28)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(job.name)
                        .font(AppType.bodyStrong)
                        .foregroundStyle(Color.appLabel)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        Text(job.sourceLabel).font(AppType.labelSmall)
                        if !job.infoHash.isEmpty {
                            Text(verbatim: String(job.infoHash.prefix(16)) + "…")
                                .font(.system(size: 10, design: .monospaced))
                        }
                    }
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                AppStatusBadge(title: job.phase.title, tint: color(for: job.phase))
                    .fixedSize()
            }

            if job.phase == .metadata || job.phase == .preparing {
                AppIndeterminateBar()
            } else {
                ProgressView(value: progress)
                    .progressViewStyle(.linear)
                    .tint(color(for: job.phase))
            }

            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("\(Int(progress * 100))%")
                            .font(AppType.label)
                            .foregroundStyle(Color.appLabel)
                        if job.total > 0 {
                            Text("\(FileFormat.size(UInt64(max(job.downloaded, 0)))) / \(FileFormat.size(UInt64(max(job.total, 0))))")
                        }
                    }
                    if job.phase == .downloading || job.phase == .seeding {
                        Text("↓\(FileFormat.size(UInt64(max(job.downloadRate, 0))))/s · \(job.peers) 节点")
                    }
                }
                .font(AppType.labelSmall)
                .monospacedDigit()
                .foregroundStyle(Color.appSecondaryLabel)
                Spacer(minLength: 0)
                AppTextAction(buttonTitle(for: job)) {
                    store.togglePause(job)
                }
                .fixedSize()
                AppIconAction("trash", "删除任务 \(job.name)", tint: .appError) {
                    pendingRemoval = job
                }
            }
            if !job.files.isEmpty {
                Text(job.files.count == 1
                     ? job.files[0]
                     : "\(job.files.count) 个文件：\(job.files.prefix(3).joined(separator: "、"))\(job.files.count > 3 ? "…" : "")")
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appSecondaryLabel)
                    .lineLimit(2)
                    .truncationMode(.middle)
            }
            if let message = job.errorMessage, !message.isEmpty {
                Text(message)
                    .font(AppType.labelSmall)
                    .foregroundStyle(Color.appError)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
        .appGlassSurface(cornerRadius: AppShape.medium, style: .lightweight)
        .contextMenu {
            Button(role: .destructive) {
                pendingRemoval = job
            } label: {
                Label("删除任务", systemImage: "trash")
            }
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
        case .downloading, .preparing, .metadata: return Color.appAccent
        case .seeding: return Color.appTertiary
        case .error: return Color.appError
        case .paused, .stopped: return Color.appSecondaryLabel
        }
    }
}
