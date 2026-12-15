//
//  LocalSendService.swift
//  boringNotch
//
//  Provides the LocalSend quick-share flow: discovers devices, lets the user
//  pick one and uploads the dropped files using the LocalSend v2 protocol.
//

import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

@MainActor
final class LocalSendService: ObservableObject {
    static let shared = LocalSendService()

    @Published private(set) var statusText: String?
    @Published private(set) var isBusy = false

    private struct SendFile {
        let url: URL
        let info: LocalSendFileInfo
    }

    private final class DeviceMenuTarget: NSObject {
        var selectedIndex: Int?

        @objc func selectDevice(_ sender: NSMenuItem) {
            selectedIndex = sender.tag
        }
    }

    private let client = LocalSendClient()
    private var tempDirectories: [URL] = []
    private var lastReportedPercent = -1

    private init() {}

    // MARK: - Entry point

    func share(items: [Any], from view: NSView?) async {
        guard !isBusy else { return }
        isBusy = true
        SharingStateManager.shared.beginInteraction()
        defer {
            isBusy = false
            statusText = nil
            cleanupTempDirectories()
            SharingStateManager.shared.endInteraction()
        }

        do {
            let payloadFiles = try preparePayloads(from: items)
            guard !payloadFiles.isEmpty else {
                presentAlert(title: "LocalSend", message: LocalSendError.nothingToSend.localizedDescription)
                return
            }

            statusText = "Looking for LocalSend devices…"
            // Include this Mac too: a LocalSend instance running locally is a
            // valid target (handy for testing and for saving into Downloads).
            let devices = await client.discoverDevices(includeOwnAddresses: true)
            guard !devices.isEmpty else {
                presentAlert(
                    title: "No LocalSend devices found",
                    message: "Make sure LocalSend is open on the other device and that both devices are on the same Wi‑Fi network.\n\nOn the first run, allow Boring Notch in System Settings → Privacy & Security → Local Network."
                )
                return
            }

            statusText = "Choose a device…"
            guard let device = chooseDevice(from: devices, in: view) else {
                return
            }

            try await send(files: payloadFiles, to: device)
        } catch is CancellationError {
            return
        } catch let error as LocalSendError {
            presentAlert(title: "LocalSend", message: error.localizedDescription)
        } catch {
            presentAlert(title: "LocalSend", message: error.localizedDescription)
        }
    }

    // MARK: - Preparing files

    private func preparePayloads(from items: [Any]) throws -> [SendFile] {
        var files: [SendFile] = []

        for item in items {
            if let url = item as? URL {
                if url.isFileURL {
                    let values = try url.resourceValues(forKeys: [.isDirectoryKey])
                    if values.isDirectory == true {
                        throw LocalSendError.foldersUnsupported
                    }
                    files.append(try makeSendFile(from: url))
                } else {
                    let textURL = try writeTempText(url.absoluteString + "\n", name: "Link.txt")
                    files.append(try makeSendFile(from: textURL))
                }
            } else if let text = item as? String {
                let textURL = try writeTempText(text, name: "Text.txt")
                files.append(try makeSendFile(from: textURL))
            } else if let text = item as? NSString {
                let textURL = try writeTempText(text as String, name: "Text.txt")
                files.append(try makeSendFile(from: textURL))
            }
        }

        return files
    }

    private func makeSendFile(from url: URL) throws -> SendFile {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .contentModificationDateKey, .isDirectoryKey])
        if values.isDirectory == true {
            throw LocalSendError.foldersUnsupported
        }

        let size = Int64(values.fileSize ?? 0)
        let mimeType = values.contentType?.preferredMIMEType ?? "application/octet-stream"
        let modified = values.contentModificationDate.map { ISO8601DateFormatter().string(from: $0) }

        let info = LocalSendFileInfo(
            id: UUID().uuidString,
            fileName: url.lastPathComponent,
            size: size,
            fileType: mimeType,
            sha256: nil,
            preview: nil,
            metadata: LocalSendFileInfo.Metadata(modified: modified, accessed: nil)
        )
        return SendFile(url: url, info: info)
    }

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalSend-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        tempDirectories.append(directory)
        return directory
    }

    private func writeTempText(_ text: String, name: String) throws -> URL {
        let directory = try makeTempDirectory()
        let url = directory.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func cleanupTempDirectories() {
        for directory in tempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        tempDirectories.removeAll()
    }

    // MARK: - Sending

    private func send(files: [SendFile], to device: LocalSendDevice) async throws {
        let infos = files.map(\.info)
        let outcome = try await prepareWithPIN(device: device, files: infos)

        switch outcome {
        case .nothingNeeded:
            statusText = "Finished"
            try? await Task.sleep(for: .seconds(1.0))
            return
        case .accepted(let sessionId, let tokens):
            let acceptedFiles = files.filter { tokens[$0.info.id] != nil }
            guard !acceptedFiles.isEmpty else {
                statusText = "\(device.alias) did not accept any files"
                try? await Task.sleep(for: .seconds(1.2))
                return
            }

            for (index, file) in acceptedFiles.enumerated() {
                guard let token = tokens[file.info.id] else { continue }
                let baseStatus = "Sending \(index + 1)/\(acceptedFiles.count) to \(device.alias)"
                statusText = baseStatus + "…"
                lastReportedPercent = -1

                do {
                    try await client.uploadFile(
                        device: device,
                        sessionId: sessionId,
                        fileId: file.info.id,
                        token: token,
                        fileURL: file.url,
                        onProgress: { [weak self] sent, total in
                            guard total > 0 else { return }
                            let percent = min(100, Int((Double(sent) / Double(total)) * 100))
                            Task { @MainActor [weak self] in
                                guard let self, self.lastReportedPercent != percent else { return }
                                self.lastReportedPercent = percent
                                self.statusText = "\(baseStatus) — \(percent)%"
                            }
                        }
                    )
                } catch {
                    await client.cancel(device: device, sessionId: sessionId)
                    throw error
                }
            }

            let skipped = files.count - acceptedFiles.count
            if skipped > 0 {
                statusText = "Sent \(acceptedFiles.count) of \(files.count) files to \(device.alias)"
            } else if acceptedFiles.count == 1 {
                statusText = "Sent to \(device.alias)"
            } else {
                statusText = "Sent \(acceptedFiles.count) files to \(device.alias)"
            }
            try? await Task.sleep(for: .seconds(1.2))
        }
    }

    private func prepareWithPIN(device: LocalSendDevice, files: [LocalSendFileInfo]) async throws -> LocalSendPrepareOutcome {
        var pin: String?

        prepareLoop: while true {
            statusText = "Waiting for \(device.alias) to accept…"
            do {
                let outcome = try await client.prepareUpload(device: device, files: files, pin: pin)
                statusText = "Preparing transfer…"
                return outcome
            } catch LocalSendError.pinRequired {
                let invalidPIN = pin != nil
                guard let entered = promptForPIN(deviceAlias: device.alias, invalidPIN: invalidPIN) else {
                    statusText = "Cancelled"
                    try? await Task.sleep(for: .seconds(0.6))
                    throw CancellationError()
                }
                pin = entered
                continue prepareLoop
            }
        }
    }

    // MARK: - Device picker

    private func chooseDevice(from devices: [LocalSendDevice], in view: NSView?) -> LocalSendDevice? {
        let target = DeviceMenuTarget()
        let menu = NSMenu()
        menu.autoenablesItems = false

        for (index, device) in devices.enumerated() {
            let item = NSMenuItem(
                title: "\(device.alias) — \(device.detailText)",
                action: #selector(DeviceMenuTarget.selectDevice(_:)),
                keyEquivalent: ""
            )
            item.target = target
            item.tag = index
            item.image = Self.icon(for: device)
            item.isEnabled = true
            menu.addItem(item)
        }

        if let view {
            NSApp.activate(ignoringOtherApps: true)
            let point = view.isFlipped
                ? NSPoint(x: 8, y: view.bounds.height + 6)
                : NSPoint(x: 8, y: -6)
            menu.popUp(positioning: nil, at: point, in: view)
        } else {
            NSApp.activate(ignoringOtherApps: true)
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }

        guard let index = target.selectedIndex, devices.indices.contains(index) else {
            return nil
        }
        return devices[index]
    }

    private static func icon(for device: LocalSendDevice) -> NSImage? {
        let symbolName: String
        switch device.deviceType?.lowercased() {
        case "mobile": symbolName = "iphone"
        case "desktop": symbolName = "desktopcomputer"
        case "web": symbolName = "globe"
        case "server": symbolName = "server.rack"
        case "headless": symbolName = "terminal"
        default: symbolName = "circle.grid.2x2"
        }
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        image?.isTemplate = true
        return image
    }

    // MARK: - Prompts

    private func promptForPIN(deviceAlias: String, invalidPIN: Bool) -> String? {
        let alert = NSAlert()
        alert.messageText = invalidPIN ? "Invalid PIN" : "PIN required"
        alert.informativeText = invalidPIN
            ? "The PIN was not accepted. Enter the PIN shown in LocalSend on \(deviceAlias)."
            : "\(deviceAlias) requires a PIN to accept files."
        alert.alertStyle = invalidPIN ? .warning : .informational
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "PIN"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 11)
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let response = withActivatedApp { alert.runModal() }
        guard response == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    private func presentAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 11)
        alert.window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        _ = withActivatedApp { alert.runModal() }
    }

    private func withActivatedApp<T>(_ body: () -> T) -> T {
        let previousPolicy = NSApp.activationPolicy()
        let didChangePolicy = previousPolicy != .regular
        if didChangePolicy {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        defer {
            if didChangePolicy {
                NSApp.setActivationPolicy(previousPolicy)
            }
        }
        return body()
    }
}
