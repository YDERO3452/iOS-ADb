import Foundation

struct WebDAVEntry: Identifiable, Hashable {
    let name: String
    let href: String
    let isDirectory: Bool
    var id: String { href }
}

enum WebDAVError: LocalizedError {
    case badStatus(Int)
    case invalidURL

    var errorDescription: String? {
        switch self {
        case .badStatus(let code): return "WebDAV 返回 HTTP \(code)"
        case .invalidURL: return "地址格式不对"
        }
    }
}

/// 极简 WebDAV 浏览器：PROPFIND 列目录，GET 下载文件。
/// 不做锁、不做分片，够投屏取片用。
enum WebDAVClient {

    static func list(base: URL, path: String, user: String, pass: String) async throws -> [WebDAVEntry] {
        guard let url = composeURL(base: base, path: path) else { throw WebDAVError.invalidURL }
        var request = URLRequest(url: url)
        request.httpMethod = "PROPFIND"
        request.setValue("1", forHTTPHeaderField: "Depth")
        request.setValue("application/xml; charset=utf-8", forHTTPHeaderField: "Content-Type")
        if !user.isEmpty {
            let credential = "\(user):\(pass)".data(using: .utf8)?.base64EncodedString() ?? ""
            request.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 8

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status < 300 else { throw WebDAVError.badStatus(status) }
        return parse(data: data, base: url, currentPath: path)
    }

    /// 落盘下载：大文件不整个塞进内存，返回系统临时目录里的下载结果。
    static func downloadFile(_ url: URL, user: String, pass: String) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        if !user.isEmpty {
            let credential = "\(user):\(pass)".data(using: .utf8)?.base64EncodedString() ?? ""
            request.setValue("Basic \(credential)", forHTTPHeaderField: "Authorization")
        }
        let (location, response) = try await URLSession.shared.download(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status < 300 else {
            try? FileManager.default.removeItem(at: location)
            throw WebDAVError.badStatus(status)
        }
        // URLSession 给的临时文件随时会被系统回收，必须在返回前搬到自己的目录，
        // 否则调用方隔一会儿再 copy 就会「文件不存在」
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("webdav-\(UUID().uuidString).\(url.pathExtension)")
        do {
            try FileManager.default.moveItem(at: location, to: target)
        } catch {
            try? FileManager.default.removeItem(at: location)
            throw error
        }
        return target
    }

    static func composeURL(base: URL, path: String) -> URL? {
        var url = base
        if !path.isEmpty {
            url = url.appendingPathComponent(path)
        }
        return url
    }

    private static func parse(data: Data, base: URL, currentPath: String) -> [WebDAVEntry] {
        guard let body = String(data: data, encoding: .utf8) else { return [] }

        // 按 <...response> 块切分，命名空间前缀不固定（D:/d:/dav:），用宽松正则。
        let blockPattern = try? NSRegularExpression(
            pattern: "<[A-Za-z0-9_.-]*:?response>(.*?)</[A-Za-z0-9_.-]*:?response>",
            options: [.dotMatchesLineSeparators, .caseInsensitive])
        let hrefPattern = try? NSRegularExpression(
            pattern: "<[A-Za-z0-9_.-]*:?href>(.*?)</[A-Za-z0-9_.-]*:?href>",
            options: [.dotMatchesLineSeparators, .caseInsensitive])
        let collectionPattern = try? NSRegularExpression(
            pattern: "<[A-Za-z0-9_.-]*:?collection\\s*/?>",
            options: [.caseInsensitive])

        var entries: [WebDAVEntry] = []
        let fullRange = NSRange(body.startIndex..., in: body)

        blockPattern?.enumerateMatches(in: body, range: fullRange) { match, _, _ in
            guard let block = match,
                  let blockRange = Range(block.range(at: 1), in: body) else { return }
            let blockText = String(body[blockRange])

            guard let hrefMatch = hrefPattern?.firstMatch(in: blockText,
                                                          range: NSRange(blockText.startIndex..., in: blockText)),
                  let hrefRange = Range(hrefMatch.range(at: 1), in: blockText) else { return }
            let href = String(blockText[hrefRange])
                .removingPercentEncoding?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

            // 去掉当前目录自身那一条
            let normalizedBase = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let normalizedHref = href.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if normalizedHref.isEmpty || normalizedHref == normalizedBase { return }

            let isDirectory = collectionPattern?.firstMatch(
                in: blockText,
                range: NSRange(blockText.startIndex..., in: blockText)) != nil
            let name = href.split(separator: "/").last.map(String.init) ?? href
            entries.append(WebDAVEntry(name: name, href: href, isDirectory: isDirectory))
        }

        // 目录在前，按名称排序
        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return entries
    }
}
