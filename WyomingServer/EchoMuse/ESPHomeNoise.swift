import CryptoKit
import Foundation

/// ESPHome's Noise_NNpsk0_25519_ChaChaPoly_SHA256 responder.
/// CryptoKit supplies the cipher, hash, MAC, and key agreement primitives.
struct ESPHomeNoise {
    private var chainingKey: Data
    private var hash: Data
    private var cipher: Cipher?

    init(clientHello: Data, psk: SymmetricKey) {
        let protocolName = Data("Noise_NNpsk0_25519_ChaChaPoly_SHA256".utf8)
        hash = Data(SHA256.hash(data: protocolName))
        chainingKey = hash
        var prologue = Data("NoiseAPIInit".utf8)
        prologue.append(contentsOf: Self.bigEndian(UInt16(clientHello.count)))
        prologue.append(clientHello)
        mixHash(prologue)
        let outputs = Self.derive(chainingKey, input: psk.withUnsafeBytes { Data($0) }, count: 3)
        chainingKey = outputs[0]
        mixHash(outputs[1])
        cipher = Cipher(key: SymmetricKey(data: outputs[2]))
    }

    mutating func respond(to message: Data) throws -> (reply: Data, receive: Cipher, send: Cipher) {
        guard message.count == 48 else { throw EchoMuseFailure("Invalid ESPHome Noise handshake.") }
        let remote = Data(message.prefix(32))
        mixHash(remote)
        mixKey(remote)
        guard try cipher?.open(Data(message.dropFirst(32)), authenticating: hash) == Data() else {
            throw EchoMuseFailure("Invalid ESPHome Noise handshake payload.")
        }
        mixHash(Data(message.dropFirst(32)))

        let ephemeral = Curve25519.KeyAgreement.PrivateKey()
        let publicKey = ephemeral.publicKey.rawRepresentation
        mixHash(publicKey)
        mixKey(publicKey)
        let shared = try ephemeral.sharedSecretFromKeyAgreement(with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: remote))
        mixKey(shared.withUnsafeBytes { Data($0) })
        guard let encrypted = try cipher?.seal(Data(), authenticating: hash) else {
            throw EchoMuseFailure("Could not encrypt the ESPHome handshake.")
        }
        let keys = Self.derive(chainingKey, input: Data(), count: 2)
        return (publicKey + encrypted, Cipher(key: SymmetricKey(data: keys[0])), Cipher(key: SymmetricKey(data: keys[1])))
    }

    private mutating func mixHash(_ data: Data) {
        hash = Data(SHA256.hash(data: hash + data))
    }

    private mutating func mixKey(_ data: Data) {
        let outputs = Self.derive(chainingKey, input: data, count: 2)
        chainingKey = outputs[0]
        cipher = Cipher(key: SymmetricKey(data: outputs[1]))
    }

    private static func derive(_ key: Data, input: Data, count: Int) -> [Data] {
        let extracted = SymmetricKey(data: HMAC<SHA256>.authenticationCode(for: input, using: SymmetricKey(data: key)))
        var previous = Data()
        var result: [Data] = []
        for counter in 1...count {
            previous = Data(HMAC<SHA256>.authenticationCode(for: previous + Data([UInt8(counter)]), using: extracted))
            result.append(previous)
        }
        return result
    }

    static func bigEndian(_ value: UInt16) -> [UInt8] {
        [UInt8(value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    struct Cipher {
        private let key: SymmetricKey
        private var sequence: UInt64 = 0

        init(key: SymmetricKey) { self.key = key }

        private mutating func nextNonce() throws -> ChaChaPoly.Nonce {
            guard sequence != UInt64.max else { throw EchoMuseFailure("ESPHome Noise nonce exhausted.") }
            var nonce = Data(count: 4)
            withUnsafeBytes(of: sequence.littleEndian) { nonce.append(contentsOf: $0) }
            sequence += 1
            return try ChaChaPoly.Nonce(data: nonce)
        }

        mutating func seal(_ data: Data, authenticating aad: Data = Data()) throws -> Data {
            let nonce = try nextNonce()
            let sealed = try ChaChaPoly.seal(data, using: key, nonce: nonce, authenticating: aad)
            return sealed.ciphertext + sealed.tag
        }

        mutating func open(_ data: Data, authenticating aad: Data = Data()) throws -> Data {
            guard data.count >= 16 else { throw EchoMuseFailure("Truncated ESPHome Noise frame.") }
            let nonce = try nextNonce()
            let sealed = try ChaChaPoly.SealedBox(nonce: nonce, ciphertext: data.dropLast(16), tag: data.suffix(16))
            return try ChaChaPoly.open(sealed, using: key, authenticating: aad)
        }
    }
}
