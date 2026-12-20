import AVFoundation
import Foundation
import Network
import Testing
import WyomingKit
@testable import WyomingServer

struct ESPHomeMediaPlayerTests {
    @Test func decodesNativeFixed32KeyAndFloatVolume() throws {
        // ESPHome MediaPlayerCommandRequest: fixed32 key, has_volume, float volume.
        let wire = Data([0x0d, 0x4c, 0x50, 0x4d, 0x57, 0x20, 1, 0x2d, 0, 0, 0, 0x3f])
        let command = try ESPHomeMediaPlayer.Command(ESPHomeProtobuf(decoding: wire))
        #expect(command.volume == 0.5)
        #expect(command.operation == nil)
        #expect(command.url == nil)
    }

    @Test func acceptsZeroVolumeOmittedByProto3AndAdvertisesUsableFeatures() throws {
        let wire = Data([0x0d, 0x4c, 0x50, 0x4d, 0x57, 0x20, 1])
        #expect(try ESPHomeMediaPlayer.Command(ESPHomeProtobuf(decoding: wire)).volume == 0)
        let info = try ESPHomeProtobuf(decoding: ESPHomeMediaPlayer.info().encoded)
        #expect(info.uint32(2) == ESPHomeMediaPlayer.key)
        #expect(info.number(11) & (1 << 9) != 0) // Home Assistant requires PLAY_MEDIA.
        let format = try ESPHomeProtobuf(decoding: #require(info.bytes(9)))
        #expect(format.bytes(1) == Data("wav".utf8))
        #expect(format.number(2) == 48000)
        #expect(format.number(3) == 1)
        #expect(format.number(5) == 2)
        #expect(info.number(11) & 1 == 0) // Pause is not implemented.
        #expect(info.number(11) & (1 << 14) == 0) // Nor resume.
    }

    @Test func rejectsInvalidVolumesAndTruncatedFixed32() throws {
        for volume in [Float.nan, .infinity, -0.1, 1.1] {
            var p = ESPHomeProtobuf()
            p.fixed32(1, ESPHomeMediaPlayer.key)
            p.number(4, 1)
            p.fixed32(5, volume.bitPattern)
            #expect(throws: (any Error).self) { try ESPHomeMediaPlayer.Command(ESPHomeProtobuf(decoding: p.encoded)) }
        }
        #expect(throws: (any Error).self) { try ESPHomeProtobuf(decoding: Data([0x0d, 1, 2, 3])) }
    }

    @Test func acceptsMediaURLsButRejectsOtherSchemesAndCredentials() throws {
        for (text, accepted) in [("http://192.168.1.115:8123/local/test.wav", true),
                                 ("https://example.com/song.mp3?token=abc", true),
                                 ("file:///etc/passwd", false), ("ftp://example.com/test", false),
                                 ("https://user:password@example.com/song", false)] {
            var p = ESPHomeProtobuf()
            p.fixed32(1, ESPHomeMediaPlayer.key)
            p.number(6, 1)
            p.string(7, text)
            let decoded = try ESPHomeProtobuf(decoding: p.encoded)
            if accepted { #expect(try ESPHomeMediaPlayer.Command(decoded).url?.absoluteString == text) }
            else { #expect(throws: (any Error).self) { try ESPHomeMediaPlayer.Command(decoded) } }
        }
    }

    @Test @MainActor func speakerVolumeAndMuteFeedbackRemainConsistent() throws {
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        let socket = EchoMuseSocket(connection: connection, address: "127.0.0.1", identifyPeer: { _ in nil })
        var levels: [Int] = []
        let player = EchoMuseMediaPlayback(playback: EchoMusePlayback(socket: socket), setVolume: { levels.append($0) },
                                          changed: { _ in }, log: { _, _ in })
        player.receivedVolume(100)
        func command(_ operation: UInt64) throws {
            var p = ESPHomeProtobuf()
            p.fixed32(1, ESPHomeMediaPlayer.key)
            p.number(2, 1)
            p.number(3, operation)
            player.command(try ESPHomeMediaPlayer.Command(ESPHomeProtobuf(decoding: p.encoded)), canPlay: true)
        }
        try command(3)
        player.receivedVolume(0) // Echo acknowledgement must not erase the restore volume.
        #expect(player.status.muted)
        try command(4)
        #expect(levels == [0, 100])
        #expect(!player.status.muted)
        player.receivedVolume(63) // Physical volume buttons update HA too.
        #expect(abs(player.status.volume - Float(63) / 127) < 0.001)
        socket.close()
    }

    @Test @MainActor func defersVoiceRequestedMusicAndStopCancelsThePendingRequest() async throws {
        let connection = NWConnection(host: "127.0.0.1", port: 9, using: .tcp)
        let socket = EchoMuseSocket(connection: connection, address: "127.0.0.1", identifyPeer: { _ in nil })
        let player = EchoMuseMediaPlayback(playback: EchoMusePlayback(socket: socket), setVolume: { _ in },
                                          changed: { _ in }, log: { _, _ in })
        var p = ESPHomeProtobuf()
        p.fixed32(1, ESPHomeMediaPlayer.key)
        p.number(6, 1)
        p.string(7, "http://127.0.0.1:9/test.wav")
        let command = try ESPHomeMediaPlayer.Command(ESPHomeProtobuf(decoding: p.encoded))
        player.command(command, canPlay: false)
        #expect(!player.active) // The voice reply still owns the speaker.
        player.stop()
        player.resumePending()
        #expect(!player.active) // Stop must clear requests that have not started yet.
        player.command(command, canPlay: false)
        player.resumePending()
        #expect(player.active)
        player.stop() // Cancel before the main-actor task begins any HTTP request.
        await player.waitUntilStopped()
        #expect(!player.active)
        #expect(player.status.state == .idle)
        socket.close()
    }

}
