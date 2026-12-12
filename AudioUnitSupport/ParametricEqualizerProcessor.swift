import Accelerate
import Foundation

nonisolated final class ParametricEqualizerState {
    static let maximumFilterCount = 64
    private let stages: [EqualizerStereoStage]

    fileprivate init(stages: [EqualizerStereoStage]) {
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

nonisolated final class ParametricEqualizerProcessor {
    static let crossfadeDurationSeconds = 0.020

    static func prepare(
        definition: EqualizerDefinition,
        sampleRate: Double
    ) throws -> ParametricEqualizerState {
        guard sampleRate.isFinite, sampleRate > 0 else {
            throw ParametricEqualizerPreparationError.invalidSampleRate
        }

        return try ParametricEqualizerProcessor(sampleRate: sampleRate).compile(definition.directives)
    }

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

    private init(sampleRate: Double) {
        self.sampleRate = sampleRate
    }

    private func compile(_ directives: [EqualizerDirective]) throws -> ParametricEqualizerState {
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
        return ParametricEqualizerState(stages: stages)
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
