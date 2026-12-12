import Accelerate
import Foundation

nonisolated enum InputLayoutResolver {
    enum Support: Equatable, Sendable {
        case supported(InputLayout)
        case unsupported(reason: String)
    }

    static func layout(channelLabels: [UInt32]?, channelCount: Int) -> InputLayout {
        if case .supported(let layout) = resolve(channelLabels: channelLabels, channelCount: channelCount) { return layout }
        return .detect(channelCount: channelCount)
    }

    static func hasMapping(_ labels: [UInt32]?) -> Bool {
        // Built-in stereo devices can report only Unknown or Unused labels.
        labels?.contains { $0 != UInt32.max && $0 != 0 } == true
    }

    static func resolve(channelLabels: [UInt32]?, channelCount: Int) -> Support {
        guard (2...16).contains(channelCount) else {
            return .unsupported(reason: "Airwave supports 2 to 16 output channels on physical devices.")
        }
        guard let channelLabels, hasMapping(channelLabels) else {
            return .supported(fallbackLayout(channelCount: channelCount))
        }
        guard channelLabels.count == channelCount else {
            return .unsupported(reason: "Airwave could not read this output layout. Change output in macOS Settings.")
        }
        let speakers = channelLabels.compactMap { labels[$0] }
        guard speakers.count == channelCount, speakers.filter({ $0 == .FL }).count <= 1,
              speakers.filter({ $0 == .FR }).count <= 1 else {
            return .unsupported(reason: "Airwave could not map this output layout. Change output in macOS Settings.")
        }
        return .supported(InputLayout(channels: speakers, name: "Device layout"))
    }

    static func fallbackLayout(channelCount: Int) -> InputLayout {
        channelCount == 4 ? InputLayout(channels: [.FL, .FR, .BL, .BR], name: "Quad fallback") : .detect(channelCount: channelCount)
    }

    static func hasTwoStereoPairs(_ channelLabels: [UInt32]?) -> Bool {
        guard let channelLabels, channelLabels.count == 4 else { return false }
        let speakers = channelLabels.compactMap { labels[$0] }
        return speakers.filter { $0 == .FL }.count == 2 && speakers.filter { $0 == .FR }.count == 2
    }

    // Core Audio channel labels, including matrix, binaural and headphone stereo aliases.
    private static let labels: [UInt32: VirtualSpeaker] = [
        1: .FL, 38: .FL, 208: .FL, 301: .FL, 2: .FR, 39: .FR, 209: .FR, 302: .FR,
        3: .FC, 14: .FC, 42: .FC, 4: .LFE, 37: .LFE, 5: .SL, 6: .SR, 7: .FLC, 8: .FRC,
        9: .BC, 12: .BC, 17: .BC, 10: .BL, 33: .BL, 11: .BR, 34: .BR,
        13: .TFL, 15: .TFR, 16: .TBL, 18: .TBR
    ]
}

nonisolated enum StereoDownmixGains {
    static func gains(for speaker: VirtualSpeaker) -> (left: Float, right: Float) {
        switch speaker {
        case .FL, .FLC: (0.707, 0.0)
        case .FR, .FRC: (0.0, 0.707)
        case .FC: (0.707, 0.707)
        case .LFE: (0.0, 0.0)
        case .BL, .SL, .TFL, .TBL: (0.5, 0.0)
        case .BR, .SR, .TFR, .TBR: (0.0, 0.5)
        case .BC, .custom: (0.354, 0.354)
        }
    }

    /// Writes one stereo fallback buffer without allocating or resolving a
    /// layout on the render thread.
    @inline(__always)
    static func downmix(
        inputChannels: UnsafePointer<UnsafePointer<Float>?>,
        inputChannelCount: Int,
        inputOffset: Int,
        inputSpeakers: [VirtualSpeaker],
        outputLeft: UnsafeMutablePointer<Float>,
        outputRight: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        let byteCount = frameCount * MemoryLayout<Float>.size

        if inputChannelCount == 1 || (inputChannelCount == 2 && inputSpeakers == [.FL, .FR]) {
            let left = inputChannels[0]
            let right = inputChannelCount == 1 ? left : inputChannels[1] ?? left
            if let left { memcpy(outputLeft, left + inputOffset, byteCount) }
            else { memset(outputLeft, 0, byteCount) }
            if let right { memcpy(outputRight, right + inputOffset, byteCount) }
            else { memset(outputRight, 0, byteCount) }
            return
        }

        memset(outputLeft, 0, byteCount)
        memset(outputRight, 0, byteCount)
        for channel in 0..<min(inputChannelCount, inputSpeakers.count) {
            guard let source = inputChannels[channel] else { continue }
            let gains = gains(for: inputSpeakers[channel])
            var leftGain = gains.left
            var rightGain = gains.right
            let offsetSource = source.advanced(by: inputOffset)
            if leftGain != 0 {
                vDSP_vsma(offsetSource, 1, &leftGain, outputLeft, 1, outputLeft, 1, vDSP_Length(frameCount))
            }
            if rightGain != 0 {
                vDSP_vsma(offsetSource, 1, &rightGain, outputRight, 1, outputRight, 1, vDSP_Length(frameCount))
            }
        }
    }
}
