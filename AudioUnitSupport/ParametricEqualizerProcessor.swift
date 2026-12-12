import Accelerate
import Foundation

nonisolated final class ParametricEqualizerState {
    static let maximumFilterCount = 64
    private let stages: [any EqualizerStereoStage]

    fileprivate init(stages: [any EqualizerStereoStage]) {
        self.stages = stages
    }

    func reset() {
        for stage in stages { stage.reset() }
    }

    // BEGIN REALTIME CALLBACK
    func process(inputLeft: UnsafePointer<Float>, inputRight: UnsafePointer<Float>?,
                 leftOutput: UnsafeMutablePointer<Float>, rightOutput: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        let right = inputRight ?? inputLeft
        if right != UnsafePointer(rightOutput) { rightOutput.update(from: right, count: frameCount) }
        if inputLeft != UnsafePointer(leftOutput) { leftOutput.update(from: inputLeft, count: frameCount) }
        for stage in stages {
            stage.process(left: leftOutput, right: rightOutput, frameCount: frameCount)
        }
    }
    // END REALTIME CALLBACK
}

nonisolated private protocol EqualizerStereoStage {
    func reset()
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int)
}

extension EqualizerStereoCopy: EqualizerStereoStage {
    func reset() {}
}
extension EqualizerStereoDelay: EqualizerStereoStage {}
extension EqualizerStereoConvolver: EqualizerStereoStage {}
extension EqualizerCustomIIRFilter: EqualizerStereoStage {}

nonisolated private final class EqualizerStereoFilterStage: EqualizerStereoStage {
    /// nil when there are no filters; that state only applies the preamp.
    private let setup: vDSP_biquadm_Setup?
    private var leftGain: Float
    private var rightGain: Float
    init(channels: EqualizerStereoChannels, preampLinear: Double, coefficients: [BiquadCoefficients]) {
        self.leftGain = channels.contains(.left) ? Float(preampLinear) : 1
        self.rightGain = channels.contains(.right) ? Float(preampLinear) : 1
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
    }

    func reset() {
        if let setup { vDSP_biquadm_ResetState(setup) }
    }

    // BEGIN REALTIME CALLBACK
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int) {
        let count = vDSP_Length(frameCount)
        if let setup {
            withUnsafeTemporaryAllocation(of: UnsafePointer<Float>.self, capacity: 2) { inputs in
                withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>.self, capacity: 2) { outputs in
                    inputs[0] = UnsafePointer(left)
                    inputs[1] = UnsafePointer(right)
                    outputs[0] = left
                    outputs[1] = right
                    vDSP_biquadm(setup, inputs.baseAddress!, 1, outputs.baseAddress!, 1, count)
                }
            }
        } else {
            vDSP_vsmul(left, 1, &leftGain, left, 1, count)
            vDSP_vsmul(right, 1, &rightGain, right, 1, count)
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
        case .invalidSampleRate: "Sample rate must be finite and positive."
        case .nonFinitePreamp: "Preamp must produce a finite linear gain."
        case .nonFiniteCoefficients: "Equalizer coefficients must be finite."
        case .tooManyFilters(let count): "Equalizer supports at most \(ParametricEqualizerState.maximumFilterCount) filters; received \(count)."
        case .invalidFilter(let index, let error): "Filter \(index + 1) is invalid: \(error.localizedDescription)"
        case .invalidStereoOperation(_, let reason): reason
        case .invalidGraphicCurve: "GraphicEQ could not produce a finite impulse response."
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
    private var stages: [any EqualizerStereoStage] = []
    private var channels = EqualizerStereoChannels.both
    private var scopes: [EqualizerStereoChannels] = []
    private var preamp = 0.0
    private var coefficients: [BiquadCoefficients] = []
    private var graphicFilters: [any EqualizerStereoStage] = []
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
                guard let filter = EqualizerStereoConvolver(leftResponse: channels.contains(.left) ? response : nil,
                                                           rightResponse: channels.contains(.right) ? response : nil) else {
                    throw ParametricEqualizerPreparationError.invalidGraphicCurve(line: curve.sourceLine)
                }
                graphicFilters.append(filter)
            case .stereo(let command, let line):
                try add(command, line: line)
            case .convolution(let asset):
                try add(asset)
            case .iir(let coefficients):
                try flush()
                stages.append(EqualizerCustomIIRFilter(coefficients, channels: channels))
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
            stages.append(EqualizerStereoCopy(assignments: assignments))
        case .delay(let amount):
            do {
                let delay = try EqualizerStereoDelay(delay: amount, sampleRate: sampleRate, channels: channels)
                delaySamples += delay.sampleCount
                guard delaySamples <= 1_920_000 else {
                    throw ParametricEqualizerPreparationError.invalidStereoOperation(
                        line: line, reason: "Total delay exceeds the preset limit."
                    )
                }
                stages.append(delay)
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
        stages.append(filter)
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
        if gain != 1 || !coefficients.isEmpty {
            stages.append(EqualizerStereoFilterStage(channels: channels, preampLinear: gain, coefficients: coefficients))
        }
        stages.append(contentsOf: graphicFilters)
        preamp = 0
        coefficients.removeAll(keepingCapacity: true)
        graphicFilters.removeAll(keepingCapacity: true)
    }
}
