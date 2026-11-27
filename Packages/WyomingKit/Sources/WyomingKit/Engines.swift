import Foundation

/// Erreur métier transmise au client sous forme d'événement `error`.
public struct VoiceServiceError: LocalizedError, Sendable, Equatable, CustomStringConvertible {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var description: String { "\(code): \(message)" }
    public var errorDescription: String? { message }
}

/// Session de transcription : reçoit le PCM au fil de l'eau, rend le texte final à `finish()`.
public protocol SpeechToTextSession: Sendable {
    /// PCM entrelacé little-endian au format annoncé à l'ouverture, aligné sur des trames entières.
    func appendAudio(_ pcm: Data) async throws
    /// Termine l'entrée et retourne la transcription finale.
    func finish() async throws -> String
    /// Abandonne la session (déconnexion, arrêt du serveur).
    func cancel() async
}

public protocol SpeechToTextEngine: Sendable {
    func beginTranscription(language: String, format: AudioFormat) async throws -> any SpeechToTextSession
}

/// Sortie de synthèse : d'abord exactement un `.format`, puis des blocs `.audio`.
public enum SynthesisOutput: Sendable, Equatable {
    case format(AudioFormat)
    case audio(Data)
}

public protocol TextToSpeechEngine: Sendable {
    /// - Parameters:
    ///   - voice: identifiant demandé par le client (`synthesize.voice.name`), ou `nil`.
    ///   - language: langue demandée (`synthesize.voice.language`), ou `nil`.
    func synthesize(text: String, voice: String?, language: String?) -> AsyncThrowingStream<SynthesisOutput, Error>
}

/// Fournit l'état courant annoncé par `info` (langue, voix, modèle installé).
public protocol ServiceDescriptionProvider: Sendable {
    func currentDescription() async -> ServiceDescription
}

/// Fournisseur figé, utile pour les tests et l'outil de développement.
public struct StaticDescriptionProvider: ServiceDescriptionProvider {
    public let description: ServiceDescription
    public init(_ description: ServiceDescription) { self.description = description }
    public func currentDescription() async -> ServiceDescription { description }
}
