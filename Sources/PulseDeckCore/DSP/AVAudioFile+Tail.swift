import AVFoundation

extension AVAudioFile {
    /// Some MP3s report a `length` a packet or two longer than the audio they decode; reading there throws.
    static let tailToleranceFrames: Int64 = 8_192

    /// True in that tail after real audio was read; a file that fails from its first frame stays an error.
    private var isInUndecodableTail: Bool {
        framePosition > 0 && length - framePosition <= Self.tailToleranceFrames
    }

    /// Reads one chunk. Returns false only at that short tail; other failures throw as before.
    func readChunk(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws -> Bool {
        do {
            try read(into: buffer, frameCount: frameCount)
        } catch {
            if isInUndecodableTail { return false }
            throw error
        }
        return buffer.frameLength > 0 || !isInUndecodableTail
    }
}
