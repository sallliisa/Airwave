import Foundation

extension WAVData {
    func readResponses(
        inputLayout: InputLayout, sampleRate outputRate: Double,
        consume: (VirtualSpeaker, [Float], [Float]) -> Void
    ) throws {
        func response(at index: Int) throws -> [Float] {
            let samples = audioData[index]
            guard abs(sampleRate - outputRate) > 0.01 else { return samples }
            return try Resampler.resampleHighQuality(input: samples, fromRate: sampleRate, toRate: outputRate)
        }

        for speaker in inputLayout.channels {
            guard let (leftIndex, rightIndex) = speaker.hesuviChannels(count: channelCount) else { continue }
            guard leftIndex < channelCount, rightIndex < channelCount else {
                throw HRIRError.invalidChannelMapping(
                    "HRIR indices (\(leftIndex), \(rightIndex)) out of range for \(channelCount) channels"
                )
            }

            try consume(speaker, response(at: leftIndex), response(at: rightIndex))
        }
    }
}

nonisolated enum HRIRError: LocalizedError {
    case convolutionSetupFailed(String)
    case invalidChannelMapping(String)

    var errorDescription: String? {
        switch self {
        case .convolutionSetupFailed(let detail):
            return "Failed to set up convolution: \(detail)"
        case .invalidChannelMapping(let detail):
            return "Invalid channel mapping: \(detail)"
        }
    }
}
