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
        sizeFormatter.string(fromByteCount: Int64(bytes))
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
