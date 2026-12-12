import CoreAudio
import Foundation

struct PlaybackRouteConfiguration: Equatable {
    let output: OutputDevice
    let sources: [AppMixerSource]
    let includeRemainder: Bool
    let excludedProcessIDs: Set<AudioObjectID>
    let outputChannels: StereoOutputChannels?

    var processIDs: [AudioObjectID] { sources.flatMap(\.processIDs) }

    func makeRoute(capturedRender: @escaping CapturedRender, render: @escaping StereoRender) throws -> SystemAudioRoute {
        try SystemAudioRoute(output: output, appSources: sources, includeRemainder: includeRemainder,
                             excludedProcessIDs: excludedProcessIDs, outputChannels: outputChannels,
                             capturedRender: capturedRender, render: render)
    }
}

@MainActor
final class OutputEffects {
    enum Effect {
        case loading(UUID, Task<Void, Never>)
        case loaded(LiveEffect)
        case failed

        var unit: LiveEffect? {
            if case .loaded(let effect) = self { return effect }
            return nil
        }

        func cancel() {
            if case .loading(_, let task) = self { task.cancel() }
        }
    }

    struct Slot {
        let layout: InputLayout?
        var effect: Effect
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

    func remove(_ id: UUID) {
        slots.removeValue(forKey: id)?.effect.cancel()
    }

    func invalidate() {
        for slot in slots.values { slot.effect.cancel() }
        slots.removeAll()
        replaceChain(with: [])
    }
}
