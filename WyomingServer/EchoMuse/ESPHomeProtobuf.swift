import Foundation

/// The unsigned and length-delimited fields used by the ESPHome voice API.
struct ESPHomeProtobuf {
    private(set) var encoded = Data()
    private var numbers: [Int: UInt64] = [:]
    private var blobs: [Int: Data] = [:]

    init() {}

    init(decoding data: Data) throws {
        var position = data.startIndex
        while position < data.endIndex {
            let tag = try Self.readVarint(data, position: &position)
            guard tag >= 8, tag <= UInt32.max else { throw EchoMuseFailure("Invalid ESPHome protobuf field.") }
            let field = Int(tag >> 3)
            switch tag & 7 {
            case 0:
                numbers[field] = try Self.readVarint(data, position: &position)
            case 1: position += 8
            case 2:
                let bytes = try Self.readVarint(data, position: &position)
                guard bytes <= data.endIndex - position else { throw EchoMuseFailure("Truncated ESPHome protobuf field.") }
                let end = position + Int(bytes)
                blobs[field] = Data(data[position..<end])
                position = end
            case 5: position += 4
            default: throw EchoMuseFailure("Unsupported ESPHome protobuf wire type.")
            }
            guard position <= data.endIndex else { throw EchoMuseFailure("Truncated ESPHome protobuf field.") }
        }
    }

    func number(_ field: Int) -> UInt64 { numbers[field, default: 0] }
    func bytes(_ field: Int) -> Data? { blobs[field] }

    mutating func number(_ field: Int, _ value: UInt64) {
        guard value != 0 else { return }
        appendVarint(UInt64(field << 3))
        appendVarint(value)
    }

    mutating func string(_ field: Int, _ value: String) { bytes(field, Data(value.utf8)) }

    mutating func bytes(_ field: Int, _ value: Data) {
        guard !value.isEmpty else { return }
        appendVarint(UInt64((field << 3) | 2))
        appendVarint(UInt64(value.count))
        encoded.append(value)
    }

    private mutating func appendVarint(_ value: UInt64) {
        var remaining = value
        while remaining >= 128 {
            encoded.append(UInt8(truncatingIfNeeded: remaining) | 0x80)
            remaining >>= 7
        }
        encoded.append(UInt8(remaining))
    }

    private static func readVarint(_ data: Data, position: inout Int) throws -> UInt64 {
        var value: UInt64 = 0
        for shift in stride(from: 0, through: 63, by: 7) {
            guard position < data.endIndex else { break }
            let byte = data[position]
            position += 1
            if shift == 63 && byte > 1 { break }
            value |= UInt64(byte & 0x7f) << shift
            if byte & 0x80 == 0 { return value }
        }
        throw EchoMuseFailure("Invalid ESPHome protobuf varint.")
    }
}
