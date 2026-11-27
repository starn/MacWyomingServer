import Foundation

/// Un événement Wyoming : en-tête JSON sur une ligne, données JSON facultatives
/// (`data_length`) puis charge utile binaire facultative (`payload_length`).
///
/// Format de référence : `wyoming/event.py` (bibliothèque Python rhasspy/wyoming).
public struct WyomingEvent: Sendable, Equatable {
    public var type: String
    public var data: [String: JSONValue]
    public var payload: Data?

    public init(type: String, data: [String: JSONValue] = [:], payload: Data? = nil) {
        self.type = type
        self.data = data
        self.payload = payload
    }
}

/// Types d'événements pris en charge par ce serveur.
public enum WyomingEventType {
    public static let describe = "describe"
    public static let info = "info"
    public static let transcribe = "transcribe"
    public static let transcript = "transcript"
    public static let audioStart = "audio-start"
    public static let audioChunk = "audio-chunk"
    public static let audioStop = "audio-stop"
    public static let synthesize = "synthesize"
    public static let error = "error"
    public static let ping = "ping"
    public static let pong = "pong"
}

/// Format PCM brut tel que décrit par `audio-start` / `audio-chunk`.
public struct AudioFormat: Sendable, Equatable, CustomStringConvertible {
    /// Fréquence d'échantillonnage en Hz.
    public var rate: Int
    /// Taille d'un échantillon en octets (2 = 16 bits signés little-endian).
    public var width: Int
    /// Nombre de canaux entrelacés.
    public var channels: Int

    public init(rate: Int, width: Int, channels: Int) {
        self.rate = rate
        self.width = width
        self.channels = channels
    }

    public init?(data: [String: JSONValue]) {
        guard let rate = data["rate"]?.intValue,
            let width = data["width"]?.intValue,
            let channels = data["channels"]?.intValue
        else { return nil }
        self.init(rate: rate, width: width, channels: channels)
    }

    public var bytesPerFrame: Int { width * channels }
    public var bytesPerSecond: Int { rate * bytesPerFrame }

    public var data: [String: JSONValue] {
        ["rate": .int(rate), "width": .int(width), "channels": .int(channels)]
    }

    public var description: String {
        let layout: String
        switch channels {
        case 1: layout = "mono"
        case 2: layout = "stereo"
        default: layout = "\(channels) channels"
        }
        return "\(rate) Hz, \(width * 8)-bit, \(layout)"
    }
}

// MARK: - Constructeurs d'événements

extension WyomingEvent {
    public static func audioStart(_ format: AudioFormat, timestamp: Int? = nil) -> WyomingEvent {
        var data = format.data
        data["timestamp"] = timestamp.map(JSONValue.int) ?? .null
        return WyomingEvent(type: WyomingEventType.audioStart, data: data)
    }

    public static func audioChunk(_ format: AudioFormat, audio: Data, timestamp: Int? = nil) -> WyomingEvent {
        var data = format.data
        data["timestamp"] = timestamp.map(JSONValue.int) ?? .null
        return WyomingEvent(type: WyomingEventType.audioChunk, data: data, payload: audio)
    }

    public static func audioStop(timestamp: Int? = nil) -> WyomingEvent {
        WyomingEvent(type: WyomingEventType.audioStop, data: ["timestamp": timestamp.map(JSONValue.int) ?? .null])
    }

    public static func transcript(_ text: String, language: String?) -> WyomingEvent {
        var data: [String: JSONValue] = ["text": .string(text)]
        if let language { data["language"] = .string(language) }
        return WyomingEvent(type: WyomingEventType.transcript, data: data)
    }

    public static func error(_ text: String, code: String? = nil) -> WyomingEvent {
        var data: [String: JSONValue] = ["text": .string(text)]
        if let code { data["code"] = .string(code) }
        return WyomingEvent(type: WyomingEventType.error, data: data)
    }
}
