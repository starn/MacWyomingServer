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

    func update(language: String, sttInstalled: Bool, voices: [VoiceOption], selectedVoiceID: String?) {
        // One stable entry: its name never changes, so the choice saved in Home Assistant
        // stays valid when the voice is changed in the app.
        let described = voices.isEmpty ? [] : [
            VoiceDescription(
                id: Self.serverDefaultVoiceID,
                displayName: "Server default (set in the Wyoming Server app)",
                language: language)
        ]
        lock.lock()
        description.language = language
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
    func resolveVoice(requested: String?) -> AVSpeechSynthesisVoice? {
        let (language, configured): (String, String?) = {
            lock.lock()
            defer { lock.unlock() }
            return (description.language, configuredVoiceID)
        }()
        if let voice = VoiceCatalog.installedVoice(identifier: configured) {
            return voice
        }
        return AVSpeechSynthesisVoice(language: language)
            ?? VoiceCatalog.usableVoices().first { ServiceDescription.primaryLanguageMatches($0.language, language) }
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
