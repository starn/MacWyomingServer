import Foundation

/// Voix TTS annoncée à Home Assistant.
public struct VoiceDescription: Sendable, Equatable {
    /// Identifiant stable (identifiant `AVSpeechSynthesisVoice`). Home Assistant le
    /// renvoie tel quel dans `synthesize.voice.name`.
    public var id: String
    /// Nom lisible affiché dans Home Assistant.
    public var displayName: String
    /// Langue BCP 47 (ex. `fr-FR`).
    public var language: String

    public init(id: String, displayName: String, language: String) {
        self.id = id
        self.displayName = displayName
        self.language = language
    }
}

/// Ce que le serveur annonce dans l'événement `info`. Il ne déclare qu'une langue,
/// commune au STT et au TTS, et uniquement les capacités réellement implémentées
/// (pas de streaming de transcription ni de synthèse en v1).
public struct ServiceDescription: Sendable, Equatable {
    public var appName: String
    public var appVersion: String
    /// Langue commune STT/TTS au format BCP 47.
    public var language: String
    /// Le modèle SpeechTranscriber de cette langue est installé sur le Mac.
    public var sttInstalled: Bool
    /// Voix disponibles pour la langue ; la voix choisie dans les réglages en premier.
    public var voices: [VoiceDescription]

    public init(appName: String, appVersion: String, language: String, sttInstalled: Bool, voices: [VoiceDescription]) {
        self.appName = appName
        self.appVersion = appVersion
        self.language = language
        self.sttInstalled = sttInstalled
        self.voices = voices
    }

    static let attribution: JSONValue = [
        "name": "Apple",
        "url": "https://developer.apple.com/documentation/speech",
    ]

    /// Construit l'événement `info` (schéma `wyoming/info.py`).
    public func infoEvent() -> WyomingEvent {
        let asrModel: JSONValue = [
            "name": .string("speechtranscriber-\(language)"),
            "attribution": Self.attribution,
            "installed": .bool(sttInstalled),
            "description": .string("SpeechAnalyzer / SpeechTranscriber (\(language)), on device"),
            "version": .string(appVersion),
            "languages": [.string(language)],
        ]
        let asr: JSONValue = [
            "name": .string("\(appName) STT"),
            "attribution": Self.attribution,
            "installed": .bool(sttInstalled),
            "description": .string("Local macOS speech-to-text (SpeechAnalyzer)"),
            "version": .string(appVersion),
            "models": [asrModel],
            "supports_transcript_streaming": false,
            "requires_external_vad": true,
            "prefers_auto_gain_enabled": true,
            "prefers_noise_reduction_enabled": true,
        ]
        let ttsVoices: [JSONValue] = voices.map { voice in
            [
                "name": .string(voice.id),
                "attribution": Self.attribution,
                "installed": true,
                "description": .string(voice.displayName),
                "version": nil,
                "languages": [.string(voice.language)],
                "speakers": nil,
            ]
        }
        let tts: JSONValue = [
            "name": .string("\(appName) TTS"),
            "attribution": Self.attribution,
            "installed": .bool(!voices.isEmpty),
            "description": .string("Local macOS text-to-speech (AVSpeechSynthesizer)"),
            "version": .string(appVersion),
            "voices": .array(ttsVoices),
            "supports_synthesize_streaming": false,
        ]
        return WyomingEvent(
            type: WyomingEventType.info,
            data: [
                "asr": [asr],
                "tts": [tts],
                "handle": [],
                "intent": [],
                "wake": [],
                "mic": [],
                "snd": [],
            ])
    }

    /// Vrai si `requested` désigne la langue servie : même code de langue principal
    /// (`fr`, `fr-FR`, `fr_FR` acceptés pour `fr-FR`). Une région explicitement différente
    /// reste acceptée, car le modèle est choisi par l'utilisateur dans l'app.
    public func supportsLanguage(_ requested: String?) -> Bool {
        guard let requested, !requested.isEmpty else { return true }
        return Self.primaryLanguage(requested) == Self.primaryLanguage(language)
    }

    static func primaryLanguage(_ tag: String) -> String {
        let normalized = tag.replacingOccurrences(of: "_", with: "-").lowercased()
        return String(normalized.split(separator: "-").first ?? Substring(normalized))
    }
}
