import AudioToolbox
import AVFoundation
import Foundation
import os

nonisolated struct EqualizerPresetSummary: Equatable, Sendable {
    let name: String
    let preampDB: Double
    let filterCount: Int
}

nonisolated final class EqualizerAudioUnit: EffectAudioUnit<ParametricEqualizerState> {
    static let presetDidChange = Notification.Name("EqualizerPresetDidChange")
    private static let logger = os.Logger(subsystem: AirwaveLog.subsystem, category: "Equalizer Audio Unit")

    // Hosts persist array indices as preset numbers. Append new presets at the end.
    private static let factoryNames = [
        "Bass Booster", "Bass Reducer", "Treble Booster", "Treble Reducer", "Vocal Booster"
    ]

    private struct Selection {
        var preset: EqualizerAUState.Preset
        let definition: EqualizerDefinition

        init(preset: EqualizerAUState.Preset) throws {
            self.preset = preset
            if let legacy = preset.legacyText {
                let source = legacy.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
                    .map { $0.prefix(while: { $0 != "#" }) }.joined(separator: "\n")
                guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    throw EffectError.preset("Enter an Equalizer APO preset.")
                }
                definition = try EqualizerAPOParser.parse(
                    data: Data(source.utf8), filename: preset.filename, allowDeferred: false
                )
            } else {
                definition = try EqualizerConfigFiles.parseManagedDefinition(data: preset.data, filename: preset.filename)
            }
        }

        init(preset: EqualizerAUState.Preset, definition: EqualizerDefinition) {
            self.preset = preset
            self.definition = definition
        }

        static func pasted(name: String, text: String) throws -> Selection {
            let preset = EqualizerAUState.Preset(name: name, filename: "Preset.txt", data: Data(text.utf8))
            do {
                return try Selection(preset: preset)
            } catch {
                if let priorFormat = try? Selection(preset: EqualizerAUState.Preset(name: preset.name, legacyText: text)) {
                    return priorFormat
                }
                throw error
            }
        }

        func resolve(sampleRate: Double, context: EqualizerAUState.OutputContext?) throws -> EqualizerDefinition {
            guard let program = definition.program else { return definition }
            let resolved = try program.resolve(context: EqualizerConfigContext(
                sampleRate: sampleRate,
                inputChannelCount: context?.inputChannelCount ?? 2,
                deviceName: context?.deviceName ?? "",
                deviceUID: context?.deviceUID ?? ""
            ))
            return EqualizerDefinition(directives: resolved.directives, sourceLocations: definition.sourceLocations)
        }
    }

    private struct State {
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
                       store: userPresetStore, formatError: .equalizerFormat)
    }

    override var channelCapabilities: [NSNumber]? { [2, 2] }
    override var canProcessInPlace: Bool { true }

    override var factoryPresets: [AUAudioUnitPreset]? {
        Self.factoryNames.enumerated().map { AUAudioUnitPreset(name: $0.element, number: $0.offset) }
    }

    @objc dynamic override var currentPreset: AUAudioUnitPreset? {
        get {
            guard let preset = state.withLockUnchecked({ $0.selection?.preset }) else { return nil }
            if let number = preset.userPresetNumber {
                return AUAudioUnitPreset(name: preset.name, number: number)
            }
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
        try updatingUserPresets { try presetStore.save(userPreset, state: document) }
        notifyPresetChange()
    }

    override func deleteUserPreset(_ userPreset: AUAudioUnitPreset) throws {
        try updatingUserPresets {
            try presetStore.delete(userPreset)
            state.withLockUnchecked { current in
                guard current.selection?.preset.userPresetNumber == userPreset.number,
                      current.selection?.preset.name == userPreset.name else { return }
                current.selection?.preset.userPresetNumber = nil
            }
        }
        notifyPresetChange()
    }

    func renameUserPreset(_ userPreset: AUAudioUnitPreset, to name: String) throws {
        let previousName = userPreset.name
        let previousNumber = userPreset.number
        try updatingUserPresets {
            try presetStore.rename(userPreset, to: name)
            state.withLockUnchecked { current in
                guard var selection = current.selection, selection.preset.userPresetNumber == previousNumber,
                      selection.preset.name == previousName else { return }
                selection.preset = selection.preset.named(userPreset.name)
                selection.preset.userPresetNumber = userPreset.number
                current.selection = selection
            }
        }
        notifyPresetChange()
    }

    func selectPreset(_ preset: AUAudioUnitPreset) throws {
        if preset.number >= 0 {
            try selectFactoryPreset(number: preset.number)
        } else {
            let document = try EqualizerAUState(presetState(for: preset))
            guard var selection = document.preset?.named(preset.name) else {
                throw EffectError.preset("This Equalizer preset is unavailable.")
            }
            selection.userPresetNumber = preset.number
            try select(Selection(preset: selection), source: .editor)
            notifyPresetChange()
        }
    }

    func selectFactoryPreset(number: Int) throws {
        guard Self.factoryNames.indices.contains(number) else {
            throw EffectError.preset("This Equalizer preset is unavailable.")
        }
        let name = Self.factoryNames[number]
        guard let url = Bundle(for: Self.self).url(forResource: name, withExtension: "txt") else {
            throw EffectError.preset("The \(name) preset is missing from Airwave.")
        }
        let data = try EqualizerConfigFiles.readFile(at: url, limit: EqualizerAPOParser.maximumDataSize)
        let preset = EqualizerAUState.Preset(name: name, filename: url.lastPathComponent, data: data,
                                              factoryPresetNumber: number)
        try select(Selection(preset: preset), source: .editor)
        notifyPresetChange()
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
                let selection = try document.preset.map(Selection.init(preset:))
                try select(selection, source: .document(document.context))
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
            let directives = (current.definition ?? selection.definition).directives
            let preamp = directives.reduce(0.0) { gain, directive in
                if case .preamp(let value) = directive { return gain + value }
                return gain
            }
            let count = directives.count { directive in
                switch directive {
                case .parametric(let filter): filter.isEnabled
                case .graphic, .convolution, .iir: true
                default: false
                }
            }
            return EqualizerPresetSummary(name: selection.preset.name, preampDB: preamp, filterCount: count)
        }
    }

    func applyPreset(name: String, text: String, remember: Bool = false) throws {
        try selectImported(Selection.pasted(name: name, text: text), remember: remember)
    }

    func importPreset(from url: URL, remember: Bool = false) throws {
        let selection: Selection
        if EqualizerConfigFiles.isArchive(url) {
            let data = try EqualizerConfigFiles.readFile(at: url, limit: EqualizerConfigFiles.maximumArchiveSize)
            let preset = EqualizerAUState.Preset(name: url.deletingPathExtension().lastPathComponent,
                                                 filename: url.lastPathComponent, data: data)
            selection = try Selection(preset: preset)
        } else {
            do {
                let prepared = try EqualizerConfigFiles.prepareImport(url)
                let preset = EqualizerAUState.Preset(name: (prepared.filename as NSString).deletingPathExtension,
                                                     filename: prepared.filename, data: prepared.data)
                selection = Selection(preset: preset, definition: prepared.definition)
            } catch {
                guard url.pathExtension.caseInsensitiveCompare("txt") == .orderedSame,
                      let data = try? EqualizerConfigFiles.readFile(at: url, limit: EqualizerAPOParser.maximumDataSize),
                      let text = String(data: data, encoding: .utf8),
                      let priorFormat = try? Selection.pasted(name: url.deletingPathExtension().lastPathComponent,
                                                              text: text),
                      priorFormat.preset.legacyText != nil else { throw error }
                selection = priorFormat
            }
        }
        try selectImported(selection, remember: remember)
    }

    private func selectImported(_ selection: Selection, remember: Bool) throws {
        if remember {
            try updatingUserPresets { try select(selection, source: .imported) }
        } else {
            try select(selection, source: .editor)
        }
        notifyPresetChange()
    }

    func clearPreset() throws {
        try select(nil, source: .editor)
        notifyPresetChange()
    }

    func responseDB(frequencies: [Double]) throws -> [Double] {
        let snapshot = state.withLockUnchecked { ($0.selection, $0.context, $0.resources?.sampleRate ?? outputBus.format.sampleRate) }
        return try EqualizerResponse.make(
            definition: snapshot.0?.resolve(sampleRate: snapshot.2, context: snapshot.1),
            sampleRate: snapshot.2,
            frequencies: frequencies
        )
    }

    override func shouldChange(to format: AVAudioFormat, for bus: AUAudioUnitBus) -> Bool {
        Self.supports(format) && super.shouldChange(to: format, for: bus)
    }

    override func allocateRenderResources() throws {
        let input = inputBus.format
        let output = outputBus.format
        guard Self.supports(input), Self.supports(output), input.sampleRate == output.sampleRate else {
            throw EffectError.equalizerFormat
        }
        let maxFrames = Int(maximumFramesToRender)
        guard (1...65_536).contains(maxFrames) else { throw EffectError.unsupportedFrameCount }

        try super.allocateRenderResources()
        do {
            try state.withLockUnchecked { current in
                let definition = try current.selection?.resolve(sampleRate: output.sampleRate, context: current.context)
                let processor = try Self.prepare(definition: definition, sampleRate: output.sampleRate)
                let fade = output.sampleRate * ParametricEqualizerProcessor.crossfadeDurationSeconds
                let resources = RenderResources<ParametricEqualizerState>(
                    processor: processor, layout: (), sampleRate: output.sampleRate, maxFrames: maxFrames,
                    inputInterleaved: input.isInterleaved, outputInterleaved: output.isInterleaved,
                    channels: 2, transition: .immediateFade(frames: max(1, Int(fade.rounded())))
                )
                current.definition = definition
                current.resources = resources
                setTail(definition: definition, sampleRate: output.sampleRate)
                renderAccess.resources.store(Unmanaged.passUnretained(resources).toOpaque(), ordering: .releasing)
            }
        } catch {
            super.deallocateRenderResources()
            throw error
        }
        notifyPresetChange()
    }

    override func deallocateRenderResources() {
        state.withLockUnchecked { current in
            renderAccess.resources.store(nil, ordering: .releasing)
            current.resources = nil
        }
        super.deallocateRenderResources()
    }

    private enum SelectionSource {
        case editor
        case imported
        case document(EqualizerAUState.OutputContext?)
    }

    private func select(_ selection: Selection?, source: SelectionSource) throws {
        try state.withLockUnchecked { current in
            var selection = selection
            let context: EqualizerAUState.OutputContext?
            switch source {
            case .editor, .imported: context = current.context
            case .document(let restored): context = restored
            }
            let sampleRate = current.resources?.sampleRate ?? outputBus.format.sampleRate
            let definition: EqualizerDefinition?
            if case .document = source, current.resources == nil {
                // Hosts can restore a document before negotiating a sample rate.
                definition = try? selection?.resolve(sampleRate: sampleRate, context: context)
            } else {
                definition = try selection?.resolve(sampleRate: sampleRate, context: context)
                let processor = try Self.prepare(definition: definition, sampleRate: sampleRate)
                if case .imported = source, var selected = selection {
                    let saved = try presetStore.insert(named: selected.preset.name) { name in
                        EqualizerAUState.document(preset: selected.preset.named(name), context: nil)
                    }
                    selected.preset = selected.preset.named(saved.name)
                    selected.preset.userPresetNumber = saved.number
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

    private static func prepare(definition: EqualizerDefinition?, sampleRate: Double) throws -> ParametricEqualizerState? {
        guard let definition else { return nil }
        do {
            return try ParametricEqualizerProcessor.prepare(definition: definition, sampleRate: sampleRate)
        } catch let error as ParametricEqualizerPreparationError {
            let line: Int?
            switch error {
            case .invalidFilter(let index, _):
                let filters = definition.filters.filter(\.isEnabled)
                line = filters.indices.contains(index) ? filters[index].sourceLine : nil
            case .invalidGraphicCurve(let sourceLine), .invalidStereoOperation(let sourceLine, _):
                line = sourceLine
            default:
                line = nil
            }
            if let line, definition.sourceLocations.indices.contains(line - 1) {
                let source = definition.sourceLocations[line - 1]
                throw EffectError.preset("\(source.filename), line \(source.lineNumber): \(error.localizedDescription)")
            }
            if let line {
                throw EffectError.preset("Line \(line): \(error.localizedDescription)")
            }
            throw error
        }
    }

    private func notifyPresetChange() {
        NotificationCenter.default.post(name: Self.presetDidChange, object: self)
    }

    private func setTail(definition: EqualizerDefinition?, sampleRate: Double) {
        let frames = EqualizerResponse.tailFrames(definition, sampleRate: sampleRate)
        setTail(frames: frames, sampleRate: sampleRate)
    }

    private static func supports(_ format: AVAudioFormat) -> Bool {
        supportsPCM(format) && format.channelCount == 2
    }
}

private nonisolated enum EqualizerResponse {
    static func tailFrames(_ definition: EqualizerDefinition?, sampleRate: Double) -> Int {
        definition?.directives.reduce(0) { frames, directive in
            switch directive {
            case .graphic(let curve):
                let flat = curve.points.dropFirst().allSatisfy { $0.gainDB == curve.points.first?.gainDB }
                return frames + (flat ? 0 : GraphicEqualizerImpulseResponse.tapCount - 1)
            case .convolution(let asset):
                return frames + max(0, (asset.channels.first?.count ?? 0) - 1)
            case .stereo(.delay(let delay), _):
                let samples: Double
                switch delay {
                case .milliseconds(let value): samples = sampleRate * value / 1_000
                case .samples(let value): samples = value
                }
                return frames + Int(min(Double(EqualizerStereoDelay.maximumSampleCount), samples.rounded()))
            default:
                return frames
            }
        } ?? 0
    }

    static func make(definition: EqualizerDefinition?, sampleRate: Double, frequencies: [Double]) throws -> [Double] {
        guard let definition else { return Array(repeating: 0, count: frequencies.count) }
        let tail = tailFrames(definition, sampleRate: sampleRate)
        // Long delays and cascaded convolution can exceed an interactive preview's time window.
        guard tail < 65_536 else { return [] }
        let processor = try ParametricEqualizerProcessor.prepare(definition: definition, sampleRate: sampleRate)
        let length = min(65_536, max(4_096, tail + 4_096))
        var input = [Float](repeating: 0, count: length)
        input[0] = 1
        var left = [Float](repeating: 0, count: length)
        var right = left
        // Copy can add a DC offset, so subtract the response to a silent input.
        let hasCopy = definition.directives.contains {
            if case .stereo(.copy, _) = $0 { return true }
            return false
        }
        var baselineLeft: [Float] = []
        var baselineRight: [Float] = []
        if hasCopy {
            let silent = [Float](repeating: 0, count: length)
            baselineLeft = silent
            baselineRight = silent
            render(processor, input: silent, left: &baselineLeft, right: &baselineRight)
            processor.reset()
        }
        render(processor, input: input, left: &left, right: &right)
        if hasCopy {
            for index in input.indices {
                left[index] -= baselineLeft[index]
                right[index] -= baselineRight[index]
            }
        }
        return frequencies.map { frequency in
            guard frequency.isFinite, (0...sampleRate / 2).contains(frequency) else { return .nan }
            let angle = -2 * Double.pi * frequency / sampleRate
            let real = cos(angle)
            let imaginary = sin(angle)
            func magnitude(_ samples: [Float]) -> Double {
                var sumReal = 0.0
                var sumImaginary = 0.0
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

    private static func render(_ processor: ParametricEqualizerState, input: [Float],
                               left: inout [Float], right: inout [Float]) {
        input.withUnsafeBufferPointer { impulse in
            left.withUnsafeMutableBufferPointer { left in
                right.withUnsafeMutableBufferPointer { right in
                    processor.process(inputLeft: impulse.baseAddress!, inputRight: impulse.baseAddress!,
                                      leftOutput: left.baseAddress!, rightOutput: right.baseAddress!,
                                      frameCount: impulse.count)
                }
            }
        }
    }
}
