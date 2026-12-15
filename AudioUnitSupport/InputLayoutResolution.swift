import AudioToolbox
import Accelerate
import Foundation

nonisolated enum VirtualSpeaker: AudioChannelLabel, Sendable {
    case FL = 1, FR = 2, FC = 3, LFE = 4, SL = 5, SR = 6, FLC = 7, FRC = 8
    case BC = 9, BL = 10, BR = 11, TFL = 13, TFR = 15, TBL = 16, TBR = 18
    case custom = 0xFFFF_FFFF

    func hesuviChannels(count: Int) -> (Int, Int)? {
        let mirrored = count == 7
        return switch self {
        case .FL: (0, 1)
        case .FR: mirrored ? (1, 0) : (8, 7)
        case .SL: (2, 3)
        case .SR: mirrored ? (3, 2) : (10, 9)
        case .BL: (4, 5)
        case .BR: mirrored ? (5, 4) : (12, 11)
        case .FC, .LFE: (6, mirrored ? 6 : 13)
        default: nil
        }
    }
}

nonisolated struct InputLayout: Equatable, Sendable {
    let channels: [VirtualSpeaker]
    static let stereo = InputLayout(channels: [.FL, .FR])
    static let surround51 = InputLayout(channels: [.FL, .FR, .FC, .LFE, .BL, .BR])
    static let surround71 = InputLayout(channels: surround51.channels + [.SL, .SR])
    static let atmos714 = InputLayout(channels: surround71.channels + [.TFL, .TFR, .TBL, .TBR])
    static func detect(channelCount: Int) -> InputLayout {
        switch channelCount {
        case 2: .stereo
        case 4: InputLayout(channels: [.FL, .FR, .BL, .BR])
        case 6: .surround51
        case 8: .surround71
        case 12: .atmos714
        default: InputLayout(channels: Array(repeating: .custom, count: channelCount))
        }
    }
}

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
        var value = bitmap ? layout.pointee.mChannelBitmap.rawValue : tag, size = UInt32(expected)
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
        guard let channelLabels, hasMapping(channelLabels) else { return .supported(.detect(channelCount: channelCount)) }
        guard channelLabels.count == channelCount else {
            return .unsupported(reason: "Airwave could not read this output layout. Change output in macOS Settings.")
        }
        let speakers = channelLabels.compactMap(speaker)
        guard speakers.count == channelCount, speakers.count(where: { $0 == .FL }) <= 1,
              speakers.count(where: { $0 == .FR }) <= 1 else {
            return .unsupported(reason: "Airwave could not map this output layout. Change output in macOS Settings.")
        }
        return .supported(InputLayout(channels: speakers))
    }

    static func hasTwoStereoPairs(_ channelLabels: [UInt32]?) -> Bool {
        guard let channelLabels, channelLabels.count == 4 else { return false }
        let speakers = channelLabels.compactMap(speaker)
        return speakers.count(where: { $0 == .FL }) == 2 && speakers.count(where: { $0 == .FR }) == 2
    }

    private static func speaker(_ label: UInt32) -> VirtualSpeaker? {
        switch label {
        case 38, 208, 301: .FL
        case 39, 209, 302: .FR
        case 14, 42: .FC
        case 37: .LFE
        case 12, 17: .BC
        case 33: .BL
        case 34: .BR
        case kAudioChannelLabel_Unknown: nil
        default: VirtualSpeaker(rawValue: label)
        }
    }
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
    @inline(__always) static func downmix(input: UnsafePointer<Float>, channelCount: Int, speakers: [VirtualSpeaker],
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
            let source = input + channel * channelStride, gains = gains(for: speakers[channel])
            var leftGain = gains.left, rightGain = gains.right
            if leftGain != 0 { vDSP_vsma(source, 1, &leftGain, output, 1, output, 1, vDSP_Length(frameCount)) }
            if rightGain != 0 { vDSP_vsma(source, 1, &rightGain, outputRight, 1, outputRight, 1, vDSP_Length(frameCount)) }
        }
    }
}
