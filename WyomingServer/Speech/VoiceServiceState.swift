import AVFoundation
import Foundation
import WyomingKit

/// State shared between the UI (main thread) and the server (concurrent connections):
/// language, chosen voice, announced voices and STT model presence.
final class VoiceServiceState: ServiceDescriptionProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var description: ServiceDescription
    private var configuredVoiceID: String?

    init(appName: String, appVersion: String) {
        description = ServiceDescription(appName: appName, appVersion: appVersion, language: "en-US", sttInstalled: false, voices: [])
    }

    /// Identifier of the single voice announced to Home Assistant. It stands for
    /// "the voice chosen in this app", so Home Assistant's required voice field has one
    /// stable choice and the voice is managed here.
    static let serverDefaultVoiceID = "server-default"

    private static let knownLanguageTags = Locale.availableIdentifiers.map {
        Locale(identifier: $0).identifier(.bcp47)
    }

    func update(language: String, sttInstalled: Bool, voices: [VoiceOption], selectedVoiceID: String?) {
        let baseLanguage = Locale.Language(identifier: language).languageCode?.identifier ?? language
        let transcriptionAliases = [baseLanguage] + Self.knownLanguageTags.filter {
            ServiceDescription.primaryLanguageMatches($0, language)
        }
        let voiceLanguages = voices.map(\.language)
        let synthesisAliases = transcriptionAliases + voiceLanguages + voiceLanguages.compactMap {
            Locale.Language(identifier: $0).languageCode?.identifier
        }
        // The speaker's locale selects pronunciation; the wire voice ID stays stable.
        let described = voices.isEmpty ? [] : [
            VoiceDescription(
                id: Self.serverDefaultVoiceID,
                displayName: "Server default (set in the Wyoming Server app)",
                language: language,
                languageAliases: synthesisAliases)
        ]
        lock.lock()
        description.language = language
        description.transcriptionLanguageAliases = transcriptionAliases
        description.sttInstalled = sttInstalled
        description.voices = described
        configuredVoiceID = selectedVoiceID
        lock.unlock()
    }

    func currentDescription() async -> ServiceDescription {
        snapshot()
    }

    func snapshot() -> ServiceDescription {
        lock.lock()
        defer { lock.unlock() }
        return description
    }

    /// Voice used for every request. The voice is managed by this app only: whatever the
    /// client asks for (Home Assistant sends `server-default`, or an older pipeline may still
    /// send a previous voice identifier), the app's setting wins:
    /// 1. the voice from Settings if it is still installed;
    /// 2. otherwise the system default voice for the language (voice removed meanwhile).
    func resolveVoice(requested: String?, localLanguage: String? = nil) -> AVSpeechSynthesisVoice? {
        let (language, configured): (String, String?) = {
            lock.lock()
            defer { lock.unlock() }
            return (description.language, configuredVoiceID)
        }()
        if let localLanguage, !ServiceDescription.primaryLanguageMatches(language, localLanguage) {
            return AVSpeechSynthesisVoice(language: localLanguage)
                ?? VoiceCatalog.usableVoices().first { ServiceDescription.primaryLanguageMatches($0.language, localLanguage) }
        }
        if let voice = VoiceCatalog.installedVoice(identifier: configured) {
            return voice
        }
        return AVSpeechSynthesisVoice(language: language)
            ?? VoiceCatalog.usableVoices().first { ServiceDescription.primaryLanguageMatches($0.language, language) }
            ?? VoiceCatalog.usableVoices().first
    }
}

extension ServiceDescription {
    static func primaryLanguageMatches(_ a: String, _ b: String) -> Bool {
        func primary(_ tag: String) -> String {
            String(tag.replacingOccurrences(of: "_", with: "-").lowercased().split(separator: "-").first ?? "")
        }
        return primary(a) == primary(b)
    }
}
