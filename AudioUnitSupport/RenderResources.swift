import AudioToolbox
import AVFoundation
import Foundation
import os
import Synchronization

nonisolated protocol RenderProcessor: AnyObject {
    associatedtype Layout
    func reset()
    func process(input: UnsafePointer<Float>, channelStride: Int, leftOutput: UnsafeMutablePointer<Float>,
                 rightOutput: UnsafeMutablePointer<Float>, frameCount: Int)
}

nonisolated final class RenderAccess<Processor: RenderProcessor> {
    let resources = Atomic<UnsafeMutableRawPointer?>(nil)
    let bypass = Atomic<Bool>(false)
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

    private struct PresetChange {
        let processor: Processor?
    }

    private struct PresetUpdate {
        var incoming: PresetChange?
        var retired: Processor?
    }

    let layout: Processor.Layout
    let sampleRate: Double
    private let maxFrames: Int
    private let inputInterleaved: Bool
    private let outputInterleaved: Bool
    private let channels: Int
    private let downmix: Downmix?
    private let fadeFrames: Int
    private let presetWarmupFrames: Int
    private var immediateFade: Bool { presetWarmupFrames == 0 }
    private let update = OSAllocatedUnfairLock(uncheckedState: PresetUpdate())
    private let hasPendingPreset = Atomic<Bool>(false)

    private var processor: Processor?
    private var previousProcessor: Processor?
    private var transitionRemaining = 0
    private var bypassAmount: Float?

    private let inputList: UnsafeMutableAudioBufferListPointer
    private let input: UnsafeMutablePointer<Float>
    private let interleavedInput: UnsafeMutablePointer<Float>?
    private let downmixStorage: UnsafeMutablePointer<Float>?
    private let wet: UnsafeMutablePointer<Float>
    private let previousWet: UnsafeMutablePointer<Float>
    private let outputStorage: UnsafeMutablePointer<Float>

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
        input = .allocate(capacity: channels * maxFrames)
        interleavedInput = inputInterleaved ? .allocate(capacity: channels * maxFrames) : nil
        downmixStorage = downmix == nil ? nil : .allocate(capacity: 2 * maxFrames)
        wet = .allocate(capacity: 2 * maxFrames)
        previousWet = .allocate(capacity: 2 * maxFrames)
        outputStorage = .allocate(capacity: 2 * maxFrames)
    }

    deinit {
        inputList.unsafeMutablePointer.deallocate()
        input.deallocate()
        interleavedInput?.deallocate()
        downmixStorage?.deallocate()
        wet.deallocate()
        previousWet.deallocate()
        outputStorage.deallocate()
    }

    func publish(_ processor: Processor?) {
        update.withLockUnchecked {
            $0.incoming = PresetChange(processor: processor)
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

    func render(
        flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
        timestamp: UnsafePointer<AudioTimeStamp>,
        frameCount: AUAudioFrameCount,
        output: UnsafeMutablePointer<AudioBufferList>,
        bypass: Bool,
        pullInput: AURenderPullInputBlock
    ) -> AUAudioUnitStatus {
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
        processor?.process(
            input: input, channelStride: maxFrames,
            leftOutput: wet, rightOutput: wet + maxFrames, frameCount: frames
        )
        if transitionRemaining > 0, let previousProcessor {
            previousProcessor.process(
                input: input, channelStride: maxFrames,
                leftOutput: previousWet, rightOutput: previousWet + maxFrames, frameCount: frames
            )
        }
        writeOutput(outputList, frames: frames, bypass: bypass)
        flags.pointee.remove(.unitRenderAction_OutputIsSilence)
        return noErr
    }

    private func adoptPendingPreset() {
        guard transitionRemaining == 0, hasPendingPreset.load(ordering: .acquiring) else { return }
        _ = update.withLockIfAvailableUnchecked { slot in
            guard let incoming = slot.incoming else { return }
            // Keep the previous processor alive until control can release it.
            slot.retired = previousProcessor
            previousProcessor = processor
            processor = incoming.processor
            slot.incoming = nil
            hasPendingPreset.store(false, ordering: .relaxed)
            if previousProcessor != nil || processor != nil {
                transitionRemaining = (processor == nil ? 0 : presetWarmupFrames) + fadeFrames
            }
        }
    }

    private func prepareInput(frames: Int) {
        let channelBytes = UInt32(frames * MemoryLayout<Float>.stride)
        inputList.unsafeMutablePointer.pointee.mNumberBuffers = inputInterleaved ? 1 : UInt32(channels)
        if let interleavedInput {
            inputList[0] = AudioBuffer(mNumberChannels: UInt32(channels), mDataByteSize: UInt32(channels) * channelBytes,
                                       mData: interleavedInput)
        } else {
            for channel in 0..<channels {
                inputList[channel] = AudioBuffer(mNumberChannels: 1, mDataByteSize: channelBytes,
                                                 mData: input + channel * maxFrames)
            }
        }
    }

    private func readInput(frames: Int, silent: Bool) -> Bool {
        let channelBytes = frames * MemoryLayout<Float>.stride
        if silent {
            for channel in 0..<channels {
                memset(input + channel * maxFrames, 0, channelBytes)
            }
            return true
        }
        if inputInterleaved {
            guard inputList.count == 1, inputList[0].mNumberChannels == channels,
                  inputList[0].mDataByteSize >= channels * channelBytes,
                  let source = inputList[0].mData?.assumingMemoryBound(to: Float.self) else { return false }
            for channel in 0..<channels {
                let destination = input + channel * maxFrames
                for frame in 0..<frames {
                    destination[frame] = source[channels * frame + channel]
                }
            }
        } else {
            guard inputList.count == channels else { return false }
            for channel in 0..<channels {
                let buffer = inputList[channel]
                guard buffer.mNumberChannels == 1, buffer.mDataByteSize >= channelBytes,
                      let source = buffer.mData?.assumingMemoryBound(to: Float.self) else { return false }
                let destination = input + channel * maxFrames
                if source != destination {
                    memmove(destination, source, channelBytes)
                }
            }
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
            } else if buffer.mDataByteSize < byteCount {
                return false
            }
            buffer.mDataByteSize = byteCount
            list[index] = buffer
        }
        return true
    }

    private func writeOutput(_ output: UnsafeMutableAudioBufferListPointer, frames: Int, bypass: Bool) {
        let outputLeft = output[0].mData!.assumingMemoryBound(to: Float.self)
        let outputRight = outputInterleaved ? outputLeft + 1 : output[1].mData!.assumingMemoryBound(to: Float.self)
        let stride = outputInterleaved ? 2 : 1
        let fadeStep = 1 / Float(fadeFrames)
        var amount = bypassAmount ?? (bypass ? 1 : 0)
        let dry = downmixStorage ?? input
        let current = processor == nil ? dry : wet
        let previous = previousProcessor == nil ? dry : previousWet
        if (bypass || amount > 0 || processor == nil || (transitionRemaining > 0 && previousProcessor == nil)),
           let downmix, let downmixStorage {
            downmix(input, downmixStorage, maxFrames, frames)
        }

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
            var left = current[frame]
            var right = current[maxFrames + frame]
            if transitionRemaining > 0 {
                let elapsed = fadeFrames - transitionRemaining + (immediateFade ? 1 : 0)
                let progress = Float(max(0, elapsed)) * fadeStep
                left = previous[frame] * (1 - progress) + left * progress
                right = previous[maxFrames + frame] * (1 - progress) + right * progress
                transitionRemaining -= 1
            }

            amount = bypass ? min(1, amount + fadeStep) : max(0, amount - fadeStep)
            if amount == 1 {
                outputLeft[stride * frame] = dry[frame]
                outputRight[stride * frame] = dry[maxFrames + frame]
            } else if amount == 0 {
                outputLeft[stride * frame] = left
                outputRight[stride * frame] = right
            } else {
                outputLeft[stride * frame] = left * (1 - amount) + dry[frame] * amount
                outputRight[stride * frame] = right * (1 - amount) + dry[maxFrames + frame] * amount
            }
        }
        bypassAmount = amount
    }
}

nonisolated class EffectAudioUnit<Processor: RenderProcessor>: AUAudioUnit {
    let inputBus: AUAudioUnitBus
    let outputBus: AUAudioUnitBus
    let presetStore: NativeUserPresetStore
    private let presetEvent: Notification.Name
    private let formatError: EffectError
    private let inputLayout: (AVAudioFormat) -> Processor.Layout?
    private let renderAccess = RenderAccess<Processor>()
    private let tail = Atomic<UInt64>(0)
    private var inputs: AUAudioUnitBusArray!
    private var outputs: AUAudioUnitBusArray!

    init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions,
         store: NativeUserPresetStore, event: Notification.Name,
         formatError: EffectError, maximumInputChannels: Int? = nil,
         inputLayout: @escaping (AVAudioFormat) -> Processor.Layout?) throws {
        presetEvent = event
        self.formatError = formatError
        self.inputLayout = inputLayout
        presetStore = store
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2) else {
            throw formatError
        }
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

    final func updatingUserPresets(_ update: () throws -> Void) throws {
        willChangeValue(forKey: "userPresets")
        defer { didChangeValue(forKey: "userPresets") }
        try update()
        notifyPresetChange()
    }

    final func notifyPresetChange() {
        NotificationCenter.default.post(name: presetEvent, object: self)
    }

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
        Self.supportsPCM(format)
            && (bus === inputBus ? inputLayout(format) != nil : format.channelCount == 2)
            && super.shouldChange(to: format, for: bus)
    }

    final func allocateResources(_ prepare: (Processor.Layout, Double, Int) throws -> Void) throws {
        let input = inputBus.format
        let output = outputBus.format
        guard Self.supportsPCM(input), Self.supportsPCM(output), output.channelCount == 2,
              input.sampleRate == output.sampleRate, let layout = inputLayout(input) else { throw formatError }
        let frames = Int(maximumFramesToRender)
        guard (1...65_536).contains(frames) else { throw EffectError.unsupportedFrameCount }
        try super.allocateRenderResources()
        do {
            try prepare(layout, output.sampleRate, frames)
        } catch {
            super.deallocateRenderResources()
            throw error
        }
    }

    // Called under the effect's state lock. The host stops rendering before deallocation.
    final func install(_ resources: RenderResources<Processor>?) {
        let address = resources.map { Unmanaged.passUnretained($0).toOpaque() }
        renderAccess.resources.store(address, ordering: .releasing)
    }

    private static func supportsPCM(_ format: AVAudioFormat) -> Bool {
        format.commonFormat == .pcmFormatFloat32
            && format.sampleRate.isFinite && format.sampleRate > 0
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
