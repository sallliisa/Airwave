import Foundation

nonisolated enum HRIRRenderPlan {
    static func readResponses(
        url: URL, inputLayout: InputLayout, sampleRate: Double,
        consume: (VirtualSpeaker, [Float], [Float]) -> Void
    ) throws -> HRIRChannelMap {
        let wav = try WAVLoader.load(from: url)
        let speakers = inputLayout.channels
        let channelMap = wav.channelCount == 7
            ? HRIRChannelMap.hesuvi7Channel(speakers: speakers)
            : HRIRChannelMap.hesuvi14Channel(speakers: speakers)
        func response(at index: Int) throws -> [Float] {
            let samples = wav.audioData[index]
            guard abs(wav.sampleRate - sampleRate) > 0.01 else { return samples }
            return try Resampler.resampleHighQuality(input: samples, fromRate: wav.sampleRate, toRate: sampleRate)
        }

        for speaker in speakers {
            guard let (leftIndex, rightIndex) = channelMap.getIndices(for: speaker) else { continue }
            guard leftIndex < wav.channelCount, rightIndex < wav.channelCount else {
                throw HRIRError.invalidChannelMapping(
                    "HRIR indices (\(leftIndex), \(rightIndex)) out of range for \(wav.channelCount) channels"
                )
            }

            try consume(speaker, response(at: leftIndex), response(at: rightIndex))
        }
        return channelMap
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
