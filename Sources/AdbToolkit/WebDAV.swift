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
        if let authorization = authorization(user: user, pass: pass) {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = 8

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status < 300 else { throw WebDAVError.badStatus(status) }
        return parse(data: data, base: url)
    }

    /// 落盘下载：大文件不整个塞进内存，返回系统临时目录里的下载结果。
    static func downloadFile(_ url: URL, user: String, pass: String) async throws -> URL {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        if let authorization = authorization(user: user, pass: pass) {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let (location, response) = try await URLSession.shared.download(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status < 300 else {
            // 服务端返回错误时清掉可能残留的临时下载文件，清理失败不覆盖 HTTP 错误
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
            // 搬移失败时尽力清掉系统临时文件，原始错误由下面抛出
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

    /// Basic Auth 头；用户名留空就匿名访问。
    private static func authorization(user: String, pass: String) -> String? {
        guard !user.isEmpty,
              let data = "\(user):\(pass)".data(using: .utf8) else { return nil }
        return "Basic \(data.base64EncodedString())"
    }

    private static func parse(data: Data, base: URL) -> [WebDAVEntry] {
        let collector = PropfindParser()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        parser.shouldProcessNamespaces = true
        guard parser.parse() else { return [] }

        let normalizedBase = base.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        var entries: [WebDAVEntry] = []

        for raw in collector.responses {
            let rawHref = raw.href.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !rawHref.isEmpty else { continue }
            // href 保留百分号编码交给 URL 解析；URL.path 会解成可读路径给文件名用。
            // 服务器可能回绝对路径、绝对 URL 或相对路径，统一按 base 解析后再比对。
            let pathText = URL(string: rawHref, relativeTo: base)?.path ?? rawHref
            let normalizedHref = pathText.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if normalizedHref.isEmpty || normalizedHref == normalizedBase { continue }

            let name = normalizedHref.split(separator: "/").last.map(String.init) ?? normalizedHref
            entries.append(WebDAVEntry(name: name, href: rawHref, isDirectory: raw.isDirectory))
        }

        // 目录在前，按名称排序
        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        return entries
    }
}

/// PROPFIND 应答的最小解析器：按 localName 取每个 response 的 href 和 collection。
/// 命名空间前缀、转义实体、属性写法都交给 XMLParser，不再用正则切 XML。
private final class PropfindParser: NSObject, XMLParserDelegate {

    struct Response {
        var href = ""
        var isDirectory = false
    }

    private(set) var responses: [Response] = []
    private var current: Response?
    private var inHref = false
    private var hrefText = ""

    func parser(_ parser: XMLParser, didStartElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        switch localName(elementName) {
        case "response":
            current = Response()
        case "href" where current != nil:
            inHref = true
            hrefText = ""
        case "collection":
            current?.isDirectory = true
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard inHref else { return }
        hrefText += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String,
                namespaceURI: String?, qualifiedName qName: String?) {
        switch localName(elementName) {
        case "href" where inHref:
            inHref = false
            if let existing = current, existing.href.isEmpty {
                current?.href = hrefText
            }
            hrefText = ""
        case "response":
            if let current { responses.append(current) }
            current = nil
        default:
            break
        }
    }

    private func localName(_ element: String) -> String {
        (element.split(separator: ":").last.map(String.init) ?? element).lowercased()
    }
}
