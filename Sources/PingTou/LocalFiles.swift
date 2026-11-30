import SwiftUI
import UIKit

// MARK: - 本机文件（App Documents）

/// 从安卓下载、截图、录屏都落在 Documents。这里给一个入口，能看、能分享、能删。
struct LocalFilesSheet: View {
    @ObservedObject var adb: AdbModel
    @Environment(\.dismiss) private var dismiss

    @State private var previewTarget: FilePreviewTarget?
    @State private var shareFile: ShareFile?
    @State private var pendingDelete: FileEntry?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 10) {
                    if adb.localFiles.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "tray")
                                .font(.system(size: 28))
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                            Text("还没有下载过的文件")
                                .font(MDType.body)
                                .foregroundStyle(Color.md3OnSurfaceVariant)
                        }
                        .padding(.top, 60)
                    } else {
                        ForEach(adb.localFiles) { entry in
                            row(entry)
                        }
                    }
                }
                .padding(16)
            }
            .background(Color.md3Surface.ignoresSafeArea())
            .navigationTitle("本机文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                        .font(MDType.label)
                        .foregroundStyle(Color.md3Primary)
                }
            }
        }
        .fullScreenCover(item: $previewTarget) { target in
            FilePreviewScreen(adb: adb, target: target)
        }
        .sheet(item: $shareFile) { file in
            ActivityShareSheet(items: [file.url])
                .presentationDetents([.medium, .large])
        }
        .md3Dialog(
            title: "删除",
            message: pendingDelete.map { "删除「\($0.name)」？文件会从本机移除。" } ?? "",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            actions: [
                MDDialogAction(title: "取消") { pendingDelete = nil },
                MDDialogAction(title: "删除", destructive: true) {
                    if let entry = pendingDelete {
                        adb.deleteLocalFile(entry)
                    }
                    pendingDelete = nil
                }
            ]
        )
        .onAppear { adb.loadLocalFiles() }
    }

    private func row(_ entry: FileEntry) -> some View {
        HStack(spacing: 10) {
            Button {
                if let target = adb.previewLocalFile(entry) {
                    previewTarget = target
                } else {
                    shareFile = ShareFile(url: URL(fileURLWithPath: entry.fullPath))
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: symbol(for: entry.name))
                        .font(.system(size: 14))
                        .foregroundStyle(Color.md3OnSurfaceVariant)
                        .frame(width: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.name)
                            .font(.system(size: 13))
                            .foregroundStyle(Color.md3OnSurface)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(sizeText(entry.size)) · \(dateText(entry.modificationDate))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(Color.md3Outline)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                shareFile = ShareFile(url: URL(fileURLWithPath: entry.fullPath))
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.md3OnSurfaceVariant)
                    .frame(width: 34, height: 36)
            }
            .buttonStyle(PressScaleStyle())

            Button {
                pendingDelete = entry
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.md3Error)
                    .frame(width: 34, height: 36)
                    .padding(.trailing, 4)
            }
            .buttonStyle(PressScaleStyle())
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.md3ContainerLow))
    }

    private func symbol(for name: String) -> String {
        switch FilePreviewKind.of(name) {
        case .image: return "photo"
        case .video: return "film"
        case .document: return "doc.text"
        case .unsupported: return "doc"
        }
    }

    private func sizeText(_ bytes: UInt64) -> String {
        Self.sizeFormatter.string(fromByteCount: Int64(bytes))
    }

    private func dateText(_ date: Date) -> String {
        Self.dateFormatter.string(from: date)
    }

    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()
}

/// 让 URL 能当 sheet(item:) 的标识
struct ShareFile: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - AdbModel 本机文件

extension AdbModel {
    func loadLocalFiles() {
        let dir = AppDirs.documents
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey, .isRegularFileKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: Array(keys)
        ) else {
            localFiles = []
            return
        }
        localFiles = items.compactMap { url -> FileEntry? in
            guard let values = try? url.resourceValues(forKeys: keys),
                  values.isRegularFile == true else { return nil }
            return FileEntry(
                name: url.lastPathComponent,
                fullPath: url.path,
                mode: 0o100644,
                size: UInt64(values.fileSize ?? 0),
                modificationDate: values.contentModificationDate ?? .distantPast
            )
        }
        .sorted { $0.modificationDate > $1.modificationDate }
    }

    func deleteLocalFile(_ entry: FileEntry) {
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: entry.fullPath))
        loadLocalFiles()
    }

    /// 本地文件直接组预览目标，不经过 ADB
    func previewLocalFile(_ entry: FileEntry) -> FilePreviewTarget? {
        let url = URL(fileURLWithPath: entry.fullPath)
        switch FilePreviewKind.of(entry.name) {
        case .image:
            guard let data = try? Data(contentsOf: url), let image = UIImage(data: data) else { return nil }
            return FilePreviewTarget(entry: entry, kind: .image, image: image,
                                     localURL: nil, deletesOnClose: false)
        case .video:
            return FilePreviewTarget(entry: entry, kind: .video, image: nil,
                                     localURL: url, deletesOnClose: false)
        case .document:
            return FilePreviewTarget(entry: entry, kind: .document, image: nil,
                                     localURL: url, deletesOnClose: false)
        case .unsupported:
            return nil
        }
    }
}
