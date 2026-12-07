import CryptoKit
import Foundation
import Security
import WyomingKit

struct EchoMuseFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct EchoMuseRingColors: Codable, Equatable {
    static let alarm = 0xFFFFFF

    var listening = 0x00C880
    var thinking = 0xFFA555
    var replying = 0x59A9FF

    static func rgb(_ color: Int) -> [Int] {
        [color >> 16 & 255, color >> 8 & 255, color & 255]
    }

    static func frameMessage(_ color: Int, listening: Bool = false) -> [String: Any] {
        let channels = rgb(color)
        let leds = (0..<12).map { ["id": $0, "r": channels[0], "g": channels[1], "b": channels[2]] }
        return ["type": "leds", "leds": leds, "listening": listening]
    }

    static func animation(_ color: Int, listening: Bool = false, timeout: Int) -> [String: Any] {
        ["pattern": "solid", "colors": [rgb(color)], "listening": listening, "ttlSec": timeout]
    }
}

struct EchoMuseDotParameters: Codable, Equatable {
    var wakeWordEnabled = true
    var wakeSensitivity: Int?
    var wakeSound: Bool?
    var volume: Int?
    var micGainDB: Int?
    var echoCancellation: Bool?
    /// A WyomingServer-only setting. Missing in older saved configurations.
    var endOfSpeechThresholdDBFS: Int?
    var noiseSuppression: Bool?
    var maximumSpeechSeconds: Int?
    var maximumSilenceMilliseconds: Int?

    static let maximumSpeechRange = 5...25

    var speechDurationLimit: Int {
        let range = Self.maximumSpeechRange
        return min(max(maximumSpeechSeconds ?? range.upperBound, range.lowerBound), range.upperBound)
    }

    static let maximumSilenceRange = 400...2500
    static let defaultSilenceMilliseconds = 1200

    var silenceDurationLimit: Int {
        let range = Self.maximumSilenceRange
        return min(max(maximumSilenceMilliseconds ?? Self.defaultSilenceMilliseconds, range.lowerBound), range.upperBound)
    }

    static let endOfSpeechThresholdRange = -60 ... -24
    static let defaultEndOfSpeechThresholdRMS = 0.006
    static let defaultEndOfSpeechThresholdDBFS = Int((20 * log10(defaultEndOfSpeechThresholdRMS)).rounded())

    var displayedEndOfSpeechThresholdDBFS: Int {
        let range = Self.endOfSpeechThresholdRange
        return min(max(endOfSpeechThresholdDBFS ?? Self.defaultEndOfSpeechThresholdDBFS,
                       range.lowerBound), range.upperBound)
    }

    var endOfSpeechThresholdRMS: Double {
        guard endOfSpeechThresholdDBFS != nil else { return Self.defaultEndOfSpeechThresholdRMS }
        return pow(10, Double(displayedEndOfSpeechThresholdDBFS) / 20)
    }

    var configuration: [String: Any] {
        var message: [String: Any] = ["type": "config", "wakeWordEnabled": wakeWordEnabled]
        if let wakeSensitivity {
            message["owwThreshold"] = Double(100 - min(max(wakeSensitivity, 1), 99)) / 100
        }
        if let wakeSound { message["wakeSound"] = wakeSound }
        if let micGainDB { message["micGainDb"] = min(max(micGainDB, 0), 42) }
        if let echoCancellation { message["aecEnabled"] = echoCancellation }
        return message
    }

    var volumeLevel: Int? {
        guard let volume else { return nil }
        if volume <= 0 { return 0 }
        // EchoMuse maps 1–100% onto the buttons' 35 two-step increments.
        return 57 + 2 * Int((Double(min(volume, 100) - 1) * 35 / 99).rounded())
    }
}

enum EchoMuseTransport: String, Codable, CaseIterable, Identifiable {
    case tls, plain

    var id: Self { self }
    var title: String { self == .tls ? "TLS" : "Unencrypted LAN" }
    var defaultPort: Int { self == .tls ? 8770 : 8767 }
}

struct EchoMuseConfiguration {
    let port: UInt16
    let link: Link

    enum Link {
        case tls(sec_identity_t, tokens: [String: String])
        case plain(addresses: [String: String])

        var deviceCount: Int {
            switch self {
            case .tls(_, let tokens): return tokens.count
            case .plain(let addresses): return addresses.count
            }
        }
    }
    let satellites: [ESPHomeSatelliteConfiguration]
    var bannedIDs: Set<String> = []
    var ringColors = EchoMuseRingColors()
    var wakeModels: [String: EchoMuseWakeModel] = [:]
    var dotParameters = EchoMuseDotParameters()

    static func devices(from text: String, transport: EchoMuseTransport = .tls) throws -> [String: String] {
        var devices: [String: String] = [:]
        var usedValues = Set<String>()
        for line in text.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !fields.isEmpty else { continue }
            let description = transport == .tls ? "token" : "local IPv4 address"
            let error = EchoMuseFailure("Enter a unique device ID and \(description) for every Echo Dot.")
            guard fields.count == 2, validDeviceID(fields[0]), devices[fields[0]] == nil else {
                throw error
            }
            let value: String
            switch transport {
            case .tls:
                guard (16...512).contains(fields[1].utf8.count),
                      fields[1].utf8.allSatisfy({ (33...126).contains($0) }) else { throw error }
                value = fields[1]
            case .plain:
                guard let address = localIPv4(fields[1]), !fields[1].contains(":") else { throw error }
                value = address
            }
            guard usedValues.insert(value).inserted else { throw error }
            devices[fields[0]] = value
        }
        return devices
    }

    static func validDeviceID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id.utf8.allSatisfy { (33...126).contains($0) }
    }

    static func localIPv4(_ address: String) -> String? {
        guard var bytes = NetworkAddressPolicy.parse(address) else { return nil }
        if bytes.count == 16, bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255 {
            bytes = Array(bytes.suffix(4))
        }
        guard bytes.count == 4, NetworkAddressPolicy().allows(addressBytes: bytes) else { return nil }
        return bytes.map(String.init).joined(separator: ".")
    }

    static func identity(certificatePEM: Data, privateKeyPEM: Data) throws -> sec_identity_t {
        guard let text = String(data: certificatePEM, encoding: .utf8),
              let start = text.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = text.range(of: "-----END CERTIFICATE-----", range: start.upperBound..<text.endIndex),
              let der = Data(base64Encoded: String(text[start.upperBound..<end.lowerBound].filter { !$0.isWhitespace })),
              let certificate = SecCertificateCreateWithData(nil, der as CFData) else {
            throw EchoMuseFailure("Could not read the server certificate. Select server.pem.")
        }
        guard let keyText = String(data: privateKeyPEM, encoding: .utf8) else {
            throw EchoMuseFailure("Could not read the private key. Select server.key.")
        }
        let keyData = (try? P256.Signing.PrivateKey(pemRepresentation: keyText))?.x963Representation
            ?? (try? P384.Signing.PrivateKey(pemRepresentation: keyText))?.x963Representation
            ?? (try? P521.Signing.PrivateKey(pemRepresentation: keyText))?.x963Representation
        let attributes = [
            kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeyClass: kSecAttrKeyClassPrivate,
        ]
        guard let keyData, let key = SecKeyCreateWithData(keyData as CFData, attributes as CFDictionary, nil) else {
            throw EchoMuseFailure("Could not read the EchoMuse EC private key. Select the unencrypted server.key.")
        }
        guard let identity = SecIdentityCreate(nil, certificate, key),
              let transportIdentity = sec_identity_create(identity) else {
            throw EchoMuseFailure("The server certificate and private key do not match.")
        }
        return transportIdentity
    }

    static func identity(from data: Data, password: String) throws -> sec_identity_t {
        var items: CFArray?
        let options = [kSecImportExportPassphrase as String: password,
                       kSecImportToMemoryOnly as String: true] as [String: Any]
        guard SecPKCS12Import(data as CFData, options as CFDictionary, &items) == errSecSuccess,
              let imported = items as? [[String: Any]],
              let value = imported.first?[kSecImportItemIdentity as String],
              CFGetTypeID(value as CFTypeRef) == SecIdentityGetTypeID(),
              let identity = sec_identity_create(value as! SecIdentity) else {
            throw EchoMuseFailure("Could not open the EchoMuse PKCS#12 identity. Check the file and password.")
        }
        return identity
    }
}

struct EchoMuseCredentials: Codable {
    var approvedDevices = ""
    var plainDevices: String?
    var transport: EchoMuseTransport?
    var bannedDeviceIDs: [String]?

    var bannedIDs: Set<String> { Set(bannedDeviceIDs ?? []) }

    var selectedTransport: EchoMuseTransport { transport ?? .tls }

    func devices(for mode: EchoMuseTransport) throws -> [String: String] {
        try EchoMuseConfiguration.devices(from: mode == .tls ? approvedDevices : (plainDevices ?? ""), transport: mode)
    }

    mutating func setDevices(_ devices: [String: String], for mode: EchoMuseTransport) {
        let encoded = devices.keys.sorted().compactMap { id in devices[id].map { "\(id) \($0)" } }.joined(separator: "\n")
        if mode == .tls { approvedDevices = encoded }
        else { plainDevices = encoded }
    }

    var serverCertificatePEM: Data?
    var serverPrivateKeyPEM: Data?
    var identityData: Data?
    var identityPassword = ""
    var espHomeSeed: Data?
    var satellitePorts: [String: Int]?

    var hasPEMSelection: Bool { serverCertificatePEM != nil || serverPrivateKeyPEM != nil }

    func tlsIdentity() throws -> sec_identity_t {
        if hasPEMSelection {
            guard let serverCertificatePEM, let serverPrivateKeyPEM else {
                throw EchoMuseFailure("Import both server.pem and server.key.")
            }
            return try EchoMuseConfiguration.identity(certificatePEM: serverCertificatePEM, privateKeyPEM: serverPrivateKeyPEM)
        }
        if let identityData {
            return try EchoMuseConfiguration.identity(from: identityData, password: identityPassword)
        }
        throw EchoMuseFailure("Import server.pem and server.key, or choose Unencrypted LAN.")
    }

    mutating func prepareSatellites(devices: [String: String], excluding reserved: Set<Int>) throws {
        var ports = satellitePorts ?? [:]
        var unavailable = reserved.union(ports.values)
        for id in devices.keys.sorted() where ports[id] == nil {
            guard let port = (16001...65535).first(where: { !unavailable.contains($0) }) else {
                throw EchoMuseFailure("No ESPHome ports are available.")
            }
            unavailable.insert(port)
            ports[id] = port
        }
        satellitePorts = ports
        if espHomeSeed == nil {
            espHomeSeed = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        }
    }

    func satellites(devices: [String: String], excluding reserved: Set<Int>) throws -> [ESPHomeSatelliteConfiguration] {
        if devices.isEmpty { return [] }
        guard let espHomeSeed, espHomeSeed.count == 32 else {
            throw EchoMuseFailure("The ESPHome encryption keys are unavailable.")
        }
        var unavailable = reserved
        return try devices.keys.sorted().map { id in
            guard let port = satellitePorts?[id], (1024...65535).contains(port),
                  unavailable.insert(port).inserted else {
                throw EchoMuseFailure("Assign each Echo Dot a unique ESPHome port that differs from the Wyoming and EchoMuse ports.")
            }
            return ESPHomeSatelliteConfiguration(deviceID: id, port: UInt16(port), seed: espHomeSeed)
        }
    }


    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Bundle.main.bundleIdentifier ?? "WyomingServer",
         kSecAttrAccount as String: "EchoMuse Controller"]
    }

    static func load() throws -> Self {
        var query = Self.query
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return Self() }
        guard status == errSecSuccess, let data = found as? Data else {
            throw EchoMuseFailure("Could not read EchoMuse credentials from Keychain (\(status)).")
        }
        return try JSONDecoder().decode(Self.self, from: data)
    }

    func save() throws {
        let data = try JSONEncoder().encode(self)
        let attributes = [kSecValueData as String: data]
        var status = SecItemUpdate(Self.query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(Self.query.merging(attributes) { _, new in new } as CFDictionary, nil)
        }
        guard status == errSecSuccess else {
            throw EchoMuseFailure("Could not save EchoMuse credentials to Keychain (\(status)).")
        }
    }
}


struct ESPHomeSatelliteConfiguration {
    let deviceID: String
    let port: UInt16
    let key: SymmetricKey
    let nodeName: String
    let mac: String
    let displayName: String

    init(deviceID: String, port: UInt16, seed: Data) {
        self.deviceID = deviceID
        self.port = port
        let id = Data(deviceID.utf8)
        key = SymmetricKey(data: HMAC<SHA256>.authenticationCode(
            for: Data("WyomingServer ESPHome PSK v1:".utf8) + id, using: SymmetricKey(data: seed)))
        let address = [UInt8(0x02)] + Array(SHA256.hash(data: id).prefix(5))
        mac = address.map { String(format: "%02x", $0) }.joined(separator: ":")
        nodeName = "echomuse-" + mac.replacingOccurrences(of: ":", with: "")
        displayName = "Echo Dot " + deviceID
    }

    var encryptionKey: String { key.withUnsafeBytes { Data($0).base64EncodedString() } }
}
