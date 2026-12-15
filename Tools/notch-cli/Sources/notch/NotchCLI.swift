import Foundation

struct CLIError: Error {
    let message: String
    let exitCode: Int32

    init(_ message: String, exitCode: Int32 = 1) {
        self.message = message
        self.exitCode = exitCode
    }
}

struct BridgeConfig: Decodable {
    let port: Int
    let token: String
}

enum Bridge {
    static func fileURL() -> URL {
        if let override = ProcessInfo.processInfo.environment["BORINGNOTCH_BRIDGE_FILE"], !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return URL(fileURLWithPath: "/private/tmp/boringnotch-bridge-\(getuid()).json")
    }

    static func dataDirectory() -> URL {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return URL(fileURLWithPath: "\(home)/Library/Containers/theboringteam.boringnotch/Data/Library/Application Support/BoringNotch")
    }

    static func loadConfig() async throws -> BridgeConfig {
        if let override = ProcessInfo.processInfo.environment["BORINGNOTCH_BRIDGE_FILE"], !override.isEmpty {
            let url = URL(fileURLWithPath: override)
            guard let data = try? Data(contentsOf: url) else {
                throw CLIError("Bridge file not found at \(url.path).")
            }
            do {
                return try JSONDecoder().decode(BridgeConfig.self, from: data)
            } catch {
                throw CLIError("Invalid bridge file at \(url.path): \(error.localizedDescription)")
            }
        }

        // The app is sandboxed, so its container is not readable by the CLI.
        // Perform a loopback handshake to learn the active port and bearer token.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 0.4
        configuration.timeoutIntervalForResource = 0.4
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        if let explicitPort = ProcessInfo.processInfo.environment["BORINGNOTCH_BRIDGE_PORT"], let port = Int(explicitPort),
           let config = await hello(port: port, session: session) {
            return config
        }
        for port in 45821...45840 {
            if let config = await hello(port: port, session: session) {
                return config
            }
        }
        throw CLIError("Boring Notch is not running or the local bridge is disabled. Open Boring Notch and enable Settings → Widgets → Local API & CLI.")
    }

    private static func hello(port: Int, session: URLSession) async -> BridgeConfig? {
        guard let url = URL(string: "http://127.0.0.1:\(port)/v1/hello") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = 0.4
        request.setValue("cli", forHTTPHeaderField: "X-Notch-Client")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let token = object["token"] as? String,
              let resolvedPort = object["port"] as? Int,
              !token.isEmpty else {
            return nil
        }
        return BridgeConfig(port: resolvedPort, token: token)
    }

    static func request(
        _ method: String,
        _ path: String,
        body: Data? = nil,
        authenticated: Bool = true,
        config: BridgeConfig? = nil
    ) async throws -> (Int, Data) {
        let cfg: BridgeConfig
        if let config {
            cfg = config
        } else {
            cfg = try await loadConfig()
        }
        guard let url = URL(string: "http://127.0.0.1:\(cfg.port)\(path)") else {
            throw CLIError("Invalid local bridge URL")
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if authenticated {
            request.setValue("Bearer \(cfg.token)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 20
        configuration.waitsForConnectivity = false
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return (status, data)
        } catch {
            throw CLIError("Boring Notch is not reachable on 127.0.0.1:\(cfg.port). Is the app running and the local bridge enabled? (\(error.localizedDescription))")
        }
    }

    static func errorMessage(from data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = object["error"] as? String {
            return message
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Unknown error"
    }

    static func requestJSON(
        _ method: String,
        _ path: String,
        body: Data? = nil,
        authenticated: Bool = true
    ) async throws -> Data {
        let (status, data) = try await request(method, path, body: body, authenticated: authenticated)
        guard (200..<300).contains(status) else {
            throw CLIError("Request failed (HTTP \(status)): \(errorMessage(from: data))")
        }
        return data
    }

    static func encode(_ object: Any) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw CLIError("Internal error: invalid JSON payload")
        }
        return try JSONSerialization.data(withJSONObject: object, options: [])
    }

    static func prettyJSON(_ data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let string = String(data: pretty, encoding: .utf8) else {
            return String(data: data, encoding: .utf8) ?? ""
        }
        return string
    }
}

struct ParsedArgs {
    var positionals: [String] = []
    var options: [String: String] = [:]
    var flags: Set<String> = []

    init(_ args: [String], valueOptions: Set<String> = [], flagOptions: Set<String> = []) throws {
        var index = 0
        var literal = false
        while index < args.count {
            let arg = args[index]
            if literal {
                positionals.append(arg)
                index += 1
                continue
            }
            if arg == "--" {
                literal = true
                index += 1
                continue
            }
            if arg.hasPrefix("--") {
                let name = String(arg.dropFirst(2))
                if valueOptions.contains(name) {
                    guard index + 1 < args.count else {
                        throw CLIError("Missing value for --\(name)")
                    }
                    options[name] = args[index + 1]
                    index += 2
                    continue
                }
                if flagOptions.contains(name) {
                    flags.insert(name)
                    index += 1
                    continue
                }
                throw CLIError("Unknown option --\(name)")
            }
            positionals.append(arg)
            index += 1
        }
    }
}

func isoNow() -> String {
    ISO8601DateFormatter().string(from: Date())
}

func formatDuration(_ seconds: TimeInterval) -> String {
    let total = Int(max(0, seconds))
    if total >= 3600 {
        return String(format: "%dh%02dm%02ds", total / 3600, (total % 3600) / 60, total % 60)
    }
    if total >= 60 {
        return String(format: "%dm%02ds", total / 60, total % 60)
    }
    return "\(total)s"
}

func pathEncoded(_ value: String) -> String {
    value.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? value
}

@main
struct NotchCLI {
    static let usage = """
    notch — local bridge CLI for Boring Notch

    USAGE
      notch status
      notch notify [message] [--title T] [--icon NAME] [--sound] [--duration SEC]
                   [--priority normal|high] [--action url:URL|path:PATH]
      notch widget list
      notch widget set <id> <json> [--ttl SECONDS]
      notch widget clear <id>
      notch agent start <id> [--title T] [--project P] [--agent A] [--model M]
                             [--state working] [--message M] [--focus-url URL] [--focus-path PATH]
                             [--focus-kind KIND] [--focus-session S]
      notch agent state <id> --state working|waiting_permission|waiting_input|done|error|cancelled|idle
                             [--message M] [--title T] [--project P] [--focus-url URL] [--focus-path PATH]
      notch agent end <id> [--state done] [--message M]
      notch agent list
      notch agent mute <id> | unmute <id>
      notch agent remove <id>
      notch agent clear [--all]
      notch usage set <source> [--percent N] [--label L] [--detail D]
      notch usage list
      notch usage clear <source>
      notch shelf add <files...>
      notch shelf remove <names...>
      notch run [--notify-start] [--title T] -- <command...>

    Environment
      BORINGNOTCH_BRIDGE_FILE  Override path to bridge.json (defaults to the app container).
    """

    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            let code = try await run(args)
            exit(code)
        } catch let error as CLIError {
            FileHandle.standardError.write(Data("notch: \(error.message)\n".utf8))
            exit(error.exitCode)
        } catch {
            FileHandle.standardError.write(Data("notch: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func run(_ args: [String]) async throws -> Int32 {
        guard let command = args.first else {
            print(usage)
            return 0
        }
        let rest = Array(args.dropFirst())

        switch command {
        case "help", "-h", "--help":
            print(usage)
            return 0
        case "status":
            try await status()
            return 0
        case "notify":
            try await notifyCommand(rest)
            return 0
        case "widget":
            try await widgetCommand(rest)
            return 0
        case "agent":
            try await agentCommand(rest)
            return 0
        case "usage":
            try await usageCommand(rest)
            return 0
        case "shelf":
            try await shelfCommand(rest)
            return 0
        case "run":
            return try await runCommand(rest)
        default:
            throw CLIError("Unknown command '\(command)'. Run `notch help`.")
        }
    }

    // MARK: - status

    static func status() async throws {
        let config = try await Bridge.loadConfig()
        let (healthStatus, healthData) = try await Bridge.request("GET", "/v1/health", authenticated: false, config: config)
        guard healthStatus == 200 else {
            throw CLIError("Bridge health check failed: \(Bridge.errorMessage(from: healthData))")
        }
        let health = try JSONSerialization.jsonObject(with: healthData) as? [String: Any]
        print("Boring Notch bridge: OK (version \(health?["version"] as? String ?? "?"))")
        print("Port: \(config.port)")

        if let widgetsData = try? await Bridge.requestJSON("GET", "/v1/widgets") {
            if let object = try? JSONSerialization.jsonObject(with: widgetsData) as? [String: Any],
               let widgets = object["widgets"] as? [[String: Any]] {
                let items = widgets.map { widget -> String in
                    let title = widget["title"] as? String ?? widget["id"] as? String ?? "?"
                    let enabled = widget["enabled"] as? Bool ?? false
                    return "\(title) [\(enabled ? "enabled" : "disabled")]"
                }
                print("Widgets: \(items.isEmpty ? "none" : items.joined(separator: ", "))")
            }
        }

        if let sessionsData = try? await Bridge.requestJSON("GET", "/v1/agents/sessions") {
            if let object = try? JSONSerialization.jsonObject(with: sessionsData) as? [String: Any],
               let sessions = object["sessions"] as? [[String: Any]] {
                let activeStates: Set<String> = ["working", "running", "waiting_permission", "waiting_input", "idle"]
                let attentionStates: Set<String> = ["waiting_permission", "waiting_input"]
                let active = sessions.filter { activeStates.contains(($0["state"] as? String ?? "").lowercased()) }.count
                let attention = sessions.filter { attentionStates.contains(($0["state"] as? String ?? "").lowercased()) }.count
                print("Agent sessions: \(sessions.count) total, \(active) active, \(attention) need attention")
            }
        }

        if let usageData = try? await Bridge.requestJSON("GET", "/v1/usage") {
            if let object = try? JSONSerialization.jsonObject(with: usageData) as? [String: Any],
               let usage = object["usage"] as? [[String: Any]], !usage.isEmpty {
                print("Usage:")
                for entry in usage {
                    let source = entry["source"] as? String ?? "?"
                    let percent = entry["percent"] as? Double
                    let label = entry["label"] as? String
                    var line = "  \(source)"
                    if let percent { line += ": \(Int(percent.rounded()))%" }
                    if let label, !label.isEmpty { line += " (\(label))" }
                    print(line)
                }
            }
        }
    }

    // MARK: - notify

    static func sendNotify(payload: [String: Any]) async throws -> String {
        let data = try Bridge.encode(payload)
        let responseData = try await Bridge.requestJSON("POST", "/v1/notify", body: data)
        if let object = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any],
           let id = object["id"] as? String {
            return id
        }
        return ""
    }

    static func notifyCommand(_ args: [String]) async throws {
        let parsed = try ParsedArgs(
            args,
            valueOptions: ["title", "icon", "duration", "priority", "action", "id"],
            flagOptions: ["sound"]
        )
        let message = parsed.positionals.joined(separator: " ")
        guard !message.isEmpty || parsed.options["title"] != nil else {
            throw CLIError("Usage: notch notify <message> [--title T] [--sound]")
        }

        var payload: [String: Any] = [:]
        if let title = parsed.options["title"] { payload["title"] = title }
        if !message.isEmpty { payload["body"] = message }
        if let icon = parsed.options["icon"] { payload["icon"] = icon }
        if parsed.flags.contains("sound") { payload["sound"] = true }
        if let duration = parsed.options["duration"], let value = Double(duration) { payload["duration"] = value }
        if let priority = parsed.options["priority"] { payload["priority"] = priority }
        if let id = parsed.options["id"] { payload["id"] = id }

        if let rawAction = parsed.options["action"] {
            let parts = rawAction.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, !parts[1].isEmpty else {
                throw CLIError("Invalid --action. Use url:https://... or path:/some/file")
            }
            let type: String
            switch parts[0].lowercased() {
            case "url", "openurl", "open": type = "openURL"
            case "path", "openpath", "file": type = "openPath"
            default: type = parts[0]
            }
            payload["action"] = ["type": type, "value": parts[1]]
        }

        let id = try await sendNotify(payload: payload)
        print("Notification sent\(id.isEmpty ? "" : " (\(id))")")
    }

    // MARK: - widget

    static func widgetCommand(_ args: [String]) async throws {
        guard let sub = args.first else {
            throw CLIError("Usage: notch widget list|set|clear")
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "list":
            let data = try await Bridge.requestJSON("GET", "/v1/widgets")
            print(Bridge.prettyJSON(data))
        case "set":
            let parsed = try ParsedArgs(rest, valueOptions: ["ttl"])
            guard parsed.positionals.count >= 2 else {
                throw CLIError("Usage: notch widget set <id> <json> [--ttl SECONDS]")
            }
            let id = parsed.positionals[0]
            let jsonString = parsed.positionals.dropFirst().joined(separator: " ")
            guard let jsonData = jsonString.data(using: .utf8),
                  let value = try? JSONSerialization.jsonObject(with: jsonData, options: [.fragmentsAllowed]) else {
                throw CLIError("Invalid JSON value: \(jsonString)")
            }
            var body: Data
            if let rawTTL = parsed.options["ttl"] {
                guard let ttl = Double(rawTTL) else { throw CLIError("Invalid --ttl value") }
                body = try Bridge.encode(["payload": value, "ttl": ttl])
            } else {
                body = try JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
            }
            _ = try await Bridge.requestJSON("POST", "/v1/widgets/\(pathEncoded(id))/state", body: body)
            print("Updated widget \(id)")
        case "clear":
            guard let id = rest.first else { throw CLIError("Usage: notch widget clear <id>") }
            _ = try await Bridge.requestJSON("DELETE", "/v1/widgets/\(pathEncoded(id))/state")
            print("Cleared widget \(id)")
        default:
            throw CLIError("Unknown widget subcommand '\(sub)'")
        }
    }

    // MARK: - agent

    static let agentValueOptions: Set<String> = [
        "id", "title", "project", "agent", "model", "state", "message", "host",
        "focus-url", "focus-path", "focus-session", "focus-kind", "muted"
    ]

    static func buildAgentPayload(id: String, parsed: ParsedArgs) throws -> [String: Any] {
        var payload: [String: Any] = ["id": id]
        if let value = parsed.options["title"] { payload["title"] = value }
        if let value = parsed.options["project"] { payload["project"] = value }
        if let value = parsed.options["agent"] { payload["agent"] = value }
        if let value = parsed.options["model"] { payload["model"] = value }
        if let value = parsed.options["state"] { payload["state"] = value.lowercased() }
        if let value = parsed.options["message"] { payload["message"] = value }
        if let value = parsed.options["host"] { payload["host"] = value }

        var focus: [String: Any] = [:]
        if let value = parsed.options["focus-kind"] { focus["kind"] = value }
        if let value = parsed.options["focus-session"] { focus["session"] = value }
        if let value = parsed.options["focus-url"] { focus["url"] = value }
        if let value = parsed.options["focus-path"] { focus["path"] = value }
        if !focus.isEmpty { payload["focus"] = focus }

        if parsed.flags.contains("muted") { payload["muted"] = true }
        if parsed.flags.contains("unmuted") { payload["muted"] = false }
        return payload
    }

    static func postAgentSession(_ payload: [String: Any]) async throws -> [String: Any] {
        let data = try await Bridge.requestJSON("POST", "/v1/agents/sessions", body: try Bridge.encode(payload))
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }

    static func agentCommand(_ args: [String]) async throws {
        guard let sub = args.first else {
            throw CLIError("Usage: notch agent start|state|end|list|mute|unmute|remove|clear")
        }
        let rest = Array(args.dropFirst())

        switch sub {
        case "start", "state", "end", "update":
            let parsed = try ParsedArgs(
                rest,
                valueOptions: agentValueOptions,
                flagOptions: ["muted", "unmuted"]
            )
            let id = parsed.positionals.first ?? parsed.options["id"]
            guard let id, !id.isEmpty else {
                throw CLIError("Missing session id. Usage: notch agent \(sub) <id> ...")
            }
            var payload = try buildAgentPayload(id: id, parsed: parsed)
            if sub == "start", payload["state"] == nil {
                payload["state"] = "working"
            }
            if sub == "end" {
                if payload["state"] == nil { payload["state"] = "done" }
                payload["endedAt"] = isoNow()
            }
            if sub == "state" {
                let hasChange = ["state", "message", "title", "project", "focus", "muted"].contains { payload[$0] != nil }
                guard hasChange else {
                    throw CLIError("Usage: notch agent state <id> --state <state> [--message M]")
                }
            }
            let session = try await postAgentSession(payload)
            let state = session["state"] as? String ?? "?"
            print("\(id): \(state)")
        case "list":
            let data = try await Bridge.requestJSON("GET", "/v1/agents/sessions")
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sessions = object["sessions"] as? [[String: Any]] else {
                print("No agent sessions.")
                return
            }
            if sessions.isEmpty {
                print("No agent sessions.")
                return
            }
            for session in sessions {
                let id = session["id"] as? String ?? "?"
                let state = session["state"] as? String ?? "?"
                let title = (session["title"] as? String)?.isEmpty == false ? session["title"] as! String : "Agent session"
                let project = session["project"] as? String ?? ""
                let agent = session["agent"] as? String ?? ""
                let message = session["message"] as? String ?? ""
                var line = "\(state.padding(toLength: 18, withPad: " ", startingAt: 0)) \(id)  \(title)"
                var meta: [String] = []
                if !project.isEmpty { meta.append(project) }
                if let host = session["host"] as? String, !host.isEmpty { meta.append("@\(host)") }
                if !agent.isEmpty { meta.append(agent) }
                if !meta.isEmpty { line += " [\(meta.joined(separator: " · "))]" }
                if !message.isEmpty { line += " — \(message)" }
                print(line)
            }
        case "mute", "unmute":
            guard let id = rest.first else { throw CLIError("Usage: notch agent \(sub) <id>") }
            let payload: [String: Any] = ["id": id, "muted": sub == "mute"]
            _ = try await postAgentSession(payload)
            print("\(id): \(sub == "mute" ? "muted" : "unmuted")")
        case "remove":
            guard let id = rest.first else { throw CLIError("Usage: notch agent remove <id>") }
            _ = try await Bridge.requestJSON("DELETE", "/v1/agents/sessions/\(pathEncoded(id))")
            print("Removed \(id)")
        case "clear":
            let parsed = try ParsedArgs(rest, flagOptions: ["all"])
            let data = try await Bridge.requestJSON("GET", "/v1/agents/sessions")
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let sessions = object["sessions"] as? [[String: Any]] else { return }
            let completed: Set<String> = ["done", "error", "cancelled", "stale"]
            var removed = 0
            for session in sessions {
                let state = (session["state"] as? String ?? "").lowercased()
                if parsed.flags.contains("all") || completed.contains(state) {
                    if let id = session["id"] as? String {
                        _ = try await Bridge.requestJSON("DELETE", "/v1/agents/sessions/\(pathEncoded(id))")
                        removed += 1
                    }
                }
            }
            print("Removed \(removed) session(s)")
        default:
            throw CLIError("Unknown agent subcommand '\(sub)'")
        }
    }

    // MARK: - usage

    static func usageCommand(_ args: [String]) async throws {
        guard let sub = args.first else {
            throw CLIError("Usage: notch usage set|list|clear")
        }
        let rest = Array(args.dropFirst())
        switch sub {
        case "set":
            let parsed = try ParsedArgs(rest, valueOptions: ["source", "percent", "label", "detail"])
            guard let source = parsed.positionals.first ?? parsed.options["source"], !source.isEmpty else {
                throw CLIError("Usage: notch usage set <source> --percent N [--label L] [--detail D]")
            }
            var payload: [String: Any] = ["source": source]
            if let rawPercent = parsed.options["percent"] {
                guard let percent = Double(rawPercent) else { throw CLIError("Invalid --percent value") }
                payload["percent"] = percent
            }
            if let label = parsed.options["label"] { payload["label"] = label }
            if let detail = parsed.options["detail"] { payload["detail"] = detail }
            _ = try await Bridge.requestJSON("POST", "/v1/usage", body: try Bridge.encode(payload))
            print("Updated usage for \(source)")
        case "list":
            let data = try await Bridge.requestJSON("GET", "/v1/usage")
            print(Bridge.prettyJSON(data))
        case "clear":
            guard let source = rest.first else { throw CLIError("Usage: notch usage clear <source>") }
            _ = try await Bridge.requestJSON("DELETE", "/v1/usage/\(pathEncoded(source))")
            print("Cleared usage for \(source)")
        default:
            throw CLIError("Unknown usage subcommand '\(sub)'")
        }
    }

    // MARK: - shelf

    static func shelfCommand(_ args: [String]) async throws {
        guard let sub = args.first, sub == "add" || sub == "remove" else {
            throw CLIError("Usage: notch shelf add <files...> | notch shelf remove <names...>")
        }
        let paths = Array(args.dropFirst())
        guard !paths.isEmpty else {
            throw CLIError("Usage: notch shelf \(sub) ...")
        }

        if sub == "remove" {
            let responseData = try await Bridge.requestJSON(
                "POST",
                "/v1/shelf/remove",
                body: try Bridge.encode(["names": paths])
            )
            let response = (try? JSONSerialization.jsonObject(with: responseData) as? [String: Any]) ?? [:]
            let removed = response["removed"] as? Int ?? 0
            print("Removed \(removed) shelf item(s)")
            return
        }

        let fm = FileManager.default
        var uploads: [[String: Any]] = []
        var readErrors: [String] = []
        var names: [String] = []
        for rawPath in paths {
            let expanded = (rawPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded).standardizedFileURL
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                readErrors.append("\(rawPath): not found")
                continue
            }
            if isDirectory.boolValue {
                readErrors.append("\(rawPath): folders are not supported")
                continue
            }
            do {
                let data = try Data(contentsOf: url)
                uploads.append(["name": url.lastPathComponent, "data": data.base64EncodedString()])
                names.append(url.lastPathComponent)
            } catch {
                readErrors.append("\(rawPath): \(error.localizedDescription)")
            }
        }

        guard !uploads.isEmpty else {
            throw CLIError("Nothing to add: \(readErrors.joined(separator: "; "))")
        }

        let responseData = try await Bridge.requestJSON(
            "POST",
            "/v1/shelf/add",
            body: try Bridge.encode(["files": uploads])
        )
        let response = (try? JSONSerialization.jsonObject(with: responseData) as? [String: Any]) ?? [:]
        let addedCount = response["added"] as? Int ?? 0
        let failed = response["failed"] as? [String] ?? []
        print("Added \(addedCount) file(s) to shelf")
        for error in readErrors { FileHandle.standardError.write(Data("notch: \(error)\n".utf8)) }
        for failure in failed { FileHandle.standardError.write(Data("notch: failed to add \(failure)\n".utf8)) }
        if addedCount < uploads.count {
            throw CLIError("Some files could not be added to the shelf", exitCode: 2)
        }
    }

    // MARK: - run

    static func runCommand(_ args: [String]) async throws -> Int32 {
        let separatorIndex = args.firstIndex(of: "--")
        let optionArgs: [String]
        let commandArgs: [String]
        if let separatorIndex {
            optionArgs = Array(args[..<separatorIndex])
            commandArgs = Array(args[(separatorIndex + 1)...])
        } else {
            optionArgs = []
            commandArgs = args
        }
        guard !commandArgs.isEmpty else {
            throw CLIError("Usage: notch run [--notify-start] [--title T] -- <command...>")
        }
        let parsed = try ParsedArgs(optionArgs, valueOptions: ["title"], flagOptions: ["notify-start"])
        let title = parsed.options["title"] ?? commandArgs.joined(separator: " ")

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = commandArgs
        process.standardInput = FileHandle.standardInput
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError

        if parsed.flags.contains("notify-start"), let _ = try? await sendNotify(payload: [
            "title": "Started: \(title)",
            "body": commandArgs.joined(separator: " "),
            "icon": "play.fill",
            "duration": 2.5
        ]) {}

        let start = Date()
        do {
            try process.run()
        } catch {
            throw CLIError("Failed to launch \(commandArgs[0]): \(error.localizedDescription)")
        }
        process.waitUntilExit()
        let duration = Date().timeIntervalSince(start)
        let status = process.terminationStatus
        let success = status == 0
        let body = "\(commandArgs.joined(separator: " ")) · \(formatDuration(duration)) · exit \(status)"
        let payload: [String: Any] = [
            "title": success ? "Finished: \(title)" : "Failed: \(title)",
            "body": body,
            "icon": success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            "priority": success ? "normal" : "high",
            "sound": !success,
            "duration": success ? 4.0 : 7.0
        ]
        _ = try? await sendNotify(payload: payload)
        return Int32(status)
    }
}
