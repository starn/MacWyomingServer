import Foundation

/// Activity reported by the server and its sessions, for the in-app log window.
///
/// Events carry the spoken text (transcripts, text to synthesize) so the app can
/// decide, according to the user's verbosity setting, whether to show or hide it.
/// WyomingKit itself never stores or writes these events anywhere.
public enum WyomingLogEvent: Sendable, Equatable {
    case clientConnected(address: String)
    case clientDisconnected(address: String)
    case clientRejected(address: String, reason: String)
    case describeAnswered
    case transcriptionStarted(language: String, format: AudioFormat)
    /// Total audio received for one transcription, logged at `audio-stop`.
    case audioReceived(duration: TimeInterval, format: AudioFormat)
    /// Peak and RMS level of the audio received for one transcription, logged at `audio-stop`.
    case audioLevel(peakDBFS: Double, rmsDBFS: Double)
    case transcriptSent(text: String, processingTime: TimeInterval)
    case synthesisRequested(text: String, voice: String?)
    /// Total audio sent for one synthesis, logged at `audio-stop`.
    case audioSent(duration: TimeInterval, format: AudioFormat, processingTime: TimeInterval)
    case errorSent(code: String, message: String)
    case protocolError(String)
}

public typealias WyomingLogger = @Sendable (WyomingLogEvent) -> Void
