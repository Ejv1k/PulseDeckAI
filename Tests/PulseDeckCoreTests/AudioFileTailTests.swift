import AVFoundation
import XCTest
@testable import PulseDeckCore

final class AudioFileTailTests: XCTestCase {
    /// Mimics an MP3 whose header length is one packet longer than the audio it decodes.
    private final class OverstatedFile: AVAudioFile {
        nonisolated(unsafe) static var extra: AVAudioFramePosition = 1_152
        override var length: AVAudioFramePosition { super.length + Self.extra }
    }

    func testShortUndecodableTailEndsTheReadInsteadOfFailing() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tail-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 20_000))
            buffer.frameLength = 20_000
            try writer.write(from: buffer)
        }
        let file = try OverstatedFile(forReading: url)
        XCTAssertEqual(file.length, 21_152, "The header overstates the length")
        let chunk = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192))
        var read: Int64 = 0
        while file.framePosition < file.length {
            let want = AVAudioFrameCount(min(8_192, file.length - file.framePosition))
            guard try file.readChunk(into: chunk, frameCount: want) else { break }
            read += Int64(chunk.frameLength)
        }
        XCTAssertEqual(read, 20_000, "Every decodable frame is read, the phantom tail is skipped")
    }

    func testAMissingStretchLongerThanATailIsNotHidden() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("gap-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url); OverstatedFile.extra = 1_152 }
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        try autoreleasepool {
            let writer = try AVAudioFile(forWriting: url, settings: format.settings)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 20_000))
            buffer.frameLength = 20_000
            try writer.write(from: buffer)
        }
        OverstatedFile.extra = 50_000
        let file = try OverstatedFile(forReading: url)
        let chunk = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8_192))
        var sawMissingAudio = false
        while file.framePosition < file.length {
            let want = AVAudioFrameCount(min(8_192, file.length - file.framePosition))
            do {
                guard try file.readChunk(into: chunk, frameCount: want) else { break }
            } catch { sawMissingAudio = true; break }
            if chunk.frameLength == 0 { sawMissingAudio = true; break }
        }
        XCTAssertTrue(sawMissingAudio, "50 000 frames that never decode are a broken file, not a short tail")
    }
}
