import AVFoundation
import Synchronization

enum EffectError: LocalizedError {
    case incompatibleBuses, invalidFormat, invalidState
    var errorDescription: String? {
        switch self {
        case .incompatibleBuses: "This Audio Unit needs a single stereo input and output."
        case .invalidFormat: "This output's audio format is unavailable."
        case .invalidState: "The saved Audio Unit settings could not be restored."
        }
    }
}

struct EffectCatalog {
    typealias Instantiate = @MainActor (ComponentID) async throws -> AUAudioUnit
    static let systemInstantiate: Instantiate = { id in
        try await AUAudioUnit.instantiate(with: id.description, options: [])
    }
    var list: @MainActor () -> [EffectComponent] = { EffectCatalog.discover() }
    var instantiate: Instantiate = EffectCatalog.systemInstantiate
    @MainActor static func discover() -> [EffectComponent] {
        let manager = AVAudioUnitComponentManager.shared()
        var effects: [ComponentID: EffectComponent] = [:]
        for type in [kAudioUnitType_Effect, kAudioUnitType_MusicEffect] {
            var filter = AudioComponentDescription()
            filter.componentType = type
            for component in manager.components(matching: filter) {
                let id = ComponentID(component.audioComponentDescription), prefix = component.manufacturerName + ": "
                let name = component.name.hasPrefix(prefix) ? String(component.name.dropFirst(prefix.count)) : component.name
                let author = id.manufacturerDisplayName(fallback: component.manufacturerName)
                effects[id] = EffectComponent(id: id, name: name, manufacturer: author)
            }
        }
        return effects.values.sorted {
            ($0.name + " " + $0.manufacturer).localizedStandardCompare($1.name + " " + $1.manufacturer) == .orderedAscending
        }
    }
}

final class LiveEffect {
    let unit: AUAudioUnit, stage: EffectRenderStage
    let headroomSampleRate: Double?
    @MainActor var reportedRenderFailure = false
    @MainActor static func load(_ slot: EffectSlot, sampleRate: Double, maximumFrames: UInt32,
        spatialLayout: InputLayout? = nil, equalizerOutput: (uid: String, name: String, channelCount: Int?)? = nil,
        instantiate: EffectCatalog.Instantiate = EffectCatalog.systemInstantiate) async throws -> LiveEffect {
        let unit = try await instantiate(slot.component)
        try Task.checkCancellation()
        let preparation = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try PreparedEffect(effect: LiveEffect(unit, slot: slot, sampleRate: sampleRate, maximumFrames: maximumFrames,
                spatialLayout: spatialLayout, equalizerOutput: equalizerOutput))
        }
        return try await withTaskCancellationHandler {
            let effect = try await preparation.value.effect
            try Task.checkCancellation()
            if slot.migrationIssue != nil {
                guard let restored = unit.fullStateForDocument, !PresetDocument.hasSelection(restored, for: slot.component)
                else { throw EffectError.invalidState }
            }
            return effect
        } onCancel: { preparation.cancel() }
    }

    // The worker exclusively owns the Audio Unit until its render resources are ready.
    private struct PreparedEffect: @unchecked Sendable {
        let effect: LiveEffect
    }
    private init(_ unit: AUAudioUnit, slot: EffectSlot, sampleRate: Double, maximumFrames: UInt32,
        spatialLayout: InputLayout?, equalizerOutput: (uid: String, name: String, channelCount: Int?)?) throws {
        guard unit.inputBusses.count == 1, unit.outputBusses.count == 1 else { throw EffectError.incompatibleBuses }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2) else {
            throw EffectError.invalidFormat
        }
        var state: [String: Any]?
        if slot.migrationIssue != nil {
            state = PresetDocument.emptyState(for: slot.component)
        } else if let data = slot.state {
            guard let document = try PlistFile.dictionary(data) else { throw EffectError.invalidState }
            state = document
        }
        if slot.component == .airwaveEqualizer, let equalizerOutput {
            let previousContext = try EqualizerAUState(state).context
            let context = EqualizerAUState.OutputContext(deviceName: equalizerOutput.name, deviceUID: equalizerOutput.uid,
                inputChannelCount: equalizerOutput.channelCount ?? previousContext?.inputChannelCount ?? 2)
            state = EqualizerAUState.settingOutputContext(context, in: state)
        }
        if slot.component != .airwaveEqualizer, let state { unit.fullStateForDocument = state }
        var inputFormat = format
        if slot.component == .airwaveSpatial, let spatialLayout {
            guard let multichannel = spatialLayout.audioFormat(sampleRate: sampleRate) else { throw EffectError.invalidFormat }
            inputFormat = multichannel
        }
        try unit.inputBusses[0].setFormat(inputFormat)
        try unit.outputBusses[0].setFormat(format)
        unit.maximumFramesToRender = maximumFrames
        unit.inputBusses[0].isEnabled = true
        if slot.component == .airwaveEqualizer, let state { unit.fullStateForDocument = state }
        try unit.allocateRenderResources()
        self.unit = unit
        headroomSampleRate = slot.component.isBuiltIn ? sampleRate : nil
        stage = EffectRenderStage(render: unit.renderBlock, maximumFrames: maximumFrames,
                                  inputChannelCount: Int(inputFormat.channelCount))
    }

    func changedState(for slot: EffectSlot) throws -> Data? {
        guard let state = unit.fullStateForDocument,
              slot.migrationIssue == nil || PresetDocument.hasSelection(state, for: slot.component) else { return nil }
        let data = try PlistFile.encode(state)
        return data == slot.state ? nil : data
    }
    deinit { unit.deallocateRenderResources() }
}

final class EffectRenderStage {
    private struct Input {
        var left, right: UnsafePointer<Float>?
        var channels: UnsafePointer<UnsafePointer<Float>?>?
        var frames: UInt32 = 0
        var sampleTime: Float64?
    }

    private let renderBlock: AURenderBlock, pullInput: AURenderPullInputBlock
    private let input: UnsafeMutablePointer<Input>, output: UnsafeMutableAudioBufferListPointer
    private let storage: UnsafeMutablePointer<Float>, maximumFrames: UInt32
    let inputChannelCount: Int
    let failure = Atomic<OSStatus>(noErr)
    init(render: @escaping AURenderBlock, maximumFrames: UInt32, inputChannelCount: Int = 2) {
        renderBlock = render
        self.maximumFrames = maximumFrames
        self.inputChannelCount = inputChannelCount
        input = .allocate(capacity: 1)
        input.initialize(to: Input())
        output = AudioBufferList.allocate(maximumBuffers: 2)
        storage = .allocate(capacity: Int(maximumFrames) * (2 + inputChannelCount))
        let pullStorage = storage + 2 * Int(maximumFrames), input = self.input
        pullInput = { _, time, frames, bus, bufferList in
            let sourceBlock = input.pointee
            guard bus == 0, let left = sourceBlock.left, let right = sourceBlock.right else {
                return kAudioUnitErr_InvalidElement
            }
            var offset = 0
            if time.pointee.mFlags.contains(.sampleTimeValid), let start = sourceBlock.sampleTime {
                let delta = time.pointee.mSampleTime - start
                guard delta >= 0, delta <= Double(sourceBlock.frames), let amount = Int(exactly: delta) else {
                    return kAudioUnitErr_TooManyFramesToProcess
                }
                offset = amount
            }
            guard Int(frames) + offset <= Int(sourceBlock.frames) else { return kAudioUnitErr_TooManyFramesToProcess }
            let destination = UnsafeMutableAudioBufferListPointer(bufferList)
            guard destination.count == inputChannelCount else { return kAudioUnitErr_FormatNotSupported }
            let byteCount = Int(frames) * MemoryLayout<Float>.size
            for index in 0..<inputChannelCount {
                let channel = sourceBlock.channels.map { $0[index] } ?? (index == 0 ? left : right)
                guard let source = channel?.advanced(by: offset) else { return kAudioUnitErr_FormatNotSupported }
                if destination[index].mData == nil {
                    destination[index].mData = UnsafeMutableRawPointer(pullStorage.advanced(by: index * Int(maximumFrames)))
                } else if destination[index].mDataByteSize < byteCount { return kAudioUnitErr_TooManyFramesToProcess }
                if let data = destination[index].mData, data != UnsafeRawPointer(source) {
                    data.copyMemory(from: source, byteCount: byteCount)
                }
                destination[index].mDataByteSize = UInt32(byteCount)
                destination[index].mNumberChannels = 1
            }
            return noErr
        }
    }

    func process(_ time: UnsafePointer<AudioTimeStamp>, left: UnsafePointer<Float>,
        right: UnsafePointer<Float>, frames: UInt32, captured: UnsafeBufferPointer<UnsafePointer<Float>?>? = nil
    ) -> (UnsafePointer<Float>, UnsafePointer<Float>)? {
        guard frames <= maximumFrames, failure.load(ordering: .relaxed) == noErr else { return nil }
        if inputChannelCount != 2, captured?.count != inputChannelCount || captured?.baseAddress == nil {
            failure.store(kAudioUnitErr_FormatNotSupported, ordering: .relaxed)
            return nil
        }
        let channels = inputChannelCount == 2 ? nil : captured?.baseAddress
        let sampleTime = time.pointee.mFlags.contains(.sampleTimeValid) ? time.pointee.mSampleTime : nil
        input.pointee = Input(left: left, right: right, channels: channels, frames: frames, sampleTime: sampleTime)
        let rightOutput = storage.advanced(by: Int(maximumFrames)), bytes = frames * UInt32(MemoryLayout<Float>.size)
        output.count = 2
        output[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: storage)
        output[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: bytes, mData: rightOutput)
        var flags: AudioUnitRenderActionFlags = []
        let status = renderBlock(&flags, time, frames, 0, output.unsafeMutablePointer, pullInput)
        guard status == noErr else {
            failure.store(status, ordering: .relaxed)
            return nil
        }
        if flags.contains(.unitRenderAction_OutputIsSilence) {
            memset(storage, 0, Int(bytes))
            memset(rightOutput, 0, Int(bytes))
            return (UnsafePointer(storage), UnsafePointer(rightOutput))
        }
        guard output.count == 2, output[0].mNumberChannels == 1, output[1].mNumberChannels == 1,
              output[0].mDataByteSize >= bytes, output[1].mDataByteSize >= bytes,
              let renderedLeft = output[0].mData?.assumingMemoryBound(to: Float.self),
              let renderedRight = output[1].mData?.assumingMemoryBound(to: Float.self) else {
            failure.store(kAudioUnitErr_FormatNotSupported, ordering: .relaxed)
            return nil
        }
        return (UnsafePointer(renderedLeft), UnsafePointer(renderedRight))
    }

    deinit {
        output.unsafeMutablePointer.deallocate()
        storage.deallocate()
        input.deinitialize(count: 1)
        input.deallocate()
    }
}

// The control thread owns the references. The HAL callback holds a reader
// count until it finishes with its snapshot, so it never frees an Audio Unit.
final class RenderChain {
    private final class Snapshot {
        let effects: [LiveEffect]
        init(_ effects: [LiveEffect]) { self.effects = effects }
    }

    private let current = Atomic<UnsafeRawPointer?>(nil)
    private var active: Snapshot?
    var hasEffects: Bool { active != nil }
    private let readers = Atomic<Int>(0)
    private var retired: [Snapshot] = []
    private var outputHeadroom = ProcessedOutputHeadroom()
    let callbacks = Atomic<UInt64>(0)
    func replace(with effects: [LiveEffect]) {
        if (active?.effects ?? []).elementsEqual(effects, by: { $0 === $1 }) { return }
        if let active { retired.append(active) }
        active = effects.isEmpty ? nil : Snapshot(effects)
        let next = active.map { UnsafeRawPointer(Unmanaged.passUnretained($0).toOpaque()) }
        current.store(next, ordering: .sequentiallyConsistent)
        reclaim()
    }

    func reclaim() {
        guard readers.load(ordering: .sequentiallyConsistent) == 0 else { return }
        retired.removeAll(keepingCapacity: true)
    }

    func render(_ time: UnsafePointer<AudioTimeStamp>, _ captured: UnsafeBufferPointer<UnsafePointer<Float>?>?,
        _ inputLeft: UnsafePointer<Float>, _ inputRight: UnsafePointer<Float>,
        _ outputLeft: UnsafeMutablePointer<Float>, _ outputRight: UnsafeMutablePointer<Float>, _ frames: UInt32) {
        _ = readers.wrappingAdd(1, ordering: .sequentiallyConsistent)
        defer {
            _ = readers.wrappingSubtract(1, ordering: .sequentiallyConsistent)
            _ = callbacks.wrappingAdd(1, ordering: .relaxed)
        }
        var left = inputLeft, right = inputRight
        var processedRate: Double?
        let bytes = Int(frames) * MemoryLayout<Float>.size
        if let pointer = current.load(ordering: .sequentiallyConsistent) {
            let snapshot = Unmanaged<Snapshot>.fromOpaque(pointer).takeUnretainedValue()
            for (index, effect) in snapshot.effects.enumerated() {
                if let result = effect.stage.process(time, left: left, right: right, frames: frames,
                                                     captured: index == 0 ? captured : nil) {
                    // The built-in AUs copy dry audio verbatim. For surround,
                    // Spatial and the capture bridge use the same stereo fold-down.
                    // Compare buffers so a remote editor can bypass without a control call.
                    if let rate = effect.headroomSampleRate, processedRate == nil,
                       memcmp(result.0, left, bytes) != 0 || memcmp(result.1, right, bytes) != 0 {
                        processedRate = rate
                    }
                    (left, right) = result
                }
            }
        }
        memmove(outputLeft, left, bytes)
        memmove(outputRight, right, bytes)
        outputHeadroom.apply(left: outputLeft, right: outputRight, frames: Int(frames), sampleRate: processedRate)
    }
}

private extension InputLayout {
    func audioFormat(sampleRate: Double) -> AVAudioFormat? {
        let layout = AudioChannelLayout.allocate(maximumDescriptions: channels.count)
        defer { layout.unsafeMutablePointer.deallocate() }
        layout.unsafeMutablePointer.pointee.mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions
        layout.unsafeMutablePointer.pointee.mChannelBitmap = []
        layout.count = channels.count
        for (index, speaker) in channels.enumerated() {
            layout[index] = AudioChannelDescription(mChannelLabel: speaker.rawValue, mChannelFlags: [], mCoordinates: (0, 0, 0))
        }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, interleaved: false,
                             channelLayout: AVAudioChannelLayout(layout: layout.unsafePointer))
    }
}
