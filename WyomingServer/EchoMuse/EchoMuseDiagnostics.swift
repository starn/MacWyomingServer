import CoreFoundation
import Foundation

enum EchoMuseDiagnostics {
    static func registration(_ message: [String: Any]) -> String {
        let version = text(message["version"]) ?? "unknown"
        let board = text(message["board"]) ?? "unknown"
        let baseOS = text(message["base_os"]) ?? "unknown"
        let capabilities = (message["capabilities"] as? [String] ?? []).prefix(40)
            .compactMap { text($0) }.sorted().joined(separator: ",")
        return "firmware=\(version) board=\(board) base_os=\(baseOS) capabilities=\(capabilities.isEmpty ? "none reported" : capabilities)"
    }

    static func configurationSent(_ message: [String: Any], parameters: EchoMuseDotParameters,
                                  colors: EchoMuseRingColors) -> String {
        // Log only known, non-secret fields. Missing overrides remain on the device.
        let fields = ["wakeWordEnabled", "owwOnDevice", "owwModel", "owwThreshold", "wakeSound",
                      "micGainDb", "aecEnabled", "bargeInEnabled"]
        let overrides = fields.map { key in "\(key)=\(text(message[key]) ?? "dot_setting")" }
        let volume = parameters.volumeLevel.map { "\($0)/127" } ?? "dot_setting"
        return (overrides + ["speaker_level=\(volume)",
                             "listening_ring=\(color(colors.listening))",
                             "thinking_ring=\(color(colors.thinking))",
                             "reply_ring=\(color(colors.replying))"]).joined(separator: " ")
    }

    static func button(_ message: [String: Any]) -> String {
        let code = message["clickType"] as? Int
        let name: String
        switch code {
        case 138: name = "action"
        case 115: name = "volume_up"
        case 114: name = "volume_down"
        case 113: name = "mic_mute"
        default: name = "unknown"
        }
        let phase = (message["down"] as? Bool).map { $0 ? "pressed" : "released" } ?? "unknown"
        let held = (message["heldMs"] as? Int).map(String.init) ?? "unreported"
        let muted = (message["muted"] as? Bool).map(String.init) ?? "unreported"
        return "button=\(name) code=\(code.map(String.init) ?? "unreported") phase=\(phase) held_ms=\(held) microphone_muted=\(muted)"
    }

    static func text(_ value: Any?) -> String? {
        let original: String
        switch value {
        case let value as String: original = value
        case let value as NSNumber:
            original = CFGetTypeID(value) == CFBooleanGetTypeID() ? String(value.boolValue) : value.stringValue
        default: return nil
        }
        let clean = String(original.prefix(100)).components(separatedBy: .controlCharacters)
            .joined(separator: " ").trimmingCharacters(in: .whitespaces)
        return clean.isEmpty ? nil : clean
    }

    private static func color(_ rgb: Int) -> String {
        String(format: "#%06X", rgb & 0xFFFFFF)
    }
}
