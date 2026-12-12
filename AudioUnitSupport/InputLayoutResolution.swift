import AudioToolbox
import Accelerate
import Foundation

nonisolated enum InputLayoutResolver {
    enum Support: Equatable, Sendable {
        case supported(InputLayout)
        case unsupported(reason: String)
    }

    static func channelLabels(_ layout: UnsafePointer<AudioChannelLayout>, count: Int, byteCount: Int? = nil) -> [UInt32]? {
        let offset = MemoryLayout<AudioChannelLayout>.offset(of: \.mChannelDescriptions)!
        let expected = offset + count * MemoryLayout<AudioChannelDescription>.stride
        if let byteCount, byteCount < offset { return nil }
        func labels(_ pointer: UnsafePointer<AudioChannelLayout>) -> [UInt32]? {
            guard pointer.pointee.mNumberChannelDescriptions == count else { return nil }
            let descriptions = UnsafeRawPointer(pointer).advanced(by: offset).assumingMemoryBound(to: AudioChannelDescription.self)
            return (0..<count).map { descriptions[$0].mChannelLabel }
        }
        let tag = layout.pointee.mChannelLayoutTag
        if tag == kAudioChannelLayoutTag_UseChannelDescriptions {
            if let byteCount, byteCount < expected { return nil }
            return labels(layout)
        }
        if tag & 0xFFFF_0000 == kAudioChannelLayoutTag_DiscreteInOrder { return nil }
        let bitmap = tag == kAudioChannelLayoutTag_UseChannelBitmap
        let property = bitmap ? kAudioFormatProperty_ChannelLayoutForBitmap : kAudioFormatProperty_ChannelLayoutForTag
        var value = bitmap ? layout.pointee.mChannelBitmap.rawValue : tag
        var size = UInt32(expected)
        return withUnsafeTemporaryAllocation(byteCount: expected, alignment: MemoryLayout<AudioChannelLayout>.alignment) { buffer in
            let result = buffer.baseAddress!
            guard AudioFormatGetProperty(property, UInt32(MemoryLayout<UInt32>.size), &value, &size, result) == noErr,
                  size == expected else { return nil }
            return labels(result.assumingMemoryBound(to: AudioChannelLayout.self))
        }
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
    static func downmix(input: UnsafePointer<Float>, channelCount: Int, speakers: [VirtualSpeaker],
                        output: UnsafeMutablePointer<Float>, channelStride: Int, frameCount: Int) {
        let outputRight = output + channelStride
        if channelCount == 1 {
            output.update(from: input, count: frameCount)
            outputRight.update(from: input, count: frameCount)
            return
        }
        let bytes = frameCount * MemoryLayout<Float>.size
        memset(output, 0, bytes)
        memset(outputRight, 0, bytes)
        for channel in 0..<min(channelCount, speakers.count) {
            let source = input + channel * channelStride
            let gains = gains(for: speakers[channel])
            var leftGain = gains.left
            var rightGain = gains.right
            if leftGain != 0 {
                vDSP_vsma(source, 1, &leftGain, output, 1, output, 1, vDSP_Length(frameCount))
            }
            if rightGain != 0 {
                vDSP_vsma(source, 1, &rightGain, outputRight, 1, outputRight, 1, vDSP_Length(frameCount))
            }
        }
    }
}
