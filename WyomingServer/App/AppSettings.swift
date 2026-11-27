import Foundation
import Observation

/// Persistent settings (UserDefaults, inside the app's sandbox container).
/// No audio or text is ever stored here.
@MainActor
@Observable
final class AppSettings {
    static let defaultPort = 10_310

    private enum Key {
        static let language = "languageID"
        static let voice = "voiceID"
        static let port = "port"
        static let startServerOnLaunch = "startServerOnLaunch"
        static let restrictToAddress = "restrictToAddress"
        static let allowedAddress = "allowedAddress"
        static let logVerbosity = "logVerbosity"
        static let echoMuseEnabled = "echoMuseEnabled"
        static let echoMusePort = "echoMusePort"
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// Language shared by STT and TTS (BCP 47). Empty until one is chosen.
    var languageID: String { didSet { defaults.set(languageID, forKey: Key.language) } }
    /// `AVSpeechSynthesisVoice` identifier of the chosen voice.
    var voiceID: String { didSet { defaults.set(voiceID, forKey: Key.voice) } }
    var port: Int { didSet { defaults.set(port, forKey: Key.port) } }
    /// Off by default.
    var startServerOnLaunch: Bool { didSet { defaults.set(startServerOnLaunch, forKey: Key.startServerOnLaunch) } }
    var restrictToAddress: Bool { didSet { defaults.set(restrictToAddress, forKey: Key.restrictToAddress) } }
    var allowedAddress: String { didSet { defaults.set(allowedAddress, forKey: Key.allowedAddress) } }
    /// Defaults to `.standard`: spoken content is hidden from the logs.
    var logVerbosity: LogVerbosity { didSet { defaults.set(logVerbosity.rawValue, forKey: Key.logVerbosity) } }

    static let defaultEchoMusePort = 8770

    var echoMuseEnabled: Bool { didSet { defaults.set(echoMuseEnabled, forKey: Key.echoMuseEnabled) } }
    var echoMusePort: Int { didSet { defaults.set(echoMusePort, forKey: Key.echoMusePort) } }
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        echoMuseEnabled = defaults.bool(forKey: Key.echoMuseEnabled)
        let storedEchoMusePort = defaults.integer(forKey: Key.echoMusePort)
        echoMusePort = (1024...65535).contains(storedEchoMusePort) ? storedEchoMusePort : Self.defaultEchoMusePort
        languageID = defaults.string(forKey: Key.language) ?? ""
        voiceID = defaults.string(forKey: Key.voice) ?? ""
        let storedPort = defaults.integer(forKey: Key.port)
        port = (1024...65535).contains(storedPort) ? storedPort : Self.defaultPort
        startServerOnLaunch = defaults.bool(forKey: Key.startServerOnLaunch)
        restrictToAddress = defaults.bool(forKey: Key.restrictToAddress)
        allowedAddress = defaults.string(forKey: Key.allowedAddress) ?? ""
        logVerbosity = LogVerbosity(rawValue: defaults.string(forKey: Key.logVerbosity) ?? "") ?? .standard
    }
}
