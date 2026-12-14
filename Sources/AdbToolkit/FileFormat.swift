import Foundation

/// 文件大小、日期的统一格式。
/// 之前文件页、本机文件页、预览页各写一份：同一个 3GB 文件
/// 一处显示「3072.0 MB」、一处显示「3.07 GB」，日期也一个带年份一个不带。
enum FileFormat {
    private static let sizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()

    static func size(_ bytes: UInt64) -> String {
        // 远端文件大小是设备上报的，超出 Int64 时不能直接转换
        sizeFormatter.string(fromByteCount: Int64(clamping: bytes))
    }

    /// 播放进度/诊断里的 `m:ss`、`h:mm:ss`。负数、NaN、无穷大都按 0 处理，
    /// 超大值先夹到 Int32 能表示的范围，避免 `Int(Double)` 越界直接崩。
    static func clock(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "00:00" }
        let total = Int(min(seconds, Double(Int32.max)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, secs)
            : String(format: "%02d:%02d", minutes, secs)
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter
    }()

    static func date(_ date: Date) -> String {
        dateFormatter.string(from: date)
    }
}
