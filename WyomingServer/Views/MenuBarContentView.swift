import AppKit
import SwiftUI

/// Menu bar panel (`.menuBarExtraStyle(.window)`): server status and warnings above the
/// live diagram, whose components carry the actions (start/stop, logs, test, settings,
/// timers and alarms). The windows they open are unchanged.
struct MenuBarContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label(statusTitle, systemImage: statusSymbol)
                    .font(.headline)
                Spacer()
                Button("Quit Wyoming Server") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
                    .controlSize(.small)
            }
            if case .failed(let message) = model.serverState {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.red)
            }
            if let warning = configurationWarning {
                Label(warning, systemImage: "exclamationmark.triangle")
                    .font(.callout)
                    .foregroundStyle(.orange)
            }
            Divider()
            InfoView()
        }
        .padding(16)
        .frame(width: 920)
        // Opaque instead of the panel's translucent material, for legibility.
        .background(Color(nsColor: .windowBackgroundColor))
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
