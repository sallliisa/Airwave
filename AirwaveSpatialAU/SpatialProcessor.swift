import Accelerate
import AVFoundation

nonisolated struct SpatialInputLayout {
    static let maximumChannelCount = 16
    let channelCount: Int, layout: InputLayout
    var downmix: RenderResources<SpatialProcessor>.Downmix? {
        if channelCount == 2 && layout.channels == [.FL, .FR] { return nil }
        return { input, output, stride, frames in
            StereoDownmixGains.downmix(input: input, channelCount: channelCount, speakers: layout.channels,
                                       output: output, channelStride: stride, frameCount: frames)
        }
    }
    init?(format: AVAudioFormat) {
        let count = Int(format.channelCount)
        guard (1...Self.maximumChannelCount).contains(count) else { return nil }
        channelCount = count
        if count == 1 {
            layout = .stereo
        } else {
            let labels = format.channelLayout.flatMap { InputLayoutResolver.channelLabels($0.layout, count: count) }
            let discrete = labels?.allSatisfy { $0 == kAudioChannelLabel_Discrete || $0 & 0xFFFF_0000 == kAudioChannelLabel_Discrete_0 }
            guard case .supported(let resolved) = InputLayoutResolver.resolve(
                channelLabels: discrete == true ? nil : labels, channelCount: count) else { return nil }
            layout = resolved
        }
    }
}

nonisolated final class SpatialProcessor: RenderProcessor {
    typealias Layout = SpatialInputLayout
    private enum SpeakerFilter {
        case convolve(StereoConvolutionEngine)
        case downmix(left: Float, right: Float)
    }

    private enum FilterBank {
        case symmetricStereo(sum: StereoConvolutionEngine, difference: StereoConvolutionEngine)
        case perSpeaker([SpeakerFilter])
    }

    private let channelCount, blockSize: Int
    let tailFrames: Int
    private let filters: FilterBank, scratch: UnsafeMutablePointer<Float>
    init(wav: WAVData, sampleRate: Double, layout: SpatialInputLayout) throws {
        let responses = try Self.responses(from: wav, for: layout.layout, at: sampleRate)
        let longestResponse = responses.values.map { max($0.left.count, $0.right.count) }.max() ?? 0
        // Longer responses use larger partitions to bound spectral work per block.
        let size = longestResponse <= 8192 ? 128 : 512
        channelCount = layout.channelCount
        blockSize = size
        tailFrames = max(0, longestResponse - 1)
        func filter(_ left: [Float], _ right: [Float]) throws -> StereoConvolutionEngine {
            guard let engine = StereoConvolutionEngine(leftEarHRIR: left, rightEarHRIR: right, blockSize: size) else {
                throw EffectError.preset("Failed to set up convolution: Could not prepare the stereo filters.")
            }
            return engine
        }
        if layout.layout.channels == [.FL, .FR], let left = responses[.FL], let right = responses[.FR],
           left.left == right.right, left.right == right.left, left.left.count == left.right.count {
            // The sum and difference diagonalize a mirror-symmetric stereo filter.
            filters = .symmetricStereo(sum: try filter(zip(left.left, left.right).map { ($0 + $1) * 0.5 }, []),
                difference: try filter(zip(left.left, left.right).map { ($0 - $1) * 0.5 }, []))
        } else {
            filters = .perSpeaker(try layout.layout.channels.map { speaker in
                if let response = responses[speaker] { return .convolve(try filter(response.left, response.right)) }
                let gains = StereoDownmixGains.gains(for: speaker)
                return .downmix(left: gains.left, right: gains.right)
            })
        }
        scratch = .allocate(capacity: size * 2)
    }

    private static func responses(from wav: WAVData, for layout: InputLayout, at rate: Double) throws -> [VirtualSpeaker: (left: [Float], right: [Float])] {
        func samples(_ index: Int) throws -> [Float] {
            guard abs(wav.sampleRate - rate) > 0.01 else { return wav.audioData[index] }
            return try Resampler.resampleHighQuality(input: wav.audioData[index], fromRate: wav.sampleRate, toRate: rate)
        }
        var result = [VirtualSpeaker: (left: [Float], right: [Float])]()
        for speaker in layout.channels where result[speaker] == nil {
            guard let (left, right) = speaker.hesuviChannels(count: wav.channelCount) else { continue }
            guard left < wav.channelCount, right < wav.channelCount else {
                throw EffectError.preset("Invalid channel mapping: HRIR indices (\(left), \(right)) out of range for \(wav.channelCount) channels")
            }
            result[speaker] = try (samples(left), samples(right))
        }
        return result
    }
    deinit { scratch.deallocate() }
    func reset() {
        switch filters {
        case .symmetricStereo(let sum, let difference): sum.reset()
            difference.reset()
        case .perSpeaker(let speakers):
            for case .convolve(let engine) in speakers { engine.reset() }
        }
    }

    func process(input: UnsafePointer<Float>, channelStride: Int, leftOutput: UnsafeMutablePointer<Float>,
                 rightOutput: UnsafeMutablePointer<Float>, frameCount: Int) {
        var offset = 0
        while offset < frameCount {
            let frames = min(frameCount - offset, blockSize), length = vDSP_Length(frames)
            let source = input + offset, outL = leftOutput + offset
            let outR = rightOutput + offset, rightScratch = scratch + blockSize
            switch filters {
            case .symmetricStereo(let sum, let difference):
                let right = source + (channelCount - 1) * channelStride
                vDSP_vadd(source, 1, right, 1, scratch, 1, length)
                vDSP_vsub(right, 1, source, 1, rightScratch, 1, length)
                sum.process(input: scratch, outputLeft: scratch, outputRight: nil, frames: frames)
                difference.process(input: rightScratch, outputLeft: rightScratch, outputRight: nil, frames: frames)
                vDSP_vadd(scratch, 1, rightScratch, 1, outL, 1, length)
                vDSP_vsub(rightScratch, 1, scratch, 1, outR, 1, length)
            case .perSpeaker(let speakers):
                vDSP_vclr(outL, 1, length)
                vDSP_vclr(outR, 1, length)
                for (channel, speaker) in speakers.enumerated() {
                    let samples = source + min(channel, channelCount - 1) * channelStride
                    switch speaker {
                    case .convolve(let engine):
                        engine.process(input: samples, outputLeft: scratch, outputRight: rightScratch, frames: frames)
                        vDSP_vadd(outL, 1, scratch, 1, outL, 1, length)
                        vDSP_vadd(outR, 1, rightScratch, 1, outR, 1, length)
                    case .downmix(var left, var right):
                        if left != 0 { vDSP_vsma(samples, 1, &left, outL, 1, outL, 1, length) }
                        if right != 0 { vDSP_vsma(samples, 1, &right, outR, 1, outR, 1, length) }
                    }
                }
            }
            offset += frames
        }
    }
}
