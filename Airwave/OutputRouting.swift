import Foundation

/// A device-global stereo destination pair. Channel numbers are one-based,
/// matching the values exposed by Core Audio and shown in the configuration UI.
nonisolated struct StereoOutputChannels: Codable, Equatable, Sendable {
    let left: Int
    let right: Int

    var isDistinct: Bool { left != right }

    func isInRange(channelCount: Int) -> Bool {
        channelCount >= 1
            && isDistinct
            && (1...channelCount).contains(left)
            && (1...channelCount).contains(right)
    }
}

/// The channel range owned by one actual output AudioStream. `streamIndex` is
/// its position in the device's output stream list, never a Core Audio object ID.
nonisolated struct OutputStreamDescriptor: Codable, Equatable, Sendable {
    let streamIndex: Int
    let startingChannel: Int
    let channelCount: Int

    var endingChannel: Int? {
        guard startingChannel > 0, channelCount > 0 else { return nil }
        let (end, overflow) = startingChannel.addingReportingOverflow(channelCount - 1)
        return overflow ? nil : end
    }

    func contains(channel: Int) -> Bool {
        guard let endingChannel else { return false }
        return (startingChannel...endingChannel).contains(channel)
    }
}

nonisolated struct ResolvedOutputRouting: Equatable, Sendable {
    let device: OutputDeviceDescriptor
    let outputChannels: StereoOutputChannels
    let tapStreamIndex: Int
    let nativeWidth: Int
    /// Zero-based indices relative to `tapStreamIndex`'s native channel range.
    let sourceChannelIndices: [Int]
    let inputLayout: InputLayout
    let sampleRate: Double
    let isExplicitAssignment: Bool
}

/// UI-safe routing details for status surfaces and tests. It deliberately
/// omits transient Core Audio device IDs and native object handles.
nonisolated struct OutputRoutingSummary: Equatable, Sendable {
    let deviceUID: String
    let outputChannels: StereoOutputChannels
    let tapStreamIndex: Int
    let nativeWidth: Int
    let sourceChannelIndices: [Int]
    let inputLayout: InputLayout
    let sampleRate: Double
    let isExplicitAssignment: Bool

    init(_ routing: ResolvedOutputRouting) {
        deviceUID = routing.device.uid
        outputChannels = routing.outputChannels
        tapStreamIndex = routing.tapStreamIndex
        nativeWidth = routing.nativeWidth
        sourceChannelIndices = routing.sourceChannelIndices
        inputLayout = routing.inputLayout
        sampleRate = routing.sampleRate
        isExplicitAssignment = routing.isExplicitAssignment
    }
}

nonisolated enum OutputRoutingResolution: Equatable, Sendable {
    case resolved(ResolvedOutputRouting)
    case unsupported(reason: String)
}

/// Pure route selection. The output pair only selects device destinations;
/// source capture is resolved from the device's own metadata and stereo
/// preference, so changing the headphone jack never changes the captured feed.
nonisolated enum OutputRoutingResolver {
    static func resolve(
        output: OutputDeviceDescriptor,
        channels: StereoOutputChannels? = nil
    ) -> OutputRoutingResolution {
        guard output.isConfigurationEligible else {
            return .unsupported(reason: output.configurationEligibilityReason ?? "This output cannot be routed by Airwave.")
        }
        guard output.nominalSampleRate.isFinite, output.nominalSampleRate > 0 else {
            return .unsupported(reason: "Airwave could not read a valid sample rate for this output.")
        }

        let streams = output.outputStreams
        guard areUsable(
            streams,
            streamCount: output.outputStreamCount,
            channelCount: output.outputChannelCount
        ) else {
            return .unsupported(reason: "Airwave could not resolve this device's output stream ranges.")
        }

        let count = output.outputChannelCount
        let preferred = output.preferredStereoChannels
        let fallback = StereoOutputChannels(left: 1, right: 2)
        let destination = channels ?? preferred.flatMap { isValidDestination($0, output: output) ? $0 : nil } ?? fallback
        guard isValidDestination(destination, output: output) else {
            return .unsupported(reason: channels == nil
                ? "Airwave could not find two available output channels on this device."
                : "Choose two distinct output channels available on this device.")
        }

        let mapped = InputLayoutResolver.hasMapping(output.channelLabels)
        let stereo = count == 2 || (count == 4 && (!mapped || InputLayoutResolver.hasTwoStereoPairs(output.channelLabels)))
        let sources: [Int]
        let layout: InputLayout
        if stereo {
            let pair = preferred.flatMap { $0.isInRange(channelCount: count) ? $0 : nil } ?? fallback
            sources = [pair.left, pair.right]
            layout = .stereo
        } else {
            guard mapped || [6, 8, 12].contains(count) else {
                return .unsupported(reason: "Airwave could not determine a supported input layout for this output.")
            }
            switch InputLayoutResolver.resolve(channelLabels: output.channelLabels, channelCount: count) {
            case .supported(let resolved): layout = resolved
            case .unsupported(let reason): return .unsupported(reason: reason)
            }
            sources = Array(1...count)
        }
        guard let stream = streams.first(where: { stream in sources.allSatisfy { stream.contains(channel: $0) } }) else {
            return .unsupported(reason: stereo
                ? "The selected stereo source channels span multiple output streams or are unavailable."
                : "The supported surround source spans multiple output streams.")
        }
        return .resolved(ResolvedOutputRouting(
            device: output, outputChannels: destination, tapStreamIndex: stream.streamIndex,
            nativeWidth: stream.channelCount, sourceChannelIndices: sources.map { $0 - stream.startingChannel },
            inputLayout: layout, sampleRate: output.nominalSampleRate, isExplicitAssignment: channels != nil
        ))
    }

    /// Checks a carried route against the same metadata used to resolve it.
    /// Destination assignment may change, but source stream/layout selection
    /// must still be the resolver's automatic choice for that device.
    static func isValid(_ routing: ResolvedOutputRouting) -> Bool {
        guard case .resolved(let current) = resolve(
            output: routing.device,
            channels: routing.isExplicitAssignment ? routing.outputChannels : nil
        ) else { return false }
        return OutputRoutingSummary(current) == OutputRoutingSummary(routing)
    }

    /// Destination validation is device-global: the two channels may be in
    /// different actual streams as long as both belong to this device.
    static func isValidDestination(_ channels: StereoOutputChannels, output: OutputDeviceDescriptor) -> Bool {
        channels.isInRange(channelCount: output.outputChannelCount)
            && output.outputStreams.contains(where: { $0.contains(channel: channels.left) })
            && output.outputStreams.contains(where: { $0.contains(channel: channels.right) })
    }

    private static func areUsable(
        _ streams: [OutputStreamDescriptor],
        streamCount: Int,
        channelCount: Int
    ) -> Bool {
        guard !streams.isEmpty, streams.count == streamCount else { return false }
        var seenIndices = Set<Int>()
        var coveredChannels = Set<Int>()
        for stream in streams {
            guard stream.streamIndex >= 0,
                  stream.streamIndex < streamCount,
                  seenIndices.insert(stream.streamIndex).inserted,
                  let end = stream.endingChannel,
                  end <= channelCount else { return false }
            for channel in stream.startingChannel...end {
                guard coveredChannels.insert(channel).inserted else { return false }
            }
        }
        return true
    }
}
