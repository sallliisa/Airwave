import AVFoundation
import os

nonisolated struct EqualizerPresetSummary: Equatable, Sendable {
    let name: String, preampDB: Double
    let filterCount: Int
}

nonisolated final class EqualizerAudioUnit: EffectAudioUnit<ParametricEqualizerState>, EditableEffect {
    static let presetDidChange = Notification.Name("EqualizerPresetDidChange")
    private static let logger = os.Logger(subsystem: AirwaveLog.subsystem, category: "Equalizer Audio Unit")

    // Hosts persist array indices as preset numbers. Append new presets at the end.
    private static let factoryNames = [
        "Bass Booster", "Bass Reducer", "Treble Booster", "Treble Reducer", "Vocal Booster"
    ]
    private typealias Preset = EqualizerAUState.Preset
    private struct Selection {
        var preset: Preset
        let definition: EqualizerDefinition
        init(preset: Preset, prepared: EqualizerDefinition? = nil) throws {
            self.preset = preset
            if let prepared {
                definition = prepared
            } else if let legacy = preset.legacyText {
                let source = legacy.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                    .map { $0.prefix(while: { $0 != "#" }) }.joined(separator: "\n")
                guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw EffectError.preset("Enter an Equalizer APO preset.")
                }
                definition = try EqualizerAPOParser.parse(data: Data(source.utf8), filename: preset.filename, allowDeferred: false)
            } else {
                definition = try EqualizerConfigFiles.parseManagedDefinition(data: preset.data, filename: preset.filename)
            }
        }
        static func pasted(name: String, text: String) throws -> Selection {
            let preset = Preset(name: name, filename: "Preset.txt", data: Data(text.utf8))
            do { return try Selection(preset: preset) }
            catch {
                guard let legacy = try? Selection(preset: Preset(name: preset.name, legacyText: text)) else { throw error }
                return legacy
            }
        }
        func resolve(sampleRate: Double, context: EqualizerAUState.OutputContext?) throws -> EqualizerDefinition {
            guard let program = definition.program else { return definition }
            let resolved = try program.resolve(context: EqualizerConfigContext(sampleRate: sampleRate,
                inputChannelCount: context?.inputChannelCount ?? 2, deviceName: context?.deviceName ?? "",
                deviceUID: context?.deviceUID ?? ""))
            return EqualizerDefinition(directives: resolved.directives, sourceLocations: definition.sourceLocations)
        }
    }

    private struct State: EffectState {
        var selection: Selection?
        var context: EqualizerAUState.OutputContext?
        var definition: EqualizerDefinition?
        var resources: RenderResources<ParametricEqualizerState>?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())
    @objc convenience init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try self.init(componentDescription: componentDescription, options: options,
                      userPresetStore: NativeUserPresetStore(effect: "Equalizer"))
    }

    init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = [],
         userPresetStore: NativeUserPresetStore) throws {
        try super.init(componentDescription: componentDescription, options: options,
                       store: userPresetStore, event: Self.presetDidChange, formatError: .equalizerFormat,
                       inputLayout: { $0.channelCount == 2 ? () : nil })
    }
    override var channelCapabilities: [NSNumber]? { [2, 2] }
    override var canProcessInPlace: Bool { true }
    override var factoryPresets: [AUAudioUnitPreset]? {
        Self.factoryNames.enumerated().map { AUAudioUnitPreset(name: $0.element, number: $0.offset) }
    }
    @objc dynamic override var currentPreset: AUAudioUnitPreset? {
        get {
            guard let preset = state.withLockUnchecked({ $0.selection?.preset }) else { return nil }
            if let number = preset.userPresetNumber { return AUAudioUnitPreset(name: preset.name, number: number) }
            guard let number = preset.factoryPresetNumber, Self.factoryNames.indices.contains(number) else { return nil }
            return AUAudioUnitPreset(name: Self.factoryNames[number], number: number)
        }
        set {
            guard let newValue else {
                state.withLockUnchecked {
                    $0.selection?.preset.factoryPresetNumber = nil
                    $0.selection?.preset.userPresetNumber = nil
                }
                notifyPresetChange()
                return
            }
            do {
                try selectPreset(newValue)
            } catch {
                Self.logger.error("Could not select Equalizer preset: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    override func saveUserPreset(_ userPreset: AUAudioUnitPreset) throws {
        guard let preset = state.withLockUnchecked({ $0.selection?.preset }) else {
            throw EffectError.preset("Choose an Equalizer preset first.")
        }
        let document = EqualizerAUState.document(preset: preset.named(preset.name), context: nil)
        try changePreset(updatingLibrary: true) { try presetStore.save(userPreset, state: document) }
    }

    override func deleteUserPreset(_ userPreset: AUAudioUnitPreset) throws {
        try changePreset(updatingLibrary: true) {
            try presetStore.delete(userPreset)
            state.withLockUnchecked { current in
                guard current.selection?.preset.userPresetNumber == userPreset.number,
                      current.selection?.preset.name == userPreset.name else { return }
                current.selection?.preset.userPresetNumber = nil
            }
        }
    }

    func renameUserPreset(_ userPreset: AUAudioUnitPreset, to name: String) throws {
        let previousName = userPreset.name
        try changePreset(updatingLibrary: true) {
            try presetStore.rename(userPreset, to: name)
            state.withLockUnchecked { current in
                guard let preset = current.selection?.preset, preset.userPresetNumber == userPreset.number,
                      preset.name == previousName else { return }
                current.selection?.preset = preset.named(userPreset.name, number: userPreset.number)
            }
        }
    }

    func selectPreset(_ preset: AUAudioUnitPreset) throws {
        let number = preset.number
        let source: Preset
        if Self.factoryNames.indices.contains(number) {
            let name = Self.factoryNames[number]
            guard let url = Bundle(for: Self.self).url(forResource: name, withExtension: "txt") else {
                throw EffectError.preset("The \(name) preset is missing from Airwave.")
            }
            let data = try EqualizerConfigFiles.readFile(at: url, limit: EqualizerAPOParser.maximumDataSize)
            source = Preset(name: name, filename: url.lastPathComponent, data: data, factoryPresetNumber: number)
        } else if number < 0, let saved = try EqualizerAUState(presetState(for: preset)).preset {
            source = saved.named(preset.name, number: number)
        } else { throw EffectError.preset("This Equalizer preset is unavailable.") }
        try select(Selection(preset: source))
    }

    override var fullState: [String: Any]? {
        get {
            let base = super.fullState ?? [:]
            return state.withLockUnchecked { current in
                EqualizerAUState.document(preset: current.selection?.preset, context: current.context,
                                          bypass: shouldBypassEffect, including: base)
            }
        }
        set {
            do {
                let document = try EqualizerAUState(newValue)
                let selection = try document.preset.map { try Selection(preset: $0) }
                try installSelection(selection, source: .document(document.context))
                super.fullState = newValue
                shouldBypassEffect = document.bypass
                notifyPresetChange()
            } catch {
                Self.logger.error("Could not restore Equalizer state: \(error.localizedDescription, privacy: .private)")
            }
        }
    }

    override var fullStateForDocument: [String: Any]? {
        get { fullState }
        set { fullState = newValue }
    }

    var preset: EqualizerPresetSummary? {
        state.withLockUnchecked { current in
            guard let selection = current.selection else { return nil }
            let resolved = current.definition ?? selection.definition
            let count = resolved.directives.count(where: \.isFilter)
            return EqualizerPresetSummary(name: selection.preset.name, preampDB: resolved.preampDB, filterCount: count)
        }
    }

    func applyPreset(name: String, text: String, remember: Bool = false) throws {
        try select(Selection.pasted(name: name, text: text), remember: remember)
    }
    func importPreset(from url: URL, remember: Bool = false) throws {
        let selection: Selection
        do {
            let prepared = try EqualizerConfigFiles.prepareImport(url)
            let preset = Preset(name: (prepared.filename as NSString).deletingPathExtension,
                                filename: prepared.filename, data: prepared.data)
            selection = try Selection(preset: preset, prepared: prepared.definition)
        } catch {
            guard url.pathExtension.lowercased() == "txt",
                  let data = try? EqualizerConfigFiles.readFile(at: url, limit: EqualizerAPOParser.maximumDataSize),
                  let text = String(data: data, encoding: .utf8),
                  let imported = try? Selection.pasted(name: url.deletingPathExtension().lastPathComponent, text: text),
                  imported.preset.legacyText != nil else { throw error }
            selection = imported
        }
        try select(selection, remember: remember)
    }
    func clearPreset() throws { try select(nil) }
    private func select(_ selection: Selection?, remember: Bool = false) throws {
        try changePreset(updatingLibrary: remember) {
            try installSelection(selection, source: remember ? .imported : .editor)
        }
    }

    func responseDB(frequencies: [Double]) throws -> [Double] {
        let (selection, context, cached, sampleRate) = state.withLockUnchecked {
            ($0.selection, $0.context, $0.resources == nil ? nil : $0.definition, $0.resources?.sampleRate)
        }
        let rate = sampleRate ?? outputBus.format.sampleRate
        let definition = try cached ?? selection?.resolve(sampleRate: rate, context: context)
        return try EqualizerResponse.make(definition: definition, sampleRate: rate, frequencies: frequencies)
    }

    override func allocateRenderResources() throws {
        try allocateResources(state, fadeFrames: { max(1, Int(($0 * 0.020).rounded())) }) { current, _, rate in
            let definition = try current.selection?.resolve(sampleRate: rate, context: current.context)
            let processor = try definition.map { try ParametricEqualizerProcessor.prepare(definition: $0, sampleRate: rate) }
            current.definition = definition
            setTail(definition: definition, sampleRate: rate)
            return processor
        }
        notifyPresetChange()
    }
    override func deallocateRenderResources() { releaseResources(state) }
    private enum SelectionSource {
        case editor, imported
        case document(EqualizerAUState.OutputContext?)
    }

    private func installSelection(_ selection: Selection?, source: SelectionSource) throws {
        try state.withLockUnchecked { current in
            var selection = selection, context = current.context
            if case .document(let restored) = source { context = restored }
            let sampleRate = current.resources?.sampleRate ?? outputBus.format.sampleRate
            let definition: EqualizerDefinition?
            if case .document = source, current.resources == nil {
                // Hosts can restore a document before negotiating a sample rate.
                definition = try? selection?.resolve(sampleRate: sampleRate, context: context)
            } else {
                definition = try selection?.resolve(sampleRate: sampleRate, context: context)
                let processor = try definition.map { try ParametricEqualizerProcessor.prepare(definition: $0, sampleRate: sampleRate) }
                if case .imported = source, var selected = selection {
                    let saved = try presetStore.insert(named: selected.preset.name) { name in
                        EqualizerAUState.document(preset: selected.preset.named(name), context: nil)
                    }
                    selected.preset = selected.preset.named(saved.name, number: saved.number)
                    selection = selected
                }
                current.resources?.publish(processor)
            }
            setTail(definition: definition, sampleRate: sampleRate)
            current.selection = selection
            current.context = context
            current.definition = definition
        }
    }

    private func setTail(definition: EqualizerDefinition?, sampleRate: Double) {
        let frames = EqualizerResponse.tailFrames(definition, sampleRate: sampleRate)
        setTail(frames: frames, sampleRate: sampleRate)
    }
}

private nonisolated enum EqualizerResponse {
    static func tailFrames(_ definition: EqualizerDefinition?, sampleRate: Double) -> Int {
        definition?.directives.reduce(0) { frames, directive in
            switch directive {
            case .graphic(let curve):
                let flat = curve.points.dropFirst().allSatisfy { $0.gainDB == curve.points.first?.gainDB }
                return frames + (flat ? 0 : GraphicEqualizerImpulseResponse.tapCount - 1)
            case .convolution(let asset): return frames + max(0, (asset.channels.first?.count ?? 0) - 1)
            case .stereo(.delay(let delay), _):
                return frames + Int(min(Double(EqualizerStereoDelay.maximumSampleCount), delay.frames(at: sampleRate)))
            default: return frames
            }
        } ?? 0
    }

    static func make(definition: EqualizerDefinition?, sampleRate: Double, frequencies: [Double]) throws -> [Double] {
        guard let definition else { return Array(repeating: 0, count: frequencies.count) }
        let tail = tailFrames(definition, sampleRate: sampleRate)
        // Long delays and cascaded convolution can exceed an interactive preview's time window.
        guard tail < 65_536 else { return [] }
        let processor = try ParametricEqualizerProcessor.prepare(definition: definition, sampleRate: sampleRate)
        let length = min(65_536, tail + 4_096)
        func render(impulse: Float) -> (left: [Float], right: [Float]) {
            var input = [Float](repeating: 0, count: length), left = input
            var right = input
            input[0] = impulse
            processor.process(inputLeft: input, inputRight: input, leftOutput: &left, rightOutput: &right, frameCount: length)
            return (left, right)
        }
        // Copy can add a DC offset, so subtract the response to a silent input.
        let hasCopy = definition.directives.contains {
            if case .stereo(.copy, _) = $0 { return true }
            return false
        }
        let baseline = hasCopy ? render(impulse: 0) : nil
        if hasCopy { processor.reset() }
        var (left, right) = render(impulse: 1)
        if let baseline {
            for index in left.indices {
                left[index] -= baseline.left[index]
                right[index] -= baseline.right[index]
            }
        }
        return frequencies.map { frequency in
            guard frequency.isFinite, (0...sampleRate / 2).contains(frequency) else { return .nan }
            let angle = -2 * Double.pi * frequency / sampleRate, real = cos(angle)
            let imaginary = sin(angle)
            func magnitude(_ samples: [Float]) -> Double {
                var sumReal = 0.0, sumImaginary = 0.0
                for tap in samples.reversed() {
                    let nextReal = sumReal * real - sumImaginary * imaginary + Double(tap)
                    sumImaginary = sumReal * imaginary + sumImaginary * real
                    sumReal = nextReal
                }
                return hypot(sumReal, sumImaginary)
            }
            let response = hypot(magnitude(left), magnitude(right)) / sqrt(2)
            return 20 * log10(max(response, 1e-12))
        }
    }
}
