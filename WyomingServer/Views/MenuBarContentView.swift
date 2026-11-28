import AppKit
import SwiftUI

/// Native menu bar menu (`.menuBarExtraStyle(.menu)`): standard macOS highlight on hover,
/// keyboard navigation and shortcuts. Status lines are shown as disabled items.
struct MenuBarContentView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Label(statusTitle, systemImage: statusSymbol)

        if case .failed(let message) = model.serverState {
            Text(message)
        }

        if case .running(let port) = model.serverState {
            Section("Home Assistant address (click to copy)") {
                if model.addresses.isEmpty {
                    Text("No active network address — port \(String(port))")
                }
                ForEach(model.addresses) { entry in
                    Button("\(entry.address)   port \(String(port))") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(entry.address, forType: .string)
                    }
                }
                Text(model.connectionCount == 0 ? "No open sessions" : "\(model.connectionCount) open session(s)")
            }
        }

        if let warning = configurationWarning {
            Label(warning, systemImage: "exclamationmark.triangle")
        }

        Divider()

        if model.serverState.isRunning {
            Button("Stop Server") { Task { await model.stopServer() } }
                .keyboardShortcut("s")
        } else {
            Button(model.serverState == .starting ? "Starting…" : "Start Server") {
                Task { await model.startServer() }
            }
            .keyboardShortcut("s")
            .disabled(model.serverState == .starting)
        }

        Divider()

        Button("Logs") { show(.logs) }
            .keyboardShortcut("l")
        Button("Test") { show(.test) }
            .keyboardShortcut("t")
        Button("Settings…") {
            WindowPresentation.open(.settings) { openSettings() }
        }
        .keyboardShortcut(",")

        Divider()

        Button("Quit Wyoming Server") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func show(_ scene: WindowPresentation.Scene) {
        WindowPresentation.open(scene) { openWindow(id: scene.rawValue) }
    }

    private var statusTitle: String {
        switch model.serverState {
        case .stopped: return "Server stopped"
        case .starting: return "Starting…"
        case .running: return "Wyoming server running"
        case .failed: return "Server error"
        }
    }

    private var statusSymbol: String {
        switch model.serverState {
        case .running: return "checkmark.circle.fill"
        case .starting: return "hourglass"
        case .failed: return "xmark.octagon.fill"
        case .stopped: return "stop.circle"
        }
    }

    private var configurationWarning: String? {
        switch model.modelStatus {
        case .notInstalled: return "Speech model not installed: see Settings"
        case .unavailable: return "Speech-to-text is unavailable on this Mac"
        case .unsupported: return "Language not supported for speech-to-text"
        default: break
        }
        if model.selectedVoiceMissing { return "Selected voice missing: default voice used" }
        if model.voices.isEmpty && !model.settings.languageID.isEmpty { return "No usable macOS voice installed" }
        return nil
    }
}
