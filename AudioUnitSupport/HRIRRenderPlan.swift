import Foundation

extension WAVData {
    typealias Response = (left: [Float], right: [Float])
    func responses(for layout: InputLayout, at rate: Double) throws -> [VirtualSpeaker: Response] {
        func samples(_ index: Int) throws -> [Float] {
            guard abs(sampleRate - rate) > 0.01 else { return audioData[index] }
            return try Resampler.resampleHighQuality(input: audioData[index], fromRate: sampleRate, toRate: rate)
        }
        var result = [VirtualSpeaker: Response]()
        for speaker in layout.channels where result[speaker] == nil {
            guard let (left, right) = speaker.hesuviChannels(count: channelCount) else { continue }
            guard left < channelCount, right < channelCount else {
                throw HRIRError("Invalid channel mapping: HRIR indices (\(left), \(right)) out of range for \(channelCount) channels")
            }
            result[speaker] = try (samples(left), samples(right))
        }
        return result
    }
}

nonisolated struct HRIRError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
