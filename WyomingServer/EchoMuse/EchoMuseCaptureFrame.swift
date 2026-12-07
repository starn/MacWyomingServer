import Foundation

/// Device-to-controller audio frames on the /data connection.
enum EchoMuseCaptureFrame: Equatable {
    case wake(session: UInt32, pcm: Data)
    case bounded(Data)
    case speechEnded
    case noSpeech

    init?(_ bytes: Data) {
        switch bytes.first {
        case 0x07:
            guard bytes.count > 7, bytes.count <= 5127, (bytes.count - 7).isMultiple(of: 2) else { return nil }
            let session = bytes.dropFirst().prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard session != 0 else { return nil }
            self = .wake(session: session, pcm: Data(bytes.dropFirst(7)))
        case 0x01:
            guard bytes.count > 1, bytes.count <= 5121, (bytes.count - 1).isMultiple(of: 2) else { return nil }
            self = .bounded(Data(bytes.dropFirst()))
        case 0x04 where bytes.count == 1: self = .speechEnded
        case 0x05 where bytes.count == 1: self = .noSpeech
        default: return nil
        }
    }
}
