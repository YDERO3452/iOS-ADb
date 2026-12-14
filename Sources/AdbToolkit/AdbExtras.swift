import ADBKit
import AVFoundation
import Foundation
import Photos
import UIKit

// MARK: - 扩展数据模型

struct StatusRow: Identifiable, Hashable {
    let label: String
    let value: String
    var id: String { label }
}

struct ProcessRow: Identifiable, Hashable {
    let pid: Int
    let name: String
    var id: Int { pid }
    var packageName: String {
        let base = name.split(separator: ":").first.map(String.init) ?? name
        return base
    }
}

struct RuntimePermission: Identifiable, Hashable {
    let name: String
    var granted: Bool
    /// dumpsys 里带 FIXED 标记的权限由系统固定，pm grant/revoke 不会生效
    var fixed: Bool = false
    var id: String { name }
    var displayName: String {
        name.replacingOccurrences(of: "android.permission.", with: "")
    }
}

struct AppDetail: Identifiable, Hashable {
    let package: String
    var versionName = ""
    var versionCode = ""
    var minSdk = ""
    var targetSdk = ""
    var codePath = ""
    var dataDir = ""
    var size = ""
    var dataSize = ""
    var flags = ""
    var installed = ""
    var updated = ""
    /// nil 表示 dumpsys 没报告 User 0 的 suspended 状态，不猜成 false
    var suspended: Bool?
    var permissions: [String] = []
    var runtimePermissions: [RuntimePermission] = []
    var id: String { package }

    var isSystem: Bool { flags.contains("SYSTEM") }
}

struct PairRecord: Codable, Identifiable, Hashable {
    var host: String
    let port: UInt16
    let name: String
    let date: Date
    /// 设备序列号（ro.serialno），用来在 IP 变了之后找回同一台
    var serial: String? = nil
    /// 发现时的 mDNS 实例名（adb- 前缀已去掉），非标准广播的设备也能认回来
    var mdnsName: String? = nil
    var id: String { "\(host):\(port)" }
}

enum FileSortMode: String, CaseIterable, Identifiable {
    case name = "名称"
    case size = "大小"
    case date = "时间"
    var id: String { rawValue }
}

// MARK: - 相册保存

enum PhotoSaver {
    /// iOS 17 上写入相册只申请 addOnly 权限，不读相册
    static func ensureAddPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            // 只需要往相册里写，不要申请整个照片库的读取权限。
            // 以前用 .readWrite，系统弹的是"完全访问"，用户很容易直接拒绝。
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status == .authorized || status == .limited)
            }
        }
    }

    static func saveImage(_ image: UIImage) async throws {
        guard await ensureAddPermission() else {
            throw NSError(domain: "PhotoSaver", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "相册权限没开，去设置 › 隐私 › 照片 里允许「添加照片」"])
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }
    }

    static func saveVideo(_ url: URL) async throws {
        guard await ensureAddPermission() else {
            throw NSError(domain: "PhotoSaver", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "相册权限没开，去设置 › 隐私 › 照片 里允许「添加照片」"])
        }
        // 复制到临时目录：Documents 里的文件带 iCloud 标记，PhotoKit 有时直接拒（3302）
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("capture-\(UUID().uuidString).mp4")
        // UUID 新路径正常不存在；删除失败不影响随后 copy
        try? FileManager.default.removeItem(at: tmp)
        do {
            try FileManager.default.copyItem(at: url, to: tmp)
        } catch {
            throw NSError(domain: "PhotoSaver", code: 2,
                          userInfo: [NSLocalizedDescriptionKey: "读取录制文件失败：\(error.localizedDescription)"])
        }
        // 临时副本清理失败不影响已写入相册的结果
        defer { try? FileManager.default.removeItem(at: tmp) }

        // 先按资源方式写（对无音轨的 screenrecord 文件更宽容），失败再退回旧 API
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetCreationRequest.forAsset()
                request.addResource(with: .video, fileURL: tmp, options: nil)
            }
            return
        } catch {
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: tmp)
                }
                return
            } catch {
                // 两种都失败：重写一遍容器再试一次（Android 出来的 mp4 有些 iOS 不认）
                // 重封装/最后一次写入都失败时统一抛下面的 3302 错误，这里只做兜底尝试
                if let rewritten = try? await rewriteContainer(tmp) {
                    defer { try? FileManager.default.removeItem(at: rewritten) }
                    if (try? await PHPhotoLibrary.shared().performChanges {
                        PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: rewritten)
                    }) != nil {
                        return
                    }
                }
                throw NSError(domain: "PHPhotosErrorDomain", code: 3302,
                              userInfo: [NSLocalizedDescriptionKey:
                                "系统相册拒绝了这段视频（受限访问或容器不兼容）。去设置 › 隐私 › 照片 里把本 App 改成「所有照片」再试。"])
            }
        }
    }

    /// 用 AVFoundation 把视频重新封装成标准 mp4
    private static func rewriteContainer(_ url: URL) async throws -> URL {
        let asset = AVURLAsset(url: url)
        guard let session = AVAssetExportSession(asset: asset,
                                                 presetName: AVAssetExportPresetPassthrough),
              session.supportedFileTypes.contains(.mp4) else {
            throw NSError(domain: "PhotoSaver", code: 3,
                          userInfo: [NSLocalizedDescriptionKey: "这段视频没法重新封装"])
        }
        let out = FileManager.default.temporaryDirectory
            .appendingPathComponent("rewrite-\(UUID().uuidString).mp4")
        // UUID 新路径正常不存在；删除失败不影响随后导出
        try? FileManager.default.removeItem(at: out)
        try await session.export(to: out, as: .mp4)
        return out
    }
}

