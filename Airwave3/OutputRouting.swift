import Foundation

/// Core Audio numbers destination channels from one across the entire device.
nonisolated struct StereoOutputChannels: Codable, Equatable, Sendable {
    let left, right: Int
    func isInRange(channelCount: Int) -> Bool {
        left != right && left > 0 && right > 0 && left <= channelCount && right <= channelCount
    }
}

nonisolated struct OutputStreamDescriptor: Equatable, Sendable {
    let streamIndex, startingChannel, channelCount: Int
    func contains(offset: Int) -> Bool { (startingChannel..<(startingChannel + channelCount)).contains(offset + 1) }
}

nonisolated struct OutputDeviceDescriptor: Equatable, Sendable {
    let uid: String
    let channelLabels: [UInt32]?, outputChannelCount: Int
    let nominalSampleRate: Double
    let isVirtual, isAggregate: Bool
    let outputStreamCount: Int, outputStreams: [OutputStreamDescriptor]
    let preferredStereoChannels: StereoOutputChannels
    private var streamByChannel: [Int: OutputStreamDescriptor]? {
        guard !outputStreams.isEmpty, outputStreams.count == outputStreamCount else { return nil }
        var result: [Int: OutputStreamDescriptor] = [:]
        for (index, stream) in outputStreams.enumerated() {
            let first = stream.startingChannel
            guard stream.streamIndex == index, first > 0, stream.channelCount > 0,
                  stream.channelCount <= outputChannelCount - first + 1 else { return nil }
            for channel in first..<(first + stream.channelCount) {
                guard result[channel] == nil else { return nil }
                result[channel] = stream
            }
        }
        return result
    }

    func capture(destination: StereoOutputChannels? = nil) throws -> CaptureSource {
        let unsupported = SystemAudioRouteError.unsupportedOutput, count = outputChannelCount
        if uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw unsupported("The output has no stable device identity.")
        }
        if isVirtual || isAggregate { throw unsupported("Airwave supports physical output devices only.") }
        guard (2...16).contains(count) else { throw unsupported("Airwave supports 2 to 16 output channels on physical devices.") }
        guard nominalSampleRate.isFinite, nominalSampleRate > 0 else {
            throw unsupported("Airwave could not read a valid sample rate for this output.")
        }
        guard let streams = streamByChannel else {
            throw unsupported("Airwave could not resolve this device's output stream ranges.")
        }
        func available(_ pair: StereoOutputChannels) -> Bool {
            pair.left != pair.right && streams[pair.left] != nil && streams[pair.right] != nil
        }
        let preferred = preferredStereoChannels, fallback = StereoOutputChannels(left: 1, right: 2)
        if let destination {
            guard available(destination) else {
                throw unsupported("Choose two distinct output channels available on this device.")
            }
        } else if !available(preferred) && !available(fallback) {
            throw unsupported("Airwave could not find two available output channels on this device.")
        }
        let labels = channelLabels, mapped = InputLayoutResolver.hasMapping(labels)
        let stereo = count == 2 || (count == 4 && (!mapped || InputLayoutResolver.hasTwoStereoPairs(labels)))
        let sources: [Int], layout: InputLayout
        if stereo {
            let pair = preferred.isInRange(channelCount: count) ? preferred : fallback
            sources = [pair.left, pair.right]
            layout = .stereo
        } else {
            guard mapped || [6, 8, 12].contains(count) else {
                throw unsupported("Airwave could not determine a supported input layout for this output.")
            }
            switch InputLayoutResolver.resolve(channelLabels: labels, channelCount: count) {
            case .supported(let resolved): layout = resolved
            case .unsupported(let reason): throw unsupported(reason)
            }
            sources = Array(1...count)
        }
        guard let stream = streams[sources[0]], sources.allSatisfy({ streams[$0] == stream }) else {
            throw unsupported(stereo ? "The selected stereo source channels span multiple output streams or are unavailable."
                : "The supported surround source spans multiple output streams.")
        }
        return CaptureSource(stream: stream, sourceIndices: sources.map { $0 - stream.startingChannel }, layout: layout)
    }
}

struct CaptureSource {
    let stream: OutputStreamDescriptor
    var sourceIndices: [Int]?
    var layout: InputLayout?
}
