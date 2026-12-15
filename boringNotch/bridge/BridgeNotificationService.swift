//
//  BridgeNotificationService.swift
//  boringNotch
//
//  Floating notification banner used by the bridge (/v1/notify) and the agent widget.
//

import AppKit
import Foundation
import SwiftUI

struct BridgeNotificationItem: Identifiable, Sendable {
    let id: String
    var title: String
    var body: String
    var icon: String?
    var sound: Bool
    var duration: TimeInterval
    var priority: String
    var action: BridgeNotificationAction?
}

@MainActor
final class BridgeNotificationService: ObservableObject {
    static let shared = BridgeNotificationService()

    @Published private(set) var current: BridgeNotificationItem?

    private var queue: [BridgeNotificationItem] = []
    private var panel: NSPanel?
    private var dismissTask: Task<Void, Never>?
    private var pendingShowTask: Task<Void, Never>?

    private init() {}

    func enqueue(_ item: BridgeNotificationItem) {
        if current != nil {
            queue.append(item)
        } else {
            present(item)
        }
    }

    func dismissCurrent() {
        dismissTask?.cancel()
        dismissTask = nil

        if let panel {
            self.panel = nil
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.16
                panel.animator().alphaValue = 0
            }, completionHandler: {
                panel.orderOut(nil)
            })
        }

        current = nil

        guard !queue.isEmpty else { return }
        pendingShowTask?.cancel()
        pendingShowTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard let self, !Task.isCancelled, self.current == nil, !self.queue.isEmpty else { return }
            let next = self.queue.removeFirst()
            self.present(next)
        }
    }

    private func present(_ item: BridgeNotificationItem) {
        current = item

        if item.sound {
            playSound(priority: item.priority)
        }

        let panel = BridgeBannerPanel(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 96),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .mainMenu + 10
        panel.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces, .stationary, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.appearance = NSAppearance(named: .darkAqua)

        let view = BridgeBannerView(
            item: item,
            onAction: { [weak self] in
                self?.perform(item.action)
                self?.dismissCurrent()
            },
            onClose: { [weak self] in
                self?.dismissCurrent()
            }
        )
        let hosting = NSHostingView(rootView: view)
        hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 96)
        panel.contentView = hosting
        position(panel)

        panel.alphaValue = 0
        panel.orderFrontRegardless()
        self.panel = panel

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            panel.animator().alphaValue = 1
        }

        let duration = min(max(item.duration, 2), 20)
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(duration))
            guard !Task.isCancelled else { return }
            self?.dismissCurrent()
        }
    }

    private func position(_ panel: NSPanel) {
        let coordinator = BoringViewCoordinator.shared
        let screen = NSScreen.screen(withUUID: coordinator.selectedScreenUUID) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let frame = screen.frame
        let topInset = max(0, frame.maxY - screen.visibleFrame.maxY)
        let originX = frame.midX - panel.frame.width / 2
        let originY = frame.maxY - topInset - panel.frame.height + 6
        panel.setFrameOrigin(NSPoint(x: originX, y: originY))
    }

    private func perform(_ action: BridgeNotificationAction?) {
        guard let action, let value = action.value, !value.isEmpty else { return }
        switch action.type {
        case "openPath":
            NSWorkspace.shared.open(URL(fileURLWithPath: (value as NSString).expandingTildeInPath))
        case "openURL":
            if let url = URL(string: value) {
                NSWorkspace.shared.open(url)
            }
        default:
            if let url = URL(string: value), let scheme = url.scheme, !scheme.isEmpty, scheme != "file" {
                NSWorkspace.shared.open(url)
            } else {
                NSWorkspace.shared.open(URL(fileURLWithPath: (value as NSString).expandingTildeInPath))
            }
        }
    }

    private func playSound(priority: String) {
        let name = priority == "high" ? "Ping" : "Glass"
        NSSound(named: NSSound.Name(name))?.play()
    }
}

private final class BridgeBannerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

private struct BridgeBannerView: View {
    let item: BridgeNotificationItem
    let onAction: () -> Void
    let onClose: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.1))
                    .frame(width: 32, height: 32)
                Image(systemName: item.icon ?? "bell.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(item.priority == "high" ? Color.orange : Color.white.opacity(0.9))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !item.body.isEmpty {
                    Text(item.body)
                        .font(.system(size: 11, design: .rounded))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.6))
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color.white.opacity(0.08)))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 404, height: 68, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.black.opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(item.priority == "high" ? 0.28 : 0.12), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.55), radius: 14, x: 0, y: 6)
        .contentShape(RoundedRectangle(cornerRadius: 20))
        .onTapGesture {
            if item.action != nil {
                onAction()
            }
        }
        .frame(width: 420, height: 96, alignment: .top)
    }
}
