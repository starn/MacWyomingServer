import Foundation
import Observation
import WyomingKit

/// How much detail the log window records.
enum LogVerbosity: String, CaseIterable, Identifiable {
    /// Warnings and errors only.
    case errors
    /// All activity, but spoken content (transcripts, text to speak) is replaced by its length.
    case standard
    /// All activity including spoken content.
    case verbose

    var id: String { rawValue }

    var title: String {
        switch self {
        case .errors: return "Errors only"
        case .standard: return "Standard (hide spoken content)"
        case .verbose: return "Verbose (show spoken content)"
        }
    }
}

struct LogEntry: Identifiable, Hashable {
    enum Level: Hashable {
        case info, warning, error
    }

    let id = UUID()
    let date: Date
    let level: Level
    let message: String
}

/// In-memory activity log shown in the Logs window.
///
/// Privacy: entries live only in memory (cleared on quit, capped in size) and the
/// verbosity filter is applied when an event is recorded, so hidden content is never
/// kept, even temporarily.
@MainActor
@Observable
final class LogStore {
    static let capacity = 1_000
    static let messageByteLimit = 4_096

    @ObservationIgnored private var buffer = [LogEntry?](repeating: nil, count: LogStore.capacity)
    @ObservationIgnored private var nextIndex = 0
    @ObservationIgnored private var count = 0
    private var latestID: UUID?

    var entries: [LogEntry] {
        guard latestID != nil else { return [] }
        let firstIndex = (nextIndex - count + Self.capacity) % Self.capacity
        return (0..<count).compactMap { buffer[(firstIndex + $0) % Self.capacity] }
    }

    func clear() {
        buffer = [LogEntry?](repeating: nil, count: Self.capacity)
        nextIndex = 0
        count = 0
        latestID = nil
    }

    func info(_ message: String, verbosity: LogVerbosity) {
        guard verbosity != .errors else { return }
        append(.info, message)
    }

    func warning(_ message: String) {
        append(.warning, message)
    }

    func error(_ message: String) {
        append(.error, message)
    }

    /// Plain-text export for the Copy button.
    var text: String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate, .withFullTime, .withFractionalSeconds]
        return entries.map { entry in
            let level: String
            switch entry.level {
            case .info: level = "INFO"
            case .warning: level = "WARN"
            case .error: level = "ERROR"
            }
            return "\(formatter.string(from: entry.date)) [\(level)] \(entry.message)"
        }
        .joined(separator: "\n")
    }

    func record(_ event: WyomingLogEvent, verbosity: LogVerbosity) {
        switch event {
        case .clientConnected(let address):
            info("Client connected: \(address)", verbosity: verbosity)
        case .clientDisconnected(let address):
            info("Client disconnected: \(address)", verbosity: verbosity)
        case .clientRejected(let address, let reason):
            warning("Connection refused from \(address): \(reason)")
        case .describeAnswered:
            info("Service description sent (describe → info)", verbosity: verbosity)
        case .transcriptionStarted(let language, let format):
            info("Transcription started: \(language), \(format)", verbosity: verbosity)
        case .audioReceived(let duration, let format):
            info("Audio received: \(Self.seconds(duration)) (\(format))", verbosity: verbosity)
        case .audioLevel(let peak, let rms):
            guard verbosity == .verbose else { return }
            var message = "Audio level received: peak \(Self.decibels(peak)), RMS \(Self.decibels(rms))"
            if peak <= -60 {
                message += " — almost silent: the audio received contains no speech"
            } else if peak >= -0.5 {
                message += " — clipped"
            }
            info(message, verbosity: verbosity)
        case .transcriptSent(let text, let processing):
            let content = Self.content(text, verbosity: verbosity)
            info("Text sent: \(content) (recognized in \(Self.seconds(processing)))", verbosity: verbosity)
        case .synthesisRequested(let text, let voice):
            let content = Self.content(text, verbosity: verbosity)
            let voiceText = voice.map { ", voice \($0)" } ?? ""
            info("Text received for speech: \(content)\(voiceText)", verbosity: verbosity)
        case .audioSent(let duration, let format, let processing):
            info("Audio sent: \(Self.seconds(duration)) (\(format)), synthesized in \(Self.seconds(processing))", verbosity: verbosity)
        case .errorSent(let code, let message):
            error("Error sent to client [\(code)]: \(message)")
        case .protocolError(let message):
            error("Protocol error: \(message)")
        }
    }

    private func append(_ level: LogEntry.Level, _ message: String) {
        let entry = LogEntry(date: Date(), level: level, message: Self.bounded(message))
        buffer[nextIndex] = entry
        nextIndex = (nextIndex + 1) % Self.capacity
        count = min(count + 1, Self.capacity)
        latestID = entry.id
    }

    private static func bounded(_ message: String) -> String {
        let bytes = message.utf8.prefix(messageByteLimit + 1)
        guard bytes.count > messageByteLimit else { return message }
        let suffix = "…"
        var end = bytes.index(bytes.startIndex, offsetBy: messageByteLimit - suffix.utf8.count)
        while bytes[end] & 0xC0 == 0x80 { bytes.formIndex(before: &end) }
        return String(decoding: bytes[..<end], as: UTF8.self) + suffix
    }

    static func seconds(_ value: TimeInterval) -> String {
        value.formatted(.number.precision(.fractionLength(1))) + " s"
    }

    static func decibels(_ value: Double) -> String {
        guard value > AudioMeter.silenceFloorDBFS else { return "-∞ dBFS (digital silence)" }
        return value.formatted(.number.precision(.fractionLength(1))) + " dBFS"
    }

    /// Spoken content in verbose mode, otherwise only its length.
    static func content(_ text: String, verbosity: LogVerbosity) -> String {
        if verbosity == .verbose {
            return text.isEmpty ? "(empty)" : "\"\(text)\""
        }
        return text.isEmpty ? "(empty)" : "\(text.count) characters (hidden)"
    }
}
