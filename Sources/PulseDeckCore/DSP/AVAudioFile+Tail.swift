import AVFoundation

extension AVAudioFile {
    /// Some MP3s report a `length` a packet or two longer than the audio they decode; reading there throws.
    static let tailToleranceFrames: Int64 = 8_192

    /// Reads one chunk. Returns false at the end, including that short undecodable tail.
    func readChunk(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws -> Bool {
        do {
            try read(into: buffer, frameCount: frameCount)
        } catch {
            if length - framePosition <= Self.tailToleranceFrames { return false }
            throw error
        }
        return buffer.frameLength > 0 || length - framePosition > Self.tailToleranceFrames
    }
}
