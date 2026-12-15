//
//  BridgeRouter.swift
//  boringNotch
//
//  Routes authenticated HTTP requests from the local bridge to widgets and stores.
//

import Foundation

@MainActor
final class BridgeRouter {
    static let shared = BridgeRouter()

    private struct HealthResponse: Encodable {
        let ok: Bool
        let app: String
        let version: String
        let bridge: String
    }

    private struct HelloResponse: Encodable {
        let ok: Bool
        let port: Int
        let token: String
    }

    private struct WidgetInfo: Encodable {
        let id: String
        let title: String
        let icon: String
        let slots: [String]
        let defaultEnabled: Bool
        let enabled: Bool
    }

    private struct WidgetsResponse: Encodable {
        let widgets: [WidgetInfo]
        let states: [String: WidgetStateEntry]
    }

    private struct OKIDResponse: Encodable {
        let ok: Bool
        let id: String
    }

    private struct WidgetStateResponse: Encodable {
        let ok: Bool
        let id: String
        let state: WidgetStateEntry
    }

    private struct SessionsResponse: Encodable {
        let sessions: [AgentSession]
    }

    private struct ShelfAddResponse: Encodable {
        let ok: Bool
        let added: Int
        let failed: [String]
    }

    private struct UsageListResponse: Encodable {
        let usage: [AgentUsageEntry]
    }

    private struct ShelfRemoveResponse: Encodable {
        let ok: Bool
        let removed: Int
    }

    private struct LocalSendDeviceInfo: Encodable {
        let alias: String
        let deviceModel: String?
        let deviceType: String?
        let ip: String
        let port: Int
        let fingerprint: String
        let version: String
        let https: Bool
    }

    private struct LocalSendScanResponse: Encodable {
        let devices: [LocalSendDeviceInfo]
    }

    private init() {}

    func route(_ request: BridgeRequest) async -> BridgeResponse {
        let parts = request.path
            .split(separator: "/", omittingEmptySubsequences: true)
            .map { String($0).removingPercentEncoding ?? String($0) }

        if request.method == "GET" && parts == ["v1", "health"] {
            return .json(200, HealthResponse(ok: true, app: "boringNotch", version: appVersion, bridge: "local"))
        }

        // CLI handshake: browser requests always carry an Origin header and cannot set
        // custom headers without a CORS preflight, which this server never allows.
        if request.method == "GET" && parts == ["v1", "hello"] {
            guard request.headers["x-notch-client"] == "cli", request.headers["origin"] == nil else {
                return .error(403, "Forbidden")
            }
            guard let port = BridgeServer.shared.port, BridgeServer.shared.isRunning else {
                return .error(503, "Bridge is not ready")
            }
            return .json(200, HelloResponse(ok: true, port: port, token: BridgeServer.shared.token))
        }

        guard isAuthorized(request) else {
            return .error(401, "Unauthorized: missing or invalid bearer token")
        }

        switch (request.method, parts) {
        case ("GET", ["v1", "widgets"]):
            return widgetsResponse()

        case ("POST", ["v1", "notify"]):
            return handleNotify(request.body)

        case ("POST", let p) where p.count == 4 && p[0] == "v1" && p[1] == "widgets" && p[3] == "state":
            return handleSetWidgetState(widgetID: p[2], request: request)

        case ("DELETE", let p) where p.count == 4 && p[0] == "v1" && p[1] == "widgets" && p[3] == "state":
            let widgetID = p[2]
            guard !widgetID.isEmpty else { return .error(400, "Missing widget id") }
            WidgetStateStore.shared.clear(widgetID: widgetID)
            return .ok()

        case ("GET", ["v1", "agents", "sessions"]):
            return .json(200, SessionsResponse(sessions: AgentSessionStore.shared.sortedSessions))

        case ("POST", ["v1", "agents", "sessions"]):
            return handleUpsertAgentSession(request.body)

        case ("DELETE", let p) where p.count == 4 && p[0] == "v1" && p[1] == "agents" && p[2] == "sessions":
            let sessionID = p[3]
            guard !sessionID.isEmpty else { return .error(400, "Missing session id") }
            AgentSessionStore.shared.remove(id: sessionID)
            return .ok()

        case ("GET", ["v1", "usage"]):
            return .json(200, UsageListResponse(usage: AgentUsageStore.shared.sortedEntries))

        case ("POST", ["v1", "usage"]):
            return handleUsage(request.body)

        case ("DELETE", let p) where p.count == 3 && p[0] == "v1" && p[1] == "usage":
            let source = p[2]
            guard !source.isEmpty else { return .error(400, "Missing usage source") }
            AgentUsageStore.shared.remove(source: source)
            return .ok()

        case ("POST", ["v1", "shelf", "add"]):
            return handleShelfAdd(request.body)

        case ("POST", ["v1", "shelf", "remove"]):
            return handleShelfRemove(request.body)

        case ("GET", ["v1", "localsend", "devices"]):
            let devices = await LocalSendClient().discoverDevices(includeOwnAddresses: true)
            let infos = devices.map {
                LocalSendDeviceInfo(
                    alias: $0.alias,
                    deviceModel: $0.deviceModel,
                    deviceType: $0.deviceType,
                    ip: $0.ip,
                    port: $0.port,
                    fingerprint: $0.fingerprint,
                    version: $0.version,
                    https: $0.useHTTPS
                )
            }
            return .json(200, LocalSendScanResponse(devices: infos))

        default:
            return .error(404, "Not found: \(request.method) \(request.path)")
        }
    }

    // MARK: - Auth

    private func isAuthorized(_ request: BridgeRequest) -> Bool {
        guard let header = request.headers["authorization"] else { return false }
        let components = header.split(separator: " ", maxSplits: 1).map(String.init)
        guard components.count == 2, components[0].lowercased() == "bearer" else { return false }
        let expected = BridgeServer.shared.token
        return !expected.isEmpty && components[1] == expected
    }

    // MARK: - Decoding helpers

    private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }

    // MARK: - Handlers

    private func widgetsResponse() -> BridgeResponse {
        let registry = WidgetRegistry.shared
        let now = Date()
        let widgets = registry.descriptors.map { descriptor in
            WidgetInfo(
                id: descriptor.id,
                title: descriptor.title,
                icon: descriptor.icon,
                slots: descriptor.slots.map(\.rawValue),
                defaultEnabled: descriptor.defaultEnabled,
                enabled: registry.isEnabled(descriptor.id)
            )
        }
        let states = WidgetStateStore.shared.states.filter { _, entry in
            guard let expiresAt = entry.expiresAt else { return true }
            return expiresAt > now
        }
        return .json(200, WidgetsResponse(widgets: widgets, states: states))
    }

    private func handleNotify(_ body: Data) -> BridgeResponse {
        do {
            let request = try decode(BridgeNotifyRequest.self, from: body)
            let title = (request.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let text = (request.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty || !text.isEmpty else {
                return .error(400, "Notification must contain a title or a body")
            }

            let priority = (request.priority ?? "normal").lowercased()
            let duration = request.duration ?? (priority == "high" ? 6 : 4)
            let item = BridgeNotificationItem(
                id: request.id ?? UUID().uuidString,
                title: title.isEmpty ? "Boring Notch" : title,
                body: text,
                icon: request.icon,
                sound: request.sound ?? false,
                duration: duration,
                priority: priority,
                action: request.action
            )
            BridgeNotificationService.shared.enqueue(item)
            return .json(200, OKIDResponse(ok: true, id: item.id))
        } catch {
            return .error(400, "Invalid notification payload: \(error.localizedDescription)")
        }
    }

    private func handleSetWidgetState(widgetID: String, request: BridgeRequest) -> BridgeResponse {
        guard !widgetID.isEmpty else { return .error(400, "Missing widget id") }
        guard !request.body.isEmpty else { return .error(400, "Missing request body") }

        do {
            let value = try JSONDecoder().decode(JSONValue.self, from: request.body)
            var payload = value
            var ttl: Double?

            if case .object(let object) = value,
               let innerPayload = object["payload"] {
                payload = innerPayload
                if case .number(let seconds)? = object["ttl"] {
                    ttl = seconds
                }
            }
            if ttl == nil, let rawTTL = request.query["ttl"], let seconds = Double(rawTTL) {
                ttl = seconds
            }

            let entry = WidgetStateStore.shared.setState(widgetID: widgetID, payload: payload, ttl: ttl)
            return .json(200, WidgetStateResponse(ok: true, id: widgetID, state: entry))
        } catch {
            return .error(400, "Invalid JSON body: \(error.localizedDescription)")
        }
    }

    private func handleUpsertAgentSession(_ body: Data) -> BridgeResponse {
        do {
            let update = try decode(AgentSessionUpdate.self, from: body)
            let id = update.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return .error(400, "Missing session id") }
            let session = AgentSessionStore.shared.upsert(update)
            return .json(200, session)
        } catch {
            return .error(400, "Invalid agent session payload: \(error.localizedDescription)")
        }
    }

    private func handleUsage(_ body: Data) -> BridgeResponse {
        do {
            let request = try decode(BridgeUsageRequest.self, from: body)
            let source = request.source.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !source.isEmpty else { return .error(400, "Missing usage source") }
            let entry = AgentUsageStore.shared.set(request)
            return .json(200, entry)
        } catch {
            return .error(400, "Invalid usage payload: \(error.localizedDescription)")
        }
    }

    private func handleShelfAdd(_ body: Data) -> BridgeResponse {
        do {
            let request = try decode(BridgeShelfAddRequest.self, from: body)
            let inboxRoot = BridgePaths.inboxDirectory.standardizedFileURL
            let batch = inboxRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
            var newItems: [ShelfItem] = []
            var failed: [String] = []

            for file in request.files {
                let name = (file.name as NSString).lastPathComponent.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, name != ".", name != "..", name != "/" else {
                    failed.append(file.name)
                    continue
                }
                guard let data = Data(base64Encoded: file.data) else {
                    failed.append(file.name)
                    continue
                }
                do {
                    try FileManager.default.createDirectory(at: batch, withIntermediateDirectories: true)
                    let url = batch.appendingPathComponent(name)
                    try data.write(to: url, options: .atomic)
                    let bookmark = try Bookmark(url: url)
                    newItems.append(ShelfItem(kind: .file(bookmark: bookmark.data), isTemporary: false))
                } catch {
                    failed.append(file.name)
                }
            }

            if newItems.isEmpty {
                try? FileManager.default.removeItem(at: batch)
            } else {
                ShelfStateViewModel.shared.add(newItems)
            }
            return .json(200, ShelfAddResponse(ok: failed.isEmpty, added: newItems.count, failed: failed))
        } catch {
            return .error(400, "Invalid shelf payload: \(error.localizedDescription)")
        }
    }

    private func handleShelfRemove(_ body: Data) -> BridgeResponse {
        do {
            let request = try decode(BridgeShelfRemoveRequest.self, from: body)
            let names = Set(request.names.map { ($0 as NSString).lastPathComponent })
            let shelf = ShelfStateViewModel.shared
            let matches = shelf.items.filter { item in
                if names.contains(item.displayName) { return true }
                if let url = item.fileURL, names.contains(url.lastPathComponent) { return true }
                return false
            }
            for item in matches {
                if let url = item.fileURL, url.path.hasPrefix(BridgePaths.inboxDirectory.path) {
                    try? FileManager.default.removeItem(at: url)
                }
                shelf.remove(item)
            }
            return .json(200, ShelfRemoveResponse(ok: true, removed: matches.count))
        } catch {
            return .error(400, "Invalid shelf payload: \(error.localizedDescription)")
        }
    }
}
