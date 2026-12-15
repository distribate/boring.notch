//
//  AgentWidget.swift
//  boringNotch
//
//  AI agent sessions widget (OpenCode / Rex / any CLI pushing over the bridge).
//

import AppKit
import Defaults
import Foundation
import SwiftUI

// MARK: - Models

struct AgentFocus: Codable, Equatable, Sendable {
    var kind: String?
    var session: String?
    var url: String?
    var path: String?
}

struct AgentSession: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var title: String?
    var project: String?
    var agent: String?
    var model: String?
    var state: String
    var message: String?
    var host: String?
    var focus: AgentFocus?
    var startedAt: Date?
    var updatedAt: Date?
    var endedAt: Date?
    var muted: Bool?
}

struct AgentSessionUpdate: Codable, Sendable {
    let id: String
    let title: String?
    let project: String?
    let agent: String?
    let model: String?
    let state: String?
    let message: String?
    let host: String?
    let focus: AgentFocus?
    let startedAt: Date?
    let updatedAt: Date?
    let endedAt: Date?
    let muted: Bool?
}

struct AgentUsageEntry: Codable, Identifiable, Equatable, Sendable {
    var source: String
    var percent: Double?
    var label: String?
    var detail: String?
    var updatedAt: Date?

    var id: String { source }
}

enum AgentState {
    static let attention: Set<String> = ["waiting_permission", "waiting_input"]
    static let completed: Set<String> = ["done", "error", "cancelled"]

    static func normalized(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func isCompleted(_ state: String) -> Bool {
        completed.contains(normalized(state))
    }

    static func needsAttention(_ state: String) -> Bool {
        attention.contains(normalized(state))
    }

    static func isWorking(_ state: String) -> Bool {
        let value = normalized(state)
        return value == "working" || value == "running"
    }

    static func label(_ state: String) -> String {
        switch normalized(state) {
        case "working", "running": return "working"
        case "waiting_permission": return "permission"
        case "waiting_input": return "input"
        case "done": return "done"
        case "error": return "error"
        case "cancelled": return "stopped"
        case "idle": return "idle"
        case "stale": return "stale"
        default: return normalized(state)
        }
    }

    static func symbol(_ state: String) -> String {
        switch normalized(state) {
        case "working", "running": return "bolt.fill"
        case "waiting_permission": return "hand.raised.fill"
        case "waiting_input": return "bubble.left.and.bubble.right.fill"
        case "done": return "checkmark.circle.fill"
        case "error": return "exclamationmark.triangle.fill"
        case "cancelled": return "xmark.circle.fill"
        default: return "circle.fill"
        }
    }
}

func effectiveAgentState(for session: AgentSession, now: Date = Date()) -> String {
    let state = AgentState.normalized(session.state)
    if (state == "working" || state == "running" || state == "idle"),
       let updated = session.updatedAt,
       now.timeIntervalSince(updated) > 900 {
        return "stale"
    }
    return state
}

// MARK: - Session store

@MainActor
final class AgentSessionStore: ObservableObject {
    static let shared = AgentSessionStore()

    @Published private(set) var sessions: [AgentSession] = []

    private init() {
        load()
        cleanupCompleted()
    }

    // MARK: Derived state

    var sortedSessions: [AgentSession] {
        sessions.sorted { lhs, rhs in
            let l = effectiveAgentState(for: lhs)
            let r = effectiveAgentState(for: rhs)
            let lRank = Self.sortRank(l)
            let rRank = Self.sortRank(r)
            if lRank != rRank { return lRank < rRank }
            let lDate = lhs.updatedAt ?? lhs.startedAt ?? .distantPast
            let rDate = rhs.updatedAt ?? rhs.startedAt ?? .distantPast
            return lDate > rDate
        }
    }

    var activeSessions: [AgentSession] {
        sessions.filter {
            let state = effectiveAgentState(for: $0)
            return !AgentState.isCompleted(state) && state != "stale"
        }
    }

    var attentionSessions: [AgentSession] {
        sessions.filter { AgentState.needsAttention(effectiveAgentState(for: $0)) }
    }

    var hasActiveSessions: Bool { !activeSessions.isEmpty }
    var activeCount: Int { activeSessions.count }

    private static func sortRank(_ state: String) -> Int {
        switch state {
        case "waiting_permission", "waiting_input": return 0
        case "working", "running": return 1
        case "idle": return 2
        case "error": return 3
        case "done": return 4
        case "cancelled": return 5
        case "stale": return 6
        default: return 7
        }
    }

    // MARK: Mutations

    @discardableResult
    func upsert(_ update: AgentSessionUpdate) -> AgentSession {
        let cleanID = update.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let index = sessions.firstIndex { $0.id == cleanID }
        let previous = index.map { sessions[$0] }

        var session = previous ?? AgentSession(id: cleanID, state: "working")
        if let value = update.title { session.title = value }
        if let value = update.project { session.project = value }
        if let value = update.agent { session.agent = value }
        if let value = update.model { session.model = value }
        if let value = update.message { session.message = value }
        if let value = update.host { session.host = value }
        if let value = update.focus { session.focus = value }
        if let value = update.muted { session.muted = value }
        if let value = update.startedAt { session.startedAt = value }
        if let value = update.state { session.state = AgentState.normalized(value) }
        if session.startedAt == nil { session.startedAt = Date() }
        if let value = update.updatedAt { session.updatedAt = value } else { session.updatedAt = Date() }

        if let ended = update.endedAt {
            session.endedAt = ended
        } else if AgentState.isCompleted(session.state) {
            if session.endedAt == nil { session.endedAt = session.updatedAt ?? Date() }
        } else {
            session.endedAt = nil
        }

        if let index {
            sessions[index] = session
        } else {
            sessions.append(session)
        }
        cleanupCompleted()
        save()

        notifyTransition(session: session, previous: previous)
        return session
    }

    func remove(id: String) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        sessions.removeAll { $0.id == id }
        save()
    }

    func toggleMuted(id: String) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].muted = !(sessions[index].muted ?? false)
        save()
    }

    func clearCompleted() {
        let before = sessions.count
        sessions.removeAll {
            let state = effectiveAgentState(for: $0)
            return AgentState.isCompleted(state) || state == "stale"
        }
        if sessions.count != before {
            save()
        }
    }

    private func cleanupCompleted() {
        let now = Date()
        let before = sessions.count
        sessions.removeAll { session in
            guard AgentState.isCompleted(session.state) else { return false }
            let ended = session.endedAt ?? session.updatedAt ?? session.startedAt ?? now
            return now.timeIntervalSince(ended) > 3600
        }
        if sessions.count != before {
            save()
        }
    }

    // MARK: Notifications

    private func notifyTransition(session: AgentSession, previous: AgentSession?) {
        guard session.muted != true else { return }
        let oldState = previous.map { AgentState.normalized($0.state) }
        let newState = AgentState.normalized(session.state)
        guard oldState != newState else { return }

        let isAttention = AgentState.needsAttention(newState)
        let isCompleted = AgentState.isCompleted(newState)
        guard isAttention || isCompleted else { return }
        if isAttention && !Defaults[.agentNotifyOnAttention] { return }
        if isCompleted && !Defaults[.agentNotifyOnDone] { return }

        let hideDetails = Defaults[.agentHideDetails]
        let title: String
        switch newState {
        case "waiting_permission": title = "Agent needs permission"
        case "waiting_input": title = "Agent needs input"
        case "done": title = "Agent finished"
        case "error": title = "Agent error"
        case "cancelled": title = "Agent stopped"
        default: title = "Agent update"
        }

        var bodyParts: [String] = []
        if !hideDetails {
            if let value = session.title, !value.isEmpty {
                bodyParts.append(value)
            }
            if let value = session.message, !value.isEmpty {
                bodyParts.append(value)
            }
        }
        if bodyParts.isEmpty {
            bodyParts.append("\(session.agent ?? "Agent") · \(AgentState.label(newState))")
        }

        var action: BridgeNotificationAction?
        if let url = session.focus?.url, !url.isEmpty {
            action = BridgeNotificationAction(type: "openURL", value: url)
        } else if let path = session.focus?.path, !path.isEmpty {
            action = BridgeNotificationAction(type: "openPath", value: path)
        }

        let item = BridgeNotificationItem(
            id: UUID().uuidString,
            title: title,
            body: bodyParts.joined(separator: " — "),
            icon: AgentState.symbol(newState),
            sound: Defaults[.agentNotifySound],
            duration: isAttention ? 6 : 4,
            priority: isAttention ? "high" : "normal",
            action: action
        )
        BridgeNotificationService.shared.enqueue(item)
    }

    // MARK: Persistence

    private func load() {
        guard let data = try? Data(contentsOf: BridgePaths.agentSessionsFile) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([AgentSession].self, from: data) {
            sessions = decoded
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(sessions) else { return }
        try? data.write(to: BridgePaths.agentSessionsFile, options: .atomic)
    }
}

// MARK: - Usage store

@MainActor
final class AgentUsageStore: ObservableObject {
    static let shared = AgentUsageStore()

    @Published private(set) var entries: [String: AgentUsageEntry] = [:]

    private init() {
        load()
    }

    private static let sourceOrder: [String: Int] = [
        "go 5h": 0,
        "go week": 1,
        "go month": 2
    ]

    var sortedEntries: [AgentUsageEntry] {
        entries.values.sorted { lhs, rhs in
            let l = Self.sourceOrder[lhs.source.lowercased()] ?? 100
            let r = Self.sourceOrder[rhs.source.lowercased()] ?? 100
            if l != r { return l < r }
            return lhs.source.localizedCaseInsensitiveCompare(rhs.source) == .orderedAscending
        }
    }

    @discardableResult
    func set(_ update: BridgeUsageRequest) -> AgentUsageEntry {
        let source = update.source.trimmingCharacters(in: .whitespacesAndNewlines)
        var entry = entries[source] ?? AgentUsageEntry(source: source)
        if let percent = update.percent { entry.percent = percent }
        if let label = update.label { entry.label = label }
        if let detail = update.detail { entry.detail = detail }
        entry.updatedAt = Date()
        entries[source] = entry
        save()
        return entry
    }

    func remove(source: String) {
        guard entries.removeValue(forKey: source) != nil else { return }
        save()
    }

    private func load() {
        guard let data = try? Data(contentsOf: BridgePaths.agentUsageFile) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode([String: AgentUsageEntry].self, from: data) {
            entries = decoded
        }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted]
        guard let data = try? encoder.encode(entries) else { return }
        try? data.write(to: BridgePaths.agentUsageFile, options: .atomic)
    }
}

// MARK: - Provider

@MainActor
final class AgentWidgetProvider: NotchWidgetProvider {
    let descriptor = NotchWidgetDescriptor(
        id: "agent",
        title: "AI Agents",
        icon: "sparkles",
        slots: [.compact, .expanded],
        defaultEnabled: true
    )

    func makeCompactView() -> AnyView {
        AnyView(AgentCompactSlotView())
    }

    func makeExpandedView() -> AnyView {
        AnyView(AgentExpandedView())
    }
}

// MARK: - Focus service

@MainActor
enum AgentFocusService {
    static func focus(session: AgentSession) async {
        guard let focus = session.focus else { return }

        if let urlString = focus.url, !urlString.isEmpty, let url = URL(string: urlString), url.scheme != "rex" {
            NSWorkspace.shared.open(url)
            return
        }

        if AgentState.normalized(focus.kind ?? "") == "rex" || focus.session?.hasPrefix("session:") == true {
            if let sessionID = focus.session, !sessionID.isEmpty, await showRexSession(sessionID) {
                return
            }
        }

        if let urlString = focus.url, !urlString.isEmpty, let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
            return
        }

        if let path = focus.path, !path.isEmpty {
            NSWorkspace.shared.open(URL(fileURLWithPath: path))
        }
    }

    private static func showRexSession(_ sessionID: String) async -> Bool {
        let safe = sessionID
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "\"", with: "")
        guard safe.hasPrefix("session:") else { return false }
        let script = """
        tell application "Rex"
            repeat with s in every session
                if (id of s as text) contains "\(safe)" then
                    show s
                    activate
                    return "ok"
                end if
            end repeat
            return "notfound"
        end tell
        """
        do {
            let result = try await AppleScriptHelper.execute(script)
            return result?.stringValue == "ok"
        } catch {
            return false
        }
    }
}

// MARK: - Views

private func widgetStateColor(_ state: String) -> Color {
    switch AgentState.normalized(state) {
    case "working", "running": return .green
    case "waiting_permission", "waiting_input": return .orange
    case "done": return Color(red: 0.35, green: 0.65, blue: 1.0)
    case "error": return .red
    case "cancelled": return .gray
    case "stale": return .gray.opacity(0.5)
    default: return .gray
    }
}

private func elapsedAgentTime(since start: Date, now: Date) -> String {
    let total = max(0, Int(now.timeIntervalSince(start)))
    let hours = total / 3600
    let minutes = (total % 3600) / 60
    let seconds = total % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, seconds)
    }
    return String(format: "%d:%02d", minutes, seconds)
}

struct AgentCompactSlotView: View {
    @ObservedObject private var store = AgentSessionStore.shared

    var body: some View {
        let sessions = store.activeSessions
        if !sessions.isEmpty {
            HStack(spacing: 4) {
                Circle()
                    .fill(store.attentionSessions.isEmpty ? Color.green : Color.orange)
                    .frame(width: 6, height: 6)
                Text("\(sessions.count)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
    }
}

struct AgentCompactLiveActivity: View {
    @EnvironmentObject var vm: BoringViewModel
    @ObservedObject private var store = AgentSessionStore.shared

    var body: some View {
        let attention = !store.attentionSessions.isEmpty
        let activeCount = store.activeCount
        let accent: Color = attention ? .orange : .green
        let wingWidth = max(28, vm.effectiveClosedNotchHeight - 12)
        let wingHeight = max(0, vm.effectiveClosedNotchHeight - 12)

        HStack(spacing: 0) {
            HStack {
                Image(systemName: attention ? "exclamationmark.triangle.fill" : "sparkles")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(accent)
            }
            .frame(width: wingWidth, height: wingHeight, alignment: .center)

            Rectangle()
                .fill(.black)
                .frame(width: max(0, vm.closedNotchSize.width - 6))

            HStack(spacing: 2) {
                if attention {
                    Text("!")
                        .font(.system(size: 10, weight: .bold, design: .rounded))
                        .foregroundStyle(.orange)
                } else {
                    Text("\(activeCount)")
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.85))
                        .monospacedDigit()
                }
            }
            .frame(width: wingWidth, height: wingHeight, alignment: .center)
        }
        .frame(height: vm.effectiveClosedNotchHeight, alignment: .center)
    }
}

struct AgentExpandedView: View {
    @ObservedObject private var store = AgentSessionStore.shared
    @ObservedObject private var usage = AgentUsageStore.shared
    @Default(.agentHideDetails) private var hideDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header

            if store.sessions.isEmpty {
                if usage.sortedEntries.isEmpty {
                    emptyState
                } else {
                    HStack {
                        Text("No active agent sessions")
                            .font(.system(size: 11, weight: .medium, design: .rounded))
                            .foregroundStyle(.white.opacity(0.65))
                        Spacer()
                    }
                    .padding(.vertical, 6)
                    Spacer(minLength: 0)
                }
            } else {
                sessionList
                Spacer(minLength: 0)
            }

            if !usage.sortedEntries.isEmpty {
                usageFooter
            }
        }
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: "sparkles")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.white.opacity(0.8))
            Text("Agents")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.white.opacity(0.9))

            if store.activeCount > 0 {
                Text("\(store.activeCount) active")
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .foregroundStyle(.green)
            }
            if !store.attentionSessions.isEmpty {
                Label("\(store.attentionSessions.count) need attention", systemImage: "exclamationmark.triangle.fill")
                    .font(.system(size: 9, weight: .medium, design: .rounded))
                    .foregroundStyle(.orange)
            }

            Spacer()

            if store.sessions.contains(where: { AgentState.isCompleted(effectiveAgentState(for: $0)) || effectiveAgentState(for: $0) == "stale" }) {
                Button("Clear finished") {
                    store.clearCompleted()
                }
                .buttonStyle(.plain)
                .font(.system(size: 9, weight: .medium, design: .rounded))
                .foregroundStyle(.gray)
            }
        }
    }

    private var sessionList: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(spacing: 3) {
                ForEach(store.sortedSessions) { session in
                    AgentSessionRow(session: session, hideDetails: hideDetails)
                }
            }
        }
        .frame(maxHeight: 96)
    }

    private var emptyState: some View {
        VStack(spacing: 3) {
            Image(systemName: "sparkles")
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(.gray)
            Text("No agent sessions")
                .font(.system(size: 12, weight: .medium, design: .rounded))
                .foregroundStyle(.white.opacity(0.75))
            Text("Use `notch agent start` or the OpenCode hook")
                .font(.system(size: 9, design: .rounded))
                .foregroundStyle(.gray)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func usageDisplayName(_ source: String) -> String {
        switch source.lowercased() {
        case "go 5h": return "Go 5h"
        case "go week": return "Go week"
        case "go month": return "Go month"
        default: return source.capitalized
        }
    }

    private var usageFooter: some View {
        HStack(spacing: 10) {
            ForEach(usage.sortedEntries) { entry in
                HStack(spacing: 4) {
                    Text(usageDisplayName(entry.source))
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundStyle(.gray)
                    if let percent = entry.percent {
                        let clamped = min(max(percent, 0), 100)
                        ProgressView(value: clamped, total: 100)
                            .progressViewStyle(.linear)
                            .frame(width: 54)
                            .tint(clamped >= 90 ? .red : clamped >= 70 ? .orange : .green)
                            .scaleEffect(y: 0.55)
                        Text("\(Int(clamped.rounded()))%")
                            .font(.system(size: 9, weight: .medium, design: .monospaced))
                            .foregroundStyle(.white.opacity(0.8))
                            .monospacedDigit()
                    }
                    if let label = entry.label, !label.isEmpty {
                        Text(label)
                            .font(.system(size: 9))
                            .foregroundStyle(.gray)
                            .lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
        }
    }
}

private struct AgentSessionRow: View {
    let session: AgentSession
    let hideDetails: Bool

    @ObservedObject private var store = AgentSessionStore.shared

    var body: some View {
        let state = effectiveAgentState(for: session)
        let color = widgetStateColor(state)
        HStack(spacing: 6) {
            ZStack {
                Circle()
                    .fill(color)
                    .frame(width: 6, height: 6)
                    .shadow(color: AgentState.isWorking(state) || AgentState.needsAttention(state) ? color.opacity(0.7) : .clear, radius: 3)
            }
            .frame(width: 8)

            VStack(alignment: .leading, spacing: 0) {
                Text(displayTitle)
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.white.opacity(state == "stale" ? 0.45 : 0.92))
                    .lineLimit(1)
                if !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 9, design: .rounded))
                        .foregroundStyle(.gray)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            if !AgentState.isCompleted(state) && state != "stale" {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    Text(elapsedAgentTime(since: session.startedAt ?? session.updatedAt ?? Date(), now: context.date))
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.gray)
                        .monospacedDigit()
                }
            }

            Text(AgentState.label(state))
                .font(.system(size: 8, weight: .semibold, design: .rounded))
                .foregroundStyle(color.opacity(0.95))
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Capsule().fill(color.opacity(0.14)))

            rowButtons(state: state)
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.white.opacity(0.05)))
    }

    private var displayTitle: String {
        if hideDetails { return "Agent session" }
        if let title = session.title, !title.isEmpty { return title }
        if let project = session.project, !project.isEmpty { return project }
        return "Agent session"
    }

    private var subtitle: String {
        if hideDetails { return AgentState.label(session.state) }
        var parts: [String] = []
        if let project = session.project, !project.isEmpty { parts.append(project) }
        if let host = session.host, !host.isEmpty { parts.append("@\(host)") }
        if let agent = session.agent, !agent.isEmpty { parts.append(agent) }
        if let message = session.message, !message.isEmpty { parts.append(message) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func rowButtons(state: String) -> some View {
        HStack(spacing: 2) {
            if session.focus?.url != nil || session.focus?.path != nil || session.focus?.session != nil {
                rowButton(symbol: "arrow.up.right.square", help: "Open session") {
                    openFocus()
                }
            }
            if let message = session.message, !message.isEmpty {
                rowButton(symbol: "doc.on.doc", help: "Copy last message") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message, forType: .string)
                }
            }
            if !AgentState.isCompleted(state) && state != "stale" {
                rowButton(symbol: session.muted == true ? "speaker.slash.fill" : "speaker.wave.2", help: session.muted == true ? "Unmute" : "Mute") {
                    store.toggleMuted(id: session.id)
                }
            }
            if AgentState.isCompleted(state) || state == "stale" {
                rowButton(symbol: "xmark", help: "Remove") {
                    store.remove(id: session.id)
                }
            }
        }
    }

    private func rowButton(symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.gray)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func openFocus() {
        let target = session
        Task { @MainActor in
            await AgentFocusService.focus(session: target)
        }
    }
}
