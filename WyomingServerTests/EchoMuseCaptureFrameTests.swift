import Foundation
import Testing
@testable import WyomingServer

struct EchoMuseCaptureFrameTests {
    @Test func distinguishesBoundedCaptureFromWakeSessionsAndPlaybackOpcodes() {
        let pcm = Data([0x12, 0x34])
        #expect(EchoMuseCaptureFrame(Data([0x01, 0x12, 0x34])) == .bounded(pcm))
        #expect(EchoMuseCaptureFrame(Data([0x07, 0, 0, 0, 42, 0, 1, 0x12, 0x34])) == .wake(session: 42, pcm: pcm))
        #expect(EchoMuseCaptureFrame(Data([0x04])) == .speechEnded)
        #expect(EchoMuseCaptureFrame(Data([0x05])) == .noSpeech)
        #expect(EchoMuseCaptureFrame(Data([0x04, 0, 0])) == nil)
        #expect(EchoMuseCaptureFrame(Data([0x01, 0])) == nil)
        #expect(EchoMuseCaptureFrame(Data([0x02, 0, 0])) == nil)
        #expect(EchoMuseCaptureFrame(Data([0x07, 0, 0, 0, 0, 0, 1, 0x12, 0x34])) == nil)
    }
}
