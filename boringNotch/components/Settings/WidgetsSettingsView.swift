//
//  WidgetsSettingsView.swift
//  boringNotch
//
//  Settings for the widget system, agent widget and the local bridge.
//

import AppKit
import Defaults
import SwiftUI

struct WidgetsSettings: View {
    @Default(.enabledWidgets) private var enabledWidgets
    @Default(.agentCompactActivity) private var agentCompactActivity
    @Default(.agentNotifyOnDone) private var agentNotifyOnDone
    @Default(.agentNotifyOnAttention) private var agentNotifyOnAttention
    @Default(.agentNotifySound) private var agentNotifySound
    @Default(.agentHideDetails) private var agentHideDetails
    @Default(.bridgeEnabled) private var bridgeEnabled
    @Default(.bridgePort) private var bridgePort
    @Default(.closedNotchActivity) private var closedNotchActivity
    @Default(.weatherCompactValue) private var weatherCompactValue

    @StateObject private var registry = WidgetRegistry.shared
    @StateObject private var bridge = BridgeServer.shared
    @StateObject private var agentStore = AgentSessionStore.shared
    @StateObject private var weather = WeatherService.shared

    @State private var copiedToken = false

    private var agentEnabled: Bool {
        enabledWidgets.contains("agent")
    }

    var body: some View {
        Form {
            Section {
                ForEach(registry.descriptors) { descriptor in
                    Toggle(isOn: widgetBinding(descriptor)) {
                        HStack(spacing: 8) {
                            Image(systemName: descriptor.icon)
                                .frame(width: 18)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(descriptor.title)
                                Text(widgetSubtitle(descriptor))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            } header: {
                Text("Widgets")
            } footer: {
                Text("Enabled widgets add their own tab and/or compact live activity to the notch.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if agentEnabled {
                Section {
                    Toggle("Compact live activity", isOn: $agentCompactActivity)
                    Toggle("Notify when an agent needs attention", isOn: $agentNotifyOnAttention)
                    Toggle("Notify when an agent finishes or fails", isOn: $agentNotifyOnDone)
                    Toggle("Play sound with agent notifications", isOn: $agentNotifySound)
                    Toggle("Hide session titles and messages", isOn: $agentHideDetails)
                } header: {
                    Text("AI Agents")
                } footer: {
                    Text("Sessions are pushed by the notch CLI or the OpenCode hook. Active sessions: \(String(agentStore.activeCount)).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Picker("Closed notch activity", selection: $closedNotchActivity) {
                    ForEach(ClosedNotchActivity.allCases) { activity in
                        Text(activity.title).tag(activity)
                    }
                }
                .pickerStyle(.menu)

                if closedNotchActivity == .weather || (closedNotchActivity == .auto && enabledWidgets.contains("weather")) {
                    Picker("Weather side value", selection: $weatherCompactValue) {
                        ForEach(WeatherCompactValue.allCases) { value in
                            Text(value.title).tag(value)
                        }
                    }
                    .pickerStyle(.menu)
                }
            } header: {
                Text("Closed Notch")
            } footer: {
                Text("Auto: Now Playing while music is active, then Agents if they have active sessions, then Face (only if the face animation is enabled in Appearance). Explicit choices always show the selected activity; Weather shows the condition icon on the left and the selected value on the right.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if enabledWidgets.contains("weather") {
                Section {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("City")
                            Text(weather.city.subtitle.isEmpty ? weather.city.name : "\(weather.city.name) · \(weather.city.subtitle)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Change…") {
                            WeatherCityPicker.shared.present()
                        }
                    }
                    HStack(spacing: 8) {
                        if let snapshot = weather.snapshot {
                            Text("Updated \(snapshot.current.time.replacingOccurrences(of: "T", with: " "))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if weather.isLoading {
                            Text("Loading…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else if let error = weather.errorMessage {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        Spacer()
                        Button("Refresh") {
                            Task { await weather.refresh(force: true) }
                        }
                    }
                } header: {
                    Text("Weather")
                } footer: {
                    Text("Open-Meteo forecast, no API key. The selected city is saved and restored on next launch.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("Enable local bridge", isOn: $bridgeEnabled)

                if bridgeEnabled {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(bridge.isRunning ? Color.green : Color.gray)
                            .frame(width: 8, height: 8)
                        if bridge.isRunning, let port = bridge.port {
                            Text("Running on 127.0.0.1:\(String(port))")
                        } else {
                            Text("Stopped")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }

                    if let error = bridge.lastError, !error.isEmpty {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    HStack(spacing: 8) {
                        Text("Bridge token")
                            .fixedSize()
                        TextField("", text: .constant(maskedToken))
                            .labelsHidden()
                            .textFieldStyle(.roundedBorder)
                            .disabled(true)
                            .font(.system(.caption, design: .monospaced))
                        Button(copiedToken ? "Copied" : "Copy") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(bridge.token, forType: .string)
                            copiedToken = true
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                copiedToken = false
                            }
                        }
                        Button("Regenerate") {
                            _ = bridge.regenerateToken()
                        }
                    }

                    Text("CLI: notch status · notch notify \"Hello\" · notch agent start demo --title \"My task\" · notch usage set opencode --percent 42")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Bridge file: \(BridgePaths.bridgeFile.path)")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Local API & CLI")
            } footer: {
                Text("The bridge listens only on 127.0.0.1 and requires the bearer token for every request except /v1/health.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Widgets")
        .onAppear {
            if bridgeEnabled {
                bridge.startIfNeeded()
            }
        }
    }

    private func widgetSubtitle(_ descriptor: NotchWidgetDescriptor) -> String {
        switch descriptor.id {
        case "agent":
            return "AI coding agent sessions and usage"
        case "weather":
            return "Forecast, city picker and closed-notch weather"
        default:
            return descriptor.id
        }
    }

    private var maskedToken: String {
        guard bridge.token.count > 10 else { return String(repeating: "•", count: 12) }
        let prefix = bridge.token.prefix(4)
        let suffix = bridge.token.suffix(4)
        return "\(prefix)…\(suffix)"
    }

    private func widgetBinding(_ descriptor: NotchWidgetDescriptor) -> Binding<Bool> {
        Binding(
            get: { enabledWidgets.contains(descriptor.id) },
            set: { newValue in
                var ids = enabledWidgets
                if newValue {
                    if !ids.contains(descriptor.id) {
                        ids.append(descriptor.id)
                    }
                } else {
                    ids.removeAll { $0 == descriptor.id }
                }
                enabledWidgets = ids
            }
        )
    }
}
