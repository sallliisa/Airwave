import AudioToolbox
import AVFoundation
import Foundation
import os

nonisolated final class AirwaveSpatialAudioUnit: EffectAudioUnit<SpatialProcessor> {
    static let presetDidChange = Notification.Name("AirwaveSpatialPresetDidChange")

    enum BundledPreset: String, CaseIterable {
        case neutral, room, stage

        var title: String { rawValue.capitalized }
        var libraryName: String { title + "SH1.0" }

        var url: URL? {
            Bundle(for: AirwaveSpatialAudioUnit.self).url(forResource: libraryName, withExtension: "wav")
        }

        func waveform() throws -> Data {
            guard let url else { throw EffectError.missingPreset(libraryName) }
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
    }

    private enum Preset {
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
            } else {
                return nil
            }
        }

        var document: [String: Any] {
            switch self {
            case .none: [StateKey.noPreset: true]
            case .bundled(let preset): [StateKey.bundledPreset: preset.rawValue]
            case .imported(let name, let wav): [StateKey.presetName: name, StateKey.impulseResponse: wav]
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
                guard let url = preset.url else { throw EffectError.missingPreset(preset.title) }
                decoded = try WAVLoader.load(from: url)
            case .imported(_, let data):
                decoded = try WAVLoader.load(data: data)
            }
            return try SpatialProcessor(wav: decoded, sampleRate: sampleRate, layout: layout)
        }
    }

    private struct State {
        var preset: Preset = .bundled(.neutral)
        var userPreset: AUAudioUnitPreset?
        var resources: RenderResources<SpatialProcessor>?
    }

    private enum StateKey {
        static let bundledPreset = "AirwaveSpatial.bundledPreset"
        static let presetName = "AirwaveSpatial.presetName"
        static let impulseResponse = "AirwaveSpatial.impulseResponse"
        static let bypass = "AirwaveSpatial.bypass"
        static let noPreset = "AirwaveSpatial.noPreset"
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    @objc convenience init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = []) throws {
        try self.init(componentDescription: componentDescription, options: options,
                      presetStore: NativeUserPresetStore(effect: "Spatial"))
    }

    init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions = [],
         presetStore: NativeUserPresetStore) throws {
        try super.init(componentDescription: componentDescription, options: options,
                       store: presetStore, formatError: .spatialFormat,
                       maximumInputChannels: SpatialInputLayout.maximumChannelCount)
        if let url = BundledPreset.neutral.url, let header = try? WAVLoader.headerInfo(from: url) {
            setTail(frames: max(0, header.frameCount - 1), sampleRate: header.sampleRate)
        }
    }

    override var channelCapabilities: [NSNumber]? {
        (1...SpatialInputLayout.maximumChannelCount).flatMap { [NSNumber(value: $0), 2] }
    }
    override var canProcessInPlace: Bool { inputBus.format.channelCount == outputBus.format.channelCount }
    override var latency: TimeInterval { 0 }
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
        let preset = state.withLockUnchecked { $0.preset }
        if case .none = preset { throw EffectError.invalidPreset }
        try updatingUserPresets {
            try presetStore.save(userPreset, state: preset.document)
        }
    }

    override func deleteUserPreset(_ userPreset: AUAudioUnitPreset) throws {
        try updatingUserPresets {
            try presetStore.delete(userPreset)
            state.withLockUnchecked { current in
                if current.userPreset?.name == userPreset.name { current.userPreset = nil }
            }
            NotificationCenter.default.post(name: Self.presetDidChange, object: self)
        }
    }

    func renameUserPreset(_ preset: AUAudioUnitPreset, to name: String) throws {
        let selected = selectedUserPreset(in: [preset]) != nil
        let wav = selected ? try state.withLockUnchecked { try $0.preset.waveform() } : nil
        try updatingUserPresets {
            try presetStore.rename(preset, to: name)
            if let wav {
                state.withLockUnchecked { current in
                    current.preset = .imported(name: preset.name, wav: wav)
                    current.userPreset = preset
                }
            }
            NotificationCenter.default.post(name: Self.presetDidChange, object: self)
        }
    }

    override var currentPreset: AUAudioUnitPreset? {
        get { selectedUserPreset(in: userPresets) }
        set {
            guard let preset = newValue else { return }
            if preset.number < 0 {
                try? useUserPreset(preset)
            } else if BundledPreset.allCases.indices.contains(preset.number) {
                try? useBundledPreset(BundledPreset.allCases[preset.number])
            }
        }
    }

    override var fullState: [String: Any]? {
        get {
            let preset = state.withLockUnchecked { $0.preset }
            var snapshot = super.fullState ?? [:]
            snapshot[StateKey.bypass] = shouldBypassEffect
            snapshot[StateKey.bundledPreset] = nil
            snapshot[StateKey.presetName] = nil
            snapshot[StateKey.impulseResponse] = nil
            snapshot[StateKey.noPreset] = nil
            snapshot.merge(preset.document) { _, presetValue in presetValue }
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

    var presetName: String? {
        state.withLockUnchecked { current in
            switch current.preset {
            case .none: nil
            case .bundled(let preset): preset.libraryName
            case .imported(let name, _): name
            }
        }
    }

    func useBundledPreset(_ preset: BundledPreset) throws {
        try selectPreset(.bundled(preset))
    }

    func useUserPreset(_ preset: AUAudioUnitPreset) throws {
        let document = try presetState(for: preset)
        guard let saved = Preset(document: document) else { throw EffectError.invalidPreset }
        let selection = Preset.imported(name: preset.name, wav: try saved.waveform())
        try selectPreset(selection, userPreset: preset)
    }

    func selectedUserPreset(in saved: [AUAudioUnitPreset]) -> AUAudioUnitPreset? {
        let (selected, reference) = state.withLockUnchecked { ($0.preset, $0.userPreset) }
        if let reference, let preset = saved.first(where: { $0.number == reference.number && $0.name == reference.name }) {
            return preset
        }
        guard !saved.isEmpty, let wav = try? selected.waveform() else { return nil }
        func matches(_ preset: AUAudioUnitPreset) -> Bool {
            guard let document = try? presetState(for: preset), let stored = Preset(document: document) else { return false }
            return (try? stored.waveform()) == wav
        }
        switch selected {
        case .none: return nil
        case .bundled(let bundled):
            return saved.first(where: { $0.name == bundled.libraryName && matches($0) }) ?? saved.first(where: matches)
        case .imported(let name, _):
            return saved.first(where: { $0.name == name && matches($0) })
        }
    }

    func importPreset(from url: URL) throws {
        let hasAccess = url.startAccessingSecurityScopedResource()
        defer { if hasAccess { url.stopAccessingSecurityScopedResource() } }

        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let wav = try file.read(upToCount: WAVLoader.maximumFileSize + 1), !wav.isEmpty else {
            throw WAVError.emptyFile
        }
        guard wav.count <= WAVLoader.maximumFileSize else { throw WAVError.fileTooLarge }
        let baseName = url.deletingPathExtension().lastPathComponent
        seedBundledPresets()
        try updatingUserPresets {
            try selectPreset(.imported(name: baseName, wav: wav), remember: true)
        }
    }

    private func selectPreset(_ preset: Preset, userPreset: AUAudioUnitPreset? = nil, remember: Bool = false) throws {
        try state.withLockUnchecked { current in
            guard let layout = current.resources?.layout ?? SpatialInputLayout(format: inputBus.format) else {
                throw EffectError.spatialFormat
            }
            let sampleRate = current.resources?.sampleRate ?? outputBus.format.sampleRate
            let processor = try preset.prepare(sampleRate: sampleRate, layout: layout)
            if remember, case .imported(let name, let wav) = preset {
                let saved = try presetStore.insert(named: name) { Preset.imported(name: $0, wav: wav).document }
                current.preset = .imported(name: saved.name, wav: wav)
                current.userPreset = saved
            } else {
                current.preset = preset
                current.userPreset = userPreset
            }
            current.resources?.publish(processor)
            setTail(frames: processor?.tailFrames ?? 0, sampleRate: sampleRate)
        }
        NotificationCenter.default.post(name: Self.presetDidChange, object: self)
    }

    override func shouldChange(to format: AVAudioFormat, for bus: AUAudioUnitBus) -> Bool {
        Self.supportsPCM(format)
            && (bus === inputBus ? SpatialInputLayout(format: format) != nil : format.channelCount == 2)
            && super.shouldChange(to: format, for: bus)
    }

    override func allocateRenderResources() throws {
        let input = inputBus.format
        let output = outputBus.format
        guard Self.supportsPCM(input), Self.supportsPCM(output), output.channelCount == 2,
              input.sampleRate == output.sampleRate, let layout = SpatialInputLayout(format: input) else {
            throw EffectError.spatialFormat
        }

        let maxFrames = Int(maximumFramesToRender)
        guard (1...65_536).contains(maxFrames) else {
            throw EffectError.unsupportedFrameCount
        }
        try super.allocateRenderResources()
        do {
            try state.withLockUnchecked { current in
                let processor = try current.preset.prepare(sampleRate: output.sampleRate, layout: layout)
                let resources = RenderResources<SpatialProcessor>(
                    processor: processor, layout: layout, sampleRate: output.sampleRate, maxFrames: maxFrames,
                    inputInterleaved: input.isInterleaved, outputInterleaved: output.isInterleaved,
                    channels: layout.channelCount, transition: .warmup(frames: 512, fade: 128), downmix: layout.downmix
                )
                current.resources = resources
                setTail(frames: processor?.tailFrames ?? 0, sampleRate: output.sampleRate)
                renderAccess.resources.store(Unmanaged.passUnretained(resources).toOpaque(), ordering: .releasing)
            }
        } catch {
            setRenderResourcesAllocated(false)
            throw error
        }
    }

    override func deallocateRenderResources() {
        state.withLockUnchecked { current in
            // The host stops rendering before deallocation.
            renderAccess.resources.store(nil, ordering: .releasing)
            current.resources = nil
        }
        super.deallocateRenderResources()
    }
}
