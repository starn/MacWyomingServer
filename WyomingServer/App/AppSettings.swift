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
        static let echoMuseRingColors = "echoMuseRingColors"
        static let echoMuseWakeModels = "echoMuseWakeModels"
        static let echoMuseDotParameters = "echoMuseDotParameters"
    }

    @ObservationIgnored private let defaults: UserDefaults

    /// Speech recognition language (BCP 47). Empty until one is chosen.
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
    var echoMuseRingColors: EchoMuseRingColors {
        didSet { defaults.set(try? JSONEncoder().encode(echoMuseRingColors), forKey: Key.echoMuseRingColors) }
    }
    var echoMuseWakeModels: [String: EchoMuseWakeModel] {
        didSet { defaults.set(try? JSONEncoder().encode(echoMuseWakeModels), forKey: Key.echoMuseWakeModels) }
    }
    var echoMuseDotParameters: EchoMuseDotParameters {
        didSet { defaults.set(try? JSONEncoder().encode(echoMuseDotParameters), forKey: Key.echoMuseDotParameters) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        echoMuseEnabled = defaults.bool(forKey: Key.echoMuseEnabled)
        let storedEchoMusePort = defaults.integer(forKey: Key.echoMusePort)
        echoMusePort = (1024...65535).contains(storedEchoMusePort) ? storedEchoMusePort : Self.defaultEchoMusePort
        echoMuseRingColors = defaults.data(forKey: Key.echoMuseRingColors)
            .flatMap { try? JSONDecoder().decode(EchoMuseRingColors.self, from: $0) } ?? EchoMuseRingColors()
        echoMuseWakeModels = defaults.data(forKey: Key.echoMuseWakeModels)
            .flatMap { try? JSONDecoder().decode([String: EchoMuseWakeModel].self, from: $0) } ?? [:]
        echoMuseDotParameters = defaults.data(forKey: Key.echoMuseDotParameters)
            .flatMap { try? JSONDecoder().decode(EchoMuseDotParameters.self, from: $0) } ?? EchoMuseDotParameters()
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
