import CoreAudio
import Foundation
import Synchronization

/// Core Audio numbers destination channels from one across the entire device.
nonisolated struct StereoOutputChannels: Codable, Equatable, Sendable {
    static let firstPair = Self(left: 1, right: 2)
    let left, right: Int
    func isInRange(channelCount: Int) -> Bool {
        left != right && left > 0 && right > 0 && left <= channelCount && right <= channelCount
    }
}

nonisolated struct OutputStreamDescriptor: Equatable, Sendable {
    let streamIndex, startingChannel, channelCount: Int
    var channels: Range<Int> { startingChannel..<(startingChannel + channelCount) }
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
            for channel in stream.channels {
                guard result.updateValue(stream, forKey: channel) == nil else { return nil }
            }
        }
        return result
    }

    func capture(destination: StereoOutputChannels? = nil) throws -> CaptureSource {
        let unsupported = SystemAudioRouteError.unsupportedOutput, count = outputChannelCount
        if uid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw unsupported("The output has no stable device identity.") }
        if isVirtual || isAggregate { throw unsupported("Airwave supports physical output devices only.") }
        guard (2...16).contains(count) else { throw unsupported("Airwave supports 2 to 16 output channels on physical devices.") }
        guard nominalSampleRate.isFinite, nominalSampleRate > 0 else {
            throw unsupported("Airwave could not read a valid sample rate for this output.")
        }
        guard let streams = streamByChannel else { throw unsupported("Airwave could not resolve this device's output stream ranges.") }
        func available(_ pair: StereoOutputChannels) -> Bool {
            pair.left != pair.right && streams[pair.left] != nil && streams[pair.right] != nil
        }
        let preferred = preferredStereoChannels
        guard destination.map(available) ?? (available(preferred) || available(.firstPair)) else {
            throw unsupported(destination == nil ? "Airwave could not find two available output channels on this device."
                : "Choose two distinct output channels available on this device.")
        }
        let labels = channelLabels, mapped = InputLayoutResolver.hasMapping(labels)
        let stereo = count == 2 || (count == 4 && (!mapped || InputLayoutResolver.hasTwoStereoPairs(labels)))
        let sources: [Int], layout: InputLayout
        if stereo {
            let pair = preferred.isInRange(channelCount: count) ? preferred : .firstPair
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

struct PlaybackRouteConfiguration: Equatable {
    let output: OutputDevice
    var sources: [AppMixerSource] = [], includeRemainder = true
    var excludedProcessIDs: Set<AudioObjectID> = []
    var outputChannels: StereoOutputChannels?
    var processIDs: [AudioObjectID] { sources.flatMap(\.processIDs) }
    func exclusions(host: AudioObjectID) throws -> Set<AudioObjectID> {
        let ids = processIDs, local = Set(ids).union([host])
        guard local.count == ids.count + 1, local.isDisjoint(with: excludedProcessIDs) else {
            throw SystemAudioRouteError.unsupportedOutput("An audio process belongs to more than one app mixer source.")
        }
        return local.union(excludedProcessIDs)
    }
    var surroundLayout: InputLayout? {
        guard includeRemainder, let layout = output.captureLayout, layout.channels.count > 2 else { return nil }
        return layout
    }
}

@MainActor final class OutputRuntime {
    var plan: PlaybackRouteConfiguration
    let chain: RenderChain
    private var live: (route: SystemAudioRoute, configuration: PlaybackRouteConfiguration, callbacks: UInt64, lastAudio: Date)?
    var applied: PlaybackRouteConfiguration? { live?.configuration }

    init(_ plan: PlaybackRouteConfiguration, chain: RenderChain, replacing old: OutputRuntime?) {
        self.plan = plan
        self.chain = chain
        old?.chain.replace(with: [])
        live = old?.live
        old?.live = nil
    }

    func stalled() -> Bool {
        guard let live else { return false }
        if live.route.hasIOFailure { return true }
        let count = chain.callbacks.load(ordering: .relaxed)
        if count == live.callbacks { return Date().timeIntervalSince(live.lastAudio) > 3 }
        self.live?.callbacks = count
        self.live?.lastAudio = .now
        return false
    }

    @discardableResult func retire(_ stop: (SystemAudioRoute) -> Bool) -> Bool {
        defer { live = nil }
        return live.map { stop($0.route) } ?? true
    }

    func apply(stop: (SystemAudioRoute) -> Bool) throws {
        guard applied != plan else { return }
        if let live {
            do {
                if try live.route.retarget(from: live.configuration, to: plan) {
                    self.live?.configuration = plan
                    return
                }
            } catch { guard retire(stop) else { return } }
        }
        let next = try SystemAudioRoute(plan, render: chain.render)
        guard retire(stop) else { return }
        do { try next.start() }
        catch {
            _ = stop(next)
            throw error
        }
        live = (next, plan, chain.callbacks.load(ordering: .relaxed), .now)
    }
}
