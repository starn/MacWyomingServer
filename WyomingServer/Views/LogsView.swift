import AppKit
import SwiftUI

/// Activity log: connections, audio received, text sent, synthesis, errors.
struct LogsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        let entries = model.logs.entries
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(model.settings.logVerbosity.title, systemImage: verbosityIcon)
                    .foregroundStyle(.secondary)
                    .help("Change the verbosity in Settings > Logging")
                Button("Change…") {
                    WindowPresentation.open(.settings) { openSettings() }
                }
                .buttonStyle(.link)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.logs.text, forType: .string)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .disabled(entries.isEmpty)
                Button(role: .destructive) {
                    model.logs.clear()
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .disabled(entries.isEmpty)
            }
            .padding(10)

            Divider()

            ScrollViewReader { proxy in
                List(entries) { entry in
                    LogRow(entry: entry)
                        .id(entry.id)
                }
                .listStyle(.inset)
                .overlay {
                    if entries.isEmpty {
                        ContentUnavailableView(
                            "No events yet",
                            systemImage: "list.bullet.rectangle",
                            description: Text("Events appear here when Home Assistant connects or when you run a test."))
                    }
                }
                .onChange(of: entries.last?.id) { _, last in
                    if let last {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
                .onAppear {
                    if let last = entries.last?.id {
                        proxy.scrollTo(last, anchor: .bottom)
                    }
                }
            }

            Divider()
            Text("Most recent \(LogStore.capacity) events are kept in memory and cleared on quit.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
        }
        .frame(minWidth: 520, minHeight: 300)
    }

    private var verbosityIcon: String {
        switch model.settings.logVerbosity {
        case .errors: return "exclamationmark.triangle"
        case .standard: return "eye.slash"
        case .verbose: return "eye"
        }
    }
}

private struct LogRow: View {
    let entry: LogEntry

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(entry.date, format: .dateTime.hour().minute().second())
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(.secondary)
            Image(systemName: icon)
                .foregroundStyle(color)
                .frame(width: 14)
            Text(entry.message)
                .lineLimit(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var icon: String {
        switch entry.level {
        case .info: return "info.circle"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private var color: Color {
        switch entry.level {
        case .info: return .secondary
        case .warning: return .orange
        case .error: return .red
        }
    }
}
