import AVFoundation
import os
import Synchronization

nonisolated protocol RenderProcessor: AnyObject {
    associatedtype Layout
    func reset()
    func process(input: UnsafePointer<Float>, channelStride: Int, leftOutput: UnsafeMutablePointer<Float>,
                 rightOutput: UnsafeMutablePointer<Float>, frameCount: Int)
}

nonisolated final class RenderAccess<Processor: RenderProcessor> {
    let resources = Atomic<UnsafeMutableRawPointer?>(nil), bypass = Atomic<Bool>(false)
    let shouldReset = Atomic<Bool>(false)
    var renderBlock: AUInternalRenderBlock {
        { [self] flags, timestamp, count, bus, output, _, pullInput in
            guard bus == 0 else { return kAudioUnitErr_InvalidElement }
            guard let address = resources.load(ordering: .acquiring) else { return kAudioUnitErr_Uninitialized }
            guard let pullInput else { return kAudioUnitErr_NoConnection }
            let renderer = Unmanaged<RenderResources<Processor>>.fromOpaque(address).takeUnretainedValue()
            if shouldReset.exchange(false, ordering: .acquiringAndReleasing) { renderer.reset() }
            return renderer.render(flags: flags, timestamp: timestamp, frameCount: count, output: output,
                                   bypass: bypass.load(ordering: .relaxed), pullInput: pullInput)
        }
    }
}

nonisolated final class RenderResources<Processor: RenderProcessor> {
    typealias Downmix = (_ input: UnsafePointer<Float>, _ output: UnsafeMutablePointer<Float>,
                         _ channelStride: Int, _ frames: Int) -> Void
    private struct PresetUpdate {
        var incoming, retired: Processor?
    }
    let layout: Processor.Layout, sampleRate: Double
    private let maxFrames: Int
    private let inputInterleaved, outputInterleaved: Bool
    private let channels: Int, downmix: Downmix?
    private let fadeFrames, presetWarmupFrames: Int
    private var immediateFade: Bool { presetWarmupFrames == 0 }
    private let update = OSAllocatedUnfairLock(uncheckedState: PresetUpdate())
    private let hasPendingPreset = Atomic<Bool>(false)
    private var processor, previousProcessor: Processor?
    private var transitionRemaining = 0
    private var bypassAmount: Float?
    private let inputList: UnsafeMutableAudioBufferListPointer, input: UnsafeMutablePointer<Float>
    private let interleavedInput, downmixStorage: UnsafeMutablePointer<Float>?
    private let wet, previousWet, outputStorage: UnsafeMutablePointer<Float>
    init(processor: Processor?, layout: Processor.Layout, sampleRate: Double, maxFrames: Int,
         inputInterleaved: Bool, outputInterleaved: Bool, channels: Int, fadeFrames: Int, warmupFrames: Int = 0,
         downmix: Downmix? = nil) {
        self.fadeFrames = fadeFrames
        self.presetWarmupFrames = warmupFrames
        self.channels = channels
        self.downmix = downmix
        self.processor = processor
        self.layout = layout
        self.sampleRate = sampleRate
        self.maxFrames = maxFrames
        self.inputInterleaved = inputInterleaved
        self.outputInterleaved = outputInterleaved
        inputList = AudioBufferList.allocate(maximumBuffers: inputInterleaved ? 1 : channels)
        let samples = channels * maxFrames, extraInput = inputInterleaved ? samples : 0
        let extraMix = downmix == nil ? 0 : 2 * maxFrames
        input = .allocate(capacity: samples + extraInput + extraMix + 6 * maxFrames)
        interleavedInput = inputInterleaved ? input + samples : nil
        downmixStorage = downmix == nil ? nil : input + samples + extraInput
        wet = input + samples + extraInput + extraMix
        previousWet = wet + 2 * maxFrames
        outputStorage = previousWet + 2 * maxFrames
    }

    deinit {
        inputList.unsafeMutablePointer.deallocate()
        input.deallocate()
    }

    func publish(_ processor: Processor?) {
        update.withLockUnchecked {
            $0.incoming = processor
            $0.retired = nil
            hasPendingPreset.store(true, ordering: .releasing)
        }
    }

    func reset() {
        processor?.reset()
        if immediateFade { previousProcessor?.reset() }
        transitionRemaining = 0
        bypassAmount = nil
    }

    func render(flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount: AUAudioFrameCount, output: UnsafeMutablePointer<AudioBufferList>, bypass: Bool,
        pullInput: AURenderPullInputBlock) -> AUAudioUnitStatus {
        let frames = Int(frameCount)
        guard frames <= maxFrames else { return kAudioUnitErr_TooManyFramesToProcess }
        guard frames > 0 else { return noErr }
        let outputList = UnsafeMutableAudioBufferListPointer(output)
        guard prepareOutput(outputList, frames: frames) else { return kAudioUnitErr_InvalidPropertyValue }
        prepareInput(frames: frames)
        var inputFlags = flags.pointee
        inputFlags.remove(.unitRenderAction_OutputIsSilence)
        let status = pullInput(&inputFlags, timestamp, frameCount, 0, inputList.unsafeMutablePointer)
        guard status == noErr else { return status }
        guard readInput(frames: frames, silent: inputFlags.contains(.unitRenderAction_OutputIsSilence)) else {
            return kAudioUnitErr_InvalidPropertyValue
        }
        adoptPendingPreset()
        func process(_ stage: Processor?, into output: UnsafeMutablePointer<Float>) {
            stage?.process(input: input, channelStride: maxFrames, leftOutput: output,
                           rightOutput: output + maxFrames, frameCount: frames)
        }
        process(processor, into: wet)
        if transitionRemaining > 0 { process(previousProcessor, into: previousWet) }
        writeOutput(outputList, frames: frames, bypass: bypass)
        flags.pointee.remove(.unitRenderAction_OutputIsSilence)
        return noErr
    }

    private func adoptPendingPreset() {
        guard transitionRemaining == 0, hasPendingPreset.load(ordering: .acquiring) else { return }
        _ = update.withLockIfAvailableUnchecked { slot in
            // Keep the previous processor alive until control can release it.
            slot.retired = previousProcessor
            previousProcessor = processor
            processor = slot.incoming
            slot.incoming = nil
            hasPendingPreset.store(false, ordering: .relaxed)
            if previousProcessor != nil || processor != nil {
                transitionRemaining = (processor == nil ? 0 : presetWarmupFrames) + fadeFrames
            }
        }
    }

    private func prepareInput(frames: Int) {
        let channelBytes = UInt32(frames * MemoryLayout<Float>.stride), width = inputInterleaved ? channels : 1
        inputList.unsafeMutablePointer.pointee.mNumberBuffers = UInt32(channels / width)
        for index in inputList.indices {
            inputList[index] = AudioBuffer(mNumberChannels: UInt32(width), mDataByteSize: UInt32(width) * channelBytes,
                                           mData: interleavedInput ?? input + index * maxFrames)
        }
    }

    private func readInput(frames: Int, silent: Bool) -> Bool {
        let width = inputInterleaved ? channels : 1
        guard silent || inputList.count == channels / width else { return false }
        for channel in 0..<channels {
            let destination = input + channel * maxFrames
            if silent {
                destination.update(repeating: 0, count: frames)
                continue
            }
            let buffer = inputList[channel / width]
            guard buffer.mNumberChannels == width, buffer.mDataByteSize >= width * frames * MemoryLayout<Float>.stride,
                  let source = buffer.mData?.assumingMemoryBound(to: Float.self) else { return false }
            if inputInterleaved {
                for frame in 0..<frames { destination[frame] = source[width * frame + channel] }
            } else if source != destination { memmove(destination, source, frames * MemoryLayout<Float>.stride) }
        }
        return true
    }

    private func prepareOutput(_ list: UnsafeMutableAudioBufferListPointer, frames: Int) -> Bool {
        guard list.count == (outputInterleaved ? 1 : 2) else { return false }
        let channels: UInt32 = outputInterleaved ? 2 : 1
        let byteCount = UInt32(frames * MemoryLayout<Float>.stride) * channels
        for index in list.indices {
            var buffer = list[index]
            guard buffer.mNumberChannels == channels else { return false }
            if buffer.mData == nil {
                buffer.mData = UnsafeMutableRawPointer(outputStorage + index * maxFrames)
            } else if buffer.mDataByteSize < byteCount { return false }
            buffer.mDataByteSize = byteCount
            list[index] = buffer
        }
        return true
    }

    private func writeOutput(_ output: UnsafeMutableAudioBufferListPointer, frames: Int, bypass: Bool) {
        let outputLeft = output[0].mData!.assumingMemoryBound(to: Float.self)
        let outputRight = outputInterleaved ? outputLeft + 1 : output[1].mData!.assumingMemoryBound(to: Float.self)
        let stride = outputInterleaved ? 2 : 1, fadeStep = 1 / Float(fadeFrames)
        var amount = bypassAmount ?? (bypass ? 1 : 0)
        let dry = downmixStorage ?? input, current = processor == nil ? dry : wet
        let previous = previousProcessor == nil ? dry : previousWet
        if (bypass || amount > 0 || processor == nil || (transitionRemaining > 0 && previousProcessor == nil)),
           let downmix, let downmixStorage { downmix(input, downmixStorage, maxFrames, frames) }
        let emptyEqualizer = immediateFade && processor == nil
        if transitionRemaining == 0, emptyEqualizer || amount == (bypass ? 1 : 0) {
            let source = bypass ? dry : current
            if outputInterleaved {
                for i in 0..<frames {
                    outputLeft[2 * i] = source[i]
                    outputRight[2 * i] = source[maxFrames + i]
                }
            } else {
                outputLeft.update(from: source, count: frames)
                outputRight.update(from: source + maxFrames, count: frames)
            }
            bypassAmount = bypass ? 1 : 0
            return
        }
        for frame in 0..<frames {
            let transitioning = transitionRemaining > 0
            let elapsed = fadeFrames - transitionRemaining + (immediateFade ? 1 : 0)
            let progress = Float(max(0, elapsed)) * fadeStep
            if transitioning { transitionRemaining -= 1 }
            amount = bypass ? min(1, amount + fadeStep) : max(0, amount - fadeStep)
            let bypassGain = amount
            func mix(_ index: Int) -> Float {
                if bypassGain == 1 { return dry[index] }
                let sample = transitioning ? previous[index] * (1 - progress) + current[index] * progress : current[index]
                return bypassGain == 0 ? sample : sample * (1 - bypassGain) + dry[index] * bypassGain
            }
            outputLeft[stride * frame] = mix(frame)
            outputRight[stride * frame] = mix(maxFrames + frame)
        }
        bypassAmount = amount
    }
}

nonisolated protocol EffectState {
    associatedtype Processor: RenderProcessor
    var resources: RenderResources<Processor>? { get set }
}

nonisolated class EffectAudioUnit<Processor: RenderProcessor>: AUAudioUnit {
    let inputBus, outputBus: AUAudioUnitBus
    let presetStore: NativeUserPresetStore
    private let presetEvent: Notification.Name
    private let formatError: EffectError
    private let inputLayout: (AVAudioFormat) -> Processor.Layout?
    private let renderAccess = RenderAccess<Processor>(), tail = Atomic<UInt64>(0)
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!
    init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions,
         store: NativeUserPresetStore, event: Notification.Name, formatError: EffectError, maximumInputChannels: Int? = nil,
         inputLayout: @escaping (AVAudioFormat) -> Processor.Layout?) throws {
        presetEvent = event
        self.formatError = formatError
        self.inputLayout = inputLayout
        presetStore = store
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else { throw formatError }
        inputBus = try AUAudioUnitBus(format: format)
        outputBus = try AUAudioUnitBus(format: format)
        if let maximumInputChannels {
            inputBus.maximumChannelCount = AUAudioChannelCount(maximumInputChannels)
            outputBus.supportedChannelCounts = [2]
        }
        try super.init(componentDescription: componentDescription, options: options)
        inputs = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        outputs = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
    }
    deinit { renderAccess.resources.store(nil, ordering: .releasing) }
    override var inputBusses: AUAudioUnitBusArray { inputs }
    override var outputBusses: AUAudioUnitBusArray { outputs }
    override var tailTime: TimeInterval { Double(bitPattern: tail.load(ordering: .relaxed)) }
    override var supportsUserPresets: Bool { true }
    override var userPresets: [AUAudioUnitPreset] { presetStore.presets }
    override func presetState(for userPreset: AUAudioUnitPreset) throws -> [String: Any] {
        try presetStore.state(for: userPreset)
    }
    final func changePreset(updatingLibrary: Bool, _ update: () throws -> Void) throws {
        if updatingLibrary { willChangeValue(forKey: "userPresets") }
        defer { if updatingLibrary { didChangeValue(forKey: "userPresets") } }
        try update()
        notifyPresetChange()
    }
    final func notifyPresetChange() { NotificationCenter.default.post(name: presetEvent, object: self) }
    @objc dynamic override var shouldBypassEffect: Bool {
        get { renderAccess.bypass.load(ordering: .relaxed) }
        set { renderAccess.bypass.store(newValue, ordering: .relaxed) }
    }

    override func reset() {
        super.reset()
        renderAccess.shouldReset.store(true, ordering: .releasing)
    }
    override var internalRenderBlock: AUInternalRenderBlock { renderAccess.renderBlock }
    override func shouldChange(to format: AVAudioFormat, for bus: AUAudioUnitBus) -> Bool {
        Self.supportsPCM(format) && (bus === inputBus ? inputLayout(format) != nil : format.channelCount == 2)
            && super.shouldChange(to: format, for: bus)
    }

    final func allocateResources<State: EffectState>(
        _ state: OSAllocatedUnfairLock<State>, fadeFrames: (Double) -> Int, warmupFrames: Int = 0,
        downmix: (Processor.Layout) -> RenderResources<Processor>.Downmix? = { _ in nil },
        prepare: (inout State, Processor.Layout, Double) throws -> Processor?) throws where State.Processor == Processor {
        let input = inputBus.format, output = outputBus.format
        guard Self.supportsPCM(input), Self.supportsPCM(output), output.channelCount == 2,
              input.sampleRate == output.sampleRate, let layout = inputLayout(input) else { throw formatError }
        let frames = Int(maximumFramesToRender)
        guard (1...65_536).contains(frames) else { throw EffectError.unsupportedFrameCount }
        try super.allocateRenderResources()
        do {
            try state.withLockUnchecked { current in
                let processor = try prepare(&current, layout, output.sampleRate)
                let resources = RenderResources(
                    processor: processor, layout: layout, sampleRate: output.sampleRate, maxFrames: frames,
                    inputInterleaved: input.isInterleaved, outputInterleaved: output.isInterleaved,
                    channels: Int(input.channelCount), fadeFrames: fadeFrames(output.sampleRate),
                    warmupFrames: warmupFrames, downmix: downmix(layout))
                current.resources = resources
                renderAccess.resources.store(Unmanaged.passUnretained(resources).toOpaque(), ordering: .releasing)
            }
        } catch {
            super.deallocateRenderResources()
            throw error
        }
    }

    // The host stops rendering before deallocation.
    final func releaseResources<State: EffectState>(_ state: OSAllocatedUnfairLock<State>) where State.Processor == Processor {
        state.withLockUnchecked {
            renderAccess.resources.store(nil, ordering: .releasing)
            $0.resources = nil
        }
        super.deallocateRenderResources()
    }

    private static func supportsPCM(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32 && format.sampleRate.isFinite && format.sampleRate > 0
    }
    final func setTail(frames: Int, sampleRate: Double) {
        tail.store((Double(frames) / sampleRate).bitPattern, ordering: .relaxed)
    }
}

nonisolated enum EffectError: LocalizedError, CustomNSError {
    case spatialFormat, equalizerFormat
    case preset(String)
    case unsupportedFrameCount
    case missingPreset(String)
    case invalidPreset
    static let errorDomain = NSOSStatusErrorDomain
    var errorCode: Int {
        switch self {
        case .spatialFormat, .equalizerFormat: Int(kAudioUnitErr_FormatNotSupported)
        case .unsupportedFrameCount: Int(kAudioUnitErr_TooManyFramesToProcess)
        case .missingPreset: Int(kAudioUnitErr_FailedInitialization)
        case .invalidPreset, .preset: Int(kAudioUnitErr_InvalidPropertyValue)
        }
    }

    var errorDescription: String? {
        switch self {
        case .equalizerFormat: "Equalizer requires stereo 32-bit floating-point audio at a matching sample rate."
        case .preset(let reason): reason
        case .spatialFormat: "Airwave Spatial requires 32-bit floating-point input and stereo output at the same sample rate."
        case .unsupportedFrameCount: "The host requested an unsupported render buffer size."
        case .missingPreset(let name): "The bundled \(name) preset is missing."
        case .invalidPreset: "This preset does not contain a Spatial impulse response."
        }
    }
}
