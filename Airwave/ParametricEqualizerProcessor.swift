import Accelerate
import Foundation
import os

nonisolated final class ParametricEqualizerState {
    static let maximumFilterCount = 64
    let sampleRate: Double
    private let stages: [EqualizerStereoStage]
    var isUnity: Bool { stages.isEmpty }

    #if DEBUG
    var destructionProbe: ParametricEqualizerProcessor.DestructionProbe?
    #endif

    fileprivate init(sampleRate: Double, stages: [EqualizerStereoStage]) {
        self.sampleRate = sampleRate
        self.stages = stages
    }

    func reset() {
        for stage in stages {
            switch stage {
            case .linear(let filter): filter.reset()
            case .delay(let delay): delay.reset()
            case .convolution(let filter): filter.reset()
            case .iir(let filter): filter.reset()
            case .copy: break
            }
        }
    }

    // BEGIN REALTIME CALLBACK
    func process(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>?,
        leftOutput: UnsafeMutablePointer<Float>,
        rightOutput: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        let firstProcessed: Int
        if case .linear(let head)? = stages.first {
            head.process(
                inputLeft: inputLeft, inputRight: inputRight,
                leftOutput: leftOutput, rightOutput: rightOutput, frameCount: frameCount
            )
            firstProcessed = 1
        } else {
            let right = inputRight ?? inputLeft
            if right != UnsafePointer(rightOutput) {
                memcpy(rightOutput, right, frameCount * MemoryLayout<Float>.size)
            }
            if inputLeft != UnsafePointer(leftOutput) {
                memcpy(leftOutput, inputLeft, frameCount * MemoryLayout<Float>.size)
            }
            firstProcessed = 0
        }

        for index in firstProcessed..<stages.count {
            switch stages[index] {
            case .linear(let filter):
                filter.process(
                    inputLeft: leftOutput, inputRight: rightOutput,
                    leftOutput: leftOutput, rightOutput: rightOutput, frameCount: frameCount
                )
            case .copy(let copy):
                copy.process(left: leftOutput, right: rightOutput, frameCount: frameCount)
            case .delay(let delay):
                delay.process(left: leftOutput, right: rightOutput, frameCount: frameCount)
            case .convolution(let filter):
                filter.process(left: leftOutput, right: rightOutput, frameCount: frameCount)
            case .iir(let filter):
                filter.process(left: leftOutput, right: rightOutput, frameCount: frameCount)
            }
        }
    }
    // END REALTIME CALLBACK
}

nonisolated private enum EqualizerStereoStage {
    case linear(EqualizerStereoFilterStage)
    case copy(EqualizerStereoCopy)
    case delay(EqualizerStereoDelay)
    case convolution(EqualizerStereoConvolver)
    case iir(EqualizerCustomIIRFilter)
}

nonisolated private final class EqualizerStereoFilterStage {
    /// nil when there are no filters; that state only applies the preamp.
    private let setup: vDSP_biquadm_Setup?
    private var leftGain: Float
    private var rightGain: Float
    private let channels: EqualizerStereoChannels
    private let inputPointers: UnsafeMutablePointer<UnsafePointer<Float>>
    private let outputPointers: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    private let graphicFilters: [EqualizerStereoConvolver]

    init(
        channels: EqualizerStereoChannels,
        preampLinear: Double,
        coefficients: [BiquadCoefficients],
        graphicFilters: [EqualizerStereoConvolver] = []
    ) {
        self.channels = channels
        self.leftGain = channels.contains(.left) ? Float(preampLinear) : 1
        self.rightGain = channels.contains(.right) ? Float(preampLinear) : 1
        self.graphicFilters = graphicFilters
        self.inputPointers = UnsafeMutablePointer<UnsafePointer<Float>>.allocate(capacity: 2)
        self.outputPointers = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 2)

        guard !coefficients.isEmpty else {
            self.setup = nil
            return
        }

        // vDSP stores both channels of each section together. An unselected
        // channel gets an identity section. Fold preamp into the first section.
        var flattened = [Double]()
        flattened.reserveCapacity(2 * coefficients.count * 5)
        for (index, coefficient) in coefficients.enumerated() {
            let gain = index == 0 ? preampLinear : 1
            for channel: EqualizerStereoChannels in [.left, .right] {
                guard channels.contains(channel) else {
                    flattened.append(contentsOf: [1, 0, 0, 0, 0])
                    continue
                }
                flattened.append(contentsOf: [coefficient.b0 * gain, coefficient.b1 * gain,
                                              coefficient.b2 * gain, coefficient.a1, coefficient.a2])
            }
        }
        self.setup = flattened.withUnsafeBufferPointer { pointer in
            vDSP_biquadm_CreateSetup(pointer.baseAddress!, vDSP_Length(coefficients.count), 2)
        }
    }

    deinit {
        if let setup { vDSP_biquadm_DestroySetup(setup) }
        inputPointers.deallocate()
        outputPointers.deallocate()
    }

    func reset() {
        if let setup { vDSP_biquadm_ResetState(setup) }
        for filter in graphicFilters { filter.reset() }
    }

    // BEGIN REALTIME CALLBACK
    @inline(__always)
    func process(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>?,
        leftOutput: UnsafeMutablePointer<Float>,
        rightOutput: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }

        // Mono input feeds both channels. Copy it into the right output first so
        // each channel filters in place and channel 0 can never overwrite the
        // buffer channel 1 still has to read.
        let right: UnsafePointer<Float>
        if let inputRight {
            right = inputRight
        } else {
            memcpy(rightOutput, inputLeft, frameCount * MemoryLayout<Float>.size)
            right = UnsafePointer(rightOutput)
        }

        if let setup {
            inputPointers[0] = inputLeft
            inputPointers[1] = right
            outputPointers[0] = leftOutput
            outputPointers[1] = rightOutput
            vDSP_biquadm(setup, inputPointers, 1, outputPointers, 1, vDSP_Length(frameCount))
        } else {
            vDSP_vsmul(inputLeft, 1, &leftGain, leftOutput, 1, vDSP_Length(frameCount))
            vDSP_vsmul(right, 1, &rightGain, rightOutput, 1, vDSP_Length(frameCount))
        }
        for filter in graphicFilters {
            filter.process(left: leftOutput, right: rightOutput, frameCount: frameCount, channels: channels)
        }
    }
    // END REALTIME CALLBACK
}

nonisolated enum ParametricEqualizerPreparationError: Error, Equatable, LocalizedError {
    case invalidSampleRate
    case nonFinitePreamp
    case nonFiniteCoefficients
    case tooManyFilters(Int)
    case invalidFilter(index: Int, error: BiquadCoefficientError)
    case invalidGraphicCurve(line: Int)
    case invalidStereoOperation(line: Int, reason: String)

    var errorDescription: String? {
        switch self {
        case .invalidSampleRate:
            return "Sample rate must be finite and positive."
        case .nonFinitePreamp:
            return "Preamp must produce a finite linear gain."
        case .nonFiniteCoefficients:
            return "Equalizer coefficients must be finite."
        case .tooManyFilters(let count):
            return "Equalizer supports at most \(ParametricEqualizerState.maximumFilterCount) filters; received \(count)."
        case .invalidFilter(let index, let error):
            return "Filter \(index + 1) is invalid: \(error.localizedDescription)"
        case .invalidStereoOperation(_, let reason):
            return reason
        case .invalidGraphicCurve:
            return "GraphicEQ could not produce a finite impulse response."
        }
    }
}

/// Fixed-storage stereo equalizer with non-blocking target publication and bounded crossfades.
nonisolated final class ParametricEqualizerProcessor {
    static let crossfadeDurationSeconds = 0.020
    static let maximumCallbackFrames = 4_096

    let sampleRate: Double
    let maxFramesPerCallback: Int

    private let unityState: ParametricEqualizerState
    private let targetLock = OSAllocatedUnfairLock<ParametricEqualizerState?>(initialState: nil)
    private let retirementLock = OSAllocatedUnfairLock<ParametricEqualizerState?>(initialState: nil)
    private let resetLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let bypassLock = OSAllocatedUnfairLock<Bool>(initialState: true)
    #if DEBUG
    var destructionProbe: DestructionProbe?
    #endif
    private var activeState: ParametricEqualizerState
    private var transitionTo: ParametricEqualizerState?
    private var transitionFrame = 0
    private let transitionLength: Int
    private let oldScratch: UnsafeMutablePointer<Float>
    private let oldRightScratch: UnsafeMutablePointer<Float>
    private let newScratch: UnsafeMutablePointer<Float>
    private let newRightScratch: UnsafeMutablePointer<Float>
    // Render-thread-only hold used when the control-side retirement slot is full.
    // A pending transition waits until the control side drains the slot.
    private var pendingRetirement: ParametricEqualizerState?

    init(sampleRate: Double, maxFramesPerCallback: Int = 4_096) throws {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw ParametricEqualizerPreparationError.invalidSampleRate
        }
        guard maxFramesPerCallback > 0, maxFramesPerCallback <= Self.maximumCallbackFrames else {
            throw ParametricEqualizerPreparationError.tooManyFilters(maxFramesPerCallback)
        }

        self.sampleRate = sampleRate
        self.maxFramesPerCallback = maxFramesPerCallback
        self.unityState = try Self.prepare(definition: nil, sampleRate: sampleRate)
        self.activeState = unityState
        self.transitionLength = max(1, Int((sampleRate * Self.crossfadeDurationSeconds).rounded()))
        self.oldScratch = .allocate(capacity: maxFramesPerCallback)
        self.oldRightScratch = .allocate(capacity: maxFramesPerCallback)
        self.newScratch = .allocate(capacity: maxFramesPerCallback)
        self.newRightScratch = .allocate(capacity: maxFramesPerCallback)
    }

    deinit {
        oldScratch.deallocate()
        oldRightScratch.deallocate()
        newScratch.deallocate()
        newRightScratch.deallocate()
    }

    static func prepare(
        definition: EqualizerDefinition?,
        sampleRate: Double
    ) throws -> ParametricEqualizerState {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw ParametricEqualizerPreparationError.invalidSampleRate
        }

        let compiler = EqualizerStereoCompiler(sampleRate: sampleRate)
        return try compiler.prepare(definition?.directives ?? [])
    }

    func publish(_ state: ParametricEqualizerState) throws {
        guard state.sampleRate == sampleRate else {
            throw ParametricEqualizerPreparationError.invalidSampleRate
        }
        targetLock.withLock { $0 = state }
        if state !== unityState { bypassLock.withLock { $0 = false } }
    }

    var isBypassed: Bool { bypassLock.withLockIfAvailable { $0 } ?? false }

    #if DEBUG
    func withPublicationLockForTesting(_ body: () -> Void) {
        targetLock.withLock { _ in body() }
    }
    /// Keep alive on the state, not on the processor. The probe records the
    /// thread that runs its destruction. The probe must not capture the
    /// object it observes.
    final class DestructionRecorder: @unchecked Sendable {
        struct Event: Sendable { let id: Int; let isAudioThread: Bool; let kind: String }
        private let lock = NSLock()
        private var events: [Event] = []
        func record(id: Int, isAudioThread: Bool, kind: String) {
            lock.lock(); defer { lock.unlock() }
            events.append(Event(id: id, isAudioThread: isAudioThread, kind: kind))
        }
        var snapshot: [Event] { lock.lock(); defer { lock.unlock() }; return events }
        var audioThreadDestructionCount: Int { snapshot.filter(\.isAudioThread).count }
    }
    nonisolated final class DestructionProbe: @unchecked Sendable {
        let id: Int
        let kind: String
        let recorder: DestructionRecorder?
        let audioKey: DispatchSpecificKey<Void>?
        init(id: Int, kind: String, recorder: DestructionRecorder?, audioKey: DispatchSpecificKey<Void>?) {
            self.id = id; self.kind = kind; self.recorder = recorder; self.audioKey = audioKey
        }
        deinit {
            if let recorder, let audioKey {
                recorder.record(id: id, isAudioThread: DispatchQueue.getSpecific(key: audioKey) != nil, kind: kind)
            }
        }
    }
    nonisolated static var destructionAudioKey: DispatchSpecificKey<Void>?
    nonisolated static var destructionRecorder: DestructionRecorder?
    nonisolated static func configureDestructionProbeForTesting(
        audioKey: DispatchSpecificKey<Void>?,
        recorder: DestructionRecorder?
    ) {
        destructionAudioKey = audioKey
        destructionRecorder = recorder
    }
    nonisolated static func makeProbedStateForTesting(
        definition: EqualizerDefinition?,
        sampleRate: Double
    ) throws -> ParametricEqualizerState {
        let state = try prepare(definition: definition, sampleRate: sampleRate)
        attachProbe(to: state)
        return state
    }

    private static func attachProbe(to state: ParametricEqualizerState) {
        state.destructionProbe = DestructionProbe(id: ObjectIdentifier(state).hashValue, kind: "filter",
                                                  recorder: destructionRecorder, audioKey: destructionAudioKey)
    }
    #endif

    @discardableResult
    func setTarget(definition: EqualizerDefinition?) throws -> Bool {
        guard let definition else {
            try publish(unityState)
            return false
        }
        let state = try Self.prepare(definition: definition, sampleRate: sampleRate)
        #if DEBUG
        if !state.isUnity { Self.attachProbe(to: state) }
        #endif
        try publish(state.isUnity ? unityState : state)
        return !state.isUnity
    }

    func reset() {
        resetLock.withLock { $0 = true }
    }

    /// Releases states retired by the render thread. Call from the control thread.
    func drainRetiredStates() {
        retirementLock.withLock { $0 = nil }
    }

    /// Call only after the I/O callback has stopped.
    func cleanupAfterIOStopped() {
        drainRetiredStates()
        pendingRetirement = nil
        activeState = unityState
        transitionTo = nil
        transitionFrame = 0
        bypassLock.withLock { $0 = true }
    }

    // BEGIN REALTIME CALLBACK
    func process(
        inputLeft: UnsafePointer<Float>,
        inputRight: UnsafePointer<Float>?,
        leftOutput: UnsafeMutablePointer<Float>,
        rightOutput: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard frameCount > 0 else { return }
        precondition(frameCount <= maxFramesPerCallback)
        observePublishedTarget()
        applyPendingReset()

        var offset = 0
        while offset < frameCount {
            let left = inputLeft + offset
            let right = inputRight?.advanced(by: offset)
            guard let to = transitionTo else {
                activeState.process(inputLeft: left, inputRight: right, leftOutput: leftOutput + offset,
                                    rightOutput: rightOutput + offset, frameCount: frameCount - offset)
                return
            }

            let segment = min(transitionLength - transitionFrame, frameCount - offset)
            activeState.process(inputLeft: left, inputRight: right, leftOutput: oldScratch,
                         rightOutput: oldRightScratch, frameCount: segment)
            to.process(inputLeft: left, inputRight: right, leftOutput: newScratch,
                       rightOutput: newRightScratch, frameCount: segment)

            for index in 0..<segment {
                let progress = Double(transitionFrame + index + 1) / Double(transitionLength)
                let inverse = 1 - progress
                leftOutput[offset + index] = Float(
                    Double(oldScratch[index]) * inverse + Double(newScratch[index]) * progress
                )
                rightOutput[offset + index] = Float(
                    Double(oldRightScratch[index]) * inverse + Double(newRightScratch[index]) * progress
                )
            }

            transitionFrame += segment
            offset += segment
            if transitionFrame == transitionLength {
                finishTransition(to: to)
            }
        }
    }
    // END REALTIME CALLBACK

    private func observePublishedTarget() {
        guard transitionTo == nil else { return }
        if pendingRetirement != nil {
            retirementLock.withLockIfAvailable { retired in
                if retired == nil { swap(&retired, &pendingRetirement) }
            }
            guard pendingRetirement == nil else { return }
        }
        // Leave superseded targets owned by the publisher until a full ramp can start.
        targetLock.withLockIfAvailable { published in
            if published !== activeState { transitionTo = published }
        }
    }

    private func applyPendingReset() {
        guard let requested = resetLock.withLockIfAvailable({ requested in
            let value = requested
            requested = false
            return value
        }), requested else {
            return
        }
        activeState.reset()
        transitionTo?.reset()
    }

    private func finishTransition(to target: ParametricEqualizerState) {
        pendingRetirement = activeState
        activeState = target
        transitionTo = nil
        transitionFrame = 0
        if target === unityState {
            targetLock.withLockIfAvailable { published in
                guard published === unityState else { return }
                bypassLock.withLockIfAvailable { $0 = true }
            }
        }
        observePublishedTarget()
    }
}

nonisolated private final class EqualizerStereoCompiler {
    private let sampleRate: Double
    private var stages: [EqualizerStereoStage] = []
    private var channels = EqualizerStereoChannels.both
    private var scopes: [EqualizerStereoChannels] = []
    private var preamp = 0.0
    private var coefficients: [BiquadCoefficients] = []
    private var graphicFilters: [EqualizerStereoConvolver] = []
    private var filterCount = 0
    private var delaySamples = 0
    private var impulseFrames = 0

    init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    func prepare(_ directives: [EqualizerDirective]) throws -> ParametricEqualizerState {
        for directive in directives {
            switch directive {
            case .preamp(let gain):
                preamp += gain
            case .parametric(let filter):
                if filter.isEnabled { try add(filter) }
            case .graphic(let curve):
                guard let response = GraphicEqualizerImpulseResponse.make(points: curve.points, sampleRate: sampleRate) else {
                    throw ParametricEqualizerPreparationError.invalidGraphicCurve(line: curve.sourceLine)
                }
                try reserveImpulseFrames(response.count, line: curve.sourceLine)
                guard let filter = EqualizerStereoConvolver(impulseResponse: response) else {
                    throw ParametricEqualizerPreparationError.invalidGraphicCurve(line: curve.sourceLine)
                }
                graphicFilters.append(filter)
            case .stereo(let command, let line):
                try add(command, line: line)
            case .convolution(let asset):
                try add(asset)
            case .iir(let coefficients):
                try flush()
                stages.append(.iir(EqualizerCustomIIRFilter(coefficients, channels: channels)))
            case .enterInclude:
                scopes.append(channels)
            case .leaveInclude:
                if let saved = scopes.popLast(), saved != channels {
                    try flush()
                    channels = saved
                }
            }
        }
        try flush()
        return ParametricEqualizerState(sampleRate: sampleRate, stages: stages)
    }

    private func add(_ filter: EqualizerFilter) throws {
        filterCount += 1
        guard filterCount <= ParametricEqualizerState.maximumFilterCount else {
            throw ParametricEqualizerPreparationError.tooManyFilters(filterCount)
        }
        do {
            coefficients.append(try BiquadCoefficientBuilder.make(
                type: filter.type, gainDB: filter.gainDB, frequencyHz: filter.frequencyHz,
                shape: filter.shape, sampleRate: sampleRate
            ))
        } catch let error as BiquadCoefficientError {
            throw ParametricEqualizerPreparationError.invalidFilter(index: filterCount - 1, error: error)
        }
    }

    private func add(_ command: EqualizerStereoCommand, line: Int) throws {
        if case .channel(let next) = command, next == channels { return }
        try flush()
        switch command {
        case .channel(let next):
            channels = next
        case .copy(let assignments):
            stages.append(.copy(EqualizerStereoCopy(assignments: assignments)))
        case .delay(let amount):
            do {
                let delay = try EqualizerStereoDelay(delay: amount, sampleRate: sampleRate, channels: channels)
                delaySamples += delay.sampleCount
                guard delaySamples <= 1_920_000 else {
                    throw ParametricEqualizerPreparationError.invalidStereoOperation(
                        line: line, reason: "Total delay exceeds the preset limit."
                    )
                }
                stages.append(.delay(delay))
            } catch let error as ParametricEqualizerPreparationError {
                throw error
            } catch {
                throw ParametricEqualizerPreparationError.invalidStereoOperation(line: line, reason: error.localizedDescription)
            }
        }
    }

    private func add(_ asset: EqualizerConvolutionAsset) throws {
        try flush()
        guard abs(asset.sampleRate - sampleRate) <= 1 else {
            throw ParametricEqualizerPreparationError.invalidStereoOperation(
                line: asset.sourceLine,
                reason: "\(asset.filename) sample rate (\(asset.sampleRate) Hz) must match the output rate (\(sampleRate) Hz)."
            )
        }
        try reserveImpulseFrames(asset.channels.first?.count ?? 0, line: asset.sourceLine)
        let left = channels.contains(.left) ? asset.channels.first : nil
        let rightIndex = left != nil && asset.channels.count > 1 ? 1 : 0
        let right = channels.contains(.right) ? asset.channels.dropFirst(rightIndex).first : nil
        guard let filter = EqualizerStereoConvolver(leftResponse: left, rightResponse: right) else {
            throw ParametricEqualizerPreparationError.invalidStereoOperation(
                line: asset.sourceLine, reason: "Could not prepare impulse response \(asset.filename)."
            )
        }
        stages.append(.convolution(filter))
    }

    private func reserveImpulseFrames(_ count: Int, line: Int) throws {
        let limit: Int
        switch sampleRate {
        case ...48_000: limit = 96_000
        case ...96_000: limit = 48_000
        default: limit = 32_768
        }
        guard count <= limit - impulseFrames else {
            throw ParametricEqualizerPreparationError.invalidStereoOperation(
                line: line, reason: "Combined GraphicEQ and convolution responses exceed \(limit) frames at this output rate."
            )
        }
        impulseFrames += count
    }

    private func flush() throws {
        guard preamp != 0 || !coefficients.isEmpty || !graphicFilters.isEmpty else { return }
        let gain = pow(10, preamp / 20)
        guard gain.isFinite, Float(gain).isFinite else {
            throw ParametricEqualizerPreparationError.nonFinitePreamp
        }
        guard coefficients.allSatisfy({ coefficient in
            [coefficient.b0 * gain, coefficient.b1 * gain, coefficient.b2 * gain,
             coefficient.a1, coefficient.a2].allSatisfy(\.isFinite)
        }) else {
            throw ParametricEqualizerPreparationError.nonFiniteCoefficients
        }
        stages.append(.linear(EqualizerStereoFilterStage(
            channels: channels, preampLinear: gain, coefficients: coefficients, graphicFilters: graphicFilters
        )))
        preamp = 0
        coefficients.removeAll(keepingCapacity: true)
        graphicFilters.removeAll(keepingCapacity: true)
    }
}
