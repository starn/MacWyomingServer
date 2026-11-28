import AppKit
import AVFoundation
import Foundation
import Speech

/// Language offered for speech recognition in Settings.
struct LanguageOption: Identifiable, Hashable {
    /// Identifiant BCP 47, ex. `fr-FR`.
    let id: String
    let displayName: String
    /// SpeechTranscriber supports this language.
    let sttSupported: Bool
    /// The speech model is already installed.
    let sttInstalled: Bool
    let voiceCount: Int

    static func languageCode(for id: String) -> String {
        Locale.Components(identifier: id).languageComponents.languageCode?.identifier ?? id
    }

    var languageCode: String { Self.languageCode(for: id) }

    var variantName: String {
        let components = Locale.Components(identifier: id).languageComponents
        let locale = Locale.current
        let region = components.region.map { locale.localizedString(forRegionCode: $0.identifier) ?? $0.identifier }
        let script = components.script.map { locale.localizedString(forScriptCode: $0.identifier) ?? $0.identifier }
        let parts = [region, script].compactMap { $0 }
        return parts.isEmpty ? String(localized: "Default") : parts.joined(separator: " · ")
    }
}

struct VoiceOption: Identifiable, Hashable {
    /// `AVSpeechSynthesisVoice.identifier`, stable entre les lancements.
    let id: String
    let name: String
    let language: String
    let quality: String

    var label: String { "\(name) — \(quality)" }

    var languageCode: String { LanguageOption.languageCode(for: language) }

    var pickerLabel: String {
        let components = Locale.Components(identifier: language).languageComponents
        let variant = [components.region?.identifier, components.script?.identifier]
            .compactMap { $0 }.joined(separator: " · ")
        let voiceName = quality == "Standard" ? name : label
        return variant.isEmpty ? voiceName : "\(variant) - \(voiceName)"
    }
}

enum VoiceCatalog {
    /// Usable voices: excludes Personal Voices (separate authorization)
    /// and novelty voices, which are unsuitable for an assistant.
    static func usableVoices() -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().filter { voice in
            !voice.voiceTraits.contains(.isPersonalVoice) && !voice.voiceTraits.contains(.isNoveltyVoice)
        }
    }

    static func voices(preferredLanguage: String) -> [VoiceOption] {
        usableVoices()
            .map { voice in
                VoiceOption(id: voice.identifier, name: displayName(voice.name), language: voice.language, quality: qualityLabel(voice.quality))
            }
            .sorted { lhs, rhs in
                let lhsPreferred = lhs.language == preferredLanguage
                let rhsPreferred = rhs.language == preferredLanguage
                if lhsPreferred != rhsPreferred { return lhsPreferred }
                if lhs.language != rhs.language { return lhs.language < rhs.language }
                if lhs.quality != rhs.quality { return qualityRank(lhs.quality) > qualityRank(rhs.quality) }
                return lhs.name == rhs.name ? lhs.id < rhs.id : lhs.name < rhs.name
            }
    }

    /// macOS already appends the quality to some names ("Audrey (Enhanced)"); drop that
    /// suffix since the quality is shown separately.
    static func displayName(_ name: String) -> String {
        guard name.hasSuffix(")"), let open = name.lastIndex(of: "("), open > name.startIndex else { return name }
        let trimmed = name[..<open].trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? name : trimmed
    }

    static func qualityLabel(_ quality: AVSpeechSynthesisVoiceQuality) -> String {
        switch quality {
        case .premium: return "Premium"
        case .enhanced: return "Enhanced"
        default: return "Standard"
        }
    }

    private static func qualityRank(_ label: String) -> Int {
        switch label {
        case "Premium": return 2
        case "Enhanced": return 1
        default: return 0
        }
    }

    /// The voice actually installed for this identifier, or `nil`.
    static func installedVoice(identifier: String?) -> AVSpeechSynthesisVoice? {
        guard let identifier, !identifier.isEmpty else { return nil }
        return AVSpeechSynthesisVoice(identifier: identifier)
    }

    /// Offered languages: SpeechTranscriber languages.
    /// When SpeechTranscriber is unavailable on this Mac, voice languages are listed
    /// (STT is then announced as not installed).
    static func availableLanguages() async -> [LanguageOption] {
        var voiceCounts: [String: Int] = [:]
        for voice in usableVoices() { voiceCounts[voice.language, default: 0] += 1 }

        var supportedIDs: Set<String> = []
        var installed: Set<String> = []
        if await SpeechTranscriber.isAvailable {
            let supported = await SpeechTranscriber.supportedLocales
            supportedIDs = Set(supported.map { $0.identifier(.bcp47) })
            let installedLocales = await SpeechTranscriber.installedLocales
            installed = Set(installedLocales.map { $0.identifier(.bcp47) })
        }

        let ids: [String]
        if supportedIDs.isEmpty {
            ids = Array(voiceCounts.keys)
        } else {
            ids = Array(supportedIDs)
        }
        return ids.map { id in
            LanguageOption(
                id: id,
                displayName: Locale.current.localizedString(forIdentifier: id) ?? id,
                sttSupported: supportedIDs.contains(id),
                sttInstalled: installed.contains(id),
                voiceCount: voiceCounts[id] ?? 0)
        }
        .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
    }

    /// Sample sentence used by the voice demo button, in the 10 most common languages
    /// (English for any other language).
    static func demoPhrase(for language: String) -> String {
        let primary = String(language.replacingOccurrences(of: "_", with: "-").lowercased().split(separator: "-").first ?? "en")
        switch primary {
        case "fr": return "Ceci est un test de la voix sélectionnée."
        case "es": return "Esta es una prueba de la voz seleccionada."
        case "de": return "Dies ist ein Test der ausgewählten Stimme."
        case "it": return "Questa è una prova della voce selezionata."
        case "pt": return "Este é um teste da voz selecionada."
        case "zh": return "这是对所选语音的测试。"
        case "ja": return "これは選択した音声のテストです。"
        case "ru": return "Это проверка выбранного голоса."
        case "ar": return "هذا اختبار للصوت المحدد."
        default: return "This is a test of the selected voice."
        }
    }

    /// Opens System Settings > Accessibility > Spoken Content, where voices are downloaded
    /// (ⓘ button next to System Voice). Falls back to the Accessibility pane.
    static func openVoiceSettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.universalaccess?SpokenContent",
            "x-apple.systempreferences:com.apple.preference.universalaccess",
        ]
        for candidate in candidates {
            if let url = URL(string: candidate), NSWorkspace.shared.open(url) { return }
        }
    }

    /// Default language: the system's if available, otherwise the first one.
    static func preferredDefault(in options: [LanguageOption]) -> String? {
        let current = Locale.current.identifier(.bcp47)
        if options.contains(where: { $0.id == current }) { return current }
        let primary = Locale.current.language.languageCode?.identifier
        if let primary, let match = options.first(where: { $0.id.hasPrefix(primary + "-") && $0.sttInstalled }) ?? options.first(where: { $0.id.hasPrefix(primary + "-") }) {
            return match.id
        }
        return options.first?.id
    }
}
