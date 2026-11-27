import Foundation

/// Erreurs de décodage du flux Wyoming. Toute erreur rend la connexion inutilisable :
/// le serveur envoie un événement `error` puis ferme la session.
public enum WyomingProtocolError: Error, Equatable, Sendable, CustomStringConvertible {
    case headerTooLong(limit: Int)
    case invalidHeaderJSON
    case headerNotObject
    case missingType
    case invalidLength(field: String)
    case dataTooLarge(length: Int, limit: Int)
    case payloadTooLarge(length: Int, limit: Int)
    case invalidDataJSON

    public var description: String {
        switch self {
        case .headerTooLong(let limit): return "Header longer than \(limit) bytes"
        case .invalidHeaderJSON: return "Invalid JSON header"
        case .headerNotObject: return "Header is not a JSON object"
        case .missingType: return "Missing \"type\" field"
        case .invalidLength(let field): return "Invalid length for \"\(field)\""
        case .dataTooLarge(let length, let limit): return "data_length \(length) exceeds \(limit)"
        case .payloadTooLarge(let length, let limit): return "payload_length \(length) exceeds \(limit)"
        case .invalidDataJSON: return "Invalid JSON data block"
        }
    }
}

/// Limites de taille appliquées au décodage pour se protéger des longueurs abusives.
public struct WyomingLimits: Sendable, Equatable {
    public var maxHeaderBytes: Int
    public var maxDataBytes: Int
    public var maxPayloadBytes: Int

    public init(maxHeaderBytes: Int = 64 * 1024, maxDataBytes: Int = 1 << 20, maxPayloadBytes: Int = 4 << 20) {
        self.maxHeaderBytes = maxHeaderBytes
        self.maxDataBytes = maxDataBytes
        self.maxPayloadBytes = maxPayloadBytes
    }
}

/// Décodeur incrémental : accepte des fragments TCP arbitraires (coupés au milieu
/// d'un en-tête, des données ou de la charge utile, ou plusieurs événements regroupés)
/// et restitue les événements complets dans l'ordre.
public struct WyomingDecoder: Sendable {
    private enum State: Sendable {
        case header
        case body(type: String, inlineData: [String: JSONValue], dataLength: Int, payloadLength: Int)
    }

    public let limits: WyomingLimits
    private var buffer: [UInt8] = []
    private var readIndex = 0
    private var state: State = .header
    private var failed: WyomingProtocolError?

    public init(limits: WyomingLimits = WyomingLimits()) {
        self.limits = limits
    }

    /// Octets reçus mais pas encore consommés par un événement complet.
    public var bufferedByteCount: Int { buffer.count - readIndex }

    /// Ajoute des octets reçus et retourne les événements désormais complets.
    public mutating func append(_ bytes: Data) throws -> [WyomingEvent] {
        if let failed { throw failed }
        buffer.append(contentsOf: bytes)
        var events: [WyomingEvent] = []
        do {
            while let event = try nextEvent() {
                events.append(event)
            }
        } catch let error as WyomingProtocolError {
            failed = error
            throw error
        }
        compactIfNeeded()
        return events
    }

    private mutating func nextEvent() throws -> WyomingEvent? {
        while true {
            switch state {
            case .header:
                guard let newline = indexOfNewline() else {
                    if bufferedByteCount > limits.maxHeaderBytes {
                        throw WyomingProtocolError.headerTooLong(limit: limits.maxHeaderBytes)
                    }
                    return nil
                }
                let lineLength = newline - readIndex
                if lineLength > limits.maxHeaderBytes {
                    throw WyomingProtocolError.headerTooLong(limit: limits.maxHeaderBytes)
                }
                var line = Array(buffer[readIndex..<newline])
                readIndex = newline + 1
                if line.last == 0x0D { line.removeLast() }  // tolère CRLF
                if line.allSatisfy({ $0 == 0x20 || $0 == 0x09 }) { continue }  // ligne vide ignorée
                state = try parseHeader(line)
            case .body(let type, let inlineData, let dataLength, let payloadLength):
                guard bufferedByteCount >= dataLength + payloadLength else { return nil }
                var data = inlineData
                if dataLength > 0 {
                    let dataBytes = Data(buffer[readIndex..<(readIndex + dataLength)])
                    readIndex += dataLength
                    guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: dataBytes),
                        let object = decoded.objectValue
                    else { throw WyomingProtocolError.invalidDataJSON }
                    // Même sémantique que Python : les données séparées complètent/écrasent l'en-tête.
                    for (key, value) in object { data[key] = value }
                }
                var payload: Data?
                if payloadLength > 0 {
                    payload = Data(buffer[readIndex..<(readIndex + payloadLength)])
                    readIndex += payloadLength
                }
                state = .header
                return WyomingEvent(type: type, data: data, payload: payload)
            }
        }
    }

    private func indexOfNewline() -> Int? {
        var i = readIndex
        while i < buffer.count {
            if buffer[i] == 0x0A { return i }
            i += 1
        }
        return nil
    }

    private func parseHeader(_ line: [UInt8]) throws -> State {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: Data(line)) else {
            throw WyomingProtocolError.invalidHeaderJSON
        }
        guard let header = value.objectValue else { throw WyomingProtocolError.headerNotObject }
        guard let type = header["type"]?.stringValue, !type.isEmpty else {
            throw WyomingProtocolError.missingType
        }
        var inlineData: [String: JSONValue] = [:]
        if let inline = header["data"], !inline.isNull {
            guard let object = inline.objectValue else { throw WyomingProtocolError.invalidDataJSON }
            inlineData = object
        }
        let dataLength = try length(header["data_length"], field: "data_length")
        let payloadLength = try length(header["payload_length"], field: "payload_length")
        if dataLength > limits.maxDataBytes {
            throw WyomingProtocolError.dataTooLarge(length: dataLength, limit: limits.maxDataBytes)
        }
        if payloadLength > limits.maxPayloadBytes {
            throw WyomingProtocolError.payloadTooLarge(length: payloadLength, limit: limits.maxPayloadBytes)
        }
        return .body(type: type, inlineData: inlineData, dataLength: dataLength, payloadLength: payloadLength)
    }

    private func length(_ value: JSONValue?, field: String) throws -> Int {
        guard let value, !value.isNull else { return 0 }
        guard let n = value.intValue, n >= 0 else { throw WyomingProtocolError.invalidLength(field: field) }
        return n
    }

    private mutating func compactIfNeeded() {
        if readIndex == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            readIndex = 0
        } else if readIndex > 64 * 1024 && readIndex > buffer.count / 2 {
            buffer.removeFirst(readIndex)
            readIndex = 0
        }
    }
}

/// Sérialisation d'un événement, identique à `async_write_event` de la bibliothèque Python.
public enum WyomingEncoder {
    /// Version de la bibliothèque de référence dont le format est suivi.
    public static let protocolVersion = "1.11.0"

    public static func encode(_ event: WyomingEvent) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]

        var header: [String: JSONValue] = [
            "type": .string(event.type),
            "version": .string(protocolVersion),
        ]
        var dataBytes: Data?
        if !event.data.isEmpty {
            let bytes = try encoder.encode(JSONValue.object(event.data))
            header["data_length"] = .int(bytes.count)
            dataBytes = bytes
        }
        if let payload = event.payload, !payload.isEmpty {
            header["payload_length"] = .int(payload.count)
        }
        var out = try encoder.encode(JSONValue.object(header))
        out.append(0x0A)
        if let dataBytes { out.append(dataBytes) }
        if let payload = event.payload, !payload.isEmpty { out.append(payload) }
        return out
    }
}
