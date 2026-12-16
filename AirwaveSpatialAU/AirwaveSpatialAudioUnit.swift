import AVFoundation
import os

nonisolated struct SpatialState {
    var preset: AirwaveSpatialAudioUnit.Preset = .bundled(.neutral)
    var userPreset: AUAudioUnitPreset?
}

nonisolated final class AirwaveSpatialAudioUnit: EffectAudioUnit<SpatialProcessor, SpatialState>, EditableEffect {
    static let presetDidChange = Notification.Name("AirwaveSpatialPresetDidChange")
    enum BundledPreset: String, CaseIterable {
        case neutral, room, stage
        var libraryName: String { rawValue.capitalized + "SH1.0" }
        var url: URL? { Bundle(for: AirwaveSpatialAudioUnit.self).url(forResource: libraryName, withExtension: "wav") }
        func waveform() throws -> Data {
            guard let url else { throw EffectError.missingPreset(libraryName) }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
    }

    enum Preset {
        case none
        case bundled(BundledPreset)
        case imported(name: String, wav: Data)
        init?(document: [String: Any]) {
            if document[StateKey.noPreset] as? Bool == true {
                self = .none
            } else if let wav = document[StateKey.impulseResponse] as? Data,
                      let name = document[StateKey.presetName] as? String,
                      !wav.isEmpty, wav.count <= WAVLoader.maximumFileSize {
                self = .imported(name: name, wav: wav)
            } else if let name = document[StateKey.bundledPreset] as? String,
                      let preset = BundledPreset(rawValue: name) {
                self = .bundled(preset)
            } else { return nil }
        }
        var document: [String: Any] {
            switch self {
            case .none: [StateKey.noPreset: true]
            case .bundled(let preset): [StateKey.bundledPreset: preset.rawValue]
            case .imported(let name, let wav): [StateKey.presetName: name, StateKey.impulseResponse: wav]
            }
        }
        var name: String? {
            switch self {
            case .none: nil
            case .bundled(let preset): preset.libraryName
            case .imported(let name, _): name
            }
        }
        func waveform() throws -> Data {
            switch self {
            case .none: throw EffectError.invalidPreset
            case .bundled(let bundled): return try bundled.waveform()
            case .imported(_, let wav): return wav
            }
        }
        func prepare(sampleRate: Double, layout: SpatialInputLayout) throws -> SpatialProcessor? {
            let decoded: WAVData
            switch self {
            case .none: return nil
            case .bundled(let preset):
                guard let url = preset.url else { throw EffectError.missingPreset(preset.rawValue.capitalized) }
                decoded = try WAVLoader.load(from: url)
            case .imported(_, let data): decoded = try WAVLoader.load(data: data)
            }
            return try SpatialProcessor(wav: decoded, sampleRate: sampleRate, layout: layout)
        }
    }

    private enum StateKey {
        static let bundledPreset = "AirwaveSpatial.bundledPreset", presetName = "AirwaveSpatial.presetName"
        static let impulseResponse = "AirwaveSpatial.impulseResponse", bypass = "AirwaveSpatial.bypass"
        static let noPreset = "AirwaveSpatial.noPreset"
    }

    @objc convenience init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try self.init(componentDescription: componentDescription, options: options,
                      presetStore: NativeUserPresetStore(effect: "Spatial"))
    }

    init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = [],
         presetStore: NativeUserPresetStore) throws {
        try super.init(componentDescription: componentDescription, options: options,
                       store: presetStore, event: Self.presetDidChange, formatError: .spatialFormat,
                       initialState: SpatialState(), maximumInputChannels: SpatialInputLayout.maximumChannelCount,
                       inputLayout: SpatialInputLayout.init(format:))
        if let url = BundledPreset.neutral.url, let file = try? WAVLoader.open(url) {
            setTail(frames: max(0, Int(file.length) - 1), sampleRate: file.processingFormat.sampleRate)
        }
    }

    override var channelCapabilities: [NSNumber]? {
        (1...SpatialInputLayout.maximumChannelCount).flatMap { [NSNumber(value: $0), 2] }
    }
    override var canProcessInPlace: Bool { inputBus.format.channelCount == outputBus.format.channelCount }
    @objc dynamic override var userPresets: [AUAudioUnitPreset] {
        seedBundledPresets()
        return presetStore.presets
    }

    private func seedBundledPresets() {
        try? presetStore.seedDefaults({
            try BundledPreset.allCases.map { bundled in
                let preset = Preset.imported(name: bundled.libraryName, wav: try bundled.waveform())
                return (bundled.libraryName, preset.document)
            }
        }, matches: { expected, saved in
            guard let expectedWAV = expected[StateKey.impulseResponse] as? Data,
                  let preset = Preset(document: saved) else { return false }
            return (try? preset.waveform()) == expectedWAV
        })
    }

    override func saveUserPreset(_ userPreset: AUAudioUnitPreset) throws {
        let preset = state.withLockUnchecked { $0.value.preset }
        if case .none = preset { throw EffectError.invalidPreset }
        try changePreset(updatingLibrary: true) { try presetStore.save(userPreset, state: preset.document) }
    }

    override func deleteUserPreset(_ userPreset: AUAudioUnitPreset) throws {
        try changePreset(updatingLibrary: true) {
            try presetStore.delete(userPreset)
            state.withLockUnchecked { current in
                if current.value.userPreset?.name == userPreset.name { current.value.userPreset = nil }
            }
        }
    }

    func renameUserPreset(_ preset: AUAudioUnitPreset, to name: String) throws {
        let selected = selectedUserPreset(in: [preset]) != nil
        let wav = selected ? try state.withLockUnchecked { try $0.value.preset.waveform() } : nil
        try changePreset(updatingLibrary: true) {
            try presetStore.rename(preset, to: name)
            if let wav {
                state.withLockUnchecked { current in
                    current.value.preset = .imported(name: preset.name, wav: wav)
                    current.value.userPreset = preset
                }
            }
        }
    }

    override var currentPreset: AUAudioUnitPreset? {
        get { selectedUserPreset(in: userPresets) }
        set {
            guard let preset = newValue else { return }
            if preset.number < 0 {
                try? useUserPreset(preset)
            } else if BundledPreset.allCases.indices.contains(preset.number) {
                try? selectPreset(.bundled(BundledPreset.allCases[preset.number]))
            }
        }
    }

    override var fullState: [String: Any]? {
        get {
            let preset = state.withLockUnchecked { $0.value.preset }
            var snapshot = super.fullState ?? [:]
            snapshot[StateKey.bypass] = shouldBypassEffect
            let document = preset.document
            for key in [StateKey.bundledPreset, StateKey.presetName, StateKey.impulseResponse, StateKey.noPreset] {
                snapshot[key] = document[key]
            }
            return snapshot
        }
        set {
            super.fullState = newValue
            shouldBypassEffect = newValue?[StateKey.bypass] as? Bool ?? false
            let preset = newValue.flatMap(Preset.init(document:)) ?? .bundled(.neutral)
            do { try selectPreset(preset) }
            catch { try? selectPreset(.bundled(.neutral)) }
        }
    }
    var presetName: String? { state.withLockUnchecked { $0.value.preset.name } }
    func useUserPreset(_ preset: AUAudioUnitPreset) throws {
        let document = try presetState(for: preset)
        guard let saved = Preset(document: document) else { throw EffectError.invalidPreset }
        let selection = Preset.imported(name: preset.name, wav: try saved.waveform())
        try selectPreset(selection, userPreset: preset)
    }

    func selectedUserPreset(in saved: [AUAudioUnitPreset]) -> AUAudioUnitPreset? {
        let (selected, reference) = state.withLockUnchecked { ($0.value.preset, $0.value.userPreset) }
        if let reference, let preset = saved.first(where: { $0.number == reference.number && $0.name == reference.name }) {
            return preset
        }
        guard !saved.isEmpty, let wav = try? selected.waveform() else { return nil }
        func matches(_ preset: AUAudioUnitPreset) -> Bool {
            guard let document = try? presetState(for: preset), let stored = Preset(document: document) else { return false }
            return (try? stored.waveform()) == wav
        }
        if let named = saved.first(where: { $0.name == selected.name && matches($0) }) { return named }
        if case .bundled = selected { return saved.first(where: matches) }
        return nil
    }

    func importPreset(from url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let wav = try file.read(upToCount: WAVLoader.maximumFileSize + 1), !wav.isEmpty else { throw WAVError.emptyFile }
        guard wav.count <= WAVLoader.maximumFileSize else { throw WAVError.fileTooLarge }
        let baseName = url.deletingPathExtension().lastPathComponent
        seedBundledPresets()
        try selectPreset(.imported(name: baseName, wav: wav), remember: true)
    }

    private func selectPreset(_ preset: Preset, userPreset: AUAudioUnitPreset? = nil, remember: Bool = false) throws {
        try changePreset(updatingLibrary: remember) {
            try state.withLockUnchecked { current in
                guard let layout = current.resources?.layout ?? SpatialInputLayout(format: inputBus.format) else {
                    throw EffectError.spatialFormat
                }
                let sampleRate = current.resources?.sampleRate ?? outputBus.format.sampleRate
                let processor = try preset.prepare(sampleRate: sampleRate, layout: layout)
                if remember, case .imported(let name, let wav) = preset {
                    let saved = try presetStore.insert(named: name) { Preset.imported(name: $0, wav: wav).document }
                    current.value.preset = .imported(name: saved.name, wav: wav)
                    current.value.userPreset = saved
                } else {
                    current.value.preset = preset
                    current.value.userPreset = userPreset
                }
                current.resources?.publish(processor)
                setTail(frames: processor?.tailFrames ?? 0, sampleRate: sampleRate)
            }
        }
    }

    override func allocateRenderResources() throws {
        try allocateResources(fadeFrames: { _ in 128 }, warmupFrames: 512, downmix: \.downmix) { current, layout, rate in
            let processor = try current.preset.prepare(sampleRate: rate, layout: layout)
            setTail(frames: processor?.tailFrames ?? 0, sampleRate: rate)
            return processor
        }
    }
}
