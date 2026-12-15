//
//  WidgetCore.swift
//  boringNotch
//
//  Lightweight widget system: descriptors, registry, generic state store and slots.
//

import Defaults
import Foundation
import SwiftUI

// MARK: - Descriptor

enum WidgetSlot: String, Codable, CaseIterable, Sendable {
    case compact
    case expanded
    case banner
}

struct NotchWidgetDescriptor: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let icon: String
    let slots: [WidgetSlot]
    let defaultEnabled: Bool
}

// MARK: - Provider protocol

@MainActor
protocol NotchWidgetProvider: AnyObject {
    var descriptor: NotchWidgetDescriptor { get }
    func makeCompactView() -> AnyView
    func makeExpandedView() -> AnyView
}

// MARK: - Registry

@MainActor
final class WidgetRegistry: ObservableObject {
    static let shared = WidgetRegistry()

    @Published private(set) var descriptors: [NotchWidgetDescriptor] = []
    private var providers: [String: any NotchWidgetProvider] = [:]

    private init() {
        register(AgentWidgetProvider())
        register(WeatherWidgetProvider())
    }

    func register(_ provider: any NotchWidgetProvider) {
        let descriptor = provider.descriptor
        guard providers[descriptor.id] == nil else { return }
        providers[descriptor.id] = provider
        descriptors.append(descriptor)
    }

    func provider(for id: String) -> (any NotchWidgetProvider)? {
        providers[id]
    }

    func isEnabled(_ id: String) -> Bool {
        Defaults[.enabledWidgets].contains(id)
    }
}

// MARK: - Generic widget state store

struct WidgetStateEntry: Codable, Equatable, Sendable {
    let payload: JSONValue
    let updatedAt: Date
    let expiresAt: Date?
}

@MainActor
final class WidgetStateStore: ObservableObject {
    static let shared = WidgetStateStore()

    @Published private(set) var states: [String: WidgetStateEntry] = [:]
    private var pruneTimer: Timer?

    private init() {
        load()
        pruneExpired()
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pruneExpired()
            }
        }
    }

    func state(for widgetID: String) -> WidgetStateEntry? {
        guard let entry = states[widgetID] else { return nil }
        if let expiresAt = entry.expiresAt, expiresAt <= Date() {
            return nil
        }
        return entry
    }

    @discardableResult
    func setState(widgetID: String, payload: JSONValue, ttl: Double? = nil) -> WidgetStateEntry {
        let now = Date()
        let entry = WidgetStateEntry(
            payload: payload,
            updatedAt: now,
            expiresAt: ttl.map { now.addingTimeInterval(max(0.1, $0)) }
        )
        states[widgetID] = entry
        save()
        return entry
    }

    func clear(widgetID: String) {
        guard states.removeValue(forKey: widgetID) != nil else { return }
        save()
    }

    func pruneExpired() {
        let now = Date()
        let before = states.count
        states = states.filter { _, entry in
            guard let expiresAt = entry.expiresAt else { return true }
            return expiresAt > now
        }
        if states.count != before {
            save()
        }
    }

    private func load() {
        guard let data = try? Data(contentsOf: BridgePaths.widgetStateFile) else { return }
        if let decoded = try? JSONDecoder().decode([String: WidgetStateEntry].self, from: data) {
            states = decoded
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(states) else { return }
        try? data.write(to: BridgePaths.widgetStateFile, options: .atomic)
    }
}

// MARK: - Widget slots

struct WidgetExpandedSlotView: View {
    let widgetID: String
    @StateObject private var registry = WidgetRegistry.shared

    var body: some View {
        if registry.isEnabled(widgetID), let provider = registry.provider(for: widgetID) {
            provider.makeExpandedView()
        }
    }
}

struct WidgetCompactSlotView: View {
    let widgetID: String
    @StateObject private var registry = WidgetRegistry.shared

    var body: some View {
        if registry.isEnabled(widgetID), let provider = registry.provider(for: widgetID) {
            provider.makeCompactView()
        }
    }
}
