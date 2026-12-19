import Foundation
import Security
import SwiftUI

// MARK: - Home Assistant（官方 REST + WebSocket API）
//
// 只对接 Home Assistant 官方 API：
// - REST: GET /api/ 校验令牌，GET /api/states 拉实体，POST /api/services/<domain>.<service> 调服务
// - WebSocket: /api/websocket 认证后 subscribe_events(state_changed) 实时刷新
// 不抓米家私有接口；长期访问令牌只存本机 Keychain。

struct HAErrorInfo: Identifiable {
    var title: String
    var detail: String
    var id: String { title + detail }
}

enum HAKeychain {
    private static let service = "adb.homeassistant"
    private static let account = "long-lived-token"

    private static func query() -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func save(_ token: String) {
        var q = query()
        SecItemDelete(q as CFDictionary)
        guard !token.isEmpty else { return }
        q[kSecValueData as String] = Data(token.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }

    static func load() -> String? {
        var q = query()
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() {
        SecItemDelete(query() as CFDictionary)
    }
}

struct HAEntity: Identifiable, Hashable {
    let entityId: String
    let state: String
    let friendlyName: String
    let unit: String?
    let deviceClass: String?
    let icon: String?
    let attributes: [String: String]

    var id: String { entityId }

    var domain: String {
        guard let dot = entityId.firstIndex(of: ".") else { return entityId }
        return String(entityId[..<dot])
    }

    var isToggleable: Bool { Self.toggleService(for: entityId) != nil }

    var isUnavailable: Bool {
        state == "unavailable" || state == "unknown"
    }

    var isOn: Bool {
        state == "on" || state == "open" || state == "playing"
    }

    var displayState: String {
        switch state {
        case "unavailable": return "不可用"
        case "unknown": return "未知"
        case "on": return "开"
        case "off": return "关"
        case "home": return "在家"
        case "not_home": return "离家"
        case "open": return "打开"
        case "closed": return "关闭"
        case "playing": return "播放中"
        case "paused": return "已暂停"
        case "idle": return "空闲"
        default:
            if let unit, !unit.isEmpty { return "\(state) \(unit)" }
            return state
        }
    }

    var symbol: String {
        if let icon, icon.hasPrefix("mdi:") { return Self.symbol(forMDI: String(icon.dropFirst(4))) }
        switch domain {
        case "light": return "lightbulb"
        case "switch", "input_boolean": return "switch.2"
        case "fan": return "fanblades"
        case "cover": return "blinds.horizontal.closed"
        case "lock": return "lock"
        case "climate": return "thermometer.sun"
        case "media_player": return "play.tv"
        case "camera": return "video"
        case "person": return "person"
        case "automation", "script", "scene": return "gearshape.2"
        case "vacuum": return "vacuum"
        case "sensor", "binary_sensor":
            switch deviceClass {
            case "temperature": return "thermometer"
            case "humidity": return "drop"
            case "power", "voltage", "current": return "bolt"
            case "battery": return "battery.75"
            case "illuminance": return "sun.max"
            case "door", "window", "garage_door", "opening": return "door.left.hand.open"
            case "motion", "occupancy", "presence": return "figure.walk"
            case "moisture": return "drop.triangle"
            case "smoke", "gas": return "exclamationmark.triangle"
            case "connectivity": return "wifi"
            default: return "sensor"
            }
        default: return "square.grid.2x2"
        }
    }

    private static func symbol(forMDI name: String) -> String {
        switch name {
        case "lightbulb", "lightbulb-outline": return "lightbulb"
        case "ceiling-light", "chandelier": return "light.recessed"
        case "floor-lamp", "lamp": return "lamp.desk"
        case "thermometer": return "thermometer"
        case "water", "water-percent": return "drop"
        case "flash", "lightning-bolt": return "bolt"
        case "battery", "battery-50", "battery-80": return "battery.75"
        case "wifi": return "wifi"
        case "door", "door-open": return "door.left.hand.open"
        case "motion-sensor": return "figure.walk"
        case "television", "television-play": return "play.tv"
        case "power", "power-cycle": return "power"
        case "fan": return "fanblades"
        default: return domainFallback(name)
        }
    }

    private static func domainFallback(_: String) -> String {
        "square.grid.2x2"
    }

    static func toggleService(for entityId: String) -> String? {
        guard let dot = entityId.firstIndex(of: ".") else { return nil }
        let domain = String(entityId[..<dot])
        switch domain {
        case "light": return "light.toggle"
        case "switch": return "switch.toggle"
        case "fan": return "fan.toggle"
        case "input_boolean": return "input_boolean.toggle"
        case "automation": return "automation.toggle"
        case "cover": return "cover.toggle"
        case "script": return "script.toggle"
        case "siren": return "siren.toggle"
        case "humidifier": return "humidifier.toggle"
        default: return nil
        }
    }
}

@MainActor
final class HomeAssistantStore: ObservableObject {
    private static let baseURLKey = "ha.baseURL"

    @Published var savedBaseURL: String = ""
    @Published var hasSavedToken = false

    @Published var isConnected = false
    @Published var connecting = false
    @Published var liveConnected = false
    @Published var entities: [HAEntity] = []
    @Published var loadingStates = false
    @Published var pendingIds: Set<String> = []
    @Published var error: HAErrorInfo?
    @Published var statusText: String = ""

    private var baseURL: URL?
    private var token = ""
    private var webSocketTask: URLSessionWebSocketTask?
    private var webSocketSession: URLSession?
    private var webSocketLoop: Task<Void, Never>?
    private var wsGeneration = 0
    private var lastStateAt: Date?

    init() {
        let saved = UserDefaults.standard.string(forKey: Self.baseURLKey) ?? ""
        savedBaseURL = saved
        if let savedToken = HAKeychain.load() {
            token = savedToken
            hasSavedToken = !savedToken.isEmpty
        }
    }

    var entityCountText: String {
        if loadingStates && entities.isEmpty { return "正在加载实体…" }
        return "\(entities.count) 个实体"
    }

    var lastUpdatedText: String {
        guard let lastStateAt else { return "" }
        return "更新于 \(FileFormat.clock(Date().timeIntervalSince(lastStateAt)))前"
    }

    static func normalizeBaseURL(_ raw: String) -> URL? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "http://" + text }
        guard var comps = URLComponents(string: text),
              let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = comps.host, !host.isEmpty else { return nil }
        comps.query = nil
        comps.fragment = nil
        var path = comps.path
        while path.hasSuffix("/") { path.removeLast() }
        comps.path = path
        return comps.url
    }

    // MARK: 连接

    func connect(baseURLText: String, token newToken: String) async {
        guard !connecting else { return }
        guard let url = Self.normalizeBaseURL(baseURLText) else {
            error = HAErrorInfo(
                title: "地址无效",
                detail: "请填写 Home Assistant 地址，例如 http://192.168.1.10:8123 或 http://homeassistant.local:8123。")
            return
        }
        let trimmedToken = newToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveToken = trimmedToken.isEmpty ? token : trimmedToken
        guard !effectiveToken.isEmpty else {
            error = HAErrorInfo(
                title: "缺少访问令牌",
                detail: "在 Home Assistant 网页版「个人资料 → 安全 → 长期访问令牌」创建一个令牌，粘贴到这里。")
            return
        }
        connecting = true
        statusText = "正在验证地址和令牌…"
        error = nil
        disconnectWebSocket()
        defer {
            connecting = false
            loadingStates = false
        }

        let previousBase = baseURL
        let previousToken = token
        baseURL = url
        token = effectiveToken
        do {
            _ = try await request(path: "api/")
            loadingStates = true
            let list = try await fetchStates()
            guard isCurrent(url: url, token: effectiveToken) else { return }
            entities = list
            lastStateAt = Date()
            savedBaseURL = url.absoluteString
            UserDefaults.standard.set(url.absoluteString, forKey: Self.baseURLKey)
            if !trimmedToken.isEmpty {
                HAKeychain.save(trimmedToken)
                token = trimmedToken
                hasSavedToken = true
            } else {
                // 使用已有保存令牌连接成功，保持 Keychain 原样。
                hasSavedToken = true
            }
            isConnected = true
            statusText = "已连接"
            startWebSocket()
        } catch {
            baseURL = previousBase
            token = previousToken
            self.error = Self.errorInfo(error, baseURL: url)
        }
    }

    private func isCurrent(url: URL, token: String) -> Bool {
        baseURL == url && self.token == token
    }

    func disconnect() {
        disconnectWebSocket()
        isConnected = false
        entities = []
        pendingIds = []
        liveConnected = false
        statusText = ""
        error = nil
    }

    func clearSavedConfig() {
        disconnect()
        HAKeychain.delete()
        UserDefaults.standard.removeObject(forKey: Self.baseURLKey)
        savedBaseURL = ""
        token = ""
        hasSavedToken = false
    }

    func close() {
        disconnectWebSocket()
    }

    // MARK: REST

    private func fetchStates() async throws -> [HAEntity] {
        guard let baseURL, !token.isEmpty else { return [] }
        let (data, response) = try await rawRequest(baseURL: baseURL, path: "api/states",
                                                    method: "GET", body: nil, timeout: 10)
        try Self.check(response, data: data)
        guard let array = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw HARequestError.message("返回内容不是实体列表")
        }
        return Self.sorted(array.compactMap(HAEntity.init(dict:)))
    }

    func reloadStates() async {
        guard baseURL != nil, !token.isEmpty else { return }
        loadingStates = true
        defer { loadingStates = false }
        do {
            entities = try await fetchStates()
            lastStateAt = Date()
        } catch {
            self.error = Self.errorInfo(error, baseURL: baseURL)
        }
    }

    func refresh() async {
        guard isConnected else { return }
        await reloadStates()
        if !liveConnected { startWebSocket() }
    }

    func toggle(_ entity: HAEntity) async {
        guard let service = HAEntity.toggleService(for: entity.entityId) else { return }
        guard !pendingIds.contains(entity.entityId) else { return }
        let old = entity
        pendingIds.insert(entity.entityId)
        defer { pendingIds.remove(entity.entityId) }
        // 先乐观更新，WS/REST 回包后再以服务端为准。
        let newState: String
        if entity.isOn {
            newState = entity.domain == "cover" ? "closed" : "off"
        } else {
            newState = entity.domain == "cover" ? "open" : "on"
        }
        replaceState(entityId: entity.entityId, state: newState)
        do {
            let body = try JSONSerialization.data(withJSONObject: ["entity_id": entity.entityId])
            let (data, response) = try await rawRequest(
                baseURL: baseURL!, path: "api/services/\(service)",
                method: "POST", body: body, timeout: 10)
            try Self.check(response, data: data)
            if let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for dict in array {
                    if let updated = HAEntity(dict: dict) {
                        merge(updated)
                    }
                }
            }
            lastStateAt = Date()
        } catch {
            replaceState(entityId: old.entityId, state: old.state)
            self.error = Self.errorInfo(error, baseURL: baseURL)
        }
    }

    private func rawRequest(baseURL: URL, path: String, method: String,
                            body: Data?, timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: baseURL.absoluteString + "/" + path) else {
            throw HARequestError.message("地址无效")
        }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        req.httpBody = body
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout + 2
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw HARequestError.message("服务器返回了无效响应")
        }
        return (data, http)
    }

    private func request(path: String) async throws -> Data {
        let (data, response) = try await rawRequest(
            baseURL: baseURL!, path: path, method: "GET", body: nil, timeout: 8)
        try Self.check(response, data: data)
        return data
    }

    private static func check(_ response: HTTPURLResponse, data: Data) throws {
        guard (200...299).contains(response.statusCode) else {
            let body = String(data: data.prefix(160), encoding: .utf8)?
                .replacingOccurrences(of: "\n", with: " ") ?? ""
            switch response.statusCode {
            case 401, 403:
                throw HARequestError.http(response.statusCode, body,
                                          "令牌无效、已过期或没有权限。请重新创建长期访问令牌。")
            case 404:
                throw HARequestError.http(response.statusCode, body,
                                          "地址不对：没有找到 Home Assistant API。检查端口（默认 8123）和是否带了多余的路径。")
            default:
                throw HARequestError.http(response.statusCode, body,
                                          "Home Assistant 返回 HTTP \(response.statusCode)。")
            }
        }
    }

    // MARK: WebSocket

    private func webSocketURL() -> URL? {
        guard let baseURL, var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
        else { return nil }
        comps.scheme = baseURL.scheme == "https" ? "wss" : "ws"
        let path = comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path
        comps.path = path + "/api/websocket"
        return comps.url
    }

    private func startWebSocket() {
        disconnectWebSocket()
        guard let wsURL = webSocketURL(), !token.isEmpty else { return }
        wsGeneration += 1
        let generation = wsGeneration
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: config)
        let task = session.webSocketTask(with: wsURL)
        webSocketSession = session
        webSocketTask = task
        task.resume()
        let tokenValue = token
        webSocketLoop = Task { [weak self] in
            await self?.runWebSocket(task: task, token: tokenValue, generation: generation)
        }
    }

    private func disconnectWebSocket() {
        wsGeneration += 1
        webSocketLoop?.cancel()
        webSocketLoop = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
        webSocketSession?.invalidateAndCancel()
        webSocketSession = nil
        liveConnected = false
    }

    func reconnectLive() {
        guard isConnected else { return }
        startWebSocket()
    }

    private func runWebSocket(task: URLSessionWebSocketTask, token: String,
                              generation: Int) async {
        do {
            let hello = try await Self.receiveText(task, timeout: 10)
            guard generation == wsGeneration else { return }
            guard let helloData = hello.data(using: .utf8),
                  let helloObj = try? JSONSerialization.jsonObject(with: helloData) as? [String: Any],
                  (helloObj["type"] as? String) == "auth_required" else {
                throw HARequestError.message("WebSocket 握手异常：服务器没有要求认证")
            }
            let authPayload = try JSONSerialization.data(
                withJSONObject: ["type": "auth", "access_token": token])
            let authString = String(data: authPayload, encoding: .utf8) ?? "{}"
            try await task.send(.string(authString))
            let authReply = try await Self.receiveText(task, timeout: 10)
            guard generation == wsGeneration else { return }
            guard let authData = authReply.data(using: .utf8),
                  let authObj = try? JSONSerialization.jsonObject(with: authData) as? [String: Any],
                  let type = authObj["type"] as? String else {
                throw HARequestError.message("WebSocket 认证响应无法解析")
            }
            if type == "auth_invalid" {
                throw HARequestError.message("令牌被 Home Assistant 拒绝。请重新创建长期访问令牌。")
            }
            guard type == "auth_ok" else {
                throw HARequestError.message("WebSocket 认证失败（\(type)）")
            }
            let subscribe = try JSONSerialization.data(withJSONObject: [
                "id": 1,
                "type": "subscribe_events",
                "event_type": "state_changed",
            ])
            try await task.send(.string(String(data: subscribe, encoding: .utf8) ?? "{}"))
            liveConnected = true
            statusText = "实时更新已连接"
            while !Task.isCancelled {
                let text = try await Self.receiveText(task, timeout: nil)
                guard generation == wsGeneration else { return }
                handleWebSocketMessage(text)
            }
        } catch {
            guard generation == wsGeneration else { return }
            liveConnected = false
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            statusText = "实时更新已断开，可点「重连」"
            if let ha = error as? HARequestError {
                self.error = Self.errorInfo(ha, baseURL: baseURL)
            }
        }
    }

    private func handleWebSocketMessage(_ text: String) {
        guard let data = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        guard (obj["type"] as? String) == "event",
              let event = obj["event"] as? [String: Any],
              let payload = event["data"] as? [String: Any],
              let newState = payload["new_state"] as? [String: Any],
              let entity = HAEntity(dict: newState) else { return }
        merge(entity)
        lastStateAt = Date()
    }

    nonisolated private static func decodeWebSocketMessage(
        _ message: URLSessionWebSocketTask.Message
    ) throws -> String {
        switch message {
        case .string(let text):
            return text
        case .data(let data):
            guard let text = String(data: data, encoding: .utf8) else {
                throw HARequestError.message("WebSocket 返回了非文本消息")
            }
            return text
        @unknown default:
            throw HARequestError.message("WebSocket 消息类型不支持")
        }
    }

    private static func receiveText(_ task: URLSessionWebSocketTask,
                                    timeout: TimeInterval?) async throws -> String {
        guard let timeout else {
            return try decodeWebSocketMessage(try await task.receive())
        }
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try Self.decodeWebSocketMessage(try await task.receive())
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                throw URLError(.timedOut)
            }
            guard let first = try await group.next() else {
                throw HARequestError.message("WebSocket 没有响应")
            }
            group.cancelAll()
            return first
        }
    }

    // MARK: 实体合并

    private func replaceState(entityId: String, state: String) {
        guard let index = entities.firstIndex(where: { $0.entityId == entityId }) else { return }
        let old = entities[index]
        entities[index] = HAEntity(
            entityId: old.entityId, state: state, friendlyName: old.friendlyName,
            unit: old.unit, deviceClass: old.deviceClass, icon: old.icon,
            attributes: old.attributes)
    }

    private func merge(_ entity: HAEntity) {
        if let index = entities.firstIndex(where: { $0.entityId == entity.entityId }) {
            entities[index] = entity
        } else {
            entities.append(entity)
            entities = Self.sorted(entities)
        }
    }

    private static func sorted(_ list: [HAEntity]) -> [HAEntity] {
        list.sorted { lhs, rhs in
            if lhs.domain != rhs.domain {
                return lhs.domain.localizedStandardCompare(rhs.domain) == .orderedAscending
            }
            return lhs.friendlyName.localizedStandardCompare(rhs.friendlyName) == .orderedAscending
        }
    }

    // MARK: 错误文案

    static func errorInfo(_ error: Error, baseURL: URL?) -> HAErrorInfo {
        if let ha = error as? HARequestError {
            return HAErrorInfo(title: "Home Assistant 连接失败", detail: ha.message)
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut:
                return HAErrorInfo(
                    title: "连接超时",
                    detail: "Home Assistant 没有在限定时间内响应。确认服务正在运行、地址和端口正确（默认 8123），手机和服务器在同一局域网。")
            case .cannotConnectToHost, .cannotFindHost, .networkConnectionLost,
                 .dnsLookupFailed:
                return HAErrorInfo(
                    title: "无法连接 Home Assistant",
                    detail: "确认地址和端口正确（如 http://192.168.1.10:8123）、Home Assistant 已启动，且手机与它网络互通。\(urlError.localizedDescription)")
            case .notConnectedToInternet:
                return HAErrorInfo(title: "没有网络连接", detail: "先连接 Wi-Fi 或蜂窝网络再试。")
            case .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid:
                return HAErrorInfo(
                    title: "HTTPS 证书不受信任",
                    detail: "家用 Home Assistant 常见自签证书，iOS 默认会拒绝。局域网建议直接用 http://IP:8123；走 HTTPS 请配置受信任证书或反向代理。")
            case .appTransportSecurityRequiresSecureConnection:
                return HAErrorInfo(
                    title: "系统阻止了明文 HTTP",
                    detail: "请使用局域网地址（http://192.168.x.x:8123）；公网 HTTPS 地址请确认证书有效。")
            default:
                return HAErrorInfo(
                    title: "无法连接 Home Assistant",
                    detail: urlError.localizedDescription)
            }
        }
        return HAErrorInfo(title: "Home Assistant 连接失败", detail: error.localizedDescription)
    }
}

enum HARequestError: LocalizedError {
    case message(String)
    case http(Int, String, String)

    var message: String {
        switch self {
        case .message(let text): return text
        case .http(_, _, let text): return text
        }
    }

    var errorDescription: String? { message }
}

extension HAEntity {
    init?(dict: [String: Any]) {
        guard let entityId = dict["entity_id"] as? String, !entityId.isEmpty else { return nil }
        let state = (dict["state"] as? String) ?? "unknown"
        let attrs = (dict["attributes"] as? [String: Any]) ?? [:]
        let friendly = (attrs["friendly_name"] as? String)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let unit = attrs["unit_of_measurement"] as? String
        let deviceClass = attrs["device_class"] as? String
        let icon = attrs["icon"] as? String
        var flat: [String: String] = [:]
        for (key, value) in attrs {
            flat[key] = Self.stringValue(value)
        }
        self.init(entityId: entityId,
                  state: state,
                  friendlyName: (friendly?.isEmpty == false) ? friendly! : entityId,
                  unit: unit?.isEmpty == true ? nil : unit,
                  deviceClass: deviceClass,
                  icon: icon,
                  attributes: flat)
    }

    private static func stringValue(_ value: Any) -> String {
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        if value is NSNull { return "—" }
        if let data = try? JSONSerialization.data(
            withJSONObject: value, options: [.prettyPrinted, .fragmentsAllowed]),
           let text = String(data: data, encoding: .utf8) {
            return text.replacingOccurrences(of: "\n", with: " ")
        }
        return String(describing: value)
    }
}
