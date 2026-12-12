import Foundation

/// Core Audio numbers destination channels from one across the entire device.
nonisolated struct StereoOutputChannels: Codable, Equatable, Sendable {
    let left: Int
    let right: Int

    func isInRange(channelCount: Int) -> Bool {
        left != right && left > 0 && right > 0 && left <= channelCount && right <= channelCount
    }
}

nonisolated struct OutputStreamDescriptor: Equatable, Sendable {
    let streamIndex: Int
    let startingChannel: Int
    let channelCount: Int

    func contains(offset: Int) -> Bool {
        (startingChannel..<(startingChannel + channelCount)).contains(offset + 1)
    }
}

nonisolated struct OutputDeviceDescriptor: Equatable, Sendable {
    let uid: String
    let channelLabels: [UInt32]?
    let outputChannelCount: Int
    let nominalSampleRate: Double
    let isVirtual: Bool
    let isAggregate: Bool
    let outputStreamCount: Int
    let outputStreams: [OutputStreamDescriptor]
    let preferredStereoChannels: StereoOutputChannels

    fileprivate var streamByChannel: [Int: OutputStreamDescriptor]? {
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
}

nonisolated struct ResolvedOutputRouting {
    let stream: OutputStreamDescriptor
    let sourceChannelIndices: [Int]
    let inputLayout: InputLayout
}

nonisolated enum OutputRoutingResolver {
    case resolved(ResolvedOutputRouting)
    case unsupported(reason: String)

    static func resolve(output: OutputDeviceDescriptor, destination: StereoOutputChannels? = nil) -> Self {
        let count = output.outputChannelCount
        if output.uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .unsupported(reason: "The output has no stable device identity.")
        }
        if output.isVirtual || output.isAggregate {
            return .unsupported(reason: "Airwave supports physical output devices only.")
        }
        guard (2...16).contains(count) else {
            return .unsupported(reason: "Airwave supports 2 to 16 output channels on physical devices.")
        }
        guard output.nominalSampleRate.isFinite, output.nominalSampleRate > 0 else {
            return .unsupported(reason: "Airwave could not read a valid sample rate for this output.")
        }
        guard let streams = output.streamByChannel else {
            return .unsupported(reason: "Airwave could not resolve this device's output stream ranges.")
        }

        func available(_ pair: StereoOutputChannels) -> Bool {
            pair.left != pair.right && streams[pair.left] != nil && streams[pair.right] != nil
        }
        let preferred = output.preferredStereoChannels
        let fallback = StereoOutputChannels(left: 1, right: 2)
        if let destination {
            guard available(destination) else {
                return .unsupported(reason: "Choose two distinct output channels available on this device.")
            }
        } else if !available(preferred) && !available(fallback) {
            return .unsupported(reason: "Airwave could not find two available output channels on this device.")
        }

        let labels = output.channelLabels
        let mapped = InputLayoutResolver.hasMapping(labels)
        let stereo = count == 2 || (count == 4 && (!mapped || InputLayoutResolver.hasTwoStereoPairs(labels)))
        let sources: [Int]
        let layout: InputLayout
        if stereo {
            let pair = preferred.isInRange(channelCount: count) ? preferred : fallback
            sources = [pair.left, pair.right]
            layout = .stereo
        } else {
            guard mapped || [6, 8, 12].contains(count) else {
                return .unsupported(reason: "Airwave could not determine a supported input layout for this output.")
            }
            switch InputLayoutResolver.resolve(channelLabels: labels, channelCount: count) {
            case .supported(let resolved): layout = resolved
            case .unsupported(let reason): return .unsupported(reason: reason)
            }
            sources = Array(1...count)
        }
        guard let stream = streams[sources[0]], sources.allSatisfy({ streams[$0] == stream }) else {
            return .unsupported(reason: stereo
                ? "The selected stereo source channels span multiple output streams or are unavailable."
                : "The supported surround source spans multiple output streams.")
        }
        return .resolved(ResolvedOutputRouting(stream: stream,
                                               sourceChannelIndices: sources.map { $0 - stream.startingChannel },
                                               inputLayout: layout))
    }
}
