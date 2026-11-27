import Foundation
import XCTest
@testable import WyomingKit

final class CodecTests: XCTestCase {
    func testDecodeHeaderOnlyEvent() throws {
        var decoder = WyomingDecoder()
        let events = try decoder.append(Data("{\"type\": \"describe\"}\n".utf8))
        XCTAssertEqual(events, [WyomingEvent(type: "describe")])
    }

    func testDecodeInlineDataLegacyFormat() throws {
        var decoder = WyomingDecoder()
        let line = "{\"type\":\"transcribe\",\"data\":{\"language\":\"fr\"}}\n"
        let events = try decoder.append(Data(line.utf8))
        XCTAssertEqual(events.first?.data["language"], "fr")
    }

    func testDecodeSeparateDataAndPayloadMergesLikePython() throws {
        // En-tête avec data inline + data_length : le bloc séparé complète et écrase.
        let data = Data("{\"rate\":16000,\"width\":2,\"channels\":1,\"timestamp\":null}".utf8)
        let payload = Data([1, 2, 3, 4])
        var bytes = Data(
            "{\"type\":\"audio-chunk\",\"data\":{\"rate\":8000,\"extra\":true},\"data_length\":\(data.count),\"payload_length\":4,\"version\":\"1.11.0\"}\n".utf8)
        bytes.append(data)
        bytes.append(payload)
        var decoder = WyomingDecoder()
        let events = try decoder.append(bytes)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events[0].data["rate"], 16000)
        XCTAssertEqual(events[0].data["extra"], true)
        XCTAssertEqual(events[0].payload, payload)
        XCTAssertEqual(AudioFormat(data: events[0].data), AudioFormat(rate: 16000, width: 2, channels: 1))
    }

    func testRoundTrip() throws {
        let original: [WyomingEvent] = [
            WyomingEvent(type: "describe"),
            .audioStart(AudioFormat(rate: 16000, width: 2, channels: 1)),
            .audioChunk(AudioFormat(rate: 16000, width: 2, channels: 1), audio: Data(repeating: 7, count: 3200)),
            .audioStop(),
            .transcript("Bonjour « été » / test\nligne", language: "fr-FR"),
        ]
        var decoder = WyomingDecoder()
        XCTAssertEqual(try decoder.append(encode(original)), original)
        XCTAssertEqual(decoder.bufferedByteCount, 0)
    }

    func testEncoderMatchesReferenceLayout() throws {
        let event = WyomingEvent.audioChunk(AudioFormat(rate: 16000, width: 2, channels: 1), audio: Data([9, 9]))
        let bytes = try WyomingEncoder.encode(event)
        let newline = try XCTUnwrap(bytes.firstIndex(of: 0x0A))
        let header = try JSONDecoder().decode(JSONValue.self, from: bytes[..<newline])
        XCTAssertEqual(header["type"], "audio-chunk")
        XCTAssertEqual(header["version"], .string(WyomingEncoder.protocolVersion))
        XCTAssertEqual(header["payload_length"], 2)
        XCTAssertNil(header["data"], "Comme Python, data part dans un bloc séparé")
        let dataLength = try XCTUnwrap(header["data_length"]?.intValue)
        XCTAssertEqual(bytes.count, newline + 1 + dataLength + 2)
        XCTAssertEqual(bytes.suffix(2), Data([9, 9]))
    }

    func testEventWithoutDataHasNoDataLength() throws {
        let bytes = try WyomingEncoder.encode(WyomingEvent(type: "describe"))
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "{\"type\":\"describe\",\"version\":\"\(WyomingEncoder.protocolVersion)\"}\n")
    }

    func testFragmentedByteByByte() throws {
        let original: [WyomingEvent] = [
            WyomingEvent(type: "transcribe", data: ["language": "fr-FR"]),
            .audioStart(AudioFormat(rate: 16000, width: 2, channels: 1)),
            .audioChunk(AudioFormat(rate: 16000, width: 2, channels: 1), audio: Data((0..<200).map { UInt8($0) })),
            .audioStop(),
        ]
        let stream = encode(original)
        var decoder = WyomingDecoder()
        var decoded: [WyomingEvent] = []
        for byte in stream {
            decoded.append(contentsOf: try decoder.append(Data([byte])))
        }
        XCTAssertEqual(decoded, original)
    }

    func testRandomFragmentationAndCoalescing() throws {
        var original: [WyomingEvent] = []
        for i in 0..<50 {
            original.append(.audioChunk(AudioFormat(rate: 16000, width: 2, channels: 1), audio: Data(repeating: UInt8(i), count: i * 37 + 1)))
        }
        let stream = encode(original)
        var generator = SplitMix64(seed: 42)
        for _ in 0..<20 {
            var decoder = WyomingDecoder()
            var decoded: [WyomingEvent] = []
            var offset = 0
            while offset < stream.count {
                let size = Int(generator.next() % 4000) + 1
                let end = min(stream.count, offset + size)
                decoded.append(contentsOf: try decoder.append(stream.subdata(in: offset..<end)))
                offset = end
            }
            XCTAssertEqual(decoded, original)
        }
    }

    func testIgnoresBlankLinesAndCRLF() throws {
        var decoder = WyomingDecoder()
        let events = try decoder.append(Data("\n  \r\n{\"type\":\"describe\"}\r\n".utf8))
        XCTAssertEqual(events.map(\.type), ["describe"])
    }

    func testInvalidJSONHeader() {
        var decoder = WyomingDecoder()
        XCTAssertThrowsError(try decoder.append(Data("{type: describe}\n".utf8))) { error in
            XCTAssertEqual(error as? WyomingProtocolError, .invalidHeaderJSON)
        }
        // Le décodeur reste en échec : la connexion doit être fermée.
        XCTAssertThrowsError(try decoder.append(Data("{\"type\":\"describe\"}\n".utf8)))
    }

    func testMissingType() {
        var decoder = WyomingDecoder()
        XCTAssertThrowsError(try decoder.append(Data("{\"data\":{}}\n".utf8))) { error in
            XCTAssertEqual(error as? WyomingProtocolError, .missingType)
        }
    }

    func testNegativeAndNonIntegerLengths() {
        for header in [
            "{\"type\":\"x\",\"payload_length\":-1}\n",
            "{\"type\":\"x\",\"data_length\":\"12\"}\n",
            "{\"type\":\"x\",\"payload_length\":1.5}\n",
        ] {
            var decoder = WyomingDecoder()
            XCTAssertThrowsError(try decoder.append(Data(header.utf8)), header) { error in
                guard case .invalidLength = error as? WyomingProtocolError else {
                    return XCTFail("\(header) → \(error)")
                }
            }
        }
    }

    func testOversizedLengthsRejectedBeforeBuffering() {
        let limits = WyomingLimits(maxHeaderBytes: 1024, maxDataBytes: 100, maxPayloadBytes: 1000)
        var decoder = WyomingDecoder(limits: limits)
        XCTAssertThrowsError(try decoder.append(Data("{\"type\":\"x\",\"payload_length\":1001}\n".utf8))) { error in
            XCTAssertEqual(error as? WyomingProtocolError, .payloadTooLarge(length: 1001, limit: 1000))
        }
        var decoder2 = WyomingDecoder(limits: limits)
        XCTAssertThrowsError(try decoder2.append(Data("{\"type\":\"x\",\"data_length\":101}\n".utf8))) { error in
            XCTAssertEqual(error as? WyomingProtocolError, .dataTooLarge(length: 101, limit: 100))
        }
    }

    func testHeaderTooLongWithoutNewline() {
        var decoder = WyomingDecoder(limits: WyomingLimits(maxHeaderBytes: 64))
        XCTAssertThrowsError(try decoder.append(Data(repeating: 0x61, count: 65))) { error in
            XCTAssertEqual(error as? WyomingProtocolError, .headerTooLong(limit: 64))
        }
    }

    func testInvalidDataBlock() {
        var bytes = Data("{\"type\":\"x\",\"data_length\":3}\n".utf8)
        bytes.append(Data("[1]".utf8))
        var decoder = WyomingDecoder()
        XCTAssertThrowsError(try decoder.append(bytes)) { error in
            XCTAssertEqual(error as? WyomingProtocolError, .invalidDataJSON)
        }
    }

    func testIncompleteEventWaitsForMoreBytes() throws {
        var decoder = WyomingDecoder()
        let full = try WyomingEncoder.encode(.audioChunk(AudioFormat(rate: 16000, width: 2, channels: 1), audio: Data(repeating: 1, count: 10)))
        XCTAssertEqual(try decoder.append(full.prefix(full.count - 1)), [])
        XCTAssertEqual(try decoder.append(full.suffix(1)).count, 1)
    }
}

/// Générateur pseudo-aléatoire déterministe pour des tests reproductibles.
struct SplitMix64 {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
