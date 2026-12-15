//
//  BridgeCore.swift
//  boringNotch
//
//  Shared paths, JSON value type and DTOs for the local bridge and widget system.
//

import Foundation

// MARK: - Paths

enum BridgePaths {
    static var dataDirectory: URL {
        let fm = FileManager.default
        let base = (try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))
            ?? fm.temporaryDirectory
        let directory = base.appendingPathComponent("BoringNotch", isDirectory: true)
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    static var bridgeFile: URL { dataDirectory.appendingPathComponent("bridge.json") }


    static var widgetStateFile: URL { dataDirectory.appendingPathComponent("widget-state.json") }
    static var agentSessionsFile: URL { dataDirectory.appendingPathComponent("agent-sessions.json") }
    static var agentUsageFile: URL { dataDirectory.appendingPathComponent("agent-usage.json") }
    static var weatherCacheFile: URL { dataDirectory.appendingPathComponent("weather-cache.json") }

    static var inboxDirectory: URL {
        let directory = dataDirectory.appendingPathComponent("Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

// MARK: - JSONValue

enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([JSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: JSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }

    var doubleValue: Double? {
        if case .number(let value) = self { return value }
        return nil
    }
}

// MARK: - Bridge DTOs

struct BridgeNotificationAction: Codable, Equatable, Sendable {
    let type: String
    let value: String?
}

struct BridgeNotifyRequest: Codable, Sendable {
    let id: String?
    let title: String?
    let body: String?
    let icon: String?
    let sound: Bool?
    let duration: Double?
    let priority: String?
    let action: BridgeNotificationAction?
}

struct BridgeUsageRequest: Codable, Sendable {
    let source: String
    let percent: Double?
    let label: String?
    let detail: String?
}

struct BridgeShelfFile: Codable, Sendable {
    let name: String
    let data: String
}

struct BridgeShelfAddRequest: Codable, Sendable {
    let files: [BridgeShelfFile]
}

struct BridgeShelfRemoveRequest: Codable, Sendable {
    let names: [String]
}

struct BridgeInfo: Codable, Sendable {
    let port: Int
    let token: String
    let pid: Int32
    let version: String
    let startedAt: Date
}

// MARK: - HTTP types

struct BridgeRequest: Sendable {
    let method: String
    let path: String
    let query: [String: String]
    let headers: [String: String]
    let body: Data
}

struct BridgeResponse: Sendable {
    let status: Int
    let headers: [String: String]
    let body: Data

    static func json<T: Encodable>(_ status: Int, _ value: T) -> BridgeResponse {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return BridgeResponse(status: status, headers: ["Content-Type": "application/json; charset=utf-8"], body: data)
    }

    static func error(_ status: Int, _ message: String) -> BridgeResponse {
        struct ErrorBody: Encodable { let ok: Bool; let error: String }
        return json(status, ErrorBody(ok: false, error: message))
    }

    static func ok() -> BridgeResponse {
        struct OKBody: Encodable { let ok: Bool }
        return json(200, OKBody(ok: true))
    }
}
