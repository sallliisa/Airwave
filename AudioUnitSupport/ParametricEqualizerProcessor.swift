import Accelerate
import Foundation

nonisolated final class ParametricEqualizerState: RenderProcessor {
    typealias Layout = Void
    private let stages: [any EqualizerStereoStage]
    fileprivate init(stages: [any EqualizerStereoStage]) { self.stages = stages }
    func reset() {
        for stage in stages { stage.reset() }
    }

    func process(input: UnsafePointer<Float>, channelStride: Int, leftOutput: UnsafeMutablePointer<Float>,
                 rightOutput: UnsafeMutablePointer<Float>, frameCount: Int) {
        process(inputLeft: input, inputRight: input + channelStride, leftOutput: leftOutput,
                rightOutput: rightOutput, frameCount: frameCount)
    }

    func process(inputLeft: UnsafePointer<Float>, inputRight: UnsafePointer<Float>,
                 leftOutput: UnsafeMutablePointer<Float>, rightOutput: UnsafeMutablePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }
        if inputRight != UnsafePointer(rightOutput) { rightOutput.update(from: inputRight, count: frameCount) }
        if inputLeft != UnsafePointer(leftOutput) { leftOutput.update(from: inputLeft, count: frameCount) }
        for stage in stages { stage.process(left: leftOutput, right: rightOutput, frameCount: frameCount) }
    }
}

nonisolated private protocol EqualizerStereoStage {
    func reset()
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frameCount: Int)
}

extension EqualizerStereoCopy: EqualizerStereoStage { func reset() {} }
extension EqualizerStereoDelay: EqualizerStereoStage {}
extension EqualizerStereoConvolver: EqualizerStereoStage {}
extension EqualizerCustomIIRFilter: EqualizerStereoStage {}

nonisolated private final class EqualizerStereoFilterStage: EqualizerStereoStage {
    // A gain-only stage needs no biquad setup.
    private let setup: vDSP_biquadm_Setup?
    private var leftGain, rightGain: Float
    init(channels: EqualizerStereoChannels, gain: Double, sections: [[Double]]) throws {
        leftGain = channels.contains(.left) ? Float(gain) : 1
        rightGain = channels.contains(.right) ? Float(gain) : 1
        guard !sections.isEmpty else {
            setup = nil
            return
        }
        // vDSP interleaves the two channels of each section.
        let identity = [1.0, 0, 0, 0, 0]
        var flattened = [Double]()
        for (index, section) in sections.enumerated() {
            var active = section
            if index == 0 {
                for tap in 0..<3 { active[tap] *= gain }
                try requireEQ(active.allSatisfy(\.isFinite), "Equalizer coefficients must be finite.")
            }
            flattened += channels.contains(.left) ? active : identity
            flattened += channels.contains(.right) ? active : identity
        }
        setup = vDSP_biquadm_CreateSetup(flattened, vDSP_Length(sections.count), 2)
        try requireEQ(setup != nil, "Could not prepare the equalizer filters.")
    }

    deinit {
        if let setup { vDSP_biquadm_DestroySetup(setup) }
    }
    func reset() {
        if let setup { vDSP_biquadm_ResetState(setup) }
    }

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
}

nonisolated enum ParametricEqualizerProcessor {
    static func prepare(definition: EqualizerDefinition, sampleRate: Double) throws -> ParametricEqualizerState {
        try requireEQ(sampleRate.isFinite && sampleRate > 0, "Sample rate must be finite and positive.")
        var stages: [any EqualizerStereoStage] = []
        var channels = EqualizerStereoChannels.both, scopes: [EqualizerStereoChannels] = [], preamp = 0.0
        var sections: [[Double]] = [], graphicFilters: [EqualizerStereoConvolver] = []
        var filterCount = 0, delaySamples = 0
        var impulseFrames = 0
        func flush() throws {
            let gain = pow(10, preamp / 20)
            try requireEQ(Float(gain).isFinite, "Preamp must produce a finite linear gain.")
            if gain != 1 || !sections.isEmpty {
                stages.append(try EqualizerStereoFilterStage(channels: channels, gain: gain, sections: sections))
            }
            for filter in graphicFilters { stages.append(filter) }
            preamp = 0
            sections.removeAll(keepingCapacity: true)
            graphicFilters.removeAll(keepingCapacity: true)
        }
        func select(_ next: EqualizerStereoChannels) throws {
            guard next != channels else { return }
            try flush()
            channels = next
        }
        func problem(_ line: Int, _ reason: String) -> EqualizerProblem {
            guard definition.sourceLocations.indices.contains(line - 1) else {
                return EqualizerProblem("Line \(line): \(reason)")
            }
            let source = definition.sourceLocations[line - 1]
            return EqualizerProblem("\(source.filename), line \(source.lineNumber): \(reason)")
        }
        func convolver(_ responses: [[Float]], line: Int, failure: String) throws -> EqualizerStereoConvolver {
            let limit = sampleRate <= 48_000 ? 96_000 : (sampleRate <= 96_000 ? 48_000 : 32_768)
            impulseFrames += responses.first?.count ?? 0
            guard impulseFrames <= limit else {
                throw problem(line, "Combined GraphicEQ and convolution responses exceed \(limit) frames at this output rate.")
            }
            let left = channels.contains(.left) ? responses.first : nil
            let right = left != nil && responses.count > 1 ? responses[1] : responses.first
            guard let filter = EqualizerStereoConvolver(leftResponse: left, rightResponse: channels.contains(.right) ? right : nil)
            else { throw problem(line, failure) }
            return filter
        }
        for directive in definition.directives {
            switch directive {
            case .preamp(let gain): preamp += gain
            case .parametric(let filter):
                filterCount += 1
                do { sections.append(try filter.biquad(at: sampleRate)) }
                catch { throw problem(filter.sourceLine, "Filter \(filterCount) is invalid: \(error.localizedDescription)") }
            case .graphic(let line, let points):
                let failure = "GraphicEQ could not produce a finite impulse response."
                guard let response = GraphicEqualizerImpulseResponse.make(points: points, sampleRate: sampleRate)
                else { throw problem(line, failure) }
                graphicFilters.append(try convolver([response], line: line, failure: failure))
            case .convolution(let asset):
                try flush()
                guard abs(asset.sampleRate - sampleRate) <= 1 else {
                    throw problem(asset.sourceLine, "\(asset.filename) sample rate (\(asset.sampleRate) Hz) must match the output rate (\(sampleRate) Hz).")
                }
                stages.append(try convolver(asset.channels, line: asset.sourceLine,
                                            failure: "Could not prepare impulse response \(asset.filename)."))
            case .copy(let assignments):
                try flush()
                stages.append(EqualizerStereoCopy(assignments: assignments))
            case .delay(let amount, let line):
                try flush()
                let delay: EqualizerStereoDelay
                do { delay = try EqualizerStereoDelay(delay: amount, sampleRate: sampleRate, channels: channels) }
                catch { throw problem(line, error.localizedDescription) }
                delaySamples += delay.sampleCount
                guard delaySamples <= EqualizerStereoDelay.maximumSampleCount else {
                    throw problem(line, "Total delay exceeds the preset limit.")
                }
                stages.append(delay)
            case .iir(let coefficients):
                try flush()
                stages.append(EqualizerCustomIIRFilter(coefficients, channels: channels))
            case .enterInclude: scopes.append(channels)
            case .leaveInclude:
                if let saved = scopes.popLast() { try select(saved) }
            case .channel(let next): try select(next)
            }
        }
        try flush()
        return ParametricEqualizerState(stages: stages)
    }
}

private extension EqualizerFilter {
    static let invalidSlope = EqualizerProblem("Shelf slope must produce a finite, positive damping coefficient.")

    func biquad(at sampleRate: Double) throws -> [Double] {
        let amplitude = pow(10, gainDB / 40), center = try centerFrequency(amplitude)
        try requireEQ(center > 0 && center < sampleRate / 2, "Frequency must be finite, positive, and below Nyquist.")
        let omega = 2 * Double.pi * center / sampleRate, sine = sin(omega), cosine = cos(omega)
        let alpha: Double
        switch shape {
        case .q(let q, _): alpha = sine / (2 * q)
        case .bandwidthOctaves(let bandwidth): alpha = sine * sinh(log(2) * bandwidth * omega / (2 * sine))
        case .shelfSlope(let slope, _):
            let damping = (amplitude + 1 / amplitude) * (1 / slope - 1) + 2
            guard damping.isFinite, damping > 0 else { throw Self.invalidSlope }
            alpha = sine / 2 * sqrt(damping)
        }
        let middle = -2 * cosine
        func normalized(_ b0: Double, _ b1: Double, _ b2: Double,
                        _ a0: Double, _ a1: Double, _ a2: Double) throws -> [Double] {
            let section = [b0 / a0, b1 / a0, b2 / a0, a1 / a0, a2 / a0]
            try requireEQ(a0.isFinite && section.allSatisfy(\.isFinite), "Filter coefficients must be finite.")
            return section
        }
        switch type {
        case .lowPass, .highPass:
            let sign = type == .lowPass ? 1.0 : -1.0, b0 = (1 - sign * cosine) / 2
            return try normalized(b0, sign * 2 * b0, b0, 1 + alpha, middle, 1 - alpha)
        case .bandPass: return try normalized(alpha, 0, -alpha, 1 + alpha, middle, 1 - alpha)
        case .notch: return try normalized(1, middle, 1, 1 + alpha, middle, 1 - alpha)
        case .allPass: return try normalized(1 - alpha, middle, 1 + alpha, 1 + alpha, middle, 1 - alpha)
        case .peaking:
            return try normalized(1 + alpha * amplitude, middle, 1 - alpha * amplitude,
                                  1 + alpha / amplitude, middle, 1 - alpha / amplitude)
        case .lowShelf, .highShelf:
            let sign = type == .lowShelf ? 1.0 : -1.0, beta = 2 * sqrt(amplitude) * alpha
            let sum = amplitude + 1, difference = sign * (amplitude - 1)
            let b = sum - difference * cosine, a = sum + difference * cosine
            return try normalized(amplitude * (b + beta), 2 * amplitude * (difference - sum * cosine),
                                  amplitude * (b - beta), a + beta, -2 * (difference + sum * cosine), a - beta)
        }
    }

    private func centerFrequency(_ amplitude: Double) throws -> Double {
        let slope: Double
        switch shape {
        case .q(let q, frequency: .corner): slope = 1 / ((1 / (q * q) - 2) / (amplitude + 1 / amplitude) + 1)
        case .shelfSlope(let value, frequency: .corner): slope = value
        default: return frequencyHz
        }
        guard slope.isFinite, slope > 0 else { throw Self.invalidSlope }
        // Equalizer APO adjusts DCX2496 shelf corners to the biquad's center frequency.
        let factor = pow(10, abs(gainDB) / (80 * slope))
        return type == .lowShelf ? frequencyHz * factor : frequencyHz / factor
    }
}
