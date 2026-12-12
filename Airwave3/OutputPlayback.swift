import CoreAudio
import Foundation
import Synchronization

struct PlaybackRouteConfiguration: Equatable {
    let output: OutputDevice
    var sources: [AppMixerSource] = []
    var includeRemainder = true
    var excludedProcessIDs: Set<AudioObjectID> = []
    var outputChannels: StereoOutputChannels?

    var processIDs: [AudioObjectID] { sources.flatMap(\.processIDs) }
}

@MainActor
final class OutputEffects {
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

    let output: OutputDevice
    let isSystemOutput: Bool
    let chain: RenderChain
    var slots: [UUID: Slot] = [:]
    private var rendered: [ObjectIdentifier] = []

    init(output: OutputDevice, isSystemOutput: Bool, chain: RenderChain) {
        self.output = output
        self.isSystemOutput = isSystemOutput
        self.chain = chain
    }

    var hasEffects: Bool { !rendered.isEmpty }

    var surroundLayout: InputLayout? {
        guard isSystemOutput, let layout = output.captureLayout, layout.channels.count > 2 else { return nil }
        return layout
    }

    func replaceChain(with effects: [LiveEffect]) {
        let next = effects.map(ObjectIdentifier.init)
        guard next != rendered else { return }
        rendered = next
        chain.replace(with: effects)
    }

    func invalidate() {
        slots.removeAll()
        replaceChain(with: [])
    }
}
