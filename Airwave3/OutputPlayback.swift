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
}

@MainActor final class OutputEffects {
    final class Slot {
        let layout: InputLayout?
        var task: Task<Void, Never>?
        var unit: LiveEffect?
        init(layout: InputLayout?, unit: LiveEffect? = nil) {
            self.layout = layout
            self.unit = unit
        }
        deinit { task?.cancel() }
        var failed: Bool { task == nil && unit == nil }
        var renderStatus: OSStatus { unit?.stage.failure.load(ordering: .relaxed) ?? noErr }
    }

    let output: OutputDevice, isSystemOutput: Bool
    let chain: RenderChain
    var slots: [UUID: Slot] = [:]
    init(output: OutputDevice, isSystemOutput: Bool, chain: RenderChain) {
        self.output = output
        self.isSystemOutput = isSystemOutput
        self.chain = chain
    }

    var surroundLayout: InputLayout? {
        guard isSystemOutput, let layout = output.captureLayout, layout.channels.count > 2 else { return nil }
        return layout
    }

    func invalidate() {
        slots.removeAll()
        chain.replace(with: [])
    }
}
