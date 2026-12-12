import CoreAudio
import Foundation
import Synchronization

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
