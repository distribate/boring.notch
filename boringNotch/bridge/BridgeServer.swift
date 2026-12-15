//
//  BridgeServer.swift
//  boringNotch
//
//  Loopback-only HTTP server for the local bridge (CLI, scripts, agents).
//

import Combine
import Defaults
import Foundation
import Network
import Security

// MARK: - Connection handler

private final class BridgeConnectionHandler: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let onClose: @Sendable () -> Void
    private var buffer = Data()
    private var finished = false
    private var closed = false
    private var timeoutWork: DispatchWorkItem?

    init(connection: NWConnection, queue: DispatchQueue, onClose: @escaping @Sendable () -> Void) {
        self.connection = connection
        self.queue = queue
        self.onClose = onClose
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.close()
            default:
                break
            }
        }
        connection.start(queue: queue)

        let work = DispatchWorkItem { [weak self] in
            self?.sendResponse(.error(408, "Request timeout"))
        }
        timeoutWork = work
        queue.asyncAfter(deadline: .now() + 10, execute: work)
        receive()
    }

    func cancel() {
        close()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
            }
            if self.tryHandleRequest() { return }
            if error != nil || isComplete {
                self.close()
                return
            }
            self.receive()
        }
    }

    private func tryHandleRequest() -> Bool {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let headerRange = buffer.range(of: delimiter) else {
            if buffer.count > 64 * 1024 {
                sendResponse(.error(413, "Headers too large"))
                return true
            }
            return false
        }

        let headerData = buffer.subdata(in: buffer.startIndex..<headerRange.lowerBound)
        guard let headerString = String(data: headerData, encoding: .utf8) else {
            sendResponse(.error(400, "Bad request"))
            return true
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendResponse(.error(400, "Bad request"))
            return true
        }
        let parts = requestLine.split(separator: " ").map(String.init)
        guard parts.count >= 2 else {
            sendResponse(.error(400, "Bad request"))
            return true
        }

        let method = parts[0].uppercased()
        let target = parts[1]

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = value
        }

        let contentLength = Int(headers["content-length"] ?? "0") ?? 0
        let maxBodySize = target.hasPrefix("/v1/shelf/add") ? 200_000_000 : 1_000_000
        guard contentLength >= 0, contentLength <= maxBodySize else {
            sendResponse(.error(413, "Payload too large"))
            return true
        }

        let bodyStart = headerRange.upperBound
        let availableBody = buffer.count - buffer.distance(from: buffer.startIndex, to: bodyStart)
        guard availableBody >= contentLength else { return false }

        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let body = buffer.subdata(in: bodyStart..<bodyEnd)
        let (path, query) = Self.parseTarget(target)
        let request = BridgeRequest(method: method, path: path, query: query, headers: headers, body: body)

        timeoutWork?.cancel()
        Task { [weak self] in
            let response = await BridgeRouter.shared.route(request)
            guard let self else { return }
            self.queue.async {
                self.sendResponse(response)
            }
        }
        return true
    }

    private static func parseTarget(_ target: String) -> (String, [String: String]) {
        guard let queryIndex = target.firstIndex(of: "?") else { return (target, [:]) }
        let path = String(target[..<queryIndex])
        let queryString = String(target[target.index(after: queryIndex)...])
        var query: [String: String] = [:]
        for pair in queryString.split(separator: "&") {
            let keyValue = pair.split(separator: "=", maxSplits: 1).map(String.init)
            let key = (keyValue.first ?? "").removingPercentEncoding ?? (keyValue.first ?? "")
            let value = keyValue.count > 1 ? (keyValue[1].removingPercentEncoding ?? keyValue[1]) : ""
            if !key.isEmpty { query[key] = value }
        }
        return (path, query)
    }

    private func sendResponse(_ response: BridgeResponse) {
        queue.async { [weak self] in
            guard let self, !self.finished else { return }
            self.finished = true
            self.timeoutWork?.cancel()

            var head = "HTTP/1.1 \(response.status) \(Self.reason(for: response.status))\r\n"
            var headers = response.headers
            headers["Content-Length"] = String(response.body.count)
            headers["Connection"] = "close"
            headers["Cache-Control"] = "no-store"
            for (key, value) in headers {
                head += "\(key): \(value)\r\n"
            }
            head += "\r\n"

            var payload = Data(head.utf8)
            payload.append(response.body)
            self.connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
                self?.connection.cancel()
            })
            self.queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.close()
            }
        }
    }

    private func close() {
        if closed { return }
        closed = true
        finished = true
        timeoutWork?.cancel()
        connection.cancel()
        onClose()
    }

    private static func reason(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 404: return "Not Found"
        case 408: return "Request Timeout"
        case 413: return "Payload Too Large"
        case 500: return "Internal Server Error"
        default: return "OK"
        }
    }
}

// MARK: - Server

@MainActor
final class BridgeServer: ObservableObject {
    static let shared = BridgeServer()

    @Published private(set) var isRunning = false
    @Published private(set) var port: Int?
    @Published private(set) var token: String = ""
    @Published private(set) var lastError: String?

    private var listener: NWListener?
    private var connections: [ObjectIdentifier: BridgeConnectionHandler] = [:]
    private let queue = DispatchQueue(label: "com.boringnotch.bridge")
    private var cancellables = Set<AnyCancellable>()
    private var discoveryObserver: NSObjectProtocol?

    private init() {
        Defaults.publisher(.bridgeEnabled).dropFirst().sink { [weak self] change in
            Task { @MainActor in
                if change.newValue {
                    self?.start()
                } else {
                    self?.stop()
                }
            }
        }.store(in: &cancellables)

        Defaults.publisher(.bridgePort).dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                guard let self, Defaults[.bridgeEnabled] else { return }
                self.stop()
                self.start()
            }
        }.store(in: &cancellables)
    }

    func startIfNeeded() {
        if Defaults[.bridgeEnabled] {
            start()
        }
    }

    func start() {
        guard listener == nil else { return }
        let preferred = min(max(Defaults[.bridgePort], 1024), 65535)
        token = loadOrCreateToken()
        lastError = nil
        startListener(port: preferred, attemptsLeft: 9)
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
        port = nil
        for handler in connections.values {
            handler.cancel()
        }
        connections.removeAll()
        try? FileManager.default.removeItem(at: BridgePaths.bridgeFile)
        if let discoveryObserver {
            DistributedNotificationCenter.default().removeObserver(discoveryObserver)
            self.discoveryObserver = nil
        }
    }

    @discardableResult
    func regenerateToken() -> String {
        let newToken = Self.generateToken()
        Defaults[.bridgeToken] = newToken
        token = newToken
        if let port, isRunning {
            writeBridgeInfo(port: port, token: newToken)
        }
        return newToken
    }

    // MARK: - Listener

    private func startListener(port: Int, attemptsLeft: Int) {
        guard port <= 65535, let nwPort = NWEndpoint.Port(rawValue: UInt16(port)) else {
            isRunning = false
            lastError = "No free localhost port available"
            return
        }

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        parameters.allowLocalEndpointReuse = true

        let newListener: NWListener
        do {
            newListener = try NWListener(using: parameters)
        } catch {
            if attemptsLeft > 0 {
                startListener(port: port + 1, attemptsLeft: attemptsLeft - 1)
            } else {
                lastError = error.localizedDescription
            }
            return
        }

        self.listener = newListener
        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            Task { @MainActor [weak self, weak newListener] in
                guard let self, let newListener, self.listener === newListener else { return }
                switch state {
                case .ready:
                    self.isRunning = true
                    self.port = port
                    self.lastError = nil
                    self.writeBridgeInfo(port: port, token: self.token)
                    self.setupDistributedDiscovery()
                case .failed(let error):
                    newListener.cancel()
                    self.listener = nil
                    self.isRunning = false
                    self.port = nil
                    if attemptsLeft > 0 {
                        self.startListener(port: port + 1, attemptsLeft: attemptsLeft - 1)
                    } else {
                        self.lastError = error.localizedDescription
                        try? FileManager.default.removeItem(at: BridgePaths.bridgeFile)
                    }
                case .cancelled:
                    self.isRunning = false
                    self.port = nil
                default:
                    break
                }
            }
        }
        newListener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor [weak self] in
                self?.accept(connection)
            }
        }
        newListener.start(queue: queue)
    }

    /// The CLI runs outside the app sandbox and cannot read the container bridge file.
    /// It asks for the connection details via distributed notifications instead.
    private func setupDistributedDiscovery() {
        let center = DistributedNotificationCenter.default()
        if let discoveryObserver {
            center.removeObserver(discoveryObserver)
        }
        let discoverName = Notification.Name("com.boringnotch.bridge.discover")
        let infoName = Notification.Name("com.boringnotch.bridge.info")
        discoveryObserver = center.addObserver(forName: discoverName, object: nil, queue: OperationQueue.main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isRunning, let port = self.port else { return }
                let userInfo: [String: Any] = ["port": port, "token": self.token]
                center.postNotificationName(infoName, object: nil, userInfo: userInfo, deliverImmediately: true)
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        let id = ObjectIdentifier(connection)
        let handler = BridgeConnectionHandler(connection: connection, queue: queue) { [weak self] in
            Task { @MainActor [weak self] in
                self?.connections.removeValue(forKey: id)
            }
        }
        connections[id] = handler
        handler.start()
    }

    // MARK: - Token & discovery file

    private func loadOrCreateToken() -> String {
        let existing = Defaults[.bridgeToken]
        if !existing.isEmpty {
            return existing
        }
        let newToken = Self.generateToken()
        Defaults[.bridgeToken] = newToken
        return newToken
    }

    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
                + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func writeBridgeInfo(port: Int, token: String) {
        let info = BridgeInfo(
            port: port,
            token: token,
            pid: getpid(),
            version: appVersion,
            startedAt: Date()
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(info) else { return }
        do {
            let url = BridgePaths.bridgeFile
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            lastError = "Failed to write bridge file: \(error.localizedDescription)"
        }
    }
}
